const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const Wayland = @import("wayland.zig");
const Terminal = @import("terminal.zig");
const Input = @This();
const Key = vt.input.Key;

const MouseContext = struct {
    epoch: u64,
    event: @FieldType(vt.input.MouseEncodeOptions, "event"),
    format: @FieldType(vt.input.MouseEncodeOptions, "format"),
    button: ?vt.input.MouseButton,
    shift: bool,
    alt: bool,
    ctrl: bool,
    // The addressable mouse grid can be narrower than the terminal.
    screen: [2]u32,
    // Zero for cell protocols. SGR 1016 operates on
    // whole pixels, not the fractional positions Wayland delivers.
    pixel: [2]u32,
};

last_cell: ?vt.Coordinate = null,
last_mouse: ?MouseContext = null,

// Physical codes are layout independent. The keysym and composed text go to
// Ghostty separately; guessing a US key from a shifted character breaks AltGr.
const evdev = blk: {
    @setEvalBranchQuota(10_000);
    var keys: [c.KEY_YEN + 1]Key = @splat(.unidentified);
    for ('a'..'z' + 1) |letter| {
        const upper: u8 = std.ascii.toUpper(@intCast(letter));
        keys[@field(c, "KEY_" ++ [_]u8{upper})] = @field(Key, "key_" ++ [_]u8{@intCast(letter)});
    }
    for ('0'..'9' + 1) |digit| {
        keys[@field(c, "KEY_" ++ [_]u8{@intCast(digit)})] = @field(Key, "digit_" ++ [_]u8{@intCast(digit)});
    }
    const pairs = [_]struct { usize, Key }{
        .{ c.KEY_GRAVE, .backquote },        .{ c.KEY_MINUS, .minus },              .{ c.KEY_EQUAL, .equal },
        .{ c.KEY_LEFTBRACE, .bracket_left }, .{ c.KEY_RIGHTBRACE, .bracket_right }, .{ c.KEY_BACKSLASH, .backslash },
        .{ c.KEY_SEMICOLON, .semicolon },    .{ c.KEY_APOSTROPHE, .quote },         .{ c.KEY_COMMA, .comma },
        .{ c.KEY_DOT, .period },             .{ c.KEY_SLASH, .slash },              .{ c.KEY_102ND, .intl_backslash },
        .{ c.KEY_RO, .intl_ro },             .{ c.KEY_YEN, .intl_yen },             .{ c.KEY_SPACE, .space },
    };
    for (pairs) |pair| keys[pair[0]] = pair[1];
    break :blk keys;
};

pub fn physical(k: Wayland.Key) Key {
    return switch (k.sym) {
        // Remapped and virtual keyboards can put a functional key on any
        // physical code. Only use the physical table for writing-system keys.
        c.XKB_KEY_Return, c.XKB_KEY_ISO_Enter => .enter,
        c.XKB_KEY_Escape => .escape,
        c.XKB_KEY_BackSpace => .backspace,
        c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_KP_Tab => .tab,
        ' ', c.XKB_KEY_KP_Space => .space,
        c.XKB_KEY_Up => .arrow_up,
        c.XKB_KEY_Down => .arrow_down,
        c.XKB_KEY_Left => .arrow_left,
        c.XKB_KEY_Right => .arrow_right,
        c.XKB_KEY_Home => .home,
        c.XKB_KEY_End => .end,
        c.XKB_KEY_Page_Up => .page_up,
        c.XKB_KEY_Page_Down => .page_down,
        c.XKB_KEY_Insert => .insert,
        c.XKB_KEY_Delete => .delete,
        c.XKB_KEY_Shift_L => .shift_left,
        c.XKB_KEY_Shift_R => .shift_right,
        // XKB's both_shiftlock option changes the symbol of the second
        // Shift key. Kitty still needs its side for the press and release.
        c.XKB_KEY_Shift_Lock => switch (k.base) {
            c.XKB_KEY_Shift_L => .shift_left,
            c.XKB_KEY_Shift_R => .shift_right,
            else => .unidentified,
        },
        c.XKB_KEY_Control_L => .control_left,
        c.XKB_KEY_Control_R => .control_right,
        c.XKB_KEY_Alt_L => .alt_left,
        c.XKB_KEY_Alt_R => .alt_right,
        // XKB's second level for Alt is commonly Meta. Releasing Shift
        // first must not leave Kitty with Super down and an unmatched Alt up.
        c.XKB_KEY_Meta_L => if (k.base == c.XKB_KEY_Alt_L) .alt_left else .meta_left,
        c.XKB_KEY_Meta_R => if (k.base == c.XKB_KEY_Alt_R) .alt_right else .meta_right,
        c.XKB_KEY_Super_L => .meta_left,
        c.XKB_KEY_Super_R => .meta_right,
        c.XKB_KEY_Caps_Lock => .caps_lock,
        c.XKB_KEY_Num_Lock => .num_lock,
        c.XKB_KEY_Scroll_Lock => .scroll_lock,
        c.XKB_KEY_Menu => .context_menu,
        c.XKB_KEY_Help => .help,
        // On the standard PC map Alt+Print and Ctrl+Pause select the
        // second level. Their releases may arrive after the modifier.
        c.XKB_KEY_Print, c.XKB_KEY_Sys_Req => .print_screen,
        c.XKB_KEY_Pause, c.XKB_KEY_Break => .pause,
        c.XKB_KEY_F1...c.XKB_KEY_F25 => @fromBackingInt(@backingInt(Key.f1) + @as(c_int, @intCast(k.sym - c.XKB_KEY_F1))),
        c.XKB_KEY_KP_F1...c.XKB_KEY_KP_F4 => @fromBackingInt(@backingInt(Key.f1) + @as(c_int, @intCast(k.sym - c.XKB_KEY_KP_F1))),
        c.XKB_KEY_KP_0...c.XKB_KEY_KP_9 => @fromBackingInt(@backingInt(Key.numpad_0) + @as(c_int, @intCast(k.sym - c.XKB_KEY_KP_0))),
        c.XKB_KEY_KP_Add => .numpad_add,
        c.XKB_KEY_KP_Subtract => .numpad_subtract,
        c.XKB_KEY_KP_Multiply => .numpad_multiply,
        c.XKB_KEY_KP_Divide => .numpad_divide,
        c.XKB_KEY_KP_Decimal => .numpad_decimal,
        c.XKB_KEY_KP_Separator => .numpad_separator,
        c.XKB_KEY_KP_Equal => .numpad_equal,
        c.XKB_KEY_KP_Enter => .numpad_enter,
        c.XKB_KEY_KP_Home => .numpad_home,
        c.XKB_KEY_KP_End => .numpad_end,
        c.XKB_KEY_KP_Insert => .numpad_insert,
        c.XKB_KEY_KP_Delete => .numpad_delete,
        c.XKB_KEY_KP_Left => .numpad_left,
        c.XKB_KEY_KP_Right => .numpad_right,
        c.XKB_KEY_KP_Up => .numpad_up,
        c.XKB_KEY_KP_Down => .numpad_down,
        c.XKB_KEY_Begin, c.XKB_KEY_KP_Begin => .numpad_begin,
        c.XKB_KEY_KP_Page_Up => .numpad_page_up,
        c.XKB_KEY_KP_Page_Down => .numpad_page_down,
        // A multi-symbol XKB level has no single letter identity. Applying
        // the non-Latin Ctrl fallback to its text can send a signal instead
        // of the whole string, e.g. when the level occupies the C key.
        c.XKB_KEY_NoSymbol => .unidentified,
        else => if (k.text.len != 0 and k.code < evdev.len) evdev[k.code] else .unidentified,
    };
}

pub const Event = union(enum) {
    key: Wayland.Key,
    commit: []const u8,
    focus: bool,
    arrow: Key,
    mouse: struct { pointer: Wayland.Pointer, cw: u16, ch: u16 },
};

pub fn inGrid(p: Wayland.Pointer, width: u32, height: u32) bool {
    return p.x >= 0 and p.y >= 0 and p.x < @as(f64, @floatFromInt(width)) and p.y < @as(f64, @floatFromInt(height));
}

// X10 and DEC 1005 can address only one and two bytes respectively.
// Ignore new gestures beyond that range, but keep grabbed releases
// representable even on grids wider than the encoding.
pub fn mouseSize(t: *const Terminal, cw: u16, ch: u16) @FieldType(vt.input.MouseEncodeOptions, "size") {
    const limit: u16 = switch (t.term.flags.mouse_format) {
        .x10 => 223,
        .utf8 => 2015,
        else => std.math.maxInt(u16),
    };
    return .{
        .cell = .{ .width = cw, .height = ch },
        .screen = .{ .width = @as(u32, @min(limit, t.cols)) * cw, .height = @as(u32, @min(limit, t.rows)) * ch },
        .padding = .{},
    };
}

fn mousePosition(at: f64, size: u32, pixels: bool) u32 {
    // Quantize before narrowing: a scaled coordinate just left of a cell
    // boundary can round up in f32. Ghostty adds one for cell protocols,
    // but writes SGR pixel coordinates verbatim. Both start at one.
    const pixel: u32 = @intFromFloat(std.math.clamp(at, 0, @as(f64, @floatFromInt(size - 1))));
    return pixel + @intFromBool(pixels);
}

fn keypadMods(mods: vt.input.KeyMods) u8 {
    return @as(u8, @intFromBool(mods.shift)) | (@as(u8, @intFromBool(mods.alt)) << 1) |
        (@as(u8, @intFromBool(mods.ctrl)) << 2) | (@as(u8, @intFromBool(mods.super)) << 3);
}

fn isKeypad(sym: u32) bool {
    return sym >= c.XKB_KEY_KP_Space and sym <= c.XKB_KEY_KP_Equal;
}

fn applicationKeypad(t: *const Terminal, sym: u32) bool {
    return isKeypad(sym) and t.term.modes.get(.keypad_keys) and !t.term.modes.get(.ignore_keypad_with_numlock);
}

// Alternates and associated text only augment existing Kitty reports.
// Neither selects the protocol on its own, unlike Ghostty's nonzero test.
fn kittyEnabled(flags: @FieldType(vt.input.KeyEncodeOptions, "kitty_flags")) bool {
    return flags.disambiguate or flags.report_events or flags.report_all;
}

fn kittyMods(mods: vt.input.KeyMods) u8 {
    return keypadMods(mods) | (@as(u8, @intFromBool(mods.caps_lock)) << 6) |
        (@as(u8, @intFromBool(mods.num_lock)) << 7);
}

fn keyScalar(sym: u32) u32 {
    return if (sym >= 0x20 and sym < 0x7f) sym else c.xkb_keysym_to_utf32(sym);
}

// Writing keys have no functional-key lookup. Encode their CSI u fields
// directly: XKB knows which modifiers selected text, and the PC position
// is independent of both the active layout and its shifted level.
fn encodeKittyText(writer: *std.Io.Writer, k: Wayland.Key, kitty: @FieldType(vt.input.KeyEncodeOptions, "kitty_flags")) !void {
    var base = keyScalar(k.base);
    if (base < 32 or (base >= 127 and base <= 159)) {
        // A printable level can sit above a dead key or a function key.
        // Only a multi-symbol level may lack a scalar on both levels.
        if (k.sym == c.XKB_KEY_NoSymbol) {
            if (k.action == .release) return;
            if (kitty.report_all and kitty.report_associated) return encodeCommit(writer, k.text);
            return writer.writeAll(k.text);
        }
        base = keyScalar(k.sym);
    }
    try writer.print("\x1b[{d}", .{base});
    if (kitty.report_alternates and k.sym != c.XKB_KEY_NoSymbol) {
        const shifted = if (k.mods.shift) keyScalar(k.sym) else base;
        if (shifted != base) try writer.print(":{d}", .{shifted});
        if (k.code < evdev.len) if (evdev[k.code].codepoint()) |layout| {
            if (layout != base) {
                if (shifted == base) try writer.writeByte(':');
                try writer.print(":{d}", .{layout});
            }
        };
    }
    const mods = kittyMods(k.mods);
    const transition = kitty.report_events and k.action != .press;
    if (mods != 0 or transition) try writer.print(";{d}", .{mods + 1});
    if (transition) try writer.writeAll(if (k.action == .repeat) ":2" else ":3");
    if (kitty.report_associated and k.action != .release) {
        // AltGr can consume Ctrl and Alt together. Keep the chord in the
        // modifier field, but only an unconsumed binding suppresses text.
        const effective = k.mods.unset(k.consumed);
        if (!effective.ctrl and !effective.alt and !effective.super) {
            _ = try writeCodepoints(writer, k.text, if (mods != 0 or transition) ";" else ";;");
        }
    }
    try writer.writeByte('u');
}

fn encodeKey(writer: *std.Io.Writer, t: *const Terminal, k: Wayland.Key) !void {
    var options = vt.input.KeyEncodeOptions.fromTerminal(&t.term);
    if (!kittyEnabled(options.kitty_flags)) options.kitty_flags = .{};
    const kitty = options.kitty_flags;
    if (kitty.int() != 0 and k.text.len != 0 and !isKeypad(k.sym)) return encodeKittyText(writer, k, kitty);
    // Functional keys, including keypad digits, have no writing alternates.
    options.kitty_flags.report_alternates = false;
    if ((k.sym == c.XKB_KEY_KP_Begin or k.sym == c.XKB_KEY_Begin) and kitty.int() != 0) {
        // Kitty uses the cursor-key final E, not Ghostty's 57427u.
        const mods = kittyMods(k.mods);
        if (kitty.report_events and k.action != .press) {
            const action: u8 = if (k.action == .repeat) 2 else 3;
            return writer.print("\x1b[1;{d}:{d}E", .{ mods + 1, action });
        }
        if (mods == 0) return writer.writeAll("\x1b[E");
        return writer.print("\x1b[1;{d}E", .{mods + 1});
    }
    const application = kitty.int() == 0 and applicationKeypad(t, k.sym);
    if (application) {
        // Ghostty's application keypad table omits these four XKB
        // symbols. Use the same SS3 modifier parameter as the other keys.
        const suffix: ?u8 = switch (k.sym) {
            c.XKB_KEY_KP_Space => ' ',
            c.XKB_KEY_KP_Tab => 'I',
            c.XKB_KEY_KP_Separator => 'l',
            c.XKB_KEY_KP_Equal => 'X',
            else => null,
        };
        if (suffix) |end| {
            const mods = keypadMods(k.mods);
            if (mods == 0) return writer.writeAll(&.{ 0x1b, 'O', end });
            return writer.print("\x1bO{d}{c}", .{ mods + 1, end });
        }
    }
    // Ghostty's numeric keypad entries return a literal byte for *any*
    // modifiers, ahead of Alt-prefix, Ctrl and modifyOtherKeys handling.
    // In numeric mode use the actual XKB text (or ordinary Return); keep
    // distinct identities for application keypad and Kitty reports.
    const key: Key = if (kitty.int() == 0 and isKeypad(k.sym) and !application) switch (k.sym) {
        c.XKB_KEY_KP_Enter => .enter,
        else => if (k.text.len != 0) .unidentified else physical(k),
    } else physical(k);
    // The legacy Ctrl encoder tests the raw chord, even when XKB used
    // Control to select a printable level. Don't turn that text into a
    // C0 byte via the physical key. Explicit protocols need the real chord.
    var modifiers = k.mods;
    const legacy = kitty.int() == 0 and !options.modify_other_keys_state_2;
    if (legacy and k.text.len != 0 and k.consumed.ctrl) modifiers.ctrl = false;
    var text = k.text;
    var shifted: [1]u8 = undefined;
    const base: u32 = if (k.text.len != 0) blk: {
        // Caps Lock and custom levels can produce lowercase under Shift,
        // even over a different base. Without the letter's case pair the
        // legacy encoder drops Shift, turning Ctrl+Shift+Z into suspend.
        if (legacy and modifiers.ctrl and modifiers.shift and text.len == 1) {
            const lower = std.ascii.toLower(text[0]);
            if (lower >= 'a' and lower <= 'z') {
                shifted[0] = std.ascii.toUpper(lower);
                text = &shifted;
                break :blk lower;
            }
        }
        break :blk keyScalar(k.base);
    } else blk: {
        if ((key.modifier() or key == .num_lock or key == .caps_lock) and !kitty.report_all) return;
        // Ghostty's Kitty table omits Menu, F26–35 and media keys.
        // Supply their protocol codepoints; the VT still handles
        // events and modifiers.
        if (key == .context_menu and kitty.int() != 0) break :blk 57363;
        // Non-text levels must never expose the base letter to
        // legacy Ctrl or Alt-prefix encoding.
        if (key != .unidentified) break :blk 0;
        if (kitty.int() == 0) return;
        break :blk switch (k.sym) {
            c.XKB_KEY_F26...c.XKB_KEY_F35 => 57389 + (k.sym - c.XKB_KEY_F26),
            // Older PC maps share XF86AudioPlay between dedicated
            // play and the combined play/pause button.
            c.XKB_KEY_XF86AudioPlay => if (k.code == c.KEY_PLAYPAUSE) 57430 else 57428,
            c.XKB_KEY_XF86AudioPause => 57429,
            c.XKB_KEY_XF86MediaPlayPause => 57430,
            c.XKB_KEY_XF86AudioStop => 57432,
            c.XKB_KEY_XF86AudioForward => 57433,
            c.XKB_KEY_XF86AudioRewind => 57434,
            c.XKB_KEY_XF86AudioNext => 57435,
            c.XKB_KEY_XF86AudioPrev => 57436,
            c.XKB_KEY_XF86AudioRecord => 57437,
            c.XKB_KEY_XF86AudioLowerVolume => 57438,
            c.XKB_KEY_XF86AudioRaiseVolume => 57439,
            c.XKB_KEY_XF86AudioMute => 57440,
            c.XKB_KEY_ISO_Level3_Shift => if (kitty.report_all) 57453 else return,
            c.XKB_KEY_ISO_Level5_Shift => if (kitty.report_all) 57454 else return,
            else => return,
        };
    };
    // A dedicated BackTab (including an XCompose result) has no
    // physical Shift press. Preserve its reverse direction while a real
    // key-up still reports the then-current modifiers.
    if (k.sym == c.XKB_KEY_ISO_Left_Tab and k.action != .release) modifiers.shift = true;
    try vt.input.encodeKey(writer, .{
        .action = k.action,
        .key = key,
        .mods = modifiers,
        .consumed_mods = k.consumed,
        .utf8 = text,
        .unshifted_codepoint = if (base >= 32 and base != 127) @intCast(base) else 0,
    }, options);
}

// An uppercase XKB level can sit over a different base letter. Ghostty
// folds capitals through that base for Caps Lock, which can turn Ctrl+A
// over Z into suspend. Use the actual ASCII letter, with the physical
// fallback only for non-Latin keys. Include the shell aliases for I/M/[/@.
const controls = blk: {
    var bytes: [128][2]u8 = undefined;
    for (&bytes, 0..) |*pair, i| pair.* = .{ 0x1b, @intCast(i) };
    break :blk bytes;
};

fn plainControl(k: Wayland.Key) ?[]const u8 {
    if (k.mods.super or (k.mods.shift and !k.consumed.shift)) return null;
    const ch = if (k.text.len == 1) std.ascii.toLower(k.text[0]) else if (!k.mods.shift) physical(k).codepoint() orelse return null else return null;
    // Shift may be needed to type punctuation, never to obtain a C0
    // letter chord. Ctrl+Shift+letter belongs to the modified-key encoder.
    const byte = switch (ch) {
        'a'...'z' => if (!k.mods.shift) ch - 'a' + 1 else return null,
        '[' => 27,
        '@' => 0,
        else => return null,
    };
    const pair = &controls[byte];
    return if (k.mods.alt and !k.consumed.alt) pair else pair[1..];
}

// Wheel steps are unmodified taps, never physical key repeats. Kitty
// overrides DECCKM and may require a release as part of the borrowed unit.
fn plainArrow(t: *const Terminal, key: Key, comptime wheel: bool) ?[]const u8 {
    const kitty = t.term.screens.active.kitty_keyboard.current();
    if (!wheel and kittyEnabled(kitty)) return null;
    const application = !kittyEnabled(kitty) and t.term.modes.get(.cursor_keys);
    switch (key) {
        inline .arrow_up, .arrow_down, .arrow_right, .arrow_left => |direction| {
            const final = comptime switch (direction) {
                .arrow_up => "A",
                .arrow_down => "B",
                .arrow_right => "C",
                .arrow_left => "D",
                else => unreachable,
            };
            if (wheel and kitty.report_events) return "\x1b[1;1:1" ++ final ++ "\x1b[1;1:3" ++ final;
            return if (application) "\x1bO" ++ final else "\x1b[" ++ final;
        },
        else => unreachable,
    }
}

/// Bytes already in their final wire format. The session can lend these
/// directly to a nonblocking write; a blocked write must retain its tail.
pub fn plainText(self: *Input, t: *const Terminal, event: Event) ?[]const u8 {
    switch (event) {
        .focus => |in| {
            // Invalidate the location even if reporting is disabled or the
            // queue rejects this transition. A new focus can reenter the
            // very same cell without any intervening pointer event.
            self.last_cell = null;
            if (!t.term.modes.get(.focus_event)) return "";
            return if (in) "\x1b[I" else "\x1b[O";
        },
        .commit => |text| {
            const kitty = t.term.screens.active.kitty_keyboard.current();
            return if (kitty.report_all and kitty.report_associated) null else text;
        },
        .arrow => |key| return if (t.term.modes.get(.mouse_alternate_scroll)) plainArrow(t, key, true) else "",
        .key => |k| {
            // DECARM applies equally to compositor and timer repeats. An
            // empty wire result also suppresses function keys and Kitty
            // reports before the session can enqueue or multiply them.
            if (k.action == .repeat and !t.term.modes.get(.autorepeat)) return "";
            if (k.action == .release) return if (t.term.screens.active.kitty_keyboard.current().report_events) null else "";
            if (k.text.len == 0) {
                // LNM changes the Return character, not Ctrl+M, application
                // keypad SS3 or an explicit modified-key report. Numeric
                // keypad Enter transmits the same newline as Return.
                if (k.sym == c.XKB_KEY_Return or k.sym == c.XKB_KEY_ISO_Enter or k.sym == c.XKB_KEY_KP_Enter) {
                    const kitty = t.term.screens.active.kitty_keyboard.current();
                    const newline = t.term.modes.get(.linefeed);
                    if (k.sym == c.XKB_KEY_KP_Enter and (kittyEnabled(kitty) or applicationKeypad(t, k.sym))) return null;
                    if (kitty.report_all or k.mods.ctrl or k.mods.shift or k.mods.super) return null;
                    if (k.mods.alt) {
                        if (kittyEnabled(kitty) or t.term.flags.modify_other_keys_2) return null;
                        return if (newline) "\x1b\r\n" else "\x1b\r";
                    }
                    return if (newline) "\r\n" else "\r";
                }
                // The legacy PC table applies DECBKM to Backspace and Ctrl+
                // Backspace but hardcodes DEL/BS for the other chords. Ctrl
                // reverses the mode independently of Shift and the Alt prefix.
                if (k.sym == c.XKB_KEY_BackSpace) {
                    const kitty = t.term.screens.active.kitty_keyboard.current();
                    if (kitty.report_all or (!k.mods.binding().empty() and
                        (t.term.flags.modify_other_keys_2 or kittyEnabled(kitty)))) return null;
                    const bs = t.term.modes.get(.backarrow_key_mode) != k.mods.ctrl;
                    if (k.mods.alt) return if (bs) "\x1b\x08" else "\x1b\x7f";
                    return if (bs) "\x08" else "\x7f";
                }
                if (!k.mods.binding().empty()) return null;
                return switch (k.sym) {
                    c.XKB_KEY_Up, c.XKB_KEY_Down, c.XKB_KEY_Left, c.XKB_KEY_Right => plainArrow(t, physical(k), false),
                    c.XKB_KEY_Tab => if (t.term.screens.active.kitty_keyboard.current().report_all) null else "\t",
                    c.XKB_KEY_Escape => if (kittyEnabled(t.term.screens.active.kitty_keyboard.current())) null else "\x1b",
                    else => null,
                };
            }
            const kitty = t.term.screens.active.kitty_keyboard.current();
            if (kittyEnabled(kitty)) {
                if (kitty.report_all or !k.mods.unset(k.consumed).binding().empty()) return null;
                // Single-symbol levels were filtered by Wayland. A string
                // with an embedded control needs an explicit key report.
                if (k.sym == c.XKB_KEY_NoSymbol) for (k.text) |byte| {
                    if (byte < 32 or byte == 127) return null;
                };
            } else {
                // Legacy text can be borrowed as a whole, even for long
                // multi-symbol levels. A consumed Ctrl or Alt selected the
                // text, but modifyOtherKeys 2 still needs the original chord.
                if (applicationKeypad(t, k.sym) or (t.term.flags.modify_other_keys_2 and !k.mods.binding().empty())) return null;
                if (k.mods.ctrl and !k.consumed.ctrl) return plainControl(k);
                if (k.mods.alt and !k.consumed.alt and t.term.modes.get(.alt_esc_prefix)) {
                    return if (k.text.len == 1) &controls[k.text[0]] else null;
                }
            }
            return k.text;
        },
        else => return null,
    }
}

fn mouseButton(button: u32) ?vt.input.MouseButton {
    return switch (button) {
        1 => .left,
        2 => .middle,
        3 => .right,
        else => null,
    };
}

// The caller has established that the mouse protocol and grid are current.
// Padding produces no hover. An implicit grab can deliver hundreds of
// motions beyond an edge that all clamp to the same cell or pixel.
pub fn sameMotion(self: *const Input, p: Wayland.Pointer, cw: u16, ch: u16) bool {
    const cell = self.last_cell orelse return false;
    const last = self.last_mouse.?;
    if (p.button == 0 and !inGrid(p, last.screen[0], last.screen[1])) return true;
    if (last.button != mouseButton(p.button) or last.shift != p.mods.shift or last.alt != p.mods.alt or last.ctrl != p.mods.ctrl) return false;
    const pixels = last.format == .sgr_pixels;
    const x = mousePosition(p.x, last.screen[0], pixels);
    const y = mousePosition(p.y, last.screen[1], pixels);
    return if (pixels) x == last.pixel[0] and y == last.pixel[1] else sameCell(cell, x, y, cw, ch);
}

fn sameCell(cell: vt.Coordinate, x: u32, y: u32, cw: u16, ch: u16) bool {
    return x -% (@as(u32, cell.x) * cw) < cw and y -% (cell.y * ch) < ch;
}

/// Append a report after plainText declined the event. The session owns
/// the grid lock and has already checked for a direct or borrowed write.
pub fn encodeReport(self: *Input, t: *Terminal, event: Event) !void {
    var bytes: std.Io.Writer.Allocating = .fromArrayList(std.heap.c_allocator, &t.replies);
    defer t.replies = bytes.toArrayList();
    const writer = &bytes.writer;
    const term = &t.term;
    switch (event) {
        .key => |k| try encodeKey(writer, t, k),
        .arrow, .focus => unreachable, // always handled by plainText
        .commit => |text| try encodeCommit(writer, text),
        .mouse => |m| {
            const p = m.pointer;
            const btn: ?vt.input.MouseButton = if (p.action == .wheel)
                (if (p.dy < 0) .four else .five)
            else
                mouseButton(p.button);
            if (btn == null and p.action != .motion) return;
            // The right and bottom edges are padding, not an extra pixel
            // of the last cell. Releases and grabbed drags still belong
            // to the application after leaving the grid.
            const size = mouseSize(t, m.cw, m.ch);
            const drag = btn != null and p.action == .motion;
            if (!drag and p.action != .release and !inGrid(p, size.screen.width, size.screen.height)) return;
            var opts = vt.input.MouseEncodeOptions.fromTerminal(term, size);
            opts.any_button_pressed = drag;
            // Changing modifiers, button or protocol changes the report
            // even when a high-resolution pointer stays inside one cell.
            const pixels = opts.format == .sgr_pixels;
            const x = mousePosition(p.x, size.screen.width, pixels);
            const y = mousePosition(p.y, size.screen.height, pixels);
            const context: MouseContext = .{
                .epoch = t.mouseEpoch(),
                .event = opts.event,
                .format = opts.format,
                .button = btn,
                .shift = p.mods.shift,
                .alt = p.mods.alt,
                .ctrl = p.mods.ctrl,
                .screen = .{ size.screen.width, size.screen.height },
                .pixel = if (pixels) .{ x, y } else .{ 0, 0 },
            };
            if (self.last_mouse == null or !std.meta.eql(self.last_mouse.?, context)) {
                self.last_cell = null;
                self.last_mouse = context;
            } else if (p.action == .motion) {
                if (self.last_cell) |cell| {
                    // The last report already located this cell. Test its
                    // pixel bounds without a second VT grid conversion.
                    if (pixels or sameCell(cell, x, y, m.cw, m.ch)) return;
                }
            }
            opts.last_cell = &self.last_cell;
            try vt.input.encodeMouse(writer, .{
                .action = switch (p.action) {
                    .press, .wheel => .press,
                    .release => .release,
                    .motion => .motion,
                },
                .button = btn,
                .mods = p.mods,
                .pos = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) },
            }, opts);
        },
    }
}

// Kitty reserves key zero for pure text and excludes C0, DEL and C1 controls.
fn encodeCommit(writer: *std.Io.Writer, text: []const u8) !void {
    if (try writeCodepoints(writer, text, "\x1b[0;;")) try writer.writeByte('u');
}

// Delay the separator until there is real associated text. Strip controls
// while emitting, without building a second UTF-8 string under the lock.
fn writeCodepoints(writer: *std.Io.Writer, text: []const u8, prefix: []const u8) !bool {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    var started = false;
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) continue;
        if (started) try writer.writeByte(':') else try writer.writeAll(prefix);
        try writer.print("{d}", .{cp});
        started = true;
    }
    return started;
}

// Capture both session encoding paths in a single stream for protocol tests.
fn encode(self: *Input, t: *Terminal, event: Event) !void {
    if (self.plainText(t, event)) |text| return t.replies.appendSlice(std.heap.c_allocator, text);
    try self.encodeReport(t, event);
}

test "LNM changes Return and numeric Enter but not control bytes or negotiated key reports" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Return, .base = c.XKB_KEY_Return, .code = 0, .text = "", .action = .press, .mods = .{}, .consumed = .{} };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[20h");
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.mods.alt = true;
    try input.encode(&t, .{ .key = k });
    k.mods = .{};
    k.sym = c.XKB_KEY_KP_Enter;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[?1035l\x1b=");
    try input.encode(&t, .{ .key = k });
    try input.encode(&t, .{ .key = .{ .sym = 'm', .base = 'm', .code = c.KEY_M, .text = "m", .action = .press, .mods = .{ .ctrl = true }, .consumed = .{} } });
    k.sym = c.XKB_KEY_ISO_Enter;
    k.action = .press;
    try t.write("\x1b[>3u");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[<2u\x1b[20l");
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\r\r\n\x1b\r\n\r\n\x1bOM\r\r\n\x1b[13u\x1b[13;1:3u\r", t.replies.items);
}

test "Kitty disambiguation keeps DECBKM until all keys are reported" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    const key: Event = .{ .key = .{ .sym = c.XKB_KEY_BackSpace, .base = c.XKB_KEY_BackSpace, .code = c.KEY_BACKSPACE, .text = "", .action = .press, .mods = .{ .num_lock = true }, .consumed = .{} } };
    try t.write("\x1b[?67h\x1b[>3u");
    try input.encode(&t, key);
    try t.write("\x1b[>11u");
    try input.encode(&t, key);
    try std.testing.expectEqualStrings("\x08\x1b[127;129u", t.replies.items);
}

test "DECBKM reverses modified Backspace without replacing explicit key protocols" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_BackSpace, .base = c.XKB_KEY_BackSpace, .code = c.KEY_BACKSPACE, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} };
    try t.write("\x1b[?67h");
    try input.encode(&t, .{ .key = k });
    k.mods.ctrl = true;
    k.mods.alt = true;
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.mods.ctrl = false;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k.action = .press;
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;0m\x1b[>11u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k.action = .press;
    try t.write("\x1b[<u\x1b[?67l");
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x08\x1b\x7f\x1b\x08\x1b[27;4;127~\x1b[127;4u\x1b[127;4:3u\x1b\x7f", t.replies.items);
}

test "Ctrl aliases work in a shell without bypassing modified-key protocols" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = 'i', .base = 'i', .code = c.KEY_I, .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press, .text = "i" };
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k = .{ .sym = '[', .base = '[', .code = c.KEY_LEFTBRACE, .mods = .{ .ctrl = true, .alt = true }, .consumed = .{}, .action = .repeat, .text = "[" };
    try input.encode(&t, .{ .key = k });
    k = .{ .sym = c.XKB_KEY_Cyrillic_es, .base = c.XKB_KEY_Cyrillic_es, .code = c.KEY_M, .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press, .text = "с" };
    try input.encode(&t, .{ .key = k });
    k.sym = 'm';
    k.base = 'm';
    k.text = "m";
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;0m\x1b[>3u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\t\x1b\x1b\r\x1b[27;5;109~\x1b[109;5u\x1b[109;5:3u", t.replies.items);
}

test "Ctrl follows an uppercase writing level instead of signalling through its base" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = 'A', .base = 'z', .code = c.KEY_Z, .text = "A", .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.mods.alt = true;
    try input.encode(&t, .{ .key = k });
    k.consumed.alt = true;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x01\x1b\x01\x01\x1b[122;7u\x1b[122;1:3u", t.replies.items);
}

test "Shift used to type a control alias preserves shell bytes and negotiated chords" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = '@', .base = '2', .code = c.KEY_2, .text = "@", .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true }, .action = .press };
    try input.encode(&t, .{ .key = k });
    k.mods.alt = true;
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.mods.alt = false;
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;0m\x1b[>3u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[<u");
    k.action = .press;
    k.sym = '[';
    k.base = '(';
    k.text = "[";
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x00\x1b\x00\x1b[27;6;64~\x1b[50;6:2u\x1b[50;6:3u\x1b", t.replies.items);
}

test "Control used to select text cannot become a physical interrupt or a C0 alias" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Cyrillic_es, .base = 'c', .code = c.KEY_C, .text = "с", .mods = .{ .ctrl = true, .alt = true }, .consumed = .{ .ctrl = true, .alt = true }, .action = .press };
    try input.encode(&t, .{ .key = k });
    k.code = c.KEY_M;
    k.base = 'm';
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("сс\x1b[109;7u\x1b[109;1:3u", t.replies.items);
}

test "Caps Lock cannot collapse Ctrl Shift Z into a suspend character" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = 'z', .base = 'z', .code = c.KEY_Z, .mods = .{ .ctrl = true, .shift = true, .caps_lock = true }, .consumed = .{ .shift = true, .caps_lock = true }, .action = .press, .text = "z" };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.mods.alt = true;
    try input.encode(&t, .{ .key = k });
    k.mods.alt = false;
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;0m\x1b[>31u");
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[122;6u\x1b[122;8u\x1b[27;6;122~\x1b[122;70:2u", t.replies.items);
}

test "an unchanged XKB level does not turn Ctrl Shift into shell signals" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = 'z', .base = 'z', .code = c.KEY_Z, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{}, .action = .press, .text = "z" };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.mods.shift = false;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[122;6u\x1b[122;6u\x1a", t.replies.items);
}

test "Ctrl Shift on a lowercase XKB level cannot suspend the shell or replace the Kitty base" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = 'z', .base = 'x', .code = c.KEY_X, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true }, .action = .press, .text = "z" };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.sym = 'Z';
    k.text = "Z";
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[122;6u\x1b[122;6u\x1b[120;6u\x1b[120;1:3u", t.replies.items);
}

test "legacy Ctrl does not turn multi-symbol XKB text into a physical-key interrupt" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[?1036h");
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_NoSymbol, .base = 'c', .code = c.KEY_C, .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press, .text = "ab" };
    try input.encode(&t, .{ .key = k });
    k.mods.alt = true;
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("ab\x1bab", t.replies.items);
}

test "Kitty associates multi-symbol XKB text without fabricating a key identity" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_NoSymbol, .base = c.XKB_KEY_NoSymbol, .code = c.KEY_A, .mods = .{}, .consumed = .{}, .action = .press, .text = "aé" };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>27u");
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k.base = 'a';
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("aé\x1b[0;;97:233u\x1b[0;;97:233u\x1b[97;;97:233u\x1b[97;1:3u", t.replies.items);
}

test "Kitty preserves text selected by Ctrl and Alt, but not a remaining binding" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[>31u");
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Cyrillic_es, .base = 'c', .code = c.KEY_C, .text = "с", .action = .press, .mods = .{ .ctrl = true, .alt = true }, .consumed = .{ .ctrl = true, .alt = true } };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.consumed.ctrl = false;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[99;7;1089u\x1b[99;7:2u\x1b[99;1:3u", t.replies.items);
}

test "Kitty alternates preserve a writing key remapped to space and its physical release" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[>31u");
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = ' ', .base = 'z', .code = c.KEY_A, .text = " ", .action = .press, .mods = .{ .shift = true }, .consumed = .{ .shift = true } };
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[122:32:97;2;32u\x1b[122::97;1:3u", t.replies.items);
}

test "Kitty strips C1 from associated key text without dropping the key or adjacent Latin-1" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[>31u");
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_NoSymbol, .base = 'a', .code = c.KEY_A, .mods = .{}, .consumed = .{}, .action = .press, .text = "\u{80}a\u{9b}£\u{9f}日" };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.text = "\u{85}\u{9c}";
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[97;;97:163:26085u\x1b[97;1:2u\x1b[97;1:3u", t.replies.items);
}

test "Kitty alternates alone preserve legacy controls and application key modes" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    try t.write("\x1b[?1h\x1b[?1035l\x1b=\x1b[?1007h\x1b[>4u");
    var k: Wayland.Key = .{ .sym = 'c', .base = 'c', .code = c.KEY_C, .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press, .text = "c" };
    try input.encode(&t, .{ .key = k });
    try input.encode(&t, .{ .key = .{ .sym = c.XKB_KEY_Escape, .base = c.XKB_KEY_Escape, .code = c.KEY_ESC, .mods = .{}, .consumed = .{}, .action = .press, .text = "" } });
    try input.encode(&t, .{ .key = .{ .sym = c.XKB_KEY_KP_1, .base = c.XKB_KEY_KP_End, .code = c.KEY_KP1, .mods = .{}, .consumed = .{}, .action = .press, .text = "1" } });
    try input.encode(&t, .{ .arrow = .arrow_up });
    try t.write("\x1b[>5u");
    k.mods.shift = true;
    k.consumed.shift = true;
    k.sym = 'C';
    k.text = "C";
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x03\x1b\x1bOq\x1bOA\x1b[99:67;6u", t.replies.items);
}

test "Kitty does not turn keypad or multi-symbol text into a shifted key" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    try t.write("\x1b[>31u");
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_KP_1, .base = c.XKB_KEY_KP_End, .code = c.KEY_KP1, .mods = .{ .shift = true }, .consumed = .{ .shift = true }, .action = .press, .text = "1" };
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k.action = .press;
    k.sym = c.XKB_KEY_NoSymbol;
    k.base = 'a';
    k.code = c.KEY_A;
    k.text = "21";
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[57400;2;49u\x1b[57400;2:3u\x1b[97;2;50:49u", t.replies.items);
}

test "DECARM suppresses text and encoded repeats but not a held key's release or wheel taps" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var key: Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .mods = .{}, .consumed = .{}, .action = .repeat, .text = "a" } };
    try t.write("\x1b[?8$p\x1b[?8s");
    try input.encode(&t, key);
    try t.write("\x1b[?8l\x1b[?8$p");
    try input.encode(&t, key);
    try t.write("\x1b[?1007h");
    try input.encode(&t, .{ .arrow = .arrow_up });
    try t.write("\x1b[>11u");
    key.key.action = .press;
    try input.encode(&t, key);
    key.key.action = .repeat;
    try input.encode(&t, key);
    key.key.action = .release;
    try input.encode(&t, key);
    try t.write("\x1b[?8r");
    key.key.action = .repeat;
    try input.encode(&t, key);
    try t.write("\x1b[?8l\x1bc");
    try input.encode(&t, key);
    try std.testing.expectEqualStrings("\x1b[?8;1$ya\x1b[?8;2$y\x1b[A\x1b[97u\x1b[97;1:3u\x1b[97;1:2ua", t.replies.items);
}

test "alternate wheel sends complete arrow taps only when Kitty requests transitions" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    try t.write("\x1b[?1049h\x1b[?1007h\x1b[?1h\x1b[>1u");
    try input.encode(&t, .{ .arrow = .arrow_down });
    try t.write("\x1b[>3u");
    try input.encode(&t, .{ .arrow = .arrow_up });
    try t.write("\x1b[>31u");
    try input.encode(&t, .{ .arrow = .arrow_down });
    try t.write("\x1b[<3u");
    try input.encode(&t, .{ .arrow = .arrow_up });
    try std.testing.expectEqualStrings("\x1b[B\x1b[1;1:1A\x1b[1;1:3A\x1b[1;1:1B\x1b[1;1:3B\x1bOA", t.replies.items);
}

test "navigation repeats distinguish DECCKM from modified and Kitty reports" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Left, .base = c.XKB_KEY_Left, .code = c.KEY_LEFT, .text = "", .mods = .{ .num_lock = true }, .consumed = .{}, .action = .repeat };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[?1h\x1b[?1007h");
    try input.encode(&t, .{ .key = k });
    try input.encode(&t, .{ .arrow = .arrow_down });
    k.mods.ctrl = true;
    try input.encode(&t, .{ .key = k });
    k.mods.ctrl = false;
    try t.write("\x1b[>3u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[D\x1bOD\x1bOB\x1b[1;5D\x1b[1;129:2D\x1b[1;129:3D", t.replies.items);
}

test "input follows terminal modes for cursor keys and mouse tracking" {
    var t: Terminal = undefined;
    try t.init(80, 24);
    defer t.deinit();
    var input: Input = .{};
    const eq = std.testing.expectEqualStrings;
    try input.encode(&t, .{ .key = .{ .sym = 'c', .base = 'c', .code = c.KEY_C, .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press, .text = "c" } });
    try eq("\x03", t.replies.items);
    const up: Event = .{ .key = .{ .sym = c.XKB_KEY_Up, .base = c.XKB_KEY_Up, .code = c.KEY_UP, .mods = .{}, .consumed = .{}, .action = .press, .text = "" } };
    t.replies.clearRetainingCapacity();
    try input.encode(&t, up);
    try eq("\x1b[A", t.replies.items);
    try t.write("\x1b[?1h\x1b[?1000h\x1b[?1006h");
    t.replies.clearRetainingCapacity();
    try input.encode(&t, up);
    try eq("\x1bOA", t.replies.items);
    t.replies.clearRetainingCapacity();
    try input.encode(&t, .{ .mouse = .{ .pointer = .{ .action = .press, .button = 1, .mods = .{}, .x = 21, .y = 22, .dy = 0, .clicks = 1 }, .cw = 10, .ch = 20 } });
    try eq("\x1b[<0;3;2M", t.replies.items);
    try t.write("\x1b[?1003h");
    var mouse: Event = .{ .mouse = .{ .pointer = .{ .action = .wheel, .button = 0, .mods = .{}, .x = -4, .y = 22, .dy = 1, .clicks = 0 }, .cw = 10, .ch = 20 } };
    try input.encode(&t, mouse);
    mouse.mouse.pointer.action = .press;
    mouse.mouse.pointer.button = 1;
    try input.encode(&t, mouse);
    mouse.mouse.pointer.action = .motion;
    try input.encode(&t, mouse);
    mouse.mouse.pointer.action = .release;
    try input.encode(&t, mouse);
    try eq("\x1b[<0;3;2M\x1b[<32;1;2M\x1b[<0;1;2m", t.replies.items);
}

test "dedicated BackTab goes backwards even without a physical Shift key" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_ISO_Left_Tab, .base = c.XKB_KEY_ISO_Left_Tab, .code = c.KEY_A, .mods = .{}, .consumed = .{}, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;2m");
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[Z\x1b[27;2;9~\x1b[9;2u\x1b[9;1:3u", t.replies.items);
}

test "consumed Shift text retains modifyOtherKeys, Kitty release and keypad semantics" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = 'A', .base = 'a', .code = c.KEY_A, .mods = .{ .shift = true }, .consumed = .{ .shift = true }, .action = .press, .text = "A" };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;0m\x1b[?1035l\x1b=");
    try input.encode(&t, .{ .key = .{ .sym = c.XKB_KEY_KP_1, .base = c.XKB_KEY_KP_End, .code = c.KEY_KP1, .mods = .{}, .consumed = .{}, .action = .press, .text = "1" } });
    try t.write("\x1b[>3u");
    k.sym = c.XKB_KEY_Cyrillic_ES;
    k.base = c.XKB_KEY_Cyrillic_es;
    k.code = c.KEY_C;
    k.text = "С";
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("A\x1b[27;2;65~\x1bOqС\x1b[1089;2:3u", t.replies.items);
}

test "Alt borrows shifted ASCII only in legacy prefix mode" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    const k: Wayland.Key = .{ .sym = '?', .base = '/', .code = c.KEY_SLASH, .text = "?", .action = .repeat, .mods = .{ .alt = true, .shift = true }, .consumed = .{ .shift = true } };
    try t.write("\x1b[?1036h");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[?1036l");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>3u");
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b??\x1b[27;4;63~\x1b[47;4:2u", t.replies.items);
}

test "numeric keypad repeats honor Alt, Ctrl and modified-key reports until application mode" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    try t.write("\x1b[?1036h\x1b[20h");
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_KP_2, .base = c.XKB_KEY_KP_Down, .code = c.KEY_KP2, .mods = .{ .alt = true, .num_lock = true }, .consumed = .{ .num_lock = true }, .action = .press, .text = "2" };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.mods = .{ .ctrl = true, .num_lock = true };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;2m");
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_KP_Enter;
    k.text = "";
    k.mods = .{ .alt = true };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>4;0m");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[?1035l\x1b=");
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b2\x00\x1b[27;5;50~\x1b[27;3;13~\x1b\r\n\x1bO3M", t.replies.items);
}

test "application keypad keeps separator, equal, space and tab distinct from typing keys" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_KP_Separator, .base = c.XKB_KEY_KP_Separator, .code = c.KEY_KPCOMMA, .mods = .{}, .consumed = .{}, .action = .press, .text = "," };
    try t.write("\x1b[?1035h\x1b=");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[?1035l");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    k.sym = c.XKB_KEY_KP_Tab;
    k.text = "";
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_KP_Space;
    k.text = " ";
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_KP_Equal;
    k.text = "=";
    k.mods = .{ .ctrl = true, .num_lock = true };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    k.action = .press;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings(",\x1bOl\x1bOI\x1bO \x1bO5X\x1b[57415u", t.replies.items);
}

test "keypad Begin follows cursor mode only in legacy mode and pairs Kitty events" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_KP_Begin, .base = c.XKB_KEY_KP_Begin, .code = c.KEY_KP5, .mods = .{}, .consumed = .{}, .action = .press, .text = "" };
    try t.write("\x1b[?1h");
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>1u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>31u");
    k.sym = c.XKB_KEY_Begin;
    k.action = .press;
    k.mods = .{ .ctrl = true, .num_lock = true };
    try input.encode(&t, .{ .key = k });
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods.ctrl = false;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1bOE\x1b[E\x1b[1;133E\x1b[1;133:2E\x1b[1;129:3E", t.replies.items);
}

test "Kitty identifies the second Shift in a both_shiftlock chord" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[>11u");
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Shift_Lock, .base = c.XKB_KEY_Shift_R, .code = c.KEY_RIGHTSHIFT, .mods = .{ .shift = true }, .consumed = .{ .shift = true }, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[57447;2u\x1b[57447;2:3u", t.replies.items);
}

test "Kitty sees the same Alt key if Shift changes before release" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[>11u");
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Meta_L, .base = c.XKB_KEY_Alt_L, .code = c.KEY_LEFTALT, .mods = .{ .alt = true, .shift = true }, .consumed = .{ .shift = true }, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_Alt_L;
    k.action = .release;
    k.mods = .{};
    k.consumed = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[57443;4u\x1b[57443;1:3u", t.replies.items);
}

test "a non-text Alt level cannot type its base, and Kitty pairs modified PC keys" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    try t.write("\x1b[?1036h");
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Alt_R, .base = 'x', .code = c.KEY_X, .mods = .{ .alt = true }, .consumed = .{}, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    k.sym = c.XKB_KEY_Sys_Req;
    k.base = c.XKB_KEY_Print;
    try input.encode(&t, .{ .key = k });
    k.sym = k.base;
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_Break;
    k.base = c.XKB_KEY_Pause;
    k.action = .press;
    k.mods.ctrl = true;
    try input.encode(&t, .{ .key = k });
    k.sym = k.base;
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[57361;3u\x1b[57361;1:3u\x1b[57362;5u\x1b[57362;1:3u", t.replies.items);
}

test "Kitty reports Menu, high function keys and level shifts only in the requested modes" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_Menu, .base = 'c', .code = c.KEY_C, .mods = .{}, .consumed = .{}, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>3u");
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_F35;
    k.mods.ctrl = true;
    k.action = .repeat;
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_ISO_Level3_Shift;
    k.action = .press;
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[29~\x1b[57363u\x1b[57398;5:2u\x1b[57453;5u\x1b[57453;5:3u", t.replies.items);
}

test "Kitty pairs media keys and printable levels over a non-text base" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_XF86AudioPlay, .base = c.XKB_KEY_XF86AudioPlay, .code = c.KEY_PLAYPAUSE, .mods = .{}, .consumed = .{}, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    try t.write("\x1b[>11u");
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    try input.encode(&t, .{ .key = k });
    k.action = .press;
    k.code = c.KEY_PLAY;
    try input.encode(&t, .{ .key = k });
    k = .{ .sym = '?', .base = c.XKB_KEY_F1, .code = c.KEY_C, .mods = .{ .shift = true }, .consumed = .{ .shift = true }, .action = .press, .text = "?" };
    try input.encode(&t, .{ .key = k });
    k.action = .release;
    k.mods = .{};
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x1b[57430u\x1b[57430;1:3u\x1b[57428u\x1b[63;2u\x1b[63;1:3u", t.replies.items);
}

test "silent XKB actions on letter keys cannot send a Control byte" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    var k: Wayland.Key = .{ .sym = c.XKB_KEY_ISO_Level3_Shift, .base = c.XKB_KEY_ISO_Level3_Shift, .code = c.KEY_C, .mods = .{ .ctrl = true }, .consumed = .{}, .action = .press, .text = "" };
    try input.encode(&t, .{ .key = k });
    k.sym = c.XKB_KEY_NoSymbol;
    k.base = c.XKB_KEY_NoSymbol;
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("", t.replies.items);
    k.sym = c.XKB_KEY_Cyrillic_es;
    k.base = k.sym;
    k.text = "с";
    try input.encode(&t, .{ .key = k });
    try std.testing.expectEqualStrings("\x03", t.replies.items);
}

test "grid padding cannot click the last cell or swallow the end of a drag" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[?1003h\x1b[?1006h");
    var input: Input = .{};
    var ev: Event = .{ .mouse = .{ .pointer = .{ .action = .press, .button = 1, .x = 400, .y = 8, .dy = 0, .clicks = 1, .mods = .{} }, .cw = 10, .ch = 20 } };
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 12;
    ev.mouse.pointer.y = 160;
    try input.encode(&t, ev);
    ev.mouse.pointer.action = .wheel;
    ev.mouse.pointer.dy = 1;
    try input.encode(&t, ev);
    ev.mouse.pointer.y = 159.75;
    ev.mouse.pointer.action = .press;
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 400;
    ev.mouse.pointer.action = .motion;
    try input.encode(&t, ev);
    ev.mouse.pointer.action = .release;
    try input.encode(&t, ev);
    try input.encode(&t, .{ .commit = "日本語" });
    try std.testing.expectEqualStrings("\x1b[<0;2;8M\x1b[<32;40;8M\x1b[<0;40;8m日本語", t.replies.items);
}

test "legacy drags retain releases past column 223 and pixel reports count from one" {
    var t: Terminal = undefined;
    try t.init(240, 8);
    defer t.deinit();
    try t.write("\x1b[?1002h");
    var input: Input = .{};
    var ev: Event = .{ .mouse = .{ .pointer = .{ .action = .press, .button = 1, .x = 9.9999999, .y = 0, .dy = 0, .clicks = 1, .mods = .{} }, .cw = 10, .ch = 20 } };
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 2300;
    ev.mouse.pointer.action = .motion;
    try input.encode(&t, ev);
    ev.mouse.pointer.action = .release;
    try input.encode(&t, ev);
    try std.testing.expectEqualStrings("\x1b[M !!\x1b[M@\xff!\x1b[M#\xff!", t.replies.items);
    t.replies.clearRetainingCapacity();
    try t.write("\x1b[?1016h");
    ev.mouse.pointer.action = .press;
    ev.mouse.pointer.x = 0;
    ev.mouse.pointer.y = 20.25;
    try input.encode(&t, ev);
    ev.mouse.pointer.action = .release;
    ev.mouse.pointer.x = 1_000_000;
    ev.mouse.pointer.y = -9;
    try input.encode(&t, ev);
    try std.testing.expectEqualStrings("\x1b[<0;1;21M\x1b[<0;2400;1m", t.replies.items);
}

test "mouse motion deduplicates only within one protocol and modifier state" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[?1003h\x1b[?1006h");
    var input: Input = .{};
    var ev: Event = .{ .mouse = .{ .pointer = .{ .action = .motion, .button = 0, .x = 12, .y = 12, .dy = 0, .clicks = 0, .mods = .{} }, .cw = 10, .ch = 20 } };
    try input.encode(&t, ev);
    ev.mouse.pointer.x += 1;
    try input.encode(&t, ev);
    ev.mouse.pointer.mods.ctrl = true;
    try input.encode(&t, ev);
    try input.encode(&t, ev);
    try t.write("\x1b[?1003l\x1b[?1003h");
    try input.encode(&t, ev);
    try t.write("\x1b[?1002h");
    ev.mouse.pointer.button = 1;
    try input.encode(&t, ev);
    try std.testing.expectEqualStrings("\x1b[<35;2;1M\x1b[<51;2;1M\x1b[<51;2;1M\x1b[<48;2;1M", t.replies.items);
}

test "pixel motion coalesces fractional positions without losing changes or repeating drags outside the grid" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[?1003h\x1b[?1016h");
    var input: Input = .{};
    var ev: Event = .{ .mouse = .{ .pointer = .{ .action = .motion, .button = 0, .x = 12.25, .y = 12, .dy = 0, .clicks = 0, .mods = .{} }, .cw = 10, .ch = 20 } };
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 12.75;
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 13;
    try input.encode(&t, ev);
    ev.mouse.pointer.mods.ctrl = true;
    try input.encode(&t, ev);
    try input.encode(&t, .{ .focus = false });
    try input.encode(&t, ev);
    try std.testing.expectEqualStrings("\x1b[<35;13;13M\x1b[<35;14;13M\x1b[<51;14;13M\x1b[<51;14;13M", t.replies.items);
    t.replies.clearRetainingCapacity();
    ev.mouse.pointer.mods.ctrl = false;
    ev.mouse.pointer.button = 1;
    ev.mouse.pointer.action = .press;
    try input.encode(&t, ev);
    ev.mouse.pointer.action = .motion;
    ev.mouse.pointer.x = 13.75;
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 410;
    try input.encode(&t, ev);
    ev.mouse.pointer.x = 460;
    try input.encode(&t, ev);
    ev.mouse.pointer.action = .release;
    try input.encode(&t, ev);
    try std.testing.expectEqualStrings("\x1b[<0;14;13M\x1b[<32;400;13M\x1b[<0;400;13m", t.replies.items);
}

test "alternate wheel obeys DEC 1007 and Kitty only reports requested releases" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    var input: Input = .{};
    try t.write("\x1b[?1049h\x1b[?1007l");
    try input.encode(&t, .{ .arrow = .arrow_down });
    const release: Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .mods = .{}, .consumed = .{}, .action = .release, .text = "a" } };
    try input.encode(&t, release);
    try std.testing.expectEqualStrings("", t.replies.items);
    try t.write("\x1b[?1007h");
    try input.encode(&t, .{ .arrow = .arrow_down });
    try t.write("\x1b[>11u");
    try input.encode(&t, release);
    try std.testing.expectEqualStrings("\x1b[B\x1b[97;1:3u", t.replies.items);
}
