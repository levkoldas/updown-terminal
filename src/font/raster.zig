const std = @import("std");
const c = @import("c");
const collection = @import("collection.zig");
const alloc = std.heap.c_allocator;

pub const Key = struct {
    glyph: u32,
    face: u16,
    px: u16,
    style: u2,
    // Additional scale to fit a proportional fallback in its grid span.
    fit: u16 = 65535,
    // Terminal columns available to a standalone fallback. Zero means the
    // shaper owns placement (primary text or positioned cluster members).
    span: u16 = 0,
    // Scheduling hint only. Both paths produce identical pixels; a
    // queued request and an immediate lookup share one reservation.
    ascii: bool = false,

    // The public key has padding and sub-byte fields. Pack only its values
    // so both caches can hash a single fixed-size input without streaming
    // each field separately or depending on undefined padding bytes.
    fn words(key: Key) [2]u64 {
        return .{
            key.glyph | (@as(u64, key.face) << 32) | (@as(u64, key.px) << 48),
            key.fit | (@as(u64, key.span) << 16) | (@as(u64, key.style) << 32),
        };
    }

    pub const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            const input = key.words();
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&input));
        }

        pub fn eql(_: Context, a: Key, b: Key) bool {
            const x = a.words();
            const y = b.words();
            return x[0] == y[0] and x[1] == y[1];
        }
    };
};

pub const Bitmap = struct {
    left: i16,
    top: i16,
    w: u16,
    h: u16,
    color: bool,
    /// Packed rows, either R8 coverage or premultiplied RGBA8.
    pixels: []const u8,

    pub fn deinit(self: Bitmap) void {
        alloc.free(self.pixels);
    }
};

pub fn render(faces: *collection.Faces, source: *const collection.Source, key: Key, grid: ?collection.Metrics) !Bitmap {
    const face = try faces.get(source, key.px);
    const ft = face.ft;
    const slot = ft.*.glyph;
    const bold = !source.color and key.style & 1 != 0 and ft.*.style_flags & c.FT_STYLE_FLAG_BOLD == 0;
    const italic = !source.color and key.style & 2 != 0 and ft.*.style_flags & c.FT_STYLE_FLAG_ITALIC == 0;
    const synthetic = @as(u2, @intFromBool(bold)) | (@as(u2, @intFromBool(italic)) << 1);
    // Fitting the same native image into several spans (or scaling one
    // emoji strike to several sizes) needn't hint or decode it again.
    // Never trust an FT slot after a failed load or a metrics-only call.
    if (face.rendered == null or face.rendered.?.glyph != key.glyph or face.rendered.?.synthetic != synthetic) {
        face.rendered = null;
        // FreeType can embolden a bitmap but oblique only works on an
        // outline. Don't silently lose italics at embedded strike sizes.
        // Bitmap-only faces ignore FT_LOAD_NO_BITMAP.
        const extra: c.FT_Int32 = if (italic) c.FT_LOAD_NO_BITMAP else if (bold) 0 else c.FT_LOAD_RENDER;
        if (c.FT_Load_Glyph(ft, key.glyph, collection.load_flags | extra) != 0) return error.LoadGlyph;
        const advance = slot.*.advance.x;
        if (bold) c.FT_GlyphSlot_Embolden(slot);
        if (italic) c.FT_GlyphSlot_Oblique(slot);
        if (slot.*.format != c.FT_GLYPH_FORMAT_BITMAP and c.FT_Render_Glyph(slot, c.FT_RENDER_MODE_NORMAL) != 0)
            return error.RenderGlyph;
        face.rendered = .{ .glyph = key.glyph, .synthetic = synthetic, .advance = advance };
    }
    const scale = if (key.fit == 65535) face.scale else face.scale * @as(f64, @floatFromInt(key.fit)) / 65535;
    const src = slot.*.bitmap;
    if (grid) |m| {
        if (!empty(src)) return fitBitmap(src, slot.*.bitmap_left, slot.*.bitmap_top, face.rendered.?.advance, scale, @as(u32, key.span) * m.cw, m);
    }
    return convert(src, slot.*.bitmap_left, slot.*.bitmap_top, scale);
}

// FreeType permits a null buffer with zero pitch even when a degenerate
// outline still has dimensions. There are no bearings or pixels to upload.
fn empty(src: c.FT_Bitmap) bool {
    return src.width == 0 or src.rows == 0 or src.pitch == 0;
}

fn blankRow(src: c.FT_Bitmap, y: usize) !bool {
    const bytes = row(src, y);
    switch (src.pixel_mode) {
        c.FT_PIXEL_MODE_GRAY => return std.mem.allEqual(u8, bytes[0..src.width], 0),
        // Premultiplied color is zero wherever alpha is zero.
        c.FT_PIXEL_MODE_BGRA => return std.mem.allEqual(u8, bytes[0 .. @as(usize, src.width) * 4], 0),
        c.FT_PIXEL_MODE_MONO, c.FT_PIXEL_MODE_GRAY2, c.FT_PIXEL_MODE_GRAY4 => {
            // Neither pitch padding nor the unused low bits are ink.
            for (0..src.width) |x| if (gray(src.pixel_mode, bytes, x) != 0) return false;
            return true;
        },
        else => return error.BitmapFormat,
    }
}

fn blankColumn(src: c.FT_Bitmap, x: usize) !bool {
    switch (src.pixel_mode) {
        c.FT_PIXEL_MODE_BGRA => for (0..src.rows) |y| {
            if (row(src, y)[x * 4 + 3] != 0) return false;
        },
        c.FT_PIXEL_MODE_GRAY, c.FT_PIXEL_MODE_MONO, c.FT_PIXEL_MODE_GRAY2, c.FT_PIXEL_MODE_GRAY4 => for (0..src.rows) |y| {
            if (gray(src.pixel_mode, row(src, y), x) != 0) return false;
        },
        else => return error.BitmapFormat,
    }
    return true;
}

// An advance is not an ink box. A negative bearing can paint the previous
// cell, and the renderer clips above/below the row. Shrink only when needed,
// then clamp the rounded bearings so the last pixel also stays in bounds.
fn fitBitmap(src: c.FT_Bitmap, left: c_int, top: c_int, advance: c_long, scale: f64, width: u32, grid: collection.Metrics) !Bitmap {
    const target: f64 = @floatFromInt(width);
    const natural = @as(f64, @floatFromInt(advance)) / 64;
    var ink = src;
    var origin: f64 = @floatFromInt(left);
    var trim: usize = 0;
    // Do not shrink or shift a strike just to fit transparent side bearings.
    // Most bitmaps are already contained in their advance; skip the scan.
    const full_width: f64 = @floatFromInt(src.width);
    if (origin < 0 or origin + full_width > natural) {
        const desired = if (natural > 0) @min(scale, target / natural) else scale;
        const x = if (natural > 0) target / 2 + (origin - natural / 2) * desired else origin * desired;
        if (x < 0 or x + full_width * desired > target) {
            var end: usize = src.width;
            while (trim < end and try blankColumn(src, trim)) trim += 1;
            while (end > trim and try blankColumn(src, end - 1)) end -= 1;
            ink.width = @intCast(end - trim);
            if (ink.width == 0) return convert(ink, 0, 0, scale);
            origin += @floatFromInt(trim);
        }
    }
    const horizontal = @min(scale, target / @max(natural, @as(f64, @floatFromInt(ink.width))));
    const baseline: f64 = @floatFromInt(grid.baseline);
    const height: f64 = @floatFromInt(grid.ch);
    var bearing_y: f64 = @floatFromInt(top);
    // Embedded strikes often include transparent rows. Only scan them
    // when the bitmap would otherwise shift the baseline or shrink the
    // entire glyph to keep those empty rows inside the terminal line.
    if (bearing_y * horizontal > baseline or (@as(f64, @floatFromInt(src.rows)) - bearing_y) * horizontal > height - baseline) {
        var first: usize = 0;
        var end: usize = src.rows;
        while (first < end and try blankRow(src, first)) first += 1;
        while (end > first and try blankRow(src, end - 1)) end -= 1;
        const skip = if (src.pitch < 0) src.rows - end else first;
        ink.rows = @intCast(end - first);
        if (ink.rows == 0) return convert(ink, 0, 0, horizontal);
        ink.buffer += skip * @abs(src.pitch);
        bearing_y -= @floatFromInt(first);
    }
    const ratio = boundedScale(ink, @min(horizontal, height / @as(f64, @floatFromInt(ink.rows))));
    // Centering and the scaled bearing share one pixel grid. Rounding
    // each separately shifts ink a pixel when both have fractional parts.
    // Clamp before narrowing: an extreme bearing need not discard ink
    // that fits once translated back into its assigned cell.
    var result = try convertRegion(ink, trim, 0, 0, ratio);
    const x = if (natural > 0) target / 2 + (origin - natural / 2) * ratio else origin * ratio;
    const right: f64 = @floatFromInt(width - result.w);
    result.left = @intFromFloat(std.math.clamp(@round(x), 0, @min(32767, right)));
    const y = bearing_y * ratio;
    result.top = @intFromFloat(std.math.clamp(@round(y), baseline - @as(f64, @floatFromInt(grid.ch - result.h)), baseline));
    return result;
}

fn bearing(value: c_int, scale: f64) !i16 {
    if (scale == 1) return std.math.cast(i16, value) orelse error.GlyphTooLarge;
    const v = @round(@as(f64, @floatFromInt(value)) * scale);
    if (v < -32768 or v > 32767) return error.GlyphTooLarge;
    return @intFromFloat(v);
}

pub const max_bitmap_size = 256;
pub const max_bytes = max_bitmap_size * max_bitmap_size * 4;

// Even at a legal pixel size, glyph overhang or a multi-cell ligature can
// exceed an atlas page. Scale both axes and the bearings together.
fn boundedScale(src: c.FT_Bitmap, scale: f64) f64 {
    const extent = @max(src.width, src.rows);
    if (scale == 1 and extent <= max_bitmap_size) return scale;
    const edge: f64 = @floatFromInt(extent);
    return if (edge * scale > max_bitmap_size) max_bitmap_size / edge else scale;
}

fn convert(src: c.FT_Bitmap, left: c_int, top: c_int, scale: f64) !Bitmap {
    return convertRegion(src, 0, left, top, boundedScale(src, scale));
}

// Trim in pixels, not bytes: a packed strike can start midway into a byte.
fn convertRegion(src: c.FT_Bitmap, trim: usize, left: c_int, top: c_int, scale: f64) !Bitmap {
    const color = src.pixel_mode == c.FT_PIXEL_MODE_BGRA;
    const channels: usize = if (color) 4 else 1;
    var result: Bitmap = .{
        .left = 0,
        .top = 0,
        .w = 0,
        .h = 0,
        .color = color,
        .pixels = &.{},
    };
    // A space and an empty outline are successful, cacheable glyphs.
    if (empty(src)) return result;
    result.left = try bearing(left, scale);
    result.top = try bearing(top, scale);
    switch (src.pixel_mode) {
        c.FT_PIXEL_MODE_MONO, c.FT_PIXEL_MODE_GRAY2, c.FT_PIXEL_MODE_GRAY4, c.FT_PIXEL_MODE_GRAY, c.FT_PIXEL_MODE_BGRA => {},
        else => return error.BitmapFormat,
    }
    const w: usize = if (scale == 1) src.width else @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(src.width)) * scale)));
    const h: usize = if (scale == 1) src.rows else @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(src.rows)) * scale)));
    std.debug.assert(w <= max_bitmap_size and h <= max_bitmap_size);
    const pixels = try alloc.alloc(u8, w * h * channels);
    // FT_PIXEL_MODE_GRAY can use fewer than 256 levels. Keep low-depth
    // samples in their native range until the final rounding operation.
    const reduced = src.pixel_mode == c.FT_PIXEL_MODE_GRAY and src.num_grays > 1 and src.num_grays < 256;
    if (w == src.width and h == src.rows) {
        if (reduced) {
            const peak = src.num_grays - 1;
            for (0..h) |y| {
                const bytes = row(src, y);
                for (pixels[y * w ..][0..w], bytes[trim..][0..w]) |*dst, sample| {
                    dst.* = @intCast((@as(u16, sample) * 255 + peak / 2) / peak);
                }
            }
        } else if (src.pixel_mode == c.FT_PIXEL_MODE_GRAY and src.pitch == w) {
            @memcpy(pixels, src.buffer[0..pixels.len]);
        } else for (0..h) |y| {
            const bytes = row(src, y);
            const dst = pixels[y * w * channels ..][0 .. w * channels];
            switch (src.pixel_mode) {
                c.FT_PIXEL_MODE_GRAY => @memcpy(dst, bytes[trim..][0..w]),
                c.FT_PIXEL_MODE_BGRA => for (0..w) |x| {
                    const j = (x + trim) * 4;
                    dst[x * 4 ..][0..4].* = .{ bytes[j + 2], bytes[j + 1], bytes[j], bytes[j + 3] };
                },
                else => for (dst, trim..) |*p, x| {
                    p.* = gray(src.pixel_mode, bytes, x);
                },
            }
        }
    } else if (color) {
        // Each sum is bounded by 255 * source area. Keep all four
        // channels in one 128-bit vector for ordinary emoji strikes.
        if (@as(usize, src.width) * src.rows <= std.math.maxInt(u32) / 255)
            resample(4, u32, src, trim, w, h, pixels, 255)
        else
            resample(4, usize, src, trim, w, h, pixels, 255);
    } else {
        resample(1, usize, src, trim, w, h, pixels, if (reduced) src.num_grays - 1 else 255);
    }
    result.w = @intCast(w);
    result.h = @intCast(h);
    result.pixels = pixels;
    return result;
}

fn row(src: c.FT_Bitmap, y: usize) [*]const u8 {
    const storage_y = if (src.pitch < 0) src.rows - 1 - y else y;
    return src.buffer + storage_y * @abs(src.pitch);
}

fn gray(mode: u8, bytes: [*]const u8, x: usize) u8 {
    return switch (mode) {
        c.FT_PIXEL_MODE_GRAY => bytes[x],
        c.FT_PIXEL_MODE_MONO => ((bytes[x / 8] >> @as(u3, @intCast(7 - x % 8))) & 1) * 255,
        c.FT_PIXEL_MODE_GRAY2 => ((bytes[x / 4] >> @as(u3, @intCast(6 - 2 * (x % 4)))) & 3) * 85,
        c.FT_PIXEL_MODE_GRAY4 => ((bytes[x / 2] >> @as(u3, @intCast(4 - 4 * (x % 2)))) & 15) * 17,
        else => unreachable,
    };
}

inline fn samplePixel(comptime channels: usize, mode: u8, bytes: [*]const u8, x: usize) @Vector(channels, u8) {
    if (channels == 1) return .{gray(mode, bytes, x)};
    return bytes[4 * x ..][0..4].*;
}

/// Exact area filter in integer subpixel coordinates. In particular a tiny
/// emoji samples the *entire* strike, with no halos at transparent edges.
/// One source pixel covers w*h units and one destination pixel sw*sh units.
fn resample(comptime channels: usize, comptime Weight: type, src: c.FT_Bitmap, trim: usize, w: usize, h: usize, pixels: []u8, peak: usize) void {
    const Lanes = @Vector(channels, Weight);
    const sw: usize = src.width;
    const sh: usize = src.rows;
    const area = sw * sh;
    const divisor = if (peak == 255) area else area * peak;
    // All channels share the same denominator. For d <= 2^20, multiplying
    // by ceil(2^48 / d) adds less than 1/d to any rounded numerator below
    // 256d, so truncation is exact even one unit below a rounding boundary.
    const reciprocal = if (divisor <= 1 << 20) ((@as(u64, 1) << 48) + divisor - 1) / divisor else 0;
    // Advance the quotient and remainder of x * sw / w together. This
    // removes both horizontal boundary divisions from every output pixel,
    // including when a strike is enlarged and several pixels share sx0.
    const step = sw / w;
    const fraction = sw % w;
    for (0..h) |y| {
        const y0 = y * sh;
        const y1 = y0 + sh;
        const sy0 = y0 / h;
        const full_end = y1 / h;
        const sy1 = full_end + @intFromBool(y1 % h != 0);
        var sx0 = trim;
        var phase: usize = 0;
        for (0..w) |x| {
            const left: Weight = @intCast(w - phase);
            phase += fraction;
            var next = sx0 + step;
            if (phase >= w) {
                phase -= w;
                next += 1;
            }
            defer sx0 = next;
            const last = next - @intFromBool(phase == 0);
            const right: Weight = @intCast(if (phase == 0) w else phase);
            var sum: Lanes = @splat(0);
            // Group the entire band of fully covered rows. A large emoji
            // strike now needs at most three sets of vector weights per
            // output pixel, with no intermediate image or rounding.
            var sy = sy0;
            while (sy < sy1) {
                const dy: Weight = @intCast(@min(y1, (sy + 1) * h) - @max(y0, sy * h));
                const stop = if (dy == h) full_end else sy + 1;
                var a: Lanes = @splat(0);
                if (sx0 == last) {
                    while (sy < stop) : (sy += 1)
                        a += @as(Lanes, samplePixel(channels, src.pixel_mode, row(src, sy), sx0));
                    sum += a * @as(Lanes, @splat(src.width * dy));
                    continue;
                }
                var b: Lanes = @splat(0);
                var whole: Lanes = @splat(0);
                while (sy < stop) : (sy += 1) {
                    const bytes = row(src, sy);
                    a += @as(Lanes, samplePixel(channels, src.pixel_mode, bytes, sx0));
                    b += @as(Lanes, samplePixel(channels, src.pixel_mode, bytes, last));
                    for (sx0 + 1..last) |sx| {
                        whole += @as(Lanes, samplePixel(channels, src.pixel_mode, bytes, sx));
                    }
                }
                const horizontal = a * @as(Lanes, @splat(left)) + whole * @as(Lanes, @splat(@intCast(w))) + b * @as(Lanes, @splat(right));
                sum += horizontal * @as(Lanes, @splat(dy));
            }
            inline for (0..channels) |ch| {
                const v: usize = sum[ch];
                const coverage = if (peak == 255) v else v * 255;
                const rounded = coverage + divisor / 2;
                const rgba = [4]usize{ 2, 1, 0, 3 };
                const dst = if (channels == 4) rgba[ch] else ch;
                pixels[(y * w + x) * channels + dst] = @intCast(if (reciprocal != 0) (rounded * reciprocal) >> 48 else rounded / divisor);
            }
        }
    }
}

test "oversized primary and fitted glyphs preserve aspect, ink and bearings within one page" {
    var pixels: [512 * 2]u8 = @splat(0);
    pixels[0] = 255;
    pixels[pixels.len - 1] = 255;
    const wide: c.FT_Bitmap = .{ .width = 512, .rows = 2, .pitch = 512, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &pixels };
    const primary = try convert(wide, -8, 2, 1);
    defer primary.deinit();
    try std.testing.expectEqual(256, primary.w);
    try std.testing.expectEqual(1, primary.h);
    try std.testing.expectEqual(-4, primary.left);
    try std.testing.expectEqual(1, primary.top);
    try std.testing.expectEqual(64, primary.pixels[0]);
    try std.testing.expectEqual(64, primary.pixels[255]);

    var color: [2 * 4 * 4]u8 = @splat(255);
    const tall: c.FT_Bitmap = .{ .width = 2, .rows = 4, .pitch = 8, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &color };
    const fitted = try fitBitmap(tall, 0, 4, 2 * 64, 128, 320, .{ .cw = 320, .ch = 600, .baseline = 480 });
    defer fitted.deinit();
    try std.testing.expectEqual(128, fitted.w);
    try std.testing.expectEqual(256, fitted.h);
    try std.testing.expectEqual(96, fitted.left);
    try std.testing.expectEqual(256, fitted.top);
    try std.testing.expect(std.mem.allEqual(u8, fitted.pixels, 255));
}

test "fallback ink fits negative bearings, descenders and oversized strikes without clipping" {
    var pixels: [24]u8 = @splat(255);
    const src: c.FT_Bitmap = .{ .width = 6, .rows = 4, .pitch = 6, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &pixels };
    const grid: collection.Metrics = .{ .cw = 8, .ch = 6, .baseline = 4 };
    const overhang = try fitBitmap(src, -3, 7, 8 * 64, 1, 8, grid);
    defer overhang.deinit();
    try std.testing.expectEqual(0, overhang.left);
    try std.testing.expectEqual(4, overhang.top);
    try std.testing.expectEqualSlices(u8, &pixels, overhang.pixels);
    const descender = try fitBitmap(src, 3, -1, 6 * 64, 1, 8, grid);
    defer descender.deinit();
    try std.testing.expectEqual(2, descender.left);
    try std.testing.expectEqual(2, descender.top);
    const narrow = try fitBitmap(src, -2, 8, 4 * 64, 1, 3, grid);
    defer narrow.deinit();
    try std.testing.expectEqual(3, narrow.w);
    try std.testing.expectEqual(2, narrow.h);
    try std.testing.expectEqual(0, narrow.left);
    try std.testing.expectEqualSlices(u8, pixels[0..6], narrow.pixels);
    const tall = try fitBitmap(src, 0, 4, 6 * 64, 2, 16, grid);
    defer tall.deinit();
    try std.testing.expectEqual(6, tall.h);
    try std.testing.expectEqual(4, tall.top);
    try std.testing.expectEqual(4, tall.left);
}

test "empty strike rows cannot shrink fallback ink or move it off the baseline" {
    const grid: collection.Metrics = .{ .cw = 2, .ch = 3, .baseline = 2 };
    var bytes = [_]u8{ 0, 0, 9, 0, 0, 9, 5, 6, 9, 3, 4, 9, 1, 2, 9, 0, 0, 9 };
    const upward: c.FT_Bitmap = .{ .width = 2, .rows = 6, .pitch = -3, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &bytes };
    const fitted = try fitBitmap(upward, 0, 3, 2 * 64, 1, 2, grid);
    defer fitted.deinit();
    try std.testing.expectEqual(2, fitted.top);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, fitted.pixels);
    var bits = [_]u8{ 0x3f, 0x3f, 0xbf, 0x7f, 0x3f };
    const mono: c.FT_Bitmap = .{ .width = 2, .rows = 5, .pitch = 1, .pixel_mode = c.FT_PIXEL_MODE_MONO, .buffer = &bits };
    const marked = try fitBitmap(mono, 0, 3, 2 * 64, 1, 2, grid);
    defer marked.deinit();
    try std.testing.expectEqual(1, marked.top);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, marked.pixels);
}

test "transparent overhang does not shrink or shift packed and pitched fallback ink" {
    const grid: collection.Metrics = .{ .cw = 4, .ch = 2, .baseline = 2 };
    var bytes = [_]u8{ 0, 5, 6, 7, 8, 0, 255, 0, 1, 2, 3, 4, 0, 255 };
    const upward: c.FT_Bitmap = .{ .width = 6, .rows = 2, .pitch = -7, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &bytes };
    const fitted = try fitBitmap(upward, -1, 2, 4 * 64, 1, 4, grid);
    defer fitted.deinit();
    try std.testing.expectEqual(0, fitted.left);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, fitted.pixels);
    var bits = [_]u8{ 0x43, 0x0b };
    const mono: c.FT_Bitmap = .{ .width = 6, .rows = 2, .pitch = 1, .pixel_mode = c.FT_PIXEL_MODE_MONO, .buffer = &bits };
    const packed_ink = try fitBitmap(mono, -1, 2, 4 * 64, 1, 4, grid);
    defer packed_ink.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 0, 0, 0, 255 }, packed_ink.pixels);
}

test "a scaled color strike filters only the visible interval of an overhang" {
    var bytes = [_]u8{ 0, 0, 0, 0, 0, 0, 100, 100, 0, 0, 200, 200, 60, 0, 0, 60, 80, 0, 0, 80, 0, 0, 0, 0 };
    const src: c.FT_Bitmap = .{ .width = 6, .rows = 1, .pitch = 24, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &bytes };
    const image = try fitBitmap(src, -1, 1, 4 * 64, 1, 2, .{ .cw = 2, .ch = 2, .baseline = 1 });
    defer image.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 150, 0, 0, 150, 0, 0, 70, 70 }, image.pixels);
}

test "fractional fallback bearings and centering share a single rounding step" {
    var pixels: [8 * 4]u8 = @splat(255);
    const src: c.FT_Bitmap = .{ .width = 8, .rows = 4, .pitch = 8, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &pixels };
    const grid: collection.Metrics = .{ .cw = 8, .ch = 6, .baseline = 4 };
    const centered = try fitBitmap(src, 1, 3, 10 * 64, 0.5, 8, grid);
    defer centered.deinit();
    try std.testing.expectEqual(4, centered.w);
    try std.testing.expectEqual(2, centered.left);
    try std.testing.expectEqual(2, centered.top);
    const clamped = try fitBitmap(src, 100000, -100000, 0, 0.5, 8, grid);
    defer clamped.deinit();
    try std.testing.expectEqual(4, clamped.left);
    try std.testing.expectEqual(0, clamped.top);
}

test "pitched bitmap rows, packed coverage and empty glyphs" {
    var bytes = [_]u8{ 0x40, 0xff, 0x80, 0xff };
    var src: c.FT_Bitmap = .{ .width = 2, .rows = 2, .pitch = -2, .pixel_mode = c.FT_PIXEL_MODE_MONO, .buffer = &bytes };
    const mono = try convert(src, -1, 3, 1);
    defer mono.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, mono.pixels);
    src.pixel_mode = c.FT_PIXEL_MODE_GRAY;
    src.width = 1;
    const gray_bitmap = try convert(src, 0, 1, 1);
    defer gray_bitmap.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 128, 64 }, gray_bitmap.pixels);
    const space = try convert(.{}, 0, 0, 1);
    defer space.deinit();
    try std.testing.expectEqual(0, space.pixels.len);
    const degenerate = try convert(.{ .width = 3, .rows = 9, .pixel_mode = c.FT_PIXEL_MODE_GRAY }, 0, 0, 1);
    defer degenerate.deinit();
    try std.testing.expectEqual(0, degenerate.pixels.len);
}

test "unscaled BGRA honors row pitch and reduced gray levels cover the full range" {
    var bytes = [_]u8{ 12, 24, 36, 48, 0, 0, 1, 2, 3, 255, 0, 0 };
    const color = try convert(.{ .width = 1, .rows = 2, .pitch = -6, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &bytes }, 0, 0, 1);
    defer color.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 36, 24, 12, 48 }, color.pixels);
    var values = [_]u8{ 0, 1, 2, 3 };
    const src: c.FT_Bitmap = .{ .width = 4, .rows = 1, .pitch = 4, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .num_grays = 4, .buffer = &values };
    const full = try convert(src, 0, 0, 1);
    defer full.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 0, 85, 170, 255 }, full.pixels);
    const half = try convert(src, 0, 0, 0.5);
    defer half.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 43, 213 }, half.pixels);
}

test "fractional strike filtering rounds only after both axes and honors upward rows" {
    var pixels: [8 * 7]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = @intCast((6 - i / 8) * 32 + (i % 8) * 7);
    const src: c.FT_Bitmap = .{ .width = 8, .rows = 7, .pitch = -8, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &pixels };
    const bitmap = try convert(src, 0, 0, 0.35);
    defer bitmap.deinit();
    // Horizontal averages: 6.125, 24.5, 42.875. Rounding 24.5 before
    // adding the lower row's 32 * 33/7 would give 176 instead of 175.
    try std.testing.expectEqualSlices(u8, &.{ 47, 66, 84, 157, 175, 194 }, bitmap.pixels);
}

test "enlarged strikes share source pixels and repeat exact boundaries on each row" {
    var pixels = [_]u8{ 0, 4, 8, 12, 16, 20, 24, 28 };
    const src: c.FT_Bitmap = .{ .width = 4, .rows = 2, .pitch = 4, .pixel_mode = c.FT_PIXEL_MODE_GRAY, .buffer = &pixels };
    const image = try convert(src, 0, 0, 1.5);
    defer image.deinit();
    try std.testing.expectEqualSlices(u8, &.{
        0,  2,  4,  8,  10, 12,
        8,  10, 12, 16, 18, 20,
        16, 18, 20, 24, 26, 28,
    }, image.pixels);
}

test "color strike half steps round up exactly across the full byte range" {
    var pixels: [510 * 2 * 4]u8 = undefined;
    for (0..255) |i| {
        const a: u8 = @intCast(i);
        const b = a + 1;
        pixels[i * 8 ..][0..8].* = .{ a, a, a, b, a, b, b, b };
        pixels[510 * 4 + i * 8 ..][0..8].* = .{ a, a, a, b, a, a, b, b };
    }
    const src: c.FT_Bitmap = .{ .width = 510, .rows = 2, .pitch = 510 * 4, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &pixels };
    const image = try convert(src, 0, 0, 0.5);
    defer image.deinit();
    for (0..255) |i| {
        const a: u8 = @intCast(i);
        try std.testing.expectEqualSlices(u8, &.{ a + 1, a, a, a + 1 }, image.pixels[i * 4 ..][0..4]);
    }
}

test "downscaled BGRA includes whole interior texels in native channel order" {
    var bytes = [_]u8{
        10, 20, 30, 40, 50, 60, 70, 80,  90, 100, 110, 120, 0, 0, 0, 0,
        0,  0,  0,  0,  30, 60, 90, 120, 0,  0,   0,   0,   0, 0, 0, 0,
    };
    const src: c.FT_Bitmap = .{ .width = 3, .rows = 2, .pitch = -16, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &bytes };
    const image = try convert(src, 0, 0, 1.0 / 3.0);
    defer image.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 50, 40, 30, 60 }, image.pixels);
}

test "downscaled color bands weight interior and shared rows without early rounding" {
    // The two output rows each cover 3.5 input rows. Only row three is
    // shared; padding must never be interpreted as a fourth pixel.
    var bytes: [7 * 16]u8 = @splat(255);
    for (0..7) |y| {
        const v: u8 = @intCast(y * 30);
        bytes[y * 16 ..][0..12].* = .{ 0, 0, v, v, 0, v, 0, v, v, 0, 0, v };
    }
    const src: c.FT_Bitmap = .{ .width = 3, .rows = 7, .pitch = -16, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &bytes };
    const image = try convert(src, 0, 0, 1.0 / 3.0);
    defer image.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 47, 47, 47, 141, 13, 13, 13, 39 }, image.pixels);
}

test "opaque strike interiors retain high channel sums across fractional edges" {
    var bytes: [136 * 128 * 4]u8 = undefined;
    for (0..136 * 128) |i| bytes[i * 4 ..][0..4].* = .{ 1, 127, 254, 255 };
    const src: c.FT_Bitmap = .{ .width = 136, .rows = 128, .pitch = 136 * 4, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &bytes };
    const image = try convert(src, 0, 0, 16.0 / 109.0);
    defer image.deinit();
    try std.testing.expectEqual(20, image.w);
    try std.testing.expectEqual(19, image.h);
    for (0..20 * 19) |i| try std.testing.expectEqualSlices(u8, &.{ 254, 127, 1, 255 }, image.pixels[i * 4 ..][0..4]);
}

test "color strike area filter includes fractional overlap and preserves premultiplication" {
    var pixels = [_]u8{ 0, 0, 255, 255, 0, 0, 0, 0, 120, 60, 0, 120 };
    const src: c.FT_Bitmap = .{ .width = 3, .rows = 1, .pitch = 12, .pixel_mode = c.FT_PIXEL_MODE_BGRA, .buffer = &pixels };
    const bitmap = try convert(src, -3, 6, 2.0 / 3.0);
    defer bitmap.deinit();
    try std.testing.expect(bitmap.color);
    try std.testing.expectEqual(-2, bitmap.left);
    try std.testing.expectEqual(4, bitmap.top);
    try std.testing.expectEqualSlices(u8, &.{ 170, 0, 0, 170, 0, 40, 80, 80 }, bitmap.pixels);
}
