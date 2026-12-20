const std = @import("std");
const vt = @import("vt");
const c = @import("c");
const Session = @import("session.zig");
const Terminal = @import("terminal.zig");
const Selection = @import("selection.zig");
const Font = @import("font.zig");
const Gpu = @import("gpu.zig");
const Atlas = @import("atlas.zig");
const Shapes = @import("shapes.zig");
const Settings = @import("config.zig").Settings;
const Render = @This();
const alloc = std.heap.c_allocator;

const Chrome = Terminal.Chrome;
const selected = 0xff000000 | @as(u32, @byteSwap(defaults.selection_background));

pub const Extent = struct {
    width: u32,
    height: u32,
    scale: u32,

    fn px(self: Extent, logical: u32) u16 {
        return @intCast((logical * self.scale + 60) / 120);
    }
};

const defaults: Settings = .{};
const gutter = 8;

// Keep only values consumed by the renderer, never borrowed config strings.
const Options = struct {
    font_size: u16,
    padding_x: u16,
    padding_y: u16,
    show_duration: bool,
    opacity: f32,

    fn from(settings: *const Settings) Options {
        return .{
            .font_size = settings.font_size,
            .padding_x = settings.window_padding_x,
            .padding_y = settings.window_padding_y,
            .show_duration = settings.show_command_duration,
            .opacity = settings.background_opacity,
        };
    }

    fn measure(self: Options, font: *Font, extent: Extent) !struct { grid: Grid, metrics: Font.Metrics, small: Font.Metrics, px: u16, small_px: u16 } {
        // Check the largest logical inset before px() multiplies or narrows.
        // Even the minimum grid can extend beyond a clipped surface.
        const largest: u32 = @max(self.padding_x + gutter, self.padding_y, self.font_size);
        if (extent.scale == 0 or extent.scale > (std.math.maxInt(u16) * 120 + 59) / largest)
            return error.InvalidWaylandScale;
        // Keep high-DPI output changes within one atlas page. Scale labels
        // to three quarters of the em before rounding to physical pixels.
        const em = @min(@as(u32, self.font_size) * extent.scale, Font.max_bitmap_size * 120);
        const px: u16 = @intCast(@max(1, (em + 60) / 120));
        const small_px: u16 = @intCast(@max(1, (em + 80) / 160));
        const metrics = try font.metrics(px);
        return .{
            .grid = try .init(extent, metrics, self),
            .metrics = metrics,
            .small = try font.metrics(small_px),
            .px = px,
            .small_px = small_px,
        };
    }
};

pub const Grid = struct {
    left: u16 = defaults.window_padding_x + gutter,
    top: u16 = defaults.window_padding_y,
    cw: u16 = 10,
    ch: u16 = 20,

    fn init(extent: Extent, metrics: Font.Metrics, options: Options) !Grid {
        const left = extent.px(options.padding_x + gutter);
        // A tiny surface still owns a two-column PTY. The last pixel of
        // a rule can be a quad origin even when that pixel is offscreen.
        const range = @as(u32, std.math.maxInt(i16)) + 1;
        if (@as(u32, left) + 2 * @as(u32, metrics.cw) > range or metrics.ch > range)
            return error.InvalidWaylandScale;
        return .{ .left = left, .top = extent.px(options.padding_y), .cw = metrics.cw, .ch = metrics.ch };
    }

    fn dimensions(self: Grid, extent: Extent, options: Options) !struct { u16, u16 } {
        if (extent.width > std.math.maxInt(i16)) return error.WindowTooWide;
        const width = extent.width -| self.left -| extent.px(options.padding_x);
        const height = extent.height -| 2 * @as(u32, self.top);
        const rows = std.math.cast(u16, @max(4, height / self.ch)) orelse return error.WindowTooTall;
        return .{ @intCast(@max(2, width / self.cw)), rows };
    }
};

pub fn validateSettings(font: *Font, extent: Extent, settings: *const Settings) !void {
    const options = Options.from(settings);
    const layout = try options.measure(font, extent);
    _ = try layout.grid.dimensions(extent, options);
}

test "a clipped minimum grid cannot overflow signed quad coordinates" {
    const extent: Extent = .{ .width = 1, .height = 1, .scale = 120 };
    const max_width = (32768 - (Grid{}).left) / 2;
    const fit = try Grid.init(extent, .{ .cw = max_width, .ch = 10, .baseline = 8 }, .from(&defaults));
    try std.testing.expectEqual(32767, fit.left + 2 * fit.cw - 1);
    try std.testing.expectError(error.InvalidWaylandScale, Grid.init(extent, .{ .cw = max_width + 1, .ch = 10, .baseline = 8 }, .from(&defaults)));
    _ = try Grid.init(extent, .{ .cw = 8, .ch = 32768, .baseline = 24000 }, .from(&defaults));
    try std.testing.expectError(error.InvalidWaylandScale, Grid.init(extent, .{ .cw = 8, .ch = 32769, .baseline = 24000 }, .from(&defaults)));
}

test "settings preflight scales both margins, caps high-DPI fonts and rejects invalid coordinates" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const settings: Settings = .{ .font_size = 20, .window_padding_x = 9, .window_padding_y = 5 };
    const options = Options.from(&settings);
    var extent: Extent = .{ .width = 640, .height = 480, .scale = 150 };
    const layout = try options.measure(&font, extent);
    try std.testing.expectEqual(try font.metrics(25), layout.metrics);
    try std.testing.expectEqual(try font.metrics(19), layout.small);
    const grid = layout.grid;
    try std.testing.expectEqual(21, grid.left);
    try std.testing.expectEqual(6, grid.top);
    extent.width = 21 + 4 * @as(u32, grid.cw) + 11;
    extent.height = 12 + 6 * @as(u32, grid.ch);
    const cols, const rows = try grid.dimensions(extent, options);
    try std.testing.expectEqual(4, cols);
    try std.testing.expectEqual(6, rows);
    extent.width = 32768;
    try std.testing.expectError(error.WindowTooWide, validateSettings(&font, extent, &settings));
    extent = .{ .width = 1, .height = 1, .scale = 360 };
    const large = try Options.from(&.{ .font_size = 96, .window_padding_x = 0, .window_padding_y = 0 }).measure(&font, extent);
    try std.testing.expectEqual(24, large.grid.left);
    try std.testing.expectEqual(0, large.grid.top);
    try std.testing.expectEqual(try font.metrics(Font.max_bitmap_size), large.metrics);
    extent.scale = 15000;
    try std.testing.expectError(error.InvalidWaylandScale, validateSettings(&font, extent, &.{ .window_padding_x = 256 }));
    extent.scale = std.math.maxInt(u32);
    try std.testing.expectError(error.InvalidWaylandScale, validateSettings(&font, extent, &settings));
}

/// Shared with the input thread under the grid lock.
pub const Overlay = struct {
    grid: Grid = .{},
    selection: ?Selection = null,
    preedit: std.ArrayList(u8) = .empty,
    preedit_cursor: [2]i32 = .{ 0, 0 },
    preedit_version: u64 = 0,
    focused: bool = true,
};

pub const Shared = struct {
    gpu: Gpu = undefined,
    font: Font = undefined,
    atlas: Atlas = .{},

    /// Replace the font's CPU atlas only between frames. The GPU still
    /// knows the old row versions and must invalidate reused texels.
    pub fn resetAtlas(self: *Shared) void {
        const generation = self.atlas.serial + 1;
        self.atlas.deinit();
        self.atlas = .{ .serial = generation, .last_recycle = generation };
    }

    pub fn deinit(self: *Shared) void {
        self.gpu.deinit();
        self.font.deinit();
        self.atlas.deinit();
    }
};

const Cursor = @FieldType(Terminal, "cursor");
const Role = @FieldType(Terminal.Line, "role");
const Decoration = struct {
    cursor: ?Cursor = null,
    selection: Selection.Span = .{},
    title: ?@FieldType(Terminal, "phase") = null,
    marker: bool = false,
    separator: bool = false,
    duration: ?i64 = null,
    status: ?i32 = null,
    running: bool = false,
    footer: bool = false,
    following: bool = false,
    navigation: enum { none, older, newer } = .none,
    preedit_version: u64 = 0,
    width: u16 = 0,
};

// Selection follows terminal identities. Geometry instead follows the ink:
// scrolling regions, full-screen redraws and reflow can move the same text
// between unrelated pins. Never include row Y in this key.
const Ink = struct {
    fingerprint: u64,
    role: Role,
    decoration: Decoration,

    fn bucket(self: Ink, mask: usize) usize {
        // A running timer may already be too wide to display. Keep
        // its placement discoverable across ticks, even after a scroll.
        const time: u64 = if (self.decoration.running) 0 else @bitCast(self.decoration.duration orelse 0);
        const key = self.fingerprint ^ (time *% 0x9e3779b97f4a7c15) ^ (@as(u64, @backingInt(self.role)) * 31);
        return @as(usize, @truncate(key)) & mask;
    }
};

const vacant = std.math.maxInt(u32);
// The GPU assigns a distinct damage slot to each occurrence. Several slots
// can refer to the same immutable CPU geometry, including after rows move.
const Slot = struct {
    next: u32 = vacant,
    used: u64 = 0,
};
const Content = struct {
    // Intrusive capture-only links: different ink sharing a hash bucket,
    // and previous placements of exactly this ink, respectively.
    next: u32 = vacant,
    head: u32 = vacant,
    version: u64 = 0,
    used: u64 = 0,
    ink: Ink = undefined,
    preedit_offset: i32 = 0,
    ticking: bool = false,
    missing: bool = false,
    residency: Atlas.Use = .{},
    quads: std.ArrayList(Gpu.Quad) = .empty,
};

// Keep only visible glyph input and sparse paint ranges after releasing
// the PTY lock. A cell can contribute many scalars or none; backgrounds,
// selection and strokes always use the original terminal coordinates.
const Snapshot = struct {
    // One run never crosses a page. Its byte offsets fit u32 and every
    // scalar, including out-of-line marks, occupies at least four bytes.
    const Run = packed struct(u64) { fg: u32, end: u30, style: u2 };
    // An arena cannot reclaim intervening allocations on a grow. Once a
    // run list fills at high density, reserve for the remaining columns
    // together. Sparse overlays retain normal geometric growth.
    fn appendRun(comptime T: type, list: *std.ArrayList(T), arena: std.mem.Allocator, value: T, col: usize, width: usize) !void {
        const len = list.items.len;
        if (len == list.capacity) {
            const count = if (len != 0 and col <= 2 * len) @min(width - col, 8 * len) else 1;
            try list.ensureUnusedCapacity(arena, count);
        }
        list.appendAssumeCapacity(value);
    }

    const Band = struct {
        first: u16,
        end: u16,
        bg: u32,
        fg: u32,
        underline_color: u32,
        underline: u8,
        strike: bool,
        overline: bool,
        // A two-color half block needs no second box list. Keep the
        // split in the band's padding, and paint disjoint halves.
        half: enum { none, upper, lower } = .none,

        // A grapheme or text-color transition need not interrupt a solid
        // fill. Stroke colors, on the other hand, can vary independently.
        fn append(band: Band, bands: *std.ArrayList(Band), arena: std.mem.Allocator, width: usize) !void {
            if (bands.items.len != 0) {
                const prev = &bands.items[bands.items.len - 1];
                if (prev.end == band.first and prev.bg == band.bg and prev.half == band.half and
                    prev.underline == band.underline and prev.strike == band.strike and prev.overline == band.overline and
                    (band.underline == 0 or prev.underline_color == band.underline_color) and
                    (!(band.strike or band.overline or band.half != .none) or prev.fg == band.fg))
                {
                    prev.end = band.end;
                    return;
                }
            }
            try appendRun(Band, bands, arena, band, band.first, width);
        }
    };
    // U+2500..U+259F fits in 15 bits. Every bit participates in the
    // frame-local comparison, including the resolved tint and advance.
    const Box = packed struct(u64) { col: u16, cp: u15, wide: bool, fg: u32 };
    const Style = vt.page.Mask(vt.Cell, &.{ "content_tag", "style_id" }, 8);
    const Fill = vt.page.Mask(vt.Cell, &.{ "content_tag", "content", "style_id", "wide" }, 8);

    // Plain and grapheme bases resolve the same style. Ignore only the
    // low tag bit: the other bit keeps both erase representations out
    // of text. Their color payloads require a separate full comparison.
    const mark_bit: vt.Cell.Backing = @bitCast(vt.Cell{ .content_tag = .codepoint_grapheme });
    const text_mask = Style.pattern(@bitCast(@as(vt.Cell.Backing, std.math.maxInt(vt.Cell.Backing)))) & ~mark_bit;

    inline fn textStop(cells: []const vt.Cell, start: usize) usize {
        const key = @as(vt.Cell.Backing, @bitCast(cells[start])) & text_mask;
        var i = start + 1;
        // A short ANSI field should not fetch the following seven fields.
        if (i == cells.len or @as(vt.Cell.Backing, @bitCast(cells[i])) & text_mask != key) return i;
        i += 1;
        const Raw = @Vector(8, vt.Cell.Backing);
        while (i + 8 <= cells.len) : (i += 8) {
            const group: Raw = @bitCast(cells[i..][0..8].*);
            const different: u8 = @bitCast(group & @as(Raw, @splat(text_mask)) != @as(Raw, @splat(key)));
            if (different != 0) return i + @ctz(different);
        }
        while (i < cells.len and @as(vt.Cell.Backing, @bitCast(cells[i])) & text_mask == key) i += 1;
        return i;
    }
    ink: Ink,
    next: ?*Snapshot = null,
    preferred: u32 = vacant,
    content: u32 = vacant,
    text: struct {
        points: []const u32 = &.{},
        cols: []const u16 = &.{},
        prefix: []const Run = &.{},
        strokes: bool = false,
        halves: bool = false,
        bands: []const Band = &.{},
        boxes: []const Box = &.{},
        fg: u32 = 0,
        style: u2 = 0,
        end: u16 = 0,
    } = .{},
    cursor_wide: bool = false,
    cursor_color: u32 = 0,
    preedit: []const u8 = "",
    preedit_cursor: [2]i32 = .{ 0, 0 },

    // A style ID is local to its page; inherited colors are also specific
    // to the projected role. Share only within one locked capture, before
    // overlays. Never reuse a cell's out-of-line marks or erase colors.
    const Styles = struct {
        translucent: bool = false,
        node: ?*vt.PageList.List.Node = null,
        role: Role = .grid,
        values: [256]Terminal.Paint = undefined,
        ready: std.bit_set.Static(256) = .empty,

        fn begin(self: *Styles, line: *const Terminal.Line) void {
            if (line.pin.node == self.node and self.role == line.role) return;
            self.node = line.pin.node;
            self.role = line.role;
            self.ready = .empty;
        }

        fn resolve(self: *Styles, t: *const Terminal, line: *const Terminal.Line, cell: *const vt.Cell) Terminal.Paint {
            const id = cell.style_id;
            if (id >= self.values.len or (cell.content_tag != .codepoint and cell.content_tag != .codepoint_grapheme))
                return t.paintCell(line, cell);
            if (!self.ready.isSet(id)) {
                self.values[id] = t.paintCell(line, cell);
                self.ready.set(id);
            }
            return self.values[id];
        }
    };

    fn capture(styles: *Styles, arena: std.mem.Allocator, t: *Terminal, line: Terminal.Line, d: Decoration, preedit: []const u8) !Snapshot {
        var snap: Snapshot = .{ .ink = .{ .role = line.role, .fingerprint = line.fingerprint, .decoration = d } };
        if (line.limit == line.first) return snap;
        const raw = line.pin.cells(.all)[line.first..line.limit];
        const text_len: usize = line.measured_end.?;
        const bg = if (line.role == .prompt) t.chrome.panel else t.background;
        // Only the canvas is translucent. Zero distinguishes its implicit
        // fill from an opaque SGR color with exactly the same RGB.
        const canvas = if (styles.translucent and line.role != .prompt) 0 else bg;
        var block: Selection.Span = .{};
        if (d.cursor) |cursor| {
            snap.cursor_wide = raw[cursor.col].wide == .wide and cursor.col + 1 < raw.len;
            const highlighted = cursor.col >= d.selection.first and cursor.col < d.selection.end;
            const under = if (cursor.col < text_len) blk: {
                const cell = &raw[cursor.col];
                const ink = t.paintCell(&line, cell);
                const fill = if (highlighted) selectionFill(t.selection_background, ink.bg) else ink.bg;
                // The bar samples the left edge and the underline the
                // bottom edge. Filled quadrants can cover those strokes
                // just as completely as a full block covers the cell.
                if (!ink.invisible and cell.content_tag == .codepoint) {
                    const cp = cell.codepoint();
                    const covered = switch (cp) {
                        '█', '░'...'▓' => true,
                        0x2589...0x258f, '▛' => cursor.style == .bar,
                        0x2581...0x2587, '▟' => cursor.style == .underline,
                        '▙' => cursor.style == .bar or cursor.style == .underline,
                        else => false,
                    };
                    if (covered) {
                        const fg = if (highlighted) tint: {
                            const colors = overlayInk(ink.fg, fill);
                            if (cp == '█' and colors.cover_blocks) break :blk fill;
                            break :tint colors.graphic;
                        } else ink.fg;
                        break :blk if (cp >= '░' and cp <= '▓') Shapes.shadeOver(cp, fg, fill) else fg;
                    }
                }
                break :blk fill;
            } else if (highlighted) selectionFill(t.selection_background, bg) else bg;
            snap.cursor_color = Chrome.cursorInk(under, cursor.color, highlighted);
            if (d.preedit_version != 0) {
                snap.preedit = try arena.dupe(u8, preedit);
            } else if (cursor.style == .block) {
                block = .{ .first = cursor.col, .end = cursor.col + @as(u16, if (snap.cursor_wide) 2 else 1) };
            }
        }
        const len = @max(text_len, d.selection.end, block.end);
        var prefix: std.ArrayList(Run) = .empty;
        var bands: std.ArrayList(Band) = .empty;
        var boxes: std.ArrayList(Box) = .empty;
        var points: std.ArrayList(u32) = .empty;
        var cols: std.ArrayList(u16) = .empty;
        var last: Run = .{ .fg = 0, .style = 0, .end = 0 };
        var strokes = false;
        var halves = false;
        var end: u16 = 0;
        styles.begin(&line);
        var start: usize = 0;
        while (start < len) {
            const first = &raw[start];
            var paint = styles.resolve(t, &line, first);
            // Clip the scan at overlay boundaries instead of rescanning a
            // whole style run for every cursor or selection intersection.
            var limit = len;
            var cover_blocks = false;
            var text_fg = paint.fg;
            if (start < d.selection.first) {
                limit = @min(limit, d.selection.first);
            } else if (start < d.selection.end) {
                limit = @min(limit, d.selection.end);
                paint.bg = selectionFill(t.selection_background, paint.bg);
                const colors = overlayInk(paint.fg, paint.bg);
                cover_blocks = colors.cover_blocks;
                paint.fg = colors.graphic;
                text_fg = colors.text;
            }
            const cursor_fill = start >= block.first and start < block.end;
            if (start < block.first) {
                limit = @min(limit, block.first);
            } else if (cursor_fill) {
                limit = @min(limit, block.end);
                paint.bg = snap.cursor_color;
                paint.fg = overlayInk(bg, paint.bg).text;
                text_fg = paint.fg;
                cover_blocks = true;
            }
            if (canvas == 0 and !paint.explicit_bg and !cursor_fill and (start < d.selection.first or start >= d.selection.end)) paint.bg = 0;
            // Only opaque graphics can replace their underlying fill.
            // Selected half blocks still need the overlay's text contrast.
            const graphic = first.content_tag == .codepoint and !paint.invisible and (paint.bg != canvas or cursor_fill);
            const first_cp = first.content.codepoint.data;
            const solid = graphic and (first_cp == '█' or (cursor_fill and first_cp >= '░' and first_cp <= '▓'));
            const half = graphic and (first_cp == '▀' or first_cp == '▄') and start >= d.selection.end and !cursor_fill;
            if (solid and !cover_blocks) paint.bg = paint.fg;
            const stop = if (solid or half or first.content_tag == .bg_color_palette or first.content_tag == .bg_color_rgb) blk: {
                const pattern = Fill.pattern(first.*);
                const next = start + 1;
                if (next == limit or !Fill.eqlScalar(raw[next], pattern)) break :blk next;
                break :blk Fill.eqlEnd(raw[0..limit], next + 1, pattern);
            } else blk: {
                // Beyond measured_end every cell is zero. Neither a drag
                // through the margin nor a distant cursor needs a scan.
                if (start >= text_len) break :blk limit;
                const scanned = textStop(raw[0..@min(limit, text_len)], start);
                break :blk if (scanned == text_len and first.style_id == 0) limit else scanned;
            };
            // A wide base owns the following spacer even across a change
            // in storage tag (notably a CJK character with an accent).
            const right = stop + @as(usize, @intFromBool(stop < len and raw[stop - 1].wide == .wide));
            defer start = right;
            const stroke = paint.underline != 0 or paint.strike or paint.overline;
            if (paint.bg != canvas or stroke) {
                strokes = strokes or stroke;
                const split = half and paint.fg != paint.bg;
                halves = halves or split;
                try Band.append(.{
                    .first = @intCast(start),
                    .end = @intCast(right),
                    .fg = text_fg,
                    .bg = paint.bg,
                    .underline_color = paint.underline_color orelse text_fg,
                    .underline = paint.underline,
                    .strike = paint.strike,
                    .overline = paint.overline,
                    .half = if (!split) .none else if (first.content.codepoint.data == '▀') .upper else .lower,
                }, &bands, arena, len);
                end = @intCast(right);
            }
            if (solid or half) {
                end = @intCast(right);
                continue;
            }
            if (start >= text_len or (first.content_tag != .codepoint and first.content_tag != .codepoint_grapheme) or
                paint.invisible) continue;
            const limit_col = @min(stop, text_len);
            var col = start;
            while (col < limit_col) {
                const cell = raw[col];
                const cp = cell.content.codepoint.data;
                // Only a plain space is empty. An accented space or box
                // is a text cluster and must retain its physical column.
                if (!cell.hasGrapheme() and cp <= 32) {
                    col += 1;
                    // Long indentation and cursor-addressed gaps need no
                    // shaping storage. Stop before a marked space.
                    if (limit_col - col >= 8) col = Fill.eqlEnd(raw[0..limit_col], col, Fill.pattern(cell));
                    continue;
                }
                if (!cell.hasGrapheme() and cp >= 0x2500 and cp <= 0x259f) {
                    if (cover_blocks and cp == '█') {
                        col += cell.gridWidth();
                        end = @max(end, @as(u16, @intCast(col)));
                        continue;
                    }
                    if (line.mark_scalars == 0 and !cover_blocks and limit_col - col >= 4 and raw.len - col >= 8 and
                        raw[col + 1].content.codepoint.data -% 0x2500 < 0xa0)
                    {
                        const Raw = @Vector(8, vt.Cell.Backing);
                        const cells: Raw = @bitCast(raw[col..][0..8].*);
                        const mask: u64 = @bitCast(vt.Cell{ .content = .{ .codepoint = .{ .data = std.math.maxInt(u21) } }, .wide = .spacer_head });
                        const values = (cells & @as(Raw, @splat(mask))) >> @splat(@bitOffsetOf(vt.Cell, "content"));
                        const other: u8 = @bitCast(values -% @as(Raw, @splat(0x2500)) >= @as(Raw, @splat(0xa0)));
                        const n = @min(limit_col - col, @ctz(other));
                        if (n > 1) {
                            // A short ANSI field ends before this load. Only
                            // publish its single-width prefix; the next field
                            // overwrites the unused lanes with its own tint.
                            if (boxes.capacity - boxes.items.len < 8) {
                                // A two-glyph tree prefix isn't evidence of
                                // a whole row of rules. Grow densely only
                                // after a full batch or repeated boxes.
                                const dense = n == 8 or (boxes.items.len != 0 and col <= 2 * boxes.items.len);
                                try boxes.ensureUnusedCapacity(arena, if (dense) @max(8, text_len - col) else 8);
                            }
                            const base: Box = .{ .col = @intCast(col), .cp = 0, .wide = false, .fg = paint.fg };
                            const positions = @as(Raw, @splat(@bitCast(base))) + std.simd.iota(u64, 8);
                            boxes.unusedCapacitySlice()[0..8].* = @bitCast(positions | (values << @splat(@bitOffsetOf(Box, "cp"))));
                            boxes.items.len += n;
                            col += n;
                            end = @max(end, @as(u16, @intCast(col)));
                            continue;
                        }
                    }
                    try appendRun(Box, &boxes, arena, .{ .col = @intCast(col), .cp = @intCast(cp), .wide = cell.wide == .wide, .fg = paint.fg }, col, text_len);
                    col += cell.gridWidth();
                    end = @max(end, @as(u16, @intCast(col)));
                    continue;
                }
                // A row made of block graphics needs no shaping
                // buffers, even when every cell changes color.
                if (points.capacity == 0) {
                    const count = text_len - col + line.mark_scalars;
                    points = try .initCapacity(arena, count);
                    cols = try .initCapacity(arena, count);
                }
                if (cell.hasGrapheme()) {
                    const extra = line.pin.grapheme(&raw[col]).?;
                    points.appendAssumeCapacity(cp);
                    if (extra.len == 1) {
                        points.appendAssumeCapacity(extra[0]);
                        cols.addManyAsArrayAssumeCapacity(2).* = @splat(@intCast(col));
                    } else {
                        for (extra) |part| points.appendAssumeCapacity(part);
                        @memset(cols.addManyAsSliceAssumeCapacity(1 + extra.len), @intCast(col));
                    }
                    col += cell.gridWidth();
                    continue;
                }
                // Stay in the vector loop through adjacent batches. The
                // first lane is already known to be ordinary text; later
                // batches can hand a box or an accent back to the caller.
                if (limit_col - col >= 8) {
                    const out = points.allocatedSlice();
                    const columns = cols.allocatedSlice();
                    var used = points.items.len;
                    inline for (.{ false, true }) |clusters| {
                        if ((line.mark_scalars != 0) == clusters) {
                            while (col + 8 <= limit_col) {
                                const Scalars = @Vector(8, u32);
                                const Cols = @Vector(8, u16);
                                const cells: @Vector(8, vt.Cell.Backing) = @bitCast(raw[col..][0..8].*);
                                const data: Scalars = @truncate(cells >> @splat(@bitOffsetOf(vt.Cell, "content")));
                                const values = data & @as(Scalars, @splat(std.math.maxInt(u21)));
                                const marked: u8 = if (clusters) @bitCast(cells & @as(@TypeOf(cells), @splat(mark_bit)) != @as(@TypeOf(cells), @splat(0))) else 0;
                                const gap = ~marked & @as(u8, @bitCast(values <= @as(Scalars, @splat(32))));
                                const special = marked | @as(u8, @bitCast(values -% @as(Scalars, @splat(0x2500)) < @as(Scalars, @splat(0xa0))));
                                if ((special | gap) & 1 != 0) break;
                                if (gap == 0xaa and special == 0) {
                                    const even = @Vector(4, i32){ 0, 2, 4, 6 };
                                    out[used..][0..4].* = @shuffle(u32, values, undefined, even);
                                    columns[used..][0..4].* = @as(@Vector(4, u16), @splat(@intCast(col))) + @Vector(4, u16){ 0, 2, 4, 6 };
                                    used += 4;
                                    col += 8;
                                    continue;
                                }
                                // The uncommitted suffix is scratch backed by
                                // the same exact row reservation as the prefix.
                                out[used..][0..8].* = values;
                                columns[used..][0..8].* = @as(Cols, @splat(@intCast(col))) + std.simd.iota(u16, 8);
                                const n = @ctz(gap | special);
                                used += n;
                                col += n;
                                if (n < 8) col += @ctz(~(gap >> @intCast(n)));
                            }
                        }
                    }
                    points.items.len = used;
                    cols.items.len = used;
                    continue;
                }
                points.appendAssumeCapacity(cp);
                cols.appendAssumeCapacity(@intCast(col));
                col += cell.gridWidth();
            }
            if (points.items.len == last.end) continue;
            const tail = cols.items[points.items.len - 1];
            end = @max(end, tail + @as(u16, if (raw[tail].wide == .wide) 2 else 1));
            const style = fontStyle(paint);
            if (last.end != 0 and (last.style != style or last.fg != text_fg)) try appendRun(Run, &prefix, arena, last, start, text_len);
            last = .{ .fg = text_fg, .style = style, .end = @intCast(points.items.len) };
        }
        snap.text = .{ .points = points.items, .cols = cols.items, .prefix = prefix.items, .bands = bands.items, .strokes = strokes, .halves = halves, .boxes = boxes.items, .fg = last.fg, .style = last.style, .end = end };
        return snap;
    }
};
fn fontStyle(cell: Terminal.Paint) u2 {
    return @as(u2, @intFromBool(cell.bold)) | (@as(u2, @intFromBool(cell.italic)) << 1);
}

const Visible = struct { slot: u32 = vacant, content: u32 = vacant, y: i32, rebuild: ?*Snapshot = null };

window: ?Gpu.Window = null,
extent: ?Extent = null,
options: Options = .from(&defaults),
follow_hint: [Painter.label_limit - "  .  Follow output".len]u8 = undefined,
follow_hint_len: u8 = 0,
settings_dirty: bool = false,
font_px: u16 = defaults.font_size,
small_px: u16 = defaults.font_size * 3 / 4,
metrics: Font.Metrics = undefined,
small: Font.Metrics = undefined,
grid: Grid = .{},
patterns: Shapes.Patterns = .{},
slots: std.ArrayList(Slot) = .empty,
contents: std.ArrayList(Content) = .empty,
index: std.ArrayList(u32) = .empty,
palette_version: u64 = 0,
visible: std.ArrayList(Visible) = .empty,
rows: std.ArrayList(Gpu.Row) = .empty,
points: std.ArrayList(u32) = .empty,
columns: std.ArrayList(u16) = .empty,
background: u32 = 0,
selection_background: u32 = selected,
chrome: Terminal.Chrome = .{},
frame: std.heap.ArenaAllocator = .init(alloc),
needs_font: bool = false,
skipped: bool = false,
tick_at: ?i64 = null,
active: usize = 0,
high_water: usize = 0,
caret: ?struct { x: i32, y: i32 } = null,

pub fn applySettings(self: *Render, settings: *const Settings) void {
    self.options = .from(settings);
    self.follow_hint_len = @intCast(settings.keybind.followHint(&self.follow_hint).len);
    self.settings_dirty = true;
    self.tick_at = null;
    self.needs_font = false;
    // Preserve extent and skipped: the scheduler still needs the mapped
    // state and any outstanding Wayland callback until the next capture.
}

fn measure(self: *Render, font: *Font, extent: Extent) !void {
    const layout = try self.options.measure(font, extent);
    self.metrics = layout.metrics;
    self.small = layout.small;
    self.grid = layout.grid;
    self.font_px = layout.px;
    self.small_px = layout.small_px;
}

pub fn deinit(self: *Render) void {
    if (self.window) |*window| window.deinit();
    self.patterns.deinit();
    for (self.contents.items) |*content| content.quads.deinit(alloc);
    self.contents.deinit(alloc);
    self.index.deinit(alloc);
    self.slots.deinit(alloc);
    self.visible.deinit(alloc);
    self.rows.deinit(alloc);
    self.points.deinit(alloc);
    self.columns.deinit(alloc);
    self.frame.deinit();
}

pub fn draw(self: *Render, shared: *Shared, surface: *c.struct_wl_surface, session: *Session, overlay: *Overlay, extent: Extent, configure: bool) !void {
    if (self.window == null) {
        self.window = @as(Gpu.Window, undefined);
        self.window.?.init(&shared.gpu, surface) catch |err| {
            self.window = null;
            return err;
        };
    }
    // End borrows when composition finishes, not when the next redraw
    // happens: an idle window can outlive a one-off burst indefinitely.
    defer _ = self.frame.reset(.{ .retain_with_limit = 512 * 1024 });
    shared.atlas.begin();
    self.window.?.background_opacity = self.options.opacity;
    const scale_changed = self.extent == null or self.extent.?.scale != extent.scale;
    const resized = self.settings_dirty or scale_changed or self.extent.?.width != extent.width or self.extent.?.height != extent.height;
    if (scale_changed or self.settings_dirty) try self.measure(&shared.font, extent);
    const dimensions = if (resized) try self.grid.dimensions(extent, self.options) else null;
    if (resized) {
        try self.prepareSurface(extent);
        self.extent = extent;
    }
    {
        session.lock();
        defer session.unlock();
        if (dimensions) |size| {
            const cols, const rows = size;
            // A height change moves or clips whole rows. Let projection
            // validate the selection as it does for any other scroll.
            const reflow = cols != session.terminal.cols;
            const t = &session.terminal;
            const shrink = !reflow and rows < t.rows and overlay.selection != null and !t.alternate();
            const saved = if (shrink) try Selection.Contraction.save(&overlay.selection.?, t) else null;
            // A real surface resize presents immediately, even if only
            // the margins changed. End any synchronized update with it.
            try session.resize(cols, rows, self.grid.cw, self.grid.ch);
            overlay.grid = self.grid;
            if (shrink) {
                overlay.selection = if (saved) |state| try state.restore(overlay.selection.?, t) else null;
            } else if (reflow) overlay.selection = null;
        }
        // A new synchronized update may have started since dispatch. Don't
        // expose its partial grid or acknowledge the pending deadline.
        const pending = session.pending.load(.monotonic);
        if (!resized and pending > 0 and pending > Terminal.now()) {
            self.skipped = true;
            return;
        }
        try self.capture(&shared.atlas, &session.terminal, overlay, scale_changed);
        session.pending.store(-1, .release);
    }
    if (self.skipped and !configure and !resized) return;
    if (!resized and self.window.?.chain.suboptimal) try self.prepareSurface(extent);
    defer shared.atlas.finishUploads(&shared.font);
    // A configure can require presenting identical rows. Capture already
    // pinned their atlas pages; keep their geometry and placement index.
    if (!self.skipped) try self.compose(shared);
    self.skipped = false;
    try self.window.?.draw(self.background, self.rows.items, shared.atlas.uploads.items, shared.atlas.last_recycle);
}

fn prepareSurface(self: *Render, extent: Extent) !void {
    self.window.?.prepare(extent.width, extent.height) catch |err| switch (err) {
        error.InvalidSurfaceExtent => return error.UnsupportedWindowExtent,
        else => return err,
    };
}

test "framebuffer overflow rejects only the resizing window before composition" {
    var gpu: Gpu = undefined;
    gpu.device.properties.limits.max_framebuffer_width = 16384;
    gpu.device.properties.limits.max_framebuffer_height = 8192;
    var render: Render = .{ .window = .{ .gpu = &gpu, .native = undefined, .surface = .null } };
    try std.testing.expectError(error.UnsupportedWindowExtent, render.prepareSurface(.{ .width = 20000, .height = 800, .scale = 120 }));
    try std.testing.expectError(error.UnsupportedWindowExtent, render.prepareSurface(.{ .width = 800, .height = 8193, .scale = 120 }));
}

// Build the previous-placement chains after composition, outside the PTY
// lock. A stationary frame can read them indefinitely without any writes.
fn indexRows(self: *Render) !void {
    const size = std.math.ceilPowerOfTwoAssert(usize, @max(1, self.active * 2));
    if (self.index.capacity > 16384 and size < self.index.capacity / 4) self.index.clearAndFree(alloc);
    try self.index.resize(alloc, size);
    @memset(self.index.items, vacant);
    var i = self.rows.items.len;
    while (i != 0) {
        i -= 1;
        const row = &self.rows.items[i];
        const content = &self.contents.items[row.content];
        if (content.missing) continue;
        if (content.head == vacant) {
            const head = &self.index.items[content.ink.bucket(size - 1)];
            content.next = head.*;
            head.* = row.content;
        }
        self.slots.items[row.slot].next = content.head;
        content.head = row.slot;
    }
}

fn retain(self: *Render, atlas: *Atlas, k: u32, ink: *const Ink) bool {
    const content = &self.contents.items[k];
    if (content.missing) return false;
    if (ink.decoration.running and !content.ticking and content.ink.decoration.running) {
        // The label uses fixed columns, so increasing elapsed time can
        // never make a hidden timer fit. A shorter new command can.
        var prior = content.ink;
        if (prior.decoration.duration.? <= ink.decoration.duration.?) prior.decoration.duration = ink.decoration.duration;
        if (!std.meta.eql(prior, ink.*)) return false;
        self.tick_at = null;
    } else if (!std.meta.eql(content.ink, ink.*)) return false;
    if (content.used != atlas.serial) {
        if (!atlas.retain(&content.residency)) return false;
        content.used = atlas.serial;
        self.active += 1;
    }
    if (content.preedit_offset != 0) self.caret.?.x += content.preedit_offset;
    return true;
}

// Match stable placements directly, even after an unrelated row changed.
// New copies can borrow ink after all old placements have been claimed.
fn capture(self: *Render, atlas: *Atlas, t: *Terminal, ui: *Overlay, scale_changed: bool) !void {
    try t.frame();
    self.caret = null;
    self.tick_at = null;
    self.active = 0;
    const invalidate = self.settings_dirty or scale_changed or self.palette_version != t.palette_version or
        self.background != t.background or self.selection_background != t.selection_background;
    if (invalidate) self.chrome = t.chrome;
    self.background = t.background;
    self.selection_background = t.selection_background;
    const lines = t.lines.items;
    const n = lines.len + @as(usize, @intFromBool(!t.conventional and lines.len < t.rows));
    if (self.visible.capacity > 65536 / @sizeOf(Visible) and n < self.visible.capacity / 4)
        self.visible.clearAndFree(alloc);
    try self.visible.resize(alloc, n);
    try self.slots.ensureTotalCapacity(alloc, n);
    const arena = self.frame.allocator();
    self.palette_version = t.palette_version;
    self.skipped = !invalidate and n == self.rows.items.len;
    var styles: Snapshot.Styles = .{ .translucent = self.options.opacity < 1 };
    var pending: []?*Snapshot = &.{};
    var needs_slot = false;
    const selection = if (ui.selection) |*s| s.project(lines) else null;
    if (selection == null) ui.selection = null;
    for (0..n) |i| {
        const footer = i == lines.len;
        const line: Terminal.Line = if (footer) .{ .role = .grid } else lines[i];
        const y: i32 = @intCast(self.grid.top + (if (footer) @as(usize, t.rows - 1) else i) * self.grid.ch);
        var d: Decoration = .{};
        if (footer) {
            d.footer = true;
            d.following = t.follow and !t.paused;
            d.navigation = if (t.more) .older else if (t.offset != 0) .newer else .none;
        } else {
            if (selection) |s| d.selection = s.span(i, line);
            if (line.role == .prompt and i == 0) d.title = t.phase;
            if (line.header) |b| {
                d.marker = line.role == .command;
                d.separator = t.show_command_separators == .compact and i != 0 and lines[i - 1].role != .prompt;
                d.status = b.status;
                if (self.options.show_duration) {
                    if (b.elapsed) |us| {
                        d.duration = @divTrunc(us, 10_000);
                    } else {
                        const tenths = @divTrunc(Terminal.now() - b.started, 100_000);
                        d.running = true;
                        d.duration = tenths * 10;
                        self.tick_at = b.started + (tenths + 1) * 100_000;
                    }
                }
            }
            if (line.role != .command and t.cursor.row == line.row and t.cursor.col >= line.first and t.cursor.col < line.limit) {
                var cursor = t.cursor;
                cursor.col -= line.first;
                cursor.row = 0;
                if (!ui.focused) cursor.style = .hollow;
                if (cursor.visible) d.cursor = cursor;
                if (ui.preedit.items.len != 0) {
                    d.preedit_version = ui.preedit_version;
                    d.cursor = cursor;
                }
                self.caret = .{ .x = self.grid.left + @as(i32, cursor.col) * self.grid.cw, .y = y };
            }
        }
        // Ordinary glyphs and selections use grid positions, independent
        // of the right edge. Only chrome and composition fit to the window.
        if (footer or line.role == .prompt or line.role == .divider or line.header != null or d.preedit_version != 0)
            d.width = @intCast(self.extent.?.width);
        const ink: Ink = .{ .fingerprint = line.fingerprint, .role = line.role, .decoration = d };
        const item = &self.visible.items[i];
        item.* = .{ .y = y };
        if (!invalidate and i < self.rows.items.len) {
            const old = &self.rows.items[i];
            const slot = &self.slots.items[old.slot];
            if (slot.used != atlas.serial and self.retain(atlas, old.content, &ink)) {
                item.slot = old.slot;
                item.content = old.content;
                slot.used = atlas.serial;
                if (old.y != y) self.skipped = false;
                continue;
            }
        }
        self.skipped = false;
        if (!invalidate and self.index.items.len != 0) {
            var key = self.index.items[ink.bucket(self.index.items.len - 1)];
            while (key != vacant) : (key = self.contents.items[key].next) {
                if (!self.retain(atlas, key, &ink)) continue;
                item.content = key;
                const content = &self.contents.items[key];
                while (content.head != vacant) {
                    const k = content.head;
                    const slot = &self.slots.items[k];
                    content.head = slot.next;
                    if (slot.used == atlas.serial) continue;
                    slot.used = atlas.serial;
                    item.slot = k;
                    break;
                }
                break;
            }
        }
        if (item.slot != vacant) continue;
        needs_slot = true;
        if (item.content != vacant) continue;
        if (pending.len == 0) {
            pending = try arena.alloc(?*Snapshot, std.math.ceilPowerOfTwoAssert(usize, n));
            @memset(pending, null);
        }
        const head = &pending[ink.bucket(pending.len - 1)];
        var candidate = head.*;
        while (candidate) |snap| : (candidate = snap.next) {
            if (!std.meta.eql(snap.ink, ink)) continue;
            item.rebuild = snap;
            break;
        } else {
            const snap = try arena.create(Snapshot);
            snap.* = try Snapshot.capture(&styles, arena, t, line, d, ui.preedit.items);
            if (d.preedit_version != 0) snap.preedit_cursor = ui.preedit_cursor;
            snap.next = head.*;
            head.* = snap;
            item.rebuild = snap;
        }
    }
    if (!needs_slot) return;
    // A changed row with no surviving match should update its own damage
    // slot, rather than arbitrarily swapping slots after a prior scroll.
    for (self.visible.items[0..@min(n, self.rows.items.len)], 0..) |*item, i| {
        if (item.slot != vacant) continue;
        const old = self.rows.items[i].slot;
        const slot = &self.slots.items[old];
        if (slot.used == atlas.serial) continue;
        item.slot = old;
        slot.used = atlas.serial;
        // Preserve the previous stream as well as the slot so the GPU can
        // diff narrow edits. A retained duplicate takes priority over reuse.
        if (item.rebuild) |snap| {
            const key = self.rows.items[i].content;
            const content = &self.contents.items[key];
            if (snap.preferred == vacant and content.used != atlas.serial) {
                content.used = atlas.serial;
                snap.preferred = key;
            }
        }
    }
    var free: usize = 0;
    for (self.visible.items) |*item| {
        if (item.slot != vacant) continue;
        while (free < self.slots.items.len and self.slots.items[free].used == atlas.serial) free += 1;
        if (free == self.slots.items.len) self.slots.appendAssumeCapacity(.{});
        self.slots.items[free].used = atlas.serial;
        item.slot = @intCast(free);
        free += 1;
    }
}

fn compose(self: *Render, shared: *Shared) !void {
    self.needs_font = false;
    var ticking = false;
    const shrinking = self.visible.items.len < self.rows.items.len;
    if (self.rows.capacity > 65536 / @sizeOf(Gpu.Row) and self.visible.items.len < self.rows.capacity / 4)
        self.rows.clearAndFree(alloc)
    else
        self.rows.clearRetainingCapacity();
    try self.rows.ensureTotalCapacity(alloc, self.visible.items.len);
    const serial = shared.atlas.serial;
    var spans: Spans = .{ .share = self.visible.items.len - self.active > 1 };
    var free: usize = 0;
    for (self.visible.items) |v| {
        var key = v.content;
        if (v.rebuild) |snapshot| {
            if (snapshot.content == vacant) {
                const target = if (snapshot.preferred != vacant) snapshot.preferred else blk: {
                    while (free < self.contents.items.len and self.contents.items[free].used == serial) free += 1;
                    if (free == self.contents.items.len) try self.contents.append(alloc, .{});
                    defer free += 1;
                    break :blk @as(u32, @intCast(free));
                };
                const content = &self.contents.items[target];
                content.quads.clearRetainingCapacity();
                content.* = .{ .ink = snapshot.ink, .used = serial, .version = serial, .residency = .{ .validated = serial }, .quads = content.quads };
                const painter: Painter = .{ .render = self, .shared = shared, .content = content, .spans = &spans, .shapes = .{ .quads = &content.quads } };
                try painter.row(snapshot);
                const quads = &content.quads;
                if (quads.capacity > 4096 and quads.items.len < quads.capacity / 4)
                    quads.shrinkAndFree(alloc, quads.items.len);
                self.active += 1;
                snapshot.content = target;
            }
            key = snapshot.content;
        }
        const content = &self.contents.items[key];
        content.head = vacant;
        self.needs_font = self.needs_font or content.missing;
        ticking = ticking or content.ticking;
        self.rows.appendAssumeCapacity(.{ .slot = v.slot, .content = key, .version = content.version, .y = v.y, .height = self.grid.ch, .quads = content.quads.items });
    }
    try self.indexRows();
    self.settings_dirty = false;
    if (!ticking) self.tick_at = null;
    // Combining sequences can be much longer than the terminal width.
    if (self.points.capacity > 16384) self.points.clearAndFree(alloc);
    if (self.columns.capacity > 16384) self.columns.clearAndFree(alloc);
    // Clearing a large TUI can collapse thousands of rows into a single
    // stream without changing the grid dimensions at all.
    self.high_water = @max(self.high_water, self.active);
    if (shrinking or (self.active < self.high_water and self.active * 2 <= self.high_water)) {
        self.high_water = self.active;
        var keep: usize = 0;
        for (self.contents.items, 0..) |*content, i| {
            if (content.used == serial) {
                keep = i + 1;
            } else content.quads.clearAndFree(alloc);
        }
        // A duplicate can keep a high content ID or slot long after
        // viewport contraction. Never cut by live count alone.
        if (self.contents.capacity > 65536 / @sizeOf(Content) and keep < self.contents.capacity / 4)
            self.contents.shrinkAndFree(alloc, keep);
        if (self.slots.capacity > 65536 / @sizeOf(Slot) and self.rows.items.len < self.slots.capacity / 4) {
            var end = self.slots.items.len;
            while (end > self.rows.items.len and self.slots.items[end - 1].used != serial) end -= 1;
            if (end < self.slots.capacity / 4) self.slots.shrinkAndFree(alloc, end);
        }
    }
}

const PreeditLayout = struct {
    skip: usize = 0,
    width: u16 = 0,
    first: u16 = 0,
    end: u16 = 0,
    hidden: bool,
};

// Wayland supplies byte offsets, not scalar or cell indices. Place a caret
// at a grapheme boundary and expand a selection to whole visible clusters.
fn preeditRun(self: *Render, text: []const u8, cursor: [2]i32, available: u16) !PreeditLayout {
    const low: usize = @intCast(@max(0, @min(cursor[0], cursor[1])));
    const high: usize = @intCast(@max(0, @max(cursor[0], cursor[1])));
    var layout: PreeditLayout = .{ .hidden = cursor[0] < 0 and cursor[1] < 0 };
    var first: usize = 0;
    var end: usize = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.i < text.len) {
        const start = it.i;
        const cp = it.nextCodepoint().?;
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) continue;
        try self.points.append(alloc, cp);
        if (it.i <= low) first += 1;
        if (start < high) end += 1;
    }
    try self.columns.ensureTotalCapacity(alloc, self.points.items.len);
    // Resolve the selection before fitting the suffix. Scrolling past
    // a leading wide cluster can free one more cell than requested.
    while (self.columns.items.len < end) {
        const start = self.columns.items.len;
        const cluster = vt.unicode.graphemeWidth(u32, self.points.items[start..]);
        @memset(self.columns.addManyAsSliceAssumeCapacity(cluster.len), layout.width);
        layout.width += cluster.width;
        if (self.columns.items.len <= first) layout.first = layout.width;
    }
    layout.end = if (low == high) layout.first else layout.width;
    if (layout.width > available) {
        // Bring the active range into view even for a composition wider
        // than the terminal. Slice the buffers; never split a grapheme or
        // move the hidden UTF-32 prefix to make room.
        const cols = self.columns.items;
        const target = @min(layout.first, layout.width - available);
        var skip: usize = 0;
        while (skip < cols.len and cols[skip] < target) skip += 1;
        const origin = if (skip < cols.len) cols[skip] else layout.width;
        var limit = cols.len;
        while (limit > skip and layout.width - origin > available) {
            layout.width = cols[limit - 1];
            while (limit > skip and cols[limit - 1] == layout.width) limit -= 1;
        }
        layout.skip = skip;
        layout.width -= origin;
        layout.first = @min(layout.first -| origin, layout.width);
        layout.end = @min(layout.end -| origin, layout.width);
        for (cols[skip..limit]) |*column| column.* -= origin;
        self.columns.shrinkRetainingCapacity(limit);
    }
    while (self.columns.items.len < self.points.items.len and layout.width < available) {
        const cluster = vt.unicode.graphemeWidth(u32, self.points.items[self.columns.items.len..]);
        if (cluster.width > available - layout.width) break;
        @memset(self.columns.addManyAsSliceAssumeCapacity(cluster.len), layout.width);
        layout.width += cluster.width;
    }
    self.points.shrinkRetainingCapacity(self.columns.items.len);
    return layout;
}

// Keep the highlight distinct even when the program chose the same fill.
fn selectionFill(configured: u32, background: u32) u32 {
    const canvas = Chrome.level(background);
    if (Chrome.fits(canvas, Chrome.level(configured), 1.6)) return configured;
    const alternate: u32 = if (Chrome.contrasting(canvas) == 0xff000000) 0xff845334 else 0xffffd4b1;
    return if (Chrome.fits(canvas, Chrome.level(alternate), 1.6)) alternate else Chrome.contrasting(canvas);
}

fn overlayInk(fg: u32, bg: u32) struct { graphic: u32, text: u32, cover_blocks: bool } {
    const canvas = Chrome.level(bg);
    const ink = Chrome.level(fg);
    const keep = Chrome.fits(canvas, ink, 3);
    const text = if (Chrome.fits(canvas, ink, 4.5)) fg else Chrome.contrasting(canvas);
    return .{ .graphic = if (keep) fg else text, .text = text, .cover_blocks = keep };
}

// Aligned columns in tables and diagnostics frequently repeat even when
// every row has a different ID or timestamp. Borrow snapshot text and index
// completed quad streams only within this frame. Neither growing the content
// array nor trimming a previous row invalidates the saved indices.
const Spans = struct {
    const Entry = struct {
        owner: *const Snapshot,
        points: []const u32,
        columns: []const u16,
        color: u32,
        style: u2,
        first: usize,
        end: usize,
        usage: Atlas.Use,
        range: Range,

        const Range = struct { start: usize = 0, end: usize };

        // Find the longest aligned interval, including messages between
        // two changing fields. Round each disjoint match inward to real
        // shaping gaps; a partial word can have different ligatures.
        fn learn(e: *const Entry, points: []const u32, cols: []const u16) Range {
            const whole: Range = .{ .end = points.len };
            const limit = @min(e.points.len, points.len);
            if (limit < 8 or cols[0] != e.columns[0]) return whole;
            if (@as(usize, cols[points.len - 1]) - cols[0] + 1 == points.len) return whole;
            var best = whole;
            var minimum: usize = 8;
            var start: usize = 0;
            while (start + minimum <= limit) {
                // Every candidate of at least minimum points starting in
                // this window must include its last point. A mismatch
                // there rejects the whole window (e.g. changing counters).
                const pivot = start + minimum - 1;
                if (points[pivot] != e.points[pivot] or cols[pivot] != e.columns[pivot]) {
                    start = pivot + 1;
                    continue;
                }
                var left = pivot;
                while (left > start and points[left - 1] == e.points[left - 1] and cols[left - 1] == e.columns[left - 1]) left -= 1;
                start = left;
                var end = pivot + 1;
                while (end < limit and points[end] == e.points[end] and cols[end] == e.columns[end]) end += 1;
                const next = end + 1;
                while (start != 0 and start + minimum <= end and !gap(points, cols, start)) start += 1;
                while (end != points.len and start + minimum <= end and !gap(points, cols, end)) end -= 1;
                if (start + minimum <= end) {
                    best = .{ .start = start, .end = end };
                    minimum = end - start + 1;
                }
                start = next;
            }
            return best;
        }

        fn translated(e: *const Entry, points: []const u32, cols: []const u16) bool {
            if (e.range.start != 0 or e.range.end != points.len or !std.mem.eql(u32, e.points, points)) return false;
            // Coordinates are monotone u16, so equal modular deltas imply
            // equal distances from each field's first column, even when
            // moving left. Repeated columns carry combining scalars.
            const delta = cols[0] -% e.columns[0];
            var i: usize = 1;
            const V = @Vector(8, u16);
            while (i + 8 <= cols.len) : (i += 8) {
                const a: V = cols[i..][0..8].*;
                const b: V = e.columns[i..][0..8].*;
                if (@reduce(.Or, a -% b != @as(V, @splat(delta)))) return false;
            }
            for (cols[i..], e.columns[i..]) |a, b| if (a -% b != delta) return false;
            return true;
        }

        fn matches(e: *const Entry, points: []const u32, cols: []const u16) bool {
            const i = e.range.start;
            const end = e.range.end;
            return end <= points.len and (i == 0 or gap(points, cols, i)) and
                (end == points.len or gap(points, cols, end)) and
                std.mem.eql(u32, e.points[i..end], points[i..end]) and std.mem.eql(u16, e.columns[i..end], cols[i..end]);
        }
    };

    fn gap(points: []const u32, cols: []const u16, i: usize) bool {
        const advance = cols[i] - cols[i - 1];
        if (advance != 2) return advance > 2;
        // A two-cell step is a gap after a standalone narrow letter,
        // but can be contiguous after a wide glyph or emoji sequence.
        if (i > 1 and cols[i - 2] == cols[i - 1]) return false;
        const cp = points[i - 1];
        return cp < 127 or vt.unicode.codepointWidth(@intCast(cp)) != 2;
    }

    // Cache complete, independently shaped fields, not individual glyphs
    // extracted from a pair (kerning and substitutions are contextual).
    // Each emitted glyph carries its own atlas dependency, including
    // fields spanning several pages. No source-row pointers survive.
    fn Fields(comptime n: usize, comptime count: usize, comptime layout: enum { fixed, variable }) type {
        return struct {
            const len = n;
            const flexible = layout == .variable;
            const Field = struct {
                points: [n]u32,
                offsets: if (flexible) [n - 1]u16 else void,
                style: u2,
                origin: i32,
                pages: [n]u16,
                count: if (flexible) u8 else void,
                quads: [n]Gpu.Quad,
            };
            items: [count]Field = undefined,
            ready: std.bit_set.Static(count) = .empty,
        };
    }
    // Shaping can choose different glyphs for the same input depending
    // on its neighbors. Reuse only the resolved glyph and vertical clip,
    // never its advance, horizontal offset, or tint. Atlas pages used in
    // this composition stay pinned until the frame ends.
    const Resolved = struct {
        key: Font.Key,
        baseline: i32,
        page: u16,
        quad: Gpu.Quad,
    };
    resolved: [64]Resolved = undefined,
    populated: std.bit_set.Static(64) = .empty,
    clipped: bool = false,
    // A colorized ASCII row can cycle through the entire printable set.
    // Keep capitals, lowercase and punctuation in distinct slots.
    singles: Fields(1, 128, .fixed) = .{},
    pairs: Fields(2, 256, .fixed) = .{},
    clusters: Fields(2, 32, .variable) = .{},
    triples: Fields(3, 128, .variable) = .{},
    fours: Fields(4, 64, .variable) = .{},
    fives: Fields(5, 64, .variable) = .{},
    share: bool,
    valid: std.bit_set.Static(32) = .empty,
    entries: [32]Entry = undefined,
    // One-based hints into entries, not a second copy of their geometry.
    // A slot can be replaced or invalidated before its hint is visited.
    shifted: [16]u8 = @splat(0),
    // Occupied tags are nonzero. A palette cycle can alias every low
    // nibble, so probe all sixteen ways with one vector comparison.
    rule_tags: [16]u16 = @splat(0),
    rules: [16]struct { owner: *const Snapshot, start: usize, end: usize } = undefined,
    next_rule: u4 = 0,
    last_rule: ?u4 = null,
};

const Painter = struct {
    render: *Render,
    spans: *Spans,
    shared: *Shared,
    content: *Content,
    shapes: Shapes,

    fn paintSpan(self: Painter, snap: *const Snapshot, style: u2, color: u32, points: []const u32, cols: []const u16) !void {
        const x = self.render.grid.left;
        if (points.len == 1) return self.field(&self.spans.singles, style, color, points, cols);
        if (points.len == 2) {
            if (cols[1] == cols[0] + 1) return self.field(&self.spans.pairs, style, color, points, cols);
            return self.field(&self.spans.clusters, style, color, points, cols);
        }
        if (points.len == 3) return self.field(&self.spans.triples, style, color, points, cols);
        if (snap.text.prefix.len != 0) switch (points.len) {
            4 => return self.field(&self.spans.fours, style, color, points, cols),
            5 => return self.field(&self.spans.fives, style, color, points, cols),
            else => {},
        };
        if (!self.spans.share and (snap.text.prefix.len == 0 or points.len >= 8))
            return self.run(false, style, x, color, points, cols, &self.content.residency);
        if (snap.text.prefix.len == 0) {
            // Plain log lines often differ only in their first field. Use
            // the same hard context break as the shaper: a real gap after
            // a complete cell, never a contiguous wide advance or mark.
            if (points.len >= 16) {
                // A vector of advances rejects whole dense runs. Only a
                // candidate jump needs the full shaping-boundary check.
                // Keep at least eight points for the shared body.
                const Cols = @Vector(8, u16);
                var base: usize = 0;
                while (base < 32 and base + 16 <= points.len) : (base += 8) {
                    const a: Cols = cols[base..][0..8].*;
                    const b: Cols = cols[base + 1 ..][0..8].*;
                    var jumps: u8 = @bitCast(b - a > @as(Cols, @splat(1)));
                    while (jumps != 0) : (jumps &= jumps - 1) {
                        const i = base + 1 + @ctz(jumps);
                        if (!Spans.gap(points, cols, i)) continue;
                        try self.run(false, style, x, color, points[0..i], cols[0..i], &self.content.residency);
                        return self.shareSpan(snap, style, color, points[i..], cols[i..]);
                    }
                }
                // Longer paths can still share an interior interval.
                if (base + 8 < points.len and @as(usize, cols[cols.len - 1]) - cols[0] + 1 > cols.len)
                    return self.shareSpan(snap, style, color, points, cols);
            }
            return self.run(false, style, x, color, points, cols, &self.content.residency);
        }
        return self.shareSpan(snap, style, color, points, cols);
    }

    fn shareSpan(self: Painter, snap: *const Snapshot, style: u2, color: u32, points: []const u32, cols: []const u16) !void {
        const x = self.render.grid.left;
        // Keep distinct columns independent on aligned tables. A second
        // way handles wrapped column indices and interleaved line formats
        // without hashing the text or evicting the first shape on a miss.
        // Short fields often repeat in a different column of the next
        // row. Longer messages benefit more from learning aligned gaps.
        const short = points.len < 8;
        const home = if (short)
            std.hash.Wyhash.hash(style, std.mem.sliceAsBytes(points)) % self.spans.entries.len
        else
            cols[0] % self.spans.entries.len;
        const primary = &self.spans.entries[home];
        const slot = if (!short and self.spans.valid.isSet(home) and
            (primary.columns[0] != cols[0] or primary.points.len != points.len or primary.style != style))
            home ^ (self.spans.entries.len / 2)
        else
            home;
        var entry = &self.spans.entries[slot];
        const quads = &self.content.quads;
        const candidate = self.spans.valid.isSet(slot) and entry.style == style and (short or entry.owner != snap);
        var hit = candidate and (if (short) entry.translated(points, cols) else entry.matches(points, cols));
        // Variable-width timestamps, tree indentation and repeated ANSI
        // fields move an otherwise identical message to another column.
        // Probe only on an alignment miss. Always prove the whole key:
        // a learned interior interval cannot be relocated on its own.
        const bucket = (points.len ^ points[0] ^ points[points.len - 1]) % self.spans.shifted.len;
        if (!short and !hit) {
            const hint = self.spans.shifted[bucket];
            if (hint != 0 and self.spans.valid.isSet(hint - 1)) {
                const other = &self.spans.entries[hint - 1];
                if (other.style == style and other.translated(points, cols)) {
                    entry = other;
                    hit = true;
                }
            }
        }
        const range: Spans.Entry.Range = if (hit) entry.range else if (!short and candidate) entry.learn(points, cols) else .{ .end = points.len };
        if (range.start != 0) try self.run(false, style, x, color, points[0..range.start], cols[0..range.start], &self.content.residency);
        if (hit) {
            // A repeated field can belong to this very row. Reserve first:
            // the append can relocate its source as well as its destination.
            try quads.ensureUnusedCapacity(alloc, entry.end - entry.first);
            const src = if (entry.owner == snap) self.content else &self.render.contents.items[entry.owner.content];
            const glyphs = src.quads.items[entry.first..entry.end];
            if (range.start == 0 and cols[0] != entry.columns[0]) {
                const dx = (@as(i32, cols[0]) - entry.columns[0]) * self.render.metrics.cw;
                for (glyphs) |glyph| {
                    const left = glyph.x + dx;
                    var out = glyph;
                    out.x = std.math.cast(i16, left) orelse continue;
                    out.color = color;
                    quads.appendAssumeCapacity(out);
                }
            } else if (entry.color == color) {
                quads.appendSliceAssumeCapacity(glyphs);
            } else {
                // Run geometry contains only glyphs. The mask shader uses
                // this tint; intrinsic-color glyphs only use its alpha.
                const dest = quads.addManyAsSliceAssumeCapacity(glyphs.len);
                for (dest, glyphs) |*out, glyph| {
                    out.* = glyph;
                    out.color = color;
                }
            }
        } else {
            entry.* = .{ .owner = snap, .style = style, .color = color, .points = points, .columns = cols, .first = quads.items.len, .end = undefined, .usage = .{}, .range = range };
            self.spans.clipped = false;
            try self.run(false, style, x, color, points[range.start..range.end], cols[range.start..range.end], &entry.usage);
            entry.end = quads.items.len;
            const valid = !self.content.missing and !self.spans.clipped;
            self.spans.valid.setValue(slot, valid);
            if (!short and valid and range.start == 0 and range.end == points.len)
                self.spans.shifted[bucket] = @intCast(slot + 1);
        }
        self.content.residency.pages.setUnion(entry.usage.pages);
        if (range.end != points.len) try self.run(false, style, x, color, points[range.end..], cols[range.end..], &self.content.residency);
    }

    fn field(self: Painter, cache: anytype, style: u2, color: u32, points: []const u32, cols: []const u16) !void {
        const r = self.render;
        const origin = r.grid.left + @as(i32, cols[0]) * r.metrics.cw;
        const n = @TypeOf(cache.*).len;
        var hash = points[0];
        inline for (1..n) |i| hash = hash *% 17 +% points[i];
        const slot = (hash +% @as(u32, style) * 13) % cache.items.len;
        const cached = &cache.items[slot];
        const quads = &self.content.quads;
        // A combining sequence can produce fewer glyphs than scalars.
        // Include the complete column pattern, not just its end points.
        const flexible = @TypeOf(cache.*).flexible;
        const offsets = if (flexible) blk: {
            const V = @Vector(n - 1, u16);
            break :blk @as([n - 1]u16, @as(V, cols[1..n].*) - @as(V, @splat(cols[0])));
        } else {};
        if (cache.ready.isSet(slot) and cached.style == style and std.mem.eql(u32, &cached.points, points[0..n]) and
            (!flexible or std.mem.eql(u16, &cached.offsets, &offsets)))
        {
            const delta = origin - cached.origin;
            const count = if (flexible) cached.count else n;
            try quads.ensureUnusedCapacity(alloc, count);
            const dst = quads.unusedCapacitySlice();
            var emitted: usize = 0;
            for (cached.quads[0..count], cached.pages[0..count]) |source, page| {
                var quad = source;
                quad.x = std.math.cast(i16, delta + quad.x) orelse continue;
                quad.color = color;
                dst[emitted] = quad;
                emitted += 1;
                self.content.residency.pages.set(page);
            }
            quads.items.len += emitted;
            return;
        }
        const shaped = try self.shared.font.shape(r.font_px, style, points, cols);
        const before = quads.items.len;
        var pages: [n]u16 = undefined;
        if (flexible) self.spans.clipped = false;
        try self.emit(r.metrics, r.grid.left, color, shaped, &self.content.residency, &pages);
        const emitted = quads.items.len - before;
        if (flexible) {
            if (self.content.missing or self.spans.clipped or emitted == 0 or emitted > n) return;
        } else if (shaped.len != n or emitted != n) return;
        cached.* = .{
            .points = points[0..n].*,
            .offsets = offsets,
            .style = style,
            .origin = origin,
            .pages = pages,
            .count = if (flexible) @intCast(emitted) else {},
            .quads = undefined,
        };
        if (flexible) {
            @memcpy(cached.quads[0..emitted], quads.items[before..]);
        } else cached.quads = quads.items[before..][0..n].*;
        cache.ready.set(slot);
    }

    fn run(self: Painter, small: bool, style: u2, x: i32, color: u32, points: []const u32, columns: []const u16, usage: *Atlas.Use) !void {
        if (points.len == 0) return;
        const r = self.render;
        const px = if (small) r.small_px else r.font_px;
        const shaped = try self.shared.font.shape(px, style, points, columns);
        try self.emit(if (small) r.small else r.metrics, x, color, shaped, usage, &.{});
    }

    fn emit(self: Painter, m: Font.Metrics, x: i32, color: u32, shaped: []const Font.Glyph, usage: *Atlas.Use, pages: []u16) !void {
        const r = self.render;
        const baseline = @as(i32, m.baseline) + @divTrunc(@as(i32, r.grid.ch) - m.ch, 2);
        try self.content.quads.ensureUnusedCapacity(alloc, shaped.len);
        const dest = self.content.quads.unusedCapacitySlice();
        var emitted: usize = 0;
        const ctx: Font.Key.Context = .{};
        for (shaped) |g| {
            const slot = (g.key.glyph +% (@as(u32, g.key.style) * 17)) % self.spans.resolved.len;
            const cached = &self.spans.resolved[slot];
            const y = baseline + g.y;
            if (self.spans.populated.isSet(slot) and cached.baseline == y and ctx.eql(cached.key, g.key)) {
                usage.pages.set(cached.page);
            } else {
                const entry = try self.shared.atlas.lookup(&self.shared.font, g.key, usage) orelse {
                    self.content.missing = true;
                    continue;
                };
                if (entry.w == 0 or entry.h == 0) continue;
                const top = y - entry.top;
                const trim = @max(0, -top);
                const bottom = @min(r.grid.ch, top + entry.h);
                if (bottom <= @max(0, top)) continue;
                cached.* = .{
                    .key = g.key,
                    .baseline = y,
                    .page = entry.page,
                    .quad = .{
                        .x = entry.left,
                        .y = @intCast(@max(top, 0)),
                        .w = entry.w,
                        .h = @intCast(bottom - @max(0, top)),
                        .tex = .{
                            .u = @intCast(entry.x),
                            .v = @intCast(entry.y + trim),
                            .kind = if (entry.color) .color else .mask,
                            .layer = entry.layer,
                        },
                        .color = color,
                    },
                };
                self.spans.populated.set(slot);
            }
            var quad = cached.quad;
            const left = x + @as(i32, g.col) * m.cw + g.x + quad.x;
            if (left > std.math.maxInt(i16) or left < std.math.minInt(i16)) {
                self.spans.clipped = true;
                continue;
            }
            quad.x = @intCast(left);
            quad.color = color;
            if (emitted < pages.len) pages[emitted] = cached.page;
            dest[emitted] = quad;
            emitted += 1;
        }
        self.content.quads.items.len += emitted;
    }

    const label_limit = 72;
    const label_cols = blk: {
        var cols: [label_limit]u16 = undefined;
        for (&cols, 0..) |*col, i| col.* = @intCast(i);
        break :blk cols;
    };

    fn fixed(comptime text: []const u8) []const u32 {
        return comptime blk: {
            var buf: [std.unicode.utf8CountCodepoints(text) catch unreachable]u32 = undefined;
            var it = std.unicode.Utf8View.initComptime(text).iterator();
            for (&buf) |*cp| cp.* = it.nextCodepoint().?;
            const points = buf;
            break :blk &points;
        };
    }

    fn label(self: Painter, text: []const u32, left: i32, right: i32, color: u32, align_right: bool) !bool {
        const x = right - @as(i32, @intCast(text.len)) * self.render.small.cw;
        if (x < left) return false;
        try self.run(true, 0, if (align_right) x else left, color, text, label_cols[0..text.len], &self.content.residency);
        return true;
    }

    fn drawBoxes(shapes: Shapes, patterns: *Shapes.Patterns, grid: Grid, boxes: []const Snapshot.Box) !void {
        const cw: i32 = grid.cw;
        var i: usize = 0;
        while (i < boxes.len) {
            const box = boxes[i];
            const x = grid.left + box.col * cw;
            i += 1;
            switch (box.cp) {
                // Consecutive columns share both ink and shape. The low
                // 16 bits are the column, so +1 checks the entire key.
                '─', '━', '═', 0x2580...0x2588, 0x2591...0x2594 => {
                    var w = cw;
                    if (box.wide) {
                        w *= 2;
                    } else {
                        var next: u64 = @bitCast(box);
                        while (i < boxes.len and @as(u64, @bitCast(boxes[i])) == next + 1) : (i += 1) {
                            next += 1;
                            w += cw;
                        }
                    }
                    try shapes.drawRun(box.cp, x, w, grid.ch, box.fg, if (box.wide) w else cw);
                },
                0x256d...0x2573 => if (!box.wide)
                    try patterns.paint(shapes, box.cp, x, cw, grid.ch, box.fg)
                else
                    try shapes.draw(box.cp, x, 2 * cw, grid.ch, box.fg),
                else => try shapes.draw(box.cp, x, if (box.wide) 2 * cw else cw, grid.ch, box.fg),
            }
        }
    }

    fn rules(self: Painter, snap: *const Snapshot) !void {
        const boxes = snap.text.boxes;
        const quads = &self.content.quads;
        const first = boxes[0];
        const start = quads.items.len;
        // A fill can absorb the first solid only if their colors agree.
        // Otherwise cache the rules alone, excluding any background quads.
        // A following stroke or cursor could still extend the last solid.
        const share = self.spans.share and boxes.len >= 4 and !snap.text.strokes and
            snap.ink.decoration.cursor == null and (start == 0 or quads.items[start - 1].color != first.fg);
        if (!share) return drawBoxes(self.shapes, &self.render.patterns, self.render.grid, boxes);

        const tag: u16 = @as(u16, @truncate(first.fg ^ (first.fg >> 16) ^ boxes.len ^ first.cp ^ first.col)) | 1;
        const tags: @Vector(16, u16) = self.spans.rule_tags;
        var hits: u16 = @bitCast(tags == @as(@TypeOf(tags), @splat(tag)));
        while (hits != 0) : (hits &= hits - 1) {
            const slot: u4 = @intCast(@ctz(hits));
            const prior = self.spans.rules[slot];
            if (std.mem.eql(u8, std.mem.sliceAsBytes(boxes), std.mem.sliceAsBytes(prior.owner.text.boxes))) {
                const src = &self.render.contents.items[prior.owner.content];
                self.spans.last_rule = slot;
                return quads.appendSlice(alloc, src.quads.items[prior.start..prior.end]);
            }
        }
        // A tree can indent the same diagram at multiple depths. Probe
        // the most recent pattern without evicting its original geometry.
        if (self.spans.last_rule) |last| reuse: {
            const prior = self.spans.rules[last];
            const old = prior.owner.text.boxes;
            if (old.len != boxes.len or old[0].cp != first.cp or
                (first.col == old[0].col and first.fg == old[0].fg)) break :reuse;
            // A constant RGB XOR preserves color boundaries, hence every
            // solid merge, as well as the generated opacity of shades.
            // The first column cannot borrow from the upper key bits.
            const tint = (first.fg ^ old[0].fg) & 0x00ffffff;
            const mask = @as(u64, tint) << @bitOffsetOf(Snapshot.Box, "fg");
            for (boxes, old) |a, b| {
                const key = @as(u64, @bitCast(a)) - first.col;
                if (key ^ mask != @as(u64, @bitCast(b)) - old[0].col) break :reuse;
            }
            const dx = (@as(i32, first.col) - old[0].col) * self.render.grid.cw;
            const src = self.render.contents.items[prior.owner.content].quads.items[prior.start..prior.end];
            const dst = try quads.addManyAsSlice(alloc, src.len);
            // Every retained solid is in-grid. Translate just the signed
            // X lane and XOR just RGB, moving two complete vec4s at once.
            comptime {
                std.debug.assert(@offsetOf(Gpu.Quad, "x") == 0 and @offsetOf(Gpu.Quad, "color") == 12);
            }
            const offsets = std.simd.repeat(16, [_]i16{ @intCast(dx), 0, 0, 0, 0, 0, 0, 0 });
            const colors = std.simd.repeat(8, [_]u32{ 0, 0, 0, tint });
            var i: usize = 0;
            while (i + 2 <= src.len) : (i += 2) {
                const pair: *align(@alignOf(Gpu.Quad)) const @Vector(16, i16) = @ptrCast(src.ptr + i);
                const out: *align(@alignOf(Gpu.Quad)) @Vector(8, u32) = @ptrCast(dst.ptr + i);
                const shifted: @Vector(8, u32) = @bitCast(pair.* +% offsets);
                out.* = shifted ^ colors;
            }
            if (i < src.len) {
                dst[i] = src[i];
                dst[i].x = @intCast(src[i].x + dx);
                dst[i].color ^= tint;
            }
            return;
        }
        try drawBoxes(self.shapes, &self.render.patterns, self.render.grid, boxes);
        const slot = self.spans.next_rule;
        self.spans.rules[slot] = .{ .owner = snap, .start = start, .end = quads.items.len };
        self.spans.rule_tags[slot] = tag;
        self.spans.last_rule = slot;
        self.spans.next_rule +%= 1;
    }

    fn row(self: Painter, snap: *const Snapshot) !void {
        const r = self.render;
        const e = r.extent.?;
        const w: i32 = @intCast(e.width);
        const padding = r.options.padding_x;
        const edge = w - e.px(padding);
        const left: i32 = r.grid.left;
        const cw: i32 = r.grid.cw;
        const ch: i32 = r.grid.ch;
        const d = snap.ink.decoration;
        const s = self.shapes;
        const t: i32 = @min(ch, @max(1, e.px(1)));
        if (d.footer) {
            const nav: []const u32 = switch (d.navigation) {
                .none => &.{},
                .older => fixed("↓  Older commands"),
                .newer => fixed("↑  Newer commands"),
            };
            const shown = nav.len != 0 and try self.label(nav, left, edge, r.chrome.muted, false);
            const inset: i32 = if (shown) @as(i32, @intCast(nav.len + 1)) * r.small.cw else 0;
            const status = if (d.following) fixed("Following") else fixed("Follow output");
            const hint = r.follow_hint[0..r.follow_hint_len];
            if (hint.len != 0) {
                const divider = fixed("  ·  ");
                var text: [label_limit]u32 = undefined;
                for (hint, 0..) |byte, i| text[i] = byte;
                @memcpy(text[hint.len..][0..divider.len], divider);
                const prefix = hint.len + divider.len;
                @memcpy(text[prefix..][0..status.len], status);
                if (try self.label(text[0 .. prefix + status.len], left + inset, edge, r.chrome.muted, true)) return;
            }
            _ = try self.label(if (d.following) status else fixed("Not following"), left + inset, edge, r.chrome.muted, true);
            return;
        }
        if (d.separator or snap.ink.role == .divider) {
            const inset: i32 = e.px(padding -| 4);
            const y = if (d.separator) 0 else @divTrunc(ch, 2);
            try s.rect(inset, y, w - 2 * inset, t, r.chrome.rule);
            if (!d.separator) return;
        }
        const prompt_colors = r.chrome.prompt();
        const panel = prompt_colors.panel;
        const bg = if (snap.ink.role == .prompt) panel else if (r.options.opacity < 1) 0 else r.background;
        if (snap.ink.role == .prompt) {
            const inset: i32 = e.px(padding -| 4);
            try s.rect(inset, 0, w - 2 * inset, ch, panel);
            try s.rect(inset, 0, e.px(3), ch, prompt_colors.success);
        }
        const text = &snap.text;
        var end = left + @as(i32, text.end) * cw;
        // Match Shapes.block's shared odd-height boundary. Separate
        // passes let either color continue through a change in the other.
        const middle = @divTrunc(ch, 2);
        if (!text.strokes and !text.halves) {
            // Snapshot bands are already coalesced. No stroke-only bands,
            // overlapping tiles or per-rectangle merge probes remain.
            const fills = try self.content.quads.addManyAsSlice(alloc, text.bands.len);
            for (fills, text.bands) |*q, band| {
                q.* = .{ .x = @intCast(left + band.first * cw), .y = 0, .w = @intCast((band.end - band.first) * cw), .h = @intCast(ch), .color = band.bg };
            }
        } else for (text.bands) |*band| {
            if (band.bg == bg) continue;
            const top = if (band.half == .upper) middle else 0;
            const bottom = if (band.half == .lower) middle else ch;
            try s.rect(left + band.first * cw, top, (band.end - band.first) * cw, bottom - top, band.bg);
        }
        if (text.halves) for (text.bands) |*band| {
            if (band.half == .none or band.fg == bg) continue;
            const top = if (band.half == .upper) 0 else middle;
            const bottom = if (band.half == .upper) middle else ch;
            try s.rect(left + band.first * cw, top, (band.end - band.first) * cw, bottom - top, band.fg);
        };
        if (text.boxes.len != 0) try self.rules(snap);
        if (text.strokes) for (text.bands) |*band| {
            const x = left + band.first * cw;
            const width = (band.end - band.first) * cw;
            if (band.underline != 0) try s.underline(x, ch - 3 * t, width, t, band.underline_color, band.underline);
            if (band.strike) try s.rect(x, @min(middle, ch - t), width, t, band.fg);
            if (band.overline) try s.rect(x, @min(t, ch - t), width, t, band.fg);
        };
        if (text.points.len > 0) {
            var first: usize = 0;
            for (text.prefix) |part| {
                try self.paintSpan(snap, part.style, part.fg, text.points[first..part.end], text.cols[first..part.end]);
                first = part.end;
            }
            try self.paintSpan(snap, text.style, text.fg, text.points[first..], text.cols[first..]);
        }
        if (d.cursor) |cursor| {
            const x = left + @as(i32, cursor.col) * cw;
            if (d.preedit_version != 0) {
                const available: u16 = @intCast(@divTrunc(@max(0, edge - left), cw));
                const layout = try r.preeditRun(snap.preedit, snap.preedit_cursor, available);
                const width = layout.width * cw;
                const origin = @min(x, left + (available - layout.width) * cw);
                const caret_x = origin + layout.first * cw;
                self.content.preedit_offset = caret_x - x;
                r.caret.?.x = caret_x;
                const accent = prompt_colors.command;
                try s.rect(origin, 0, width, ch, panel);
                const points = r.points.items[layout.skip..];
                const cols = r.columns.items[layout.skip..];
                defer r.points.clearRetainingCapacity();
                defer r.columns.clearRetainingCapacity();
                var tail: usize = 0;
                if (layout.end > layout.first) {
                    const fill = selectionFill(r.selection_background, panel);
                    try s.rect(caret_x, 0, (layout.end - layout.first) * cw, ch, fill);
                    const level = Chrome.level(fill);
                    if (!Chrome.fits(level, Chrome.level(accent), 4.5)) {
                        var start: usize = 0;
                        while (start < cols.len and cols[start] < layout.first) start += 1;
                        tail = start;
                        while (tail < cols.len and cols[tail] < layout.end) tail += 1;
                        try self.run(false, 0, origin, accent, points[0..start], cols[0..start], &self.content.residency);
                        try self.run(false, 0, origin, Chrome.contrasting(level), points[start..tail], cols[start..tail], &self.content.residency);
                    }
                }
                try s.rect(origin, ch - t, width, t, accent);
                try self.run(false, 0, origin, accent, points[tail..], cols[tail..], &self.content.residency);
                if (!layout.hidden and snap.preedit_cursor[0] == snap.preedit_cursor[1] and origin < w) {
                    const inset = if (ch > 2 * t) t else 0;
                    try s.rect(@max(0, @min(w - t, caret_x)), inset, t, ch - 2 * inset, accent);
                }
                end = @max(end, origin + width);
            } else {
                const width = if (snap.cursor_wide) 2 * cw else cw;
                end = @max(end, x + width);
                const color = snap.cursor_color;
                // Damage is row-local. At small fractional scales there
                // may be no room for a margin or even a hollow center.
                switch (cursor.style) {
                    .block => {}, // already applied during style resolution
                    .bar => {
                        const inset = if (ch > 2 * t) t else 0;
                        try s.rect(x, inset, @min(width, 2 * t), ch - 2 * inset, color);
                    },
                    .underline => try s.rect(x, @max(0, ch - 3 * t), width, @min(ch, 2 * t), color),
                    .hollow => if (width <= 2 * t or ch <= 2 * t) {
                        try s.rect(x, 0, width, ch, color);
                    } else {
                        try s.rect(x, 0, width, t, color);
                        try s.rect(x, ch - t, width, t, color);
                        try s.rect(x, t, t, ch - 2 * t, color);
                        try s.rect(x + width - t, t, t, ch - 2 * t, color);
                    },
                }
            }
        }
        if (d.title) |phase| {
            _ = try self.label(switch (phase) {
                .editing => fixed("PINNED INPUT"),
                .running => fixed("RUNNING"),
                .finished => fixed("FINISHED"),
            }, end + cw, edge, prompt_colors.muted, true);
        }
        if (d.marker) {
            const origin = @min(e.px(padding -| 5), left - cw);
            // Minimal font sets may lack the dingbat. Keep the command
            // marker visible instead of drawing the font's missing glyph.
            var marker = try self.shared.font.shape(r.font_px, 1, &.{'❯'}, &.{0});
            if (marker.len == 1 and marker[0].key.glyph == 0)
                marker = try self.shared.font.shape(r.font_px, 1, &.{'>'}, &.{0});
            try self.emit(r.metrics, origin, r.chrome.command, marker, &self.content.residency, &.{});
        }
        const failed = (d.status orelse 0) != 0;
        if (d.duration != null or failed) {
            var buf: [label_limit]u8 = undefined;
            const label_text = if (d.duration) |cs| blk: {
                const secs = @divTrunc(cs, 100);
                const fraction: u8 = @intCast(@mod(cs, 100));
                break :blk if (failed) try std.mem.print(&buf, "exit {d}  ·  {d}.{d:0>2}s", .{ d.status.?, secs, fraction }) else try std.mem.print(&buf, "{d}.{d:0>2}s", .{ secs, fraction });
            } else try std.mem.print(&buf, "exit {d}", .{d.status.?});
            // Formatting uses a fixed ASCII alphabet plus the middle dot.
            var points: [label_limit]u32 = undefined;
            var it = (try std.unicode.Utf8View.init(label_text)).iterator();
            var len: usize = 0;
            while (it.nextCodepoint()) |cp| : (len += 1) points[len] = cp;
            // A hidden timer must not wake the renderer ten times a second.
            const shown = try self.label(points[0..len], end + cw, edge, if (failed) r.chrome.failure else if (d.running) r.chrome.muted else r.chrome.success, true);
            self.content.ticking = d.running and shown;
        }
    }
};

test "IME controls consume byte offsets but not columns, including C1 sequences" {
    var r: Render = .{};
    defer r.deinit();
    const layout = try r.preeditRun("a\u{85}\u{9b}界\n\x7fb", .{ 5, 10 }, 4);
    try std.testing.expectEqual(PreeditLayout{ .width = 4, .first = 1, .end = 3, .hidden = false }, layout);
    try std.testing.expectEqualSlices(u32, &.{ 'a', '界', 'b' }, r.points.items);
}

test "preedit keeps wide accents and joiners together and clips entire clusters" {
    var r: Render = .{};
    defer r.deinit();
    const text = "界\u{301}👩\u{200d}💻a中";
    const layout = try r.preeditRun(text, .{ 12, 5 }, 6);
    try std.testing.expectEqual(PreeditLayout{ .width = 5, .first = 2, .end = 4, .hidden = false }, layout);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 2, 2, 2, 4 }, r.columns.items);
    try std.testing.expectEqualSlices(u32, &.{ '界', 0x301, 0x1f469, 0x200d, 0x1f4bb, 'a' }, r.points.items);
}

test "preedit hides the caret on request and snaps offsets inside wide clusters" {
    var r: Render = .{};
    defer r.deinit();
    const Case = struct { cursor: [2]i32, first: u16, end: u16, hidden: bool = false };
    for ([_]Case{
        .{ .cursor = .{ -1, -1 }, .first = 0, .end = 0, .hidden = true },
        .{ .cursor = .{ 4, 4 }, .first = 1, .end = 1 },
        .{ .cursor = .{ 4, 6 }, .first = 1, .end = 3 },
        .{ .cursor = .{ 6, 6 }, .first = 3, .end = 3 },
    }) |case| {
        r.points.clearRetainingCapacity();
        r.columns.clearRetainingCapacity();
        const layout = try r.preeditRun("a界\u{301}中", case.cursor, 4);
        try std.testing.expectEqual(PreeditLayout{ .width = 3, .first = case.first, .end = case.end, .hidden = case.hidden }, layout);
    }
}

test "oversized composition follows a selected suffix or trailing caret without splitting wide accents" {
    var r: Render = .{};
    defer r.deinit();
    const text = "a界\u{301}中";
    const selection = try r.preeditRun(text, .{ 6, 9 }, 4);
    try std.testing.expectEqual(PreeditLayout{ .skip = 1, .width = 4, .first = 2, .end = 4, .hidden = false }, selection);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 2 }, r.columns.items[selection.skip..]);
    try std.testing.expectEqualSlices(u32, &.{ '界', 0x301, '中' }, r.points.items[selection.skip..]);
    r.points.clearRetainingCapacity();
    r.columns.clearRetainingCapacity();
    const caret = try r.preeditRun(text, .{ 9, 9 }, 3);
    try std.testing.expectEqual(PreeditLayout{ .skip = 3, .width = 2, .first = 2, .end = 2, .hidden = false }, caret);
    try std.testing.expectEqualSlices(u32, &.{'中'}, r.points.items[caret.skip..]);
}

test "scrolling a wide preedit prefix reveals the following cluster in the spare cell" {
    var r: Render = .{};
    defer r.deinit();
    for ([_][2]i32{ .{ 6, 6 }, .{ 6, 5 }, .{ 5, 6 } }) |cursor| {
        r.points.clearRetainingCapacity();
        r.columns.clearRetainingCapacity();
        const layout = try r.preeditRun("界abcd\u{301}e", cursor, 4);
        try std.testing.expectEqual(4, layout.width);
        try std.testing.expectEqual(@as(u16, if (cursor[0] == cursor[1]) 3 else 2), layout.first);
        try std.testing.expectEqual(3, layout.end);
        try std.testing.expectEqualSlices(u32, &.{ 'a', 'b', 'c', 'd', 0x301 }, r.points.items[layout.skip..]);
        try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 3, 3 }, r.columns.items[layout.skip..]);
    }
}

test "style reuse never crosses role, page, or combining text boundaries" {
    var t: Terminal = undefined;
    try t.initConfigured(64, 9, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07echo\r\n\x1b]133;C\x07A\u{301}\r\nB\u{308}\r\n\x1b[31mred\r\n\x1b[0m\x1b]133;D;0\x07\x1b]133;A\x07$ ");
    try t.frame();
    var other: Terminal = undefined;
    try other.init(64, 9);
    defer other.deinit();
    try other.write("\x1b[32mgreen");
    try other.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    for ([_]usize{ 0, 2, 3, 4, 5 }) |i| {
        const line = t.lines.items[i];
        const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
        try std.testing.expectEqual(t.paint(line, line.first).fg, text.fg);
        if (i == 3) try std.testing.expectEqualSlices(u32, &.{ 'A', 0x301 }, text.points);
        if (i == 4) try std.testing.expectEqualSlices(u32, &.{ 'B', 0x308 }, text.points);
    }
    var green_line = other.lines.items[0];
    green_line.role = .output;
    const changed = try Snapshot.capture(&styles, frame.allocator(), &other, green_line, .{}, "");
    try std.testing.expectEqual(other.paint(green_line, 0).fg, changed.text.fg);
    try std.testing.expect(changed.text.fg != t.paint(t.lines.items[5], 0).fg);
}

test "truecolor tag collisions never borrow ink across a dense row" {
    var t: Terminal = undefined;
    try t.init(384, 5);
    defer t.deinit();
    var buf: [48]u8 = undefined;
    for (0..320) |i| try t.write(try std.fmt.bufPrint(&buf, "\x1b[38;2;{d};{d};17mX", .{ i / 128, i % 128 }));
    try t.write("\x1b[38;2;0;0;17mY\x1b[38;2;2;0;17mZ");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const line = t.lines.items[0];
    const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
    try std.testing.expectEqual(321, text.prefix.len);
    for (text.prefix, 0..) |run, col| try std.testing.expectEqual(t.paint(line, @intCast(col)).fg, run.fg);
    try std.testing.expectEqual(t.paint(line, 321).fg, text.fg);
}

test "dense glyph batches preserve columns across boxes, CJK, styled gaps and the scalar tail" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(80, 4);
    defer t.deinit();
    try t.write("\x1b[31mABC─DEFGHIJKLMNOP  界中本語甲乙丙丁B\x1b[1mαβγδεζηθΩ abcde█efghijk");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
    try std.testing.expectEqual(2, text.boxes.len);
    var i: usize = 0;
    for (line.pin.cells(.all), 0..) |cell, col| {
        const cp = cell.codepoint();
        if (cp <= ' ' or cp == '─' or cp == '█') continue;
        try std.testing.expectEqual(cp, text.points[i]);
        try std.testing.expectEqual(col, text.cols[i]);
        i += 1;
    }
    try std.testing.expectEqual(i, text.points.len);
    try std.testing.expectEqual(1, text.style);
}

test "cursor remains visible against adjacent truecolor fills and block edges" {
    var t: Terminal = undefined;
    try t.init(28, 5);
    defer t.deinit();
    try t.write("\x1b]12;#92bcff\x07\x1b[48;2;145;188;255mX \x1b[0;38;2;146;189;255m█▌▄\x1b[0m\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const line = t.lines.items[0];
    var cursor = t.cursor;
    inline for (.{ .block, .hollow, .bar, .underline, .bar, .underline }, .{ 0, 1, 2, 2, 3, 4 }) |kind, col| {
        cursor.style = kind;
        cursor.col = col;
        const ink = t.paint(line, col);
        const under: vt.color.RGB = @bitCast(@as(u24, @truncate(if (col < 2) ink.bg else ink.fg)));
        const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor }, "");
        const actual: vt.color.RGB = @bitCast(@as(u24, @truncate(snap.cursor_color)));
        try std.testing.expect(actual.contrast(under) >= 3);
    }
}

test "a near match to the selection cannot hide dragged boxes or their caret" {
    var t: Terminal = undefined;
    try t.init(24, 4);
    defer t.deinit();
    t.selection_background = 0xff845334;
    try t.write("\x1b[38;2;53;83;132m█▌──█\x1b[0m\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const line = t.lines.items[0];
    var cursor = t.cursor;
    cursor.style = .bar;
    cursor.color = 0xffffffff;
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor, .selection = .{ .end = 5 } }, "");
    const original = t.paint(line, 0).fg;
    const fill = snap.text.bands[0].bg;
    try std.testing.expect(Chrome.fits(Chrome.level(fill), Chrome.level(original), 3));
    try std.testing.expect(Chrome.fits(Chrome.level(fill), Chrome.level(snap.cursor_color), 3));
    try std.testing.expectEqual(4, snap.text.boxes.len);
    for (snap.text.boxes) |box| try std.testing.expect(Chrome.fits(Chrome.level(box.fg), Chrome.level(t.selection_background), 3));
}

test "a configured cursor matching the selection remains visible over highlighted text" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(20, 5);
    defer t.deinit();
    try t.write("\x1b[44mstatus\r");
    try t.frame();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cursor = t.cursor;
    cursor.color = selected;
    cursor.style = .hollow;
    const line = t.lines.items[0];
    const highlight = try Snapshot.capture(&styles, arena.allocator(), &t, line, .{ .cursor = cursor, .selection = .{ .end = 6 } }, "");
    try std.testing.expect(highlight.cursor_color != highlight.text.bands[0].bg);
    const normal = try Snapshot.capture(&styles, arena.allocator(), &t, line, .{ .cursor = cursor, .selection = .{ .first = 1, .end = 6 } }, "");
    try std.testing.expectEqual(selected, normal.cursor_color);
}

test "selection remains distinct on neighboring truecolors without changing copied text" {
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    t.selection_background = 0xff845334;
    try t.write("\x1b[48;2;53;83;132;38;2;175;211;255mitem\x1b[0;38;2;53;84;132m note\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const line = t.lines.items[0];
    var drag = Selection.start(line, 1);
    drag.extend(t.lines.items, 0, 7);
    const span = drag.resolve(t.lines.items).?.span(0, line);
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = span }, "");
    const text = snap.text;
    try std.testing.expectEqual(t.paint(line, 0).fg, text.prefix[0].fg);
    try std.testing.expectEqual(t.paint(line, 8).fg, text.fg);
    for ([_]u16{ 1, 5 }, 1..) |col, i| {
        const band = text.bands[i];
        const fill: vt.color.RGB = @bitCast(@as(u24, @truncate(band.bg)));
        const old: vt.color.RGB = @bitCast(@as(u24, @truncate(t.paint(line, col).bg)));
        const ink: vt.color.RGB = @bitCast(@as(u24, @truncate(text.prefix[i].fg)));
        try std.testing.expect(fill.contrast(old) >= 1.6);
        try std.testing.expect(fill.contrast(ink) >= 4.5);
    }
    const copied = (try drag.text(&t)).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("tem not", copied);
}

test "selection contrasts with matching SGR backgrounds, colored erases and OSC 11 padding" {
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    const matching = 0xff845334;
    t.selection_background = matching;
    try t.write("\x1b[48;2;52;83;132;38;2;126;71;109mabc\x1b[3X\x1b[0m\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const line = t.lines.items[0];
    try std.testing.expectEqual(matching, t.paint(line, 0).bg);
    var cursor = t.cursor;
    cursor.style = .bar;
    cursor.color = t.paint(line, 0).fg;
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .end = 6 }, .cursor = cursor }, "");
    const band = snap.text.bands[0];
    try std.testing.expectEqual(6, band.end);
    try std.testing.expect(band.bg != matching and band.bg != snap.text.fg and band.bg != snap.cursor_color);
    try t.write("\x1b]11;#345384\x07\x1b[2J\x1b[H");
    try t.frame();
    try std.testing.expectEqual(matching, t.background);
    styles = .{};
    const blank = try Snapshot.capture(&styles, frame.allocator(), &t, t.lines.items[0], .{ .selection = .{ .end = 9 }, .cursor = cursor }, "");
    try std.testing.expectEqual(9, blank.text.bands[0].end);
    try std.testing.expect(blank.text.bands[0].bg != t.background and blank.text.bands[0].bg != blank.cursor_color);
}

test "opaque block graphics cannot hide the caret or a drag through adjacent half blocks" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(32, 4);
    defer t.deinit();
    try t.write("\x1b[44;31m██▀██▀██▀██\x1b[8m█\x1b[0m\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const paint = t.paint(line, 0);
    var cursor = t.cursor;
    cursor.color = paint.fg;
    inline for (.{ .hollow, .bar, .underline, .block }) |kind| {
        cursor.style = kind;
        const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor }, "");
        try std.testing.expect(snap.cursor_color != paint.fg);
        try std.testing.expectEqual(if (kind == .block) snap.cursor_color else paint.fg, snap.text.bands[0].bg);
        try std.testing.expectEqual(paint.bg, snap.text.bands[snap.text.bands.len - 1].bg);
    }
    const highlight = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .first = 1, .end = 11 } }, "");
    try std.testing.expectEqual(selected, highlight.text.bands[1].bg);
    try std.testing.expectEqual(11, highlight.text.bands[1].end);
    try std.testing.expectEqual(3, highlight.text.boxes.len);
    for (highlight.text.boxes, 0..) |box, i| {
        try std.testing.expectEqual('▀', box.cp);
        try std.testing.expectEqual(2 + 3 * i, box.col);
    }
}

test "bar and underline contrast follows the occupied edge through selection and conceal" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(24, 4);
    defer t.deinit();
    try t.write("\x1b[44;31m▌▄▛▟▙▐▀\x1b[8m▌▄\x1b[0m\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    var cursor = t.cursor;
    cursor.color = t.paint(line, 0).fg;
    for ([_]u8{ 1, 2, 1, 2, 3, 0, 0, 0, 0 }, 0..) |edges, col| {
        cursor.col = @intCast(col);
        inline for (.{ .bar, .underline }, .{ 1, 2 }) |kind, edge| {
            cursor.style = kind;
            for ([_]u16{ 0, 9 }) |end| {
                const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor, .selection = .{ .end = end } }, "");
                try std.testing.expectEqual(edges & edge != 0, snap.cursor_color != cursor.color);
            }
        }
    }
}

test "cursors contrast with blended shades and a block replaces rather than reblends the shade" {
    var t: Terminal = undefined;
    try t.init(24, 4);
    defer t.deinit();
    try t.write("\x1b[38;2;255;255;255;48;2;0;0;0m░▒▓\x1b[8m▒\x1b[0m\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const line = t.lines.items[0];
    var cursor = t.cursor;
    for ([_]u32{ 0xff404040, 0xff808080, 0xffbfbfbf }, 0..) |blend, col| {
        cursor.color = blend;
        cursor.col = @intCast(col);
        inline for (.{ .bar, .underline, .hollow, .block }) |kind| {
            cursor.style = kind;
            const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor }, "");
            try std.testing.expect(Chrome.fits(Chrome.level(blend), Chrome.level(snap.cursor_color), 3));
            if (kind == .block) {
                try std.testing.expectEqual(2, snap.text.boxes.len);
                for (snap.text.boxes) |box| try std.testing.expect(box.col != col);
            }
        }
    }
    cursor.style = .bar;
    cursor.col = 1;
    t.selection_background = 0xff845334;
    cursor.color = 0xffc2a99a; // Half white over the selection fill.
    const selected_shade = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor, .selection = .{ .end = 3 } }, "");
    try std.testing.expect(Chrome.fits(Chrome.level(cursor.color), Chrome.level(selected_shade.cursor_color), 3));
    cursor.col = 3;
    cursor.color = 0xff808080;
    const concealed = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor }, "");
    try std.testing.expectEqual(cursor.color, concealed.cursor_color);
}

test "a dark block cursor on a light SGR fill cannot erase a box rule" {
    var t: Terminal = undefined;
    try t.init(24, 4);
    defer t.deinit();
    try t.write("\x1b]11;#101010\x07\x1b[48;2;255;255;255m─\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    var cursor = t.cursor;
    cursor.style = .block;
    cursor.color = 0xff111111;
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, t.lines.items[0], .{ .cursor = cursor }, "");
    try std.testing.expectEqual(cursor.color, snap.cursor_color);
    try std.testing.expect(Chrome.fits(Chrome.level(snap.cursor_color), Chrome.level(snap.text.boxes[0].fg), 3));
}

test "block cursor cannot paint past the clipped half of a wide cell" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.initConfigured(12, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07go\r\n\x1b]133;C\x07x界\x1b[3G\x1b]133;D;0\x07");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[3];
    try std.testing.expectEqual(2, line.limit);
    var cursor = t.cursor;
    cursor.style = .block;
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor }, "");
    try std.testing.expectEqual(2, snap.text.bands[0].end);
    try std.testing.expect(!snap.cursor_wide);
}

test "compact snapshots preserve gaps, colored erases, selection and the trailing cursor" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(80, 8);
    defer t.deinit();
    try t.write("A  B\r\n\x1b[44m\x1b[K");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const arena = frame.allocator();
    const first = t.lines.items[0];
    const compact = try Snapshot.capture(&styles, arena, &t, first, .{}, "");
    try std.testing.expectEqualSlices(u32, &.{ 'A', 'B' }, compact.text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 3 }, compact.text.cols);
    const erased = try Snapshot.capture(&styles, arena, &t, t.lines.items[1], .{}, "");
    const band = erased.text.bands[0];
    try std.testing.expectEqual(0, band.first);
    try std.testing.expectEqual(80, band.end);
    try std.testing.expect(band.bg != t.background);
    try std.testing.expectEqual(0, erased.text.points.len);
    var d: Decoration = .{ .selection = .{ .end = 31 } };
    const selection = try Snapshot.capture(&styles, arena, &t, first, d, "");
    try std.testing.expectEqual(31, selection.text.bands[0].end);
    try std.testing.expectEqual(selected, selection.text.bands[0].bg);
    d.cursor = t.cursor;
    d.cursor.?.style = .block;
    d.cursor.?.col = 69;
    const with_cursor = try Snapshot.capture(&styles, arena, &t, first, d, "");
    try std.testing.expectEqual(69, with_cursor.text.bands[1].first);
    try std.testing.expectEqual(70, with_cursor.text.bands[1].end);
    try std.testing.expectEqual(with_cursor.cursor_color, with_cursor.text.bands[1].bg);
}

test "packed background fills stop at both palette and RGB transitions" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(56, 6);
    defer t.deinit();
    try t.write("\x1b[41m\x1b[16X\x1b[17G\x1b[42m\x1b[16X\x1b[33G\x1b[48;2;5;7;9m\x1b[K");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "");
    const bands = snap.text.bands;
    try std.testing.expectEqual(3, bands.len);
    try std.testing.expect(bands[0].bg != bands[1].bg and bands[1].bg != bands[2].bg);
    var col: u16 = 0;
    for (bands) |band| {
        try std.testing.expectEqual(col, band.first);
        while (col < band.end) : (col += 1) try std.testing.expectEqual(t.paint(line, col).bg, band.bg);
    }
    try std.testing.expectEqual(t.cols, col);
}

test "compact Unicode preserves terminal advances, bold italic and concealed text" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    try t.write("\x1b[1;3;32mA 界α\x1b[0m\r\n\x1b[8mhidden\x1b[0m");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
    try std.testing.expectEqual(3, text.style);
    try std.testing.expectEqual(5, text.end);
    try std.testing.expectEqualSlices(u32, &.{ 'A', '界', 'α' }, text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 2, 4 }, text.cols);
    try std.testing.expectEqual(t.paint(line, 0).fg, text.fg);
    const hidden = try Snapshot.capture(&styles, frame.allocator(), &t, t.lines.items[1], .{}, "");
    try std.testing.expectEqual(0, hidden.text.points.len);
}

test "a drag through sparse padding preserves marked spaces and ends the last underline before the margin" {
    var t: Terminal = undefined;
    try t.init(128, 4);
    defer t.deinit();
    const indent: [24]u8 = @splat(' ');
    try t.write(indent ++ " \u{301}界\u{302}A\x1b[73G─┐\x1b[4mZ\x1b[0m\x1b[121G");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    var cursor = t.cursor;
    cursor.style = .block;
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, t.lines.items[0], .{
        .selection = .{ .first = 12, .end = 110 },
        .cursor = cursor,
    }, "");
    const text = snap.text;
    try std.testing.expectEqualSlices(u32, &.{ ' ', 0x301, '界', 0x302, 'A', 'Z' }, text.points);
    try std.testing.expectEqualSlices(u16, &.{ 24, 24, 25, 25, 27, 74 }, text.cols);
    try std.testing.expectEqual(72, text.boxes[0].col);
    try std.testing.expectEqual(73, text.boxes[1].col);
    try std.testing.expectEqual(4, text.bands.len);
    try std.testing.expectEqual(12, text.bands[0].first);
    try std.testing.expectEqual(74, text.bands[1].first);
    try std.testing.expectEqual(75, text.bands[1].end);
    try std.testing.expectEqual(1, text.bands[1].underline);
    try std.testing.expectEqual(0, text.bands[2].underline);
    try std.testing.expectEqual(110, text.bands[2].end);
    try std.testing.expectEqual(120, text.bands[3].first);
    try std.testing.expectEqual(121, text.bands[3].end);
}

test "ANSI spans preserve colors, gaps, wide advances and a later conceal boundary" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    try t.write("\x1b[31mred\x1b[32m  \x1b[1;34m界B\x1b[0mX\r\nvisible\x1b[8msecret");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
    try std.testing.expectEqualSlices(u32, &.{ 'r', 'e', 'd', '界', 'B', 'X' }, text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 5, 7, 8 }, text.cols);
    try std.testing.expectEqualSlices(Snapshot.Run, &.{
        .{ .fg = t.paint(line, 0).fg, .style = 0, .end = 3 },
        .{ .fg = t.paint(line, 5).fg, .style = 1, .end = 5 },
    }, text.prefix);
    try std.testing.expectEqual(t.paint(line, 8).fg, text.fg);
    const hidden = try Snapshot.capture(&styles, frame.allocator(), &t, t.lines.items[1], .{}, "");
    try std.testing.expectEqualSlices(u32, &.{ 'v', 'i', 's', 'i', 'b', 'l', 'e' }, hidden.text.points);
}

test "repeated ANSI runs do not retain overlay colors, marks or concealed glyphs" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(72, 5);
    defer t.deinit();
    for (0..9) |_| try t.write("\x1b[31mA\x1b[32mB\x1b[31m界\x1b[8mX\x1b[28mC\u{301}");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .first = 6, .end = 12 } }, "");
    try std.testing.expectEqual(1, snap.text.bands.len);
    try std.testing.expectEqual(6, snap.text.bands[0].first);
    try std.testing.expectEqual(12, snap.text.bands[0].end);
    for (0..9) |i| {
        const base: u16 = @intCast(i * 6);
        try std.testing.expectEqualSlices(u32, &.{ 'A', 'B', '界', 'C', 0x301 }, snap.text.points[i * 5 ..][0..5]);
        try std.testing.expectEqualSlices(u16, &.{ base, base + 1, base + 2, base + 5, base + 5 }, snap.text.cols[i * 5 ..][0..5]);
    }
}

test "a row style shared by marks and plain gaps never reuses a grapheme payload" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(48, 5);
    defer t.deinit();
    try t.write("\x1b[4;31ma\u{301}   b\u{302}      C\u{303}XYZ\x1b[8mD\u{301}\x1b[28mE");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .first = 2, .end = 7 } }, "");
    try std.testing.expectEqualSlices(u32, &.{ 'a', 0x301, 'b', 0x302, 'C', 0x303, 'X', 'Y', 'Z', 'E' }, snap.text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 4, 4, 11, 11, 12, 13, 14, 16 }, snap.text.cols);
    try std.testing.expectEqual(2, snap.text.bands[1].first);
    try std.testing.expectEqual(7, snap.text.bands[1].end);
    try std.testing.expectEqual(selected, snap.text.bands[1].bg);
}

test "styled snapshots reuse ink without exposing hidden runs or losing wide cells" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(30, 6);
    defer t.deinit();
    // Keep the indexed ink readable on both fills so selection can reuse it.
    try t.write("\x1b]4;2;#004020\x07\x1b[32mAB中x\x1b[8msecret\x1b[0mQ\x1b[41m\x1b[K");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const compact = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
    try std.testing.expectEqualSlices(u32, &.{ 'A', 'B', '中', 'x', 'Q' }, compact.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 2, 4, 11 }, compact.cols);
    try std.testing.expectEqual(12, compact.bands[0].first);
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .end = 4 } }, "");
    try std.testing.expectEqualSlices(u32, compact.points, snap.text.points);
    try std.testing.expectEqualSlices(u16, compact.cols, snap.text.cols);
    try std.testing.expectEqual(selected, snap.text.bands[0].bg);
    try std.testing.expectEqual(4, snap.text.bands[0].end);
    for (snap.text.cols, snap.text.points, 0..) |col, cp, i| {
        const p = t.paint(line, col);
        const cell = line.pin.cells(.all)[col];
        try std.testing.expect(!p.invisible);
        try std.testing.expectEqual(cell.codepoint(), cp);
        const fg = if (i < snap.text.prefix[0].end) snap.text.prefix[0].fg else snap.text.fg;
        try std.testing.expectEqual(p.fg, fg);
        try std.testing.expectEqual(col == 2, cell.wide == .wide);
    }
    try std.testing.expectEqual(t.paint(line, 12).bg, snap.text.bands[1].bg);
    try std.testing.expectEqual(t.cols, snap.text.bands[1].end);
}

test "strokes, boxes and accents preserve style, span and selection boundaries" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    try t.write("\x1b[1;3;4;9;53;58;2;15;65;85;44mA界\u{301}─B\x1b[0mZ");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .first = 1, .end = 3 } }, "");
    const text = snap.text;
    try std.testing.expectEqualSlices(u32, &.{ 'A', '界', 0x301, 'B', 'Z' }, text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 1, 4, 5 }, text.cols);
    try std.testing.expectEqual(3, text.prefix[0].style);
    try std.testing.expectEqual(3, text.boxes[0].col);
    try std.testing.expectEqual('─', text.boxes[0].cp);
    var col: u16 = 0;
    for (text.bands) |band| {
        const p = t.paint(line, band.first);
        try std.testing.expectEqual(col, band.first);
        try std.testing.expectEqual(if (col == 1) selected else p.bg, band.bg);
        try std.testing.expectEqual(p.fg, band.fg);
        try std.testing.expectEqual(p.underline_color.?, band.underline_color);
        try std.testing.expectEqual(1, band.underline);
        try std.testing.expect(band.strike and band.overline);
        col = band.end;
    }
    try std.testing.expectEqual(5, col);
}

test "block cursor changes inherited underline ink but preserves explicit SGR 58" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(20, 6);
    defer t.deinit();
    try t.write("\x1b[4;31mA\x1b[58;5;1mB\r");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    var cursor = t.cursor;
    cursor.style = .block;
    cursor.color = t.paint(line, 0).fg;
    for (0..2) |col| {
        cursor.col = @intCast(col);
        const snap = try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .cursor = cursor }, "");
        const band = snap.text.bands[col];
        try std.testing.expectEqual(cursor.color, band.bg);
        try std.testing.expectEqual(t.background, band.fg);
        try std.testing.expectEqual(if (col == 0) band.fg else cursor.color, band.underline_color);
    }
}

test "coalesced ANSI spans keep marked spaces and boxes at every vector boundary" {
    var t: Terminal = undefined;
    try t.init(64, 12);
    defer t.deinit();
    for (0..8) |lane| {
        if (lane != 0) try t.write("\r\n");
        try t.write("\x1b[0;31m");
        try t.write("ABCDEFG"[0..lane]);
        try t.write(" \u{301}界\u{302}─\u{300}─abcde fg \x1b[8me\u{301}\x1b[0;41m\x1b[2X\x1b[2C\x1b[0;32mZ");
    }
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    for (t.lines.items[0..8], 0..) |line, lane| {
        const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
        try std.testing.expectEqualSlices(u32, &.{ ' ', 0x301, '界', 0x302, '─', 0x300, 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'Z' }, text.points[lane..]);
        try std.testing.expectEqual(1, text.boxes.len);
        try std.testing.expectEqual(lane + 4, text.boxes[0].col);
        try std.testing.expectEqual(lane + 13, text.prefix[0].end);
        try std.testing.expectEqual(t.paint(line, 0).fg, text.prefix[0].fg);
        try std.testing.expectEqual(lane + 15, text.bands[0].first);
        try std.testing.expectEqual(lane + 17, text.bands[0].end);
        for ([_]u16{ 0, 0, 1, 1, 3, 3, 5, 6, 7, 8, 9, 11, 12, 17 }, text.cols[lane..]) |offset, col| {
            try std.testing.expectEqual(lane + offset, col);
        }
    }
}

test "adjacent accent stacks keep their own marks, overlay and trailing dense text" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(48, 5);
    defer t.deinit();
    try t.write("\x1b[34;4ma\u{301}b\u{308}\u{323}c\u{300}d\u{301}界\u{302}\x1b[0m0123456789");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{ .selection = .{ .first = 1, .end = 4 } }, "")).text;
    try std.testing.expectEqualSlices(u32, &.{ 'a', 0x301, 'b', 0x308, 0x323, 'c', 0x300, 'd', 0x301, '界', 0x302, '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' }, text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 1, 1, 1, 2, 2, 3, 3, 4, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, text.cols);
    try std.testing.expectEqual(selected, text.bands[1].bg);
    try std.testing.expectEqual(1, text.bands[1].first);
    try std.testing.expectEqual(4, text.bands[1].end);
    try std.testing.expectEqual(6, text.bands[2].end);
}

test "projected clusters preserve order across a clipped start, hidden runs, overlays and fresh ink" {
    var t: Terminal = undefined;
    try t.initConfigured(44, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const split = "\x1b]133;A\x07$ \x1b]133;B\x07cmd\x1b]133;C\x07";
    try t.write(split ++ "a\u{301}\x1b[8mb\u{303}c\u{327}\x1b[0md\u{308}\u{301}界\u{302}n\u{300}");
    try t.frameForCopy();
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var styles: Snapshot.Styles = .{};
    const overlay: Decoration = .{ .selection = .{ .first = 2, .end = 4 } };
    const line = t.lines.items[3];
    const first = (try Snapshot.capture(&styles, frame.allocator(), &t, line, overlay, "")).text;
    try std.testing.expectEqualSlices(u32, &.{ 'a', 0x301, 'd', 0x308, 0x301, '界', 0x302, 'n', 0x300 }, first.points);
    try t.write("\x1b[6Ga\u{308}\u{301}\x1b[9Gd\u{301}");
    try t.frame();
    try std.testing.expect(t.lines.items[3].fingerprint != line.fingerprint);
    const updated = (try Snapshot.capture(&styles, frame.allocator(), &t, t.lines.items[3], overlay, "")).text;
    try std.testing.expectEqualSlices(u32, &.{ 'a', 0x308, 0x301, 'd', 0x301, '界', 0x302, 'n', 0x300 }, updated.points);
}

test "colored graphemes and changing foregrounds share uninterrupted background runs" {
    var styles: Snapshot.Styles = .{};
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    try t.write("\x1b[44mA界\u{301}\x1b[31mB\x1b[9mC\x1b[32mD\x1b[29mE\x1b[0m \x1b[44mF");
    try t.frame();
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    const line = t.lines.items[0];
    const text = (try Snapshot.capture(&styles, frame.allocator(), &t, line, .{}, "")).text;
    try std.testing.expectEqual(5, text.bands.len);
    try std.testing.expectEqual(4, text.bands[0].end);
    try std.testing.expectEqual(8, text.bands[4].first);
    for (text.bands[1..3]) |band| {
        try std.testing.expect(band.strike);
        try std.testing.expectEqual(t.paint(line, band.first).fg, band.fg);
    }
}

test "sparse graphemes survive grid changes and a cursor on a wide tail covers the base" {
    var t: Terminal = undefined;
    try t.init(10, 4);
    defer t.deinit();
    try t.write("\x1b[?1049he\u{301} 界\u{302} \x1b[8ma\u{303}\x1b[0m\x1b[1;4H");
    var r: Render = .{};
    defer r.deinit();
    var a: Atlas = .{};
    defer a.deinit();
    a.begin();
    var ui: Overlay = .{};
    try r.capture(&a, &t, &ui, true);
    const snap = r.visible.items[0].rebuild.?;
    try std.testing.expectEqual(2, snap.ink.decoration.cursor.?.col);
    try std.testing.expectEqual(r.grid.left + 2 * r.grid.cw, r.caret.?.x);
    try t.write("\x1b[2J");
    try std.testing.expect(snap.cursor_wide);
    try std.testing.expectEqualSlices(u32, &.{ 'e', 0x301, '界', 0x302 }, snap.text.points);
    try std.testing.expectEqualSlices(u16, &.{ 0, 0, 2, 2 }, snap.text.cols);
    try std.testing.expectEqual(2, snap.text.bands[0].first);
    try std.testing.expectEqual(4, snap.text.bands[0].end);
}

fn testFrame(self: *Render, shared: *Shared, t: *Terminal, ui: *Overlay, invalidate: bool) !void {
    shared.atlas.begin();
    defer shared.atlas.finishUploads(&shared.font);
    if (self.settings_dirty) try self.measure(&shared.font, self.extent.?);
    try self.capture(&shared.atlas, t, ui, invalidate);
    if (!self.skipped) try self.compose(shared);
}

fn waitForTestInk(self: *Render, shared: *Shared, t: *Terminal, ui: *Overlay) !void {
    while (self.needs_font) {
        try shared.font.waitReady();
        try self.testFrame(shared, t, ui, false);
    }
}

test "repeated glyphs retain per-run offsets, baseline clipping, tint and page dependencies" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    shared.atlas.begin();
    defer shared.atlas.finishUploads(&shared.font);
    const m = try shared.font.metrics(16);
    var r: Render = .{ .grid = .{ .cw = m.cw, .ch = m.ch } };
    defer r.deinit();
    var spans: Spans = .{ .share = false };
    var content: Content = .{ .ink = undefined };
    defer content.quads.deinit(alloc);
    const painter: Painter = .{ .render = &r, .shared = &shared, .spans = &spans, .content = &content, .shapes = .{ .quads = &content.quads } };
    const base = (try shared.font.shape(16, 0, &.{'X'}, &.{0}))[0];
    var shifted = base;
    shifted.x += 2;
    shifted.col = 1;
    var above = base;
    above.y -= @intCast(2 * @as(i32, m.ch));
    var next: Atlas.Use = .{};
    const accent = (Chrome{}).command;
    const green = (Chrome{}).success;
    try painter.emit(m, 20, accent, &.{base}, &content.residency, &.{});
    var pages: [1]u16 = undefined;
    try painter.emit(m, 20, green, &.{ above, shifted }, &next, &pages);
    try std.testing.expect(next.pages.isSet(pages[0]));
    try std.testing.expectEqual(2, content.quads.items.len);
    const a = content.quads.items[0];
    const b = content.quads.items[1];
    try std.testing.expectEqual(@as(i32, a.x) + m.cw + 2, b.x);
    try std.testing.expectEqual(a.tex, b.tex);
    try std.testing.expectEqual(green, b.color);
    try std.testing.expectEqual(1, next.pages.count());
    try std.testing.expectEqual(content.residency.pages, next.pages);
}

test "same-size reload repopulates atlas ink and keeps explicit canvas-colored tiles opaque" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 640, .height = 480, .scale = 120 } };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(12, 4);
    defer t.deinit();
    try t.write("\x1b]11;#10151e\x07\x1b[?1049h\x1b[?25lA\r\n \x1b[48;2;16;21;30m \x1b[0m \x1b[38;2;16;21;30;41m▀\x1b[0m");
    r.applySettings(&defaults);
    try r.testFrame(&shared, &t, &ui, false);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.skipped);
    const version = r.rows.items[0].version;
    shared.resetAtlas();
    r.applySettings(&defaults);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(!r.skipped and shared.atlas.last_recycle > version);
    try std.testing.expect(r.rows.items[0].version > version and shared.atlas.entries.count() != 0);
    const opaque_version = r.rows.items[1].version;
    r.applySettings(&.{ .background_opacity = 0.5 });
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(!r.skipped and r.rows.items[1].version > opaque_version);
    const quads = r.rows.items[1].quads;
    try std.testing.expectEqual(3, quads.len);
    try std.testing.expectEqual(@as(i32, r.grid.left) + r.grid.cw, quads[0].x);
    try std.testing.expectEqual(r.grid.cw, quads[0].w);
    try std.testing.expectEqual(t.background, quads[0].color);
    try std.testing.expectEqual(@as(i32, r.grid.left) + 3 * r.grid.cw, quads[2].x);
    try std.testing.expectEqual(r.grid.ch / 2, quads[2].h);
    try std.testing.expectEqual(t.background, quads[2].color);
}

test "configured selection applies to a drag and selected IME clusters without losing contrast" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 640, .height = 480, .scale = 120 } };
    defer r.deinit();
    var t: Terminal = undefined;
    try t.init(12, 4);
    defer t.deinit();
    try t.write("\x1b[?1049hA\r\n");
    try t.frame();
    var ui: Overlay = .{ .selection = Selection.start(t.lines.items[0], 0), .preedit_cursor = .{ 1, 2 }, .preedit_version = 1 };
    defer ui.preedit.deinit(alloc);
    try ui.preedit.appendSlice(alloc, "ABC");
    ui.selection.?.extend(t.lines.items, 0, 1);
    r.applySettings(&defaults);
    try r.testFrame(&shared, &t, &ui, false);
    const settings: Settings = .{ .selection_background = 0x102b46, .window_padding_x = 0, .font_size = 24 };
    t.applySettings(&defaults, &settings);
    r.applySettings(&settings);
    try r.testFrame(&shared, &t, &ui, false);
    const m = try shared.font.metrics(24);
    try std.testing.expectEqual(8, r.caret.?.x - m.cw);
    // Drag endpoints include both columns; IME byte ranges are half-open.
    for (r.rows.items[0..2], 0..) |row, i| {
        const x: i32 = if (i == 0) 8 else 8 + m.cw;
        const width = if (i == 0) 2 * m.cw else m.cw;
        var fill = false;
        var readable = false;
        for (row.quads) |q| {
            if (q.tex.kind == .solid and q.color == 0xff462b10 and q.x == x and q.w == width) fill = true;
            if (q.tex.kind == .mask and q.color == 0xffffffff) readable = true;
        }
        try std.testing.expect(fill and readable);
    }
}

test "plain background bands retain every boundary without painting canvas gaps" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 500, .height = 300, .scale = 120 }, .grid = .{ .cw = 7, .ch = 17 } };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(64, 4);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?25l\x1b[44m  \x1b[31m  \x1b[0m \x1b[41m \x1b[42m \x1b[0m \x1b[45m\x1b[K");
    try r.testFrame(&shared, &t, &ui, true);
    for (0..t.cols) |col| {
        const x = r.grid.left + col * r.grid.cw;
        const expected = t.paint(t.lines.items[0], @intCast(col)).bg;
        var fill: ?u32 = null;
        for (r.rows.items[0].quads) |q| {
            if (x < q.x or x >= @as(i32, q.x) + q.w) continue;
            try std.testing.expectEqual(null, fill);
            try std.testing.expectEqual(0, q.y);
            try std.testing.expectEqual(r.grid.ch, q.h);
            fill = q.color;
        }
        try std.testing.expectEqual(expected, fill orelse t.background);
    }
}

test "two-color ANSI tiles meet at an odd-height boundary without overpainting either half" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 400, .height = 300, .scale = 120 }, .grid = .{ .cw = 3, .ch = 5 } };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(16, 4);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?25l\x1b[31;44m▀▀\x1b[32m▄▄\x1b[34m▀\x1b[33;45m▀▄▀▄");
    try r.testFrame(&shared, &t, &ui, true);
    const line = t.lines.items[0];
    const quads = r.rows.items[0].quads;
    for (0..9) |col| {
        const paint = t.paint(line, @intCast(col));
        const upper = line.pin.cells(.all)[col].codepoint() == '▀';
        for (0..5) |y| {
            for (0..3) |dx| {
                const x = r.grid.left + col * 3 + dx;
                var pixel: ?u32 = null;
                for (quads) |q| {
                    if (x < q.x or x >= @as(i32, q.x) + q.w or y < q.y or y >= @as(i32, q.y) + q.h) continue;
                    try std.testing.expectEqual(null, pixel);
                    pixel = q.color;
                }
                try std.testing.expectEqual(if (upper == (y < 2)) paint.fg else paint.bg, pixel.?);
            }
        }
    }
}

test "one-pixel cells keep every cursor visible and confine decorations to the damaged row" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 40, .height = 30, .scale = 8 }, .grid = .{ .cw = 1, .ch = 1 } };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(12, 4);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[4;9;53m \x1b[0m");
    for ([_][]const u8{ "\x1b[6 q", "\x1b[4 q", "\x1b[2 q", "\x1b[2 q" }, 0..) |style, i| {
        ui.focused = i != 3;
        try t.write(style);
        try r.testFrame(&shared, &t, &ui, i == 0);
        var caret = false;
        for (r.rows.items[0].quads) |q| {
            try std.testing.expectEqual(0, q.y);
            try std.testing.expectEqual(1, q.h);
            try std.testing.expect(q.x >= r.grid.left and @as(i32, q.x) + q.w <= r.grid.left + 2);
            if (@as(i32, q.x) + q.w == r.grid.left + 2) caret = true;
        }
        try std.testing.expect(caret);
    }
}

test "batched bars and shading respect gaps, changed tints, double widths and quadrant edges" {
    const grid: Grid = .{ .cw = 11, .ch = 23 };
    var patterns: Shapes.Patterns = .{};
    defer patterns.deinit();
    var actual: std.ArrayList(Gpu.Quad) = .empty;
    defer actual.deinit(alloc);
    var expected: std.ArrayList(Gpu.Quad) = .empty;
    defer expected.deinit(alloc);
    const single: Shapes = .{ .quads = &expected };
    for (0x2580..0x25a0) |code| {
        var boxes: [9]Snapshot.Box = undefined;
        for (&boxes, [_]u16{ 0, 1, 2, 4, 5, 6, 8, 9, 10 }, 0..) |*box, col, i| {
            box.* = .{ .col = col, .cp = @intCast(code), .wide = i == 5, .fg = if (i < 4) 0x80112233 else 0xff334455 };
            try single.draw(box.cp, grid.left + col * grid.cw, if (box.wide) grid.cw * 2 else grid.cw, grid.ch, box.fg);
        }
        try Painter.drawBoxes(.{ .quads = &actual }, &patterns, grid, &boxes);
        try std.testing.expectEqualSlices(Gpu.Quad, expected.items, actual.items);
        actual.clearRetainingCapacity();
        expected.clearRetainingCapacity();
    }
}

test "stretched horizontal rules retain each cell's thickness through corners, gaps and wide ink" {
    var patterns: Shapes.Patterns = .{};
    defer patterns.deinit();
    var actual: std.ArrayList(Gpu.Quad) = .empty;
    defer actual.deinit(alloc);
    var expected: std.ArrayList(Gpu.Quad) = .empty;
    defer expected.deinit(alloc);
    const single: Shapes = .{ .quads = &expected };
    for ([_]u16{ 3, 9, 16, 24 }) |cw| {
        const grid: Grid = .{ .cw = cw, .ch = 27 };
        for ([_]u15{ '─', '━', '═' }) |cp| {
            var boxes: [15]Snapshot.Box = undefined;
            for (&boxes, 0..) |*box, i| {
                const col: u16 = @intCast(i + @as(usize, @intFromBool(i >= 7)) + @as(usize, @intFromBool(i >= 12)));
                box.* = .{ .col = col, .cp = if (i == 0) '┌' else if (i == 8) '┬' else cp, .wide = i == 11, .fg = if (i < 5) 0xff335577 else 0x808822cc };
                try single.draw(box.cp, grid.left + col * cw, if (box.wide) 2 * cw else cw, grid.ch, box.fg);
            }
            try Painter.drawBoxes(.{ .quads = &actual }, &patterns, grid, &boxes);
            try std.testing.expectEqualSlices(Gpu.Quad, expected.items, actual.items);
            expected.clearRetainingCapacity();
            actual.clearRetainingCapacity();
        }
    }
}

test "repeated rules preserve distinct label, position, tint and decoration geometry" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(40, 18);
    defer t.deinit();
    const bar = "╭─┬─╮═╳╲╲";
    const entries = [_][]const u8{
        "A " ++ bar, "B " ++ bar, "C  " ++ bar, "D  \x1b[31m" ++ bar, "E  \x1b[4;31m" ++ bar,
        "F  \x1b[31m╭─┬─╮═╳╱╲",
        "G " ++ bar,
        "H ╭─┬─╮═╱╲╲",
        "I " ++ bar,
        "J       \x1b[33m╰──┴─╯░▒▓█",
        "K \x1b[34m╰──┴─╯░▒▓█",
        "L    \x1b[32m╰──┴─╯░▒▓█",
        "M  \x1b[36m╰─\x1b[31m─┴─╯░▒▓█",
        "N  \x1b[31m╰──┴═╯░▒▓█",
        "O \x1b[31m╰──┴─╯░▒▓█",
        "P \x1b[45;31m╰──┴─╯░▒▓█",
        "Q \x1b[46;31m╰──┴─╯░▒▓█",
    };
    try t.write("\x1b[?1049h\x1b[?25l");
    for (entries) |entry| {
        try t.write(entry);
        try t.write("\x1b[0m\r\n");
    }
    try r.testFrame(&shared, &t, &ui, true);
    var batch: [entries.len][]Gpu.Quad = undefined;
    var count: usize = 0;
    defer for (batch[0..count]) |q| std.testing.allocator.free(q);
    for (&batch, 0..) |*q, i| {
        q.* = try std.testing.allocator.dupe(Gpu.Quad, r.rows.items[i].quads);
        count += 1;
    }
    for (entries, batch) |entry, quads| {
        try t.write("\x1b[0m\x1b[H\x1b[2J");
        try t.write(entry);
        try r.testFrame(&shared, &t, &ui, true);
        try std.testing.expectEqualSlices(Gpu.Quad, quads, r.rows.items[0].quads);
    }
}

test "long log prefixes keep gap changes, ligatures and accents outside the shared field" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 1100, .height = 400, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(96, 14);
    defer t.deinit();
    const entries = [_][]const u8{
        "2026-03-01T12:02:00Z  office cafe\u{301} status  file-01",
        "2026-03-01T12:02:01Z  office cafe\u{301} status  file-02",
        "2026-03-01T12:02:02Z  office cafe\u{301} status  file-03",
        "2026-03-01T12:02:03Z  office cafe\u{301} statusfile-04",
        "2026-03-01T12:02:04Z  office cafe\u{308} status  file-05",
        "2026-03-01T12:02:05Z   office cafe\u{301} status  file-06",
        "2026-03-01T12:02:06Z  office cafe\u{301} status  file-07",
        "αβ office file status  file-08",
        "αδ office file status  file-09",
        "界中office file status  file-10",
        "ε\u{301} office file status  file-11",
    };
    try t.write("\x1b[?1049h\x1b[?25l");
    for (entries) |entry| {
        try t.write(entry);
        try t.write("\r\n");
    }
    try r.testFrame(&shared, &t, &ui, true);
    try r.waitForTestInk(&shared, &t, &ui);
    var single: Render = .{ .extent = r.extent, .settings_dirty = true };
    defer single.deinit();
    for (entries, 0..) |entry, i| {
        try t.write("\x1b[H\x1b[2J");
        try t.write(entry);
        try single.testFrame(&shared, &t, &ui, true);
        try std.testing.expectEqualSlices(Gpu.Quad, r.rows.items[i].quads, single.rows.items[0].quads);
    }
}

test "short colored fields keep exact text, kerning, font style and relative positions" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var t: Terminal = undefined;
    try t.init(48, 24);
    defer t.deinit();
    var ui: Overlay = .{};
    const fields = [_][]const u8{
        "   \x1b[31mAV\x1b[32m09",                        "\x1b[34m09\x1b[35mAV",                        "\x1b[1;34m09\x1b[0;35mA V",                        "\x1b[31mfi\x1b[32mfi",                            "\x1b[35mAV\x1b[36mfi",                                      "\x1b[31m123\x1b[34mffi",                                     "  \x1b[36mffi\x1b[35m123", "\x1b[1;34m123\x1b[0;32m1 23", "\x1b[31me\u{301}z\u{308}1\x1b[34m1234", "   \x1b[32me\u{301}z\u{308}1\x1b[31m12 34", "\x1b[33me\u{301} z\u{308}1\x1b[31m1234", "\x1b[1;31me\u{301}z\u{308}1\x1b[0;35m1234", "\x1b[34m1e\u{301}\x1b[35m2e\u{301}", "    \x1b[32m1e\u{301}\x1b[36m2 e\u{301}", "\x1b[32ma\u{301}\x1b[34ma\u{301}  \x1b[33mA V", "     \x1b[35ma\u{301}\x1b[32mAV",
        "   \x1b[33mleft e\u{301} middle  right\x1b[0mZ", "\x1b[36mleft e\u{301} middle  right\x1b[0mA", "     \x1b[31mleft e\u{301}  middle right\x1b[0mB", "  \x1b[1;32mleft e\u{301}  middle right\x1b[0mC", "\x1b[31mABCDEFGHIJK\x1b[32mABCDEFGHIJK\x1b[33mABCDEFGHIJK", "\x1b[32mABCDEFGHIJK\x1b[31mABCDEFGH IJK\x1b[36mABCDEFGHIJK",
    };
    try t.write("\x1b[?1049h\x1b[?25l");
    for (fields) |f| {
        try t.write(f);
        try t.write("\x1b[0m\r\n");
    }
    try r.testFrame(&shared, &t, &ui, true);
    try r.waitForTestInk(&shared, &t, &ui);
    var frame = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer frame.deinit();
    var batch: [fields.len][]Gpu.Quad = undefined;
    for (&batch, 0..) |*q, i| q.* = try frame.allocator().dupe(Gpu.Quad, r.rows.items[i].quads);
    for (fields, batch) |f, q| {
        try t.write("\x1b[0m\x1b[H\x1b[2J");
        try t.write(f);
        try r.testFrame(&shared, &t, &ui, true);
        try std.testing.expectEqualSlices(Gpu.Quad, q, r.rows.items[0].quads);
    }
}

test "shared ANSI fragments distinguish gaps, color and per-row texture dependencies" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?25l" ++
        "1\x1b[31mABCD\x1b[0m\r\n2\x1b[31mABCD\x1b[0m\r\n" ++
        "3\x1b[31mAB CD\x1b[0m\r\n4\x1b[32mAB CD\x1b[0m");
    try r.testFrame(&shared, &t, &ui, true);
    const rows = r.rows.items;
    try std.testing.expectEqualSlices(Gpu.Quad, rows[0].quads[1..], rows[1].quads[1..]);
    try std.testing.expectEqual(@as(i32, rows[1].quads[4].x) + r.metrics.cw, rows[2].quads[4].x);
    try std.testing.expect(rows[2].quads[4].color != rows[3].quads[4].color);
    const saved = rows[1].version;
    try t.write("\x1b[H\x1b[2K");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(saved, r.rows.items[1].version);
    try std.testing.expectEqual(t.paint(t.lines.items[1], 1).fg, r.rows.items[1].quads[1].color);
    try t.write("\x1b[H\x1b[0mA    ABCDEFGHIJKLMNOP\r\nBB   ABCDEFGHIJKLMNOP\r\nCCC   ABCDEFGHIJKLMNOP");
    try r.testFrame(&shared, &t, &ui, false);
    const logs = r.rows.items;
    try std.testing.expectEqualSlices(Gpu.Quad, logs[0].quads[1..], logs[1].quads[2..]);
    try std.testing.expectEqual(@as(i32, logs[0].quads[1].x) + r.metrics.cw, logs[2].quads[3].x);
    try t.write("\x1b[H" ++
        "01  shard-01  ABCDEFGHIJKLMNOP\x1b[K\r\n" ++
        "02  shard-02  ABCDEFGHIJKLMNOP\x1b[K\r\n" ++
        "03  shard-03  ABCDEFGHIJKLMNOP\x1b[K\r\n" ++
        "04  shard-04   ABCDEFGHIJKLMNOP\x1b[K\r\n" ++
        "05  shard-05   ABCDEFGHIJKLMNOQ\x1b[K");
    try r.testFrame(&shared, &t, &ui, false);
    const fields = r.rows.items;
    try std.testing.expectEqualSlices(Gpu.Quad, fields[0].quads[10..], fields[2].quads[10..]);
    try std.testing.expect(!std.meta.eql(fields[1].quads[9], fields[2].quads[9]));
    try std.testing.expectEqual(@as(i32, fields[2].quads[10].x) + r.metrics.cw, fields[3].quads[10].x);
    try std.testing.expect(!std.meta.eql(fields[3].quads[25], fields[4].quads[25]));

    try t.write("\x1b[H" ++
        "10  starting compiler in 001\x1b[K\r\n" ++
        "11  starting compiler in 002\x1b[K\r\n" ++
        "12  starting compiler in 003\x1b[K\r\n" ++
        "13  starting compiler in004\x1b[K\r\n" ++
        "14  starting compiler in 2055\x1b[K");
    try r.testFrame(&shared, &t, &ui, false);
    const messages = r.rows.items;
    for (messages[1..5]) |row| try std.testing.expectEqualSlices(Gpu.Quad, messages[0].quads[2..20], row.quads[2..20]);
    try std.testing.expect(!std.meta.eql(messages[1].quads[22], messages[2].quads[22]));
    try std.testing.expectEqual(messages[2].quads[20].x, @as(i32, messages[3].quads[20].x) + r.metrics.cw);
    try std.testing.expectEqual(24, messages[4].quads.len);

    try t.write("\x1b[H\x1b[2J\x1b[31mA\x1b[32mA\x1b[1mA\x1b[0m\r\n  \x1b[33mA\x1b[0m");
    try r.testFrame(&shared, &t, &ui, false);
    const tinted = r.rows.items[0].quads;
    const shifted = r.rows.items[1];
    try std.testing.expectEqual(3, tinted.len);
    try std.testing.expectEqual(1, shifted.quads.len);
    try std.testing.expectEqual(@as(i32, tinted[0].x) + r.metrics.cw, tinted[1].x);
    try std.testing.expectEqual(@as(i32, tinted[0].x) + 2 * @as(i32, r.metrics.cw), shifted.quads[0].x);
    try std.testing.expectEqual(tinted[0].tex, shifted.quads[0].tex);
    try std.testing.expect(tinted[0].color != tinted[1].color and tinted[1].color != shifted.quads[0].color);
    try std.testing.expectEqual(1, r.contents.items[shifted.content].residency.pages.count());

    try t.write("\x1b[H\x1b[2J1  \x1b[31mABCD\x1b[0m\r\n2\x1b[32mABCD\x1b[0m\r\n3    \x1b[31mABCD\x1b[0m");
    try r.testFrame(&shared, &t, &ui, false);
    const moved = r.rows.items;
    for (moved[0].quads[1..], moved[1].quads[1..], moved[2].quads[1..]) |a, b, c_quad| {
        try std.testing.expectEqual(a.tex, b.tex);
        try std.testing.expectEqual(a.tex, c_quad.tex);
        try std.testing.expectEqual(@as(i32, b.x) + 2 * @as(i32, r.metrics.cw), a.x);
        try std.testing.expectEqual(@as(i32, a.x) + 2 * @as(i32, r.metrics.cw), c_quad.x);
        try std.testing.expect(a.color != b.color and a.color == c_quad.color);
    }

    // Repetition in the same growing row is also a translation. A field
    // with the same scalars but a wider internal gap needs its own geometry.
    try t.write("\x1b[H\x1b[2J");
    for (0..7) |_| try t.write("\x1b[31mAB\x1b[32mAB");
    try t.write("\x1b[34mA B\x1b[0m");
    try r.testFrame(&shared, &t, &ui, false);
    const repeated = r.rows.items[0].quads;
    try std.testing.expectEqual(30, repeated.len);
    for (repeated, 0..) |quad, i| {
        const column: u16 = @intCast(if (i == 29) 30 else i);
        try std.testing.expectEqual(repeated[i % 2].tex, quad.tex);
        try std.testing.expectEqual(@as(i32, repeated[i % 2].x) + @as(i32, column - @as(u16, @intCast(i % 2))) * r.metrics.cw, quad.x);
        try std.testing.expectEqual(t.paint(t.lines.items[0], column).fg, quad.color);
    }

    // Both sides change. Removing either gap must force the adjoining
    // word to be reshaped; compare each row with an isolated redraw.
    const entries = [_][]const u8{
        "16 jobs 01  compiling project  done 01",
        "17 jobs 02  compiling project  done 02",
        "18 jobs 03  compiling project  done 03",
        "19 jobs 04  compiling projectdone 04",
        "20 jobs 05compiling project  done 05",
    };
    try t.write("\x1b[H\x1b[2J");
    for (entries) |entry| {
        try t.write(entry);
        try t.write("\r\n");
    }
    try r.testFrame(&shared, &t, &ui, false);
    var batch: [entries.len][]Gpu.Quad = undefined;
    var saved_rows: usize = 0;
    defer for (batch[0..saved_rows]) |quads| std.testing.allocator.free(quads);
    for (&batch, 0..) |*quads, i| {
        quads.* = try std.testing.allocator.dupe(Gpu.Quad, r.rows.items[i].quads);
        saved_rows += 1;
    }
    for (entries, batch) |entry, quads| {
        try t.write("\x1b[H\x1b[2J");
        try t.write(entry);
        try r.testFrame(&shared, &t, &ui, true);
        try std.testing.expectEqualSlices(Gpu.Quad, quads, r.rows.items[0].quads);
    }
}

test "identical ink survives TUI moves but palette changes invalidate every copy" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(40, 6);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?25l\x1b[31mfirst\r\nrepeat\r\nrepeat");
    try r.testFrame(&shared, &t, &ui, true);
    const old = r.rows.items[1];
    const old_color = old.quads[0].color;
    try std.testing.expect(old.quads.ptr == r.rows.items[2].quads.ptr);
    try std.testing.expect(old.slot != r.rows.items[2].slot);
    try std.testing.expectEqual(old.content, r.rows.items[2].content);
    try t.write("\x1b[?2026h\x1b[Hfirst\r\nrepeat\r\nrepeat\x1b[?2026l");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.skipped);
    try t.write("\x1b[H\x1b[2Krepeat\x1b[3;1H\x1b[2Kthird");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(!r.skipped);
    try std.testing.expectEqual(old.version, r.rows.items[0].version);
    try std.testing.expectEqual(old.version, r.rows.items[1].version);
    try std.testing.expect(r.rows.items[0].slot != r.rows.items[1].slot);
    try t.write("\x1b]4;1;rgb:12/34/56\x07");
    try r.testFrame(&shared, &t, &ui, false);
    for (r.rows.items[0..2]) |row| {
        try std.testing.expect(row.quads[0].color != old_color);
        try std.testing.expectEqual(0xff563412, row.quads[0].color);
    }
    // Replacing just one duplicate must not overwrite the survivor.
    const survivor = r.rows.items[1];
    try t.write("\x1b[H\x1b[2Kchanged");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(survivor.version, r.rows.items[1].version);
    try std.testing.expectEqual(survivor.quads.ptr, r.rows.items[1].quads.ptr);
    try std.testing.expect(r.rows.items[0].quads.ptr != survivor.quads.ptr);
    // New copies come after a stationary prefix, with no free placement
    // left in the old suffix for this particular stream.
    try t.write("\x1b[4;1Hrepeat\r\nrepeat");
    try r.testFrame(&shared, &t, &ui, false);
    for (r.rows.items[3..5]) |row| {
        try std.testing.expectEqual(survivor.content, row.content);
        try std.testing.expectEqual(survivor.version, row.version);
        try std.testing.expect(row.slot != survivor.slot);
    }
    try std.testing.expect(r.rows.items[3].slot != r.rows.items[4].slot);
    try t.write("\x1b[2J");
    try r.testFrame(&shared, &t, &ui, false);
    for (r.rows.items) |row| try std.testing.expectEqual(0, row.quads.len);
    for (r.contents.items) |content| if (content.used != shared.atlas.serial) {
        try std.testing.expectEqual(0, content.quads.capacity);
    };
}

test "a tall screen can contract around a surviving last row and grow without stale placements" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(12, 2048);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?25l");
    for (0..2048) |i| {
        var buf: [32]u8 = undefined;
        try t.write(try std.fmt.bufPrint(&buf, "\x1b[{d};1H{d}", .{ i + 1, i }));
    }
    try r.testFrame(&shared, &t, &ui, true);
    const survivor = r.rows.items[2047];
    const old_bytes = r.contents.capacity * @sizeOf(Content);
    try t.resize(12, 4, 8, 16);
    try t.write("\x1b[2J\x1b[H2047");
    try t.frameForCopy();
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(survivor.slot, r.rows.items[0].slot);
    try std.testing.expectEqual(survivor.version, r.rows.items[0].version);
    try std.testing.expectEqual(survivor.quads.ptr, r.rows.items[0].quads.ptr);
    try std.testing.expect(t.lines.capacity < 2048);
    try std.testing.expect(t.previous.capacity < 2048);
    try t.write("\x1b[2J");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.contents.capacity * @sizeOf(Content) < old_bytes / 4);
    try t.resize(12, 12, 8, 16);
    try t.write("\x1b[H2047\x1b[12;1H2047");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(r.rows.items[0].content, r.rows.items[11].content);
    try std.testing.expect(r.rows.items[0].slot != r.rows.items[11].slot);
    try std.testing.expect(r.rows.items[11].quads.len != 0);
}

test "stable rows retain their placements after scroll and matching IME revisions skip work" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    defer ui.preedit.deinit(alloc);
    var t: Terminal = undefined;
    try t.init(40, 5);
    defer t.deinit();
    try t.write("\x1b[?1049h\x1b[?25lA\r\nB\r\nC");
    try r.testFrame(&shared, &t, &ui, true);
    try t.write("\x1b[HB\r\nC\r\nA");
    try r.testFrame(&shared, &t, &ui, false);
    const top = r.rows.items[0];
    const bottom = r.rows.items[2];
    try t.write("\x1b[HX\x1b[3;1HY\x1b[?25h");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(top.slot, r.rows.items[0].slot);
    try std.testing.expectEqual(bottom.slot, r.rows.items[2].slot);
    try std.testing.expectEqual(top.content, r.rows.items[0].content);
    try std.testing.expectEqual(bottom.content, r.rows.items[2].content);
    const origin = r.caret.?.x;
    try ui.preedit.appendSlice(alloc, "ABC");
    ui.preedit_cursor = .{ 2, 2 };
    ui.preedit_version += 1;
    try r.testFrame(&shared, &t, &ui, false);
    const first = r.rows.items[2].version;
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.skipped);
    try std.testing.expectEqual(origin + 2 * r.grid.cw, r.caret.?.x);
    ui.preedit_cursor = .{ 1, 3 };
    ui.preedit_version += 1;
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(origin + r.grid.cw, r.caret.?.x);
    for (r.rows.items[2].quads) |quad| {
        if (quad.color == selected and quad.x == origin + r.grid.cw and quad.w == 2 * r.grid.cw) break;
    } else return error.MissingPreeditHighlight;
    ui.preedit.items[1] = 'Z';
    ui.preedit_version += 1;
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(!r.skipped and r.rows.items[2].version > first);
    // The preedit has to shift left to fit; its caret follows that shift
    // on both the painted and the retained frame.
    r.extent.?.width = r.grid.left + 40 * @as(u32, r.grid.cw) + r.extent.?.px(r.options.padding_x);
    try t.write("\x1b[3;40H");
    try r.testFrame(&shared, &t, &ui, true);
    const shifted = r.grid.left + 38 * @as(i32, r.grid.cw);
    try std.testing.expectEqual(shifted, r.caret.?.x);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.skipped);
    try std.testing.expectEqual(shifted, r.caret.?.x);
}

test "compact rules separate blocks without occupying rows or following a header to the top" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 640, .height = 480, .scale = 120 } };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.init(40, 7);
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "\r\n\x1b]133;C\x07";
    const done = "\x1b]133;D;0\x07";
    try t.write(prompt ++ "old" ++ run ++ "a\r\nb\r\nc\r\nd\r\ne\r\n" ++ done ++ prompt ++ "silent" ++ run ++ done ++ prompt ++ "new" ++ run ++ "result\r\n" ++ done ++ prompt);
    r.applySettings(&defaults);
    try r.testFrame(&shared, &t, &ui, true);
    // Prompt, newest, result, silent, old, a. No rule below the prompt
    // or within a block, including the command with no output.
    for (r.rows.items[0..6], 0..) |row, i| {
        try std.testing.expectEqual(@as(i32, @intCast(r.grid.top + i * r.grid.ch)), row.y);
        var rules: usize = 0;
        for (row.quads) |q| {
            if (q.color != t.chrome.rule) continue;
            try std.testing.expectEqual(0, q.y);
            try std.testing.expectEqual(1, q.h);
            try std.testing.expectEqual(640, @as(i32, q.x) * 2 + q.w);
            rules += 1;
        }
        try std.testing.expectEqual(@as(usize, @intFromBool(i == 3 or i == 4)), rules);
    }
    const first = t.lines.items[3].id;
    t.scroll(2);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(first, t.lines.items[1].id);
    for (r.rows.items[1].quads) |q| try std.testing.expect(q.color != t.chrome.rule);
    try std.testing.expectEqual(t.chrome.rule, r.rows.items[2].quads[0].color);
    const hidden: Settings = .{ .show_command_separators = .none };
    t.applySettings(&defaults, &hidden);
    r.applySettings(&hidden);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(first, t.lines.items[1].id);
    for (r.rows.items[2].quads) |q| try std.testing.expect(q.color != t.chrome.rule);
}

test "retained history updates its marker, elapsed time, separator and footer on a canvas change" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.initConfigured(60, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "go\r\n\x1b]133;C\x07output\r\n\x1b]133;D;1\x07" ++ prompt);
    try r.testFrame(&shared, &t, &ui, true);
    try r.waitForTestInk(&shared, &t, &ui);
    for ([_][]const u8{ "\x1b]11;#92bcff\x07", "\x1b]11;#ff939e\x07", "\x1b]11;#303e51\x07", "\x1b]11;#91a2ba\x07" }) |setting| {
        try t.write(setting);
        try r.testFrame(&shared, &t, &ui, false);
        const rows = r.rows.items;
        const heading = rows[2].quads;
        try std.testing.expect(heading.len > 3);
        try std.testing.expectEqual(t.chrome.command, heading[0].color);
        try std.testing.expectEqual(t.chrome.command, heading[2].color);
        try std.testing.expectEqual(t.chrome.failure, heading[heading.len - 1].color);
        try std.testing.expectEqual(t.chrome.rule, rows[1].quads[0].color);
        try std.testing.expectEqual(t.chrome.muted, rows[rows.len - 1].quads[0].color);
    }
}

test "disabling durations stops ticks without hiding command markers or exit status" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 960, .height = 480, .scale = 120 } };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.initConfigured(60, 12, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "\r\n\x1b]133;C\x07";
    try t.write(prompt ++ "fail" ++ run ++ "bad\r\n\x1b]133;D;2\x07" ++ prompt ++ "build" ++ run ++ "running");
    r.applySettings(&defaults);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.tick_at != null);
    r.applySettings(&.{ .show_command_duration = false });
    try std.testing.expectEqual(null, r.tick_at);
    try r.testFrame(&shared, &t, &ui, false);
    try r.waitForTestInk(&shared, &t, &ui);
    const live = r.rows.items[2].quads;
    try std.testing.expectEqual(null, r.tick_at);
    for (live) |quad| try std.testing.expectEqual(t.chrome.command, quad.color);
    for (live) |quad| {
        if (quad.x < r.grid.left) break;
    } else return error.MissingCommandMarker;
    for (r.rows.items[5].quads) |quad| {
        if (quad.color == t.chrome.failure) break;
    } else return error.MissingFailureStatus;
    t.blocks.frontPtr().?.started -= 10_000_000;
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.skipped and r.tick_at == null);
    r.applySettings(&defaults);
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(!r.skipped and r.tick_at != null);
}

test "column resize keeps ordinary ink but repositions prompt rules and the timer" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.initConfigured(60, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07echo test\r\n\x1b]133;C\x07test\r\n\x1b]133;D;0\x07\x1b]133;A\x07$ \x1b]133;B\x07");
    try r.testFrame(&shared, &t, &ui, true);
    const before = r.rows.items[3].version;
    const rule_width = r.rows.items[1].quads[0].w;
    const command = r.rows.items[2].quads;
    const right = command[command.len - 1].x;
    const shrink = 20 * r.grid.cw;
    try t.resize(40, 8, r.grid.cw, r.grid.ch);
    r.extent.?.width -= shrink;
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(before, r.rows.items[3].version);
    try std.testing.expectEqual(rule_width - shrink, r.rows.items[1].quads[0].w);
    const resized = r.rows.items[2].quads;
    try std.testing.expectEqual(@as(i32, right) - shrink, resized[resized.len - 1].x);
}

test "streaming moves retained output without rebuilding it; carriage returns replace live ink" {
    var shared: Shared = .{};
    try shared.font.init();
    defer shared.font.deinit();
    defer shared.atlas.deinit();
    var r: Render = .{ .extent = .{ .width = 720, .height = 500, .scale = 120 }, .settings_dirty = true };
    defer r.deinit();
    var ui: Overlay = .{};
    var t: Terminal = undefined;
    try t.initConfigured(40, 14, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "\r\n\x1b]133;C\x07";
    try t.write(prompt ++ "old" ++ run ++ "saved\r\n\x1b]133;D;0\x07" ++ prompt ++ "build" ++ run ++ "1%");
    try r.testFrame(&shared, &t, &ui, true);
    try std.testing.expect(r.tick_at != null);
    const start = t.lines.items[2].header.?.started;
    try std.testing.expectEqual(0, @mod(r.tick_at.? - start, 100_000));
    const saved = r.rows.items[6];
    try std.testing.expect(saved.quads.len > 0);
    try t.write("\r\n2%");
    try r.testFrame(&shared, &t, &ui, false);
    const moved = r.rows.items[7];
    try std.testing.expectEqual(saved.slot, moved.slot);
    try std.testing.expectEqual(saved.version, moved.version);
    try std.testing.expectEqual(saved.y + r.grid.ch, moved.y);
    const live = r.rows.items[4].version;
    try t.write("\r3%");
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expect(r.rows.items[4].version > live);
    try std.testing.expectEqual(saved.version, r.rows.items[7].version);
    // Leave one pixel less than the shortest timer needs after the command.
    const command_end = r.grid.left + @as(u32, "build".len + 1) * r.grid.cw;
    r.extent.?.width = command_end + @as(u32, "0.00s".len) * r.small.cw + r.extent.?.px(r.options.padding_x) - 1;
    try r.testFrame(&shared, &t, &ui, true);
    try std.testing.expectEqual(null, r.tick_at);
    try r.waitForTestInk(&shared, &t, &ui);
    const clipped = r.rows.items[2].version;
    t.blocks.frontPtr().?.started -= 10_000_000;
    try r.testFrame(&shared, &t, &ui, false);
    try std.testing.expectEqual(null, r.tick_at);
    try std.testing.expectEqual(clipped, r.rows.items[2].version);
    try t.write("\x1b[?1049h\x1b[H\x1b]11;#000000\x07\x1b]12;#000000\x07Z\r");
    try r.testFrame(&shared, &t, &ui, false);
    const cursor_row = r.rows.items[0].quads;
    try std.testing.expect(cursor_row.len >= 2);
    try std.testing.expect(cursor_row[0].color != t.background);
    try std.testing.expect(cursor_row[0].color != cursor_row[1].color);
}
