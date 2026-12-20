const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const Settings = @import("config.zig").Settings;
const Terminal = @This();
const alloc = std.heap.c_allocator;
const Handler = vt.TerminalStream.Handler;
const Action = vt.StreamAction;
const Ref = ?*vt.Pin;
const RGB = vt.color.RGB;
const default_settings: Settings = .{};
const light_palette = ansiPalette(.{
    0x202937, 0x9b2237, 0x116241, 0x805300, 0x1b51a5, 0x753596, 0x00626e, 0xd4dce6,
    0x536070, 0xc32b43, 0x08784f, 0x936000, 0x2463c4, 0x903caf, 0x00737d, 0xffffff,
});
const dark_palette = ansiPalette(.{
    0x293245, 0xf77d88, 0x74d9af, 0xf3cb7c, 0x80afff, 0xc9a0fb, 0x76d9df, 0xc6d0e0,
    0x8290a7, 0xff929b, 0x97ecc4, 0xffdb95, 0x9fc5ff, 0xdcbbff, 0x9df4ef, 0xffffff,
});

fn ansiPalette(colors: [16]u24) vt.color.Palette {
    var result = vt.color.default;
    for (colors, 0..) |color, i| result[i] = rgb(color);
    return result;
}

fn paletteFor(bg: RGB) *const vt.color.Palette {
    return if (bg.perceivedLuminance() < 0.5) &dark_palette else &light_palette;
}

fn rgb(value: u24) RGB {
    return @bitCast(@byteSwap(value));
}

fn rgba(color: RGB) u32 {
    return 0xff000000 | @as(u32, @as(u24, @bitCast(color)));
}

// Only application ink follows the canvas. Do not reinterpret the
// program's palette, including an explicitly invisible foreground.
pub const Chrome = struct {
    command: u32 = rgba(rgb(0x154ea5)),
    success: u32 = rgba(rgb(0x096349)),
    failure: u32 = rgba(rgb(0xb3273e)),
    muted: u32 = rgba(rgb(0x506278)),
    rule: u32 = rgba(rgb(0xbbc8d8)),
    panel: u32 = rgba(rgb(0xe9eff7)),

    const light: Chrome = .{};
    const dark: Chrome = .{
        .command = rgba(rgb(0x92bcff)),
        .success = rgba(rgb(0x77dfb2)),
        .failure = rgba(rgb(0xff939e)),
        .muted = rgba(rgb(0x91a2ba)),
        .rule = rgba(rgb(0x303e51)),
        .panel = rgba(rgb(0x1a2534)),
    };

    // The panel has its own opaque background. Always use its paired ink,
    // even when a custom canvas needs stronger contrast for the history.
    pub fn prompt(self: *const Chrome) *const Chrome {
        return if (self.panel == light.panel) &light else &dark;
    }

    fn on(background: u32) Chrome {
        if (background == rgba(rgb(default_settings.background))) return light;
        const luma = level(background);
        const high = contrasting(luma);
        var colors = if (high == 0xff000000) light else dark;
        // WCAG AA for text; the decorative rule stays deliberately subtle.
        inline for (.{ "command", "success", "failure", "muted", "rule" }) |name| {
            const ink = &@field(colors, name);
            const minimum = comptime if (std.mem.eql(u8, name, "rule")) 1.5 else 4.5;
            if (!fits(luma, level(ink.*), minimum)) ink.* = high;
        }
        return colors;
    }

    // Evaluate Ghostty's sRGB transfer once for each byte, not three
    // powers for every ANSI span under a moving selection. Equal channels
    // have the same linear component and their weights sum to one.
    const linear = blk: {
        @setEvalBranchQuota(2_000_000);
        var table: [256]f64 = undefined;
        for (&table, 0..) |*v, i| {
            const channel: u8 = @intCast(i);
            v.* = (RGB{ .r = channel, .g = channel, .b = channel }).luminance();
        }
        break :blk table;
    };

    pub fn level(color: u32) f64 {
        const channels: RGB = @bitCast(@as(u24, @truncate(color)));
        return 0.2126 * linear[channels.r] + 0.7152 * linear[channels.g] + 0.0722 * linear[channels.b] + 0.05;
    }

    pub fn fits(canvas: f64, ink: f64, comptime minimum: f64) bool {
        return @max(canvas, ink) >= minimum * @min(canvas, ink);
    }

    // Only the configured cursor uses perceptual equality: two deliberate
    // hues may have equal luminance. Use the CSS Color 4 ΔEOK JND (0.02)
    // for that case, not three byte comparisons or a global palette change.
    fn oklab(color: u32) @Vector(3, f64) {
        const channels: RGB = @bitCast(@as(u24, @truncate(color)));
        const r = linear[channels.r];
        const g = linear[channels.g];
        const b = linear[channels.b];
        // Ottosson's linear sRGB to Oklab matrices (bottosson.github.io/posts/oklab).
        const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
        const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
        const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
        return .{
            0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
        };
    }

    pub fn cursorInk(under: u32, configured: u32, highlighted: bool) u32 {
        const canvas = level(under);
        if (fits(canvas, level(configured), 3)) return configured;
        if (!highlighted and under != configured) {
            const delta = oklab(under) - oklab(configured);
            if (@reduce(.Add, delta * delta) >= 0.02 * 0.02) return configured;
        }
        return contrasting(canvas);
    }

    pub fn contrasting(canvas: f64) u32 {
        return if (canvas * canvas > 0.05 * 1.05) 0xff000000 else 0xffffffff;
    }
};

pub fn now() i64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &ts) != 0) @panic("monotonic clock unavailable");
    return ts.tv_sec * 1_000_000 + @divTrunc(ts.tv_nsec, 1000);
}

const Coord = vt.Coordinate;

fn before(a: Coord, b: Coord) bool {
    return a.y < b.y or (a.y == b.y and a.x < b.x);
}

// At the right margin OSC can arrive while the VT cursor still points at
// the last printed cell. Advance only after resolving the pin through reflow.
fn boundary(pin: ?Coord, after: bool, cols: u16) Coord {
    var p = pin orelse return .{};
    if (after) {
        p.x += 1;
        if (p.x == cols) return .{ .y = p.y + 1 };
    }
    return p;
}

// Half-open ranges. A command and its output can share a physical row.
const Span = struct {
    start: Coord,
    stop: Coord,

    fn rows(span: Span) u32 {
        if (!before(span.start, span.stop)) return 0;
        return span.stop.y - span.start.y + @as(u32, @intFromBool(span.stop.x != 0));
    }

    fn columns(span: Span, row: u32, cols: u16) struct { u16, u16 } {
        return .{ if (row == span.start.y) span.start.x else 0, if (row == span.stop.y) span.stop.x else cols };
    }
};

const View = struct {
    divider_rows: u32,
    command: Span,
    output: Span,

    fn rows(v: View) u32 {
        const count = v.command.rows() + v.output.rows();
        return if (count == 0) 0 else v.divider_rows + count;
    }

    fn outputOffset(v: View) u32 {
        return v.divider_rows + v.command.rows();
    }

    // C can precede CRLF or a wide character that wraps. Neither an
    // unused suffix nor a wrap spacer alone is a line of output.
    fn emptySuffix(v: View, scan: *Scan, finished: bool) bool {
        const start = v.output.start;
        const stop = v.output.stop;
        if (start.x == 0 or start.y >= stop.y or
            (!finished and start.y + 1 == stop.y and stop.x == 0)) return false;
        const p = scan.pin(start.y);
        const page = p.node.page();
        const row = page.getRow(p.y);
        const tail = page.getCells(row)[start.x..];
        // Cursor-created gaps before a soft wrap are interior columns
        // of the output, even if all printed text is on the next row.
        if (row.wrap) return tail.len == 1 and tail[0].wide == .spacer_head;
        return vt.Cell.isEmptyAll(tail);
    }

    fn skipSuffix(v: *View) void {
        v.output.start = .{ .y = v.output.start.y + 1 };
    }
};

// A paused viewport inside live output must survive prefix eviction. A
// viewport in older commands must instead move by the growing block's
// projected height, even when the output cursor moves backwards.
const Reading = struct {
    pin: Ref,
    role: Role,
    block_id: u64,
    older: ?u32 = null,

    fn init(t: *Terminal, line: *const Line) !Reading {
        var r = Reading{ .pin = null, .role = line.role, .block_id = line.block_id };
        if (line.role != .divider) {
            var pos = line.pin;
            pos.x = line.first;
            r.pin = try t.track(pos);
        }
        return r;
    }

    fn within(r: Reading, view: View, p: Coord) ?u32 {
        const offset = if (r.role == .command)
            view.divider_rows + (p.y -| view.command.start.y)
        else
            view.outputOffset() + (p.y -| view.output.start.y);
        // Erasing a progress display can leave the tracked pin in blank
        // screen space. Never take that for an older command.
        return if (offset < view.rows()) offset else null;
    }

    fn resolve(r: Reading, scan: *Scan, view: View, t: *Terminal) ?u32 {
        const active = scan.tail_top + scan.tail.rows() - t.rows;
        const p = scan.historical(r.pin, &t.reading_page, active);
        if (r.older) |rows| return view.rows() + rows;
        return r.within(view, p orelse return 0);
    }

    // Reflow can change both the height of the intervening commands and
    // the row within this block. Eviction can also clip its prefix.
    fn remap(r: Reading, t: *Terminal, pages: *vt.PageList, first: usize) ?u32 {
        const index = t.blockIndex(r.block_id) orelse return null;
        const archived_start = t.blocks.len - t.archived.count;
        var scan = Scan.init(pages);
        var rows: u32 = 0;
        for (first..@min(index, archived_start)) |i| {
            if (t.blocks.atPtr(i).view(&scan, t, 0)) |v| rows += v.rows();
        }
        const target = t.blocks.atPtr(index);
        if (index > archived_start) {
            const newest = t.blocks.atPtr(archived_start).starts.history.through;
            rows += @intCast(newest - target.starts.history.through);
        }
        if (r.role == .divider) return rows;
        const v = target.view(&scan, t, 0) orelse return null;
        return rows + (r.within(v, scan.position(r.pin) orelse return null) orelse return null);
    }
};

// Scrollback is immutable except for prefix removal and resize. Keep one
// pin for the whole archive, not one per command: Ghostty visits every
// tracked pin when recycling pages and moving rows. The anchor's absolute
// row tells us how much was evicted whenever the first page changes.
const Archive = struct {
    count: usize = 0,
    anchor: Ref = null,
    anchor_y: u64 = 0,
    origin: u64 = 0,
    head_serial: u64 = 0,

    fn sync(a: *Archive, pages: *vt.PageList) void {
        const pin = a.anchor orelse return;
        const head = pages.pages.first.?.serial;
        if (a.head_serial == head) return;
        a.head_serial = head;
        var scan = Scan.init(pages);
        a.origin = if (scan.position(pin)) |at| a.anchor_y - at.y else a.anchor_y + 1;
    }

    fn remove(a: *Archive, pages: *vt.PageList) void {
        a.count -= 1;
        if (a.count != 0) return;
        pages.untrackPin(a.anchor.?);
        a.* = .{};
    }
};

// Every active marker follows a VT pin. Immutable history stores offsets
// from each block's end until the block returns to the active grid.
const Block = struct {
    id: u64,
    starts: union(enum) {
        tracked: struct { input: Ref, output: Ref },
        history: struct { input: ?Coord, output: ?Coord, end_x: u16, end_y: u64, through: u64, skip_suffix: bool },
    },
    end: Ref = null,
    input_after: bool,
    output_after: bool,
    end_after: bool = false,
    started: i64,
    elapsed: ?i64 = null,
    status: ?i32 = null,

    fn free(b: Block, self: *Terminal, pages: *vt.PageList) void {
        switch (b.starts) {
            .tracked => |pins| {
                if (pins.input) |p| pages.untrackPin(p);
                if (pins.output) |p| pages.untrackPin(p);
            },
            .history => self.archived.remove(pages),
        }
        if (b.end) |p| pages.untrackPin(p);
    }

    // Convert in either direction. A distance beyond the top of the page
    // list means that this part of the command has since been evicted.
    fn relative(pos: ?Coord, end: Coord) ?Coord {
        const p = pos orelse return null;
        return if (p.y <= end.y) .{ .x = p.x, .y = end.y - p.y } else null;
    }

    fn restore(pages: *vt.PageList, end: *vt.Pin, offset: ?Coord) !Ref {
        const d = offset orelse return null;
        var pin = end.up(d.y) orelse return null;
        pin.x = d.x;
        return try pages.trackPin(pin);
    }

    fn bounds(b: *const Block, scan: *Scan, t: *const Terminal, live_end: u32) ?View {
        const cols = t.cols;
        const end: ?Coord = switch (b.starts) {
            .tracked => scan.position(b.end),
            .history => |d| .{ .x = d.end_x, .y = @intCast(d.end_y - t.archived.origin) },
        };
        if (b.elapsed != null and end == null) return null;
        const stop: Coord = if (end != null) boundary(end, b.end_after, cols) else .{ .y = live_end };
        const output = boundary(switch (b.starts) {
            .tracked => |pins| scan.position(pins.output),
            .history => |d| relative(d.output, end.?),
        }, b.output_after, cols);
        const input = boundary(switch (b.starts) {
            .tracked => |pins| scan.position(pins.input),
            .history => |d| relative(d.input, end.?),
        }, b.input_after, cols);
        return .{
            .divider_rows = @intFromBool(t.show_command_separators == .full),
            .command = .{ .start = input, .stop = output },
            .output = .{ .start = output, .stop = stop },
        };
    }

    // Cursor motion can leave a marker deep in the unprinted suffix.
    // Ghostty clamps such pins to the space left on the destination row.
    // Even widening can split off text when a continuation joins a prefix.
    // Track the last real cell, never trimming interior gaps or soft wraps.
    const Gap = struct {
        pin: Ref = null,
        width: u16 = 0,

        fn restore(g: Gap) void {
            if (valid(g.pin)) g.pin.?.* = g.pin.?.rightClamp(g.width);
        }
    };

    fn settle(ref: Ref, after: bool) Gap {
        if (!after or !valid(ref)) return .{};
        const p = ref.?;
        if (p.x == 0) return .{};
        const rac = p.rowAndCell();
        if (rac.row.wrap or !rac.cell.isEmpty()) return .{};
        const cells = p.cells(.all);
        if (!vt.Cell.isEmptyAll(cells[p.x + 1 ..])) return .{};
        const x = p.x;
        p.x = reflowLength(cells[0..x]) -| 1;
        return .{ .pin = p, .width = x - p.x };
    }

    fn settleMarkers(b: *const Block) void {
        _ = settle(b.end, b.end_after);
        _ = settle(b.starts.tracked.output, b.output_after);
        _ = settle(b.starts.tracked.input, b.input_after);
    }

    // Rewrapping can both introduce a wide spacer after C and join the
    // first output glyph back onto its command. Re-evaluate the suffix
    // on the new grid before publishing cumulative history heights.
    fn archivedRows(b: *Block, scan: *Scan, t: *const Terminal) u32 {
        var v = b.bounds(scan, t, 0).?;
        b.starts.history.skip_suffix = v.emptySuffix(scan, true);
        if (b.starts.history.skip_suffix) v.skipSuffix();
        return v.rows();
    }

    fn view(b: *const Block, scan: *Scan, t: *Terminal, live_end: u32) ?View {
        // A long command can straddle scrollback and the active grid even
        // after D. Its end still moves, but B and C no longer can. Avoid
        // walking all the way back to them on every prompt redraw.
        if (b.starts == .tracked) if (t.prefix) |prefix| {
            if (prefix.id == b.id and prefix.head == scan.head.serial) return .{
                .divider_rows = @intFromBool(t.show_command_separators == .full),
                .command = prefix.command,
                .output = .{
                    .start = prefix.output,
                    .stop = if (b.elapsed == null) .{ .y = live_end } else boundary(scan.position(b.end) orelse return null, b.end_after, t.cols),
                },
            };
        };
        var v = b.bounds(scan, t, live_end) orelse return null;
        // Once the marker itself is evicted, the first retained row is
        // real output even if the original command suffix was empty.
        const skip = switch (b.starts) {
            .tracked => v.emptySuffix(scan, b.elapsed != null),
            .history => |d| d.skip_suffix and v.output.start.x != 0,
        };
        if (skip) v.skipSuffix();
        if (b.starts == .tracked and v.command.stop.y < scan.tail_top + scan.tail.rows() - t.rows and !before(v.command.stop, v.command.start)) {
            t.prefix = .{ .id = b.id, .head = scan.head.serial, .command = v.command, .output = v.output.start };
        }
        return v;
    }
};

const Role = enum { grid, prompt, command, output, divider };

/// Borrowed from the terminal until the next write, resize or frame.
pub const Line = struct {
    role: Role,
    row: u32 = 0,
    first: u16 = 0,
    limit: u16 = 0,
    header: ?*const Block = null,
    wrapped: bool = false,
    dirty: bool = true,
    fingerprint: u64 = 0,
    measured_end: ?u16 = null,
    mark_scalars: u32 = 0,
    id: u64 = 0,
    block_id: u64 = 0,
    pin: vt.Pin = undefined,
};

/// Style only: safe to share across codepoints, wide cells and clusters.
pub const Paint = struct {
    invisible: bool,
    fg: u32,
    bg: u32,
    explicit_bg: bool = false,
    bold: bool,
    italic: bool,
    underline: u8,
    underline_color: ?u32,
    strike: bool,
    overline: bool,
};

const Cursor = struct {
    visible: bool,
    row: u32,
    col: u16,
    style: enum { block, bar, underline, hollow },
    color: u32,
};

// Like Ghostty's RenderState.Row.Id, a page generation and page-relative
// row survive viewport moves, unlike grid coordinates or recycled pointers.
// A command and its pinned prefix can share a physical row, and a divider
// has none. Include the logical slice to distinguish those projections.
const Source = struct {
    serial: u64,
    block: u64,
    y: u16,
    role: Role,
    alternate: bool,
    // Clipping affects stamp reuse, but not the identity of the row.
    first: u16,
    limit: u16,

    fn from(line: *const Line, generation: ?u64) Source {
        const empty = line.first == line.limit;
        return .{
            .serial = if (empty) 0 else line.pin.node.serial,
            .y = if (empty) 0 else line.pin.y,
            .role = line.role,
            .block = generation orelse line.block_id,
            .alternate = generation != null,
            .first = line.first,
            .limit = line.limit,
        };
    }

    fn id(s: Source) u64 {
        const key = [2]u64{ s.serial, s.block };
        const seed = (@as(u64, s.y) << 4) | (@as(u64, @backingInt(s.role)) << 1) | @intFromBool(s.alternate);
        return std.hash.Wyhash.hash(seed, std.mem.asBytes(&key));
    }
};
// Overlay recapture needs the exact text and cluster budgets even when
// the VT row stayed clean or moved within the viewport.
const Stamp = struct { source: Source, id: u64, hash: u64, mark_scalars: u32, end: u16 };

// The keys already live in Line and Stamp. Each entry is both a bucket
// (indexed by low bits of Source.id) and a link (indexed by row). There
// are at most 65535 rows, so even a full grid leaves one spare index.
const vacant = std.math.maxInt(u16);
const RowIndex = struct {
    old: u16 = vacant,
    used: u16 = vacant,
    next_old: u16 = vacant,
    next_used: u16 = vacant,

    fn bucket(table: []RowIndex, id: u64) *RowIndex {
        return &table[@as(usize, @truncate(id)) & (table.len - 1)];
    }

    fn claim(head: *RowIndex, table: []RowIndex, i: usize) void {
        table[i].next_used = head.used;
        head.used = @intCast(i);
    }
};

// The Wayland surface and PTY own the grid size. Don't let DEC private
// mode 40 enable a resize behind their backs: DECCOLM bypasses resize(),
// reflows untracked history and can leave lines wider than their pages.
const WindowHandler = struct {
    core: Handler,
    alternate_epoch: u64 = 0,
    mouse_epoch: u64 = 0,
    scroll_epoch: u64 = 0,
    invalidated: bool = false,

    pub inline fn vt(h: *WindowHandler, comptime action: Action.Tag, value: Action.Value(action)) void {
        // An incomplete sequence may dispatch nothing at all. Keep borrowed
        // lines only for actions known not to change their storage, contents,
        // geometry, cursor or colors. Dirty bits alone cannot establish that.
        switch (action) {
            // No UI or clipboard action consumes OSC 8 destinations. Don't
            // intern a fresh link for every label: the per-page URI store
            // can fill before the grid does. Labels still take the ordinary
            // print path, including SGR, wrap and grapheme processing.
            .start_hyperlink, .end_hyperlink => return,
            // Pure input and parser settings must still reach Ghostty.
            // Keep mouse tracking, repeat and Kitty stack changes on the
            // publish path: the event loop caches those subscriptions.
            .set_mode, .reset_mode, .restore_mode => switch (value.mode) {
                .bracketed_paste, .focus_event, .linefeed, .in_band_size_reports, .report_visibility => {},
                else => h.invalidated = true,
            },
            .save_mode,
            .save_cursor,
            .configure_charset,
            .invoke_charset,
            .modify_key_format,
            .mouse_shift_capture,
            .tab_clear_current,
            .tab_clear_all,
            .tab_set,
            .tab_reset,
            .protected_mode_off,
            .protected_mode_iso,
            .protected_mode_dec,
            .xt_checksum_extension,
            .device_attributes,
            .device_status,
            .enquiry,
            .kitty_keyboard_query,
            .modify_key_query,
            .request_mode,
            .request_mode_unknown,
            .request_xt_checksum,
            .dcs_hook,
            .dcs_put,
            .dcs_unhook,
            // APC payload is buffered until the terminator. A split
            // graphics command does not mutate the grid while arriving.
            .apc_start,
            .apc_put,
            .apc_put_slice,
            .clipboard_contents,
            .kitty_clipboard,
            .program_status,
            .size_report,
            .xtversion,
            .bell,
            .window_title,
            .report_pwd,
            .progress_report,
            .show_desktop_notification,
            .osc_unknown,
            .title_push,
            .title_pop,
            => {},
            // One OSC can both ask for colors and replace others.
            .color_operation => if (!h.invalidated) {
                var it = value.requests.constIterator(0);
                while (it.next()) |req| if (req.* != .query) {
                    h.invalidated = true;
                    break;
                };
            },
            .kitty_color_report => if (!h.invalidated) {
                for (value.list.items) |item| if (item != .query) {
                    h.invalidated = true;
                    break;
                };
            },
            else => h.invalidated = true,
        }
        const t = h.core.terminal;
        if (action == .semantic_prompt) {
            // Apply the VT semantics first (A and N can move the cursor).
            // We only need the boundaries, not the semantic effect's decoded
            // command line, temporary buffer or error description.
            if (t.screens.active_key == .alternate) {
                // Ghostty's redraw flag is global but controls only primary
                // reflow. A nested shell in a TUI cannot speak for that shell.
                const redraw = t.flags.shell_redraws_prompt;
                h.core.vt(action, value);
                t.flags.shell_redraws_prompt = redraw;
                return;
            }
            h.core.vt(action, value);
            const self = owner(&h.core);
            if (self.failure == null and !h.core.semantic_failure) self.mark(value) catch |err| {
                self.failure = err;
            };
            return;
        }
        if (action == .set_mode or action == .reset_mode or action == .restore_mode) switch (value.mode) {
            .enable_mode_3 => return,
            .mouse_alternate_scroll => {
                const arrows = t.modes.get(.mouse_alternate_scroll);
                h.core.vt(action, value);
                if (t.screens.active_key == .alternate and arrows != t.modes.get(.mouse_alternate_scroll)) h.scroll_epoch += 1;
                return;
            },
            .mouse_event_x10, .mouse_event_normal, .mouse_event_button, .mouse_event_any => {
                // A release still belongs to the current grab if only the
                // protocol or the set of reported motion events changed.
                const tracking = t.flags.mouse_event != .none;
                h.core.vt(action, value);
                if (tracking and t.flags.mouse_event == .none) h.mouse_epoch += 1;
                return;
            },
            .alt_screen_legacy, .alt_screen, .alt_screen_save_cursor_clear_enter => {
                const previous = t.screens.active_key;
                h.core.vt(action, value);
                // Repeated 1049h clears even a retained alternate grid. A
                // selection, grab or partial wheel step from the old TUI
                // must not carry into the new one between frames.
                if (previous != t.screens.active_key or (t.screens.active_key == .alternate and value.mode == .alt_screen_save_cursor_clear_enter)) {
                    h.mouse_epoch += 1;
                    if (t.screens.active_key == .alternate) h.alternate_epoch += 1;
                }
                return;
            },
            else => {},
        };
        // Without mode 2027, a combining character can extend a grapheme
        // without dirtying the row. Only the start of a Unicode run can
        // modify an otherwise clean row; subsequent prints already dirtied it.
        if ((action == .print and value.cp > 0xff) or (action == .print_slice and value.cps[0] > 0xff)) {
            if (!t.modes.get(.grapheme_cluster)) t.screens.active.cursorMarkDirty();
        }
        h.core.vt(action, value);
    }

    pub inline fn vtPrintAscii(h: *WindowHandler, bytes: []const u8) void {
        h.invalidated = true;
        h.core.vtPrintAscii(bytes);
    }

    pub fn deinit(h: *WindowHandler) void {
        h.core.deinit();
    }
};

term: vt.Terminal,
stream: vt.Stream(WindowHandler),
cols: u16,
rows: u16,
base: u32 = 0,
background: u32,
chrome: Chrome,
foreground: u32,
selection_background: u32,
cursor: Cursor = undefined,
blocks: std.Deque(Block) = .empty,
archived: Archive = .{},
// One command retires exactly the three pins needed for the next B, C
// and D. Reassign those pins in place instead of deleting and reinserting
// them in Ghostty's tracked set for every command.
spares: [3]*vt.Pin = undefined,
spare_count: usize = 0,
prompt: Ref = null,
prompt_after: bool = false,
input: Ref = null,
input_after: bool = false,
phase: enum { editing, running, finished } = .editing,
conventional: bool = true,
offset: u32 = 0,
follow: bool,
show_command_separators: Settings.Separators,
paused: bool = false,
followed_block: u64 = 0,
reading: ?Reading = null,
more: bool = false,
lines: std.ArrayList(Line) = .empty,
replies: std.ArrayList(u8) = .empty,
failure: ?anyerror = null,
previous: std.ArrayList(Stamp) = .empty,
row_index: std.ArrayList(RowIndex) = .empty,
in_place: usize = 0,
serial: u64 = 0,
redraw: bool = true,
palette_version: u64 = 0,
sync_epoch: u64 = 0,
prompt_page: ?Scan.Hint = null,
reading_page: ?Scan.Hint = null,
prefix: ?struct { id: u64, head: u64, command: Span, output: Coord } = null,
pending_frame: bool = false,
captured_offset: ?u32 = null,
// The active tail is independent of history navigation and follow policy.
// Zero is impossible: the extent includes at least the cursor row.
active_end: u32 = 0,
has_damage: bool = false,

pub fn init(self: *Terminal, cols: u16, rows: u16) !void {
    return self.initConfigured(cols, rows, &default_settings);
}

// The stream handler points at self.term, so initialize in the final location.
pub fn initConfigured(self: *Terminal, cols: u16, rows: u16, settings: *const Settings) !void {
    const bg = rgb(settings.background);
    const fg = rgb(settings.foreground);
    self.* = .{
        .term = try .init(vt.TinyIo.init.io(), alloc, .{
            .cols = cols,
            .rows = rows,
            .max_scrollback_bytes = settings.scrollback_limit,
            .kitty_image_storage_limit = 0,
            .colors = .{
                .background = .init(bg),
                .foreground = .init(fg),
                .cursor = .init(rgb(settings.cursor_color)),
                .palette = .default,
            },
        }),
        .stream = undefined,
        .cols = cols,
        .rows = rows,
        .background = rgba(bg),
        .chrome = .on(rgba(bg)),
        .foreground = rgba(fg),
        .selection_background = rgba(rgb(settings.selection_background)),
        .follow = settings.follow_output,
        .show_command_separators = settings.show_command_separators,
    };
    errdefer self.term.deinit(alloc);
    // Our keyboard normally repeats. DECARM, DECRQM and RIS must agree
    // with that policy even before the shell sets an explicit mode.
    self.term.modes.setDefault(.autorepeat, true);
    try self.term.colors.palette.changeDefault(alloc, paletteFor(bg).*);
    self.stream = .init(.{ .allocator = alloc, .handler = .{ .core = self.term.vtHandler() } });
    const handler = &self.stream.handler.core;
    handler.terminfo_name = "xterm-256color";
    handler.effects.reset = reset;
    handler.effects.render_hold = renderHold;
    handler.effects.write_pty = reply;
    handler.effects.size = geometry;
    handler.effects.device_attributes = attributes;
    handler.effects.color_scheme = colorScheme;
    handler.effects.xtversion = version;
}

pub fn applySettings(self: *Terminal, old: *const Settings, new: *const Settings) void {
    // OSC 10/11/12 overrides remain in effect until the program resets them.
    if (old.background != new.background or old.foreground != new.foreground or old.cursor_color != new.cursor_color) {
        const bg = rgb(new.background);
        if (old.background != new.background and paletteFor(rgb(old.background)) != paletteFor(bg)) {
            // Both palettes are custom. Ghostty reuses the owned original
            // allocated at init and preserves any OSC 4 overrides.
            self.term.colors.palette.changeDefault(alloc, paletteFor(bg).*) catch unreachable;
            self.redraw = true;
        }
        self.term.colors.background.default = bg;
        self.term.colors.foreground.default = rgb(new.foreground);
        self.term.colors.cursor.default = rgb(new.cursor_color);
        self.captured_offset = null;
    }
    if (old.selection_background != new.selection_background) {
        self.selection_background = rgba(rgb(new.selection_background));
        self.redraw = true;
        self.captured_offset = null;
    }
    if (old.follow_output != new.follow_output) self.setFollow(new.follow_output);

    const separators = (old.show_command_separators == .full) != (new.show_command_separators == .full);
    self.show_command_separators = new.show_command_separators;
    if (!separators and old.scrollback_limit == new.scrollback_limit) return;
    const pages = &self.term.screens.get(.primary).?.pages;
    if (old.scrollback_limit != new.scrollback_limit) {
        // Ghostty updates tracked pins and marks evicted ones as garbage.
        // Borrowed lines and absolute row numbers do not survive pruning.
        const prior_rows = pages.total_rows;
        self.term.setScrollbackMaxBytes(new.scrollback_limit);
        if (pages.total_rows != prior_rows) {
            self.active_end = 0;
            self.prune(pages);
        } else if (!separators) return;
    }
    if (separators) self.reindexArchive(pages, .separators);
    self.captured_offset = null;
    self.remapReading(pages);
}

pub fn deinit(self: *Terminal) void {
    self.clear();
    self.blocks.deinit(alloc);
    self.lines.deinit(alloc);
    self.previous.deinit(alloc);
    self.row_index.deinit(alloc);
    self.replies.deinit(alloc);
    self.stream.deinit();
    self.term.deinit(alloc);
}

fn identity(self: *Terminal) u64 {
    self.serial += 1;
    return self.serial;
}

fn clear(self: *Terminal) void {
    const pages = &self.term.screens.get(.primary).?.pages;
    self.forgetReading();
    self.releaseSpares(pages);
    while (self.blocks.popBack()) |b| b.free(self, pages);
    if (self.prompt) |p| pages.untrackPin(p);
    if (self.input) |p| pages.untrackPin(p);
    self.prompt = null;
    self.input = null;
    self.phase = .editing;
    self.offset = 0;
    self.paused = false;
    self.followed_block = 0;
    self.redraw = true;
    self.captured_offset = null;
}

fn owner(handler: *Handler) *Terminal {
    return @alignCast(@fieldParentPtr("term", handler.terminal));
}

// Ghostty reports transitions, not repeated DECSETs. A release and
// subsequent hold in one PTY read still start a new timeout window.
fn renderHold(handler: *Handler, held: bool) void {
    if (held) owner(handler).sync_epoch += 1;
}

fn reset(handler: *Handler) void {
    const self = owner(handler);
    self.stream.handler.mouse_epoch += 1;
    // RIS may retain a page and immediately repaint identical cells.
    // Those cells no longer belong to a drag from before the reset.
    _ = self.identity();
    self.clear();
}

fn reply(handler: *Handler, bytes: []const u8) void {
    const self = owner(handler);
    if (self.failure != null) return;
    self.replies.appendSlice(alloc, bytes) catch |err| {
        self.failure = err;
    };
}

fn geometry(handler: *Handler) ?vt.size_report.Size {
    const t = handler.terminal;
    return .{ .rows = t.rows, .columns = t.cols, .cell_width = t.width_px / t.cols, .cell_height = t.height_px / t.rows };
}

fn attributes(_: *Handler) vt.device_attributes.Attributes {
    return .{};
}

fn colorScheme(handler: *Handler) ?vt.device_status.ColorScheme {
    const t = handler.terminal;
    const color = if (t.modes.get(.reverse_colors)) t.colors.foreground else t.colors.background;
    return if (color.get().?.perceivedLuminance() < 0.5) .dark else .light;
}

fn version(_: *Handler) []const u8 {
    return "updown-terminal";
}

pub fn alternate(self: *Terminal) bool {
    return self.term.screens.active_key == .alternate;
}

pub fn mouseTracking(self: *Terminal) bool {
    return self.term.flags.mouse_event != .none;
}

/// A mouse session can end and restart within a single PTY read.
pub fn mouseEpoch(self: *const Terminal) u64 {
    return self.stream.handler.mouse_epoch;
}

/// A TUI can disable and re-enable wheel-to-arrow conversion between
/// pointer events without ending an active mouse grab.
pub fn scrollEpoch(self: *const Terminal) u64 {
    return self.stream.handler.scroll_epoch;
}

pub fn synchronized(self: *Terminal) bool {
    return self.term.modes.get(.synchronized_output);
}

fn recycle(self: *Terminal, pages: *vt.PageList, pin: *vt.Pin) void {
    if (self.spare_count == self.spares.len) return pages.untrackPin(pin);
    self.spares[self.spare_count] = pin;
    self.spare_count += 1;
}

fn releaseSpares(self: *Terminal, pages: *vt.PageList) void {
    for (self.spares[0..self.spare_count]) |pin| pages.untrackPin(pin);
    self.spare_count = 0;
}

fn track(self: *Terminal, pos: vt.Pin) !*vt.Pin {
    if (self.spare_count == 0) return self.term.screens.active.pages.trackPin(pos);
    self.spare_count -= 1;
    const pin = self.spares[self.spare_count];
    pin.* = pos;
    return pin;
}

fn valid(ref: Ref) bool {
    return ref != null and !ref.?.garbage;
}

const max_blocks = 2048;

fn prune(self: *Terminal, pages: *vt.PageList) void {
    if (self.archived.count != 0 and self.archived.head_serial == pages.pages.first.?.serial) return;
    self.archived.sync(pages);
    // A D at column zero of a continuation can move inside the first
    // retained row after widening. Only the very start clips it entirely.
    while (self.blocks.backPtr()) |b| {
        const retained = switch (b.starts) {
            .tracked => b.elapsed == null or (valid(b.end) and
                (b.end_after or b.end.?.x != 0 or b.end.?.y != 0 or b.end.?.node != pages.pages.first.?)),
            .history => |d| d.end_y > self.archived.origin or (d.end_y == self.archived.origin and (b.end_after or d.end_x != 0)),
        };
        if (retained) break;
        self.blocks.popBack().?.free(self, pages);
    }
    if (self.blocks.len == 0 and self.phase == .finished) self.clear();
}

fn archive(self: *Terminal, pages: *vt.PageList) void {
    const a = &self.archived;
    if (a.count == self.blocks.len) return;
    const active = pages.total_rows - self.rows;
    if (active == 0) return;
    var scan = Scan.init(pages);
    while (a.count < self.blocks.len) {
        const b = self.blocks.atPtr(self.blocks.len - a.count - 1);
        var end = scan.position(b.end) orelse break;
        if (end.y >= active) break;
        b.settleMarkers();
        end.x = b.end.?.x;
        const prior = if (a.count == 0) 0 else self.blocks.atPtr(self.blocks.len - a.count).starts.history.through;
        const pins = b.starts.tracked;
        const output = Block.relative(scan.position(pins.output), end);
        const input = Block.relative(scan.position(pins.input), end);
        b.starts = .{ .history = .{
            .output = output,
            .input = input,
            .end_x = end.x,
            .end_y = a.origin + end.y,
            .through = prior,
            .skip_suffix = false,
        } };
        b.starts.history.through += b.archivedRows(&scan, self);
        if (pins.input) |p| self.recycle(pages, p);
        if (pins.output) |p| self.recycle(pages, p);
        if (a.anchor) |p| self.recycle(pages, p);
        a.anchor = b.end;
        a.anchor_y = b.starts.history.end_y;
        a.head_serial = pages.pages.first.?.serial;
        b.end = null;
        a.count += 1;
    }
}

fn reflowLength(cells: []const vt.Cell) u16 {
    var n = cells.len;
    while (n >= 8 and vt.Cell.isEmptyAll(cells[n - 8 .. n])) n -= 8;
    while (n != 0 and cells[n - 1].isEmpty()) n -= 1;
    return @intCast(n);
}

// Resizing preserves hard breaks and cell distances within each logical
// line, except for wide-glyph wrap spacers. Walk backwards from the one
// tracked archive end both times: a clipped prefix cannot shift any of
// the surviving markers. No per-cell search through thousands of pins.
const Reflow = struct {
    // Zero distance means the column fits on the first row in both grids.
    // Otherwise count from the right, including the marked cell itself.
    const Mark = struct { hard: u32, distance: u32 };
    const Marks = struct { input: ?Mark, output: ?Mark, end: Mark };
    scan: Scan,
    row: u32,
    hard: u32 = 0,
    trailing: u32 = 0,
    width: ?u16,
    last_x: u16 = std.math.maxInt(u16),

    // A physical row can contain many markers. Keep the packed metadata
    // by value, not a borrowed page pointer across decompression.
    meta: vt.page.Row,

    fn init(scan: Scan, anchor: Coord) Reflow {
        var r: Reflow = .{ .scan = scan, .row = anchor.y, .width = anchor.x + 1, .meta = undefined };
        r.meta = r.metadata();
        return r;
    }

    fn metadata(r: *Reflow) vt.page.Row {
        const p = r.scan.pin(r.row);
        return p.node.page().getRow(p.y).*;
    }

    fn length(r: *Reflow) u16 {
        if (r.width) |n| return n;
        const cells = r.scan.pin(r.row).cells(.all);
        const n: u16 = if (r.meta.wrap)
            @intCast(cells.len - @intFromBool(cells[cells.len - 1].wide == .spacer_head))
        else
            reflowLength(cells);
        r.width = n;
        return n;
    }

    fn previous(r: *Reflow, comptime check: bool) bool {
        if (r.row == 0) return false;
        const continuation = r.meta.wrap_continuation;
        if (continuation) {
            const n = r.length();
            if (check and n == 0 and r.meta.semantic_prompt == .none) return false;
            r.trailing += n;
        } else {
            r.hard += 1;
            r.trailing = 0;
        }
        r.row -= 1;
        r.width = null;
        r.meta = r.metadata();
        if (check) {
            r.last_x = std.math.maxInt(u16);
            if (r.meta.wrap != continuation) return false;
        }
        return true;
    }

    fn number(r: *Reflow, pos: Coord, cols: u16) ?Mark {
        if (pos.y > r.row) return null;
        while (pos.y < r.row) if (!r.previous(true)) return null;
        if (pos.x > r.last_x) return null;
        r.last_x = pos.x;
        if (!r.meta.wrap_continuation and pos.x < cols) return .{ .hard = r.hard, .distance = 0 };
        const len = r.length();
        if (pos.x >= len) return null;
        return .{ .hard = r.hard, .distance = r.trailing + (len - pos.x) };
    }

    fn prepare(t: *Terminal, pages: *vt.PageList, cols: u16, marks: []Marks) !void {
        const a = &t.archived;
        const first = t.blocks.len - a.count;
        const newest = t.blocks.atPtr(first).starts.history;
        const anchor: Coord = .{ .y = @intCast(newest.end_y - a.origin), .x = newest.end_x };
        var r = Reflow.init(Scan.init(pages), anchor);
        for (marks, first..) |*m, i| {
            const d = t.blocks.atPtr(i).starts.history;
            const end: Coord = .{ .y = @intCast(d.end_y - a.origin), .x = d.end_x };
            const output = Block.relative(d.output, end);
            const input = Block.relative(d.input, end);
            m.end = r.number(end, cols) orelse return t.restoreMarkers(pages, 0);
            m.output = if (output) |p| r.number(p, cols) orelse return t.restoreMarkers(pages, 0) else null;
            m.input = if (input) |p| r.number(p, cols) orelse return t.restoreMarkers(pages, 0) else null;
        }
    }

    fn find(r: *Reflow, target: Mark, x: u16) ?Coord {
        while (true) {
            if (r.hard == target.hard) {
                if (target.distance == 0) {
                    if (!r.meta.wrap_continuation) return .{ .x = x, .y = r.row };
                } else {
                    const stop = r.trailing + r.length();
                    if (target.distance <= stop) return .{ .x = @intCast(stop - target.distance), .y = r.row };
                    if (!r.meta.wrap_continuation) return null;
                }
            }
            if (!r.previous(false)) return null;
        }
    }

    fn apply(t: *Terminal, pages: *vt.PageList, marks: []const Marks) void {
        const a = &t.archived;
        if (a.count == 0) return;
        var scan = Scan.init(pages);
        const anchor = scan.position(a.anchor) orelse {
            while (a.count != 0) t.blocks.popBack().?.free(t, pages);
            return;
        };
        a.head_serial = scan.head.serial;
        a.anchor_y = anchor.y;
        a.origin = 0;
        var r = Reflow.init(scan, anchor);
        const first = t.blocks.len - a.count;
        var i = first;
        while (i < t.blocks.len) : (i += 1) {
            const b = t.blocks.atPtr(i);
            const d = &b.starts.history;
            const m = marks[i - first];
            const end = r.find(m.end, d.end_x) orelse break;
            if (end.y == 0 and end.x == 0 and !b.end_after) break;
            d.end_y = end.y;
            d.end_x = end.x;
            d.output = if (m.output) |pos| Block.relative(r.find(pos, d.output.?.x), end) else null;
            d.input = if (m.input) |pos| Block.relative(r.find(pos, d.input.?.x), end) else null;
        }
        while (t.blocks.len > i) t.blocks.popBack().?.free(t, pages);
        t.reindexArchive(pages, .reflow);
    }
};

fn reindexArchive(self: *Terminal, pages: *vt.PageList, comptime change: enum { reflow, clip, separators }) void {
    var scan = Scan.init(pages);
    var through: u64 = 0;
    var i = self.blocks.len;
    while (i > self.blocks.len - self.archived.count) {
        i -= 1;
        const b = self.blocks.atPtr(i);
        const d = &b.starts.history;
        // Without DECAWM, Ghostty keeps physical rows and clamps only X.
        // Mirror that in the archive instead of tracking three pins per
        // command through every page copy. Even widening can move an
        // after-margin boundary off the next row and change its height.
        if (change == .clip) {
            const last = self.cols - 1;
            d.end_x = @min(d.end_x, last);
            if (d.output) |*p| p.x = @min(p.x, last);
            if (d.input) |*p| p.x = @min(p.x, last);
        }
        // A separator change leaves wrap suffixes intact. Reuse them
        // without touching the archived pages or decompressing text.
        through += if (change == .separators) b.view(&scan, self, 0).?.rows() else b.archivedRows(&scan, self);
        d.through = through;
    }
}

fn restoreMarkers(self: *Terminal, pages: *vt.PageList, active: usize) !void {
    const a = &self.archived;
    var scan = Scan.init(pages);
    while (a.count != 0) {
        const b = self.blocks.atPtr(self.blocks.len - a.count);
        const offsets = b.starts.history;
        const y: u32 = @intCast(offsets.end_y - a.origin);
        if (y < active) {
            // Growth may have pulled the old anchor into the active grid.
            a.anchor.?.* = scan.pin(y);
            a.anchor.?.x = offsets.end_x;
            a.anchor_y = offsets.end_y;
            break;
        }
        var pos = scan.pin(y);
        pos.x = offsets.end_x;
        const end = try pages.trackPin(pos);
        errdefer pages.untrackPin(end);
        const input = try Block.restore(pages, end, offsets.input);
        errdefer if (input) |p| pages.untrackPin(p);
        const output = try Block.restore(pages, end, offsets.output);
        b.starts = .{ .tracked = .{ .input = input, .output = output } };
        b.end = end;
        a.remove(pages);
    }
}

// A marker immediately before CRLF points at a trailing blank. Reflow
// may clamp that blank onto the command or output's last character.
// Track the preceding cell instead, just as for a pending wrap.
fn trackBoundary(self: *Terminal, after: *bool) !*vt.Pin {
    const cursor = &self.term.screens.active.cursor;
    const p = try self.track(cursor.page_pin.*);
    const pending = cursor.pending_wrap;
    after.* = pending or p.x != 0;
    if (!pending and p.x != 0) p.x -= 1;
    return p;
}

fn finish(self: *Terminal, status: ?i32) !void {
    if (self.phase != .running) return;
    const block = self.blocks.frontPtr().?;
    block.end = try self.trackBoundary(&block.end_after);
    block.elapsed = now() - block.started;
    block.status = status;
    if (self.reading) |reading| {
        var scan = Scan.init(&self.term.screens.active.pages);
        if (block.view(&scan, self, 0)) |view| self.offset = reading.resolve(&scan, view, self) orelse view.rows() -| 1;
    }
    // D and A may arrive in separate reads. Keep the old prompt prefix
    // pinned until the shell actually starts painting its next prompt.
    self.phase = .finished;
    self.paused = false;
}

fn mark(self: *Terminal, event: Action.SemanticPrompt) !void {
    const screen = self.term.screens.active;
    const pages = &screen.pages;
    const after = screen.cursor.pending_wrap;
    switch (event.action) {
        .fresh_line => {},
        .fresh_line_new_prompt, .new_command, .prompt_start => {
            if ((event.readOption(.prompt_kind) orelse .initial) != .initial) return;
            try self.finish(null);
            self.prune(pages);
            const start = if (self.prompt) |p| blk: {
                p.* = screen.cursor.page_pin.*;
                break :blk p;
            } else try self.track(screen.cursor.page_pin.*);
            // Erasing or moving the cursor can leave live references to
            // overwritten cells. A block must not extend under a new prompt.
            var scan = Scan.init(pages);
            const here = boundary(scan.position(start), after, self.cols);
            const previous_count = self.blocks.len;
            while (self.blocks.frontPtr()) |block| {
                if (block.view(&scan, self, 0)) |v| {
                    if (!before(here, v.output.stop) and !before(v.output.stop, v.command.stop) and
                        !before(v.command.stop, v.command.start) and before(v.command.start, here)) break;
                }
                // If the actual reading target was erased, its numeric
                // offset points into unrelated, older output. Start at
                // the nearest surviving divider, not midway into a block.
                if (self.followed_block == block.id or (self.reading != null and self.reading.?.block_id == block.id)) {
                    self.forgetReading();
                    self.offset = 0;
                }
                self.blocks.popFront().?.free(self, pages);
            }
            self.archive(pages);
            self.phase = .editing;
            // The reader is pinned to a surviving block, not an absolute
            // distance from the newest command. A prompt rewrite can
            // remove several newer blocks without evicting a single page.
            if (self.blocks.len != previous_count) {
                self.followed_block = 0;
                self.remapReading(pages);
            }
            if (self.input) |p| self.recycle(pages, p);
            self.prompt = start;
            self.prompt_after = after;
            self.input = null;
        },
        .end_prompt_start_input, .end_prompt_start_input_terminate_eol => {
            // Repeated B/I after a continuation or right-side prompt must
            // not discard the first line of this edit.
            if (self.input == null and self.prompt != null and self.phase == .editing) {
                self.input = try self.trackBoundary(&self.input_after);
            }
        },
        .end_input_start_output => {
            if (self.phase != .editing or self.prompt == null) return;
            self.forgetReading();
            // Even marker streams without any line advances are bounded.
            if (self.blocks.len == max_blocks) self.blocks.popBack().?.free(self, pages);
            try self.blocks.ensureUnusedCapacity(alloc, 1);
            var output_after: bool = undefined;
            const output = try self.trackBoundary(&output_after);
            // Without B the prompt and entered command cannot be separated.
            // Preserve the whole line once, rather than dropping the command.
            self.blocks.pushFrontAssumeCapacity(.{
                .id = self.identity(),
                .starts = .{ .tracked = .{ .input = self.input orelse self.prompt, .output = output } },
                .input_after = if (self.input != null) self.input_after else self.prompt_after,
                .output_after = output_after,
                .started = now(),
            });
            if (self.input == null) self.prompt = null;
            self.input = null;
            self.phase = .running;
            self.followed_block = 0;
            self.offset = 0;
            self.paused = false;
        },
        .end_command => if (self.phase == .running) try self.finish(event.readOption(.exit_code)),
    }
}

/// Whether the last write can affect presentation, including a change
/// to synchronized output. Queries may still have queued PTY replies.
pub fn invalidated(self: *const Terminal) bool {
    return self.stream.handler.invalidated;
}

pub fn write(self: *Terminal, bytes: []const u8) !void {
    self.stream.handler.invalidated = false;
    if (bytes.len == 0) return;
    const pages = &self.term.screens.get(.primary).?.pages;
    const prior_rows = pages.total_rows;
    const prior_head = pages.pages.first.?.serial;
    self.stream.nextSlice(bytes);
    if (self.failure) |err| return err;
    if (self.stream.handler.core.semantic_failure) return error.TerminalUpdateFailed;
    if (!self.invalidated()) return;
    self.active_end = 0;
    self.captured_offset = null;
    if (self.blocks.len == 0) return;
    // In-place updates and alternate-screen redraws cannot push a command
    // into primary scrollback. A recycled page can keep the row count
    // unchanged, so also require that the head generation survived.
    if (self.phase == .running and prior_head == pages.pages.first.?.serial and
        (self.blocks.len == self.archived.count + 1 or prior_rows == pages.total_rows)) return;
    self.prune(pages);
    if (self.phase == .running and self.blocks.len > self.archived.count + 1) self.archive(pages);
    if (prior_head != pages.pages.first.?.serial) self.remapReading(pages);
}

fn remapReading(self: *Terminal, pages: *vt.PageList) void {
    if (self.offset == 0) return;
    const r = if (self.reading) |*reading| reading else return;
    if (self.phase != .running) {
        self.offset = r.remap(self, pages, 0) orelse self.offset;
    } else if (r.older != null) {
        r.older = r.remap(self, pages, 1) orelse r.older;
    }
}

pub fn resize(self: *Terminal, cols: u16, rows: u16, cw: u16, ch: u16) !void {
    const pages = &self.term.screens.get(.primary).?.pages;
    const reflow = self.cols != cols;
    // Even a pin in empty columns can force Ghostty to retain those
    // columns on reflow. Only real markers may participate in resize.
    if (reflow or self.rows != rows) self.releaseSpares(pages);
    const wrapping = reflow and (self.alternate() or self.term.modes.get(.wraparound));
    // Only the current edit or running command can still write into
    // unprinted columns. Retain their offsets without adding tracked pins.
    var input_gap: Block.Gap = .{};
    var output_gap: Block.Gap = .{};
    if (wrapping) {
        input_gap = Block.settle(self.input, self.input_after);
        for (0..self.blocks.len - self.archived.count) |i| {
            const b = self.blocks.atPtr(i);
            if (b.elapsed != null) {
                b.settleMarkers();
            } else {
                input_gap = Block.settle(b.starts.tracked.input, b.input_after);
                output_gap = Block.settle(b.starts.tracked.output, b.output_after);
            }
        }
    }
    defer input_gap.restore();
    defer output_gap.restore();
    const remap = wrapping and self.archived.count != 0;
    const marks: []Reflow.Marks = if (remap) try alloc.alloc(Reflow.Marks, self.archived.count) else &.{};
    defer if (remap) alloc.free(marks);
    if (remap) {
        try Reflow.prepare(self, pages, cols, marks);
    } else if (!reflow and rows > self.rows) {
        try self.restoreMarkers(pages, pages.total_rows -| rows);
    }
    {
        // DECAWM is shared and can stay off across successive TUIs. Ghostty
        // consults it only for primary reflow; alternate never reflows.
        const wrap_history = reflow and self.alternate() and !self.term.modes.get(.wraparound);
        if (wrap_history) self.term.modes.set(.wraparound, true);
        defer if (wrap_history) self.term.modes.set(.wraparound, false);
        try self.stream.handler.core.resize(.{ .cols = cols, .rows = rows, .cell_size_px = .{ .width = cw, .height = ch } });
    }
    if (reflow or self.rows != rows) {
        self.prompt_page = null;
        self.reading_page = null;
        self.prefix = null;
        self.active_end = 0;
        self.captured_offset = null;
        // Ghostty marks the grid dirty. A resize does not change the
        // palette: unchanged row geometry can survive the new projection.
        self.cols = cols;
        self.rows = rows;
        if (remap) Reflow.apply(self, pages, marks);
        self.prune(pages);
        if (reflow and !wrapping) self.reindexArchive(pages, .clip);
        // Joining newer soft wraps can pull even a fixed row into the grid.
        if (reflow) try self.restoreMarkers(pages, pages.total_rows - rows);
        self.archive(pages);
        if (reflow) self.remapReading(pages);
    }
    if (self.failure) |err| return err;
}

const Tag = vt.page.Mask(vt.Cell, &.{"content_tag"}, 8);
const tag_bits = Tag.pattern(@bitCast(@as(vt.Cell.Backing, std.math.maxInt(vt.Cell.Backing))));
const grapheme_tag: vt.Cell.Backing = @bitCast(vt.Cell{ .content_tag = .codepoint_grapheme });

// Stream the projected cells directly into the clipboard payload. Drag
// selection and whole-output copy must agree about concealed characters,
// unprinted cells, soft wrap spacers and out-of-line graphemes.
pub const Copy = struct {
    bytes: std.ArrayList(u8) = .empty,
    spaces: usize = 0,
    page: ?*vt.PageList.List.Node = null,
    visibility: Visibility = .{},
    marks: std.ArrayList(Mark) = .empty,

    pub fn deinit(self: *Copy) void {
        self.marks.deinit(alloc);
        self.bytes.deinit(alloc);
    }

    // Dense combining text can fill Ghostty's page-local hash table.
    // Walk it once instead of probing for every selected base. The index
    // follows physical cell offsets (not row order, which scrolling moves).
    // Only marked cells read a slot, so no table clear is needed.
    const min_marks = 64;
    const Mark = struct { offset: vt.size.Offset(u21), len: u32 };

    fn beginPage(self: *Copy, node: *vt.PageList.List.Node, rows: usize) !void {
        self.page = node;
        self.visibility = .init(node);
        self.marks.clearRetainingCapacity();
        const page = node.page();
        if (rows * 2 < page.size.rows) return;
        const count = page.graphemeCount();
        const used = @as(usize, page.size.cols) * page.size.rows;
        if (count < min_marks or count * 16 < used or count * 4 < page.graphemeCapacity()) return;
        var capacity = @as(usize, page.capacity.cols) * page.capacity.rows;
        // A short active page can have tens of thousands of unused slots.
        // Rows may have moved, so measure the last physical cell instead
        // of assuming that visible row numbers are storage indices.
        if (capacity > 2 * used) {
            var last: usize = 0;
            for (0..page.size.rows) |y| last = @max(last, page.getRow(y).cells.offset);
            capacity = (last - page.cells.offset) / @sizeOf(vt.Cell) + page.size.cols;
        }
        try self.marks.resize(alloc, capacity);
        const map = page.grapheme_map.map(page.memory);
        // The offset map uses zero for free slots, with power-of-two
        // capacity. Scan its control bytes in parallel, visiting only
        // live keys. Keep the offset and length together: following a
        // random pointer back into the map for every mark is costly.
        const Group = @Vector(32, u8);
        std.debug.assert(map.capacity() % 32 == 0);
        var base: usize = 0;
        while (base < map.capacity()) : (base += 32) {
            const tags: Group = @bitCast(map.metadata[base..][0..32].*);
            var occupied: u32 = @bitCast(tags != @as(Group, @splat(0)));
            while (occupied != 0) : (occupied &= occupied - 1) {
                const slot = base + @ctz(occupied);
                const offset = map.keys[slot].offset - page.cells.offset;
                const value = map.values[slot];
                self.marks.items[offset / @sizeOf(vt.Cell)] = .{ .offset = value.offset, .len = @intCast(value.len) };
            }
        }
    }

    inline fn grapheme(self: *const Copy, page: *const vt.page.Page, cell: *const vt.Cell) []const u21 {
        if (self.marks.items.len == 0) return page.lookupGrapheme(cell).?;
        const offset = @intFromPtr(cell) - @intFromPtr(page.cells.ptr(page.memory));
        const cluster = self.marks.items[offset / @sizeOf(vt.Cell)];
        return cluster.offset.ptr(page.memory)[0..cluster.len];
    }

    // Only the encoding, width and scalar determine the bytes. Protection,
    // prompt classification and visible style changes don't split a run.
    const Text = vt.page.Mask(vt.Cell, &.{ "content_tag", "content", "wide" }, 8);
    const Hidden = vt.page.Mask(vt.Cell, &.{ "style_id", "wide" }, 8);
    const text_bits = Text.pattern(@bitCast(@as(vt.Cell.Backing, std.math.maxInt(vt.Cell.Backing))));
    // The folded bitset is exact within any 64 consecutive IDs, even
    // on a page containing hundreds of other, visible styles.
    const Visibility = struct {
        bits: u64 = 0,
        low: vt.size.StyleCountInt = std.math.maxInt(vt.size.StyleCountInt),
        high: vt.size.StyleCountInt = 0,
        folded: bool = false,
        contiguous: bool = true,
        styles: enum { exact, probe, varying } = .exact,

        fn init(node: *vt.PageList.List.Node) Visibility {
            const p = node.page();
            if (p.styles.count() == 0) return .{};
            var it = p.styles.iterator(p.memory);
            var visibility: Visibility = .{ .folded = it.end > @bitSizeOf(u64) };
            while (it.next()) |s| {
                if (!s.value_ptr.flags.invisible) continue;
                // The iterator is ordered by ID, skipping dead entries.
                if (visibility.high == 0) visibility.low = s.id else if (s.id != visibility.high + 1) visibility.contiguous = false;
                visibility.high = s.id;
                visibility.bits |= @as(u64, 1) << @as(u6, @truncate(s.id));
            }
            if (visibility.low == visibility.high and p.styles.count() > 1) visibility.styles = .probe;
            return visibility;
        }
    };

    fn hiddenLanes(self: *const Copy, comptime n: usize, raw: @Vector(n, vt.Cell.Backing)) @Int(.unsigned, n) {
        const Raw = @TypeOf(raw);
        if (self.visibility.low == self.visibility.high) {
            const Style = vt.page.Mask(vt.Cell, &.{"style_id"}, n);
            const bits = Style.pattern(@bitCast(@as(vt.Cell.Backing, std.math.maxInt(vt.Cell.Backing))));
            const expected = Style.pattern(.{ .style_id = self.visibility.low });
            return @bitCast(raw & @as(Raw, @splat(bits)) == @as(Raw, @splat(expected)));
        }
        const Ids = @Vector(n, vt.size.StyleCountInt);
        const ids: Ids = @truncate(raw >> @splat(@bitOffsetOf(vt.Cell, "style_id")));
        const width = self.visibility.high - self.visibility.low;
        const in_range: @Int(.unsigned, n) = @bitCast(ids -% @as(Ids, @splat(self.visibility.low)) <= @as(Ids, @splat(width)));
        if (self.visibility.contiguous) return in_range;
        const flags = @as(Raw, @splat(self.visibility.bits)) >> @as(@Vector(n, u6), @truncate(ids));
        const mask: @Int(.unsigned, n) = @bitCast(flags & @as(Raw, @splat(1)) != @as(Raw, @splat(0)));
        if (!self.visibility.folded or mask == 0) return mask;
        const possible = mask & in_range;
        if (width < 64 or possible == 0) return possible;
        return self.resolveFolded(n, ids, possible);
    }

    // A hit inside the interval is ambiguous only on a large sparse
    // palette. Keep the page lookup out of the vector encoding kernels.
    noinline fn resolveFolded(self: *const Copy, comptime n: usize, ids: [n]vt.size.StyleCountInt, possible: @Int(.unsigned, n)) @Int(.unsigned, n) {
        const page = self.page.?.page();
        var mask = possible;
        var check = possible;
        while (check != 0) : (check &= check - 1) {
            const id = ids[@ctz(check)];
            if (!page.styles.get(page.memory, id).flags.invisible) mask ^= check & -%check;
        }
        return mask;
    }

    pub fn newline(self: *Copy) !void {
        self.spaces = 0;
        try self.bytes.append(alloc, '\n');
    }

    // Repetitive diagnostics and tables often differ only in a leading
    // field. Keep offsets into the actual payload, never a second string
    // or a pointer across a possible growth of bytes. Raw cells are
    // locked for the copy; out-of-line references stay page-local.
    const Encoded = struct {
        cells: []const vt.Cell = &.{},
        used: usize = 0,
        start: usize = 0,
        len: usize = 0,

        // Cell equality proves the locations of marked bases, not their
        // accents. Walk only those lanes, including the last partial group.
        noinline fn sameMarks(old: *const Encoded, copy: *const Copy, cells: []const vt.Cell) bool {
            const page = copy.page.?.page();
            const Raw = @Vector(8, vt.Cell.Backing);
            var i: usize = 0;
            while (i < cells.len) : (i += 8) {
                const base = @min(i, cells.len - 8);
                const raw: Raw = @bitCast(cells[base..][0..8].*);
                var marked: u8 = @bitCast(raw & @as(Raw, @splat(tag_bits)) == @as(Raw, @splat(grapheme_tag)));
                marked >>= @intCast(i - base);
                while (marked != 0) : (marked &= marked - 1) {
                    const at = i + @ctz(marked);
                    const a = copy.grapheme(page, &old.cells[at]);
                    const b = copy.grapheme(page, &cells[at]);
                    if (a.len == 1 and b.len == 1) {
                        if (a[0] != b[0]) return false;
                    } else if (!std.mem.eql(u21, a, b)) return false;
                }
            }
            return true;
        }

        const Style = vt.page.Mask(vt.Cell, &.{"style_id"}, 8);
        const style_bits = Style.pattern(@bitCast(@as(vt.Cell.Backing, std.math.maxInt(vt.Cell.Backing))));

        // Only the single hidden ID case admits recoloring. Check it
        // once after text matches, not on every rejected candidate.
        noinline fn sameVisibility(old: *const Encoded, cells: []const vt.Cell, id: vt.size.StyleCountInt) bool {
            const Raw = @Vector(8, vt.Cell.Backing);
            const bits: Raw = @splat(style_bits);
            const hidden: Raw = @splat(Style.pattern(.{ .style_id = id }));
            var i: usize = 0;
            while (i < old.used) : (i += 8) {
                const at = @min(i, old.used - 8);
                const a: Raw = @bitCast(old.cells[at..][0..8].*);
                const b: Raw = @bitCast(cells[at..][0..8].*);
                if (@reduce(.Or, (a & bits == hidden) != (b & bits == hidden))) return false;
            }
            return true;
        }

        inline fn reuse(old: *const Encoded, copy: *Copy, cells: []const vt.Cell, marked: bool) bool {
            if (old.cells.len != cells.len or old.len < 8 or copy.bytes.capacity - copy.bytes.items.len <= old.len) return false;
            // Multi-color labels often keep exactly the same styles
            // across every row. Only pay for a separate visibility pass
            // once a change of color actually rescued a template hit.
            const styles = copy.visibility.styles;
            if (styles != .varying and old.reuseMasked(copy, cells, marked, false)) return true;
            if (styles == .exact or !old.reuseMasked(copy, cells, marked, true)) return false;
            copy.visibility.styles = .varying;
            return true;
        }

        fn reuseMasked(old: *const Encoded, copy: *Copy, cells: []const vt.Cell, marked: bool, comptime recolor: bool) bool {
            // Check from the end: changing timestamps and counters can
            // straddle several cache lines with identical groups between
            // them. Only re-encode through the last changed group.
            var header = cells.len & ~@as(usize, 7);
            const Raw = @Vector(8, vt.Cell.Backing);
            const Bytes = @Vector(8, u8);
            const compare: Raw = @splat(if (copy.visibility.bits == 0 or recolor) text_bits else text_bits | style_bits);
            if (header != cells.len) {
                const base = cells.len - 8;
                const b: Raw = @bitCast(cells[base..][0..8].*);
                if (base >= old.used) {
                    // The entire overlapping group was padding. New ink
                    // anywhere in it requires a fresh row, not a patch.
                    if (@reduce(.Or, b) != 0) return false;
                } else {
                    const a: Raw = @bitCast(old.cells[base..][0..8].*);
                    const changes: u8 = @bitCast(((a ^ b) & compare) != @as(Raw, @splat(0)));
                    if (changes >> @intCast(header - base) != 0) return false;
                }
            }
            // Only a miss needs the exact end of text. Entire zero groups
            // in the template can be checked with a single new-row load.
            // Leave the first eight lanes for the header patch below.
            while (header >= old.used + 32) : (header -= 32) {
                const tail: @Vector(32, vt.Cell.Backing) = @bitCast(cells[header - 32 .. header][0..32].*);
                if (@reduce(.Or, tail) != 0) return false;
            }
            // Keep each group's difference live until the combined test:
            // a timestamp can end in any of the four cache lines. Never
            // read the first group here; the patcher has to visit it anyway.
            while (header >= 40) : (header -= 32) {
                var diff: [4]Raw = undefined;
                inline for (&diff, 1..) |*slot, i| {
                    const a: Raw = @bitCast(old.cells[header - i * 8 ..][0..8].*);
                    const b: Raw = @bitCast(cells[header - i * 8 ..][0..8].*);
                    slot.* = a ^ b;
                }
                const zero: Raw = @splat(0);
                const last = diff[0] | diff[1];
                if (@reduce(.Or, ((last | diff[2] | diff[3]) & compare) != zero)) {
                    if (@reduce(.Or, (last & compare) != zero)) {
                        if (!@reduce(.Or, (diff[0] & compare) != zero)) header -= 8;
                    } else {
                        header -= if (@reduce(.Or, (diff[2] & compare) != zero)) @as(usize, 16) else 24;
                    }
                    break;
                }
            } else {
                while (header > 8) {
                    const a: Raw = @bitCast(old.cells[header - 8 ..][0..8].*);
                    const b: Raw = @bitCast(cells[header - 8 ..][0..8].*);
                    if (@reduce(.Or, ((a ^ b) & compare) != @as(Raw, @splat(0)))) break;
                    header -= 8;
                }
            }
            // Patching one group is useful even for short rows. For
            // longer headers keep at least one full group of payload;
            // otherwise a fresh ASCII scan does less work.
            if (header > 8 and header + 8 > old.len) return false;
            // Every earlier template is a hard line followed by its
            // separator. Include it in the same copy, even for the final
            // row: copyOutput trims terminal breaks once at the end.
            const dest = copy.bytes.unusedCapacitySlice()[0 .. old.len + 1];
            const source = copy.bytes.items[old.start..][0 .. old.len + 1];
            const disallow = compare[0] & ~plain;
            var at: usize = 0;
            // Only a one-byte-to-one-byte replacement preserves offsets.
            // Stop at the first gap, wide glyph, UTF-8 sequence or
            // hidden cell. Later cells must match the encoded body.
            while (at < header) : (at += 8) {
                const a: Raw = @bitCast(old.cells[at..][0..8].*);
                const b: Raw = @bitCast(cells[at..][0..8].*);
                const changed: u8 = @bitCast(((a ^ b) & compare) != @as(Raw, @splat(0)));
                const zero: Raw = @splat(0);
                const ascii: Raw = @splat(plain);
                const hidden: u8 = if (recolor) @bitCast(b & @as(Raw, @splat(style_bits)) ==
                    @as(Raw, @splat(Style.pattern(.{ .style_id = copy.visibility.low })))) else 0;
                const special = hidden | @as(u8, @bitCast((a | b) & @as(Raw, @splat(disallow)) != zero)) |
                    @as(u8, @bitCast(a & ascii == zero)) | @as(u8, @bitCast(b & ascii == zero));
                const bytes: Bytes = @truncate(b >> @splat(@bitOffsetOf(vt.Cell, "content")));
                if (special == 0) {
                    dest[at..][0..8].* = bytes;
                } else {
                    if (at + 8 != header or 8 - @clz(changed) > @ctz(special)) return false;
                    dest[at..][0..8].* = @select(u8, @as(@Vector(8, bool), @bitCast(changed)), bytes, @as(Bytes, source[at..][0..8].*));
                }
            }
            if (recolor and !old.sameVisibility(cells, copy.visibility.low)) return false;
            if (marked and !old.sameMarks(copy, cells[0..old.used])) return false;
            @memcpy(dest[at..], source[at..]);
            copy.bytes.items.len += dest.len;
            return true;
        }
    };

    // A narrow ASCII batch can include interior gaps and concealed text.
    // Materialize both as spaces but leave the final gap pending, just as
    // the scalar path does. Explicitly printed spaces are real text.
    fn asciiRun(self: *Copy, cells: []const vt.Cell, stop: usize, comptime check_hidden: bool) !usize {
        const Raw = @Vector(8, vt.Cell.Backing);
        const Bytes = @Vector(8, u8);
        const mask = text_bits & ~@as(vt.Cell.Backing, @bitCast(vt.Cell.init(127)));
        try self.bytes.ensureUnusedCapacity(alloc, stop + 7);
        const dest = self.bytes.unusedCapacitySlice();
        var i: usize = 0;
        var committed: usize = 0;
        // Decode two cache lines per store. A hidden suffix can span
        // whole groups; only a group with ink advances the commit point.
        const Group = @Vector(16, vt.Cell.Backing);
        const Out = @Vector(16, u8);
        while (i + 16 <= stop) : (i += 16) {
            const raw: Group = @bitCast(cells[i..][0..16].*);
            if (@reduce(.Or, raw) & mask != 0) break;
            const bytes: Out = @truncate(raw >> @splat(@bitOffsetOf(vt.Cell, "content")));
            var empty = bytes == @as(Out, @splat(0));
            if (check_hidden) {
                const gaps = @as(u16, @bitCast(empty)) | self.hiddenLanes(16, raw);
                if (gaps != 0xffff) committed = i + 16 - @clz(~gaps);
                empty = @bitCast(gaps);
            }
            dest[i..][0..16].* = @select(u8, empty, @as(Out, @splat(' ')), bytes);
        }
        if (!check_hidden) {
            // Only the last gap can be pending. Most runs end in text,
            // so keep the lane-mask extraction out of the hot loop.
            committed = i;
            while (committed != 0 and cells[committed - 1].content.codepoint.data == 0) {
                const tail: Group = @bitCast(cells[committed - 16 .. committed][0..16].*);
                const ink: u16 = @bitCast(tail & @as(Group, @splat(plain)) != @as(Group, @splat(0)));
                committed -= @clz(ink);
                if (ink != 0) break;
            }
        }
        while (i < stop and i + 8 <= cells.len) {
            const raw: Raw = @bitCast(cells[i..][0..8].*);
            const bytes: Bytes = @truncate(raw >> @splat(@bitOffsetOf(vt.Cell, "content")));
            const changed: u8 = @bitCast(raw & @as(Raw, @splat(mask)) != @as(Raw, @splat(0)));
            var gaps: u8 = @bitCast(bytes == @as(Bytes, @splat(0)));
            if (check_hidden) gaps |= self.hiddenLanes(8, raw);
            // Store into spare capacity, then commit just the selected prefix.
            // A hidden suffix stays pending across soft wraps, including a
            // short last vector ending at an OSC or selection boundary.
            dest[i..][0..8].* = @select(u8, @as(@Vector(8, bool), @bitCast(gaps)), @as(Bytes, @splat(' ')), bytes);
            if (changed != 0 or i + 8 > stop) {
                const n = @min(stop - i, @ctz(changed));
                if (n == 0) break;
                if (i == 0 and stop >= 8 and ((n <= 2 and (cells[n].wide == .wide or cells[n].content_tag != .codepoint)) or
                    (self.marks.items.len != 0 and cells[n].hasGrapheme())))
                    return self.mixed(cells, stop);
                gaps |= @as(u8, 0xff) << @intCast(n);
                if (gaps != 0xff) committed = i + 8 - @clz(~gaps);
                i += n;
                break;
            }
            if (gaps != 0xff) committed = i + 8 - @clz(~gaps);
            i += 8;
        }
        self.bytes.items.len += committed;
        self.spaces = i - committed;
        return i;
    }

    inline fn pairWords(comptime n: usize, cp: @Vector(n, u16)) @Vector(n, u16) {
        const V = @TypeOf(cp);
        return ((cp & @as(V, @splat(63))) << @splat(8)) | (cp >> @splat(6)) | @as(V, @splat(0x80c0));
    }

    // Compact eight one- or two-byte UTF-8 words without a target-specific
    // byte shuffle. Merge neighbors twice, shifting by the left member's
    // encoded length. Both stores fit in the reservation; overlap is safe
    // because the next store only replaces uncommitted zero padding.
    fn packShort(dest: []u8, cp: @Vector(8, u16)) usize {
        const V = @TypeOf(cp);
        const ascii = cp < @as(V, @splat(128));
        const words = @select(u16, ascii, cp, pairWords(8, cp));
        const short: u8 = @bitCast(ascii);
        const V32 = @Vector(4, u32);
        const V64 = @Vector(2, u64);
        const neighbors: V32 = @bitCast(words);
        const lo = neighbors & @as(V32, @splat(0xffff));
        const Shift = @Vector(4, u5);
        const shifts = @select(u5, lo < @as(V32, @splat(128)), @as(Shift, @splat(8)), @as(Shift, @splat(16)));
        const groups: V64 = @bitCast(lo | ((neighbors >> @splat(16)) << shifts));
        const widths: @Vector(2, u6) = .{ 32 - 8 * @as(u6, @popCount(short & 3)), 32 - 8 * @as(u6, @popCount(short & 0x30)) };
        const halves: [2]u64 = (groups & @as(V64, @splat(0xffffffff))) | ((groups >> @splat(32)) << widths);
        const middle: usize = 8 - @as(usize, @popCount(short & 15));
        std.mem.writeInt(u64, dest[0..8], halves[0], .little);
        std.mem.writeInt(u64, dest[middle..][0..8], halves[1], .little);
        return 16 - @as(usize, @popCount(short));
    }

    // Dispatch validates the scalar range. Four-byte UTF-8 fits in
    // the original 32-bit lane, with no byte interleave or narrowing.
    inline fn quadWords(comptime n: usize, cp: @Vector(n, u32)) @Vector(n, u32) {
        const V = @TypeOf(cp);
        const high = (cp >> @splat(12)) & @as(V, @splat(63));
        const mid = (cp >> @splat(6)) & @as(V, @splat(63));
        const low = cp & @as(V, @splat(63));
        return (cp >> @splat(18)) | (high << @splat(8)) | (mid << @splat(16)) | (low << @splat(24)) | @as(V, @splat(0x808080f0));
    }

    // Encode mixed scripts into independent little-endian words. A packed
    // prefix sum turns their byte counts into store offsets (at most 32,
    // so no carries between lanes). Adjacent stores can overwrite padding,
    // never committed bytes. The final word fits the four-bytes/cell bound.
    fn packScalars(dest: []u8, cp: @Vector(8, u32)) usize {
        const V = @TypeOf(cp);
        const two = cp >= @as(V, @splat(0x80));
        const three = cp >= @as(V, @splat(0x800));
        const four = cp >= @as(V, @splat(0x10000));
        const low = cp & @as(V, @splat(63));
        const mid = (cp >> @splat(6)) & @as(V, @splat(63));
        const triple = (cp >> @splat(12)) | (mid << @splat(8)) | (low << @splat(16)) | @as(V, @splat(0x8080e0));
        const occupied: V = @intFromBool(cp != @as(V, @splat(0)));
        var words: V = undefined;
        var sizes: V = undefined;
        if (!@reduce(.Or, two != three) and !@reduce(.Or, four)) {
            // A common mix in CJK logs is digits, three-byte text and
            // zero-width tails. Each non-ASCII word adds exactly two bytes.
            words = @select(u32, three, triple, cp);
            sizes = occupied + (@as(V, @intFromBool(three)) << @splat(1));
        } else {
            const pair = (cp >> @splat(6)) | (low << @splat(8)) | @as(V, @splat(0x80c0));
            const quad = quadWords(8, cp);
            words = @select(u32, three, @select(u32, four, quad, triple), @select(u32, two, pair, cp));
            sizes = occupied + @as(V, @intFromBool(two)) + @as(V, @intFromBool(three)) + @as(V, @intFromBool(four));
        }
        // Combine neighbors before computing offsets. A spacer is a
        // zero-length, zero-valued word, even across a pair boundary.
        // Four unaligned stores suffice and the last fits the original
        // four-byte-per-cell bound even for eight supplementary scalars.
        // Adjacent lanes already occupy the low and high halves of a
        // little-endian pair. Keep the data in that register layout;
        // the low size alone selects where the high word is inserted.
        const Pairs = @Vector(4, u64);
        const halves: Pairs = @bitCast(words);
        const counts: Pairs = @bitCast(sizes);
        const shifts = @as(@Vector(4, u6), @truncate(counts)) << @splat(3);
        const pairs: [4]u64 = (halves & @as(Pairs, @splat(0xffffffff))) | ((halves >> @splat(32)) << shifts);
        const widths: [4]u8 = @as(@Vector(4, u8), @truncate(counts + (counts >> @splat(32))));
        const ends = std.mem.readInt(u32, &widths, .little) *% 0x01010101;
        inline for (0..4) |j| {
            const start: usize = if (j == 0) 0 else @as(u8, @truncate(ends >> (8 * (j - 1))));
            std.mem.writeInt(u64, dest[start..][0..8], pairs[j], .little);
        }
        return @intCast(ends >> 24);
    }

    fn concealed(self: *const Copy, cell: *const vt.Cell) bool {
        if (self.visibility.bits == 0) return false;
        if (self.visibility.low == self.visibility.high) return cell.style_id == self.visibility.low;
        if (cell.style_id < self.visibility.low or cell.style_id > self.visibility.high) return false;
        if (self.visibility.contiguous) return true;
        if (self.visibility.bits & (@as(u64, 1) << @as(u6, @truncate(cell.style_id))) == 0) return false;
        if (self.visibility.high - self.visibility.low < 64) return true;
        const p = self.page.?.page();
        return p.styles.get(p.memory, cell.style_id).flags.invisible;
    }

    inline fn putPair(dest: []u8, part: u21) void {
        dest[0..2].* = .{ @intCast(0xc0 | (part >> 6)), @intCast(0x80 | (part & 63)) };
    }

    inline fn putMarks(self: *Copy, extra: []const u21, remaining: usize, dest: *[]u8, len: *usize) !void {
        // Preserve the reservation for every remaining base, even when
        // one cluster expands beyond the capacity of the entire row.
        const need = 4 * (remaining + extra.len);
        if (need > dest.*.len - len.*) {
            self.bytes.items.len += len.*;
            try self.bytes.ensureUnusedCapacity(alloc, need);
            dest.* = self.bytes.unusedCapacitySlice();
            len.* = 0;
        }
        var pos = len.*;
        for (extra) |part| {
            if (part -% 0x80 < 0x780) {
                putPair(dest.*[pos..], part);
                pos += 2;
            } else pos += try std.unicode.utf8Encode(part, dest.*[pos..]);
        }
        len.* = pos;
    }

    const plain: vt.Cell.Backing = @bitCast(vt.Cell.init(127));
    inline fn simpleBase(cell: vt.Cell) bool {
        const raw: vt.Cell.Backing = @bitCast(cell);
        return raw & (text_bits & ~(plain | grapheme_tag)) == 0 and raw & plain != 0;
    }

    // A page with SGR 8 can still have long visible runs. Bound the
    // indexed walk once, before it dereferences any out-of-line marks.
    fn visiblePrefix(self: *const Copy, cells: []const vt.Cell) usize {
        if (self.visibility.bits == 0) return cells.len;
        var i: usize = 0;
        while (i + 8 <= cells.len) : (i += 8) {
            const mask = self.hiddenLanes(8, @bitCast(cells[i..][0..8].*));
            if (mask != 0) return i + @ctz(mask);
        }
        while (i < cells.len and !self.concealed(&cells[i])) i += 1;
        return i;
    }

    // Keep the common indexed, single-accent walk independent of the
    // expanding encoder's cursor, capacity and pending-gap state. Stop
    // before the first complex base; the caller resumes at exactly it.
    noinline fn simpleClusters(page: *const vt.page.Page, marks: []const Mark, cells: []const vt.Cell, dest: []u8) !struct { usize, usize } {
        var i: usize = 0;
        var len: usize = 0;
        // Advance by one cell even between sparse marks. Searching each
        // short prefix with a vector makes the next load depend on its mask.
        while (i < cells.len) : (i += 1) {
            const cell = cells[i];
            if (!simpleBase(cell)) {
                // An ordinary scalar between marked fields does not end
                // the indexed walk. Never step over a clip or wrap spacer.
                if (cell.content_tag != .codepoint or cell.content.codepoint.data == 0 or cell.gridWidth() > cells.len - i) break;
                len += try std.unicode.utf8Encode(cell.content.codepoint.data, dest[len..]);
                i += cell.gridWidth() - 1;
                continue;
            }
            const base: u32 = cell.content.codepoint.data;
            if (!cell.hasGrapheme()) {
                dest[len] = @intCast(base);
                len += 1;
                continue;
            }
            if (marks[i].len != 1) break;
            // Only a marked lane owns an initialized index entry. Prove
            // all eight tags and widths before gathering references.
            if (i + 8 <= cells.len and cells[i + 1].hasGrapheme()) batch: {
                const Raw = @Vector(8, vt.Cell.Backing);
                const group: Raw = @bitCast(cells[i..][0..8].*);
                const check: Raw = @splat(text_bits & ~plain);
                if (@reduce(.Or, group & check != @as(Raw, @splat(grapheme_tag)))) break :batch;
                const V = @Vector(8, u32);
                const bases: V = @truncate((group & @as(Raw, @splat(plain))) >> @splat(@bitOffsetOf(vt.Cell, "content")));
                if (@reduce(.Or, bases == @as(V, @splat(0)))) break :batch;
                var lengths: V = undefined;
                var parts: V = undefined;
                inline for (0..8) |j| {
                    const cluster = marks[i + j];
                    lengths[j] = cluster.len;
                    parts[j] = cluster.offset.ptr(page.memory)[0];
                }
                if (@reduce(.Or, lengths != @as(V, @splat(1))) or @reduce(.Max, parts -% @as(V, @splat(0x80))) >= 0x780) break :batch;
                const words = bases | @as(V, @splat(0x80c000)) | ((parts >> @splat(6)) << @splat(8)) |
                    ((parts & @as(V, @splat(63))) << @splat(16));
                const bytes: @Vector(32, u8) = @bitCast(words);
                const lanes = comptime std.simd.iota(i32, 24);
                dest[len..][0..24].* = @shuffle(u8, bytes, undefined, lanes + @divTrunc(lanes, @as(@Vector(24, i32), @splat(3))));
                len += 24;
                i += 7;
                continue;
            }
            const part: u32 = marks[i].offset.ptr(page.memory)[0];
            if (part -% 0x80 >= 0x780) break;
            // Four bytes are reserved per cell. Commit three, leaving
            // the padding byte for the next base or the general encoder.
            const word = base | 0x80c000 | ((part >> 6) << 8) | ((part & 63) << 16);
            std.mem.writeInt(u32, dest[len..][0..4], word, .little);
            len += 3;
        }
        return .{ i, len };
    }

    // A variable-width run can include wide glyphs, accents, hidden cells
    // and unprinted gaps. Encode gaps speculatively, then leave only the
    // trailing gap pending. A printed space is always committed.
    fn mixed(self: *Copy, cells: []const vt.Cell, stop: usize) !usize {
        // @min infers u8 here, but four bytes per cell need up to 512.
        const limit: usize = @min(stop, 128);
        try self.bytes.ensureUnusedCapacity(alloc, limit * 4);
        var dest = self.bytes.unusedCapacitySlice();
        var len: usize = 0;
        var pending: usize = 0;
        var i: usize = 0;
        const Raw = @Vector(8, vt.Cell.Backing);
        const mask = text_bits & ~@as(vt.Cell.Backing, @bitCast(vt.Cell.init(0x7ff)));
        if (cells[0].wide == .narrow and !cells[0].hasGrapheme() and cells[0].codepoint() < 0x800) {
            while (i + 8 <= limit) : (i += 8) {
                const raw: Raw = @bitCast(cells[i..][0..8].*);
                if (@reduce(.Or, raw & @as(Raw, @splat(mask))) != 0) break;
                const Short = @Vector(8, u16);
                const cp: Short = @truncate(raw >> @splat(@bitOffsetOf(vt.Cell, "content")));
                var gaps: u8 = @bitCast(cp == @as(Short, @splat(0)));
                if (self.visibility.bits != 0) gaps |= self.hiddenLanes(8, raw);
                pending = if (gaps == 0xff) pending + 8 else @clz(~gaps);
                const visible = @select(u16, @as(@Vector(8, bool), @bitCast(gaps)), @as(Short, @splat(' ')), cp);
                if (@reduce(.Max, visible) < 128) {
                    dest[len..][0..8].* = @as(@Vector(8, u8), @truncate(visible));
                    len += 8;
                } else len += packShort(dest[len..], visible);
            }
        }
        // A wide base owns its tail. A tail at a clipped left edge has
        // already been handled by appendCells. Leave the terminal wrap
        // spacer to the scalar loop: it contributes neither text nor space.
        if (i + 8 <= limit and !cells[i].hasGrapheme()) {
            const V = @Vector(8, u32);
            const spacer: vt.Cell.Backing = @bitCast(vt.Cell{ .wide = .spacer_tail });
            const stop_at = limit - @intFromBool(cells[limit - 1].wide == .spacer_head);
            const start = i;
            while (i + 8 <= stop_at) : (i += 8) {
                const raw: Raw = @bitCast(cells[i..][0..8].*);
                const shifted: V = @truncate(raw >> @splat(@bitOffsetOf(vt.Cell, "content")));
                var cp = shifted & @as(V, @splat(std.math.maxInt(u21)));
                const tags = raw & @as(Raw, @splat(tag_bits));
                if (@reduce(.Or, tags) != 0) {
                    // Only clusters need the out-of-line walk. An erased
                    // cell is a gap, even if the RGB bits look like text
                    // or an invalid Unicode scalar.
                    if (@reduce(.Or, tags == @as(Raw, @splat(grapheme_tag)))) break;
                    cp = @select(u32, tags == @as(Raw, @splat(0)), cp, @as(V, @splat(0)));
                }
                const surrogate: u8 = @bitCast(cp >> @splat(11) == @as(V, @splat(0x1b)));
                const overflow: u8 = @bitCast(cp > @as(V, @splat(0x10ffff)));
                if (surrogate | overflow != 0) break;
                const tails: u8 = @bitCast(raw & @as(Raw, @splat(spacer)) != @as(Raw, @splat(0)));
                const zeros: u8 = @bitCast(cp == @as(V, @splat(0)));
                var gaps = zeros & ~tails;
                if (self.visibility.bits != 0) {
                    const hidden = self.hiddenLanes(8, raw) & ~tails;
                    // Hidden wide bases occupy two blank columns even
                    // when the spacer has no style of its own.
                    gaps |= hidden | ((hidden << 1) & tails);
                }
                if (gaps != 0) cp = @select(u32, @as(@Vector(8, bool), @bitCast(gaps)), @as(V, @splat(' ')), cp);
                if (tails & ~gaps == 0 and @reduce(.Max, cp) < 128) {
                    dest[len..][0..8].* = @as(@Vector(8, u8), @truncate(cp));
                    len += 8;
                } else len += packScalars(dest[len..], cp);
                pending = if (gaps == 0xff) pending + 8 else @clz(~gaps);
                // Consume a concealed base's second column here when the
                // pair straddles batches; its tail need not carry style.
                if (gaps & 0x80 != 0 and cells[i + 7].wide == .wide) {
                    dest[len] = ' ';
                    pending += 1;
                    len += 1;
                    i += 1;
                }
            }
            if (i != start and i <= limit and cells[i - 1].wide == .wide) i += 1;
        }
        const page = self.page.?.page();
        // On indexed pages, calculate the physical origin once and walk
        // both arrays in lockstep. Sparse pages only probe marked cells.
        // Only stacks that fit the current buffer can stay in this loop.
        if (i < limit and (self.marks.items.len != 0 or (self.visibility.bits == 0 and cells[i].hasGrapheme()))) {
            inline for (.{ true, false }) |indexed| {
                if ((self.marks.items.len != 0) == indexed) {
                    const offset = @intFromPtr(cells.ptr) - @intFromPtr(page.cells.ptr(page.memory));
                    const marks = if (indexed) self.marks.items[offset / @sizeOf(vt.Cell) ..] else &.{};
                    const visible = if (indexed) i + self.visiblePrefix(cells[i..limit]) else limit;
                    if (indexed) {
                        const consumed, const written = try simpleClusters(page, marks[i..], cells[i..visible], dest[len..]);
                        if (consumed != 0) pending = 0;
                        i += consumed;
                        len += written;
                    }
                    while (i < visible) : (i += 1) {
                        const cell = cells[i];
                        if (!simpleBase(cell)) break;
                        dest[len] = @intCast(cell.content.codepoint.data);
                        if (cell.hasGrapheme()) {
                            const extra = if (indexed) marks[i].offset.ptr(page.memory)[0..marks[i].len] else page.lookupGrapheme(&cells[i]).?;
                            if (extra.len == 1) {
                                if (extra[0] -% 0x80 >= 0x780) break;
                                putPair(dest[len + 1 ..], extra[0]);
                                len += 2;
                            } else {
                                // Complex accents can spend unused capacity,
                                // never the four bytes per unvisited cell.
                                // Publish only a fully encoded stack: selectors
                                // and longer marks take the general path below.
                                if (extra.len > (dest.len - len - 1 - 4 * (limit - i - 1)) / 2) break;
                                var j: usize = 0;
                                // Validate the full scalar before narrowing: a
                                // supplementary mark can alias a short accent.
                                const V = @Vector(4, u32);
                                while (j + 4 <= extra.len) : (j += 4) {
                                    const parts: V = @as(@Vector(4, u21), extra[j..][0..4].*);
                                    if (@reduce(.Max, parts -% @as(V, @splat(0x80))) >= 0x780) break;
                                    dest[len + 1 + 2 * j ..][0..8].* = @bitCast(pairWords(4, @truncate(parts)));
                                }
                                while (j < extra.len and extra[j] -% 0x80 < 0x780) : (j += 1)
                                    putPair(dest[len + 1 + 2 * j ..], extra[j]);
                                if (j != extra.len) break;
                                len += 2 * j;
                            }
                        }
                        len += 1;
                        pending = 0;
                    }
                }
            }
        }
        // Plain mixed-script prose needs only the scalar and grid advance.
        // Switch once, at the first gap or cluster, to the general loop.
        inline for (.{ false, true }) |rich| {
            if (rich or self.visibility.bits == 0) {
                while (i < limit) {
                    const cell = &cells[i];
                    const cp = if (rich) cell.codepoint() else cell.content.codepoint.data;
                    if (!rich and (cell.content_tag != .codepoint or cp == 0)) break;
                    const start = i;
                    i += cell.gridWidth();
                    if (rich) {
                        if (cell.wide == .spacer_head) continue;
                        const hidden = self.concealed(cell);
                        if (hidden or cp == 0) {
                            if (hidden and cell.wide == .narrow)
                                i = Hidden.eqlEnd(cells[0..limit], i, Hidden.pattern(cell.*));
                            const width = i - start;
                            // Two unvisited cells guarantee eight spare
                            // bytes; later stores replace the padding.
                            if (width <= 8 and start + 1 < limit)
                                @memset(dest[len..][0..8], ' ')
                            else
                                @memset(dest[len..][0..width], ' ');
                            pending += width;
                            len += width;
                            continue;
                        }
                    }
                    pending = 0;
                    if (cp < 128) {
                        dest[len] = @intCast(cp);
                        len += 1;
                    } else if (cp < 0x800) {
                        putPair(dest[len..], cp);
                        len += 2;
                    } else len += try std.unicode.utf8Encode(cp, dest[len..]);
                    if (rich and cell.hasGrapheme()) {
                        const extra = self.grapheme(page, cell);
                        // A two-byte accent on a short base still fits the
                        // original four-byte scalar reservation. No resize
                        // check or variable-length loop for this cluster.
                        if (extra.len == 1 and cp < 0x800 and extra[0] -% 0x80 < 0x780) {
                            putPair(dest[len..], extra[0]);
                            len += 2;
                        } else try self.putMarks(extra, limit -| i, &dest, &len);
                    }
                }
            }
        }
        self.bytes.items.len += len - pending;
        self.spaces = pending;
        return i;
    }
    // A wide run interleaves each base with a spacer. Gather eight bases
    // before encoding instead of halving SIMD occupancy. Short wide spans
    // keep the four-base kernel; never read beyond the selected columns.
    fn unicodeRun(self: *Copy, comptime stride: usize, cells: []const vt.Cell, stop: usize, first: u21) !usize {
        // An isolated symbol before ASCII or a change in cell width
        // cannot fill even one uniform group. Avoid the extra buffer
        // reservation and style scan before the mixed encoder takes over.
        const next = cells[stride];
        if (next.wide != cells[0].wide or next.content.codepoint.data < 128) return self.mixed(cells, stop);
        if (stride == 2 and (cells.len < 16 or stop < 15)) return self.packRun(2, 4, cells, stop, first);
        return self.packRun(stride, 8, cells, stop, first);
    }

    fn packRun(self: *Copy, comptime stride: usize, comptime n: usize, cells: []const vt.Cell, stop: usize, first: u21) !usize {
        if (first < 0x800) return self.encodeRun(stride, n, 2, cells, stop);
        if (first < 0x10000) return self.encodeRun(stride, n, 3, cells, stop);
        return self.encodeRun(stride, n, 4, cells, stop);
    }

    fn encodeRun(self: *Copy, comptime stride: usize, comptime n: usize, comptime width: usize, cells: []const vt.Cell, stop: usize) !usize {
        const Raw = @Vector(n, vt.Cell.Backing);
        const Bits = @Vector(n, if (width == 4) u32 else u16);
        const Bytes = @Vector(n, u8);
        const Mask = @Int(.unsigned, n);
        const data: vt.Cell.Backing = @bitCast(vt.Cell.init(if (width == 4) std.math.maxInt(u21) else 0xffff));
        const mask = text_bits & ~data;
        const expected: Raw = @splat(@as(vt.Cell.Backing, @bitCast(cells[0])) & mask);
        const batch = n * stride;
        // A selected wide base may own a trimmed tail.
        const limit = @min(cells.len, stop + stride - 1) / stride * stride;
        if (limit < batch) return 0;
        try self.bytes.ensureUnusedCapacity(alloc, limit / stride * width);
        const dest = self.bytes.unusedCapacitySlice();
        var i: usize = 0;
        // End the last load at the clip instead of re-dispatching up to
        // seven scalar tails. Overlap only already proven homogeneous
        // lanes: the stores then rewrite the same bytes at the same offsets.
        while (true) : (i = @min(i + batch, limit - batch)) {
            const group: @Vector(batch, vt.Cell.Backing) = @bitCast(cells[i..][0..batch].*);
            const raw: Raw = if (stride == 1) group else @shuffle(vt.Cell.Backing, group, undefined, std.simd.iota(i32, n) << @splat(1));
            var mismatch: Mask = @bitCast(raw & @as(Raw, @splat(mask)) != expected);
            if (self.visibility.bits != 0) mismatch |= self.hiddenLanes(n, raw);
            const shifted: Bits = @truncate(raw >> @splat(@bitOffsetOf(vt.Cell, "content")));
            const cp = if (width == 4) shifted & @as(Bits, @splat(std.math.maxInt(u21))) else shifted;
            const other: Mask = switch (width) {
                2 => @bitCast(cp -% @as(Bits, @splat(128)) >= @as(Bits, @splat(0x800 - 128))),
                3 => @as(Mask, @bitCast(cp < @as(Bits, @splat(0x800)))) |
                    @as(Mask, @bitCast(cp >> @splat(11) == @as(Bits, @splat(0x1b)))),
                4 => @bitCast(cp -% @as(Bits, @splat(0x10000)) >= @as(Bits, @splat(0x100000))),
                else => unreachable,
            };
            const different = mismatch | other;
            if (i == 0 and different != 0) return self.mixed(cells, stop);
            const bytes: [width * n]u8 = switch (width) {
                2 => @bitCast(pairWords(n, cp)),
                3 => blk: {
                    // Keep both continuation bytes in one word. A single
                    // fixed permutation inserts the leads, with no length
                    // table or intermediate deinterleaving of the tails.
                    const tails: @Vector(2 * n, u8) = @bitCast(((cp >> @splat(6)) & @as(Bits, @splat(63))) |
                        ((cp & @as(Bits, @splat(63))) << @splat(8)) | @as(Bits, @splat(0x8080)));
                    const leads = @as(Bytes, @truncate(cp >> @splat(12))) | @as(Bytes, @splat(0xe0));
                    break :blk @shuffle(u8, tails, leads, indices: {
                        var lanes: [3 * n]i32 = undefined;
                        for (0..n) |j| lanes[3 * j ..][0..3].* = .{ ~@as(i32, j), 2 * j, 2 * j + 1 };
                        break :indices lanes;
                    });
                },
                4 => @bitCast(quadWords(n, cp)),
                else => unreachable,
            };
            // The reservation covers a whole group. Commit only the
            // homogeneous prefix; the next encoder overwrites the rest.
            dest[i / stride * width ..][0 .. width * n].* = bytes;
            if (different != 0) {
                i += @as(usize, @ctz(different)) * stride;
                break;
            }
            if (i + batch == limit) {
                i = limit;
                break;
            }
        }
        self.bytes.items.len += i / stride * width;
        return i;
    }

    // The bounds are relative to the visible slice, not grid columns.
    pub fn append(self: *Copy, remaining: []const Line, first: u16, end: u16) !void {
        const line = &remaining[0];
        const stop = if (!line.wrapped and line.measured_end != null) @min(end, line.measured_end.?) else end;
        if (first >= stop) return;
        const node = line.pin.node;
        if (node != self.page) {
            // Projected rows can reverse at a block boundary. Count only
            // contiguous rows from this page, stopping as soon as there
            // is enough coverage to justify building the dense index.
            var rows: usize = 1;
            const page = node.page();
            const half = (@as(usize, page.size.rows) + 1) / 2;
            if (remaining.len >= half and page.graphemeCount() >= min_marks) {
                while (rows < half) : (rows += 1) {
                    const next = &remaining[rows];
                    if (next.first == next.limit or next.pin.node != node or next.row != line.row + rows) break;
                }
            }
            try self.beginPage(node, rows);
        }
        const cells = line.pin.cells(.all)[line.first + first .. line.first + stop];
        _ = try self.appendCells(cells, line.wrapped);
    }

    fn textEnd(cells: []const vt.Cell) usize {
        var stop = cells.len;
        // Nonzero cells can still be erases and wide spacers. Only a
        // hard break can discard such padding from the encoded payload.
        if (stop != 0 and !cells[stop - 1].hasText()) {
            const Raw = @Vector(8, vt.Cell.Backing);
            const data: Raw = @splat(@bitCast(vt.Cell.init(std.math.maxInt(u21))));
            // Both background tags share the high tag bit. The low tag
            // bit also occurs on a grapheme and must not disqualify it.
            const background_tag: Raw = @splat(@as(vt.Cell.Backing, 2) << @bitOffsetOf(vt.Cell, "content_tag"));
            stop -= 1;
            if (stop != 0 and cells[stop - 1].hasText()) return stop;
            while (stop >= 8) {
                const raw: Raw = @bitCast(cells[stop - 8 .. stop][0..8].*);
                const nonzero: u8 = @bitCast(raw & data != @as(Raw, @splat(0)));
                const fills: u8 = @bitCast(raw & background_tag != @as(Raw, @splat(0)));
                const mask = nonzero & ~fills;
                stop -= @clz(mask);
                if (mask != 0) return stop;
            }
            while (stop != 0 and !cells[stop - 1].hasText()) stop -= 1;
        }
        return stop;
    }

    fn appendCells(self: *Copy, cells: []const vt.Cell, wrapped: bool) !usize {
        const used = if (wrapped) cells.len else trimmedLen(cells);
        const stop = if (wrapped) used else textEnd(cells[0..used]);
        var col: usize = 0;
        while (col < stop) {
            const cell = &cells[col];
            col += cell.gridWidth();
            // A complete wide glyph steps over its tail. A tail reached
            // on its own is a visible gap at a clipped OSC boundary.
            if (cell.wide == .spacer_head) continue;
            const hidden = self.concealed(cell);
            if (!cell.hasText() or hidden) {
                const start = col - cell.gridWidth();
                if (hidden and cell.wide == .narrow) {
                    // Keep interior spacing without decoding concealed text.
                    // Wide bases own their tails; wrap spacers own no column.
                    col = Hidden.eqlEnd(cells[0..stop], col, Hidden.pattern(cell.*));
                } else if (cell.wide == .narrow) {
                    const Blank = vt.page.Mask(vt.Cell, &.{ "content_tag", "content", "wide" }, 8);
                    col = Blank.eqlEnd(cells[0..stop], col, Blank.pattern(cell.*));
                }
                self.spaces += col - start;
                continue;
            }
            if (self.spaces != 0) {
                try self.bytes.appendNTimes(alloc, ' ', self.spaces);
                self.spaces = 0;
            }
            const cp = cell.codepoint();
            if (cell.hasGrapheme()) {
                const start = col - cell.gridWidth();
                col = start + try self.mixed(cells[start..], stop - start);
                continue;
            }
            if (cell.wide == .narrow and col + 7 <= cells.len) {
                const start = col - 1;
                if (cp < 128) {
                    const n = if (self.visibility.bits == 0)
                        try self.asciiRun(cells[start..], stop - start, false)
                    else
                        try self.asciiRun(cells[start..], stop - start, true);
                    col = start + n;
                    continue;
                }
                if (start + 8 <= stop) {
                    const n = try self.unicodeRun(1, cells[start..], stop - start, cp);
                    if (n != 0) {
                        col = start + n;
                        continue;
                    }
                }
            } else if (cell.wide == .wide and col + 5 <= stop and cp >= 128) {
                const start = col - 2;
                const n = try self.unicodeRun(2, cells[start..], stop - start, cp);
                if (n != 0) {
                    col = start + n;
                    continue;
                }
            }
            if (cp < 128) {
                try self.bytes.append(alloc, @intCast(cp));
            } else {
                try self.bytes.ensureUnusedCapacity(alloc, 4);
                self.bytes.items.len += try std.unicode.utf8Encode(cp, self.bytes.unusedCapacitySlice()[0..4]);
            }
        }
        return used;
    }
};

// Two blocks can share a physical row. Match the projected block, not
// the first prompt that a search from column zero happens to find.
fn blockIndex(self: *const Terminal, id: u64) ?usize {
    var lo: usize = 0;
    var hi = self.blocks.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const b = self.blocks.atPtr(mid);
        if (b.id == id) return mid;
        if (b.id > id) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub fn copyOutput(self: *Terminal, line: Line) !?[]u8 {
    if (line.role != .output or self.alternate()) return null;
    const block = self.blocks.atPtr(self.blockIndex(line.block_id) orelse return null);
    var scan = Scan.init(&self.term.screens.active.pages);
    const end = if (block.elapsed == null) self.extent() else 0;
    const view = block.view(&scan, self, end) orelse return null;
    const span = view.output;
    const count = span.rows();
    if (count == 0) return null;
    // Memory is proportional to the retained text; don't materialize the
    // whole output as a second array of rows or as an intermediate string.
    var result: Copy = .{};
    defer result.deinit();
    // A clicked archived command can be thousands of pages from either
    // end of the list. Its projected line is already inside the span.
    scan.seek(&line);
    var row = span.start.y;
    const stop = row + count;
    var blanks: usize = 0;
    var prior: Copy.Encoded = .{};
    while (row < stop) {
        const p = scan.pin(row);
        const page = p.node.page();
        const n = @min(stop - row, page.size.rows - p.y);
        try result.beginPage(p.node, n);
        // A dense page is cheaper to encode once than to compare both
        // rows' clusters. Sparse accents can still share long messages.
        const marks = page.graphemeCount();
        const dense_marks = marks * 8 > @as(usize, page.size.cols) * page.size.rows;
        // Neither style IDs nor grapheme offsets have global meaning.
        // Plain output, however, can share its encoded body through a
        // page transition without resolving either page's local tables.
        const local = marks != 0 or result.visibility.bits != 0;
        if (local) prior = .{};
        // Alternating diagnostics (source and annotation, request and
        // response) need two templates. Keep the older one only within
        // this page; it may reference local marks or concealed styles.
        var previous: Copy.Encoded = .{};
        var misses: u8 = 0;
        defer if (local or misses != 0) {
            prior = .{};
        };
        const rows = page.rows.ptr(page.memory)[p.y..][0..n];
        const Blank = vt.page.Mask(vt.page.Row, &.{ "blank", "wrap" }, 8);
        var y: usize = 0;
        while (y < rows.len) {
            const meta = &rows[y];
            if (meta.blank and !meta.wrap) {
                // A wrapped blank still contributes columns to the next
                // row. A hard blank contributes just a deferred break.
                const next = Blank.eqlEnd(rows, y + 1, Blank.pattern(meta.*));
                result.spaces = 0;
                blanks += next - y;
                row += @intCast(next - y);
                y = next;
                continue;
            }
            defer {
                row += 1;
                y += 1;
            }
            if (blanks != 0) {
                try result.bytes.appendNTimes(alloc, '\n', blanks);
                blanks = 0;
            }
            const left, const right = span.columns(row, self.cols);
            const cells = page.getCells(meta)[left..right];
            // A successful comparison proves text and padding together.
            // Stop speculating on high-entropy pages after two misses.
            if (misses < 2 and !meta.wrap and !(meta.grapheme and dense_marks) and result.spaces == 0 and cells.len >= 8) {
                if (prior.reuse(&result, cells, meta.grapheme) or previous.reuse(&result, cells, meta.grapheme)) {
                    misses = 0;
                    continue;
                }
                if (prior.len != 0) misses += 1;
                previous = prior;
                const start = result.bytes.items.len;
                const used = try result.appendCells(cells, false);
                prior = .{ .cells = cells, .used = @max(8, used), .start = start, .len = result.bytes.items.len - start };
            } else _ = try result.appendCells(cells, meta.wrap);
            if (row + 1 < stop and !meta.wrap) try result.newline();
        }
    }
    result.bytes.shrinkRetainingCapacity(std.mem.trimEnd(u8, result.bytes.items, "\n").len);
    return try result.bytes.toOwnedSlice(alloc);
}

// Frame-local finger into the page list. Boundaries are visited newest
// first, then each visible range in forward order. Search from the last
// hit in both directions instead of walking from the head for each pin.
const Scan = struct {
    head: *vt.PageList.List.Node,
    tail: *vt.PageList.List.Node,
    tail_top: u32,
    node: *vt.PageList.List.Node,
    top: u32,

    fn init(pages: *const vt.PageList) Scan {
        const node = pages.pages.last.?;
        const top: u32 = @intCast(pages.total_rows - node.rows());
        return .{ .head = pages.pages.first.?, .tail = node, .tail_top = top, .node = node, .top = top };
    }

    fn seek(self: *Scan, line: *const Line) void {
        self.node = line.pin.node;
        self.top = line.row - line.pin.y;
    }

    // Before the active area, whole pages only move on prefix eviction
    // or resize. Remember coordinates, never a borrowed node pointer:
    // Ghostty's tracked pin supplies the current page on every lookup.
    const Hint = struct { head: u64, serial: u64, top: u32 };

    fn historical(self: *Scan, ref: Ref, hint: *?Hint, active: u32) ?Coord {
        if (!valid(ref)) return null;
        const node = ref.?.node;
        if (node == self.head or node == self.tail) return self.position(ref);
        if (hint.*) |h| {
            if (h.head == self.head.serial and h.serial == node.serial) {
                self.node = node;
                self.top = h.top;
                return .{ .x = ref.?.x, .y = self.top + ref.?.y };
            }
        }
        const at = self.position(ref).?;
        if (self.top + node.rows() <= active)
            hint.* = .{ .head = self.head.serial, .serial = node.serial, .top = self.top };
        return at;
    }

    fn position(self: *Scan, ref: Ref) ?Coord {
        if (!valid(ref)) return null;
        const p = ref.?;
        if (p.node == self.head) return .{ .x = p.x, .y = p.y };
        if (p.node == self.tail) return .{ .x = p.x, .y = self.tail_top + p.y };
        if (p.node != self.node) {
            var up = self.*;
            var down = self.*;
            while (true) {
                if (up.node.prev) |prev| {
                    up.node = prev;
                    up.top -= prev.rows();
                    if (prev == p.node) {
                        self.* = up;
                        break;
                    }
                }
                if (down.node.next) |next| {
                    down.top += down.node.rows();
                    down.node = next;
                    if (next == p.node) {
                        self.* = down;
                        break;
                    }
                }
            }
        }
        return .{ .x = p.x, .y = self.top + p.y };
    }

    fn pin(self: *Scan, row: u32) vt.Pin {
        if (row >= self.tail_top) return .{ .node = self.tail, .y = @intCast(row - self.tail_top) };
        if (row > self.top and self.tail_top - row < row - self.top) {
            self.node = self.tail;
            self.top = self.tail_top;
        } else if (row < self.top and row < self.top - row) {
            // A pinned prefix can sit at the opposite end of scrollback
            // from the visible live tail. Keep the finger near the tail.
            if (row < self.head.rows()) return .{ .node = self.head, .y = @intCast(row) };
            self.node = self.head;
            self.top = 0;
        }
        while (row < self.top) {
            self.node = self.node.prev.?;
            self.top -= self.node.rows();
        }
        while (row - self.top >= self.node.rows()) {
            self.top += self.node.rows();
            self.node = self.node.next.?;
        }
        return .{ .node = self.node, .y = @intCast(row - self.top) };
    }
};

// The cursor may be in the middle of a multiline edit or above a progress
// display. Include backgrounds too, but not the unused tail of the screen.
fn extent(self: *Terminal) u32 {
    if (self.active_end != 0) return self.active_end;
    var end = self.base + self.rows;
    const first = self.cursor.row + 1;
    var node = self.term.screens.active.pages.pages.last.?;
    pages: while (end > first) {
        const page = node.page();
        const top = end - page.size.rows;
        const limit = @max(first, top);
        while (end > limit) : (end -= 1) {
            const row = page.getRow(@intCast(end - top - 1));
            if (!row.blank and !vt.Cell.isEmptyAll(page.getCells(row))) break :pages;
        }
        if (end == first) break;
        node = node.prev.?;
    }
    self.active_end = end;
    return end;
}

fn forgetReading(self: *Terminal) void {
    const r = self.reading orelse return;
    if (r.pin) |p| self.recycle(&self.term.screens.get(.primary).?.pages, p);
    self.reading = null;
}

pub fn scroll(self: *Terminal, delta: i32) void {
    if (delta == 0) return;
    self.forgetReading();
    self.offset = if (delta < 0) self.offset -| @abs(delta) else self.offset +| @abs(delta);
    self.pauseFollow();
}

/// A real navigation gesture can hit a boundary without moving any rows.
pub fn pauseFollow(self: *Terminal) void {
    self.followed_block = 0;
    self.paused = self.phase == .running and self.follow;
    // Opposite wheel events may cancel before a frame. Even at an idle
    // prompt the reader needs its pin back for a subsequent reflow.
    if (self.offset != 0 and self.captured_offset == self.offset) self.captured_offset = null;
}

pub fn toggleFollow(self: *Terminal) void {
    self.setFollow(!self.follow or self.paused);
}

fn setFollow(self: *Terminal, enabled: bool) void {
    self.follow = enabled;
    self.paused = false;
    // At an idle prompt the toggle changes only the policy for future
    // commands. Keep the history anchor even if reflow beats the next frame.
    if (self.phase != .running) return;
    self.followed_block = if (enabled) self.blocks.frontPtr().?.id else 0;
    if (enabled) self.forgetReading();
    self.captured_offset = null;
}

pub fn frame(self: *Terminal) !void {
    try self.capture(true);
}

/// Off-cycle selection layout must not acknowledge changes the renderer has
/// not seen. In particular, leave the previous source map and VT flags alone.
pub fn frameForCopy(self: *Terminal) !void {
    try self.capture(false);
}

fn capture(self: *Terminal, consume: bool) !void {
    // Duration ticks, cursor overlays and selection drags don't mutate the
    // grid. Keep the borrowed projection until a write, resize or scroll.
    if (self.captured_offset != self.offset) {
        errdefer self.captured_offset = null;
        try self.project();
        self.captured_offset = self.offset;
        self.pending_frame = true;
    }
    if (!consume) return;
    if (!self.pending_frame) {
        if (self.has_damage) {
            for (self.lines.items) |*line| line.dirty = false;
            self.has_damage = false;
        }
        return;
    }
    // Publish the projection once, even if a selection requested it first.
    // Inspect every slice before clearing shared row and page dirty bits.
    try self.previous.resize(alloc, self.lines.items.len);
    const generation = self.alternateGeneration();
    for (self.lines.items, self.previous.items, 0..) |*line, *stamp, i| {
        if (i >= self.in_place) {
            stamp.source = .from(line, generation);
            stamp.id = line.id;
        }
        if (i >= self.in_place or line.dirty) {
            stamp.hash = line.fingerprint;
            stamp.mark_scalars = line.mark_scalars;
            stamp.end = line.measured_end.?;
        }
        if (line.first == line.limit) continue;
        const page = line.pin.node.page();
        page.dirty = false;
        page.getRow(line.pin.y).dirty = false;
    }
    // matchRow has finished borrowing both the old stamps and the
    // displaced-row index, including frames first requested for a copy.
    if (self.previous.capacity > 65536 / @sizeOf(Stamp) and self.rows < self.previous.capacity / 4)
        self.previous.shrinkAndFree(alloc, self.previous.items.len);
    if (self.row_index.capacity > 65536 / @sizeOf(RowIndex) and self.rows < self.row_index.capacity / 8)
        self.row_index.clearAndFree(alloc);
    self.term.flags.dirty = .{};
    if (self.redraw) self.palette_version += 1;
    self.redraw = false;
    self.pending_frame = false;
}

fn alternateGeneration(self: *const Terminal) ?u64 {
    if (self.term.screens.active_key == .primary) return null;
    return self.stream.handler.alternate_epoch + self.term.screens.generation(.alternate);
}

// Grid scrolls and inserted commands move runs of consecutive rows. Only
// look up the first displaced source; keep reading in order from the hit.
fn matchRow(self: *Terminal, line: *Line, i: usize, source: Source, next: *usize) !?*const Stamp {
    const prior = self.previous.items;
    const expected = if (next.* < prior.len and std.meta.eql(prior[next.*].source, source)) &prior[next.*] else null;
    if (expected) |stamp| {
        line.id = stamp.id;
        next.* += 1;
        if (i < self.in_place) return stamp;
    } else {
        line.id = source.id();
        next.* = i + 1;
    }
    if (i < self.in_place) {
        self.in_place = i;
        const size = std.math.ceilPowerOfTwoAssert(usize, @max(prior.len, self.lines.items.len));
        try self.row_index.resize(alloc, size);
        const table = self.row_index.items;
        @memset(table, .{});
        for (prior, 0..) |*stamp, j| {
            const head = RowIndex.bucket(table, stamp.id);
            if (j < i) {
                head.claim(table, j);
            } else {
                table[j].next_old = head.old;
                head.old = @intCast(j);
            }
        }
    }
    const table = self.row_index.items;
    retry: while (true) : (line.id +%= 1) {
        if (line.id == 0 or line.id == std.math.maxInt(u64)) continue;
        const head = RowIndex.bucket(table, line.id);
        var j = head.used;
        while (j != vacant) : (j = table[j].next_used) {
            if (self.lines.items[j].id == line.id) continue :retry;
        }
        head.claim(table, i);
        if (expected) |stamp| if (stamp.id == line.id) return stamp;
        j = head.old;
        while (j != vacant) : (j = table[j].next_old) {
            if (prior[j].id == line.id and std.meta.eql(prior[j].source, source)) {
                next.* = @as(usize, j) + 1;
                return &prior[j];
            }
        }
        return null;
    }
}

fn project(self: *Terminal) !void {
    const t = &self.term;
    const screen = t.screens.active;
    const cursor = &screen.cursor;
    self.base = @intCast(screen.pages.total_rows - self.rows);
    self.cursor = .{
        .visible = t.modes.get(.cursor_visible),
        .row = self.base + cursor.y,
        .col = if (cursor.x > 0 and screen.cursorCellLeft(1).wide == .wide) cursor.x - 1 else cursor.x,
        .style = switch (cursor.cursor_style) {
            .block => .block,
            .block_hollow => .hollow,
            .bar => .bar,
            .underline => .underline,
        },
        .color = rgba(t.colors.cursor.get().?),
    };
    var bg = rgba(t.colors.background.get().?);
    var fg = rgba(t.colors.foreground.get().?);
    if (t.modes.get(.reverse_colors)) std.mem.swap(u32, &bg, &fg);
    // OSC 10/11 change the defaults independently of the palette dirty bit.
    self.redraw = self.redraw or t.flags.dirty.palette or bg != self.background or fg != self.foreground;
    if (bg != self.background) self.chrome = .on(bg);
    self.background = bg;
    self.foreground = fg;

    // A scroll alone leaves page addresses and row numbers valid. Reuse
    // the last visible source instead of walking from a list end again.
    // A mutating write or resize clears captured_offset before reuse.
    var rows = Scan.init(&screen.pages);
    if (self.captured_offset != null and !self.conventional) {
        var i = self.lines.items.len;
        while (i != 0) {
            i -= 1;
            const line = &self.lines.items[i];
            if (line.role == .divider) continue;
            if (line.first != line.limit) rows.seek(line);
            break;
        }
    }
    // An exceptionally tall viewport need not set the memory floor for
    // every tab. The cursor into the old projection has already been taken.
    if (self.lines.capacity > 65536 / @sizeOf(Line) and self.rows < self.lines.capacity / 4)
        self.lines.clearAndFree(alloc)
    else
        self.lines.clearRetainingCapacity();
    try self.lines.ensureTotalCapacity(alloc, self.rows);
    try self.layout(rows);
    const generation = self.alternateGeneration();
    var next: usize = 0;
    self.in_place = self.lines.items.len;
    self.has_damage = false;
    for (self.lines.items, 0..) |*line, i| {
        const empty = line.first == line.limit;
        const page = if (empty) null else line.pin.node.page();
        const row = if (page) |p| p.getRow(line.pin.y) else null;
        line.wrapped = line.limit == self.cols and row != null and row.?.wrap;
        const old = try self.matchRow(line, i, .from(line, generation), &next);
        const hash = if (empty or row.?.blank) blk: {
            line.measured_end = 0;
            break :blk 0;
        } else if (old == null or t.flags.dirty.clear or page.?.dirty or row.?.dirty)
            fingerprint(line, page.?.getCells(row.?)[line.first..line.limit], row.?.styled, row.?.grapheme)
        else blk: {
            line.measured_end = old.?.end;
            line.mark_scalars = old.?.mark_scalars;
            break :blk old.?.hash;
        };
        line.fingerprint = hash;
        line.dirty = self.redraw or old == null or hash != old.?.hash or
            line.mark_scalars != old.?.mark_scalars or line.measured_end.? != old.?.end;
        self.has_damage = self.has_damage or line.dirty;
    }
}

/// Only the all-zero cell is expendable. A visual blank can still carry
/// a background, style or wide spacer in both row hashes and snapshots.
pub fn trimmedLen(raw: []const vt.Cell) usize {
    var end = raw.len;
    if (end == 0 or !raw[end - 1].isZero()) return end;
    while (end >= 32) : (end -= 32) {
        const tail: @Vector(32, vt.Cell.Backing) = @bitCast(raw[end - 32 .. end][0..32].*);
        if (@reduce(.Or, tail) != 0) break;
    }
    const Raw = @Vector(8, vt.Cell.Backing);
    while (end >= 8) : (end -= 8) {
        const group: Raw = @bitCast(raw[end - 8 .. end][0..8].*);
        const occupied: u8 = @bitCast(group != @as(Raw, @splat(0)));
        if (occupied != 0) return end - @clz(occupied);
    }
    while (end != 0 and raw[end - 1].isZero()) end -= 1;
    return end;
}

// Ghostty also dirties the old and new cursor rows for ligature shaping.
// Our cursor is an overlay. Compare only candidate rows, including the
// out-of-line values behind style IDs and grapheme slots, without keeping
// a second copy of the cell grid.
fn fingerprint(line: *Line, raw: []const vt.Cell, styled: bool, grapheme: bool) u64 {
    line.mark_scalars = 0;
    const end = trimmedLen(raw);
    line.measured_end = @intCast(end);
    if (end == 0) return 0;
    const cells = raw[0..end];
    const p = line.pin;
    var hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(cells));
    if (!styled and !grapheme) return hash;
    // The raw hash already binds every column to its ID. Reduce eight
    // IDs at a time into a set, even when ANSI colors change every cell.
    // Mix common styles in ID order regardless of whether the row also
    // has out-of-line graphemes or larger IDs requiring scalar lookup.
    const Run = vt.page.Mask(vt.Cell, &.{ "content_tag", "style_id" }, 8);
    const page = p.node.page();
    // High-cardinality SGR tables can assign a different ID to every
    // cell. Feed whole groups of packed styles to Wyhash so hashing one
    // style doesn't serialize the next load and multiply. Keep the same
    // order across scalar and vector scans, including marked rows.
    const Batch = struct {
        values: [12]u128 = undefined,
        len: usize = 0,
        mark_scalars: u32 = 0,

        inline fn add(acc: *@This(), value: u128, seed: *u64) void {
            acc.values[acc.len] = value;
            acc.len += 1;
            if (acc.len == acc.values.len) {
                seed.* = std.hash.Wyhash.hash(seed.*, std.mem.asBytes(&acc.values));
                acc.len = 0;
            }
        }

        inline fn marks(acc: *@This(), extra: []const u21, seed: *u64) void {
            acc.mark_scalars += @intCast(extra.len);
            // A style's high 16 bits are reserved and zero.
            const value = if (extra.len == 1) @as(u64, extra[0]) else std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(extra));
            acc.add((@as(u128, 1) << 127) | (@as(u128, extra.len) << 64) | value, seed);
        }
    };
    var batch: Batch = .{};
    var seen: u64 = 0;
    var i: usize = 0;
    const Raw = @Vector(8, vt.Cell.Backing);
    // A sparse mark must not force a second scalar style walk. Gather
    // marked lanes in column order from the same load used for IDs. A
    // high ID hands the entire group back to the ordered scalar path.
    inline for (.{ false, true }) |marked| {
        if (grapheme == marked) {
            var lanes: Raw = @splat(0);
            while (i + 8 <= cells.len) : (i += 8) {
                const group: Raw = @bitCast(cells[i..][0..8].*);
                if (!marked or styled) {
                    const ids: @Vector(8, vt.size.StyleCountInt) = @truncate(group >> @splat(@bitOffsetOf(vt.Cell, "style_id")));
                    if (@reduce(.Max, ids) >= 64) break;
                    lanes |= @as(Raw, @splat(1)) << @as(@Vector(8, u6), @truncate(ids));
                }
                if (marked) {
                    var bits: u8 = @bitCast(group & @as(Raw, @splat(tag_bits)) == @as(Raw, @splat(grapheme_tag)));
                    while (bits != 0) : (bits &= bits - 1) batch.marks(page.lookupGrapheme(&cells[i + @ctz(bits)]).?, &hash);
                }
            }
            seen = @reduce(.Or, lanes);
        }
    }
    while (i < cells.len) {
        const cell = &cells[i];
        const id = cell.style_id;
        if (styled) {
            if (id < 64) {
                seen |= @as(u64, 1) << @intCast(id);
            } else batch.add(@bitCast(page.styles.get(page.memory, id).*), &hash);
        }
        if (grapheme and cell.hasGrapheme()) {
            batch.marks(page.lookupGrapheme(cell).?, &hash);
            i += 1;
        } else {
            const pattern = Run.pattern(cell.*);
            i += 1;
            if (i < cells.len and Run.eqlScalar(cells[i], pattern)) i = Run.eqlEnd(cells, i + 1, pattern);
        }
    }
    line.mark_scalars = batch.mark_scalars;
    seen &= ~@as(u64, 1); // Zero is the default style, not a table entry.
    while (seen != 0) : (seen &= seen - 1) {
        const style = page.styles.get(page.memory, @ctz(seen));
        batch.add(@bitCast(style.*), &hash);
    }
    return if (batch.len == 0) hash else std.hash.Wyhash.hash(hash, std.mem.sliceAsBytes(batch.values[0..batch.len]));
}

// A visible range is contiguous even though adjacent command blocks run
// backwards. Seek once per page; only its two endpoints can clip columns.
fn appendRows(self: *Terminal, scan: *Scan, role: Role, id: u64, span: Span, start: u32, count: u32) void {
    const lines = self.lines.addManyAsSliceAssumeCapacity(count);
    var filled: u32 = 0;
    while (filled < count) {
        const row = start + filled;
        const p = scan.pin(row);
        const n = @min(count - filled, p.node.rows() - p.y);
        for (lines[filled..][0..n], 0..) |*line, i| {
            line.* = .{ .role = role, .row = row + @as(u32, @intCast(i)), .pin = .{ .node = p.node, .y = @intCast(p.y + i) }, .limit = self.cols, .block_id = id };
        }
        filled += n;
    }
    if (start == span.start.y) lines[0].first = span.start.x;
    if (start + count - 1 == span.stop.y) lines[count - 1].limit = span.stop.x;
}

fn layout(self: *Terminal, rows: Scan) !void {
    self.more = false;
    const active = Scan.init(&self.term.screens.active.pages);
    var scan = active;
    // A cursor addressed to a wide tail paints its base. If an OSC marker
    // splits the pair, that base may lie outside the projected output or
    // prompt. Pending wrap instead denotes the boundary after the tail.
    const raw = &self.term.screens.active.cursor;
    const cursor = Coord{ .x = if (raw.pending_wrap) raw.x else self.cursor.col, .y = self.cursor.row };
    const here = boundary(cursor, raw.pending_wrap, self.cols);
    const editing = self.phase == .editing;
    var live: ?View = null;
    var prompt: ?Coord = null;
    self.conventional = self.alternate() or self.mouseTracking() or self.rows < 3;
    if (!self.conventional) {
        if (scan.historical(self.prompt, &self.prompt_page, self.base)) |p| prompt = boundary(p, self.prompt_after, self.cols);
        if (editing) {
            self.conventional = prompt == null or before(here, prompt.?);
        } else {
            live = self.blocks.frontPtr().?.view(&scan, self, if (self.phase == .running) self.extent() else 0);
            // C can precede a CRLF or a wide wrap spacer. The gap after
            // the command has no projected row either, so a cursor moved
            // back into it needs the real grid until it rejoins output.
            self.conventional = live == null or before(here, live.?.output.start);
        }
    }
    if (self.conventional) {
        self.appendRows(&scan, .grid, self.serial, .{ .start = .{ .y = self.base }, .stop = .{ .y = self.base + self.rows } }, self.base, self.rows);
        return;
    }

    const room: u32 = self.rows - 2;
    // The edit belongs to the next C marker. A mere prompt redraw must
    // keep a drag, but a different command at the same address must not.
    const prompt_id = self.serial + @as(u64, @intFromBool(editing));
    if (prompt) |start| {
        const stop: Coord = if (editing) .{ .y = self.extent() } else live.?.command.start;
        const prefix = Span{ .start = start, .stop = stop };
        const last = start.y + prefix.rows();
        var first = start.y;
        if (last - first > room) first = @max(first, @min(last - room, cursor.y -| (room - 1)));
        if (first < last) self.appendRows(&scan, .prompt, prompt_id, prefix, first, @min(room, last - first));
    }
    // Always reserve the title strip, even if the prefix was evicted or
    // the shell supplied no separate input marker.
    if (self.lines.items.len == 0) self.lines.appendAssumeCapacity(.{ .role = .prompt, .block_id = prompt_id });
    const pinned = self.lines.items.len;
    // With just two free rows a footer would leave only the divider.
    // Give the command and its divider priority over navigation hints.
    const free = self.rows - pinned;
    const capacity: u32 = @intCast(if (free == 2) free else free - 1);
    if (self.phase == .running and self.follow and !self.paused) {
        const v = live.?;
        self.followed_block = self.blocks.frontPtr().?.id;
        const top = v.outputOffset();
        self.offset = top + v.output.rows() -| capacity;
        if (self.cursor.visible) self.offset = @min(self.offset, top + (cursor.y -| v.output.start.y));
    } else if (self.phase == .running and self.reading != null) {
        self.offset = self.reading.?.resolve(&scan, live.?, self) orelse blk: {
            self.forgetReading();
            break :blk live.?.rows() -| 1;
        };
    } else if (self.followed_block != 0) {
        // The final PTY read may contain both output and D. Follow the
        // actual end, not the position of the last painted frame. Keep
        // this through a separate A, which can change the pinned height.
        if (self.blocks.frontPtr()) |latest| {
            if (latest.id == self.followed_block) {
                if (live == null) live = latest.view(&scan, self, 0);
                if (live) |v| self.offset = v.rows() -| capacity;
            }
        }
        // A and the rendered prompt can arrive in separate PTY reads.
        // Only B/I commits its height; subsequent edits must not scroll.
        if (editing and self.input != null) self.followed_block = 0;
    }
    // A prompt rewrite invalidates borrowed lines, not a tracked reader.
    // Start the history walk on its page instead of crossing the archive.
    if (self.phase != .running and self.captured_offset == null) {
        if (self.reading) |r| _ = scan.historical(r.pin, &self.reading_page, self.base);
    }
    const requested = self.offset;
    self.history(active, if (self.captured_offset != null) rows else scan, live, capacity, pinned);
    if (self.followed_block != 0) return;
    if (self.offset == 0) return self.forgetReading();
    // Keep the reader even at an idle prompt. While an alternate grid is
    // visible there are no borrowed primary lines to recover it from.
    const first = &self.lines.items[pinned];
    if (self.reading) |r| {
        if (requested == self.offset and r.block_id == first.block_id and r.role == first.role and
            (r.pin == null or (valid(r.pin) and r.pin.?.node == first.pin.node and r.pin.?.y == first.pin.y))) return;
        self.forgetReading();
    }
    var reading = try Reading.init(self, first);
    if (self.phase == .running) {
        const count = live.?.rows();
        if (self.offset >= count) reading.older = self.offset - count;
    }
    if (reading.pin) |pos| {
        const top = first.row - pos.y;
        if (top + pos.node.rows() <= self.base)
            self.reading_page = .{ .head = scan.head.serial, .serial = pos.node.serial, .top = top };
    }
    self.reading = reading;
}

// Walk only as far back as the viewport requires. Skipping a million-line
// command costs one range calculation, not a million line allocations.
fn history(self: *Terminal, initial: Scan, start: Scan, live: ?View, capacity: u32, pinned: usize) void {
    var scan = initial;
    var rows = start;
    var skip = self.offset;
    var remaining = capacity;
    const archived_start = self.blocks.len - self.archived.count;
    var index: usize = 0;
    while (index < self.blocks.len) : (index += 1) {
        if (index == archived_start and skip != 0) {
            // Differences of cumulative counts exclude the destination
            // block itself. Only the oldest block can be partly evicted;
            // compute its current clipped size normally after the seek.
            const newest = self.blocks.atPtr(index).starts.history.through;
            var hi = self.blocks.len;
            while (index + 1 < hi) {
                const mid = index + (hi - index) / 2;
                const through = self.blocks.atPtr(mid).starts.history.through;
                if (newest - through <= skip) index = mid else hi = mid;
            }
            skip -= @intCast(newest - self.blocks.atPtr(index).starts.history.through);
        }
        const b = self.blocks.atPtr(index);
        const v = if (index == 0 and live != null) live.? else b.view(&scan, self, 0) orelse continue;
        const count = v.rows();
        if (skip >= count) {
            skip -= count;
            continue;
        }
        if (remaining == 0) {
            self.more = true;
            return;
        }
        const stop = @min(count, skip + remaining);
        remaining -= stop - skip;
        if (skip < v.divider_rows) self.lines.appendAssumeCapacity(.{ .role = .divider, .block_id = b.id });
        const first = self.lines.items.len;
        const boundary_row = v.outputOffset();
        const command = @max(skip, v.divider_rows);
        const command_end = @min(stop, boundary_row);
        if (command < command_end)
            self.appendRows(&rows, .command, b.id, v.command, v.command.start.y + (command - v.divider_rows), command_end - command);
        const output = @max(skip, boundary_row);
        if (output < stop)
            self.appendRows(&rows, .output, b.id, v.output, v.output.start.y + (output - boundary_row), stop - output);
        if (skip <= v.divider_rows and stop > v.divider_rows) self.lines.items[first].header = b;
        if (stop < count) {
            self.more = true;
            return;
        }
        skip = 0;
    }
    if (remaining > 0 and self.offset > 0) {
        self.offset -|= skip +| remaining;
        self.lines.shrinkRetainingCapacity(pinned);
        return self.history(initial, rows, live, capacity, pinned);
    }
}

fn dim(fg: RGB, bg: RGB) RGB {
    var result: RGB = undefined;
    inline for (.{ "r", "g", "b" }) |field| {
        const a: u16 = @field(fg, field);
        const b: u16 = @field(bg, field);
        @field(result, field) = @intCast((3 * a + 2 * b + 2) / 5);
    }
    return result;
}

fn codepoint(self: *Terminal, line: Line, col: u16) u21 {
    return if (self.paint(line, col).invisible) 0 else line.pin.cells(.all)[col].codepoint();
}

/// Resolve the style at an absolute grid column.
pub fn paint(self: *Terminal, line: Line, col: u16) Paint {
    return self.paintCell(&line, &line.pin.cells(.all)[col]);
}

/// Resolve a cell already borrowed from this line's page.
pub fn paintCell(self: *const Terminal, line: *const Line, cell: *const vt.Cell) Paint {
    const p = line.pin;
    const style = p.style(cell);
    const flags = style.flags;
    const colors = &self.term.colors.palette.current;
    const default_fg: RGB = switch (line.role) {
        .command => @bitCast(@as(u24, @truncate(self.chrome.command))),
        .prompt => @bitCast(@as(u24, @truncate(self.chrome.prompt().success))),
        else => @bitCast(@as(u24, @truncate(self.foreground))),
    };
    const default_bg: RGB = @bitCast(@as(u24, @truncate(if (line.role == .prompt) self.chrome.panel else self.background)));
    var fg = style.fg(.{ .default = default_fg, .palette = colors });
    const resolved_bg = style.bg(cell, colors);
    var bg = resolved_bg orelse default_bg;
    if (flags.inverse) std.mem.swap(RGB, &fg, &bg);
    if (flags.faint) fg = dim(fg, bg);
    return .{
        .invisible = flags.invisible,
        .fg = rgba(fg),
        .bg = rgba(bg),
        .explicit_bg = flags.inverse or resolved_bg != null,
        .bold = flags.bold,
        .italic = flags.italic,
        .underline = if (flags.invisible) 0 else @backingInt(flags.underline),
        .underline_color = if (flags.underline == .none) null else if (style.underlineColor(colors)) |color| rgba(color) else null,
        .strike = flags.strikethrough and !flags.invisible,
        .overline = flags.overline and !flags.invisible,
    };
}

const expect = std.testing.expect;
const equal = std.testing.expectEqual;
// Row-indexed history fixtures exercise the optional divider rows.
const divided: Settings = .{ .show_command_separators = .full };
const prompt_mark = "\x1b]133;A\x07$ \x1b]133;B\x07";
const execute = "\r\n\x1b]133;C\x07";
const done = "\r\n\x1b]133;D;0\x07";

fn expectLine(self: *Terminal, index: usize, expected: []const u8) !void {
    const line = self.lines.items[index];
    var bytes: [256]u8 = undefined;
    var len: usize = 0;
    var x = line.first;
    while (x < line.limit) : (x += 1) {
        const cp = self.codepoint(line, x);
        if (cp == 0) break;
        len += try std.unicode.utf8Encode(cp, bytes[len..]);
    }
    try std.testing.expectEqualStrings(expected, bytes[0..len]);
}

test "theme reload preserves OSC overrides, local follow and explicit canvas-colored fills" {
    const initial: Settings = .{ .background = 0x102030, .foreground = 0x445566, .cursor_color = 0x778899, .selection_background = 0xaabbcc };
    var t: Terminal = undefined;
    try t.initConfigured(24, 6, &initial);
    defer t.deinit();
    try t.write("a\x1b[48;2;16;32;48mb\x1b[0;7mc");
    try t.frame();
    const line = t.lines.items[0];
    try equal(0xff302010, t.background);
    try equal(0xff665544, t.paint(line, 0).fg);
    try equal(0xff998877, t.cursor.color);
    try equal(0xffccbbaa, t.selection_background);
    try expect(!t.paint(line, 0).explicit_bg);
    try equal(t.background, t.paint(line, 1).bg);
    try expect(t.paint(line, 1).explicit_bg and t.paint(line, 2).explicit_bg);

    t.toggleFollow();
    try t.write("\x1b]10;#112233\x07\x1b]11;#445566\x07\x1b]12;#778899\x07");
    try t.frame();
    const version_before = t.palette_version;
    const next: Settings = .{ .background = 0xfafafa, .foreground = 0x223344, .cursor_color = 0x345678, .selection_background = 0xabcdef };
    t.applySettings(&initial, &next);
    try t.frameForCopy();
    try t.frame();
    try expect(!t.follow);
    try equal(0xff332211, t.foreground);
    try equal(0xff665544, t.background);
    try equal(0xff998877, t.cursor.color);
    try equal(0xffefcdab, t.selection_background);
    try equal(version_before + 1, t.palette_version);
    try t.write("\x1b]110\x07\x1b]111\x07\x1b]112\x07");
    try t.frame();
    try equal(0xff443322, t.foreground);
    try equal(0xfffafafa, t.background);
    try equal(0xff785634, t.cursor.color);
    try equal(Chrome.light, t.chrome);
}

test "light canvas and dark reload preserve indexed overrides and readable prompt colors" {
    var t: Terminal = undefined;
    try t.init(32, 6);
    defer t.deinit();
    const dark: Settings = .{ .background = 0x10151e, .foreground = 0xd8e1ee };
    try t.write(prompt_mark ++ "echo" ++ execute ++ "\x1b[34mblue\x1b[0m" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(1, "echo");
    try t.expectLine(2, "blue");
    try expect(Chrome.level(t.background) > Chrome.level(t.foreground));
    try expect(Chrome.fits(Chrome.level(t.background), Chrome.level(t.foreground), 4.5));
    for (light_palette[0..15], 0..) |ink, i| {
        if (i == 7) continue; // ANSI white is also used as a background.
        try expect(Chrome.fits(Chrome.level(t.background), Chrome.level(rgba(ink)), 4.5));
        try expect(Chrome.fits(Chrome.level(t.chrome.panel), Chrome.level(rgba(ink)), 4.5));
    }
    try t.write("\x1b]4;4;#123456\x07");
    t.applySettings(&default_settings, &dark);
    try t.frame();
    try equal(Chrome.dark, t.chrome);
    try equal(0xff563412, t.paint(t.lines.items[2], 0).fg);
    try t.write("\x1b]104;4\x07");
    try t.frame();
    try equal(rgba(dark_palette[4]), t.paint(t.lines.items[2], 0).fg);
    t.applySettings(&dark, &default_settings);
    try t.frame();
    try equal(rgba(light_palette[4]), t.paint(t.lines.items[2], 0).fg);
}

test "separator-free follow accounts for the extra visible row and preserves paused output on reload" {
    const stopped: Settings = .{ .show_command_separators = .none, .follow_output = false };
    const following: Settings = .{ .show_command_separators = .none };
    var t: Terminal = undefined;
    try t.initConfigured(24, 6, &stopped);
    defer t.deinit();
    try t.write(prompt_mark ++ "run" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5\r\n6");
    try t.frame();
    try t.expectLine(1, "run");
    try expect(t.lines.items[1].header != null and t.more);
    try t.expectLine(4, "3");
    t.applySettings(&stopped, &following);
    try t.frame();
    try equal(3, t.offset);
    try t.expectLine(4, "6");
    t.scroll(-1);
    try t.frame();
    try t.expectLine(1, "2");
    t.applySettings(&following, &divided);
    try t.write("\r\n7");
    try t.frame();
    try expect(t.paused);
    try equal(3, t.offset);
    try t.expectLine(1, "2");
    t.applySettings(&divided, &stopped);
    try t.write(done ++ prompt_mark);
    try t.frame();
    try expect(!t.follow and !t.paused);
    try equal(2, t.offset);
    try t.expectLine(1, "2");
}

test "separator reload remaps a divider and archived reader through live growth, reflow and deep seeks" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 7, &divided);
    defer t.deinit();
    const compact: Settings = .{ .show_command_separators = .compact };
    try t.write(prompt_mark ++ "old" ++ execute ++ "HERE\r\n1\r\n2\r\n3\r\n4\r\n5" ++ done);
    for (0..8) |_| try t.write(prompt_mark ++ "mid" ++ execute ++ "abcdefghijkl" ++ done);
    try t.write(prompt_mark ++ "live" ++ execute ++ "first");
    t.scroll(3 + 8 * 3);
    try t.frame();
    try equal(.divider, t.lines.items[1].role);
    t.applySettings(&divided, &compact);
    try t.frame();
    try equal(2 + 8 * 2, t.offset);
    try t.expectLine(1, "old");
    try equal(0, t.lines.items[1].header.?.status.?);
    t.scroll(1);
    try t.frame();
    try t.expectLine(1, "HERE");
    t.applySettings(&compact, &divided);
    try t.write("\r\nlast");
    try t.frameForCopy();
    try equal(4 + 8 * 3 + 2, t.offset);
    try t.expectLine(1, "HERE");
    t.applySettings(&divided, &compact);
    try t.resize(8, 7, 8, 16);
    try t.write(done ++ prompt_mark);
    try t.frame();
    try equal(3 + 8 * 3 + 1, t.offset);
    try t.expectLine(1, "HERE");
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    try expect(!t.more);
    try t.expectLine(1, "1");
    try t.expectLine(5, "5");
}

test "live scrollback limits prune borrowed history even on the alternate grid and retain active output" {
    const compact: Settings = .{ .show_command_separators = .compact };
    const small: Settings = .{ .scrollback_limit = 1, .show_command_separators = .none };
    const disabled: Settings = .{ .scrollback_limit = 0, .show_command_separators = .none };
    var t: Terminal = undefined;
    try t.initConfigured(80, 6, &compact);
    defer t.deinit();
    const pages = &t.term.screens.active.pages;
    const page = pages.pages.first.?.capacity().rows;
    for (0..2 * page) |_| try t.write(prompt_mark ++ "old" ++ execute ++ "history" ++ done);
    try t.write(prompt_mark ++ "recent" ++ execute ++ "kept" ++ done ++ prompt_mark);
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    const rows = pages.total_rows;
    t.applySettings(&compact, &small);
    try t.frame();
    try expect(pages.total_rows < rows and !t.more);
    try t.expectLine(4, "history");
    try t.write("\x1b[?1049h\x1b[Hother");
    try t.frame();
    t.applySettings(&small, &disabled);
    try t.frame();
    try t.expectLine(0, "other");
    try equal(t.rows, pages.total_rows);
    try t.write("\x1b[?1049l");
    t.scroll(-std.math.maxInt(i32));
    try t.frame();
    try t.expectLine(1, "recent");
    try t.expectLine(2, "kept");
    t.applySettings(&disabled, &compact);
    try t.write("next" ++ execute ++ "fresh" ++ done ++ prompt_mark);
    try t.frame();
    try expect(pages.total_rows > t.rows);
    try t.expectLine(4, "kept");
}

test "split OSC events, newest first, chronological output, status and selection" {
    var t: Terminal = undefined;
    try t.initConfigured(44, 15, &divided);
    defer t.deinit();
    const transcript = prompt_mark ++ "ls" ++ execute ++ "alpha\r\nbeta" ++ done ++ prompt_mark ++ "build" ++ execute ++ "problem\r\ntrace\r\n\x1b]133;D;17\x1b\\" ++ prompt_mark;
    for (transcript) |byte| try t.write(&.{byte});
    try t.frame();
    try expect(!t.conventional and t.phase == .editing);
    try t.expectLine(0, "$ ");
    try t.expectLine(2, "build");
    try t.expectLine(3, "problem");
    try t.expectLine(4, "trace");
    try t.expectLine(6, "ls");
    try t.expectLine(7, "alpha");
    try t.expectLine(8, "beta");
    const b = t.lines.items[2].header.?;
    try equal(17, b.status.?);
    try expect(b.elapsed.? >= 0);
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("problem\ntrace", copied);
}

test "multiline edit keeps lines below the cursor pinned; stream pushes prior command down" {
    var t: Terminal = undefined;
    try t.initConfigured(40, 14, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "line" ++ done ++ prompt_mark ++ "one\r\ntwo\x1b[1A");
    try t.frame();
    try t.expectLine(0, "$ one");
    try t.expectLine(1, "two");
    try t.expectLine(3, "old");
    try t.write("\x1b[1B" ++ execute ++ "10%\r50%");
    try t.frame();
    try t.expectLine(0, "$ ");
    try t.expectLine(2, "one");
    try t.expectLine(3, "two");
    try t.expectLine(4, "50%");
    try t.expectLine(6, "old");
    try t.write("\r\nnext\x1b[A\r90%");
    try t.frame();
    try t.expectLine(4, "90%");
    try t.expectLine(5, "next");
    try t.expectLine(7, "old");
}

test "live follow is local to the newest block; scroll down and back across scrollback" {
    var t: Terminal = undefined;
    try t.initConfigured(30, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "oldest" ++ done ++ prompt_mark ++ "seq" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9");
    try t.frame();
    try t.expectLine(6, "9");
    try t.expectLine(0, "$ ");
    t.scroll(-100);
    try t.frame();
    try t.expectLine(2, "seq");
    try t.write("\r\n10");
    try t.frame();
    try t.expectLine(3, "1");
    t.toggleFollow();
    try t.frame();
    try t.expectLine(6, "10");
    t.scroll(999);
    try t.frame();
    try t.expectLine(6, "oldest");
    try t.expectLine(0, "$ ");
    try t.write(done ++ prompt_mark);
    t.scroll(-999);
    try t.frame();
    try t.expectLine(2, "seq");
    try t.expectLine(3, "1");
    try expect(t.more);
}

test "a followed output includes the final burst even if D arrives before repaint" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "stream" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5");
    try t.frame();
    try t.expectLine(4, "5");
    try t.write("\r\n6\r\n7\r\n8" ++ done);
    try t.frameForCopy();
    try t.expectLine(4, "8");
    try t.write("\x1b]133;A\x07top\r\n> \x1b]133;B\x07");
    try t.frame();
    try t.expectLine(4, "8");
    t.scroll(-1);
    try t.frame();
    try t.expectLine(4, "7");
    try t.write("new" ++ execute ++ "A\r\nB\r\nC\r\nD\r\nE");
    try t.frame();
    t.scroll(-1);
    try t.frame();
    try t.expectLine(2, "B");
    try t.write("\r\nF\r\nG" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(1, "B");
}

test "a split multiline prompt follows the final row until input begins or the reader scrolls" {
    for ([_]bool{ false, true }) |manual| {
        var t: Terminal = undefined;
        try t.initConfigured(32, 7, &divided);
        defer t.deinit();
        try t.write(prompt_mark ++ "seq" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5");
        try t.frame();
        t.scroll(0);
        try t.write("\r\n6\r\n7\r\n8\r\n9");
        try t.frame();
        try t.expectLine(5, "9");
        try t.write(done ++ "\x1b]133;A\x07");
        try t.frameForCopy();
        try t.expectLine(5, "9");
        if (manual) t.scroll(-1);
        try t.write("line1\r\nline2\r\n> \x1b]133;B\x07");
        try t.frame();
        try t.expectLine(0, "line1");
        try t.expectLine(5, if (manual) "6" else "9");
        try t.write("edit\r\nmore");
        try t.frame();
        try t.expectLine(5, if (manual) "5" else "8");
    }
}

test "paused reading stays on the same output through page eviction and resumes at the tail" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 6, &divided);
    defer t.deinit();
    t.term.setScrollbackMaxLines(1);
    const pages = &t.term.screens.active.pages;
    const baseline = pages.countTrackedPins();
    try t.write(prompt_mark ++ "stream" ++ execute);
    for (1..pages.limits.max(.lines)) |_| try t.write("before\r\n");
    try t.write("keep\r\n1\r\n2\r\n3\r\n4");
    try t.frame();
    t.scroll(-1);
    try t.frame();
    try t.expectLine(1, "keep");
    const selected = t.lines.items[1].id;
    try t.write("\r\n5\r\n6");
    try t.frameForCopy();
    try equal(selected, t.lines.items[1].id);
    try t.expectLine(1, "keep");
    t.toggleFollow();
    try t.frame();
    try t.expectLine(4, "6");
    try t.write("\x1bc");
    try equal(baseline, pages.countTrackedPins());
}

test "paused reading in a previous command follows neither live growth nor shrinkage" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "one\r\ntwo\r\nthree\r\nfour" ++ done ++ prompt_mark ++ "live" ++ execute ++ "first");
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    try t.expectLine(1, "one");
    try t.write("\r\nmore\r\nlast");
    try t.frame();
    try t.expectLine(1, "one");
    try t.write("\x1b[2A\x1b[J");
    try t.frame();
    try t.expectLine(4, "four");
}

test "a paused reader in an older command survives eviction of its first page" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 6, &divided);
    defer t.deinit();
    const page = t.term.screens.active.pages.pages.first.?.capacity().rows;
    t.term.setScrollbackMaxLines(2 * page);
    try t.write(prompt_mark ++ "old" ++ execute);
    for (0..page) |_| try t.write("before\r\n");
    try t.write("KEEP\r\n");
    for (0..page / 2) |_| try t.write("after\r\n");
    try t.write("last" ++ done ++ prompt_mark ++ "live" ++ execute ++ "first");
    t.scroll(5 + @as(i32, page));
    try t.frame();
    try t.expectLine(1, "KEEP");
    const row = t.lines.items[1];
    for (0..3 * page / 4) |_| try t.write("\r\nmore");
    try t.frameForCopy();
    try expect(t.lines.items[1].row < row.row);
    try equal(row.id, t.lines.items[1].id);
    try t.expectLine(1, "KEEP");
}

test "a deep reader stays on the same output as newer commands reflow" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 7, &divided);
    defer t.deinit();
    const pages = &t.term.screens.active.pages;
    const baseline = pages.countTrackedPins();
    try t.write(prompt_mark ++ "old" ++ execute ++ "abcdefghijklm\r\nHERE\r\n1\r\n2\r\n3\r\n4" ++ done);
    for (0..5) |_| try t.write(prompt_mark ++ "mid" ++ execute ++ "abcdefghijkl" ++ done);
    try t.write(prompt_mark ++ "live" ++ execute ++ "first");
    t.scroll(3 + 5 * 3 + 3);
    try t.frame();
    try t.expectLine(1, "HERE");
    try t.write("\x1b[?1049h\x1b[?7l");
    try t.resize(8, 7, 8, 16);
    try t.write("\x1b[?7h\x1b[?1049l\r\nlast");
    try t.frameForCopy();
    try t.expectLine(1, "HERE");
    try t.write(done ++ prompt_mark);
    try t.frame();
    try t.expectLine(1, "HERE");
    try t.resize(24, 7, 8, 16);
    try t.frame();
    try t.expectLine(1, "HERE");
    try t.write("\x1bc");
    try equal(baseline, pages.countTrackedPins());
}

test "an alternate shell cannot clear or move a scrolled primary edit on resize" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 7, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "HERE\r\n1\r\n2\r\n3\r\n4" ++ done);
    for (0..3) |_| try t.write(prompt_mark ++ "mid" ++ execute ++ "abcdefghijkl" ++ done);
    try t.write("\x1b]133;A;redraw=0\x07$ \x1b]133;B\x07stay");
    t.scroll(3 * 3 + 2);
    try t.frame();
    try t.expectLine(1, "HERE");
    try t.write("\x1b[?1049h\x1b[H\x1b]133;A;redraw=1\x07other");
    try t.frame();
    try t.expectLine(0, "other");
    try t.resize(8, 7, 8, 16);
    try t.write("\x1b[?1049l");
    try t.frame();
    try t.expectLine(0, "$ stay");
    try t.expectLine(1, "HERE");
}

test "canceling scrolls at an idle prompt preserves the reader through reflow" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "abcdefghijkl\r\nKEEP\r\n1\r\n2\r\n3\r\n4" ++ done ++ prompt_mark);
    t.scroll(3);
    try t.frame();
    try t.expectLine(1, "KEEP");
    t.scroll(1);
    t.scroll(-1);
    try t.frame();
    try t.write("\x1b[?1049h");
    try t.resize(8, 6, 8, 16);
    try t.write("\x1b[?1049l");
    try t.frame();
    try t.expectLine(1, "KEEP");
}

test "an idle follow toggle preserves the reader even when a resize arrives before redraw" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "abcdefghijkl\r\nKEEP\r\n1\r\n2\r\n3\r\n4" ++ done ++ prompt_mark);
    t.scroll(3);
    try t.frame();
    for ([_]u16{ 8, 24 }) |cols| {
        t.toggleFollow();
        try t.resize(cols, 6, 8, 16);
        try t.frame();
        try t.expectLine(1, "KEEP");
    }
}

test "overwriting a newer prompt preserves a surviving history row, including a divider" {
    for ([_]u16{ 0, 1, 2 }) |within| {
        var t: Terminal = undefined;
        try t.initConfigured(24, 8, &divided);
        defer t.deinit();
        try t.write(prompt_mark ++ "keep" ++ execute ++ "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix" ++ done ++
            prompt_mark ++ "replace" ++ execute ++ "remove me" ++ done ++ prompt_mark);
        t.scroll(3 + within);
        try t.frame();
        const id = t.lines.items[1].id;
        try equal(within + 3, t.offset);
        // A redraw two rows higher replaces the latest command, but
        // neither its predecessor nor the position selected in it.
        try t.write("\x1b[2A\r\x1b[J" ++ prompt_mark);
        try t.frameForCopy();
        try equal(within, t.offset);
        try equal(id, t.lines.items[1].id);
        try t.frame();
        try t.expectLine(3 - within, "one");
        try equal(1, t.blocks.len);
    }
}

test "erasing the block being read reveals the next surviving command, not a stale offset" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "keep" ++ execute ++ "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix" ++ done ++
        prompt_mark ++ "replace" ++ execute ++ "remove\r\na\r\nb\r\nc\r\nd" ++ done ++ prompt_mark);
    t.scroll(2);
    try t.frame();
    try t.expectLine(1, "remove");
    try t.write("\x1b[6A\r\x1b[J" ++ prompt_mark);
    try t.frameForCopy();
    try equal(0, t.offset);
    try t.expectLine(2, "keep");
    try t.expectLine(3, "one");
    try expect(t.reading == null);
}

test "a prompt after a screen erase cannot resurrect overwritten commands" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 12, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "before" ++ done);
    try t.frame();
    try t.expectLine(0, "$ ");
    try t.expectLine(2, "old");
    try t.expectLine(3, "before");
    try t.write(prompt_mark ++ "clear" ++ execute ++ "\x1b[H\x1b[2J\x1b[3J\x1b]133;D;0\x07" ++ prompt_mark ++ "new" ++ execute ++ "after" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(0, "$ ");
    try t.expectLine(2, "new");
    try t.expectLine(3, "after");
    try equal(4, t.lines.items.len);
}

test "disabled follow leaves the command at the top across output and resize" {
    var t: Terminal = undefined;
    try t.initConfigured(30, 8, &divided);
    defer t.deinit();
    t.toggleFollow();
    try t.write(prompt_mark ++ "seq 20" ++ execute ++ "123456789012345\r\n");
    for (0..19) |_| try t.write("abc\r\n");
    try t.write("last");
    try t.frame();
    try t.expectLine(2, "seq 20");
    try t.resize(10, 9, 9, 21);
    try t.frame();
    try t.expectLine(2, "seq 20");
    try t.expectLine(3, "1234567890");
    try t.expectLine(4, "12345");
    t.toggleFollow();
    try t.frame();
    try t.expectLine(7, "last");
}

test "alternate screen owns the complete grid and restores primary history after resize" {
    var t: Terminal = undefined;
    try t.initConfigured(30, 12, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "vim" ++ execute ++ "\x1b[?1049h\x1b[Htop\x1b[12;1Hbottom");
    try t.frame();
    try expect(t.conventional);
    try t.expectLine(0, "top");
    try t.expectLine(11, "bottom");
    try t.resize(22, 10, 9, 21);
    try t.write("\x1b[?1049lback" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(0, "$ ");
    try t.expectLine(2, "vim");
    try t.expectLine(3, "back");
    try t.write("\x1bc\x1b[Hplain\x1b[6n");
    try t.frame();
    try expect(t.conventional);
    try t.expectLine(0, "plain");
    try std.testing.expectEqualStrings("\x1b[1;6R", t.replies.items);
}

test "submitting an edit cannot silently shorten its selection to the prompt" {
    const Selection = @import("selection.zig");
    var t: Terminal = undefined;
    try t.initConfigured(20, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "run");
    try t.frame();
    var s = Selection.start(t.lines.items[0], 0);
    s.extend(t.lines.items, 0, 4);
    try t.write(execute ++ "result");
    try t.frameForCopy();
    try t.expectLine(0, "$ ");
    try t.expectLine(2, "run");
    try expect(try s.text(&t) == null);
}

test "a shared prompt and command have independent identities and dirtiness" {
    var t: Terminal = undefined;
    try t.initConfigured(16, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cat" ++ execute ++ "abc");
    try t.frame();
    const prompt = t.lines.items[0];
    const cmd = t.lines.items[2];
    const output = t.lines.items[3];
    try equal(prompt.row, cmd.row);
    try expect(prompt.id != cmd.id);
    try equal(t.chrome.prompt().success, t.paint(prompt, 0).fg);
    try equal(t.chrome.panel, t.paint(prompt, 0).bg);
    try equal(t.chrome.command, t.paint(cmd, cmd.first).fg);
    try t.write("\x1b[1;3HC\x1b[2;4H");
    try t.frame();
    try expect(t.lines.items[2].dirty);
    try expect(!t.lines.items[0].dirty and !t.lines.items[3].dirty);
    try t.expectLine(2, "Cat");
    try t.write("\r\n\x1b]133;D;1\x07" ++ prompt_mark ++ "new" ++ execute ++ "xyz");
    try t.frame();
    try equal(cmd.id, t.lines.items[5].id);
    try equal(output.id, t.lines.items[6].id);
    try expect(!t.lines.items[5].dirty and !t.lines.items[6].dirty);
    try equal(1, t.lines.items[5].header.?.status.?);
    for (t.lines.items, 0..) |line, i| {
        for (t.lines.items[0..i]) |other| try expect(line.id != other.id);
    }
}

test "history contrast follows OSC backgrounds and reverse video without recoloring SGR text" {
    var t: Terminal = undefined;
    try t.initConfigured(64, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "shell\x1b[38;2;146;188;255m!\x1b[0m" ++ execute ++ "\x1b[38;2;146;188;255mresult\x1b[0m" ++ done ++ prompt_mark);
    try t.frame();
    const original = t.chrome;
    for ([_][]const u8{ "\x1b]11;#92bcff\x07", "\x1b]11;#77dfb2\x07", "\x1b]11;#ff939e\x07", "\x1b]11;#91a2ba\x07", "\x1b]11;#303e51\x07", "\x1b]11;#777777\x07", "\x1b[?5h" }) |setting| {
        try t.write(setting);
        try t.frame();
        const canvas: RGB = @bitCast(@as(u24, @truncate(t.background)));
        const command = t.lines.items[2];
        try equal(t.chrome.command, t.paint(command, command.first).fg);
        try equal(rgba(rgb(0x92bcff)), t.paint(command, command.first + 5).fg);
        try equal(rgba(rgb(0x92bcff)), t.paint(t.lines.items[3], 0).fg);
        for ([_]u32{ t.chrome.command, t.chrome.success, t.chrome.failure, t.chrome.muted }) |ink| {
            const color: RGB = @bitCast(@as(u24, @truncate(ink)));
            try expect(canvas.contrast(color) >= 4.5);
        }
        try expect(t.chrome.rule != t.background);
    }
    try t.write("\x1b[?5l\x1b]111\x07");
    try t.frame();
    try equal(original, t.chrome);
}

test "copy layouts do not consume style, cluster or color changes" {
    var t: Terminal = undefined;
    try t.init(20, 5);
    defer t.deinit();
    try t.write("\x1b[?2027le\u{301}\x1b[31mA");
    try t.frame();
    try t.write("\x1b[2G\u{308}");
    try t.frameForCopy();
    try t.frame();
    try expect(t.lines.items[0].dirty);
    {
        const line = t.lines.items[0];
        const cluster = &line.pin.cells(.all)[0];
        try equal('e', t.codepoint(line, 0));
        try std.testing.expectEqualSlices(u21, &.{ 0x301, 0x308 }, line.pin.grapheme(cluster).?);
    }
    try t.frame();
    try expect(!t.lines.items[0].dirty);
    try t.write("\x1b[34mA");
    try t.frameForCopy();
    try t.frame();
    try expect(t.lines.items[0].dirty);
    try equal(rgba(light_palette[4]), t.paint(t.lines.items[0], 1).fg);
    try t.write("\x1b]4;4;#123456\x07");
    try t.frameForCopy();
    try t.frame();
    try expect(t.lines.items[0].dirty);
    try equal(0xff563412, t.paint(t.lines.items[0], 1).fg);
    try t.write("\x1b]11;#654321\x07");
    try t.frameForCopy();
    try t.frame();
    try equal(0xff214365, t.background);
    try expect(t.lines.items[0].dirty);
    try t.write("\x1b[4;6H\x1b[6 q\x1b]12;#112233\x07");
    try t.frame();
    try equal(3, t.cursor.row);
    try equal(5, t.cursor.col);
    try equal(.bar, t.cursor.style);
    try equal(0xff332211, t.cursor.color);
    for (t.lines.items) |line| try expect(!line.dirty);
}

test "ANSI fingerprints follow style values, not palette slots or scan strategy" {
    var t: Terminal = undefined;
    try t.init(96, 6);
    defer t.deinit();
    for (0..8) |_| try t.write("\x1b[31mA\x1b[32mB\x1b[31mC\x1b[0mD");
    try t.frame();
    var line = t.lines.items[0];
    const cells = line.pin.cells(.all);
    const vector = fingerprint(&line, cells, true, false);
    try equal(vector, fingerprint(&line, cells, true, true));
    try t.write("\r\x1b[2K");
    for (0..8) |_| try t.write("\x1b[34mA\x1b[32mB\x1b[34mC\x1b[0mD");
    try t.frame();
    try expect(t.lines.items[0].fingerprint != vector);
    try equal(rgba(light_palette[4]), t.paint(t.lines.items[0], 0).fg);
}

test "clean shifted rows retain their measured text and accent stacks for overlays" {
    var t: Terminal = undefined;
    try t.init(24, 4);
    defer t.deinit();
    try t.write("top\r\nA\u{301}\u{308}bc\r\nlast\r\nend");
    try t.frame();
    try t.write("\r\nnext");
    try t.frameForCopy();
    const shifted = t.lines.items[0];
    try expect(!shifted.dirty);
    try equal(3, shifted.measured_end.?);
    try equal(2, shifted.mark_scalars);
    try t.frame();
    try t.write("\x1b[?25l");
    try t.frame();
    try equal(3, t.lines.items[0].measured_end.?);
    try equal(2, t.lines.items[0].mark_scalars);
    try t.write("\x1b[HA\u{327}\x1b[K\x1b[4;1H");
    try t.frameForCopy();
    try t.frame();
    try t.write("\x1b[?25h");
    try t.frame();
    try equal(1, t.lines.items[0].measured_end.?);
    try equal(1, t.lines.items[0].mark_scalars);
}

test "sparse accent changes invalidate selected ink across vector edges and colored erases" {
    var t: Terminal = undefined;
    try t.init(64, 8);
    defer t.deinit();
    const prefix = "\x1b[48;2;150;90;60m\x1b[4X\x1b[4C\x1b[0mabc";
    const suffix = "A\u{301}\u{308}B\u{327}0123456789abcdefg";
    try t.write(prefix ++ suffix ++ "\r\n" ++ prefix ++ suffix);
    try t.frame();
    const line = t.lines.items[0];
    try equal(3, line.mark_scalars);
    try equal(line.fingerprint, t.lines.items[1].fingerprint);
    const drag = @import("selection.zig").start(line, 8);
    try t.write("\x1b[1;9HB\u{300}");
    try t.frameForCopy();
    try expect(drag.resolve(t.lines.items) == null);
    try t.frame();
    try expect(t.lines.items[0].dirty and !t.lines.items[1].dirty);
    try equal(line.fingerprint, t.lines.items[1].fingerprint);
}

test "changing a high style ID affects ink even between equal low styles and clusters" {
    var t: Terminal = undefined;
    try t.init(128, 5);
    defer t.deinit();
    var buf: [32]u8 = undefined;
    for (0..90) |n| try t.write(try std.fmt.bufPrint(&buf, "\x1b[38;5;{d}mA", .{n}));
    try t.write("\x1b[0ma\u{301}\r\n");
    for (0..90) |n| try t.write(try std.fmt.bufPrint(&buf, "\x1b[38;5;{d}mA", .{n}));
    try t.write("\x1b[0ma\u{301}");
    try t.frame();
    const old = t.lines.items[0].fingerprint;
    try equal(old, t.lines.items[1].fingerprint);
    try t.write("\x1b[2;78H\x1b[38;5;123mA");
    try t.frameForCopy();
    try equal(old, t.lines.items[0].fingerprint);
    try expect(old != t.lines.items[1].fingerprint);
    try t.frame();
    try expect(!t.lines.items[0].dirty and t.lines.items[1].dirty);
}

test "paint resolves decorations, inverse, faint and invisible wide cells" {
    var t: Terminal = undefined;
    try t.init(18, 4);
    defer t.deinit();
    try t.write("\x1b[1;3;4:3;9;53;58:2::12:34:56mA\x1b[8m界\x1b[0;7;2;38;2;0;0;0;48;2;255;255;255mB");
    try t.frame();
    const line = t.lines.items[0];
    const styled = t.paint(line, 0);
    try expect(styled.bold and styled.italic and styled.overline and styled.strike);
    try equal(3, styled.underline);
    try equal(0xff38220c, styled.underline_color.?);
    const hidden = t.paint(line, 1);
    const cell = &line.pin.cells(.all)[1];
    try expect(cell.wide == .wide and !hidden.overline and !hidden.strike);
    try equal(0, hidden.underline);
    try equal(0, t.codepoint(line, 1));
    const inverse = t.paint(line, 3);
    try equal(0xff999999, inverse.fg);
    try equal(0xff000000, inverse.bg);
}

test "a copied or scrolled-away history row keeps its identity on return" {
    var t: Terminal = undefined;
    try t.initConfigured(12, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "seq" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7");
    try t.frameForCopy();
    const tail = t.lines.items[4].id;
    try t.frame();
    try t.expectLine(4, "7");
    try equal(tail, t.lines.items[4].id);
    t.scroll(-20);
    try t.frame();
    try t.expectLine(4, "2");
    t.toggleFollow();
    try t.frame();
    try equal(tail, t.lines.items[4].id);
    try expect(t.lines.items[4].dirty);
}

test "scroll and reflow keep only matching source rows clean" {
    var t: Terminal = undefined;
    try t.init(8, 4);
    defer t.deinit();
    try t.write("first\r\n123456789\r\nlast");
    try t.frame();
    const wrapped = t.lines.items[1];
    try expect(wrapped.wrapped);
    try t.write("\r\nnext");
    try t.frame();
    try equal(wrapped.id, t.lines.items[0].id);
    try expect(!t.lines.items[0].dirty and t.lines.items[3].dirty);
    try t.resize(12, 5, 8, 16);
    try t.frameForCopy();
    try t.frame();
    try t.expectLine(1, "123456789");
    try expect(t.lines.items[1].dirty and !t.lines.items[1].wrapped);
    try t.write("\x1b[1;4r\x1b[1;1H\x1b[M");
    try t.frame();
    try t.expectLine(0, "123456789");
    try expect(t.lines.items[0].dirty);
}

test "mouse epochs follow sessions, not encoding or active motion levels" {
    var t: Terminal = undefined;
    try t.init(20, 6);
    defer t.deinit();
    try t.write("\x1b[?1003s\x1b[?1003h");
    const active = t.mouseEpoch();
    try t.write("\x1b[?1003h\x1b[?1002h\x1b[?1006h\x1b[?1006l");
    try equal(active, t.mouseEpoch());
    try t.write("\x1b[?1003r\x1b[?1003h");
    try expect(t.mouseTracking() and t.mouseEpoch() != active);
    const restored = t.mouseEpoch();
    try t.write("\x1b[?1003l\x1b[?1003h");
    try expect(t.mouseEpoch() != restored);
    const primary = t.mouseEpoch();
    try t.write("\x1b[?47h");
    const alternate_epoch = t.mouseEpoch();
    try expect(primary != alternate_epoch);
    try t.write("\x1b[?47l");
    try expect(t.mouseEpoch() != alternate_epoch);
    const exited = t.mouseEpoch();
    try t.write("\x1bc\x1b[?1003h");
    try expect(t.mouseEpoch() != exited);
}

test "alternate wheel mode resets fractional motion but leaves mouse grabs alone" {
    var t: Terminal = undefined;
    try t.init(20, 6);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?1003h\x1b[?1007h\x1b[?1007s");
    const grab = t.mouseEpoch();
    const wheel = t.scrollEpoch();
    try t.write("\x1b[?1007h");
    try equal(wheel, t.scrollEpoch());
    try t.write("\x1b[?1007l\x1b[?1007r");
    try expect(t.term.modes.get(.mouse_alternate_scroll));
    try expect(wheel != t.scrollEpoch());
    try equal(grab, t.mouseEpoch());
}

test "alternate clear-on-entry invalidates an old mouse grab and identical selection" {
    const Selection = @import("selection.zig");
    var t: Terminal = undefined;
    try t.init(20, 6);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?1002h\x1b[Hsame");
    try t.frame();
    const original = Selection.start(t.lines.items[0], 0);
    const grab = t.mouseEpoch();
    try t.write("\x1b[?47h");
    try t.frameForCopy();
    try expect(original.resolve(t.lines.items) != null);
    try equal(grab, t.mouseEpoch());
    try t.write("\x1b[?1049h\x1b[Hsame");
    try t.frameForCopy();
    try expect(original.resolve(t.lines.items) == null);
    try expect(grab != t.mouseEpoch());
}

test "synchronized output counts real starts across one read, restores and resets" {
    var t: Terminal = undefined;
    try t.init(24, 6);
    defer t.deinit();
    const hold = "\x1b[?2026h";
    const release = "\x1b[?2026l";
    try t.write(hold);
    try expect(t.invalidated() and t.synchronized());
    try t.write("\x1b[?2026$p");
    try expect(!t.invalidated() and t.synchronized());
    try t.write(hold ++ hold ++ "old\x1b[?2026s");
    try equal(1, t.sync_epoch);
    try t.write(release ++ "new\x1b[?2026r" ++ hold);
    try expect(t.synchronized());
    try equal(2, t.sync_epoch);
    try t.write("\x1bc" ++ hold ++ release ++ hold);
    try expect(t.synchronized());
    try equal(4, t.sync_epoch);
    try t.write(release);
    try expect(t.invalidated() and !t.synchronized());
}

test "split queries preserve the projection but not at the expense of cursor or palette updates" {
    var t: Terminal = undefined;
    try t.init(24, 6);
    defer t.deinit();
    try t.write("\x1b[31mred");
    try t.frame();
    const initial_palette = t.palette_version;
    try t.write("\x1b[6");
    try expect(!t.invalidated());
    try t.frameForCopy();
    try expect(!t.pending_frame);
    try t.write("n\x1b[5n\x1b[?2026$p");
    try std.testing.expectEqualStrings("\x1b[1;4R\x1b[0n\x1b[?2026;2$y", t.replies.items);
    try t.frameForCopy();
    try expect(!t.pending_frame);
    try t.write("\x1b]10;?;?;?\x07\x1b]21;foreground=?\x1b\\\x1bP+q544E\x1b\\");
    try expect(!t.invalidated());
    try expect(std.mem.endsWith(u8, t.replies.items, "\x1bP1+r544E=787465726D2D323536636F6C6F72\x1b\\"));
    try t.write("\x1b[5n\x1b[2;4H\x1b[6n");
    try expect(t.invalidated());
    try t.frameForCopy();
    try equal(1, t.cursor.row);
    try equal(3, t.cursor.col);
    try t.write("\x1b]4;2;?;1;#123456\x07\x1b[5n");
    try expect(t.invalidated());
    try t.frame();
    try equal(initial_palette + 1, t.palette_version);
    try equal(0xff563412, t.paint(t.lines.items[0], 0).fg);
    try t.write("\x1b[6nX\x1b[5n");
    try t.frame();
    try equal('X', t.codepoint(t.lines.items[1], 3));
}

test "input and parser settings keep the displayed grid until an actual mutation" {
    var t: Terminal = undefined;
    try t.init(24, 6);
    defer t.deinit();
    try t.write("edit");
    try t.frame();
    try t.write("\x1b7\x1b[?2004h\x1b[?2004s\x1b[?2004l\x1b[?2004r\x1b[?1004h\x1b[>4;2m\x1b[3g\x1bH");
    try expect(!t.invalidated());
    try expect(t.term.modes.get(.bracketed_paste) and t.term.modes.get(.focus_event));
    try expect(t.term.flags.modify_other_keys_2);
    try t.frameForCopy();
    try expect(!t.pending_frame);
    try t.write("\r\tX\x1b8");
    try t.frame();
    try t.expectLine(0, "editX");
    try equal(4, t.cursor.col);
    try t.write("\x1b[>11u");
    try expect(t.invalidated());
}

test "split APC data waits for dispatch before invalidating the frame" {
    var t: Terminal = undefined;
    try t.init(20, 6);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[Hvisible");
    try t.frame();
    try t.write("\x1b_Ga=q,i=1,s=1,v=1,f=24;");
    try expect(!t.invalidated());
    try t.write("AAAA");
    try expect(!t.invalidated());
    try t.frameForCopy();
    try t.expectLine(0, "visible");
    try t.write("\x1b\\!");
    try t.frame();
    try t.expectLine(0, "visible!");
}

test "a resize at an empty input marker does not capture the last prompt cell" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 10, &divided);
    defer t.deinit();
    // Otherwise Ghostty clears the edit for the shell to redraw on SIGWINCH.
    try t.write("\x1b]133;A;redraw=0\x07shell$\x1b]133;B\x07");
    try t.resize(6, 10, 8, 16);
    try t.write("run" ++ execute ++ "ok");
    try t.frame();
    try t.expectLine(0, "shell$");
    try t.expectLine(2, "run");
    try t.expectLine(3, "ok");
}

test "erasing paused output does not reinterpret its pin as a previous command" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 7, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "old" ++ execute ++ "A\r\nB\r\nC\r\nD\r\nE" ++ done ++ prompt_mark ++ "run" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5\r\n6");
    try t.frame();
    t.scroll(2);
    try t.frame();
    try t.expectLine(1, "4");
    try t.write("\x1b[4A\r\x1b[Jtwo");
    try t.frame();
    try t.expectLine(1, "two");
    try equal(.output, t.lines.items[1].role);
    try t.write("\r\nthree\r\nfour");
    try t.frame();
    try t.expectLine(1, "two");
}

test "prompt and paused output remain anchored across multiple historical pages" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 8, &divided);
    defer t.deinit();
    const page = t.term.screens.active.pages.pages.first.?.capacity().rows;
    for (0..page + 3) |_| try t.write("prelude\r\n");
    try t.write(prompt_mark ++ "run" ++ execute);
    for (0..page + 5) |_| try t.write("early\r\n");
    try t.write("keep\r\n");
    for (0..page + 7) |_| try t.write("later\r\n");
    try t.frame();
    t.scroll(-@as(i32, page) - 3);
    try t.frame();
    try t.expectLine(0, "$ ");
    try t.expectLine(1, "keep");
    try t.write("next\r\n");
    try t.frameForCopy();
    try t.expectLine(0, "$ ");
    try t.expectLine(1, "keep");
    try t.write("last");
    try t.frame();
    try t.expectLine(1, "keep");
    try t.resize(40, 9, 9, 16);
    try t.frame();
    try t.expectLine(1, "keep");
    t.toggleFollow();
    try t.frame();
    try t.expectLine(7, "last");
}

test "deep wheel reversals keep a paused pin through mutation and alternate resize" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 7, &divided);
    defer t.deinit();
    const page = t.term.screens.active.pages.pages.first.?.capacity().rows;
    try t.write(prompt_mark ++ "run" ++ execute);
    for (0..2 * page - 2) |_| try t.write("before\r\n");
    try t.write("one\r\ntwo\r\nthree\r\n");
    for (0..2 * page) |_| try t.write("after\r\n");
    try t.frame();
    t.scroll(-@as(i32, 2 * page) + 1);
    try t.frame();
    try t.expectLine(1, "one");
    const second = t.lines.items[2].id;
    t.scroll(1);
    try t.frameForCopy();
    try t.expectLine(1, "two");
    try equal(second, t.lines.items[1].id);
    t.scroll(1);
    try t.frame();
    try t.expectLine(1, "three");
    t.scroll(-1);
    try t.frame();
    t.scroll(1);
    t.scroll(-1);
    try t.frame();
    try t.write("next\r\n\x1b[?1049h\x1b[Hother");
    try t.frame();
    try t.expectLine(0, "other");
    try t.resize(40, 8, 8, 16);
    try t.write("\x1b[?1049l");
    try t.frame();
    try t.expectLine(1, "two");
}

test "resize releases synchronized output and reports new geometry in order" {
    var t: Terminal = undefined;
    try t.init(40, 8);
    defer t.deinit();
    try t.resize(40, 8, 10, 20);
    try t.write("\x1b[?2048h\x1b[?2026h\x1b[?2026$p");
    try expect(t.synchronized());
    try t.resize(20, 5, 9, 18);
    try expect(!t.synchronized());
    try t.write("\x1b[16t\x1b[18t\x1b[?996n");
    try std.testing.expectEqualStrings("\x1b[48;8;40;160;400t\x1b[?2026;1$y\x1b[48;5;20;90;180t\x1b[6;18;9t\x1b[8;5;20t\x1b[?997;2n", t.replies.items);
}

test "bounded scrollback prunes old pins without reusing discarded output" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 6, &divided);
    defer t.deinit();
    t.term.setScrollbackMaxLines(1);
    try t.write(prompt_mark ++ "old" ++ execute ++ "gone" ++ done ++ prompt_mark ++ "stream" ++ execute);
    // The effective minimum is one full page, independent of the requested
    // line limit. Leave 32 rows of the stream beyond that page.
    const page_rows = t.term.screens.active.pages.limits.max(.lines);
    for (0..page_rows + 32) |_| try t.write("rolling\r\n");
    try t.write("tail");
    try t.frame();
    try t.expectLine(4, "tail");
    try expect(!valid(t.prompt));
    try t.write(done ++ prompt_mark ++ "next" ++ execute ++ "kept" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(3, "kept");
    t.scroll(10000);
    try t.frame();
    try expect(!t.more);
    try equal(36, t.offset);
    try t.expectLine(1, "rolling");
    try t.expectLine(4, "tail");
}

test "OSC 133 clips a shared command/output/prompt row and preserves copy boundaries" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "echo" ++ "\x1b]133;C\x07value\x1b]133;D;0\x07");
    try t.frame();
    try t.expectLine(2, "echo");
    try t.expectLine(3, "value");
    try t.write("\x1b]133;P;k=i\x07> \x1b]133;B\x07next");
    try t.frame();
    try t.expectLine(0, "> next");
    try t.expectLine(2, "echo");
    try t.expectLine(3, "value");
    try equal(t.lines.items[0].row, t.lines.items[3].row);
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("value", copied);
}

test "whole output copy disambiguates two blocks sharing a physical row" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 10, &divided);
    defer t.deinit();
    const split = "\x1b]133;D;0\x07\x1b]133;P;k=i\x07> \x1b]133;B\x07";
    try t.write(prompt_mark ++ "x\x1b]133;C\x07first" ++ split ++ "y\x1b]133;C\x07second" ++ split);
    try t.frameForCopy();
    try equal(t.lines.items[3].row, t.lines.items[6].row);
    const newer = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(newer);
    const older = (try t.copyOutput(t.lines.items[6])).?;
    defer alloc.free(older);
    try std.testing.expectEqualStrings("second", newer);
    try std.testing.expectEqualStrings("first", older);
    try expect(try t.copyOutput(t.lines.items[2]) == null);
}

test "output copy preserves interior blank pages but drops a trailing blank page" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 8, &divided);
    defer t.deinit();
    const rows = t.term.screens.active.pages.pages.first.?.capacity().rows + 3;
    try t.write(prompt_mark ++ "log" ++ execute ++ "first\r\n");
    for (0..rows) |_| try t.write("\r\n");
    try t.write("last\r\n");
    for (0..rows) |_| try t.write("\r\n");
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("first", text[0..5]);
    try equal(rows + 1, std.mem.count(u8, text, "\n"));
    try std.testing.expectEqualStrings("last", text[6 + rows ..]);
}

test "a matching hard row cannot consume the gap carried into a soft continuation" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 12, &divided);
    defer t.deinit();
    const repeated = "界wordλ and text";
    try t.write(prompt_mark ++ "copy" ++ execute ++ repeated ++ "\r\n" ++ repeated ++
        "\r\nA\x1b[22C" ++ repeated ++ "\r\n" ++ repeated ++ done ++ prompt_mark);
    try t.frame();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    const spaces: [22]u8 = @splat(' ');
    try std.testing.expectEqualStrings(repeated ++ "\n" ++ repeated ++ "\nA" ++ &spaces ++ repeated ++ "\n" ++ repeated, text);
}

test "output copy unwraps wide characters, hides concealed cells and keeps interior hard breaks" {
    var t: Terminal = undefined;
    try t.initConfigured(6, 12, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd" ++ execute ++ "abcde界e\u{301}\r\n\r\na\x1b[8m界\x1b[0mb\r\n" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[4])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("abcde界e\u{301}\n\na  b", text);
}

test "copy packs styled ASCII without exposing concealed runs or losing gaps and clusters" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd" ++ execute ++ "abcdefghi\x1b[31m0123456789abcdef\x1b[8mhidden!!\x1b[0mend" ++
        "\r\nA\x1b[4C1234567e\u{301}ABCDEFGH界é0123456789" ++ done ++ prompt_mark);
    try t.frame();
    const text = (try t.copyOutput(t.lines.items[4])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("abcdefghi0123456789abcdef        end\nA    1234567e\u{301}ABCDEFGH界é0123456789", text);
    var s = @import("selection.zig").start(t.lines.items[3], 0);
    s.extend(t.lines.items, 4, 95);
    const selected = (try s.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(text, selected);
    s = @import("selection.zig").start(t.lines.items[3], 9);
    s.extend(t.lines.items, 3, 19);
    const clipped = (try s.text(&t)).?;
    defer alloc.free(clipped);
    try std.testing.expectEqualStrings("0123456789a", clipped);
}

test "repeated rows cannot drop new ink in a previously zero margin" {
    var t: Terminal = undefined;
    try t.initConfigured(139, 12, &divided);
    defer t.deinit();
    const start = "service log:";
    try t.write(prompt_mark ++ "logs" ++ execute ++ start ++ "\r\n" ++ start ++ "\r\n" ++
        start ++ "\x1b[81G界\r\n" ++ start ++ "\x1b[81G界\r\n" ++
        start ++ "\x1b[81G界\x1b[139Ge\u{301}" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    const wide = start ++ @as([80 - start.len]u8, @splat(' ')) ++ "界";
    try std.testing.expectEqualStrings(start ++ "\n" ++ start ++ "\n" ++ wide ++ "\n" ++ wide ++ "\n" ++ wide ++ @as([56]u8, @splat(' ')) ++ "e\u{301}", copied);
}

test "padded rows never recycle a hidden or changed tail" {
    var t: Terminal = undefined;
    try t.initConfigured(157, 24, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "data" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    const stem = "123456789abcdef";
    for (8..16) |n| {
        for ([_]bool{ false, true }) |hide| {
            if (expected.items.len != 0) {
                try t.write("\r\n");
                try expected.append(alloc, '\n');
            }
            try t.write(stem[0 .. n - 1]);
            try t.write(if (hide) "\x1b[8mZ\x1b[0;44m" else "\x1b[31mZ\x1b[0;43m");
            try t.write("\x1b[K\x1b[0m");
            try expected.appendSlice(alloc, stem[0 .. n - 1]);
            if (!hide) try expected.append(alloc, 'Z');
        }
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, 18, 156);
    const payload = (try drag.text(&t)).?;
    defer alloc.free(payload);
    try std.testing.expectEqualStrings(expected.items, payload);
}

test "repeated rows patch late digits without dropping earlier fields or a changed final byte" {
    var t: Terminal = undefined;
    try t.initConfigured(101, 16, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "log" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    var row: [101]u8 = @splat('x');
    for ([_]usize{ 0, 7, 8, 15, 16, 23, 24, 31, 32, 39, 40, 47, 48, 95, 100 }, 0..) |index, i| {
        row[0] = 'A' + @as(u8, @intCast(i));
        row[index] = '0' + @as(u8, @intCast(i % 10));
        if (i != 0) {
            try t.write("\r\n");
            try expected.append(alloc, '\n');
        }
        try t.write(&row);
        try expected.appendSlice(alloc, &row);
        row[index] = 'x';
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const actual = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected.items, actual);
}

test "separated varying fields before a shared wide suffix retain all changed digits" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 10, &divided);
    defer t.deinit();
    const tail = " status=更新中 λ task waiting for connection to worker";
    const a = "0123 2026-01-03T01:08:58" ++ tail;
    const b = "0124 2026-01-03T01:08:59" ++ tail;
    const third = "0125 2026-01-03T01:09:00" ++ tail;
    const wide = "0125 2026-01-03T01:09:00 status=更新済 λ task waiting for connection to worker";
    try t.write(prompt_mark ++ "jobs" ++ execute ++ a ++ "\r\n" ++ b ++ "\r\n" ++ third ++ "\r\n" ++ wide ++ done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(a ++ "\n" ++ b ++ "\n" ++ third ++ "\n" ++ wide, text);
}

test "recolored log headers and moving concealed fields preserve only visible bytes" {
    var t: Terminal = undefined;
    try t.initConfigured(53, 18, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "series" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    const row = "0000 job 01:45:00 abcdefghijklm ツ 1234567";
    for ([_]usize{ 39, 39, 39, 18, 18, 18, 1, 1, 1, 39, 39 }, 0..) |at, i| {
        var text = row.*;
        text[0] += @as(u8, @intCast(i % 10));
        if (at != 1) text[16] += @as(u8, @intCast(i % 10));
        if (i != 0) {
            try t.write("\r\n");
            try expected.append(alloc, '\n');
        }
        try t.write(if (i % 2 == 0) "\x1b[32m" else "\x1b[33m");
        try t.write(text[0..at]);
        try t.write("\x1b[0;8m");
        try t.write(text[at..][0..2]);
        try t.write("\x1b[0m");
        try t.write(text[at + 2 ..]);
        @memset(text[at..][0..2], ' ');
        try expected.appendSlice(alloc, &text);
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, 13, 52);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items, selected);
}

test "alternating repeated fields never borrow a hidden value or a stale accent" {
    var t: Terminal = undefined;
    try t.initConfigured(47, 16, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "report" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..11) |i| {
        if (i != 0) {
            try expected.append(alloc, '\n');
            try t.write("\r\n");
        }
        const field = [_]u8{ 'A' + @as(u8, @intCast(i)), ' ' };
        const hide = i % 2 == 0;
        const suffix: []const u8 = if (i == 8) " 中 e\u{308}" else " 中 e\u{301}";
        try t.write(&field);
        try t.write(if (hide) "\x1b[8mprivate\x1b[0m" else "private");
        try t.write(suffix);
        try expected.appendSlice(alloc, &field);
        try expected.appendSlice(alloc, if (hide) "       " else "private");
        try expected.appendSlice(alloc, suffix);
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
}

test "repeated text checks concealment under varying colors and the final partial cluster" {
    var t: Terminal = undefined;
    try t.initConfigured(39, 16, &divided);
    defer t.deinit();
    const body = " normal words and 界";
    const a = "\x1b[31m";
    const b = "\x1b[32m";
    const hide = "\x1b[8;34m";
    const show = "\x1b[28;33m";
    const finish_row = "\x1b[0m\r\n";
    const suffix = "e\u{301}\x1b[39Gz\u{327}";
    const changed = "e\u{301}\x1b[39Gz\u{308}";
    try t.write(prompt_mark ++ "read" ++ execute ++
        "01 " ++ a ++ "abc" ++ body ++ a ++ suffix ++ finish_row ++
        "02 " ++ b ++ "abc" ++ body ++ b ++ suffix ++ finish_row ++
        "03 " ++ hide ++ "abc" ++ show ++ body ++ a ++ suffix ++ finish_row ++
        "04 " ++ hide ++ "abc" ++ show ++ body ++ b ++ suffix ++ finish_row ++
        "04 " ++ hide ++ "abc" ++ show ++ body ++ b ++ changed ++ finish_row ++
        "05 " ++ hide ++ "abc" ++ show ++ body ++ a ++ changed ++ finish_row ++
        "06 " ++ b ++ "abc" ++ body ++ a ++ changed ++ finish_row ++
        "07 " ++ b ++ "abc" ++ hide ++ body ++ show ++ changed ++ done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, 10, 38);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(selected, copied);
    try expect(std.mem.find(u8, copied, "03    " ++ body) != null);
    try expect(std.mem.find(u8, copied, "z\u{308}\n05") != null);
    try expect(std.mem.find(u8, copied, "07 abc" ++ body) == null);
}

test "repeated bodies copy fresh headers, masks, interior gaps and out-of-line accents" {
    var t: Terminal = undefined;
    try t.initConfigured(64, 18, &divided);
    defer t.deinit();
    const tail = "界λ─\x1b[8msecret\x1b[0m中 \x1b[2Cdone";
    const shown = "界λ─      中   done";
    try t.write(prompt_mark ++ "rows" ++ execute ++
        "001 " ++ tail ++ "\r\n002 " ++ tail ++ "\r\n" ++
        "00\x1b[8m3\x1b[0m " ++ tail ++ "\r\n004 " ++ tail ++ "\r\n" ++
        "α04 " ++ tail ++ "\r\nA04 " ++ tail ++ "\r\n" ++
        "A04 " ++ tail ++ "e\u{301}\r\nA04 " ++ tail ++ "e\u{308}\r\n" ++
        "time 01:02:03.004 " ++ tail ++ "\r\ntime 01:02:04.005 " ++ tail ++ "\r\n" ++
        "A04 " ++ tail ++ "\r\nA04 " ++ tail ++ "!" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const expected = "001 " ++ shown ++ "\n002 " ++ shown ++ "\n00  " ++ shown ++ "\n004 " ++ shown ++
        "\nα04 " ++ shown ++ "\nA04 " ++ shown ++ "\nA04 " ++ shown ++ "e\u{301}\nA04 " ++ shown ++ "e\u{308}" ++
        "\ntime 01:02:03.004 " ++ shown ++ "\ntime 01:02:04.005 " ++ shown ++ "\nA04 " ++ shown ++ "\nA04 " ++ shown ++ "!";
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected, copied);
    var drag = @import("selection.zig").start(t.lines.items[14], 63);
    drag.extend(t.lines.items, 3, 0);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected, selected);
}

test "narrow UTF-8 runs preserve mixed lengths, style changes and concealed wide advances" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 8, &divided);
    defer t.deinit();
    const mixed = "αβγδεζηθωЖСлово─┬┼┤┐╪╫╔Γaю┴𝄞е\u{301}";
    const hidden = "κρυφό秘密abcdefgh";
    const suffix = "λμνξοπρσ⌘⌘⌘⌘⌘⌘⌘⌘";
    try t.write(prompt_mark ++ "cmd" ++ execute ++ mixed ++ "\x1b[8m" ++ hidden ++ "\x1b[28m" ++ suffix ++ done ++ prompt_mark);
    try t.frame();
    const line = t.lines.items[3];
    const copy = (try t.copyOutput(line)).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(mixed ++ "                 " ++ suffix, copy);
    var selection = @import("selection.zig").start(line, 1);
    selection.extend(t.lines.items, 3, 95);
    const selected = (try selection.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(copy["α".len..], selected);
}

test "short clipboard rows retain printed spaces, interior gaps and late wide ink at every tail alignment" {
    var t: Terminal = undefined;
    try t.initConfigured(112, 40, &divided);
    defer t.deinit();
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try t.write(prompt_mark ++ "padding" ++ execute);
    const body = "0123456789abcdef0123456789abcdef";
    for (0..32) |i| {
        const suffix = if (i % 2 == 0) "  " else " 界";
        if (i != 0) try expected.append(alloc, '\n');
        try expected.appendSlice(alloc, "   ");
        try expected.appendSlice(alloc, body[0..i]);
        try expected.appendSlice(alloc, suffix);
        try t.write("\x1b[3C");
        try t.write(body[0..i]);
        try t.write(suffix);
        if (i % 3 == 0) try t.write("\x1b[41m\x1b[5X\x1b[0m");
        try t.write("\r\n");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
}

test "mixed-width marks restart at the base if a short stack reaches a longer scalar" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 12, &divided);
    defer t.deinit();
    const accents = "A\u{301}\u{308}B\u{300}\u{20d0}e\u{327}\u{301}C\u{301}\u{302}\u{327}\u{300}\u{20d0}D\u{308}\u{327}\u{20d0}\u{301}";
    try t.write(prompt_mark ++ "stacks" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    // Several single accents precede a stack. Stop the plain batches
    // at a real gap, a wide pair, and a stack with a longer final mark.
    const singles = "x\u{301}abcdefghiY\u{308}abcdefghZ\u{327}";
    try t.write(singles ++ "\x1b[2C" ++ singles ++ "界" ++ singles ++ accents);
    try expected.appendSlice(alloc, singles ++ "  " ++ singles ++ "界" ++ singles ++ accents);
    for (0..100) |_| {
        try t.write(accents);
        try expected.appendSlice(alloc, accents);
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, t.lines.items.len - 1, t.cols - 1);
    const text = (try drag.text(&t)).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
}

test "ASCII batches keep real spaces, defer gaps across wraps and drop trailing concealed text" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 11, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "log" ++ execute ++
        "AB \x1b[1CD\x1b[11CE\x1b[8m1234567\x1b[0mF\r\n" ++
        "1\x1b[1C2\x1b[1C3\x1b[1C4\x1b[1C5  \x1b[8m1234567890123\x1b[0m\r\n" ++
        "x\x1b[7Cé\x1b[8msecret!\x1b[0mY" ++ done ++ prompt_mark);
    try t.frame();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings("AB  D           E       F\n1 2 3 4 5  \nx       é       Y", copy);
    var clipped = @import("selection.zig").start(t.lines.items[3], 0);
    clipped.extend(t.lines.items, 3, 15);
    const text = (try clipped.text(&t)).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("AB  D", text);
}

test "long ASCII gaps before accents, wide text and explicit spaces survive both copy paths" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 9, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "gap" ++ execute ++ "A\x1b[47C界a\u{301}   \r\nB\x1b[31Cé " ++ done ++ prompt_mark);
    try t.frameForCopy();
    const spaces: [47]u8 = @splat(' ');
    const expected = "A" ++ &spaces ++ "界a\u{301}   \nB" ++ spaces[0..31] ++ "é ";
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected, copied);
    var s = @import("selection.zig").start(t.lines.items[4], 95);
    s.extend(t.lines.items, 3, 0);
    const selection = (try s.text(&t)).?;
    defer alloc.free(selection);
    try std.testing.expectEqualStrings(expected, selection);
}

test "mixed UTF-8 preserves wide crossings, gaps and clusters at every batch alignment" {
    var t: Terminal = undefined;
    try t.initConfigured(176, 16, &divided);
    defer t.deinit();
    const mix = "Aα▐界𝄞😁|é";
    const prefix = "βaδdλgπy";
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try t.write(prompt_mark ++ "grid" ++ execute);
    for (0..8) |j| {
        const pad = "........"[0..j];
        if (j != 0) try expected.append(alloc, '\n');
        try t.write(prefix);
        try t.write(pad);
        try expected.appendSlice(alloc, prefix);
        try expected.appendSlice(alloc, pad);
        for (0..14) |_| {
            try t.write(mix);
            try expected.appendSlice(alloc, mix);
        }
        try t.write("界\x1b[3CλA\u{301}𝄞\r\n");
        try expected.appendSlice(alloc, "界   λA\u{301}𝄞");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(expected.items, copy);
}

test "copy packs accents at the UTF-8 length boundaries without truncating longer clusters" {
    var t: Terminal = undefined;
    try t.initConfigured(136, 6, &divided);
    defer t.deinit();
    const marked = "a\u{301}ӿ\u{301}क\u{93c}界\u{302}𝄞\u{301}ω\u{301}\u{308}";
    const groups: [18][marked.len]u8 = @splat(marked.*);
    const text = std.mem.asBytes(&groups) ++ "!";
    try t.write(prompt_mark ++ "marks" ++ execute ++ text ++ done ++ prompt_mark);
    try t.frameForCopy();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(text, copy);
}

test "copy resolves dense, sparse and hidden accents across pages and partial commands" {
    var t: Terminal = undefined;
    try t.initConfigured(128, 9, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "marks" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    // Cross two page boundaries with sparse text; only the last, partially
    // populated page has dense clusters. This bounds the number of mark
    // insertions (Ghostty verifies the entire page on each in debug).
    const rows = t.term.screens.active.pages.pages.first.?.capacity().rows;
    for (1..@as(usize, rows) * 2) |y| {
        const prefix = if (y == rows) @as([]const u8, "F\u{301}\r\n") else "x\r\n";
        try t.write(prefix);
        try expected.appendSlice(alloc, prefix[0 .. prefix.len - 2]);
        try expected.append(alloc, '\n');
    }
    for (0..4) |y| {
        if (y != 0) try expected.append(alloc, '\n');
        const text: []const u8 = if (y % 2 == 0) "a\u{301}b\u{302}c\u{308}\u{327}" else "δ\u{308}ε\u{300}ο\u{302}";
        for (0..18) |_| {
            try t.write(text);
            try expected.appendSlice(alloc, text);
        }
        try t.write("\x1b[8me\u{301}界\u{302}\x1b[0mZ\r\n");
        try expected.appendSlice(alloc, "   Z");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark ++ "other" ++ execute ++ "a\u{308}b\u{301}" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const marks = (try t.copyOutput(t.lines.items[6])).?;
    defer alloc.free(marks);
    try std.testing.expectEqualStrings(expected.items, marks);
    const other = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(other);
    try std.testing.expectEqualStrings("a\u{308}b\u{301}", other);
}

test "dense accent batches preserve every base, stack and length transition" {
    var t: Terminal = undefined;
    try t.initConfigured(56, 14, &divided);
    defer t.deinit();
    const run = "a\u{300}b\u{301}c\u{302}d\u{303}e\u{304}f\u{305}g\u{306}h\u{307}";
    try t.write(prompt_mark ++ "accents" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..8) |lane| {
        const split = lane * 3;
        const mid: []const u8 = if (lane % 2 == 0) "i\u{20d0}" else "i\u{300}\u{301}";
        if (lane != 0) {
            try t.write("\r\n");
            try expected.append(alloc, '\n');
        }
        for ([_][]const u8{ run, run[0..split], mid, run[split..], run, "!" }) |part| {
            try t.write(part);
            try expected.appendSlice(alloc, part);
        }
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
    var drag = @import("selection.zig").start(t.lines.items[10], 24);
    drag.extend(t.lines.items, 3, 1);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items[3 .. expected.items.len - 1], selected);
}

test "indexed accent batches stop before concealed stacks in every lane" {
    var t: Terminal = undefined;
    try t.initConfigured(48, 14, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "accented" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    const accents: [24][3]u8 = @splat("a\u{301}".*);
    const marks = std.mem.asBytes(&accents);
    for (0..8) |lane| {
        if (lane != 0) {
            try t.write("\r\n");
            try expected.append(alloc, '\n');
        }
        const split = 3 * (8 + lane);
        try t.write(marks[0..split]);
        try t.write("\x1b[8mZ\u{302}\u{327}界\u{301}\x1b[0m");
        try t.write(marks[split..]);
        try t.write("\x1b[8mY\u{301}\x1b[0m");
        try expected.appendSlice(alloc, marks[0..split]);
        try expected.appendSlice(alloc, "   ");
        try expected.appendSlice(alloc, marks[split..]);
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, 10, 47);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items, selected);
}

test "indexed short accents stop at erased fills, wide letters and multiscalar clusters" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "clusters" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..4) |row| {
        if (row != 0) try expected.append(alloc, '\n');
        for (0..20) |_| {
            try t.write("A\u{301}bc\u{308}");
            try expected.appendSlice(alloc, "A\u{301}bc\u{308}");
        }
        const tail = "B\u{327}\u{301}界\u{302}क\u{93c}e\u{301}!";
        try t.write("\x1b[44m\x1b[2X\x1b[2C\x1b[0m" ++ tail ++ "\r\n");
        try expected.appendSlice(alloc, "  " ++ tail);
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
    var drag = @import("selection.zig").start(t.lines.items[6], 95);
    drag.extend(t.lines.items, 3, 0);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items, selected);
}

test "sparse accents and long stacks share a byte-exact drag and block copy across wraps" {
    var t: Terminal = undefined;
    try t.initConfigured(48, 10, &divided);
    defer t.deinit();
    const stack = "a\u{301}\u{308}\u{327}\u{300}\u{30a}\u{308}";
    const groups: [38][stack.len]u8 = @splat(stack.*);
    const text = "cafe\u{301} log entry " ++ std.mem.asBytes(&groups) ++ " |\u{301} END";
    try t.write(prompt_mark ++ "marks" ++ execute ++ text ++ done ++ prompt_mark);
    try t.frameForCopy();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(text, copy);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, 4, 47);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(text, selected);
}

test "clipboard compacts every one- and two-byte pattern across visible and concealed styles" {
    var t: Terminal = undefined;
    try t.initConfigured(48, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..256) |mask| {
        if (mask != 0) try expected.append(alloc, '\n');
        try t.write("Ωaβbγcδd");
        try expected.appendSlice(alloc, "Ωaβbγcδd");
        for (0..8) |i| {
            try t.write(if (i % 2 == 0) "\x1b[31m" else "\x1b[32m");
            const part: []const u8 = if (mask & (@as(usize, 1) << @intCast(i)) == 0) "!" else "ӿ";
            try t.write(part);
            try expected.appendSlice(alloc, part);
        }
        try t.write("Ж\x1b[8mλX\x1b[0ma\u{301}界!\r\n");
        try expected.appendSlice(alloc, "Ж  a\u{301}界!");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(expected.items, copy);
}

test "dense OSC 8 preserves styled labels and selection without retaining destinations" {
    var t: Terminal = undefined;
    try t.initConfigured(72, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "links" ++ execute);
    const open = "\x1b]8;;https://example.org/path\x1b\\";
    const close = "\x1b]8;;\x07";
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..256) |y| {
        if (y != 0) try expected.append(alloc, '\n');
        for (0..18) |_| {
            try t.write(open ++ "\x1b[31me\u{301}\x1b[0m" ++ close ++ ".");
            try expected.appendSlice(alloc, "e\u{301}.");
        }
        try t.write("\r\n");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frame();
    try t.write(open ++ close);
    try expect(!t.invalidated());
    const line = t.lines.items[3];
    try expect(t.paint(line, 0).fg != t.paint(line, 1).fg);
    const copy = (try t.copyOutput(line)).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(expected.items, copy);
    var s = @import("selection.zig").start(line, 0);
    s.extend(t.lines.items, 3, 3);
    const selected = (try s.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("e\u{301}.e\u{301}.", selected);
}

test "mixed copies expand masked wide pairs at every lane and trim only deferred gaps" {
    var t: Terminal = undefined;
    try t.initConfigured(48, 14, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "grid" ++ execute);
    const prefix = "│λab😀│";
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..8) |j| {
        const pad = "........"[0..j];
        if (j != 0) try expected.append(alloc, '\n');
        try t.write(prefix);
        try t.write(pad);
        try t.write("\x1b[8m界\x1b[0m\x1b[2C中\x1b[1Cπ\x1b[8m隠れた文字\x1b[0m\r\n");
        try expected.appendSlice(alloc, prefix);
        try expected.appendSlice(alloc, pad);
        try expected.appendSlice(alloc, "    中 π");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(expected.items, copy);
    var s = @import("selection.zig").start(t.lines.items[3], 0);
    s.extend(t.lines.items, 10, 47);
    const selected = (try s.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(copy, selected);
}

test "masked runs spanning groups preserve every wide advance and hide the trailing suffix" {
    var t: Terminal = undefined;
    try t.initConfigured(176, 16, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "masked" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..8) |i| {
        const pad = "......."[0..i];
        if (i != 0) try expected.append(alloc, '\n');
        try t.write(pad);
        try expected.appendSlice(alloc, pad);
        for (0..10) |_| {
            try t.write("界A\x1b[8mab中λ🙂cd\x1b[0mπ");
            try expected.appendSlice(alloc, "界A         π");
        }
        try t.write("e\u{301}\x1b[8msecret界π\x1b[0m\r\n");
        try expected.appendSlice(alloc, "e\u{301}");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings(expected.items, copy);
    var drag = @import("selection.zig").start(t.lines.items[10], 175);
    drag.extend(t.lines.items, 3, 0);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items, selected);
}

test "irregular clipboard runs preserve internal gaps without leaking masked suffixes" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 12, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "out" ++ execute ++
        "Ω\x1b[1Cβ\x1b[8mx\x1b[0mλ\x1b[1Cδ\x1b[8m12345678901234567\x1b[0mZ\r\n" ++
        "Ω\x1b[8m12345678901234567\x1b[0m\r\n" ++
        "\x1b[1\"qπ\x1b[0\"qδ\x1b[8m界\x1b[0m\x1b[42m\x1b[2X\x1b[2C\x1b[0mA\u{301}界\x1b[8mX\u{300}\x1b[0m!" ++ done ++ prompt_mark);
    try t.frame();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings("Ω β λ δ                 Z\nΩ\nπδ    A\u{301}界 !", copy);
    var s = @import("selection.zig").start(t.lines.items[3], 0);
    s.extend(t.lines.items, 3, 19);
    const clipped = (try s.text(&t)).?;
    defer alloc.free(clipped);
    try std.testing.expectEqualStrings("Ω β λ δ", clipped);
}

test "visible Unicode style changes cannot cross hidden narrow or wide cells" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 9, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd" ++ execute ++
        "α\x1b[31mβ\x1b[32mγδεζ\x1b[8mθι\x1b[28mκλμνξοπρ\r\n" ++
        "界\x1b[33m中\x1b[8m秘密\x1b[0m東京世界\r\n" ++
        "😀\x1b[36m😄\x1b[8m😁\x1b[0m😂😅😆" ++ done ++ prompt_mark);
    try t.frame();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("αβγδεζ  κλμνξοπρ\n界中    東京世界\n😀😄  😂😅😆", text);
}

test "erase colors and wide tails cannot create or hide trailing clipboard text" {
    var t: Terminal = undefined;
    try t.initConfigured(40, 14, &divided);
    defer t.deinit();
    const digits = "01234567";
    try t.write(prompt_mark ++ "fills" ++ execute);
    for (0..8) |i| {
        try t.write(digits[0..i]);
        try t.write("a\u{301}界\x1b[44m\x1b[10X\x1b[10C\x1b[48;2;9;4;8m\x1b[K\x1b[0m\r\n");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frame();
    const result = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(result);
    var rows = std.mem.splitScalar(u8, result, '\n');
    for (0..8) |i| {
        const row = rows.next().?;
        try std.testing.expectEqualStrings(digits[0..i], row[0..i]);
        try std.testing.expectEqualStrings("a\u{301}界", row[i..]);
    }
    try expect(rows.next() == null);
}

test "mixed copies ignore RGB and palette storage at every lane before a marked suffix" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 16, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "colors" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..8) |n| {
        const pad = "abcdefgh"[0..n];
        if (n != 0) try expected.append(alloc, '\n');
        try t.write(pad);
        try expected.appendSlice(alloc, pad);
        for (0..4) |_| {
            try t.write("λ界\x1b[48;2;255;255;255m\x1b[X\x1b[C\x1b[0m│\x1b[48;5;97m\x1b[2X\x1b[2C\x1b[0m中a");
            try expected.appendSlice(alloc, "λ界 │  中a");
        }
        try t.write("z\u{301}\r\n");
        try expected.appendSlice(alloc, "z\u{301}");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    var drag = @import("selection.zig").start(t.lines.items[10], 95);
    drag.extend(t.lines.items, 3, 0);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items, selected);
}

test "mixed clipboard groups preserve erased and concealed columns without consuming the following accent" {
    var t: Terminal = undefined;
    try t.initConfigured(104, 14, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "columns" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    for (0..8) |n| {
        const pad = "abcdefgh"[0..n];
        if (n != 0) try expected.append(alloc, '\n');
        try t.write(pad);
        try expected.appendSlice(alloc, pad);
        try t.write("│λ中\x1b[8mab界cd\x1b[0mΩ\x1b[48;2;7;255;223m\x1b[7X\x1b[7C\x1b[0m0123456789abcdef" ++
            "\x1b[8m界\x1b[0me\u{301}z\x1b[8m12345678\x1b[0m\r\n");
        try expected.appendSlice(alloc, "│λ中      Ω       0123456789abcdef  e\u{301}z");
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    var drag = @import("selection.zig").start(t.lines.items[3], 0);
    drag.extend(t.lines.items, 10, 103);
    const selected = (try drag.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(expected.items, selected);
}

test "copy stops on every concealed lane and high style IDs cannot alias visible ones" {
    var t: Terminal = undefined;
    try t.initConfigured(128, 16, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "log" ++ execute);
    const digits = "0123456789abcdef";
    for (0..8) |lane| {
        try t.write(digits[0 .. 8 + lane]);
        try t.write("\x1b[8;31mX\x1b[0;32mY\x1b[8;34mZ\x1b[0m!\r\n");
    }
    try t.write("éπ界A中😀Ωabc\x1b[8mhidden\x1b[0mZ" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    for (0..8) |lane| {
        const row = it.next().?;
        try std.testing.expectEqualStrings(digits[0 .. 8 + lane], row[0 .. 8 + lane]);
        try std.testing.expectEqualStrings(" Y !", row[8 + lane ..]);
    }
    try std.testing.expectEqualStrings("éπ界A中😀Ωabc      Z", it.rest());

    try t.write("palette" ++ execute);
    var buf: [32]u8 = undefined;
    for (0..80) |i| try t.write(try std.fmt.bufPrint(&buf, "\x1b[38;5;{d}mA", .{i}));
    try t.write("\x1b[8msecret\x1b[0m!" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const palette_copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(palette_copy);
    try std.testing.expectEqualStrings(&@as([80]u8, @splat('A')), palette_copy[0..80]);
    try std.testing.expectEqualStrings("      !", palette_copy[80..]);
}

test "recolored templates check the full concealment mask even across folded style IDs" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 12, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "colors" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    var buf: [32]u8 = undefined;
    for (0..7) |y| {
        if (y != 0) {
            try t.write("\r\n");
            try expected.append(alloc, '\n');
        }
        for (0..84) |x| {
            const hidden = x == 1 or x == 75 or (x == 65 and y == 4);
            const cp: u8 = if (x == 1) @as(u8, @intCast('A' + y)) else 'x';
            try t.write(try std.fmt.bufPrint(&buf, "\x1b[0;{d};38;5;{d}m{c}", .{ @as(u8, if (hidden) 8 else 28), x + y, cp }));
            try expected.append(alloc, if (hidden) ' ' else cp);
        }
    }
    try t.write("\x1b[0m" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
}

test "a palette larger than 256 styles conceals only its own clipboard cells" {
    var t: Terminal = undefined;
    try t.initConfigured(384, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "palette" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    var buf: [48]u8 = undefined;
    for (0..320) |i| {
        const hide = i % 65 == 0 or i == 255 or i == 318;
        try t.write(try std.fmt.bufPrint(&buf, "\x1b[0;{d};38;2;{d};{d};99mA", .{ @as(u8, if (hide) 8 else 28), i / 256, i % 256 }));
        try expected.append(alloc, if (hide) ' ' else 'A');
    }
    try t.write("\x1b[0m!" ++ done ++ prompt_mark);
    try expected.append(alloc, '!');
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(expected.items, text);
    var s = @import("selection.zig").start(t.lines.items[3], 320);
    s.extend(t.lines.items, 3, 252);
    const part = (try s.text(&t)).?;
    defer alloc.free(part);
    try std.testing.expectEqualStrings(expected.items[252..], part);
}

test "visible colors around a high interval of concealed styles survive whole and partial copies" {
    var t: Terminal = undefined;
    try t.initConfigured(192, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "shades" ++ execute);
    var text: [162]u8 = @splat('x');
    var buf: [48]u8 = undefined;
    for (&text, 0..) |*byte, i| {
        const hidden = i == 65 or i == 71 or i == 88;
        if (hidden) byte.* = ' ';
        try t.write(try std.fmt.bufPrint(&buf, "\x1b[{d};38;2;0;{d};2mx", .{ @as(u8, if (hidden) 8 else 28), i }));
    }
    try t.write("\x1b[0m" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const full = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(full);
    try std.testing.expectEqualStrings(&text, full);
    var drag = @import("selection.zig").start(t.lines.items[3], 157);
    drag.extend(t.lines.items, 3, 1);
    const part = (try drag.text(&t)).?;
    defer alloc.free(part);
    try std.testing.expectEqualStrings(text[1..158], part);
}

test "concealed palette intervals span full batches without exposing clipped suffixes" {
    var t: Terminal = undefined;
    try t.initConfigured(128, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "bands" ++ execute ++ "0123456789abcde");
    var buf: [40]u8 = undefined;
    for (0..80) |i| try t.write(try std.fmt.bufPrint(&buf, "\x1b[8;38;2;1;2;{d}mX", .{i}));
    try t.write("\x1b[0;32mZ  \x1b[8;38;2;1;2;23mabcdef\x1b[0m" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const line = t.lines.items[3];
    const copy = (try t.copyOutput(line)).?;
    defer alloc.free(copy);
    const expected = "0123456789abcde" ++ @as([80]u8, @splat(' ')) ++ "Z  ";
    try std.testing.expectEqualStrings(expected, copy);
    for ([_]u16{ 15, 16, 31, 32, 47, 63, 79, 94, 95, 96, 97, 99 }) |col| {
        var s = @import("selection.zig").start(line, 3);
        s.extend(t.lines.items, 3, col);
        const selected = (try s.text(&t)).?;
        defer alloc.free(selected);
        try std.testing.expectEqualStrings(expected[3..if (col < 95) 15 else @min(col + 1, expected.len)], selected);
    }
}

test "two folded concealed styles remain hidden on both sides of a dense palette" {
    var t: Terminal = undefined;
    try t.initConfigured(160, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "color" ++ execute ++ "abc\x1b[8;31mhidden\x1b[0m");
    var buf: [32]u8 = undefined;
    for (0..63) |n| try t.write(try std.fmt.bufPrint(&buf, "\x1b[38;5;{d}mX", .{n}));
    try t.write("\x1b[0;8;34msecret\x1b[0mend" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    const visible: [63]u8 = @splat('X');
    try std.testing.expectEqualStrings("abc      " ++ &visible ++ "      end", copied);
}

test "UTF-8 final vectors cannot duplicate text or cross concealed and drag boundaries" {
    var t: Terminal = undefined;
    try t.initConfigured(96, 16, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "tails" ++ execute);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    const narrow = "αβγδεζηθικλμνξο";
    const wide = "天地玄黄宇宙洪";
    const icons = "😀😂😁😅😆😄😃";
    for (0..8) |i| {
        const prefix = narrow[0 .. (8 + i) * 2];
        const middle = wide[0 .. (4 + i % 4) * 3];
        const suffix = icons[0 .. (4 + i % 4) * 4];
        if (i != 0) try expected.append(alloc, '\n');
        try t.write(prefix);
        try t.write("\x1b[8mωψ\x1b[0m");
        try t.write(middle);
        try t.write("\x1b[8m中\x1b[0m");
        try t.write(suffix);
        try t.write("\r\n");
        for ([_][]const u8{ prefix, "  ", middle, "  ", suffix }) |text| try expected.appendSlice(alloc, text);
    }
    try t.write("\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    for (0..8) |i| {
        var drag = @import("selection.zig").start(t.lines.items[10], @intCast(7 + i));
        drag.extend(t.lines.items, 10, 0);
        const selected = (try drag.text(&t)).?;
        defer alloc.free(selected);
        try std.testing.expectEqualStrings(narrow[0 .. (8 + i) * 2], selected);
    }
}

test "copy changes visibility proof across pages and packs mixed supplementary prefixes" {
    var t: Terminal = undefined;
    try t.initConfigured(72, 10, &divided);
    defer t.deinit();
    const styled = "\x1b[31m𝄞𝄞\x1b[32m𝄞𝄞𝄞𝄞𝄞𝄞λμν字😀😀😀😀\x1b[0mA";
    const plain = "𝄞𝄞𝄞𝄞𝄞𝄞𝄞𝄞λμν字😀😀😀😀A";
    const rows = t.term.screens.active.pages.pages.first.?.capacity().rows + 3;
    try t.write(prompt_mark ++ "cmd" ++ execute);
    for (0..rows) |_| try t.write(styled ++ "\r\n");
    try t.write("\x1b[31mabc\x1b[8mhidden\x1b[0m😀😀😀\x1b[8m😀\x1b[0mend" ++ done ++ prompt_mark);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    var it = std.mem.splitScalar(u8, text, '\n');
    for (0..rows) |_| try std.testing.expectEqualStrings(plain, it.next().?);
    try std.testing.expectEqualStrings("abc      😀😀😀  end", it.rest());
}

test "wide clipboard batches preserve every clipped length before a concealed pair and emoji" {
    var t: Terminal = undefined;
    try t.initConfigured(84, 18, &divided);
    defer t.deinit();
    const chars = "東京都京都府大阪府神奈川県横浜市新宿区";
    const icons = "😀😂😁😅😆😄😃😀😂😁😅😆😄😃😀😂";
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try t.write(prompt_mark ++ "run" ++ execute);
    for (8..17) |n| {
        const left = chars[0 .. 3 * n];
        const right = icons[0 .. 4 * n];
        if (n != 8) {
            try t.write("\r\n");
            try expected.append(alloc, '\n');
        }
        try t.write(left);
        try t.write("\x1b[8m界\x1b[0m");
        try t.write(right);
        try expected.appendSlice(alloc, left);
        try expected.appendSlice(alloc, "  ");
        try expected.appendSlice(alloc, right);
    }
    try t.write(done ++ prompt_mark);
    try t.frameForCopy();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(expected.items, copied);
    for (8..17) |n| {
        var drag = @import("selection.zig").start(t.lines.items[11], @intCast(n * 2 - 1));
        drag.extend(t.lines.items, 11, 1);
        const selected = (try drag.text(&t)).?;
        defer alloc.free(selected);
        try std.testing.expectEqualStrings(chars[0 .. 3 * n], selected);
    }
}

test "wide clipboard runs stop at conceal, clusters, supplementary characters and soft spacers" {
    var t: Terminal = undefined;
    try t.initConfigured(25, 12, &divided);
    defer t.deinit();
    const dense = "日本語世界東京香港北京上海広州";
    const mixed = "漢字漢\u{301}字界𠀀東西南北";
    try t.write(prompt_mark ++ "cmd" ++ execute ++ dense ++ "\r\n" ++ mixed ++
        "\r\n東京日\x1b[8m秘密\x1b[0m京都大阪\r\n東西南北\x1b[8m秘密秘密\x1b[0m東京\r\nX\x1b[20CY" ++ done ++ prompt_mark);
    try t.frame();
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings(dense ++ "\n" ++ mixed ++ "\n東京日    京都大阪\n東西南北        東京\nX                    Y", copied);
    var selection = @import("selection.zig").start(t.lines.items[3], 1);
    selection.extend(t.lines.items, t.lines.items.len - 1, 21);
    const selected = (try selection.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(copied, selected);
}

test "cursor on a wide tail crossing a command boundary stays visible until it leaves the glyph" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd界Z\x1b[7G\x1b]133;C\x07");
    try t.frame();
    try expect(t.conventional);
    try equal(5, t.cursor.col);
    const grid = t.lines.items[0];
    try equal(.grid, grid.role);
    try equal('界', t.codepoint(grid, t.cursor.col));
    try equal('Z', t.codepoint(grid, 7));
    try t.write("\x1b[8G");
    try t.frame();
    try expect(!t.conventional);
    try equal(.output, t.lines.items[3].role);
    try equal(7, t.cursor.col);
    try equal(6, t.lines.items[3].first);
}

test "copy preserves a wide tail clipped from its base by an output marker" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd界Z\x1b[7G\x1b]133;C\x07\x1b[9G" ++ done ++ prompt_mark);
    try t.frame();
    const output = t.lines.items[3];
    const text = (try t.copyOutput(output)).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(" Z", text);
    var selection = @import("selection.zig").start(output, 0);
    selection.extend(t.lines.items, 3, 1);
    const selected = (try selection.text(&t)).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings(text, selected);
}

test "a live tail below the cursor survives navigation but not erasure or a screen change" {
    var t: Terminal = undefined;
    try t.initConfigured(128, 256, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "paint" ++ execute ++ "header\x1b[150;1Hlast\x1b[2;1H");
    try t.frame();
    try t.expectLine(151, "last");
    t.scroll(1);
    try t.frameForCopy();
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try expect(std.mem.startsWith(u8, text, "header\n") and std.mem.endsWith(u8, text, "\nlast"));
    try t.write("\x1b[3;1H\x1b[J\x1b[2;1H");
    try t.frameForCopy();
    try equal(4, t.lines.items.len);
    const short = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(short);
    try std.testing.expectEqualStrings("header", short);
    try t.write("\x1b[?1049h\x1b[200;1Htui");
    try t.frame();
    try t.expectLine(199, "tui");
    try t.write("\x1b[?1049l\x1b[4;1Hback\x1b[2;1H");
    try t.resize(96, 32, 9, 18);
    try t.frame();
    try t.expectLine(5, "back");
}

test "a colored bar below a repositioned cursor remains visible" {
    var t: Terminal = undefined;
    try t.initConfigured(16, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "bar" ++ execute ++ "header\r\n\x1b[41m\x1b[K\x1b[0m\x1b[A");
    try t.frame();
    try t.expectLine(3, "header");
    try equal(.output, t.lines.items[4].role);
    try equal(rgba(light_palette[1]), t.paint(t.lines.items[4], 0).bg);
}

test "a command ending at the start of a continuation survives joining the first row" {
    var t: Terminal = undefined;
    try t.initConfigured(8, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "x\x1b]133;C\x07abcde!\r\x1b]133;D;0\x07\r\n" ++ prompt_mark);
    for ([_]u16{ 8, 16, 8 }) |cols| {
        if (cols != t.cols) try t.resize(cols, 8, 8, 16);
        try t.frame();
        try equal(1, t.blocks.len);
        try t.expectLine(2, "x");
        try t.expectLine(3, "abcde");
    }
}

test "partial final lines reflow with their last cell, excluding shell suffixes" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 12, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "print" ++ execute ++ "1234567890\x1b]133;D;7\x07%\r\n" ++ prompt_mark);
    try t.frame();
    try t.expectLine(3, "1234567890");
    try t.resize(5, 12, 8, 16);
    try t.frame();
    try t.expectLine(4, "12345");
    try t.expectLine(5, "67890");
    const copied = (try t.copyOutput(t.lines.items[5])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("1234567890", copied);
}

test "a wide glyph wrapping after C does not add a phantom output row" {
    var t: Terminal = undefined;
    try t.initConfigured(6, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd\x1b]133;C\x07界" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(2, "cmd");
    try t.expectLine(3, "界");
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("界", copied);
}

test "pending wrap at OSC 133 boundaries includes the rightmost cell" {
    var t: Terminal = undefined;
    try t.initConfigured(6, 10, &divided);
    defer t.deinit();
    try t.write("\x1b]133;A\x07shell$\x1b]133;B\x07printf\x1b]133;C\x07abcdef\x1b]133;D;0\x07" ++ prompt_mark);
    try t.frame();
    try t.expectLine(2, "printf");
    try t.expectLine(3, "abcdef");
    const copied = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("abcdef", copied);
}

test "redrawn prompts replace input boundaries without changing the preceding command" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 8, &divided);
    defer t.deinit();
    const page = t.term.screens.active.pages.pages.first.?.capacity().rows;
    try t.write(prompt_mark ++ "first" ++ execute);
    for (0..2 * page) |_| try t.write("deep\r\n");
    try t.write("last" ++ done ++ prompt_mark ++ "old");
    try t.frame();
    const first = t.lines.items[2].id;
    for (0..3) |_| {
        try t.write("\r\x1b[K\x1b]133;A\x07long> \x1b]133;B\x07edit");
        try t.frameForCopy();
        try t.expectLine(0, "long> edit");
        try equal(first, t.lines.items[2].id);
    }
    try t.write("\r\n\x1b]133;C;cmdline_url=not%20the%20edit\x07ok\r\n\x1b]133;D;9;err=failed\x07" ++ prompt_mark);
    try t.frame();
    try t.expectLine(2, "edit");
    try equal(9, t.lines.items[2].header.?.status.?);
    try t.expectLine(3, "ok");
    try equal(first, t.lines.items[5].id);
    try t.expectLine(5, "first");
    const output = (try t.copyOutput(t.lines.items[6])).?;
    defer alloc.free(output);
    try expect(std.mem.endsWith(u8, output, "deep\nlast"));
}

test "secondary and right prompts retain primary input; missing markers recover" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 15, &divided);
    defer t.deinit();
    try t.write("\x1b]133;B\x07orphan" ++ execute ++ "not a block" ++ done);
    try t.frame();
    try expect(t.conventional);
    try t.write(prompt_mark ++ "first\r\n\x1b]133;P;k=s\x07> \x1b]133;I\x07second\x1b]133;P;k=r\x07!\x1b]133;B\x07\x1b]133;C\x07\r\nout");
    try t.frame();
    try t.expectLine(2, "first");
    try t.expectLine(3, "> second!");
    try t.expectLine(4, "out");
    try t.write("\x1b]133;N\x07$ raw" ++ execute ++ "answer" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(2, "$ raw");
    try t.expectLine(3, "answer");
    try t.expectLine(5, "first");
    try t.expectLine(7, "out");
    try expect(t.lines.items[5].header.?.status == null);
}

test "a cursor in the suppressed suffix after C stays visible and can resume projected output" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd\x1b]133;C\x07\r\nout\x1b[1A\x1b[6G");
    try t.frame();
    try expect(t.conventional);
    try t.expectLine(0, "$ cmd");
    try equal(5, t.cursor.col);
    try t.write("\x1b[1B\r");
    try t.frame();
    try expect(!t.conventional);
    try t.expectLine(2, "cmd");
    try t.expectLine(3, "out");
}

test "primary cursor addressing and alternate markers do not corrupt shell history" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 7, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd\x1b]133;C\x07hello\r");
    try t.frame();
    try expect(t.conventional);
    try t.expectLine(0, "$ cmdhello");
    try t.write("\x1b[11G\x1b[?1049h" ++ prompt_mark ++ "fake" ++ execute ++ "other" ++ done);
    try t.frame();
    try expect(t.conventional);
    try expect(try t.copyOutput(t.lines.items[1]) == null);
    try t.write("\x1b[?1049l" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(2, "cmd");
    try t.expectLine(3, "hello");
    try equal(4, t.lines.items.len);
}

test "a tall edit keeps the newest command accessible instead of showing only its divider" {
    var t: Terminal = undefined;
    try t.initConfigured(16, 4, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd" ++ execute ++ "result" ++ done ++ prompt_mark ++ "first\r\nsecond");
    try t.frame();
    try t.expectLine(0, "$ first");
    try t.expectLine(1, "second");
    try t.expectLine(3, "cmd");
    try expect(t.more);
    t.scroll(1);
    try t.frameForCopy();
    try t.expectLine(2, "cmd");
    try t.expectLine(3, "result");
    try expect(!t.more);
    t.scroll(-1);
    try t.resize(16, 6, 9, 16);
    try t.frame();
    try t.expectLine(3, "cmd");
    try t.expectLine(4, "result");
}

test "live follow keeps a cursor above a tall progress display visible" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "progress" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5\r\n6\x1b[5A");
    try t.frame();
    try t.expectLine(1, "1");
    try equal(t.cursor.row, t.lines.items[1].row);
    try expect(t.more);
    try t.write("\x1b[5B");
    try t.frame();
    try t.expectLine(4, "6");
}

test "archived output survives primary reflow on the alternate screen" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 8, &divided);
    defer t.deinit();
    const pages = &t.term.screens.active.pages;
    const baseline = pages.countTrackedPins();
    for (0..24) |_| try t.write(prompt_mark ++ "cmd" ++ execute ++ "123456789012" ++ done);
    try t.write(prompt_mark ++ "alt" ++ execute ++ "\x1b[?1049h");
    try expect(pages.countTrackedPins() < baseline + 2 * 24);
    try t.resize(8, 9, 8, 16);
    try t.write("\x1b[?1049l" ++ done ++ prompt_mark);
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    try t.expectLine(5, "cmd");
    try t.expectLine(6, "12345678");
    try t.expectLine(7, "9012");
    const copied = (try t.copyOutput(t.lines.items[7])).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("123456789012", copied);
    try t.write("\x1bc");
    try equal(baseline, pages.countTrackedPins());
}

test "a long edit and live output remain available after their starting pins are pruned" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 7, &divided);
    defer t.deinit();
    t.term.setScrollbackMaxLines(1);
    const pages = &t.term.screens.active.pages;
    const page_rows = pages.limits.max(.lines);
    try t.write(prompt_mark ++ "old" ++ execute ++ "stale" ++ done ++ prompt_mark);
    for (0..page_rows + 4) |_| try t.write("command\r\n");
    try t.write("tail" ++ execute ++ "value");
    try t.frame();
    try t.expectLine(4, "tail");
    try equal(.command, t.lines.items[4].role);
    try t.expectLine(5, "value");
    try equal(1, t.blocks.len);
    for (0..page_rows) |_| try t.write("\r\nrolling");
    try t.write("\r\nlast");
    try t.frame();
    const copied = (try t.copyOutput(t.lines.items[5])).?;
    defer alloc.free(copied);
    try expect(std.mem.startsWith(u8, copied, "rolling\n"));
    try expect(std.mem.endsWith(u8, copied, "\nlast"));
}

test "a copy-only frame publishes cell hashes and palette changes exactly once" {
    var t: Terminal = undefined;
    try t.init(16, 5);
    defer t.deinit();
    try t.write("\x1b[31mx\r\n\x1b[41m\x1b[K\x1b[0m");
    try t.frame();
    const old_version = t.palette_version;
    const styled = t.lines.items[0].fingerprint;
    const colored_bar = t.lines.items[1].fingerprint;
    try t.write("\x1b]4;1;#ff0000\x07\x1b[2K");
    try t.frameForCopy();
    try t.frameForCopy();
    try equal(old_version, t.palette_version);
    try t.frame();
    try equal(old_version + 1, t.palette_version);
    try equal(styled, t.lines.items[0].fingerprint);
    try expect(t.lines.items[1].fingerprint != colored_bar);
    try expect(t.lines.items[0].dirty and t.lines.items[1].dirty);
    try t.frame();
    try equal(old_version + 1, t.palette_version);
    try expect(!t.lines.items[0].dirty and !t.lines.items[1].dirty);
}

test "C before CRLF survives reflow onto the right margin and a split pending wrap" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "echo\x1b]133;C\x07\r\nresult" ++ done ++ prompt_mark);
    try t.resize(6, 10, 8, 16);
    try t.frame();
    try t.expectLine(2, "echo");
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("result", text);
    try t.write("next\x1b]133;C\x07");
    try t.frame();
    try expect(!t.conventional);
    try t.expectLine(2, "next");
    try t.write("answer");
    try t.frame();
    try t.expectLine(3, "answer");
}

test "alternate no-wrap resize preserves primary output and isolates successive TUI selections" {
    var t: Terminal = undefined;
    try t.initConfigured(24, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "first" ++ execute ++ "abcdefghijklmnop" ++ done ++ prompt_mark ++ "app" ++ execute ++ "\x1b[?1049h\x1b[?7l\x1b[Hone");
    try t.frame();
    const first = t.lines.items[0].id;
    try t.write("\x1b[?1049l\x1b[?1049h\x1b[Htwo");
    try t.frameForCopy();
    try expect(t.lines.items[0].id != first);
    try t.resize(8, 10, 8, 16);
    try t.write("\x1b[Habcdefghij");
    try t.frame();
    try t.expectLine(0, "abcdefgj");
    try t.write("\x1b[?7h\x1b[?1049l" ++ done ++ prompt_mark);
    try t.frame();
    const text = (try t.copyOutput(t.lines.items[6])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("abcdefghijklmnop", text);
}

test "no-wrap resizes clamp archived shared rows like active markers without reviving clipped tails" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 9, &divided);
    defer t.deinit();
    var buf: [96]u8 = undefined;
    for (0..96) |i| {
        try t.write(try std.fmt.bufPrint(&buf, prompt_mark ++ "cmd\x1b]133;C\x07{d:0>2}1234567890\x1b]133;D;0\x07%\r\n", .{i}));
    }
    try t.write(prompt_mark ++ "\x1b[?7l");
    for ([_]u16{ 12, 80, 10, 24 }, [_]u16{ 9, 16, 9, 12 }) |cols, rows| {
        try t.resize(cols, rows, 8, 16);
        const suffix = if (cols == 12 or cols == 80) "12345" else "123";
        for ([_]i32{ std.math.maxInt(i32), -std.math.maxInt(i32) }) |delta| {
            t.scroll(delta);
            try t.frameForCopy();
            const line = t.lines.items[if (delta > 0) t.lines.items.len - 1 else 3];
            const text = (try t.copyOutput(line)).?;
            defer alloc.free(text);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s}{s}", .{ if (delta > 0) "00" else "95", suffix }), text);
        }
        t.scroll(60);
        try t.frame();
        const middle = (try t.copyOutput(t.lines.items[3])).?;
        defer alloc.free(middle);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "75{s}", .{suffix}), middle);
    }
}

test "private column mode cannot resize the grid behind a Wayland window" {
    var t: Terminal = undefined;
    try t.initConfigured(100, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "app" ++ execute ++ "\x1b[?1049h\x1b[?40h\x1b[?3l\x1b[1;100HZ");
    try t.frame();
    try equal(t.cols, t.term.cols);
    try equal('Z', t.codepoint(t.lines.items[0], 99));
    try t.write("\x1b[?1049lback" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(2, "app");
    try t.expectLine(3, "back");
}

test "deep seeks across page eviction and height growth retain the right archived output" {
    var t: Terminal = undefined;
    try t.initConfigured(80, 6, &divided);
    defer t.deinit();
    t.term.setScrollbackMaxLines(1);
    const pages = &t.term.screens.active.pages;
    const page_rows = pages.limits.max(.lines);
    const baseline = pages.countTrackedPins();
    var buf: [80]u8 = undefined;
    const count = page_rows + 23;
    for (0..count) |n| {
        const block = try std.fmt.bufPrint(&buf, prompt_mark ++ "run{d}" ++ execute ++ "output{d}" ++ done, .{ n, n });
        try t.write(block);
    }
    try expect(pages.countTrackedPins() <= baseline + 3 * t.rows);
    try t.resize(80, 10, 8, 16);
    try t.write(prompt_mark ++ "last" ++ execute ++ "fresh" ++ done ++ prompt_mark);
    t.scroll(std.math.maxInt(i32));
    try t.frameForCopy();
    const oldest = (2 * (count + 1) + 1 - pages.total_rows) / 2;
    const text = (try t.copyOutput(t.lines.items[8])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "output{d}", .{oldest}), text);
    try t.resize(12, 10, 8, 16);
    try t.frame();
    try t.expectLine(8, text);
    try t.write("\x1b[3J");
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    try expect(t.blocks.len <= t.rows);
    try t.write("\x1bc");
    try equal(baseline, pages.countTrackedPins());
}

test "hard-line marker ranks follow repeated wraps, empty lines and partial output across pages" {
    var t: Terminal = undefined;
    try t.initConfigured(60, 7, &divided);
    defer t.deinit();
    var buf: [200]u8 = undefined;
    const expected = "1234567界\u{301}ABCDEFGHIJKLMN\r\n\r\nnext";
    const count = 128;
    for (0..count) |n| {
        try t.write(try std.fmt.bufPrint(&buf, prompt_mark ++ "run{d}" ++ execute ++ "{d}:" ++ expected ++ done, .{ n, n }));
    }
    try t.write(prompt_mark);
    try t.frame();
    t.scroll(62);
    try t.frame();
    const keep = t.lines.items[1].block_id;
    try equal(.output, t.lines.items[1].role);
    for ([_]u16{ 10, 12, 8, 64, 11, 60 }) |cols| {
        try t.resize(cols, 7, 9, 17);
        try t.frameForCopy();
        const line = t.lines.items[1];
        try equal(keep, line.block_id);
        const text = (try t.copyOutput(line)).?;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("115:1234567界\u{301}ABCDEFGHIJKLMN\n\nnext", text);
        try t.frame();
    }
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    try t.expectLine(2, "run0");
    try t.expectLine(5, "next");
}

test "a continuation marker between archived and tracked rows keeps its exact output" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 8, &divided);
    defer t.deinit();
    for (0..12) |_| try t.write(prompt_mark ++ "short" ++ execute ++ "0123456789abcdef" ++ done);
    try t.write(prompt_mark ++ "0123456789abcdefghijk\x1b]133;C\x07partial\x1b]133;D;0\x07\r\n");
    for (0..6) |_| try t.write(prompt_mark ++ "x" ++ execute ++ "y" ++ done);
    try t.write(prompt_mark);
    t.scroll(18);
    for ([_]u16{ 9, 15, 20, 40 }) |cols| {
        try t.resize(cols, 8, 8, 16);
        try t.frame();
        var output: ?Line = null;
        for (t.lines.items) |line| if (line.role == .output) {
            output = line;
            break;
        };
        const text = (try t.copyOutput(output.?)).?;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("partial", text);
    }
}

test "archived wide wrap spacers disappear and reappear without hiding the first output glyph" {
    var t: Terminal = undefined;
    try t.initConfigured(6, 8, &divided);
    defer t.deinit();
    for (0..18) |_| try t.write(prompt_mark ++ "cmd\x1b]133;C\x07界" ++ done);
    try t.write(prompt_mark);
    t.scroll(12 * 3);
    for ([_]u16{ 6, 20, 6, 7, 8, 5, 6 }) |cols| {
        try t.resize(cols, 8, 8, 16);
        try t.frame();
        try t.expectLine(2, "cmd");
        const line = t.lines.items[3];
        try equal(.output, line.role);
        const text = (try t.copyOutput(line)).?;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("界", text);
        try equal(.divider, t.lines.items[4].role);
    }
}

test "archived mid-line boundaries keep the full output through wide wraps and shell suffixes" {
    var t: Terminal = undefined;
    try t.initConfigured(43, 9, &divided);
    defer t.deinit();
    var buf: [192]u8 = undefined;
    for (0..90) |n| {
        try t.write(try std.fmt.bufPrint(&buf, prompt_mark ++ "command-界-abcdefghijklmnop\x1b]133;C\x07\r\n{d}:123界45界6789abcdef界GH\x1b]133;D;0\x07%\r\n", .{n}));
    }
    try t.write(prompt_mark);
    for ([_]u16{ 12, 7, 11, 15, 50, 9, 31, 43 }) |cols| {
        try t.resize(cols, 9, 8, 16);
        t.scroll(std.math.maxInt(i32));
        try t.frame();
        const oldest = t.lines.items[7];
        try equal(.output, oldest.role);
        const copied = (try t.copyOutput(oldest)).?;
        defer alloc.free(copied);
        try std.testing.expectEqualStrings("0:123界45界6789abcdef界GH", copied);
        t.scroll(-@as(i32, @intCast(t.offset / 2)));
        try t.frameForCopy();
        for (t.lines.items) |line| {
            if (line.role != .output) continue;
            const text = (try t.copyOutput(line)).?;
            defer alloc.free(text);
            const number = 89 - t.blockIndex(line.block_id).?;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}:123界45界6789abcdef界GH", .{number}), text);
            break;
        } else return error.MissingOutput;
    }
}

test "resizing before D cannot move an unprinted output boundary into the command" {
    var t: Terminal = undefined;
    try t.initConfigured(48, 10, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "print --verbose --project native\x1b[44G\x1b]133;C\x07\r\nanswer");
    for ([_]u16{ 12, 48, 10 }) |cols| {
        try t.resize(cols, 10, 8, 16);
        try t.frameForCopy();
        const text = (try t.copyOutput(t.lines.items[t.lines.items.len - 1])).?;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("answer", text);
    }
    try t.write(done ++ prompt_mark ++ "x\x1b[7G\x1b]133;C\x07");
    try t.resize(20, 10, 8, 16);
    try t.write("\x1b[9Gyes" ++ done ++ prompt_mark);
    try t.frame();
    const shared = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(shared);
    try std.testing.expectEqualStrings("  yes", shared);
}

test "live copy excludes wrapped command suffixes when a continuation joins a partial row" {
    for ([_]usize{ 124, 149, 156, 222, 246, 272 }) |n| {
        var t: Terminal = undefined;
        try t.initConfigured(96, 15, &divided);
        defer t.deinit();
        try t.write(prompt_mark);
        const command: [272]u8 = @splat('x');
        try t.write(command[0..n]);
        try t.write("\x1b[92G\x1b]133;C\x07\r\nresult line only");
        for ([_]u16{ 58, 96, 150, 96 }) |cols| {
            try t.resize(cols, 15, 8, 16);
            try t.frameForCopy();
            const copy = (try t.copyOutput(t.lines.items[t.lines.items.len - 1])).?;
            defer alloc.free(copy);
            try std.testing.expectEqualStrings("result line only", copy);
        }
    }
}

test "an unfinished continuation keeps the gap before future output after widening" {
    var t: Terminal = undefined;
    try t.initConfigured(12, 8, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "abcdefghijklm\x1b[8G\x1b]133;C\x07");
    try t.resize(24, 8, 8, 16);
    try t.write("\x1b[22GOK" ++ done ++ prompt_mark);
    try t.frame();
    const copy = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(copy);
    try std.testing.expectEqualStrings("  OK", copy);
}

test "cursor motion beyond text cannot truncate a reflowed output or its command" {
    for ([_]usize{ 0, 24 }) |newer| {
        var t: Terminal = undefined;
        try t.initConfigured(48, 9, &divided);
        defer t.deinit();
        const value = "0123456789界abcdefghij  ";
        try t.write(prompt_mark ++ "command-long\x1b[43G\x1b]133;C\x07\r\n" ++ value ++ "\x1b[46G\x1b]133;D;0\x07\r\n");
        for (0..newer) |_| try t.write(prompt_mark ++ "x" ++ execute ++ "other" ++ done);
        try t.write(prompt_mark);
        for ([_]u16{ 8, 11, 32, 6, 48 }) |cols| {
            try t.resize(cols, 9, 8, 16);
            t.scroll(std.math.maxInt(i32));
            try t.frame();
            const last = t.lines.items.len - 1;
            const line = t.lines.items[last];
            try equal(.output, line.role);
            const text = (try t.copyOutput(line)).?;
            defer alloc.free(text);
            try std.testing.expectEqualStrings(value, text);
            if (cols >= 32) try t.expectLine(last - 1, "command-long");
        }
    }
}

test "a shared command and output row retains cursor-created gaps across resize" {
    var t: Terminal = undefined;
    try t.initConfigured(36, 9, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "cmd\x1b[10G\x1b]133;C\x07\x1b[14GAB\x1b[29G\x1b]133;D;0\x07\r\n");
    for (0..12) |_| try t.write(prompt_mark ++ "x" ++ execute ++ "y" ++ done);
    try t.write(prompt_mark);
    for ([_]u16{ 6, 8, 36 }) |cols| {
        try t.resize(cols, 9, 8, 16);
        t.scroll(std.math.maxInt(i32));
        try t.frame();
        const text = (try t.copyOutput(t.lines.items[7])).?;
        defer alloc.free(text);
        try std.testing.expectEqualStrings("    AB", text);
    }
}

test "fitting historical rows survive a wrapping suffix and later return to the grid" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 6, &divided);
    defer t.deinit();
    for (0..10) |_| try t.write(prompt_mark ++ "short" ++ execute ++ "kept" ++ done);
    try t.write(prompt_mark ++ "wide" ++ execute ++ "0123456789abcdef" ++ done);
    for (0..5) |_| try t.write(prompt_mark ++ "new" ++ execute ++ "tail" ++ done);
    try t.write(prompt_mark);
    try t.resize(8, 7, 8, 16);
    t.scroll(15);
    try t.frame();
    try t.expectLine(2, "wide");
    const text = (try t.copyOutput(t.lines.items[3])).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("0123456789abcdef", text);
    try t.resize(24, 40, 8, 16);
    t.scroll(std.math.maxInt(i32));
    try t.frame();
    try t.expectLine(38, "kept");
    // ED 2 at a prompt deliberately scrolls it into history; ED 0
    // from home overwrites the rows just pulled back into the grid.
    try t.write("\x1b[H\x1b[J" ++ prompt_mark ++ "fresh" ++ execute ++ "only" ++ done ++ prompt_mark);
    try t.frame();
    try t.expectLine(3, "only");
    try equal(4, t.lines.items.len);
}

test "zero padding ignores erased cells but not a colored right margin" {
    var t: Terminal = undefined;
    try t.init(97, 4);
    defer t.deinit();
    try t.write("\x1b[31me\u{301}\x1b[0m\x1b[97GX\x1b[97G\x1b[X\r\n\x1b[31me\u{301}\x1b[0m\r\nX\r\x1b[X");
    try t.frame();
    try equal(t.lines.items[0].fingerprint, t.lines.items[1].fingerprint);
    try equal(t.lines.items[3].fingerprint, t.lines.items[2].fingerprint);
    try t.write("\x1b[1;97H\x1b[41m\x1b[X");
    try t.frame();
    try expect(t.lines.items[0].dirty);
    try expect(t.lines.items[0].fingerprint != t.lines.items[1].fingerprint);
    try equal(rgba(light_palette[1]), t.paint(t.lines.items[0], 96).bg);
}

test "reused projections clear damage without hiding a later write or scroll" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 6, &divided);
    defer t.deinit();
    try t.write(prompt_mark ++ "seq" ++ execute ++ "1\r\n2\r\n3\r\n4\r\n5");
    try t.frame();
    try t.frameForCopy();
    try t.frame();
    for (t.lines.items) |line| {
        try expect(!line.dirty);
        try expect(line.id != 0 and line.id != std.math.maxInt(u64));
    }
    try t.write("\r6");
    try t.frameForCopy();
    try t.frame();
    try t.expectLine(4, "6");
    try expect(t.lines.items[4].dirty);
    t.scroll(-100);
    try t.frame();
    try t.expectLine(2, "seq");
    try expect(t.lines.items[2].dirty);
}
