const std = @import("std");
const c = @import("c");
const Wayland = @import("wayland.zig");
const Input = @import("input.zig");
const Bindings = @This();

pub const Action = enum { copy, paste, new_window, toggle_follow, page_up, page_down, home, end, reload_config, unbind };

pub const defaults: []const []const u8 = &.{
    "ctrl+shift+c=copy",
    "ctrl+shift+v=paste",
    "ctrl+shift+n=new-window",
    "ctrl+shift+f=toggle-follow",
    "ctrl+shift+comma=reload-config",
    "shift+Page_Up=page-up",
    "shift+Page_Down=page-down",
    "shift+Home=home",
    "shift+End=end",
    "shift+KP_Page_Up=page-up",
    "shift+KP_Page_Down=page-down",
    "shift+KP_Home=home",
    "shift+KP_End=end",
    "ctrl+shift+Page_Up=page-up",
    "ctrl+shift+Page_Down=page-down",
    "ctrl+shift+Home=home",
    "ctrl+shift+End=end",
    "ctrl+shift+KP_Page_Up=page-up",
    "ctrl+shift+KP_Page_Down=page-down",
    "ctrl+shift+KP_Home=home",
    "ctrl+shift+KP_End=end",
};

const Mods = packed struct(u4) {
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    super: bool = false,

    fn bit(self: Mods) u16 {
        return @as(u16, 1) << @as(u4, @bitCast(self));
    }

    fn chord(self: Mods, sym: u32) u64 {
        return @as(u64, sym) << 4 | @as(u4, @bitCast(self));
    }
};

const Binding = struct { mods: Mods, sym: u32, action: Action };

// Compile the same strings that appear in the configuration reference.
const builtin = blk: {
    @setEvalBranchQuota(50_000);
    var table: [defaults.len]Binding = undefined;
    for (&table, defaults) |*entry, raw| entry.* = parse(raw) catch unreachable;
    break :blk table;
};

overrides: std.AutoHashMapUnmanaged(u64, Action) = .empty,
// Skip symbol translation and hashing for ordinary typing.
enabled: u16 = blk: {
    var mask: u16 = 0;
    for (builtin) |entry| mask |= entry.mods.bit();
    break :blk mask;
},

fn lower(sym: u32) u32 {
    return if (sym < 0x80) std.ascii.toLower(@intCast(sym)) else c.xkb_keysym_to_lower(sym);
}

fn keysym(name: []const u8) !u32 {
    // The built-ins use canonical XKB names; user names also accept case
    // differences and hyphens in place of underscores.
    if (@inComptime()) return @field(c, "XKB_KEY_" ++ name);
    var buf: [64]u8 = undefined;
    if (name.len == 0 or name.len >= buf.len) return error.InvalidKeybind;
    for (name, 0..) |ch, i| {
        buf[i] = switch (ch) {
            'a'...'z', 'A'...'Z', '0'...'9', '_' => ch,
            '-' => '_',
            else => return error.InvalidKeybind,
        };
    }
    buf[name.len] = 0;
    const sym = c.xkb_keysym_from_name(&buf, c.XKB_KEYSYM_CASE_INSENSITIVE);
    // Modifiers can be suppressed before shortcut dispatch, and compose
    // owns Multi_key. Neither is a usable final key in a chord.
    return switch (sym) {
        c.XKB_KEY_NoSymbol, c.XKB_KEY_VoidSymbol, c.XKB_KEY_Multi_key, c.XKB_KEY_Mode_switch, c.XKB_KEY_Num_Lock => error.InvalidKeybind,
        c.XKB_KEY_Shift_L...c.XKB_KEY_Hyper_R, c.XKB_KEY_ISO_Lock...c.XKB_KEY_ISO_Level5_Lock => error.InvalidKeybind,
        else => lower(sym),
    };
}

fn parse(raw: []const u8) !Binding {
    const eq = std.mem.findScalar(u8, raw, '=') orelse return error.InvalidKeybind;
    const value = std.mem.trim(u8, raw[eq + 1 ..], " \t");
    const action = inline for (@typeInfo(Action).@"enum".field_names) |name| {
        if (std.mem.eql(u8, value, @import("config.zig").spelling(name))) break @field(Action, name);
    } else return error.InvalidKeybind;

    var mods: Mods = .{};
    var parts = std.mem.splitScalar(u8, raw[0..eq], '+');
    while (parts.next()) |part| {
        const key = std.mem.trim(u8, part, " \t");
        if (parts.peek() == null) return .{ .mods = mods, .sym = try keysym(key), .action = action };
        inline for (@typeInfo(Mods).@"struct".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(key, name)) {
                if (@field(mods, name)) return error.InvalidKeybind;
                @field(mods, name) = true;
                break;
            }
        } else return error.InvalidKeybind;
    }
    unreachable;
}

/// The configuration arena owns the override map, not the input strings.
pub fn put(self: *Bindings, allocator: std.mem.Allocator, raw: []const u8) !void {
    const entry = try parse(raw);
    try self.overrides.put(allocator, entry.mods.chord(entry.sym), entry.action);
    self.enabled |= entry.mods.bit();
}

/// Resolve the effective shortcut once per settings change. Prefer explicit
/// mappings and choose a stable chord if several toggle the same action.
pub fn followHint(self: *const Bindings, buf: []u8) []const u8 {
    var chosen: ?u64 = null;
    var it = self.overrides.iterator();
    while (it.next()) |item| {
        if (item.value_ptr.* != .toggle_follow) continue;
        const id = item.key_ptr.*;
        chosen = @min(chosen orelse id, id);
    }
    const chord = chosen orelse for (builtin) |entry| {
        if (entry.action != .toggle_follow) continue;
        const id = entry.mods.chord(entry.sym);
        if (!self.overrides.contains(id)) break id;
    } else return "";
    const mods: Mods = @bitCast(@as(u4, @truncate(chord)));
    var n: usize = 0;
    inline for (@typeInfo(Mods).@"struct".field_names) |name| {
        if (@field(mods, name)) {
            if (n + name.len + 1 >= buf.len) return "";
            @memcpy(buf[n..][0..name.len], name);
            buf[n] = std.ascii.toUpper(buf[n]);
            n += name.len;
            buf[n] = ' ';
            n += 1;
        }
    }
    const count = c.xkb_keysym_get_name(@intCast(chord >> 4), buf[n..].ptr, buf.len - n);
    if (count <= 0 or count >= buf.len - n) return "";
    if (count == 1) buf[n] = std.ascii.toUpper(buf[n]);
    return buf[0 .. n + @as(usize, @intCast(count))];
}

test "the follow hint never advertises an overridden or unbound shortcut" {
    var bindings: Bindings = .{};
    const a = std.testing.allocator;
    defer bindings.overrides.deinit(a);
    var buf: [55]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl Shift F", bindings.followHint(&buf));
    try bindings.put(a, "super+Home=toggle-follow");
    try std.testing.expectEqualStrings("Super Home", bindings.followHint(&buf));
    try bindings.put(a, "ctrl+shift+f=copy");
    try bindings.put(a, "super+Home=unbind");
    try std.testing.expectEqualStrings("", bindings.followHint(&buf));
}

fn find(self: *const Bindings, mods: Mods, sym: u32) ?Action {
    const id = mods.chord(sym);
    if (self.overrides.get(id)) |action| return action;
    inline for (builtin) |entry| {
        if (id == comptime entry.mods.chord(entry.sym)) return entry.action;
    }
    return null;
}

fn match(self: *const Bindings, mods: Mods, k: Wayland.Key) ?Action {
    // Match the actual writing level first, including remapped letters. An
    // explicit unbind also stops the base/physical fallbacks below.
    const sym = lower(k.sym);
    if (self.find(mods, sym)) |action| return action;
    if (mods.shift and k.sym == c.XKB_KEY_ISO_Left_Tab) return self.find(mods, c.XKB_KEY_Tab);
    if (k.text.len == 0) return null;
    // Shift+comma may produce '<'. Never resurrect a base letter or a
    // keypad navigation key when a different writing level was selected.
    if (mods.shift and k.base >= 0x20 and k.base < 0x7f and k.base != sym and !std.ascii.isAlphabetic(@intCast(k.base))) {
        return self.find(mods, k.base);
    }
    if ((mods.ctrl or mods.alt or mods.super) and k.text.len > 1 and k.base > 0x7f) {
        if (Input.physical(k).codepoint()) |physical| return self.find(mods, physical);
    }
    return null;
}

/// The caller pairs releases and permits repeats only for a held local
/// navigation press. Its live level may now have a different binding.
pub fn lookup(self: *const Bindings, k: Wayland.Key) ?Action {
    if (k.action == .release or k.sym == c.XKB_KEY_NoSymbol) return null;
    const mods: Mods = .{ .ctrl = k.mods.ctrl, .shift = k.mods.shift, .alt = k.mods.alt, .super = k.mods.super };
    if (self.enabled & mods.bit() == 0) return null;
    // Shift commonly selects the upper-case level of a shortcut. Other
    // modifiers consumed to produce text (e.g. AltGr) are not shortcuts.
    if (k.text.len != 0 and ((mods.ctrl and k.consumed.ctrl) or (mods.alt and k.consumed.alt) or (mods.super and k.consumed.super))) return null;
    const action = self.match(mods, k) orelse return null;
    return switch (action) {
        .unbind => null,
        .page_up, .page_down, .home, .end => action,
        else => if (k.action == .press) action else null,
    };
}

test "shortcut overrides are exact, replaceable and can mask a default" {
    const alloc = std.testing.allocator;
    var bindings: Bindings = .{};
    defer bindings.overrides.deinit(alloc);
    var key: Wayland.Key = .{ .sym = 'C', .base = 'c', .code = c.KEY_C, .text = "C", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try std.testing.expectEqual(Action.copy, bindings.lookup(key));
    try bindings.put(alloc, "Shift + CTRL + C = unbind");
    try std.testing.expectEqual(null, bindings.lookup(key));
    try bindings.put(alloc, "ctrl+shift+c=toggle-follow");
    key.mods.caps_lock = true;
    try std.testing.expectEqual(Action.toggle_follow, bindings.lookup(key));
    key.mods.alt = true;
    try std.testing.expectEqual(null, bindings.lookup(key));
    try bindings.put(alloc, "alt+ctrl+shift+c=paste");
    try std.testing.expectEqual(Action.paste, bindings.lookup(key));
    key.consumed.alt = true;
    try std.testing.expectEqual(null, bindings.lookup(key));
}

test "shifted punctuation accepts its base name but honors an explicit level binding" {
    const alloc = std.testing.allocator;
    var bindings: Bindings = .{};
    defer bindings.overrides.deinit(alloc);
    var key: Wayland.Key = .{ .sym = '<', .base = ',', .code = c.KEY_COMMA, .text = "<", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try std.testing.expectEqual(Action.reload_config, bindings.lookup(key));
    try bindings.put(alloc, "ctrl+shift+less=unbind");
    try std.testing.expectEqual(null, bindings.lookup(key));
    key.sym = ',';
    key.text = ",";
    try std.testing.expectEqual(Action.reload_config, bindings.lookup(key));
    key.consumed.ctrl = true;
    try std.testing.expectEqual(null, bindings.lookup(key));
}

test "layout fallback does not steal remapped Latin or multi-symbol levels" {
    const alloc = std.testing.allocator;
    var bindings: Bindings = .{};
    defer bindings.overrides.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_Cyrillic_TE, .base = c.XKB_KEY_Cyrillic_te, .code = c.KEY_N, .text = "Т", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try std.testing.expectEqual(Action.new_window, bindings.lookup(key));
    try bindings.put(alloc, "ctrl+shift+Cyrillic_te=copy");
    try std.testing.expectEqual(Action.copy, bindings.lookup(key));
    key.sym = 'X';
    key.base = 'n';
    key.text = "X";
    try std.testing.expectEqual(null, bindings.lookup(key));
    key.sym = c.XKB_KEY_NoSymbol;
    key.base = c.XKB_KEY_Cyrillic_te;
    key.text = "xy";
    try std.testing.expectEqual(null, bindings.lookup(key));
}

test "navigation repeats follow the active keypad level but cannot acquire a global action" {
    const alloc = std.testing.allocator;
    var bindings: Bindings = .{};
    defer bindings.overrides.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_KP_Page_Down, .base = c.XKB_KEY_KP_Page_Down, .code = c.KEY_KP3, .text = "", .action = .repeat, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{} };
    try std.testing.expectEqual(Action.page_down, bindings.lookup(key));
    key.sym = c.XKB_KEY_KP_3;
    key.text = "3";
    try std.testing.expectEqual(null, bindings.lookup(key));
    key.sym = c.XKB_KEY_Home;
    key.text = "";
    try std.testing.expectEqual(Action.home, bindings.lookup(key));
    try bindings.put(alloc, "ctrl+shift+home=new-window");
    try std.testing.expectEqual(null, bindings.lookup(key));
    key.action = .press;
    try std.testing.expectEqual(Action.new_window, bindings.lookup(key));
    key.action = .release;
    try std.testing.expectEqual(null, bindings.lookup(key));
}

test "reject malformed bindings, modifier keys and non-symbols" {
    const alloc = std.testing.allocator;
    var bindings: Bindings = .{};
    defer bindings.overrides.deinit(alloc);
    for ([_][]const u8{
        "",               "ctrl+c",               "=copy",         "ctrl+=copy",      "ctrl++c=copy", "+c=copy",              "ctrl+Ctrl+c=copy",
        "c+shift=copy",   "ctrl+c=",              "c=copy=paste",  "f12=new_window",  "f12=unknown",  "alt+bad-key-name=end", "super+Shift_L=copy",
        "Caps_Lock=home", "ISO_Level3_Shift=end", "NoSymbol=copy", "VoidSymbol=copy", "a\x00b=copy",
    }) |raw| try std.testing.expectError(error.InvalidKeybind, bindings.put(alloc, raw));
}
