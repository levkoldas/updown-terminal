//! Pixel-aligned primitives for Unicode box drawing and block elements. No
//! dependence on font ascenders, glyph bearings, or fallback font metrics.
const std = @import("std");
const Gpu = @import("gpu.zig");
const Shapes = @This();

quads: *std.ArrayList(Gpu.Quad),

fn continues(prev: Gpu.Quad, x: i32, y: i32, h: i32, color: u32) bool {
    return prev.tex.kind == .solid and prev.color == color and prev.y == y and prev.h == h and @as(i32, prev.x) + prev.w == x;
}

fn extend(self: Shapes, x: i32, y: i32, w: i32, h: i32, color: u32) bool {
    const items = self.quads.items;
    if (items.len == 0) return false;
    const prev = &items[items.len - 1];
    if (continues(prev.*, x, y, h, color)) {
        prev.w += @intCast(w);
        return true;
    }
    // A curved corner can span consecutive identical scanlines in
    // either direction. Merge only adjacent draws, never through ink.
    if (prev.tex.kind != .solid or prev.color != color or prev.x != x or prev.w != w or (@as(i32, prev.y) + prev.h != y and y + h != prev.y)) return false;
    prev.y = @intCast(@min(prev.y, y));
    prev.h += @intCast(h);
    return true;
}

pub fn rect(self: Shapes, x: i32, y: i32, w: i32, h: i32, color: u32) !void {
    if (w <= 0 or h <= 0 or self.extend(x, y, w, h, color)) return;
    try self.quads.append(std.heap.c_allocator, .{ .x = @intCast(x), .y = @intCast(y), .w = @intCast(w), .h = @intCast(h), .color = color });
}

// Extend both rails together without reordering any intervening paint.
fn doubleRule(self: Shapes, x: i32, y: i32, w: i32, d: i32, color: u32) !void {
    const items = self.quads.items;
    const n = items.len;
    if (n >= 2 and continues(items[n - 1], x, y + 2 * d, d, color) and continues(items[n - 2], x, y, d, color)) {
        items[n - 2].w += @intCast(w);
        items[n - 1].w += @intCast(w);
        return;
    }
    try self.rect(x, y, w, d, color);
    try self.rect(x, y + 2 * d, w, d, color);
}

pub fn underline(self: Shapes, x: i32, y: i32, w: i32, thickness: i32, color: u32, style: u8) !void {
    const d = thickness;
    if (style == 0 or w <= 0 or d <= 0) return;
    // Decoration coordinates are row-local: never spill into the previous
    // row if the cell can't fit a second stroke above the baseline.
    const base = @max(0, y);
    switch (style) {
        1 => try self.rect(x, base, w, d, color),
        2 => if (base >= 2 * d) try self.doubleRule(x, base - 2 * d, w, d, color) else try self.rect(x, base, w, d, color),
        3, 4, 5 => {
            // Anchor the pattern in row coordinates, clipping both ends to
            // this cell. Odd widths and color changes must not reset phase.
            if (style == 3 and base == 0) return self.rect(x, base, w, d, color);
            const stride = if (style == 5) 6 * d else 2 * d;
            const ink = if (style == 4) d else if (style == 5) 4 * d else stride;
            const phase = @mod(x, if (style == 3) 2 * stride else stride);
            var upper = style == 3 and phase >= stride;
            const offset = if (upper) phase - stride else phase;
            const high = @max(0, base - d);
            // Only the leading piece can join the preceding cell. The
            // remaining strokes are separated by gaps or alternating Y.
            if (offset < ink) try self.rect(x, if (upper) high else base, @min(w, ink - offset), d, color);
            var i = stride - offset;
            if (i >= w) return;
            const count: usize = @intCast(1 + @divTrunc(w - 1 - i, stride));
            for (try self.quads.addManyAsSlice(std.heap.c_allocator, count)) |*q| {
                if (style == 3) upper = !upper;
                q.* = .{ .x = @intCast(x + i), .y = @intCast(if (upper) high else base), .w = @intCast(@min(ink, w - i)), .h = @intCast(d), .color = color };
                i += stride;
            }
        },
        else => unreachable,
    }
}

// Four base-4 digits (left/right/up/down): absent, light, heavy, double.
// In Unicode order U+2500..257F. Dashed, curved and diagonal pieces are
// handled separately. Parse at comptime to leave a 128-byte lookup table.
const arms = blk: {
    @setEvalBranchQuota(4000);
    const data =
        \\1100 2200 0011 0022 0000 0000 0000 0000 0000 0000 0000 0000 0101 0201 0102 0202
        \\1001 2001 1002 2002 0110 0210 0120 0220 1010 2010 1020 2020 0111 0211 0121 0112
        \\0122 0221 0212 0222 1011 2011 1021 1012 1022 2021 2012 2022 1101 2101 1201 2201
        \\1102 2102 1202 2202 1110 2110 1210 2210 1120 2120 1220 2220 1111 2111 1211 2211
        \\1121 1112 1122 2121 1221 2112 1212 2221 2212 2122 1222 2222 0000 0000 0000 0000
        \\3300 0033 0301 0103 0303 3001 1003 3003 0310 0130 0330 3010 1030 3030 0311 0133
        \\0333 3011 1033 3033 3301 1103 3303 3310 1130 3330 3311 1133 3333 0000 0000 0000
        \\0000 0000 0000 0000 1000 0010 0100 0001 2000 0020 0200 0002 1200 0012 2100 0021
    ;
    var result: [128]u8 = @splat(0);
    for (&result, 0..) |*v, i| for (data[i * 5 ..][0..4], 0..) |d, j| {
        v.* |= (d - '0') << @intCast(2 * j);
    };
    break :blk result;
};

// Only curved corners and diagonals need a scan conversion. Store their
// local solid runs once at the current cell size, not once per position,
// foreground or frame. Prefix paint can still merge with the first run.
pub const Patterns = struct {
    paths: [7]std.ArrayList(Gpu.Quad) = @splat(.empty),
    width: i32 = 0,
    height: i32 = 0,

    pub fn deinit(self: *Patterns) void {
        for (&self.paths) |*path| path.deinit(std.heap.c_allocator);
    }

    pub fn paint(self: *Patterns, to: Shapes, cp: u21, x: i32, w: i32, h: i32, color: u32) !void {
        if (w != self.width or h != self.height) {
            for (&self.paths) |*path| path.clearRetainingCapacity();
            self.width = w;
            self.height = h;
        }
        const path = &self.paths[cp - 0x256d];
        if (path.items.len == 0) {
            errdefer path.clearRetainingCapacity();
            const origin: Shapes = .{ .quads = path };
            try origin.draw(cp, 0, w, h, 0);
            if (path.items.len == 0) return;
        }
        const first = path.items[0];
        const merged = to.extend(x + first.x, first.y, first.w, first.h, color);
        const rest = path.items[@intFromBool(merged)..];
        const dst = try to.quads.addManyAsSlice(std.heap.c_allocator, rest.len);
        // The origin pattern has zero tint. Add the offset and both
        // color halves in independent lanes so X cannot carry into Y.
        const alignment = @alignOf(Gpu.Quad);
        const delta = [_]u16{ @bitCast(@as(i16, @intCast(x))), 0, 0, 0, 0, 0, @truncate(color), @intCast(color >> 16) };
        var i: usize = 0;
        inline for (.{ 2, 1 }) |count| {
            const Words = @Vector(8 * count, u16);
            const shift = std.simd.repeat(8 * count, delta);
            while (i + count <= rest.len) : (i += count) {
                const src: *align(alignment) const Words = @ptrCast(rest.ptr + i);
                const target: *align(alignment) Words = @ptrCast(dst.ptr + i);
                target.* = src.* +% shift;
            }
        }
    }
};

pub inline fn draw(self: Shapes, cp: u21, x: i32, w: i32, h: i32, color: u32) !void {
    return self.drawRun(cp, x, w, h, color, w);
}

/// Horizontal rules and height-only blocks span multiple cells without
/// seams. Stroke thickness still follows one cell, not the whole bar.
pub inline fn drawRun(self: Shapes, cp: u21, x: i32, w: i32, h: i32, color: u32, cell_width: i32) !void {
    if (w <= 0 or h <= 0) return;
    if (cp >= 0x2580) return self.block(cp, x, w, h, color);
    return self.drawLine(cp, x, w, h, color, cell_width);
}

fn drawLine(self: Shapes, cp: u21, x: i32, w: i32, h: i32, color: u32, cell_width: i32) !void {
    const cell: Cell = .{
        .shapes = self,
        .x = x,
        .w = w,
        .h = h,
        .color = color,
        .t = @max(1, @min(@divTrunc(cell_width + 4, 10), @divTrunc(h, 3))),
    };
    switch (cp) {
        '─', '━', '═' => try cell.stroke(false, 0, w, arms[cp - 0x2500] & 3),
        '│', '┃', '║' => try cell.stroke(true, 0, h, (arms[cp - 0x2500] >> 4) & 3),
        0x2504...0x250b, 0x254c...0x254f => {
            const n: i32 = if (cp >= 0x254c) 2 else if (cp >= 0x2508) 4 else 3;
            const weight: u8 = 1 + @as(u8, @intCast(cp & 1));
            if (cp & 2 != 0) try cell.dashes(true, n, weight) else try cell.dashes(false, n, weight);
        },
        0x256d...0x2570 => try cell.arc(cp == '╭' or cp == '╰', cp <= '╮'),
        0x2571...0x2573 => if (w < h) try cell.diagonal(true, cp) else try cell.diagonal(false, cp),
        else => {
            const bits = arms[cp - 0x2500];
            const horizontal = Axis.init(bits, h);
            const vertical = Axis.init(bits >> 4, w);
            if (horizontal.weight() == 3 and vertical.weight() == 3) {
                try cell.bends(false, horizontal, vertical);
                try cell.bends(true, vertical, horizontal);
            } else {
                // A through stroke owns the intersection; otherwise a single
                // stroke bridges the two rails of a mixed single/double join.
                const across = if (horizontal.through() != vertical.through()) horizontal.through() else horizontal.weight() != 3;
                if (horizontal.neg == 0) {
                    // Leave a right-going corner ready for the next rule.
                    try cell.join(true, vertical, horizontal, !across);
                    try cell.join(false, horizontal, vertical, across);
                } else {
                    try cell.join(false, horizontal, vertical, across);
                    const n = self.quads.items.len;
                    try cell.join(true, vertical, horizontal, !across);
                    // Keep the through rule at the tail across any number
                    // of table junctions. Only exchange adjacent, same-ink
                    // stems and bars; never reach back through other paint.
                    const items = self.quads.items;
                    if (across and horizontal.through() and n < items.len) {
                        const last = items.len - 1;
                        if (horizontal.neg == 3) {
                            // A double through rule can only have one single
                            // stem here; double crossings use bends instead.
                            const stem = items[last];
                            items[last] = items[n - 1];
                            items[n - 1] = items[n - 2];
                            items[n - 2] = stem;
                        } else std.mem.swap(Gpu.Quad, &items[n - 1], &items[last]);
                    }
                }
            }
        },
    }
}

// Quantize a shared boundary, not the two sides independently. Keep a
// nonempty fractional bar and its complement visible whenever both fit.
fn eighths(len: i32, n: i32) i32 {
    return @max(1, @min(len - 1, @divTrunc(len * n + 4, 8)));
}

fn shadeAlpha(cp: u21, color: u32) u32 {
    return ((color >> 24) * (cp - '░' + 1) + 2) >> 2;
}

/// A cursor on a shade sees the blended cell, not either SGR color.
/// The swapchain blends display-encoded UNORM channels over opaque fills.
pub fn shadeOver(cp: u21, fg: u32, bg: u32) u32 {
    const a = shadeAlpha(cp, fg);
    var result: u32 = 0xff000000;
    inline for (.{ 0, 8, 16 }) |shift| {
        const ink = (fg >> shift) & 255;
        const fill = (bg >> shift) & 255;
        result |= ((ink * a + fill * (255 - a) + 127) / 255) << shift;
    }
    return result;
}

fn block(self: Shapes, cp: u21, x: i32, w: i32, h: i32, color: u32) !void {
    switch (cp) {
        0x2580 => try self.rect(x, 0, w, @divTrunc(h, 2), color),
        0x2581...0x2587 => {
            const height = eighths(h, @as(i32, cp) - 0x2580);
            try self.rect(x, h - height, w, height, color);
        },
        0x2588 => try self.rect(x, 0, w, h, color),
        0x2589...0x258f => try self.rect(x, 0, eighths(w, 0x2590 - @as(i32, cp)), h, color),
        0x2590 => try self.rect(x + @divTrunc(w + 1, 2), 0, @divTrunc(w, 2), h, color),
        0x2591...0x2593 => {
            const alpha = shadeAlpha(cp, color);
            try self.rect(x, 0, w, h, (color & 0xffffff) | (alpha << 24));
        },
        0x2594 => try self.rect(x, 0, w, h - eighths(h, 7), color),
        0x2595 => {
            const left = eighths(w, 7);
            try self.rect(x + left, 0, w - left, h, color);
        },
        0x2596...0x259f => {
            const masks = [_]u4{ 4, 8, 1, 13, 9, 7, 11, 2, 6, 14 };
            const mask = masks[cp - 0x2596];
            const middle = @divTrunc(w + 1, 2);
            const split = @divTrunc(h, 2);
            inline for (0..2) |row| {
                const halves = (mask >> (row * 2)) & 3;
                if (halves != 0) {
                    const left = if (halves == 2) middle else 0;
                    const right = if (halves == 1) middle else w;
                    try self.rect(x + left, if (row == 0) 0 else split, right - left, if (row == 0) split else h - split, color);
                }
            }
        },
        else => unreachable,
    }
}

const Axis = struct {
    neg: u8,
    pos: u8,

    fn init(bits: u8, span: i32) Axis {
        // Two rails without space for a gap become a solid stroke.
        const limit: u8 = if (span < 3) 2 else 3;
        return .{ .neg = @min(bits & 3, limit), .pos = @min((bits >> 2) & 3, limit) };
    }

    fn weight(a: Axis) u8 {
        return @max(a.neg, a.pos);
    }

    fn through(a: Axis) bool {
        return a.neg != 0 and a.neg == a.pos;
    }
};

const Cell = struct {
    shapes: Shapes,
    x: i32,
    w: i32,
    h: i32,
    color: u32,
    t: i32,

    fn length(c: Cell, comptime vertical: bool) i32 {
        return if (vertical) c.h else c.w;
    }

    fn bar(c: Cell, comptime vertical: bool, start: i32, end: i32, offset: i32, width: i32) !void {
        if (vertical) {
            try c.shapes.rect(c.x + offset, start, width, end - start, c.color);
        } else try c.shapes.rect(c.x + start, offset, end - start, width, c.color);
    }

    fn stroke(c: Cell, comptime vertical: bool, start: i32, end: i32, weight: u8) !void {
        if (start >= end) return;
        const span = c.length(!vertical);
        const width = @min(span, c.t * weight);
        const offset = @divTrunc(span - width, 2);
        if (weight != 3 or span < 3) return c.bar(vertical, start, end, offset, width);
        if (!vertical) return c.shapes.doubleRule(c.x + start, offset, end - start, c.t, c.color);
        try c.bar(true, start, end, offset, c.t);
        try c.bar(true, start, end, offset + 2 * c.t, c.t);
    }

    fn join(c: Cell, comptime vertical: bool, axis: Axis, cross: Axis, owns: bool) !void {
        const len = c.length(vertical);
        if (owns and axis.through()) return c.stroke(vertical, 0, len, axis.neg);
        if (cross.weight() == 0) {
            // Half lines reach the center pixel; mixed lines split it once.
            const mid = @divTrunc(len + @as(i32, @intFromBool(axis.pos == 0)), 2);
            if (axis.neg != 0) try c.stroke(vertical, 0, mid, axis.neg);
            if (axis.pos != 0) try c.stroke(vertical, mid, len, axis.pos);
            return;
        }
        const width = @min(len, c.t * cross.weight());
        const near = @divTrunc(len - width, 2);
        const far = near + width;
        // Let the heavier arm fill the entire corner, even when its
        // perpendicular neighbor has a different pixel center.
        if (axis.neg != 0) try c.stroke(vertical, 0, if (owns and axis.neg > axis.pos) far else near, axis.neg);
        if (axis.pos != 0) try c.stroke(vertical, if (owns and axis.pos > axis.neg) near else far, len, axis.pos);
    }

    fn bends(c: Cell, comptime vertical: bool, axis: Axis, cross: Axis) !void {
        const len = c.length(vertical);
        const mid = @divTrunc(len - c.t, 2);
        const first = @divTrunc(c.length(!vertical) - 3 * c.t, 2);
        // Inner rails turn before the gap, outer rails wrap around it.
        // Horizontal rails own the corner squares so none are drawn twice.
        const trim = if (vertical) c.t else 0;
        inline for (.{ cross.neg, cross.pos }, 0..) |turn, i| {
            const offset = if (i == 0) first else first + 2 * c.t;
            if (turn == 0 and axis.through()) {
                try c.bar(vertical, 0, len, offset, c.t);
            } else {
                const reach = if (turn == 0) 2 * c.t else 0;
                if (axis.neg != 0) try c.bar(vertical, 0, mid + reach - trim, offset, c.t);
                if (axis.pos != 0) try c.bar(vertical, mid + c.t - reach + trim, len, offset, c.t);
            }
        }
    }

    fn dashes(c: Cell, comptime vertical: bool, count: i32, weight: u8) !void {
        const len = c.length(vertical);
        const n = @min(count, @divTrunc(len, 2));
        if (n < 2) return c.stroke(vertical, 0, len, weight);
        const span = c.length(!vertical);
        const width = @min(span, c.t * weight);
        const offset = @divTrunc(span - width, 2);
        try c.shapes.quads.ensureUnusedCapacity(std.heap.c_allocator, @intCast(n));
        var i: i32 = 1;
        var start: i32 = 0;
        while (i <= n) : (i += 1) {
            const next = @divTrunc(i * len, n);
            try c.strip(vertical, start, @max(start + 1, next - c.t), offset, width);
            start = next;
        }
    }

    fn diagonal(c: Cell, comptime vertical: bool, cp: u21) !void {
        // One run per minor-axis step, even for a very tall or flat cell.
        const len = c.length(vertical);
        const steps = c.length(!vertical) - c.t + 1;
        // A cross needs a second strip at either end until the strokes
        // meet. At the center, paint their union once, including alpha.
        const pairs = if (cp == '╳') @divTrunc(steps - c.t, 2) else 0;
        try c.shapes.quads.ensureUnusedCapacity(std.heap.c_allocator, @intCast(steps + 2 * pairs));
        // Carry the rounded boundary's remainder instead of dividing
        // again for every strip. The minor axis never exceeds the major.
        const step = @divTrunc(len, steps);
        const extra = len - step * steps;
        var remainder = @divTrunc(steps, 2);
        var start: i32 = 0;
        var i: i32 = 0;
        while (i < steps) : (i += 1) {
            remainder += extra;
            const carry: i32 = @intFromBool(remainder >= steps);
            remainder -= carry * steps;
            const end = start + step + carry;
            const reflected = steps - 1 - i;
            if (cp == '╳' and i >= pairs and reflected >= pairs) {
                try c.bar(vertical, start, end, @min(i, reflected), @max(i, reflected) - @min(i, reflected) + c.t);
            } else {
                if (cp != '╲') try c.strip(vertical, start, end, reflected, c.t);
                if (cp != '╱') try c.strip(vertical, start, end, i, c.t);
            }
            start = end;
        }
    }

    fn strip(c: Cell, comptime vertical: bool, start: i32, end: i32, offset: i32, width: i32) !void {
        // Only the first strip can merge with preceding paint. Later
        // strips either move in both axes or follow a visible dash gap.
        if (start == 0) return c.bar(vertical, start, end, offset, width);
        c.shapes.quads.appendAssumeCapacity(.{
            .x = @intCast(c.x + if (vertical) offset else start),
            .y = @intCast(if (vertical) start else offset),
            .w = @intCast(if (vertical) width else end - start),
            .h = @intCast(if (vertical) end - start else width),
            .color = c.color,
        });
    }

    fn square(v: i32) i64 {
        return @as(i64, v) * v;
    }

    fn arc(c: Cell, right: bool, down: bool) !void {
        const cx = @divTrunc(c.w - c.t, 2);
        const cy = @divTrunc(c.h - c.t, 2);
        const radius = @min(cx, cy);
        const outer = radius + c.t;
        // Walk the two circles at pixel centers, in doubled coordinates.
        // Their intersections move monotonically, so no sqrt or overdraw.
        var outside: i32 = 0;
        var inside: i32 = 0;
        var i: i32 = 0;
        while (i < outer) : (i += 1) {
            const dy2 = square(2 * (outer - i) - 1);
            while (square(2 * outside + 1) + dy2 <= square(2 * outer)) outside += 1;
            while (square(2 * inside + 1) + dy2 <= square(2 * radius)) inside += 1;
            const a = outer - outside;
            const b = if (i < c.t) (if (right) c.w - cx else cx + c.t) else outer - inside;
            try c.shapes.rect(c.x + (if (right) cx + a else cx + c.t - b), if (down) cy + i else cy + c.t - i - 1, b - a, 1, c.color);
        }
        const edge = if (down) cy + outer else cy + c.t - outer;
        try c.shapes.rect(c.x + cx, if (down) edge else 0, c.t, if (down) c.h - edge else edge, c.color);
    }
};

test "fractional cell widths leave no holes between adjacent block halves" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const shapes: Shapes = .{ .quads = &quads };
    try shapes.draw(0x258c, 0, 11, 21, 0xffffffff);
    try shapes.draw(0x2590, 0, 11, 21, 0xffffffff);
    try std.testing.expectEqual(1, quads.items.len);
    try std.testing.expectEqual(11, quads.items[0].w);
}

const Pixels = [32]u32;

// One bit per pixel. Reject overlaps as well as out-of-cell writes: painting
// the same pixel twice changes its color when the foreground has alpha.
fn coverage(quads: []const Gpu.Quad, x: i32, w: i32, h: i32) !Pixels {
    var rows: Pixels = @splat(0);
    for (quads) |q| {
        const left = q.x - x;
        const bottom = @as(i32, q.y) + q.h;
        try std.testing.expect(q.w > 0 and q.h > 0 and left >= 0 and left + q.w <= w and q.y >= 0 and bottom <= h);
        const bits = (@as(u32, 0xffffffff) >> @intCast(32 - q.w)) << @intCast(left);
        for (rows[@intCast(q.y)..@intCast(bottom)]) |*row| {
            try std.testing.expect(row.* & bits == 0);
            row.* |= bits;
        }
    }
    return rows;
}

test "all Unicode line and block primitives stay inside their cell without double painting" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]i32{ 1, 2, 3, 4, 9, 10, 16, 17, 26, 32 }) |w| {
        for ([_]i32{ 1, 2, 3, 5, 11, 20, 31, 32 }) |h| {
            for (0x2500..0x25a0) |cp| {
                quads.clearRetainingCapacity();
                try s.draw(@intCast(cp), 19, w, h, 0x80665544);
                errdefer std.debug.print("U+{X} at {d}x{d}\n", .{ cp, w, h });
                _ = try coverage(quads.items, 19, w, h);
            }
        }
    }
}

test "odd quadrants and rounded eighths meet their complementary blocks exactly" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_][]const u21{ &.{ '▘', '▖', '▐' }, &.{ '▛', '▗' }, &.{ '▀', '▄' }, &.{ '▇', '▔' }, &.{ '▉', '▕' } }) |pieces| {
        for ([_]i32{ 1, 3, 4, 11, 12 }) |size| {
            quads.clearRetainingCapacity();
            for (pieces) |cp| try s.draw(cp, 5, size, size, 0xffffffff);
            const rows = try coverage(quads.items, 5, size, size);
            for (rows[0..@intCast(size)]) |row| try std.testing.expectEqual(size, @popCount(row));
        }
    }
}

test "shade coverage multiplies foreground alpha and preserves RGB" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    try s.draw('░', 0, 5, 9, 0xff123456);
    try s.draw('▒', 5, 5, 9, 0xff123456);
    try s.draw('▓', 10, 5, 9, 0xff123456);
    try s.draw('▓', 15, 5, 9, 0x80123456);
    for (quads.items, [_]u32{ 0x40123456, 0x80123456, 0xbf123456, 0x60123456 }) |q, color| try std.testing.expectEqual(color, q.color);
}

test "double rails turn, pass through, and meet a single stroke without shorting the gap" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    // Low bit is the left edge.
    for ([_]u21{ '╔', '╟', '╠', '╬', '╒' }, [_][7]u32{
        .{ 0, 0, 0b1111100, 0b0000100, 0b1110100, 0b0010100, 0b0010100 },
        .{ 0b0010100, 0b0010100, 0b0010100, 0b1110100, 0b0010100, 0b0010100, 0b0010100 },
        .{ 0b0010100, 0b0010100, 0b1110100, 0b0000100, 0b1110100, 0b0010100, 0b0010100 },
        .{ 0b0010100, 0b0010100, 0b1110111, 0, 0b1110111, 0b0010100, 0b0010100 },
        .{ 0, 0, 0b1111000, 0b0001000, 0b1111000, 0b0001000, 0b0001000 },
    }) |cp, expected| {
        quads.clearRetainingCapacity();
        try s.draw(cp, 9, 7, 7, 0x80445566);
        const rows = try coverage(quads.items, 9, 7, 7);
        try std.testing.expectEqualSlices(u32, &expected, rows[0..7]);
    }
}

test "heavy joins use the full stroke width and share the dashed centerline" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]u21{ '┛', '┙', '┚' }, [_]u32{ 0x3c0, 0x180, 0x3c0 }, [_]u32{ 0x3ff, 0x1ff, 0x3ff }) |cp, stem, arm| {
        quads.clearRetainingCapacity();
        try s.draw(cp, 0, 17, 19, 0xffffffff);
        const rows = try coverage(quads.items, 0, 17, 19);
        const top: usize = if (cp == '┚') 8 else 7;
        const bottom: usize = if (cp == '┚') 10 else 11;
        for (rows[0..top]) |row| try std.testing.expectEqual(stem, row);
        for (rows[top..bottom]) |row| try std.testing.expectEqual(arm, row);
        for (rows[bottom..]) |row| try std.testing.expectEqual(0, row);
    }
    for ([_]u21{ '━', '┅', '┉', '╍' }) |cp| {
        quads.clearRetainingCapacity();
        try s.draw(cp, 0, 11, 11, 0xffffffff);
        const rows = try coverage(quads.items, 0, 11, 11);
        for (rows, 0..) |row, i| try std.testing.expectEqual(i == 4 or i == 5, row != 0);
    }
}

test "heavy vertical dashes share a stem without closing short or uneven gaps" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    try s.draw('┋', 5, 17, 19, 0x80665544);
    try s.draw('┋', 22, 1, 5, 0x80665544);
    const rows = try coverage(quads.items, 5, 18, 19);
    for (rows[0..19], 0..) |row, i| {
        const heavy: u32 = switch (i) {
            0, 1, 4...6, 9...11, 14...16 => 0x3c0,
            else => 0,
        };
        const narrow: u32 = if (i == 0 or i == 2 or i == 3) 1 << 17 else 0;
        try std.testing.expectEqual(heavy | narrow, row);
    }
}

test "adjacent horizontal rules coalesce without a seam across different cell widths" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]u21{ '─', '━', '═' }) |cp| {
        quads.clearRetainingCapacity();
        try s.draw(cp, 5, 9, 11, 0xffffffff);
        try s.draw(cp, 14, 10, 11, 0xffffffff);
        try s.draw(cp, 24, 9, 11, 0xffffffff);
        const rows = try coverage(quads.items, 5, 28, 11);
        try std.testing.expectEqual(@as(usize, if (cp == '═') 2 else 1), quads.items.len);
        for (rows, 0..) |row, i| {
            const ink = switch (cp) {
                '─' => i == 5,
                '━' => i == 4 or i == 5,
                else => i == 4 or i == 6,
            };
            try std.testing.expectEqual(@as(u32, if (ink) 0xfffffff else 0), row);
        }
    }
}

test "through rules span successive junctions without double painting the stems" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_][6]u21{ .{ '┌', '─', '┬', '┼', '┴', '┐' }, .{ '╒', '═', '╤', '╧', '═', '╕' } }, 1..) |line, rails| {
        quads.clearRetainingCapacity();
        for (line, 0..) |cp, i| try s.draw(cp, @intCast(5 * i), 5, 9, 0x80776655);
        const rows = try coverage(quads.items, 0, 30, 9);
        const bar: u32 = 0x0ffffffc;
        if (rails == 1) {
            try std.testing.expectEqual(bar, rows[4]);
            try std.testing.expectEqual(7, quads.items.len);
        } else {
            try std.testing.expectEqual(bar, rows[3]);
            try std.testing.expectEqual(bar, rows[5]);
            try std.testing.expectEqual(6, quads.items.len);
        }
    }
}

test "underlines retain absolute phase through partial dots, dashes and waves" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]u8{ 1, 2, 3, 4, 5 }) |style| {
        quads.clearRetainingCapacity();
        try s.underline(-3, 6, 11, 2, 0xffffffff, style);
        try s.underline(8, 6, 7, 2, 0xffffffff, style);
        try s.underline(15, 6, 5, 2, 0xffffffff, style);
        try s.underline(20, 6, 2, 0, 0xffffffff, style);
        const rows = try coverage(quads.items, -3, 23, 8);
        for (rows[0..8], 0..) |row, y| {
            for (0..23) |col| {
                const x = @as(i32, @intCast(col)) - 3;
                const ink = switch (style) {
                    1 => y >= 6,
                    2 => y >= 6 or (y >= 2 and y < 4),
                    3 => if (@mod(x, 8) < 4) y >= 6 else y >= 4 and y < 6,
                    4 => y >= 6 and @mod(x, 4) < 2,
                    5 => y >= 6 and @mod(x, 12) < 8,
                    else => unreachable,
                };
                try std.testing.expectEqual(ink, row & (@as(u32, 1) << @intCast(col)) != 0);
            }
        }
    }
}

test "underlines never spill above a short row" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    try s.underline(0, 0, 5, 1, 0xffffffff, 2);
    try s.underline(5, 0, 6, 1, 0xffffffff, 3);
    const rows = try coverage(quads.items, 0, 11, 1);
    try std.testing.expectEqual(0x7ff, rows[0]);
}

test "diagonals span both shallow and steep cells and arcs meet straight strokes" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    try s.draw('╳', 0, 9, 3, 0xffffffff);
    const wide = try coverage(quads.items, 0, 9, 3);
    try std.testing.expectEqualSlices(u32, &.{ 0b111000111, 0b000111000, 0b111000111 }, wide[0..3]);
    quads.clearRetainingCapacity();
    try s.draw('╳', 0, 3, 9, 0xffffffff);
    const tall = try coverage(quads.items, 0, 3, 9);
    try std.testing.expectEqualSlices(u32, &.{ 5, 5, 5, 2, 2, 2, 5, 5, 5 }, tall[0..9]);
    quads.clearRetainingCapacity();
    try s.draw('╲', 0, 4, 7, 0xffffffff);
    const steep = try coverage(quads.items, 0, 4, 7);
    try std.testing.expectEqualSlices(u32, &.{ 1, 1, 2, 2, 4, 8, 8 }, steep[0..7]);
    quads.clearRetainingCapacity();
    try s.draw('╭', 0, 17, 25, 0xffffffff);
    const arc = try coverage(quads.items, 0, 17, 25);
    try std.testing.expectEqual(0x180, arc[24]);
    for (arc[0..25], 0..) |row, i| try std.testing.expectEqual(i == 11 or i == 12, row & 0x10000 != 0);
}

test "translated corner and diagonal patterns preserve alpha coverage across size changes" {
    var patterns: Patterns = .{};
    defer patterns.deinit();
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]i32{ 10, 17, 3, 1, 10 }, [_]i32{ 20, 15, 2, 1, 17 }) |w, h| {
        for (0x256d..0x2574) |code| {
            const cp: u21 = @intCast(code);
            quads.clearRetainingCapacity();
            try s.draw(cp, 0, w, h, 0xffffffff);
            const expected = try coverage(quads.items, 0, w, h);
            for ([_]i32{ -2, 21 }, [_]u32{ 0x7f112233, 0x80123456 }) |x, color| {
                quads.clearRetainingCapacity();
                try patterns.paint(s, cp, x, w, h, color);
                for (quads.items) |q| try std.testing.expectEqual(color, q.color);
                try std.testing.expectEqual(expected, try coverage(quads.items, x, w, h));
            }
        }
    }
}

test "translated diagonals can extend existing ink without shifting the remaining strips" {
    var patterns: Patterns = .{};
    defer patterns.deinit();
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]i32{ 1, 2, 3, 8, 9 }) |w| {
        quads.clearRetainingCapacity();
        try s.rect(-3, 0, 3, 2, 0x80112233);
        try patterns.paint(s, '╲', 0, w, w * 2, 0x80112233);
        try std.testing.expectEqual(@as(usize, @intCast(w)), quads.items.len);
        try std.testing.expectEqual(4, quads.items[0].w);
        const pixels = try coverage(quads.items, -3, w + 3, w * 2);
        for (pixels[0..@intCast(2 * w)], 0..) |row, i| {
            const want: u32 = if (i < 2) 15 else @as(u32, 8) << @intCast(i / 2);
            try std.testing.expectEqual(want, row);
        }
    }
}

test "all box and block elements stay inside tiny and high-DPI cells without overdraw" {
    var quads: std.ArrayList(Gpu.Quad) = .empty;
    defer quads.deinit(std.heap.c_allocator);
    const s: Shapes = .{ .quads = &quads };
    for ([_]i32{ 0, 1, 2, 3, 10, 17, 27 }) |w| {
        for ([_]i32{ 0, 1, 2, 3, 7, 20, 31 }) |h| {
            for (0x2500..0x25a0) |cp| {
                quads.clearRetainingCapacity();
                try s.draw(@intCast(cp), -1, w, h, 0xffffffff);
                _ = try coverage(quads.items, -1, w, h);
                if (w != 0 and h != 0 and cp < 0x2580) try std.testing.expect(quads.items.len != 0);
            }
        }
    }
}
