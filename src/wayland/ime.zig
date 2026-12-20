//! text-input-v3 state belongs to the seat. The compositor's enter/leave
//! events, rather than wl_keyboard ordering, determine its target window.
const std = @import("std");
const c = @import("c");
const Wayland = @import("../wayland.zig");
const Seat = @import("seat.zig");
const Ime = @This();
const alloc = std.heap.c_allocator;

proxy: ?*c.struct_zwp_text_input_v3 = null,
focus: ?*Wayland.Window = null,
serial: u32 = 0,
enabled: bool = false,
stale: bool = false,
submitted_rect: ?Rect = null,
// Only one preedit can be shown at the caret. Keep the other seats'
// applied strings in recency order, separate from their pending edits.
previous: ?*Ime = null,
current: std.ArrayList(u8) = .empty,
// Accepting a segment can leave the rest of the composition in place.
current_start: usize = 0,
current_cursor: [2]i32 = .{ 0, 0 },
// Keep replacements outside the applied range until done. Other seats
// can still reveal it, and a pending commit can borrow its prefix.
staged_start: usize = 0,
staged_len: usize = 0,
pending_cursor: [2]i32 = .{ 0, 0 },
commit: std.ArrayList(u8) = .empty,
commit_current: usize = 0,

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 1,
    height: i32 = 1,

    pub fn fromPixels(x: i32, y: i32, w: i32, h: i32, mapping: Wayland.Window.Mapping) Rect {
        const horizontal = axis(x, w, mapping.logical.width, mapping.buffer.width);
        const vertical = axis(y, h, mapping.logical.height, mapping.buffer.height);
        return .{ .x = horizontal.start, .y = vertical.start, .width = horizontal.length, .height = vertical.length };
    }

    pub fn axis(pos: i32, len: i32, logical: i32, buffer: i32) struct { start: i32, length: i32 } {
        if (logical == buffer) return .{ .start = pos, .length = @max(1, len) };
        const start = @divFloor(@as(i64, pos) * logical, buffer);
        const end = -@divFloor(-(@as(i64, pos) + len) * logical, buffer);
        return .{ .start = std.math.lossyCast(i32, start), .length = std.math.lossyCast(i32, @max(1, end - start)) };
    }
};

pub fn init(self: *Ime, seat: *Seat) !void {
    self.proxy = c.zwp_text_input_manager_v3_get_text_input(seat.wl.text_manager, seat.proxy) orelse return error.WaylandTextInput;
    errdefer self.deinit();
    try Wayland.listen(c.zwp_text_input_v3_add_listener(self.proxy, &listener, seat));
}

pub fn deinit(self: *Ime) void {
    self.unfocus(true);
    if (self.proxy) |proxy| c.zwp_text_input_v3_destroy(proxy);
    self.current.deinit(alloc);
    self.commit.deinit(alloc);
    self.* = .{};
}

fn submit(self: *Ime) void {
    c.zwp_text_input_v3_commit(self.proxy);
    self.serial +%= 1;
}

pub fn update(self: *Ime) void {
    if (self.stale) return;
    const rect = self.focus.?.rect;
    self.submitted_rect = rect;
    c.zwp_text_input_v3_set_cursor_rectangle(self.proxy, rect.x, rect.y, rect.width, rect.height);
    self.submit();
}

fn reset(self: *Ime) void {
    self.staged_start = 0;
    self.staged_len = 0;
    self.pending_cursor = .{ 0, 0 };
    self.commit.clearRetainingCapacity();
    self.commit_current = 0;
}

fn disable(self: *Ime) void {
    c.zwp_text_input_v3_disable(self.proxy);
    self.submit();
    self.enabled = false;
}

pub fn detach(self: *Ime) void {
    // Closing the focused surface locally, before a compositor leave.
    self.disable();
    self.unfocus(false);
}

fn applied(self: *const Ime) []const u8 {
    return self.current.items[self.current_start..];
}

fn applyPreedit(self: *Ime) void {
    self.current_start = self.staged_start;
    self.current.items.len = self.staged_start + self.staged_len;
    self.current_cursor = self.pending_cursor;
}

fn clearPreedit(self: *Ime, win: *Wayland.Window) bool {
    if (self.current.items.len == 0) return false;
    var link = &win.preedit_owner;
    while (link.* != self) link = &link.*.?.previous;
    link.* = self.previous;
    self.previous = null;
    return link == &win.preedit_owner;
}

fn showPreedit(win: *Wayland.Window) void {
    win.emit(.{ .preedit = if (win.preedit_owner) |owner|
        .{ .text = owner.applied(), .cursor = owner.current_cursor }
    else
        .{} });
}

fn unfocus(self: *Ime, notify: bool) void {
    const win = self.focus orelse return;
    self.focus = null;
    const visible = self.clearPreedit(win);
    self.current.clearRetainingCapacity();
    self.current_start = 0;
    if (visible and notify) showPreedit(win);
    self.stale = false;
    self.submitted_rect = null;
    self.reset();
}

const listener: c.struct_zwp_text_input_v3_listener = .{
    .enter = enter,
    .leave = leave,
    .preedit_string = preeditString,
    .commit_string = commitString,
    .delete_surrounding_text = deleteSurrounding,
    .done = done,
};

fn enter(data: ?*anyopaque, proxy: ?*c.struct_zwp_text_input_v3, surface: ?*c.struct_wl_surface) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.ime;
    // Every enable starts a fresh transaction, including a renewed enter
    // on the same surface. Unlink the applied range from its old window.
    self.unfocus(true);
    self.focus = seat.wl.window(surface) orelse return;
    // Leave invalidates focus, but doesn't commit a disable. End the old
    // transaction now that requests are valid again. In particular wlroots
    // only signals activation on a committed disabled -> enabled transition.
    if (self.enabled) self.disable();
    c.zwp_text_input_v3_enable(proxy);
    self.enabled = true;
    c.zwp_text_input_v3_set_content_type(proxy, c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_NONE, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_TERMINAL);
    self.update();
}

fn leave(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: ?*c.struct_wl_surface) callconv(.c) void {
    // Requests after leave must be ignored by the compositor. Do not
    // manufacture another commit serial for a now-unfocused object.
    Seat.from(data).ime.unfocus(true);
}

fn samePrefix(a: []const u8, b: []const u8) bool {
    const common = @min(a.len, b.len);
    return std.mem.eql(u8, a[0..common], b[0..common]);
}

fn preeditString(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8, begin: i32, end: i32) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.ime;
    if (self.focus == null) return;
    self.pending_cursor = .{ begin, end };
    const bytes = if (text != null) std.mem.span(text) else "";
    self.staged_start = 0;
    self.staged_len = 0;
    if (bytes.len == 0) return;
    const visible = self.applied();
    // An accepted clause can leave an extended *or shortened* remainder.
    // Both ranges end at the same offset in the applied buffer.
    const remainder = visible[self.commit_current..];
    const keep = if (samePrefix(visible, bytes)) visible.len else if (self.commit_current != 0 and samePrefix(remainder, bytes)) remainder.len else 0;
    if (bytes.len <= keep) {
        self.staged_start = self.current.items.len - keep;
    } else if (keep == 0 and bytes.len < visible.len and bytes.len != remainder.len and std.mem.endsWith(u8, visible, bytes)) {
        // A suffix can arrive before its commit. Don't compare either
        // whole range again when switching equal-length candidates.
        self.staged_start = self.current.items.len - bytes.len;
    } else if (keep == 0 and bytes.len <= self.current_start) {
        // Candidate cycling can reuse the space before the live range.
        @memcpy(self.current.items[0..bytes.len], bytes);
    } else {
        // Keep the old applied range and any borrowed commit prefix intact.
        const tail = bytes[keep..];
        if (self.current_start != 0 and self.current.items.len + tail.len > self.current.capacity) {
            @memmove(self.current.items[0..visible.len], visible);
            self.current.items.len = visible.len;
            self.current_start = 0;
        }
        self.current.ensureUnusedCapacity(alloc, tail.len) catch |err| return seat.wl.fail(err);
        @memcpy(self.current.allocatedSlice()[self.current.items.len..][0..tail.len], tail);
        self.staged_start = self.current.items.len - keep;
    }
    self.staged_len = bytes.len;
}

fn commitString(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, text: [*c]const u8) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.ime;
    if (self.focus == null) return;
    const bytes = if (text != null) std.mem.span(text) else "";
    self.commit.clearRetainingCapacity();
    // A candidate can be accepted one segment at a time. Borrow its
    // prefix by length: a later staged suffix can move the allocation.
    self.commit_current = if (std.mem.startsWith(u8, self.applied(), bytes)) bytes.len else 0;
    if (self.commit_current == 0) self.commit.appendSlice(alloc, bytes) catch |err| seat.wl.fail(err);
}

// A PTY does not expose an editable surrounding string. Never advertise
// set_surrounding_text or guess a byte-to-backspace conversion.
fn deleteSurrounding(_: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, _: u32, _: u32) callconv(.c) void {}

fn done(data: ?*anyopaque, _: ?*c.struct_zwp_text_input_v3, serial: u32) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.ime;
    const win = self.focus orelse return;
    // A stale serial must not drop committed text. Only client state changes
    // are deferred until the compositor catches up to our last commit.
    const was_stale = self.stale;
    self.stale = serial != self.serial;
    defer {
        self.reset();
        // The window already tracks the latest caret. Compare once on
        // recovery, not on every frame while the compositor is behind.
        if (was_stale and !self.stale) {
            if (self.submitted_rect) |rect| if (!std.meta.eql(rect, win.rect)) self.update();
        }
    }
    const bytes = if (self.commit_current != 0) self.applied()[0..self.commit_current] else self.commit.items;
    const committing = bytes.len != 0;
    // IME-consumed keys never reach wl_keyboard. Once the IME actually
    // supplies text, interrupt local compose and the previous key's repeat
    // as a new keypress would. Focus can already be on a different window.
    const kb = &seat.keyboard;
    if (kb.focus == win and (committing or self.staged_len != 0)) kb.interrupt();
    // Plain commits and acknowledgements have no composition to replace.
    if (self.staged_len == 0 and self.current.items.len == 0) {
        if (committing) win.emit(.{ .commit = bytes });
        return;
    }
    // Candidate navigation can resend the same visible composition. A
    // hidden seat still needs to reclaim the caret even for identical text.
    if (!committing and win.preedit_owner == self and self.staged_len != 0) {
        if (self.staged_start != self.current_start or self.staged_len != self.applied().len or !std.meta.eql(self.current_cursor, self.pending_cursor)) {
            self.applyPreedit();
            showPreedit(win);
        }
        return;
    }
    const visible = self.clearPreedit(win);
    if (committing) {
        if (visible) win.emit(.{ .preedit = .{} });
        win.emit(.{ .commit = bytes });
    }
    // Replacing a preedit without committing text needs a single update.
    self.applyPreedit();
    if (self.current.items.len != 0) {
        self.previous = win.preedit_owner;
        win.preedit_owner = self;
        showPreedit(win);
    } else if (visible and (!committing or win.preedit_owner != null)) showPreedit(win);
}

test "text input reentry commits a fresh activation even when the surface stayed focused" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    defer c.wl_registry_destroy(registry);
    const manager: *c.struct_zwp_text_input_manager_v3 = @ptrCast(c.wl_registry_bind(registry, 1, &c.zwp_text_input_manager_v3_interface, 1) orelse return error.WaylandBind);
    defer c.zwp_text_input_manager_v3_destroy(manager);
    const proxy: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, 2, &c.wl_seat_interface, 5) orelse return error.WaylandBind);
    defer c.wl_seat_release(proxy);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = registry, .xkb = undefined, .text_manager = manager };
    var win: Wayland.Window = .{ .wl = &wl, .surface = @ptrCast(&wl), .xdg = undefined, .toplevel = undefined, .user = undefined, .handler = undefined };
    try wl.windows.append(alloc, &win);
    defer wl.windows.deinit(alloc);
    var seat: Seat = .{ .wl = &wl, .name = 2, .proxy = proxy };
    const ime = &seat.ime;
    try ime.init(&seat);
    defer ime.deinit();
    enter(&seat, ime.proxy, win.surface);
    try std.testing.expectEqual(1, ime.serial);
    done(&seat, ime.proxy, 0);
    commitString(&seat, ime.proxy, "discard on disconnect");
    leave(&seat, ime.proxy, win.surface);
    try std.testing.expectEqual(1, ime.serial);
    try wl.flush();
    var wire: [128]u32 = undefined;
    try std.testing.expect(c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))) > 0);

    win.rect = .{ .x = 13, .y = 31, .width = 9, .height = 17 };
    enter(&seat, ime.proxy, win.surface);
    try wl.flush();
    const id = c.wl_proxy_get_id(@ptrCast(ime.proxy));
    const expected = [_]u32{
        id,                                    (8 << 16) | c.ZWP_TEXT_INPUT_V3_DISABLE,
        id,                                    (8 << 16) | c.ZWP_TEXT_INPUT_V3_COMMIT,
        id,                                    (8 << 16) | c.ZWP_TEXT_INPUT_V3_ENABLE,
        id,                                    (16 << 16) | c.ZWP_TEXT_INPUT_V3_SET_CONTENT_TYPE,
        c.ZWP_TEXT_INPUT_V3_CONTENT_HINT_NONE, c.ZWP_TEXT_INPUT_V3_CONTENT_PURPOSE_TERMINAL,
        id,                                    (24 << 16) | c.ZWP_TEXT_INPUT_V3_SET_CURSOR_RECTANGLE,
        13,                                    31,
        9,                                     17,
        id,                                    (8 << 16) | c.ZWP_TEXT_INPUT_V3_COMMIT,
    };
    try std.testing.expectEqual(@sizeOf(@TypeOf(expected)), c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))));
    try std.testing.expectEqualSlices(u32, &expected, wire[0..expected.len]);
    try std.testing.expectEqual(3, ime.serial);
    try std.testing.expect(!ime.stale and ime.commit.items.len == 0);

    done(&seat, ime.proxy, 2);
    win.rect.x += 1;
    ime.update();
    win.rect.x -= 1;
    ime.update();
    done(&seat, ime.proxy, 3);
    try std.testing.expectEqual(3, ime.serial);
    done(&seat, ime.proxy, 2);
    win.rect.y += 1;
    ime.update();
    done(&seat, ime.proxy, 2);
    win.rect.x += 2;
    ime.update();
    try std.testing.expectEqual(3, ime.serial);
    done(&seat, ime.proxy, 3);
    try std.testing.expectEqual(4, ime.serial);
    try wl.flush();
    const deferred = [_]u32{
        id, (24 << 16) | c.ZWP_TEXT_INPUT_V3_SET_CURSOR_RECTANGLE,
        15, 32,
        9,  17,
        id, (8 << 16) | c.ZWP_TEXT_INPUT_V3_COMMIT,
    };
    try std.testing.expectEqual(@sizeOf(@TypeOf(deferred)), c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))));
    try std.testing.expectEqualSlices(u32, &deferred, wire[0..deferred.len]);

    // A new enable invalidates a stale, unfinished transaction even when
    // the input method renews focus on the same surface.
    done(&seat, ime.proxy, 3);
    commitString(&seat, ime.proxy, "previous activation");
    preeditString(&seat, ime.proxy, "pending", 0, 7);
    enter(&seat, ime.proxy, win.surface);
    try std.testing.expectEqual(6, ime.serial);
    try std.testing.expect(!ime.stale and ime.commit.items.len == 0 and ime.staged_len == 0);
    try std.testing.expectEqual(win.rect, ime.submitted_rect.?);
}

test "stale IME transaction still replaces preedit and commits in protocol order" {
    const Output = struct {
        step: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.step) {
                0 => try std.testing.expectEqualStrings("ka", ev.preedit.text),
                1, 4 => try std.testing.expectEqualStrings("", ev.preedit.text),
                2 => try std.testing.expectEqualStrings("か", ev.commit),
                3 => try std.testing.expectEqualStrings("na", ev.preedit.text),
                else => return error.UnexpectedImeEvent,
            }
            self.step += 1;
        }
    };
    var output: Output = .{};
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = undefined;
    win.wl = &wl;
    win.user = &output;
    win.preedit_owner = null;
    win.handler = Output.event;
    var seat: Seat = .{ .wl = &wl, .name = 1, .proxy = undefined, .ime = .{ .focus = &win, .serial = 2 } };
    defer seat.ime.deinit();
    preeditString(&seat, null, "ka", 2, 2);
    done(&seat, null, 2);
    preeditString(&seat, null, "na", 2, 2);
    commitString(&seat, null, "か");
    try std.testing.expectEqual(1, output.step);
    done(&seat, null, 1);
    done(&seat, null, 2);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(5, output.step);
}

test "only applied IME text for the keyboard target interrupts local compose" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const count: *u8 = @ptrCast(user);
            switch (ev) {
                .commit => |bytes| try std.testing.expectEqualStrings("か", bytes),
                .preedit => |edit| if (edit.text.len != 0) try std.testing.expectEqualStrings("ka", edit.text),
                else => return error.UnexpectedImeEvent,
            }
            count.* += 1;
        }
    };
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext;
    defer c.xkb_context_unref(ctx);
    const rules = "<apostrophe> <e> : \"é\"\n";
    const table = c.xkb_compose_table_new_from_buffer(ctx, rules, rules.len, "C", c.XKB_COMPOSE_FORMAT_TEXT_V1, c.XKB_COMPOSE_COMPILE_NO_FLAGS) orelse return error.XkbComposeTable;
    defer c.xkb_compose_table_unref(table);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = ctx };
    var events: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &events, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var other = win;
    var seat: Seat = .{ .wl = &wl, .name = 1, .proxy = undefined, .ime = .{ .focus = &win } };
    defer seat.ime.deinit();
    const kb = &seat.keyboard;
    kb.compose = c.xkb_compose_state_new(table, c.XKB_COMPOSE_STATE_NO_FLAGS) orelse return error.XkbComposeState;
    defer c.xkb_compose_state_unref(kb.compose);
    for ([_]bool{ false, true }) |commit| {
        _ = c.xkb_compose_state_feed(kb.compose, c.XKB_KEY_apostrophe);
        kb.composing = true;
        kb.focus = &other;
        commitString(&seat, null, "か");
        done(&seat, null, 0);
        kb.focus = &win;
        done(&seat, null, 0);
        if (commit) commitString(&seat, null, "か") else preeditString(&seat, null, "ka", 2, 2);
        try std.testing.expect(c.xkb_compose_state_get_status(kb.compose) == c.XKB_COMPOSE_COMPOSING);
        done(&seat, null, 0);
        _ = c.xkb_compose_state_feed(kb.compose, c.XKB_KEY_e);
        try std.testing.expect(c.xkb_compose_state_get_status(kb.compose) == c.XKB_COMPOSE_NOTHING);
        try std.testing.expect(!kb.composing);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(5, events);
}

test "IME input retires an expired repeat only for the matching keyboard focus" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const commits: *u8 = @ptrCast(user);
            if (ev == .focus) return;
            try std.testing.expectEqualStrings("か", ev.commit);
            commits.* += 1;
        }
    };
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = ep, .xkb = undefined };
    var commits: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &commits, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .focus_count = 1 };
    var other = win;
    var seat: Seat = .{ .wl = &wl, .name = 1, .proxy = undefined, .ime = .{ .focus = &other } };
    defer seat.ime.deinit();
    const kb = &seat.keyboard;
    defer kb.deinit();
    kb.focus = &win;
    kb.repeating = c.KEY_A;
    kb.interval_ns = std.time.ns_per_s;
    kb.repeat_at = 1;
    kb.timer_dirty = true;
    try kb.syncRepeat();
    var event: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 1000));
    commitString(&seat, null, "か");
    done(&seat, null, 0);
    leave(&seat, null, null);
    seat.ime.focus = &win;
    done(&seat, null, 0);
    try kb.syncRepeat();
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
    commitString(&seat, null, "か");
    done(&seat, null, 0);
    try kb.syncRepeat();
    try std.testing.expectEqual(0, c.epoll_wait(ep, &event, 1, 0));
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(2, commits);
}

test "an unchanged preedit survives a commit but not a later null replacement" {
    const Output = struct {
        step: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.step) {
                0, 3 => try std.testing.expectEqualStrings("東京", ev.preedit.text),
                1, 4 => try std.testing.expectEqualStrings("", ev.preedit.text),
                2 => try std.testing.expectEqualStrings("候補", ev.commit),
                else => return error.UnexpectedImeEvent,
            }
            self.step += 1;
        }
    };
    var output: Output = .{};
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    defer seat.ime.deinit();
    preeditString(&seat, null, "東京", 0, 6);
    done(&seat, null, 0);
    preeditString(&seat, null, "東京", 0, 6);
    done(&seat, null, 0);
    preeditString(&seat, null, "discarded", 0, 0);
    preeditString(&seat, null, "東京", 6, 6);
    commitString(&seat, null, "候補");
    done(&seat, null, 0);
    preeditString(&seat, null, "東京", 0, 6);
    preeditString(&seat, null, null, 0, 0);
    done(&seat, null, 0);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(5, output.step);
}

test "accepting a candidate and extending preedit in one transaction keeps the old text intact" {
    const Output = struct {
        step: usize = 0,
        const next = "かなの候補を確定してから、続けて新しい文章を入力する";

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.step) {
                0 => try std.testing.expectEqualStrings("か", ev.preedit.text),
                1, 4, 7 => try std.testing.expectEqualStrings("", ev.preedit.text),
                2 => try std.testing.expectEqualStrings("か", ev.commit),
                3 => try std.testing.expectEqualStrings(next, ev.preedit.text),
                5 => try std.testing.expectEqualStrings("かなの候補", ev.commit),
                6 => try std.testing.expectEqualStrings("を確定", ev.preedit.text),
                else => return error.UnexpectedImeEvent,
            }
            self.step += 1;
        }
    };
    var output: Output = .{};
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    defer seat.ime.deinit();
    preeditString(&seat, null, "か", 3, 3);
    done(&seat, null, 0);
    commitString(&seat, null, "discarded");
    commitString(&seat, null, "か");
    preeditString(&seat, null, Output.next, -1, -1);
    done(&seat, null, 0);
    commitString(&seat, null, Output.next);
    commitString(&seat, null, "かなの候補");
    preeditString(&seat, null, "を確定", 9, 9);
    done(&seat, null, 0);
    commitString(&seat, null, "を確定");
    commitString(&seat, null, null);
    done(&seat, null, 0);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(8, output.step);
}

test "accepting successive IME segments keeps the remainder visible through edits and growth" {
    const Output = struct {
        step: usize = 0,
        const sentence = "京都から新しい文章を入力して候補を追加する。";
        const extended = sentence ++ sentence ++ sentence ++ sentence;

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.step) {
                0 => try std.testing.expectEqualStrings("東京から京都", ev.preedit.text),
                1, 4, 9, 12 => try std.testing.expectEqualStrings("", ev.preedit.text),
                2 => try std.testing.expectEqualStrings("東京", ev.commit),
                3 => try std.testing.expectEqualStrings("から京都", ev.preedit.text),
                5 => try std.testing.expectEqualStrings("から", ev.commit),
                6, 8 => try std.testing.expectEqualStrings("京都", ev.preedit.text),
                7 => try std.testing.expectEqualStrings("京", ev.preedit.text),
                10 => try std.testing.expectEqualStrings("京都", ev.commit),
                11 => try std.testing.expectEqualStrings(extended, ev.preedit.text),
                else => return error.UnexpectedImeEvent,
            }
            self.step += 1;
        }
    };
    var output: Output = .{};
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    defer seat.ime.deinit();
    preeditString(&seat, null, "東京から京都", -1, -1);
    done(&seat, null, 0);
    preeditString(&seat, null, "から京都", -1, -1);
    commitString(&seat, null, "東京");
    done(&seat, null, 0);
    commitString(&seat, null, "から");
    preeditString(&seat, null, "京都", -1, -1);
    done(&seat, null, 0);
    preeditString(&seat, null, "京", -1, -1);
    done(&seat, null, 0);
    preeditString(&seat, null, "京都", -1, -1);
    done(&seat, null, 0);
    commitString(&seat, null, "京都");
    preeditString(&seat, null, Output.extended, -1, -1);
    try std.testing.expectEqualStrings("京都", win.preedit_owner.?.applied());
    done(&seat, null, 0);
    leave(&seat, null, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(13, output.step);
}

test "a hidden seat can commit a segment and extend the remainder before becoming visible" {
    const Output = struct {
        step: usize = 0,
        const extension = "から京都までの新幹線を予約して、続けて宿泊先の候補を入力する。";

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.step) {
                0, 2 => try std.testing.expectEqualStrings("東京から", ev.preedit.text),
                1 => try std.testing.expectEqualStrings("b", ev.preedit.text),
                3, 6 => try std.testing.expectEqualStrings("", ev.preedit.text),
                4 => try std.testing.expectEqualStrings("東京", ev.commit),
                5 => try std.testing.expectEqualStrings(extension, ev.preedit.text),
                else => return error.UnexpectedImeEvent,
            }
            self.step += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .ime = .{ .focus = &win } };
    defer a.ime.deinit();
    defer b.ime.deinit();
    preeditString(&a, null, "東京から", 0, 6);
    done(&a, null, 0);
    preeditString(&b, null, "b", 0, 1);
    done(&b, null, 0);
    commitString(&a, null, "東京");
    preeditString(&a, null, "から大阪", -1, -1);
    preeditString(&a, null, Output.extension, -1, -1);
    leave(&b, null, null);
    done(&a, null, 0);
    leave(&a, null, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(7, output.step);
}

test "switching equal-length candidates preserves a hidden seat's applied and committed text" {
    const Output = struct {
        step: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const expected = [_][]const u8{ "京都", "東京", "b", "東京", "", "東京", "大阪", "" };
            try std.testing.expect(self.step < expected.len);
            const text = if (self.step == 5) ev.commit else ev.preedit.text;
            try std.testing.expectEqualStrings(expected[self.step], text);
            self.step += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .ime = .{ .focus = &win } };
    defer a.ime.deinit();
    defer b.ime.deinit();
    preeditString(&a, null, "京都", 0, 6);
    done(&a, null, 0);
    preeditString(&a, null, "東京", 0, 6);
    done(&a, null, 0);
    preeditString(&b, null, "b", 0, 1);
    done(&b, null, 0);
    commitString(&a, null, "東京");
    preeditString(&a, null, "大阪", 0, 6);
    leave(&b, null, null);
    done(&a, null, 0);
    leave(&a, null, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(8, output.step);
}

test "IME publishes only the final staged suffix even with a stationary cursor" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const expected = [_][]const u8{ "か", "かな", "か", "" };
            try std.testing.expectEqualStrings(expected[self.count], ev.preedit.text);
            self.count += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    defer seat.ime.deinit();
    preeditString(&seat, null, "か", -1, -1);
    done(&seat, null, 0);
    preeditString(&seat, null, "かき", -1, -1);
    preeditString(&seat, null, "かな", -1, -1);
    try std.testing.expectEqualStrings("か", win.preedit_owner.?.applied());
    done(&seat, null, 0);
    preeditString(&seat, null, "か", -1, -1);
    try std.testing.expectEqualStrings("かな", win.preedit_owner.?.applied());
    done(&seat, null, 0);
    preeditString(&seat, null, "かな", -1, -1);
    leave(&seat, null, null);
    done(&seat, null, 0);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.count);
}

test "fractional cursor rectangle encloses both edges even off the left side" {
    const rect = Rect.fromPixels(-1, 5, 9, 11, .{
        .logical = .{ .width = 100, .height = 100 },
        .buffer = .{ .width = 150, .height = 150 },
    });
    try std.testing.expectEqual(Rect{ .x = -1, .y = 3, .width = 7, .height = 8 }, rect);
    // Width rounds up and height down at 125%. Neither edge should land
    // outside the viewport just because a buffer dimension was rounded.
    const last = Rect.fromPixels(1002, 1000, 1, 1, .{
        .logical = .{ .width = 802, .height = 801 },
        .buffer = .{ .width = 1003, .height = 1001 },
    });
    try std.testing.expectEqual(Rect{ .x = 801, .y = 800, .width = 1, .height = 1 }, last);
}

test "IME restores the last applied preedit, never the other seat's pending edits" {
    const Output = struct {
        step: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const expected = [_][]const u8{ "a", "ab", "b", "b", "ab", "b", "ab", "abc", "" };
            const cursors = [_][2]i32{ .{ 1, 1 }, .{ 2, 2 }, .{ 1, 1 }, .{ 0, 1 }, .{ 2, 2 }, .{ 1, 1 }, .{ 2, 2 }, .{ 3, 3 }, .{ 0, 0 } };
            try std.testing.expect(self.step < expected.len);
            try std.testing.expectEqualStrings(expected[self.step], ev.preedit.text);
            try std.testing.expectEqual(cursors[self.step], ev.preedit.cursor);
            self.step += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .ime = .{ .focus = &win } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .ime = .{ .focus = &win } };
    defer a.ime.deinit();
    defer b.ime.deinit();
    preeditString(&a, null, "a", 1, 1);
    done(&a, null, 0);
    preeditString(&a, null, "ab", 2, 2);
    done(&a, null, 0);
    preeditString(&b, null, "b", 1, 1);
    done(&b, null, 0);
    preeditString(&b, null, "b", 0, 1);
    done(&b, null, 1);
    preeditString(&a, null, "ab", 2, 2);
    done(&a, null, 0);
    preeditString(&b, null, "b", 1, 1);
    done(&b, null, 0);
    preeditString(&a, null, "abc", 3, 3);
    leave(&b, null, null);
    done(&a, null, 0);
    done(&a, null, 0);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(9, output.step);
}

test "late IME leave discards pending edits without clearing the other seat's composition" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const current: *u8 = @ptrCast(user);
            if (ev != .preedit) return error.UnexpectedCommit;
            current.* = if (ev.preedit.text.len > 0) ev.preedit.text[0] else 0;
        }
    };
    var current: u8 = 0;
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = undefined;
    win.wl = &wl;
    win.user = &current;
    win.handler = Output.event;
    win.preedit_owner = null;
    var seats: [2]Seat = undefined;
    for (&seats, [2][*:0]const u8{ "a", "b" }, 0..) |*seat, text, i| {
        seat.* = .{ .wl = &wl, .name = @intCast(i), .proxy = undefined, .ime = .{ .focus = &win, .serial = 3 } };
        preeditString(seat, null, text, 0, 1);
        done(seat, null, 2);
    }
    defer for (&seats) |*seat| seat.ime.deinit();
    commitString(&seats[0], null, "abandoned");
    seats[0].ime.update();
    leave(&seats[0], null, null);
    done(&seats[0], null, 3);
    try std.testing.expectEqual('b', current);
    try std.testing.expectEqual(3, seats[0].ime.serial);
    try std.testing.expect(!seats[0].ime.stale and seats[0].ime.submitted_rect == null and seats[0].ime.commit.items.len == 0);
    leave(&seats[1], null, null);
    try std.testing.expectEqual(0, current);
    if (wl.failure) |err| return err;
}
