const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const Wayland = @import("../wayland.zig");
const Seat = @import("seat.zig");
const Keyboard = @This();
const alloc = std.heap.c_allocator;
const Mods = vt.input.KeyMods;
const Action = vt.input.KeyAction;

proxy: ?*c.struct_wl_keyboard = null,
focus: ?*Wayland.Window = null,
state: ?*c.struct_xkb_state = null,
map_bytes: MapBytes = .{},
// Physical and virtual keyboards can alternate on a single seat. Keep
// one displaced state, but always replace its chord before using it.
previous_map: ?struct { bytes: MapBytes, state: *c.struct_xkb_state, modifiers: Masks } = null,
compose: ?*c.struct_xkb_compose_state = null,
composing: bool = false,
// A layout or keypad level can change before key-up. Kitty releases
// identify the original press, not whatever now occupies that position.
held: std.ArrayList(Translation) = .empty,
// Keep the last variable-length level in each buffer after key-up. Only
// simultaneous long presses need separate buffers, not every translation.
multi: std.ArrayList(Multi) = .empty,
// Only inherited modifiers can contribute to a later chord. A null role
// awaits the post-enter modifiers or a map for a raw keycode.
inherited: std.ArrayList(struct { code: u32, role: ?Modifier = null }) = .empty,
awaiting_modifiers: bool = false,
shortcuts: std.ArrayList(Wayland.Shortcut) = .empty,
// Tag each slot with its layout and effective chord. Resetting locks and
// group on leave then restoring them on enter need not evict typing keys.
translations: [64]Translation = undefined,
valid: std.bit_set.Static(64) = .empty,
text_buf: [64]u8 = undefined,
overflow: std.ArrayList(u8) = .empty,
modifiers: Masks = .{},
mods: Mods = .{},
effective: u32 = 0,
depressed: u32 = 0,
latched: u32 = 0,
locked: u32 = 0,
group: u32 = 0,
timer: Wayland.Watch = .{},
timer_armed: bool = false,
timer_dirty: bool = false,
repeat_at: u64 = 0,
interval_ns: u64 = 0,
delay_ns: u64 = 0,
repeating: ?u32 = null,
// While rate is zero, remember which press is eligible for a handoff
// back to the client without keeping an active timer or a stale deadline.
server_repeat: ?u32 = null,
repeated: bool = false,

const Masks = struct {
    shift: u32 = 0,
    ctrl: u32 = 0,
    alt: u32 = 0,
    super: u32 = 0,
    caps_lock: u32 = 0,
    num_lock: u32 = 0,

    fn init(map: *c.struct_xkb_keymap) Masks {
        return .{
            .shift = c.xkb_keymap_mod_get_mask(map, c.XKB_MOD_NAME_SHIFT),
            .ctrl = c.xkb_keymap_mod_get_mask(map, c.XKB_MOD_NAME_CTRL),
            .alt = c.xkb_keymap_mod_get_mask(map, c.XKB_VMOD_NAME_ALT),
            .super = c.xkb_keymap_mod_get_mask(map, c.XKB_VMOD_NAME_SUPER),
            .caps_lock = c.xkb_keymap_mod_get_mask(map, c.XKB_MOD_NAME_CAPS),
            .num_lock = c.xkb_keymap_mod_get_mask(map, c.XKB_VMOD_NAME_NUM),
        };
    }

    // Match xkb_state_mod_index_is_active and _is_consumed: a virtual
    // modifier can map to several real bits, or have no mapping at all.
    fn active(mapping: u32, mask: u32) bool {
        return mapping != 0 and mask & mapping == mapping;
    }

    fn decode(self: Masks, mask: u32) Mods {
        var result: Mods = .{};
        inline for (@typeInfo(Masks).@"struct".field_names) |name| {
            @field(result, name) = active(@field(self, name), mask);
        }
        return result;
    }
};

fn locale() [*:0]const u8 {
    inline for (.{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const value = c.getenv(name);
        if (value != null and value[0] != 0) return value;
    }
    return "C";
}

pub fn init(self: *Keyboard, seat: *Seat) !void {
    const wl = seat.wl;
    if (wl.compose_table == null) {
        wl.compose_table = c.xkb_compose_table_new_from_locale(wl.xkb, locale(), c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    }
    self.compose = c.xkb_compose_state_new(wl.compose_table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    errdefer self.deinit();
    self.proxy = c.wl_seat_get_keyboard(seat.proxy) orelse return error.WaylandKeyboard;
    try Wayland.listen(c.wl_keyboard_add_listener(self.proxy, &listener, seat));
}

pub fn deinit(self: *Keyboard) void {
    // Closing removes the epoll registration and discards any pending
    // ticks. Don't issue a separate timerfd_settime during focus cleanup.
    if (self.timer.fd >= 0) _ = c.close(self.timer.fd);
    self.timer_armed = false;
    self.blur(true);
    if (self.proxy) |proxy| c.wl_keyboard_release(proxy);
    if (self.compose) |state| c.xkb_compose_state_unref(state);
    if (self.state) |state| c.xkb_state_unref(state);
    self.map_bytes.deinit();
    self.freePreviousMap();
    self.held.deinit(alloc);
    for (self.multi.items) |*slot| slot.text.deinit(alloc);
    self.multi.deinit(alloc);
    self.inherited.deinit(alloc);
    self.shortcuts.deinit(alloc);
    self.overflow.deinit(alloc);
    self.* = .{};
}

pub fn blur(self: *Keyboard, notify: bool) void {
    const win = self.focus orelse return;
    self.cancelInput();
    // Local window destruction can run outside a Wayland dispatch.
    self.syncRepeat() catch |err| win.wl.fail(err);
    self.focus = null;
    self.inherited.clearRetainingCapacity();
    self.resetKeys(win, notify);
    // Synthetic releases predict their own modifiers, even if an actual
    // modifiers event never arrived before leave.
    self.mods = .{};
    self.setMods(0, 0, 0, 0);
    win.focus_count -= 1;
    if (notify and win.focus_count == 0) win.emit(.{ .focus = false });
}

fn cancelInput(self: *Keyboard) void {
    self.stop();
    if (self.composing) self.resetCompose();
}

// A new input context takes over without necessarily releasing the keys.
pub fn interrupt(self: *Keyboard) void {
    self.cancelInput();
    // The compositor can keep repeating held keys even after a preedit
    // or local compose sequence has ended. Preserve them only for key-up.
    for (self.held.items) |*entry| entry.kind = .release_only;
}

pub fn resetCompose(self: *Keyboard) void {
    c.xkb_compose_state_reset(self.compose);
    self.composing = false;
}

fn resetKeys(self: *Keyboard, win: *Wayland.Window, notify: bool) void {
    // Wayland resets all down keys on leave without sending releases.
    // Kitty clients can request releases without enabling focus reports.
    if (notify) {
        while (self.held.items.len != 0) self.releaseHeld(win, self.held.swapRemove(0));
    } else {
        for (self.multi.items) |*slot| slot.held = false;
    }
    self.held.clearRetainingCapacity();
    self.shortcuts.clearRetainingCapacity();
}

fn releaseHeld(self: *Keyboard, win: *Wayland.Window, pressed: Translation) void {
    const event = self.report(&pressed, .release) catch |err| return win.wl.fail(err);
    // There won't be intervening wl_keyboard.modifiers events during
    // this sequence. Carry each release into the next synthetic report.
    self.mods = event.mods;
    // A synthetic release has no usable input serial.
    win.emit(.{ .key = .{ .input = event, .shortcuts = &self.shortcuts } });
}

const listener: c.struct_wl_keyboard_listener = .{
    .keymap = keymap,
    .enter = enter,
    .leave = leave,
    .key = key,
    .modifiers = modifiersChanged,
    .repeat_info = repeatInfo,
};

fn keymap(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, format: u32, fd: i32, size: u32) callconv(.c) void {
    defer _ = c.close(fd);
    const seat = Seat.from(data);
    const self = &seat.keyboard;
    // NO_KEYMAP is legal, including when a seat loses its mapping. Raw
    // platform codes have no portable text interpretation, but that seat's
    // IME, pointer and other seats' keyboards must keep working.
    if (format == c.WL_KEYBOARD_KEYMAP_FORMAT_NO_KEYMAP) return self.installMap(null) catch |err| seat.wl.fail(err);
    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 or size <= 1) return seat.wl.fail(error.InvalidWaylandKeymap);
    self.loadMap(seat.wl, fd, size) catch |err| seat.wl.fail(err);
}

const MapBytes = struct {
    slice: []const u8 = "",
    // Only a live mapping pins the inode and only a sealed file can
    // identify the same bytes without reading them again.
    file: ?struct { dev: @FieldType(c.struct_stat, "st_dev"), ino: @FieldType(c.struct_stat, "st_ino") } = null,

    fn matches(self: MapBytes, stat: *const c.struct_stat, size: u32) bool {
        const file = self.file orelse return false;
        return self.slice.len == size and file.dev == stat.st_dev and file.ino == stat.st_ino;
    }

    fn deinit(self: MapBytes) void {
        if (self.file == null) return alloc.free(self.slice);
        if (c.munmap(@constCast(self.slice.ptr), self.slice.len) != 0) c.perror("munmap keymap");
    }
};

fn freePreviousMap(self: *Keyboard) void {
    const previous = self.previous_map orelse return;
    c.xkb_state_unref(previous.state);
    previous.bytes.deinit();
    self.previous_map = null;
}

fn restoreMap(self: *Keyboard) !void {
    const previous = self.previous_map.?;
    try self.changeMap(previous.state, previous.modifiers);
    self.map_bytes = previous.bytes;
}

// Unsealed keymap files can change under a mapping or SIGBUS on
// truncation. Snapshot with pread: the descriptor offset is shared.
fn readMap(self: *Keyboard, fd: i32, size: u32) ![]const u8 {
    try self.overflow.ensureTotalCapacityPrecise(alloc, size);
    self.overflow.items.len = size;
    const bytes = self.overflow.items;
    var pos: usize = 0;
    while (pos < size) {
        const n = c.pread(fd, bytes[pos..].ptr, size - pos, @intCast(pos));
        if (n < 0 and c.__errno_location().* == c.EINTR) continue;
        if (n <= 0) return error.InvalidWaylandKeymap;
        pos += @intCast(n);
    }
    return bytes;
}

fn loadMap(self: *Keyboard, wl: *Wayland, fd: i32, size: u32) !void {
    // Check seals before length: a concurrent truncation before sealing
    // must not leave us mapping beyond EOF. F_SEAL_FUTURE_WRITE alone
    // would still permit changes through an existing writable mapping.
    const seals = c.fcntl(fd, c.F_GET_SEALS);
    const immutable = c.F_SEAL_WRITE | c.F_SEAL_SHRINK;
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) < 0 or stat.st_size < size) return error.InvalidWaylandKeymap;
    var snapshot: MapBytes = .{};
    defer snapshot.deinit();
    defer self.overflow.clearRetainingCapacity();
    const bytes = if (seals >= 0 and seals & immutable == immutable) blk: {
        if (self.map_bytes.matches(&stat, size)) return;
        if (self.previous_map) |previous| if (previous.bytes.matches(&stat, size)) return self.restoreMap();
        const ptr = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
        if (ptr == c.MAP_FAILED) return error.InvalidWaylandKeymap;
        snapshot = .{ .slice = @as([*]const u8, @ptrCast(ptr.?))[0..size], .file = .{ .dev = stat.st_dev, .ino = stat.st_ino } };
        break :blk snapshot.slice;
    } else try self.readMap(fd, size);
    if (bytes[size - 1] != 0) return error.InvalidWaylandKeymap;
    // Different files can describe the same map. Keep compose and held
    // keys intact across a duplicate and take staging storage only on miss.
    const current = std.mem.eql(u8, self.map_bytes.slice, bytes);
    if (current or (self.previous_map != null and std.mem.eql(u8, self.previous_map.?.bytes.slice, bytes))) {
        if (!current) try self.restoreMap();
        // Keep the most recent sealed inode, even when it replaced an
        // equally immutable file. Subsequent deliveries of that fd skip
        // both mmap and the full keymap comparison.
        if (snapshot.file != null) std.mem.swap(MapBytes, &self.map_bytes, &snapshot);
        return;
    }
    if (snapshot.file == null) snapshot.slice = try self.overflow.toOwnedSlice(alloc);
    // xkb_state_new retains the immutable keymap. Seats with the same
    // mapping need independent modifiers and compose, not another compile.
    for (wl.seats.items) |seat| {
        const other = &seat.keyboard;
        if (other == self) continue;
        const state = if (other.map_bytes.matches(&stat, size) or std.mem.eql(u8, other.map_bytes.slice, snapshot.slice)) other.state.? else if (other.previous_map) |previous| blk: {
            if (!previous.bytes.matches(&stat, size) and !std.mem.eql(u8, previous.bytes.slice, snapshot.slice)) continue;
            break :blk previous.state;
        } else continue;
        try self.installMap(c.xkb_state_get_keymap(state).?);
        break;
    } else {
        const map = c.xkb_keymap_new_from_buffer(wl.xkb, snapshot.slice.ptr, size - 1, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.InvalidWaylandKeymap;
        defer c.xkb_keymap_unref(map);
        try self.installMap(map);
    }
    self.map_bytes = snapshot;
    snapshot = .{};
}

fn installMap(self: *Keyboard, map: ?*c.struct_xkb_keymap) !void {
    const state = if (map) |m| c.xkb_state_new(m) orelse return error.XkbState else null;
    errdefer if (state) |s| c.xkb_state_unref(s);
    try self.changeMap(state, if (map) |m| Masks.init(m) else .{});
}

fn changeMap(self: *Keyboard, state: ?*c.struct_xkb_state, masks: Masks) !void {
    self.cancelInput();
    if (self.focus) |win| {
        // A keymap change ends old translated presses, but unlike leave it
        // doesn't reset Wayland's down keys. Publish them as inherited only
        // after finishing the synthetic releases in the old map.
        var n: usize = 0;
        for (self.held.items) |*entry| {
            const role = modifier(entry.sym, entry.base) orelse continue;
            // Most layout changes displace only writing keys. Reserve
            // once on the first modifier, before staging any entries.
            if (n == 0) try self.inherited.ensureUnusedCapacity(alloc, self.held.items.len);
            self.inherited.unusedCapacitySlice()[n] = .{ .code = entry.code, .role = role };
            n += 1;
        }
        self.resetKeys(win, true);
        self.inherited.items.len += n;
    }
    if (self.previous_map) |previous| {
        if (previous.state == state) {
            // loadMap takes the state and its original snapshot together.
            self.previous_map = null;
        }
    }
    if (self.state) |old| {
        if (self.map_bytes.slice.len != 0) {
            self.freePreviousMap();
            self.previous_map = .{ .state = old, .modifiers = self.modifiers, .bytes = self.map_bytes };
            self.map_bytes = .{};
        } else c.xkb_state_unref(old);
    }
    self.state = state;
    self.valid = .empty;
    for (self.multi.items) |*slot| slot.code = null;
    self.modifiers = masks;
    self.mods = .{};
    self.effective = 0;
    if (state != null) {
        // Even an all-zero mask must clear a cached state's previous layout.
        self.applyMods();
        // A map between enter and modifiers must not freeze inherited
        // keys at the previous pointer chord or the default level.
        if (!self.awaiting_modifiers) self.resolveInherited();
    }
}

fn enter(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, surface: ?*c.struct_wl_surface, keys: [*c]c.struct_wl_array) callconv(.c) void {
    const seat = Seat.from(data);
    const win = seat.wl.window(surface) orelse return;
    const down = Wayland.words(keys);
    const inherited = &seat.keyboard.inherited;
    inherited.ensureUnusedCapacity(alloc, down.len) catch |err| return seat.wl.fail(err);
    for (down) |code| inherited.appendAssumeCapacity(.{ .code = code });
    seat.serial = serial;
    seat.keyboard.focus = win;
    seat.keyboard.awaiting_modifiers = down.len != 0;
    win.focus_count += 1;
    if (win.focus_count == 1) win.emit(.{ .focus = true });
}

fn leave(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    const self = &Seat.from(data).keyboard;
    // A locally destroyed surface can still have modifiers and a leave
    // queued for it. Leave resets the seat even without a live window.
    if (self.focus == null) return self.setMods(0, 0, 0, 0);
    self.blur(true);
}

fn modifiersChanged(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, _: u32, depressed: u32, latched: u32, locked: u32, group: u32) callconv(.c) void {
    Seat.from(data).keyboard.setMods(depressed, latched, locked, group);
}

fn setMods(self: *Keyboard, depressed: u32, latched: u32, locked: u32, group: u32) void {
    if (self.depressed != depressed or self.latched != latched or self.locked != locked or self.group != group) {
        self.depressed = depressed;
        self.latched = latched;
        self.locked = locked;
        self.group = group;
        if (self.state != null) self.applyMods();
    }
    // Pointer focus may already have supplied precisely this modifier mask.
    // Only the first post-enter event establishes inherited key levels.
    if (self.awaiting_modifiers) {
        self.awaiting_modifiers = false;
        self.resolveInherited();
    }
}

fn applyMods(self: *Keyboard) void {
    const state = self.state.?;
    _ = c.xkb_state_update_mask(state, self.depressed, self.latched, self.locked, 0, 0, self.group);
    // XKB resolves virtual bits from the wire to their real mappings.
    // Consumed modifiers and the translation cache use that same mask.
    self.effective = if (self.depressed | self.latched | self.locked == 0) 0 else c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_EFFECTIVE);
    self.mods = if (self.effective == 0) .{} else self.modifiers.decode(self.effective);
}

fn resolveInherited(self: *Keyboard) void {
    const state = self.state orelse return;
    // Freeze the active level once, just as for a regular key-down. The
    // group or Shift state may change before another modifier is released.
    // An inherited writing key has no matching press in held. Its repeat
    // and release are already ignored there, so don't rescan it on every
    // subsequent modifier change and key-up.
    var i: usize = 0;
    while (i < self.inherited.items.len) {
        const entry = &self.inherited.items[i];
        if (entry.role == null and entry.code <= c.XKB_KEYCODE_MAX - 8) {
            // No text or repeat will ever be emitted for an inherited key.
            // Only ambiguous aliases need a second lookup for the base.
            const scan = entry.code + 8;
            const sym = c.xkb_state_key_get_one_sym(state, scan);
            const base = switch (sym) {
                c.XKB_KEY_Meta_L, c.XKB_KEY_Meta_R, c.XKB_KEY_Shift_Lock => baseSymbol(state, c.xkb_state_get_keymap(state).?, scan),
                else => c.XKB_KEY_NoSymbol,
            };
            entry.role = modifier(sym, base);
        }
        if (entry.role != null) {
            i += 1;
        } else _ = self.inherited.swapRemove(i);
    }
}

fn key(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, serial: u32, _: u32, code: u32, state: u32) callconv(.c) void {
    const seat = Seat.from(data);
    seat.serial = serial;
    const action: Action = switch (state) {
        c.WL_KEYBOARD_KEY_STATE_PRESSED => .press,
        c.WL_KEYBOARD_KEY_STATE_RELEASED => .release,
        c.WL_KEYBOARD_KEY_STATE_REPEATED => .repeat,
        else => return,
    };
    seat.keyboard.send(seat, code, action, 1) catch |err| seat.wl.fail(err);
}

fn send(self: *Keyboard, input: ?*Seat, code: u32, action: Action, count: u32) !void {
    const win = self.focus orelse return;
    if (action == .release) {
        if (self.repeating == code or self.server_repeat == code) self.stop();
        for (self.inherited.items, 0..) |entry, i| {
            if (entry.code != code) continue;
            _ = self.inherited.swapRemove(i);
            return;
        }
    }
    const state = self.state orelse {
        // Raw presses can't produce terminal text, but their logical down
        // state survives until release or leave, even across another map.
        if (action == .press) try self.inherited.append(alloc, .{ .code = code });
        return;
    };
    var snapshot: Translation = undefined;
    const entry = if (action == .press) blk: {
        break :blk try self.press(win, state, code, &snapshot) orelse return;
    } else blk: {
        const i = for (self.held.items, 0..) |held, i| {
            if (held.code == code) break i;
        } else return;
        // Repeats track live modifiers. Remove a release before calculating
        // its chord, and keep its text alive through the synchronous handler.
        if (action == .repeat) {
            // The compositor doesn't know when local compose or the IME
            // has taken over. Only a fresh press can start that key again.
            const pressed = &self.held.items[i];
            if (self.composing or pressed.kind == .release_only) return;
            // A compositor can resume an earlier held key. If repeat_info
            // hands the timer back, continue that key, not the last press.
            if (self.interval_ns == 0 and pressed.repeats) {
                self.server_repeat = code;
                self.repeated = true;
            }
            // The press is already a complete translation for this chord,
            // even if another key has since evicted its cache slot.
            if (pressed.group == self.group and pressed.active == self.effective) break :blk pressed;
            const live = self.lookup(state, code);
            if (live.kind == .unmapped) return;
            break :blk live;
        }
        snapshot = self.held.swapRemove(i);
        break :blk &snapshot;
    };
    var translated = try self.report(entry, action);
    if (action == .press) {
        const pressed = try self.held.addOne(alloc);
        pressed.* = entry.*;
        // A modifier ignored by compose is still reported to Kitty. It
        // was pressed *after* interrupt() retired the other repeats, but
        // cannot become a new repeat when the sequence finishes either.
        if (self.composing) pressed.kind = .release_only;
        // XKB LockMods sets the lock on key-down, but toggles an existing
        // lock off only on key-up. Neither a composed keysym nor a synthetic
        // release on leave changes the lock. Keep this out of the map cache.
        if (entry.kind == .mapped) switch (entry.sym) {
            inline c.XKB_KEY_Caps_Lock, c.XKB_KEY_Num_Lock, c.XKB_KEY_Shift_Lock => |sym| {
                const name = switch (sym) {
                    c.XKB_KEY_Caps_Lock => "caps_lock",
                    c.XKB_KEY_Num_Lock => "num_lock",
                    c.XKB_KEY_Shift_Lock => "shift",
                    else => unreachable,
                };
                const mask = @field(self.modifiers, name);
                if (mask != 0) {
                    @field(translated.mods, name) = true;
                    pressed.unlock = self.locked != 0 and Masks.active(mask, c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_LOCKED));
                }
            },
            else => {},
        };
    } else if (action == .release and entry.unlock) {
        // Unlock only removes the locked component. A compositor can
        // independently latch the same modifier while the key is down.
        const latched = if (self.latched == 0) 0 else c.xkb_state_serialize_mods(state, c.XKB_STATE_MODS_LATCHED);
        switch (entry.sym) {
            c.XKB_KEY_Caps_Lock => translated.mods.caps_lock = Masks.active(self.modifiers.caps_lock, latched),
            c.XKB_KEY_Num_Lock => translated.mods.num_lock = Masks.active(self.modifiers.num_lock, latched),
            // With both_shiftlock another physical Shift can survive too.
            c.XKB_KEY_Shift_Lock => translated.mods.shift = self.modifierHeld(.shift) or Masks.active(self.modifiers.shift, latched),
            else => unreachable,
        }
    }
    translated.count = count;
    // Timer expirations carry no serial. The seat's last event might even
    // be a pointer press on another window, unlike a compositor repeat.
    const event: Wayland.Event = .{ .key = .{ .input = translated, .shortcuts = &self.shortcuts } };
    if (input) |seat| win.emitInput(seat, event) else win.emit(event);
}

const Translation = struct {
    code: u32,
    active: u32,
    group: u32,
    sym: u32,
    base: u32,
    consumed: Mods,
    repeats: bool,
    may_compose: bool = true,
    unlock: bool = false,
    kind: enum { unmapped, mapped, release_only },
    utf8: [5]u8,
    // A full buffer means XKB needed more room including the terminator.
    len: u8,
};

fn lookup(self: *Keyboard, state: *c.struct_xkb_state, code: u32) *Translation {
    const slot = code % self.translations.len;
    const entry = &self.translations[slot];
    const active = self.effective;
    const same_key = self.valid.isSet(slot) and entry.code == code and entry.group == self.group;
    if (same_key and entry.active == active) return entry;
    const scan = code + 8;
    // An ordinary modifier changes the level, not the base or repeat policy.
    if (!same_key) {
        const map = c.xkb_state_get_keymap(state).?;
        entry.code = code;
        entry.group = self.group;
        entry.unlock = false;
        entry.base = baseSymbol(state, map, scan);
        entry.repeats = c.xkb_keymap_key_repeats(map, scan) > 0;
    }
    const consumed = if (active == 0) 0 else c.xkb_state_key_get_consumed_mods2(state, scan, c.XKB_CONSUMED_MODE_XKB) & active;
    entry.active = active;
    var syms: [*c]const c.xkb_keysym_t = null;
    const count = c.xkb_state_key_get_syms(state, scan, &syms);
    entry.kind = if (count != 0) .mapped else .unmapped;
    entry.consumed = if (consumed == 0) .{} else self.modifiers.decode(consumed);
    const sym = if (count == 1) syms[0] else c.XKB_KEY_NoSymbol;
    // Ctrl and Alt often leave the level unchanged. UTF-8 and whether a
    // symbol can start compose depend only on that symbol, not the chord.
    if (same_key and count == 1 and entry.sym == sym) return entry;
    entry.sym = sym;
    entry.may_compose = true;
    // Multi-symbol levels all have NoSymbol, even when Shift changes the
    // text. Cache short strings inline, including in the held snapshot.
    // XKB's Control transformation (Ctrl+C to ETX) only applies to single
    // symbols, which the VT encoder needs in their original form.
    entry.len = if (count > 1)
        @intCast(@min(entry.utf8.len, self.readText(scan, &entry.utf8)))
    else
        @intCast(printable(sym, &entry.utf8).len);
    self.valid.set(slot);
    return entry;
}

const Modifier = enum { shift, ctrl, alt, super };

fn modifier(sym: u32, base: u32) ?Modifier {
    // Only the active level was pressed. A writing level on a modifier
    // key doesn't hold that modifier, and a remapped level may hold a
    // different one. Preserve XKB's alternate names for Alt and Shift.
    return switch (sym) {
        c.XKB_KEY_Shift_L, c.XKB_KEY_Shift_R => .shift,
        c.XKB_KEY_Control_L, c.XKB_KEY_Control_R => .ctrl,
        c.XKB_KEY_Alt_L, c.XKB_KEY_Alt_R => .alt,
        c.XKB_KEY_Super_L, c.XKB_KEY_Super_R => .super,
        c.XKB_KEY_Meta_L => if (base == c.XKB_KEY_Alt_L) .alt else .super,
        c.XKB_KEY_Meta_R => if (base == c.XKB_KEY_Alt_R) .alt else .super,
        c.XKB_KEY_Shift_Lock => if (base == c.XKB_KEY_Shift_L or base == c.XKB_KEY_Shift_R) .shift else null,
        else => null,
    };
}

fn modifierHeld(self: *const Keyboard, mod: Modifier) bool {
    for (self.held.items) |*entry| {
        if (modifier(entry.sym, entry.base) == mod) return true;
    }
    for (self.inherited.items) |entry| if (entry.role == mod) return true;
    return false;
}

fn eventMods(self: *const Keyboard, entry: *const Translation, action: Action) Mods {
    // wl_keyboard.modifiers follows key; Kitty reports the effect of this
    // key *on* its own event. Never feed the prediction back into XKB.
    // Repeat translates the current level but does not physically press
    // its symbol. Shift may have turned a held letter into Control_R.
    if (action == .repeat) return self.mods;
    var result = self.mods;
    switch (modifier(entry.sym, entry.base) orelse return result) {
        inline else => |m| {
            const name = @tagName(m);
            @field(result, name) = action != .release or self.modifierHeld(m) or
                (self.locked | self.latched != 0 and Masks.active(@field(self.modifiers, name), c.xkb_state_serialize_mods(self.state, c.XKB_STATE_MODS_LOCKED | c.XKB_STATE_MODS_LATCHED)));
        },
    }
    return result;
}

fn press(self: *Keyboard, win: *Wayland.Window, state: *c.struct_xkb_state, code: u32, snapshot: *Translation) !?*const Translation {
    if (code > c.XKB_KEYCODE_MAX - 8) return error.InvalidWaylandKeycode;
    const entry = self.lookup(state, code);
    // A hole in the map has no symbol to feed into compose. Unlike a
    // multi-symbol level it also has no text and no matching key-up.
    if (entry.kind == .unmapped) return null;
    // Only cache misses from the idle state. A symbol that never starts
    // a sequence can still advance, finish or cancel one already in flight.
    if (entry.may_compose or self.composing) {
        const accepted = c.xkb_compose_state_feed(self.compose, entry.sym) == c.XKB_COMPOSE_FEED_ACCEPTED;
        const status = if (accepted) c.xkb_compose_state_get_status(self.compose) else c.XKB_COMPOSE_NOTHING;
        if (status != c.XKB_COMPOSE_NOTHING) {
            if (!self.composing) self.interrupt();
            if (status == c.XKB_COMPOSE_COMPOSING) {
                self.composing = true;
                return null;
            }
            defer self.resetCompose();
            if (status != c.XKB_COMPOSE_COMPOSED) return null;
            const text = try self.string(null, &self.text_buf);
            const sym = c.xkb_compose_state_get_one_sym(self.compose);
            // XKB synthesizes UTF-8 even for keysym-only rules like Delete
            // (DEL, usually Backspace in a terminal). Keep the functional
            // key for VT encoding unless the rule supplies different text.
            const functional = switch (sym) {
                c.XKB_KEY_BackSpace, c.XKB_KEY_Tab, c.XKB_KEY_Return, c.XKB_KEY_Escape, c.XKB_KEY_Delete, c.XKB_KEY_KP_Space...c.XKB_KEY_KP_Equal => text.len == 1 and text[0] == c.xkb_keysym_to_utf32(sym),
                else => false,
            };
            if (text.len != 0 and !functional) {
                win.emit(.{ .commit = text });
                return null;
            }
            // Pair it with the terminating key's release without changing
            // the translation cached for a later ordinary press.
            if (sym == c.XKB_KEY_NoSymbol) return null;
            snapshot.* = .{
                .kind = .release_only,
                .code = code,
                .sym = sym,
                .base = sym,
                .active = self.effective,
                .group = self.group,
                .consumed = .{},
                .repeats = false,
                .utf8 = undefined,
                .len = 0,
            };
            if (functional) snapshot.len = @intCast(printable(sym, &snapshot.utf8).len);
            return snapshot;
        }
        entry.may_compose = false;
    }
    // XKB ignores modifier keysyms during compose. Even if a custom
    // keymap makes one repeatable, it must not arm a timer mid-sequence.
    if (entry.repeats and !self.composing) try self.start(code, false);
    return entry;
}

const Multi = struct {
    code: ?u32 = null,
    active: u32 = undefined,
    group: u32 = undefined,
    held: bool = false,
    text: std.ArrayList(u8) = .empty,
};

fn multiText(self: *Keyboard, entry: *const Translation, action: Action) ![]const u8 {
    // Compare the requested translation, not the current state. A release
    // names the original press; a repeat can use an entirely different level.
    var available: ?*Multi = null;
    for (self.multi.items) |*slot| {
        if (slot.code == entry.code and slot.active == entry.active and slot.group == entry.group) {
            if (action != .repeat) slot.held = action == .press;
            return slot.text.items;
        }
        if (!slot.held) available = slot;
    }
    std.debug.assert(action != .release);
    const scan = entry.code + 8;
    const slot = available orelse blk: {
        // A level change on repeat alone needn't allocate a snapshot.
        if (action == .repeat) return self.string(scan, &self.text_buf);
        const item = try self.multi.addOne(alloc);
        item.* = .{};
        break :blk item;
    };
    const text = &slot.text;
    const n = self.readText(scan, text.allocatedSlice());
    if (n >= text.capacity) {
        try text.ensureTotalCapacity(alloc, n + 1);
        const written = self.readText(scan, text.allocatedSlice());
        std.debug.assert(written == n);
    }
    text.items.len = n;
    slot.code = entry.code;
    slot.active = entry.active;
    slot.group = entry.group;
    slot.held = action == .press;
    return text.items;
}

fn report(self: *Keyboard, entry: *const Translation, action: Action) !Wayland.Key {
    return .{
        .sym = entry.sym,
        .base = entry.base,
        .code = entry.code,
        .text = if (entry.len == entry.utf8.len) try self.multiText(entry, action) else entry.utf8[0..entry.len],
        .mods = self.eventMods(entry, action),
        .consumed = entry.consumed,
        .action = action,
    };
}

fn baseSymbol(state: *c.struct_xkb_state, map: *c.struct_xkb_keymap, scan: u32) u32 {
    const layout = c.xkb_state_key_get_layout(state, scan);
    if (layout == c.XKB_LAYOUT_INVALID) return c.XKB_KEY_NoSymbol;
    var syms: [*c]const c.xkb_keysym_t = null;
    return if (c.xkb_keymap_key_get_syms_by_level(map, scan, layout, 0, &syms) == 1) syms[0] else c.XKB_KEY_NoSymbol;
}

fn printable(sym: u32, buf: *[5]u8) []u8 {
    if (sym >= 0x20 and sym < 0x7f) {
        buf[0] = @intCast(sym);
        return buf[0..1];
    }
    const n = c.xkb_keysym_to_utf8(sym, buf, buf.len);
    if (n < 2 or buf[0] < 0x20 or buf[0] == 0x7f) return buf[0..0];
    return buf[0..@intCast(n - 1)];
}

fn string(self: *Keyboard, scan: ?u32, buf: *[64]u8) ![]u8 {
    const len = self.readText(scan, buf);
    if (len < buf.len) return buf[0..len];
    // Custom compose rules can emit strings longer than one character.
    try self.overflow.ensureUnusedCapacity(alloc, len + 1);
    const storage = self.overflow.unusedCapacitySlice();
    const written = self.readText(scan, storage);
    std.debug.assert(written == len);
    return storage[0..written];
}

fn readText(self: *Keyboard, scan: ?u32, storage: []u8) usize {
    return @intCast(if (scan) |code|
        c.xkb_state_key_get_utf8(self.state, code, storage.ptr, storage.len)
    else
        c.xkb_compose_state_get_utf8(self.compose, storage.ptr, storage.len));
}

fn repeatInfo(data: ?*anyopaque, _: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.keyboard;
    if (rate < 0 or delay < 0) return seat.wl.fail(error.InvalidKeyRepeat);
    const interval: u64 = if (rate == 0) 0 else @max(1, std.time.ns_per_s / @as(u32, @intCast(rate)));
    const delay_ns = @as(u64, @intCast(delay)) * std.time.ns_per_ms;
    const previous = if (self.repeated) self.interval_ns else self.delay_ns;
    const next = if (self.repeated) interval else delay_ns;
    const changed = self.interval_ns != interval or previous != next;
    self.interval_ns = interval;
    self.delay_ns = delay_ns;
    if (!changed) return;
    if (interval == 0) {
        if (self.repeating == null) return;
        self.server_repeat = self.repeating;
        self.repeating = null;
        return self.scheduleTimer();
    }
    if (self.server_repeat) |code| {
        // Do not replay time spent with client repeats disabled. Once the
        // compositor has repeated, continue at the rate, not the key delay.
        self.start(code, self.repeated) catch |err| seat.wl.fail(err);
        return;
    }
    if (self.repeating == null) return;

    // timerfd_gettime advances an expired periodic timer to its next tick,
    // even when the first expiration is still unread. Keep the deadline of
    // the first unconsumed tick, relative to key-down or the last repeat.
    self.repeat_at = self.repeat_at - previous + next;
    self.scheduleTimer();
}

fn duration(ns: u64) c.struct_timespec {
    return .{ .tv_sec = @intCast(ns / std.time.ns_per_s), .tv_nsec = @intCast(ns % std.time.ns_per_s) };
}

fn scheduleTimer(self: *Keyboard) void {
    self.timer_dirty = true;
    self.focus.?.wl.repeat_dirty = true;
}

fn start(self: *Keyboard, code: u32, repeated: bool) !void {
    self.repeated = repeated;
    if (self.interval_ns == 0) {
        self.server_repeat = code;
        return;
    }
    self.server_repeat = null;
    var now: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &now) != 0) return error.KeyRepeatTimer;
    self.repeat_at = @as(u64, @intCast(now.tv_sec * std.time.ns_per_s + now.tv_nsec)) + (if (repeated) self.interval_ns else self.delay_ns);
    self.repeating = code;
    self.scheduleTimer();
}

fn stop(self: *Keyboard) void {
    self.server_repeat = null;
    if (self.repeating == null) return;
    self.repeating = null;
    self.scheduleTimer();
}

pub fn syncRepeat(self: *Keyboard) !void {
    if (!self.timer_dirty) return;
    self.timer_dirty = false;
    if (self.repeating == null) {
        if (!self.timer_armed) return;
        if (c.timerfd_settime(self.timer.fd, 0, &.{}, null) < 0) return error.KeyRepeatTimer;
        self.timer_armed = false;
        return;
    }
    if (self.timer.fd < 0) {
        const timer = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
        if (timer < 0) return error.KeyRepeatTimer;
        errdefer _ = c.close(timer);
        self.timer = try self.focus.?.wl.watch(timer, c.EPOLLIN);
    }
    const spec: c.struct_itimerspec = .{
        .it_value = duration(@max(1, self.repeat_at)),
        .it_interval = duration(self.interval_ns),
    };
    if (c.timerfd_settime(self.timer.fd, c.TFD_TIMER_ABSTIME, &spec, null) < 0) return error.KeyRepeatTimer;
    self.timer_armed = true;
}

pub fn repeat(self: *Keyboard) !void {
    // pending() already disarmed and drained any cancelled timer before
    // dispatching this batch, including stale readiness for that timer.
    const code = self.repeating orelse return;
    var count: u64 = undefined;
    while (true) {
        const n = c.read(self.timer.fd, &count, @sizeOf(u64));
        if (n == @sizeOf(u64)) break;
        if (n < 0) switch (c.__errno_location().*) {
            c.EINTR => continue,
            c.EAGAIN => return,
            else => return error.KeyRepeatTimer,
        };
        return error.KeyRepeatTimer;
    }
    self.repeated = true;
    self.repeat_at += count * self.interval_ns;
    // Don't flood a terminal with stale repeats after an event-loop stall.
    try self.send(null, code, .repeat, @intCast(@min(count, 8)));
}

test "truncated keymap fd is rejected before touching a page beyond EOF" {
    var wl: Wayland = undefined;
    wl.failure = null;
    wl.xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(wl.xkb);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 0 };
    const fd = c.memfd_create("keymap", c.MFD_CLOEXEC);
    if (fd < 0) return error.KeymapFile;
    keymap(&seat, null, c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, 8192);
    try std.testing.expectEqual(error.InvalidWaylandKeymap, wl.failure.?);
}

test "modifier events report the chord after each key including inherited and synthetic releases" {
    const Recorder = struct {
        step: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const expected = [_]struct { code: u32, action: Action, ctrl: bool, shift: bool }{
                .{ .code = c.KEY_LEFTCTRL, .action = .press, .ctrl = true, .shift = false },
                .{ .code = c.KEY_LEFTCTRL, .action = .release, .ctrl = true, .shift = false },
                .{ .code = c.KEY_LEFTCTRL, .action = .press, .ctrl = true, .shift = false },
                .{ .code = c.KEY_RIGHTCTRL, .action = .press, .ctrl = true, .shift = false },
                .{ .code = c.KEY_LEFTCTRL, .action = .release, .ctrl = true, .shift = false },
                .{ .code = c.KEY_RIGHTCTRL, .action = .release, .ctrl = false, .shift = false },
                .{ .code = c.KEY_LEFTCTRL, .action = .press, .ctrl = true, .shift = false },
                .{ .code = c.KEY_LEFTSHIFT, .action = .press, .ctrl = true, .shift = true },
                .{ .code = c.KEY_LEFTCTRL, .action = .release, .ctrl = false, .shift = true },
                .{ .code = c.KEY_LEFTSHIFT, .action = .release, .ctrl = false, .shift = false },
            };
            try std.testing.expect(self.step < expected.len);
            const e = expected[self.step];
            const k = ev.key.input;
            try std.testing.expectEqual(e.code, k.code);
            try std.testing.expectEqual(e.action, k.action);
            try std.testing.expectEqual(e.ctrl, k.mods.ctrl);
            try std.testing.expectEqual(e.shift, k.mods.shift);
            self.step += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    var output: Recorder = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Recorder.event, .surface = @ptrCast(&output), .xdg = undefined, .toplevel = undefined };
    try wl.windows.append(alloc, &win);
    defer wl.windows.deinit(alloc);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    defer kb.deinit();
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    const text = c.xkb_keymap_get_as_string(map, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return error.XkbKeymap;
    defer c.free(text);
    const size = std.mem.len(text) + 1;
    const fd = c.memfd_create("keymap", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
    if (fd < 0) return error.KeymapFile;
    defer _ = c.close(fd);
    try std.testing.expectEqual(@as(isize, @intCast(size)), c.write(fd, text, size));
    try kb.loadMap(&wl, fd, @intCast(size));
    var inherited: u32 = c.KEY_RIGHTCTRL;
    var keys: c.struct_wl_array = .{ .size = @sizeOf(u32), .data = &inherited };
    enter(&seat, null, 1, win.surface, &keys);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 0);
    try kb.send(&seat, c.KEY_LEFTCTRL, .press, 1);
    try kb.send(&seat, c.KEY_LEFTCTRL, .release, 1);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .release, 1);
    kb.setMods(0, 0, 0, 0);
    try kb.send(&seat, c.KEY_LEFTCTRL, .press, 1);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 0);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .press, 1);
    // An equivalent keyboard replacing the first cannot end the chord,
    // including when a sealed mapping takes over from the mutable copy.
    try kb.loadMap(&wl, fd, @intCast(size));
    try std.testing.expectEqual(0, c.fcntl(fd, c.F_ADD_SEALS, @as(c_int, c.F_SEAL_WRITE | c.F_SEAL_SHRINK)));
    try kb.loadMap(&wl, fd, @intCast(size));
    try kb.loadMap(&wl, fd, @intCast(size));
    try std.testing.expectEqual(4, output.step);
    try kb.send(&seat, c.KEY_LEFTCTRL, .release, 1);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .release, 1);
    kb.setMods(0, 0, 0, 0);
    try kb.send(&seat, c.KEY_LEFTCTRL, .press, 1);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 0);
    try kb.send(&seat, c.KEY_LEFTSHIFT, .press, 1);
    kb.setMods(kb.modifiers.ctrl | kb.modifiers.shift, 0, 0, 0);
    leave(&seat, null, 2, win.surface);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(10, output.step);
}

test "lock key reports include the XKB transition before compositor modifiers arrive" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const mods: *Mods = @ptrCast(@alignCast(user));
            mods.* = ev.key.input.mods;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us", .options = "shift:both_shiftlock" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const server = c.xkb_state_new(map) orelse return error.XkbState;
    defer c.xkb_state_unref(server);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    var reported: Mods = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &reported, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    defer kb.deinit();
    try kb.installMap(map);
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    kb.focus = &win;
    for ([_]u32{ c.KEY_CAPSLOCK, c.KEY_NUMLOCK, c.KEY_CAPSLOCK, c.KEY_NUMLOCK }) |code| {
        for ([_]Action{ .press, .release }) |action| {
            try kb.send(&seat, code, action, 1);
            _ = c.xkb_state_update_key(server, code + 8, if (action == .press) c.XKB_KEY_DOWN else c.XKB_KEY_UP);
            try std.testing.expectEqual(kb.modifiers.decode(c.xkb_state_serialize_mods(server, c.XKB_STATE_MODS_EFFECTIVE)), reported);
            kb.setMods(c.xkb_state_serialize_mods(server, c.XKB_STATE_MODS_DEPRESSED), 0, c.xkb_state_serialize_mods(server, c.XKB_STATE_MODS_LOCKED), 0);
        }
    }
    for ([_]u32{ c.KEY_CAPSLOCK, c.KEY_NUMLOCK }, [_]u32{ kb.modifiers.caps_lock, kb.modifiers.num_lock }) |code, mask| {
        // An out-of-band latch arrives while the physical lock key is
        // down. The next modifiers event comes after this key-up report.
        kb.setMods(0, 0, mask, 0);
        try kb.send(&seat, code, .press, 1);
        kb.setMods(mask, mask, mask, 0);
        try kb.send(&seat, code, .release, 1);
        try std.testing.expectEqual(kb.modifiers.decode(mask), reported);
    }
    kb.setMods(0, 0, 0, 0);
    // Pressing both Shifts locks Shift. Tapping either one again must
    // report an unshifted release before the next modifiers notification.
    const codes = [_]u32{ c.KEY_LEFTSHIFT, c.KEY_RIGHTSHIFT, c.KEY_RIGHTSHIFT, c.KEY_LEFTSHIFT, c.KEY_RIGHTSHIFT, c.KEY_RIGHTSHIFT };
    for (codes, [_]Action{ .press, .press, .release, .release, .press, .release }, 0..) |code, action, i| {
        try kb.send(&seat, code, action, 1);
        _ = c.xkb_state_update_key(server, code + 8, if (action == .press) c.XKB_KEY_DOWN else c.XKB_KEY_UP);
        try std.testing.expectEqual(kb.modifiers.decode(c.xkb_state_serialize_mods(server, c.XKB_STATE_MODS_EFFECTIVE)), reported);
        try std.testing.expectEqual(i != codes.len - 1, reported.shift);
        kb.setMods(c.xkb_state_serialize_mods(server, c.XKB_STATE_MODS_DEPRESSED), 0, c.xkb_state_serialize_mods(server, c.XKB_STATE_MODS_LOCKED), 0);
    }
    if (wl.failure) |err| return err;
}

test "shared maps keep independent multi-symbol presses through modifier changes and seat removal" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const k = ev.key.input;
            const expected = [_][]const u8{ "ab", "CD", "efghi", "efghi", "CD", "GH", "ab", "CD", "efghi" };
            const actions = [_]Action{ .press, .press, .press, .repeat, .repeat, .repeat, .release, .release, .release };
            try std.testing.expect(self.count < expected.len);
            try std.testing.expectEqualStrings(expected[self.count], k.text);
            try std.testing.expectEqual(actions[self.count], k.action);
            self.count += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const source =
        \\xkb_keymap {
        \\  xkb_keycodes { include "evdev" };
        \\  xkb_types { include "complete" };
        \\  xkb_compatibility { include "complete" };
        \\  xkb_symbols {
        \\    include "pc+us"
        \\    replace key <AC01> { type="TWO_LEVEL", [ {a, b}, {C, D} ] };
        \\    replace key <AC02> { type="TWO_LEVEL", [ {e, f, g, h, i}, {G, H} ] };
        \\  };
        \\};
    ;
    const fd = c.memfd_create("keymap", c.MFD_CLOEXEC);
    if (fd < 0) return error.KeymapFile;
    defer _ = c.close(fd);
    const size = source.len + 1;
    try std.testing.expectEqual(@as(isize, size), c.write(fd, source.ptr, size));
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    defer wl.seats.deinit(alloc);
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 2 };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    defer a.keyboard.deinit();
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2 };
    defer b.keyboard.deinit();
    for ([_]*Seat{ &a, &b }) |seat| {
        try wl.seats.append(alloc, seat);
        seat.keyboard.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
        try seat.keyboard.loadMap(&wl, fd, size);
        seat.keyboard.focus = &win;
    }
    b.keyboard.setMods(b.keyboard.modifiers.shift, 0, 0, 0);
    try a.keyboard.send(&a, c.KEY_A, .press, 1);
    try b.keyboard.send(&b, c.KEY_A, .press, 1);
    try a.keyboard.send(&a, c.KEY_S, .press, 1);
    try a.keyboard.send(&a, c.KEY_S, .repeat, 1);
    a.keyboard.setMods(a.keyboard.modifiers.shift, 0, 0, 0);
    try a.keyboard.send(&a, c.KEY_A, .repeat, 1);
    try a.keyboard.send(&a, c.KEY_S, .repeat, 1);
    try a.keyboard.send(&a, c.KEY_A, .release, 1);
    b.keyboard.setMods(0, 0, 0, 0);
    b.keyboard.deinit();
    a.keyboard.blur(true);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(9, output.count);

    // Alternate maps of identical length from the same file. A restored
    // keyboard must use the current chord, not its last shifted state.
    const kb = &a.keyboard;
    const long_offset = (std.mem.find(u8, source, "{e, f, g, h, i}") orelse unreachable) + 1;
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "z", 1, @intCast(long_offset)));
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("zfghi", (try kb.report(kb.lookup(kb.state.?, c.KEY_S), .press)).text);
    kb.setMods(kb.modifiers.shift, 0, 0, 0);
    try std.testing.expectEqualStrings("GH", (try kb.report(kb.lookup(kb.state.?, c.KEY_S), .repeat)).text);
    kb.setMods(0, 0, 0, 0);
    try std.testing.expectEqualStrings("zfghi", (try kb.report(kb.lookup(kb.state.?, c.KEY_S), .release)).text);
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "e", 1, @intCast(long_offset)));
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("efghi", (try kb.report(kb.lookup(kb.state.?, c.KEY_S), .repeat)).text);
    const offset = (std.mem.find(u8, source, "{a, b}") orelse unreachable) + 1;
    kb.setMods(kb.modifiers.shift, 0, 0, 0);
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "x", 1, @intCast(offset)));
    try kb.loadMap(&wl, fd, size);
    kb.setMods(0, 0, 0, 0);
    try std.testing.expectEqualStrings("xb", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "a", 1, @intCast(offset)));
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("ab", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
    // A failed read into the reusable staging space must not corrupt either
    // saved map, even if it has the right length and an identical prefix.
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "!", 1, size - 1));
    try std.testing.expectError(error.InvalidWaylandKeymap, kb.loadMap(&wl, fd, size));
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "\x00", 1, size - 1));
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "x", 1, @intCast(offset)));
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("xb", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
    try std.testing.expectEqual(1, std.os.linux.pwrite(fd, "a", 1, @intCast(offset)));
    try kb.loadMap(&wl, fd, size);
    // A mapping gap is not a focus change. Restore both a nonzero chord
    // supplied in raw mode and a later zero mask on the same keyboard.
    const shift = kb.modifiers.shift;
    try kb.installMap(null);
    kb.setMods(shift, 0, 0, 0);
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("CD", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
    try kb.installMap(null);
    kb.setMods(0, 0, 0, 0);
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("ab", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);

    // An immutable map survives closing its descriptor and alternating
    // with a same-sized mutable file. Its restored state must not retain
    // the old Shift level or confuse the two files' identically sized keys.
    const fixed = c.memfd_create("sealed-keymap", c.MFD_CLOEXEC | c.MFD_ALLOW_SEALING);
    if (fixed < 0) return error.KeymapFile;
    {
        defer _ = c.close(fixed);
        try std.testing.expectEqual(@as(isize, size), c.write(fixed, source.ptr, size));
        try std.testing.expectEqual(1, std.os.linux.pwrite(fixed, "z", 1, @intCast(offset)));
        try std.testing.expectEqual(0, c.fcntl(fixed, c.F_ADD_SEALS, @as(c_int, c.F_SEAL_WRITE | c.F_SEAL_SHRINK)));
        try kb.loadMap(&wl, fixed, size);
        kb.setMods(shift, 0, 0, 0);
        try kb.loadMap(&wl, fixed, size);
        try std.testing.expectEqualStrings("CD", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
        try kb.loadMap(&wl, fd, size);
        kb.setMods(0, 0, 0, 0);
        try kb.loadMap(&wl, fixed, size);
    }
    try std.testing.expectEqualStrings("zb", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
    try kb.loadMap(&wl, fd, size);
    try std.testing.expectEqualStrings("ab", (try kb.report(kb.lookup(kb.state.?, c.KEY_A), .repeat)).text);
}

test "a remapped held modifier still participates in a second modifier's release" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const k = ev.key.input;
            if (k.action != .release) return;
            const expected = [_]bool{ false, true, true, false };
            try std.testing.expect(self.count < expected.len);
            try std.testing.expectEqual(expected[self.count], k.mods.ctrl);
            self.count += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    defer kb.deinit();
    kb.focus = &win;
    try kb.installMap(map);
    try kb.send(&seat, c.KEY_LEFTCTRL, .press, 1);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 0);
    try kb.installMap(null); // Synthesize the old map's release, not a physical key-up.
    try kb.installMap(map);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .press, 1);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .release, 1);
    try kb.installMap(null);
    try kb.send(&seat, c.KEY_LEFTCTRL, .release, 1);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .press, 1);
    try kb.installMap(map);
    try kb.send(&seat, c.KEY_LEFTCTRL, .press, 1);
    try kb.send(&seat, c.KEY_LEFTCTRL, .release, 1);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .release, 1);
    kb.setMods(0, 0, 0, 0);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .press, 1);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 0);
    try kb.send(&seat, c.KEY_RIGHTCTRL, .release, 1);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.count);
}

test "partial virtual modifier masks do not add Alt to a key or keep it down on release" {
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return error.XkbState;
    var keyboard: Keyboard = .{ .state = state, .modifiers = Masks.init(map) };
    defer keyboard.deinit();
    // Model a virtual Alt that requires Shift in addition to Mod1. A
    // Shift-only level consumes Shift, not the composite modifier.
    const shift = keyboard.modifiers.shift;
    const mod1 = keyboard.modifiers.alt;
    const alt = @as(u32, 1) << @intCast(c.xkb_keymap_mod_get_index(map, c.XKB_VMOD_NAME_ALT));
    const num = @as(u32, 1) << @intCast(c.xkb_keymap_mod_get_index(map, c.XKB_VMOD_NAME_NUM));
    keyboard.setMods(mod1, alt, num, 0);
    const keypad = try keyboard.report(keyboard.lookup(state, c.KEY_KP7), .press);
    try std.testing.expectEqualStrings("7", keypad.text);
    try std.testing.expect(keypad.mods.num_lock and keypad.consumed.num_lock);
    try std.testing.expect((try keyboard.report(keyboard.lookup(state, c.KEY_LEFTALT), .release)).mods.alt);
    keyboard.modifiers.alt |= shift;
    keyboard.setMods(0, shift, 0, 0);
    const letter = try keyboard.report(keyboard.lookup(state, c.KEY_A), .press);
    try std.testing.expectEqualStrings("A", letter.text);
    try std.testing.expect(letter.mods.shift and !letter.mods.alt and !letter.consumed.alt);
    keyboard.setMods(mod1, shift, 0, 0);
    const chord = try keyboard.report(keyboard.lookup(state, c.KEY_A), .press);
    try std.testing.expect(chord.mods.alt and !chord.consumed.alt);
    const release = try keyboard.report(keyboard.lookup(state, c.KEY_LEFTALT), .release);
    try std.testing.expect(release.mods.shift and !release.mods.alt);
}

test "a shifted modifier on a writing key keeps the chord active" {
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const source =
        \\xkb_keymap {
        \\  xkb_keycodes { include "evdev" };
        \\  xkb_types { include "complete" };
        \\  xkb_compatibility { include "complete" };
        \\  xkb_symbols {
        \\    include "pc+us"
        \\    replace key <AC01> { type="TWO_LEVEL", [ a, Control_R ] };
        \\    replace key <AC02> { type="TWO_LEVEL", [ Control_R, s ] };
        \\    replace key <AC03> { type="TWO_LEVEL", [ Control_R, Alt_R ] };
        \\  };
        \\};
    ;
    const map = c.xkb_keymap_new_from_buffer(ctx, source.ptr, source.len, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return error.XkbState;
    var keyboard: Keyboard = .{ .state = state, .modifiers = Masks.init(map) };
    defer keyboard.deinit();
    keyboard.setMods(keyboard.modifiers.shift, 0, 0, 0);
    const held = keyboard.lookup(state, c.KEY_A);
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_Control_R), held.sym);
    const repeated = try keyboard.report(held, .repeat);
    try std.testing.expect(repeated.mods.shift and !repeated.mods.ctrl);
    try std.testing.expect((try keyboard.report(held, .press)).mods.ctrl);
    try keyboard.held.append(alloc, held.*);
    keyboard.setMods(keyboard.modifiers.ctrl, 0, 0, 0);
    const left = keyboard.lookup(state, c.KEY_LEFTCTRL);
    try std.testing.expect((try keyboard.report(left, .release)).mods.ctrl);
    keyboard.held.clearRetainingCapacity();
    try std.testing.expect(!(try keyboard.report(held, .release)).mods.ctrl);
    keyboard.setMods(keyboard.modifiers.shift, 0, 0, 0);
    const writing = keyboard.lookup(state, c.KEY_S);
    try std.testing.expectEqual('s', writing.sym);
    try keyboard.held.append(alloc, writing.*);
    const alt = try keyboard.report(keyboard.lookup(state, c.KEY_D), .press);
    try std.testing.expect(alt.mods.alt and !alt.mods.ctrl);
    keyboard.setMods(keyboard.modifiers.ctrl, 0, 0, 0);
    try std.testing.expect(!(try keyboard.report(left, .release)).mods.ctrl);
}

test "post-enter modifiers snapshot inherited writing levels even after a pointer-only modifier event" {
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const source =
        \\xkb_keymap {
        \\  xkb_keycodes { include "evdev" };
        \\  xkb_types { include "complete" };
        \\  xkb_compatibility { include "complete" };
        \\  xkb_symbols {
        \\    include "pc+us"
        \\    replace key <AC01> { type="TWO_LEVEL", [ a, Control_R ] };
        \\    replace key <AC02> { type="TWO_LEVEL", [ Control_R, s ] };
        \\    replace key <AC03> { type="TWO_LEVEL", [ Alt_L, Meta_L ] };
        \\  };
        \\};
    ;
    const map = c.xkb_keymap_new_from_buffer(ctx, source.ptr, source.len, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    defer wl.windows.deinit(alloc);
    var win: Wayland.Window = .{ .wl = &wl, .user = undefined, .handler = undefined, .surface = @ptrCast(&wl), .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    try wl.windows.append(alloc, &win);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    const state = c.xkb_state_new(map) orelse return error.XkbState;
    kb.state = state;
    kb.modifiers = Masks.init(map);
    defer kb.deinit();
    defer kb.focus = null;
    const chord = kb.modifiers.shift | kb.modifiers.ctrl | kb.modifiers.alt;
    modifiersChanged(&seat, null, 1, chord, 0, 0, 0);
    var down = [_]u32{ c.KEY_A, c.KEY_S, c.KEY_D };
    var keys: c.struct_wl_array = .{ .size = @sizeOf(@TypeOf(down)), .data = &down };
    enter(&seat, null, 2, win.surface, &keys);
    if (wl.failure) |err| return err;
    modifiersChanged(&seat, null, 3, chord, 0, 0, 0);
    modifiersChanged(&seat, null, 4, kb.modifiers.ctrl | kb.modifiers.alt, 0, 0, 0);
    // Shifted Alt is spelled Meta, but an inherited one must still keep
    // Alt (not Super) down on another physical Alt's key-up.
    const alt = kb.lookup(state, c.KEY_LEFTALT);
    try std.testing.expect((try kb.report(alt, .release)).mods.alt);
    try kb.send(&seat, c.KEY_D, .release, 1);
    try std.testing.expect(!(try kb.report(alt, .release)).mods.alt);
    const left = kb.lookup(state, c.KEY_LEFTCTRL);
    try std.testing.expect((try kb.report(left, .release)).mods.ctrl);
    try kb.send(&seat, c.KEY_A, .release, 1);
    try std.testing.expect(!(try kb.report(left, .release)).mods.ctrl);

    // If a map arrives between enter and modifiers, the unshifted S
    // is not the inherited Ctrl. Releasing S must leave A's Ctrl down.
    leave(&seat, null, 5, win.surface);
    enter(&seat, null, 6, win.surface, &keys);
    try kb.installMap(map);
    modifiersChanged(&seat, null, 7, chord, 0, 0, 0);
    try kb.send(&seat, c.KEY_S, .release, 1);
    const ctrl = kb.lookup(kb.state.?, c.KEY_LEFTCTRL);
    try std.testing.expect((try kb.report(ctrl, .release)).mods.ctrl);
    try kb.send(&seat, c.KEY_A, .release, 1);
    try std.testing.expect(!(try kb.report(ctrl, .release)).mods.ctrl);
    if (wl.failure) |err| return err;
}

test "layout switches keep the original key identity for physical and focus-loss releases" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const k = ev.key.input;
            const expected = if (self.count < 2) @as(u32, 'y') else 'z';
            try std.testing.expectEqual(expected, k.base);
            try std.testing.expectEqual(expected, k.sym);
            try std.testing.expectEqual(expected, k.text[0]);
            try std.testing.expectEqual(if (self.count % 2 == 0) Action.press else Action.release, k.action);
            try std.testing.expectEqual(self.count == 1, k.mods.ctrl);
            self.count += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us,de" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    defer kb.deinit();
    kb.focus = &win;
    try kb.installMap(map);
    try kb.send(&seat, c.KEY_Y, .press, 1);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 1);
    try kb.send(&seat, c.KEY_Y, .release, 1);
    kb.setMods(0, 0, 0, 1);
    try kb.send(&seat, c.KEY_Y, .press, 1);
    kb.setMods(0, 0, 0, 0);
    leave(&seat, null, 1, win.surface);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.count);
}

test "modified keys use the active layout's base symbol without translating Ctrl to C0" {
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(context);
    const names: c.struct_xkb_rule_names = .{ .rules = "evdev", .model = "pc105", .layout = "us,de" };
    const map = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const state = c.xkb_state_new(map) orelse return error.XkbState;
    defer c.xkb_state_unref(state);
    var keyboard: Keyboard = .{ .state = state, .modifiers = Masks.init(map) };
    // A typing key and a cursor key can occupy the same cache slot.
    try std.testing.expectEqual('z', keyboard.lookup(state, c.KEY_Z).sym);
    try std.testing.expectEqual(@as(u32, c.XKB_KEY_Down), keyboard.lookup(state, c.KEY_DOWN).sym);
    try std.testing.expectEqual('z', keyboard.lookup(state, c.KEY_Z).sym);
    try std.testing.expectEqual('y', keyboard.lookup(state, c.KEY_Y).base);
    keyboard.setMods(keyboard.modifiers.ctrl | keyboard.modifiers.shift, 0, 0, 1);
    const shifted = keyboard.lookup(state, c.KEY_Y);
    try std.testing.expectEqual('z', shifted.base);
    try std.testing.expectEqualStrings("Z", shifted.utf8[0..shifted.len]);
    try std.testing.expect(keyboard.mods.ctrl and keyboard.mods.shift);
    const scan = c.KEY_Y + 8;
    try std.testing.expectEqual(@as(u32, 'z'), baseSymbol(state, map, scan));
    var buf: [5]u8 = undefined;
    try std.testing.expectEqualStrings("Z", printable(c.xkb_state_key_get_one_sym(state, scan), &buf));
    try std.testing.expectEqualStrings("", printable(c.XKB_KEY_Return, &buf));
    keyboard.setMods(0, 0, 0, 1);
    try std.testing.expectEqual('z', keyboard.lookup(state, c.KEY_Y).sym);
    keyboard.setMods(keyboard.modifiers.shift, 0, 0, 1);
    try std.testing.expectEqual('Z', keyboard.lookup(state, c.KEY_Y).sym);
    keyboard.setMods(keyboard.modifiers.shift, 0, 0, 0);
    try std.testing.expectEqual('Y', keyboard.lookup(state, c.KEY_Y).sym);
    keyboard.setMods(keyboard.modifiers.shift, 0, keyboard.modifiers.caps_lock, 0);
    try std.testing.expectEqual('y', keyboard.lookup(state, c.KEY_Y).sym);
    keyboard.setMods(0, keyboard.modifiers.shift, 0, 0);
    try std.testing.expectEqual('Y', keyboard.lookup(state, c.KEY_Y).sym);
    keyboard.setMods(0, 0, 0, 0);
    try std.testing.expectEqual('y', keyboard.lookup(state, c.KEY_Y).sym);
}

test "compose consumes press, repeat and release and commits the complete mapped string once" {
    const expected = "A custom compose sequence longer than sixty-four bytes must not be truncated.";
    const rules = "<apostrophe> <e> : \"" ++ expected ++ "\"\n";
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(context);
    const names: c.struct_xkb_rule_names = .{ .rules = "evdev", .model = "pc105", .layout = "us" };
    const map = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const table = c.xkb_compose_table_new_from_buffer(context, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var keyboard: Keyboard = .{ .state = c.xkb_state_new(map) orelse return error.XkbState };
    defer keyboard.deinit();
    keyboard.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    var count: usize = 0;
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = undefined;
    win.wl = &wl;
    win.user = &count;
    win.handler = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const n: *usize = @ptrCast(@alignCast(user));
            try std.testing.expect(ev == .commit);
            try std.testing.expectEqualStrings(expected, ev.commit);
            n.* += 1;
        }
    }.event;
    var seat: Seat = undefined;
    keyboard.focus = &win;
    defer keyboard.focus = null;
    // Run twice: a cached key must still advance compose on every press.
    for (0..2) |i| {
        for ([_]u32{ c.KEY_APOSTROPHE, c.KEY_E }) |code| {
            try keyboard.send(&seat, code, .press, 1);
            if (code == c.KEY_APOSTROPHE) {
                const extended = @max(c.KEY_CNT, c.xkb_keymap_max_keycode(map) + 1);
                for ([_]u32{ c.KEY_RESERVED, extended }) |unmapped| {
                    try keyboard.send(&seat, unmapped, .press, 1);
                    try keyboard.send(&seat, unmapped, .release, 1);
                }
            }
            try keyboard.send(&seat, code, .repeat, 1);
            try keyboard.send(&seat, code, .release, 1);
        }
        if (wl.failure) |err| return err;
        try std.testing.expectEqual(i + 1, count);
    }
}

test "a keysym-only compose result gets a matched release and leaves the terminating key intact" {
    const Output = struct {
        n: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            if (ev == .commit) {
                try std.testing.expectEqual(12, self.n);
                try std.testing.expectEqualStrings("explicit", ev.commit);
                self.n += 1;
                return;
            }
            const k = ev.key.input;
            const syms = [_]u32{ c.XKB_KEY_Left, 'e', c.XKB_KEY_Left, c.XKB_KEY_Delete, c.XKB_KEY_BackSpace, c.XKB_KEY_KP_7 };
            const sym = syms[self.n / 2];
            try std.testing.expectEqual(sym, k.sym);
            try std.testing.expectEqual(sym, k.base);
            try std.testing.expectEqualStrings(if (sym == 'e') "e" else if (sym == c.XKB_KEY_KP_7) "7" else "", k.text);
            try std.testing.expectEqual(if (self.n % 2 == 0) Action.press else Action.release, k.action);
            self.n += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const rules =
        \\<apostrophe> <e> : Left
        \\<apostrophe> <d> : Delete
        \\<apostrophe> <b> : BackSpace
        \\<apostrophe> <s> : KP_7
        \\<apostrophe> <a> : "explicit" Delete
        \\
    ;
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    defer kb.deinit();
    try kb.installMap(map);
    kb.focus = &win;
    try kb.send(&seat, c.KEY_APOSTROPHE, .press, 1);
    try kb.send(&seat, c.KEY_APOSTROPHE, .release, 1);
    try kb.send(&seat, c.KEY_E, .press, 1);
    try kb.send(&seat, c.KEY_E, .repeat, 1);
    try kb.send(&seat, c.KEY_E, .release, 1);
    try kb.send(&seat, c.KEY_E, .press, 1);
    try kb.send(&seat, c.KEY_E, .release, 1);
    // The ordinary e just missed in the idle compose state. It must still
    // complete the next sequence and produce a matched Left release.
    try kb.send(&seat, c.KEY_APOSTROPHE, .press, 1);
    try kb.send(&seat, c.KEY_APOSTROPHE, .release, 1);
    try kb.send(&seat, c.KEY_E, .press, 1);
    try kb.send(&seat, c.KEY_E, .release, 1);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(6, output.n);
    for ([_]u32{ c.KEY_D, c.KEY_B, c.KEY_S, c.KEY_A }) |code| {
        try kb.send(&seat, c.KEY_APOSTROPHE, .press, 1);
        try kb.send(&seat, c.KEY_APOSTROPHE, .release, 1);
        try kb.send(&seat, code, .press, 1);
        try kb.send(&seat, code, .release, 1);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(13, output.n);
}

test "compositor repeat hands back to the timer but cannot interrupt compose or restart a released key" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev == .focus) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.count) {
                0, 4, 12, 14 => try std.testing.expectEqual(Action.press, ev.key.input.action),
                1 => try std.testing.expectEqual(Action.repeat, ev.key.input.action),
                2, 15 => try std.testing.expectEqualStrings("é", ev.commit),
                3, 5, 10, 11, 13, 16 => try std.testing.expectEqual(Action.release, ev.key.input.action),
                6, 7 => try std.testing.expectEqual(Action.press, ev.key.input.action),
                8, 9 => {
                    try std.testing.expectEqual(Action.repeat, ev.key.input.action);
                    try std.testing.expectEqualStrings("a", ev.key.input.text);
                },
                else => return error.ExtraKey,
            }
            self.count += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const map = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "us" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = ep, .xkb = ctx };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const kb = &seat.keyboard;
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    defer kb.deinit();
    try kb.installMap(map);
    kb.focus = &win;
    repeatInfo(&seat, null, 0, 0);
    try kb.send(&seat, c.KEY_A, .press, 1);
    try kb.send(&seat, c.KEY_A, .repeat, 1);
    repeatInfo(&seat, null, 2, 60_000);
    try kb.syncRepeat();
    var spec: c.struct_itimerspec = undefined;
    if (c.timerfd_gettime(kb.timer.fd, &spec) < 0) return error.KeyRepeatTimer;
    try std.testing.expectEqual(0, spec.it_value.tv_sec);
    try std.testing.expectEqual(500 * std.time.ns_per_ms, spec.it_interval.tv_nsec);
    repeatInfo(&seat, null, 0, 0);
    try kb.send(&seat, c.KEY_APOSTROPHE, .press, 1);
    try kb.send(&seat, c.KEY_APOSTROPHE, .release, 1);
    try kb.send(&seat, c.KEY_A, .repeat, 1);
    try kb.send(&seat, c.KEY_E, .press, 1);
    try kb.send(&seat, c.KEY_E, .release, 1);
    // Even after commit, a late repeated event for the old press must
    // not inject an 'a' or rearm a timer when repeat_info changes.
    try kb.send(&seat, c.KEY_A, .repeat, 1);
    repeatInfo(&seat, null, 2, 60_000);
    try kb.syncRepeat();
    try std.testing.expect(!kb.timer_armed);
    try kb.send(&seat, c.KEY_A, .release, 1);
    repeatInfo(&seat, null, 0, 0);
    try kb.send(&seat, c.KEY_A, .press, 1);
    try kb.send(&seat, c.KEY_A, .release, 1);
    repeatInfo(&seat, null, 2, 60_000);
    try kb.syncRepeat();
    try std.testing.expect(!kb.timer_armed);
    // The compositor repeated A while both A and B were down. Force
    // the first client expiration without sleeping and check its text.
    repeatInfo(&seat, null, 0, 0);
    try kb.send(&seat, c.KEY_A, .press, 1);
    try kb.send(&seat, c.KEY_B, .press, 1);
    try kb.send(&seat, c.KEY_A, .repeat, 1);
    repeatInfo(&seat, null, 2, 60_000);
    kb.repeat_at = 1;
    try kb.syncRepeat();
    var event: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 1000));
    try kb.repeat();
    try kb.send(&seat, c.KEY_A, .release, 1);
    try kb.send(&seat, c.KEY_B, .release, 1);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(12, output.count);
    repeatInfo(&seat, null, 0, 0);
    try kb.send(&seat, c.KEY_A, .press, 1);
    kb.interrupt(); // A matching IME transaction took over.
    try kb.send(&seat, c.KEY_A, .repeat, 1);
    repeatInfo(&seat, null, 2, 60_000);
    try kb.syncRepeat();
    try std.testing.expect(!kb.timer_armed);
    try kb.send(&seat, c.KEY_A, .release, 1);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(14, output.count);

    // A modifier pressed partway through a sequence is ignored by XKB
    // compose but has a matching Kitty key-up. A compositor repeat after
    // the commit must not reintroduce the old chord.
    repeatInfo(&seat, null, 0, 0);
    try kb.send(&seat, c.KEY_APOSTROPHE, .press, 1);
    try kb.send(&seat, c.KEY_APOSTROPHE, .release, 1);
    try kb.send(&seat, c.KEY_LEFTCTRL, .press, 1);
    kb.setMods(kb.modifiers.ctrl, 0, 0, 0);
    try kb.send(&seat, c.KEY_E, .press, 1);
    try kb.send(&seat, c.KEY_E, .release, 1);
    try kb.send(&seat, c.KEY_LEFTCTRL, .repeat, 1);
    try kb.send(&seat, c.KEY_LEFTCTRL, .release, 1);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(17, output.count);
}

test "held keys do not leak across focus and repeat hands over to the compositor" {
    const Output = struct {
        win: *Wayland.Window,
        seat: *Seat,
        focused: bool = false,
        count: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (ev) {
                .focus => |focused| {
                    try std.testing.expect(focused != self.focused);
                    self.focused = focused;
                },
                .key => |event_key| {
                    try std.testing.expect(event_key.shortcuts == &self.seat.keyboard.shortcuts);
                    const k = event_key.input;
                    try std.testing.expect(self.focused);
                    // Only compositor repeats (4) carry a fresh input serial.
                    const synthetic = self.count == 1 or self.count == 2 or self.count == 7 or self.count == 9;
                    try std.testing.expectEqual(if (synthetic) null else self.seat, self.win.seat);
                    try std.testing.expectEqual(@as(u32, c.KEY_A), k.code);
                    const shifted = self.count == 4;
                    try std.testing.expectEqualStrings(if (shifted) "A" else if (self.count >= 10) "q" else "a", k.text);
                    try std.testing.expectEqual(shifted, k.mods.shift);
                    try std.testing.expectEqual(shifted, k.consumed.shift);
                    const expected: Action = switch (self.count) {
                        0, 6, 8, 10 => .press,
                        1...4 => .repeat,
                        5, 7, 9, 11 => .release,
                        else => return error.ExtraKey,
                    };
                    try std.testing.expectEqual(expected, k.action);
                    try std.testing.expectEqual(@as(u32, if (self.count == 2) 2 else 1), k.count);
                    self.count += k.count;
                },
                else => return error.UnexpectedEvent,
            }
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const names: c.struct_xkb_rule_names = .{ .rules = "evdev", .model = "pc105", .layout = "us" };
    const map = c.xkb_keymap_new_from_names(ctx, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(map);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = undefined;
    wl.failure = null;
    wl.windows = .empty;
    wl.generation = 0;
    defer wl.windows.deinit(alloc);
    wl.epfd = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (wl.epfd < 0) return error.WaylandEpoll;
    defer _ = c.close(wl.epfd);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var win: Wayland.Window = undefined;
    var output: Output = .{ .seat = &seat, .win = &win };
    win = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = @ptrCast(&win), .xdg = undefined, .toplevel = undefined };
    try wl.windows.append(alloc, &win);
    const kb = &seat.keyboard;
    defer kb.deinit();
    kb.state = c.xkb_state_new(map) orelse return error.XkbState;
    kb.modifiers = Masks.init(map);
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    var held: u32 = c.KEY_B;
    var keys: c.struct_wl_array = .{ .size = @sizeOf(u32), .data = &held };
    enter(&seat, null, 1, win.surface, &keys);
    key(&seat, null, 2, 0, held, c.WL_KEYBOARD_KEY_STATE_REPEATED);
    key(&seat, null, 3, 0, held, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try std.testing.expect(output.focused and output.count == 0);
    repeatInfo(&seat, null, 1, 60_000);
    key(&seat, null, 4, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    // Simulate a key held for the entire delay without sleeping.
    kb.repeat_at -= kb.delay_ns;
    try kb.syncRepeat();
    try std.testing.expectEqual(@as(u32, c.KEY_A), kb.repeating.?);
    // The first expiration is pending when repeat_info arrives. Rearming
    // must not throw it away and delay this key by another interval.
    var ready: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(wl.epfd, &ready, 1, 1000));
    repeatInfo(&seat, null, 2, 60_000);
    try kb.syncRepeat();
    try std.testing.expectEqual(1, c.epoll_wait(wl.epfd, &ready, 1, 100));
    try kb.repeat();
    try std.testing.expectEqual(2, output.count);
    try kb.send(null, c.KEY_A, .repeat, 2);
    // Once repeating, changing the initial delay must not restart it.
    repeatInfo(&seat, null, 10, 60_000);
    try kb.syncRepeat();
    var spec: c.struct_itimerspec = undefined;
    if (c.timerfd_gettime(kb.timer.fd, &spec) < 0) return error.KeyRepeatTimer;
    try std.testing.expectEqual(100 * std.time.ns_per_ms, spec.it_interval.tv_nsec);
    try std.testing.expectEqual(0, spec.it_value.tv_sec);
    repeatInfo(&seat, null, 0, 0);
    try kb.syncRepeat();
    if (c.timerfd_gettime(kb.timer.fd, &spec) < 0) return error.KeyRepeatTimer;
    try std.testing.expect(kb.repeating == null and spec.it_value.tv_sec == 0 and spec.it_value.tv_nsec == 0);
    modifiersChanged(&seat, null, 5, kb.modifiers.shift, 0, 0, 0);
    key(&seat, null, 5, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_REPEATED);
    modifiersChanged(&seat, null, 6, 0, 0, 0, 0);
    key(&seat, null, 6, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    var other: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2 };
    other.keyboard.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    defer other.keyboard.deinit();
    enter(&other, null, 7, win.surface, &keys);
    repeatInfo(&seat, null, 20, 60_000);
    key(&seat, null, 8, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try kb.syncRepeat();
    leave(&seat, null, 9, win.surface);
    try std.testing.expect(kb.repeating == null and output.focused);
    if (c.timerfd_gettime(kb.timer.fd, &spec) < 0) return error.KeyRepeatTimer;
    try std.testing.expect(spec.it_value.tv_sec == 0 and spec.it_value.tv_nsec == 0);
    try std.testing.expectEqual(8, output.count);
    // A keymap change need not be preceded by a leave. The client that
    // saw A down must not get Q up or Q repeats from the same press.
    enter(&seat, null, 10, win.surface, &keys);
    key(&seat, null, 11, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    const azerty = c.xkb_keymap_new_from_names(ctx, &.{ .rules = "evdev", .model = "pc105", .layout = "fr" }, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbKeymap;
    defer c.xkb_keymap_unref(azerty);
    try kb.installMap(azerty);
    try kb.syncRepeat();
    try std.testing.expect(kb.repeating == null and output.count == 10);
    if (c.timerfd_gettime(kb.timer.fd, &spec) < 0) return error.KeyRepeatTimer;
    try std.testing.expect(spec.it_value.tv_sec == 0 and spec.it_value.tv_nsec == 0);
    repeatInfo(&seat, null, 0, 0);
    key(&seat, null, 12, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_REPEATED);
    key(&seat, null, 13, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    try std.testing.expectEqual(10, output.count);
    key(&seat, null, 14, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    key(&seat, null, 15, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    // Raw keycodes during a mapping gap cannot use the old layout or
    // generate an unmatched release once the mapping is restored.
    modifiersChanged(&seat, null, 15, kb.modifiers.shift, 0, 0, 0);
    const fd = c.memfd_create("no-keymap", c.MFD_CLOEXEC);
    if (fd < 0) return error.KeymapFile;
    keymap(&seat, null, c.WL_KEYBOARD_KEYMAP_FORMAT_NO_KEYMAP, fd, 0);
    if (wl.failure) |err| return err;
    try std.testing.expect(output.focused and !kb.mods.shift);
    key(&seat, null, 15, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_PRESSED);
    try kb.installMap(azerty);
    try std.testing.expect(kb.mods.shift);
    key(&seat, null, 15, 0, c.KEY_A, c.WL_KEYBOARD_KEY_STATE_RELEASED);
    leave(&seat, null, 16, win.surface);
    // The target disappeared locally before a queued enter/modifiers/leave.
    enter(&seat, null, 17, null, &keys);
    modifiersChanged(&seat, null, 18, kb.modifiers.shift, 0, 0, 1);
    try std.testing.expect(kb.mods.shift);
    leave(&seat, null, 19, null);
    try std.testing.expect(!kb.mods.shift and kb.group == 0);
    other.keyboard.deinit();
    try std.testing.expect(!output.focused and win.seat == null);
    try std.testing.expectEqual(12, output.count);
    if (wl.failure) |err| return err;
}
