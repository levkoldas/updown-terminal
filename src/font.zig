//! Render-thread font engine. One instance is shared by all windows and
//! pixel sizes. The only cross-thread traffic is the raster job FIFO.
const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const uucode = @import("uucode");
const collection = @import("font/collection.zig");
const bitmap = @import("font/raster.zig");
const Worker = @import("font/worker.zig");
const alloc = std.heap.c_allocator;
const Font = @This();

pub const Metrics = collection.Metrics;
pub const Key = bitmap.Key;
pub const Bitmap = bitmap.Bitmap;
pub const max_bitmap_size = bitmap.max_bitmap_size;
pub const Glyph = struct { key: Key, col: u16, x: i16, y: i16 };

fd: c_int,
worker: *Worker,
cache: Worker.Cache = .{},
faces: collection.Faces,
// Only the regular primary defines the grid. A fallback glyph shouldn't
// have to reopen that face, evict another script, or disturb the pair of
// hot shaping faces just to retrieve six bytes of metrics.
grids: [collection.Faces.capacity]struct { px: u16 = 0, value: Metrics = undefined } = @splat(.{}),
recent_grid: usize = 0,
next_grid: usize = 0,
family: ?[:0]const u8,
ligatures: bool,
catalogs: [4]?collection.Catalog = @splat(null),
color_faces: std.ArrayList(RasterFace) = .empty,
buffer: *c.hb_buffer_t,
words: *Words,
glyphs: std.ArrayList(Glyph) = .empty,

// HarfBuzz retains both input and position arrays when cleared. Keep the
// common case hot without retaining outlier rows (e.g. huge mark stacks).
const retained_run = 2048;

fn newBuffer() !*c.hb_buffer_t {
    const buffer = c.hb_buffer_create() orelse return error.OutOfMemory;
    errdefer c.hb_buffer_destroy(buffer);
    if (c.hb_buffer_allocation_successful(buffer) == 0) return error.OutOfMemory;
    // Clear contents, not these invariants, between shaping runs. Marks
    // already grouped by the VT share an index; independent cells do not.
    // Removing default ignorables merges a leading control into the next
    // cluster, stealing that cell's origin. Let them shape as usual and
    // discard the invisible glyphs only after measuring cluster boundaries.
    c.hb_buffer_set_invisible_glyph(buffer, c.HB_CODEPOINT_INVALID);
    c.hb_buffer_set_cluster_level(buffer, c.HB_BUFFER_CLUSTER_LEVEL_MONOTONE_CHARACTERS);
    return buffer;
}

pub fn init(self: *Font) !void {
    try self.initConfigured(collection.default_family, true);
}

pub fn initConfigured(self: *Font, family: [:0]const u8, ligatures: bool) !void {
    // Style catalogs open lazily, possibly after the settings have been freed.
    const owned = if (std.mem.eql(u8, family, collection.default_family)) null else try alloc.dupeSentinel(u8, family, 0);
    errdefer if (owned) |name| alloc.free(name);
    const buffer = try newBuffer();
    errdefer c.hb_buffer_destroy(buffer);
    const words = try alloc.create(Words);
    errdefer alloc.destroy(words);
    words.* = .{};
    var faces = try collection.Faces.init();
    errdefer faces.deinit();
    var regular = try collection.Catalog.initConfigured(0, family);
    errdefer regular.deinit();
    const worker = try Worker.create();
    self.* = .{
        .fd = worker.fd,
        .worker = worker,
        .faces = faces,
        .family = owned,
        .ligatures = ligatures,
        .buffer = buffer,
        .words = words,
    };
    self.catalogs[0] = regular;
}

pub fn deinit(self: *Font) void {
    self.worker.destroy();
    self.cache.deinit();
    self.faces.deinit();
    self.color_faces.deinit(alloc);
    for (&self.catalogs) |*slot| if (slot.*) |*cat| cat.deinit();
    if (self.family) |name| alloc.free(name);
    c.hb_buffer_destroy(self.buffer);
    self.words.deinit();
    alloc.destroy(self.words);
    self.glyphs.deinit(alloc);
    self.* = undefined;
}

fn catalog(self: *Font, style: u2) !*collection.Catalog {
    const slot = &self.catalogs[style];
    if (slot.* == null) slot.* = try collection.Catalog.initConfigured(style, self.family orelse collection.default_family);
    return &slot.*.?;
}

const RasterFace = struct { style: u2, face: u16 };

// The rasterizer never synthesizes bold or oblique on color faces. If
// several style catalogs selected the same file and named instance, use
// the first one's stable address for the worker, pixel cache and atlas.
// Do this once per shaped run, not per glyph or on cache hits.
fn colorFace(self: *Font, source: *const collection.Source, requested: RasterFace) !RasterFace {
    for (self.color_faces.items) |id| {
        if (source.sameFace(&self.catalogs[id.style].?.sources[id.face])) return id;
    }
    try self.color_faces.append(alloc, requested);
    return requested;
}

pub fn metrics(self: *Font, px: u16) !Metrics {
    if (px == 0) return error.FontSize;
    if (self.grids[self.recent_grid].px == px) return self.grids[self.recent_grid].value;
    for (&self.grids, 0..) |*grid, i| {
        if (grid.px == 0) break;
        if (grid.px == px) {
            self.recent_grid = i;
            return grid.value;
        }
    }
    const cat = try self.catalog(0);
    const value = try (try self.faces.get(&cat.sources[0], px)).metrics();
    self.grids[self.next_grid] = .{ .px = px, .value = value };
    self.recent_grid = self.next_grid;
    self.next_grid = (self.next_grid + 1) % self.grids.len;
    return value;
}

pub fn drain(self: *Font) !void {
    try self.worker.drain(&self.cache);
}

/// Release pixel slices borrowed by the current batch of atlas uploads.
pub fn finishUploads(self: *Font) void {
    self.cache.finishUploads();
}

/// Pixels are borrowed until finishUploads() or deinit(). Prime inexpensive
/// ASCII on first use instead of leaving a new window empty for a frame or
/// warming unused fonts/sizes. A saturated worker guarantees a completion
/// wakeup. Let each window make one batch of synchronous progress, then
/// retry misses on redraw instead of decoding the entire tail inline.
pub fn raster(self: *Font, key: Key) !?Bitmap {
    if (try self.cache.reserve(key)) |hit| return hit;
    errdefer self.cache.cancel(key);
    const source = &self.catalogs[key.style].?.sources[key.face];
    const grid = if (key.span != 0) try self.metrics(key.px) else null;
    if (!key.ascii and try self.worker.enqueue(source, key, grid)) return null;
    const result = try bitmap.render(&self.faces, source, key, grid);
    try self.cache.insert(key, result, .borrowed);
    if (!key.ascii) self.cache.overflow_rasters += 1;
    return result;
}

// A gap is a safe context boundary. Keep the entire shaped span, including
// fallback keys and mark positions, rather than caching individual glyphs.
// Long paths and rows shouldn't displace the short words used by most text.
const Words = struct {
    const short_limit = 16;
    const long_limit = 256;
    const short_count = 32;
    const long_count = 8;
    // One vector probe per set. Keep the same 256 short slots, a screen
    // of ordinary spans (two or three codepoints per cell is common), and
    // one separate set for heavy stacks. None allocates glyphs up front.
    const Bucket = struct {
        tags: [8]u32 = @splat(0),
        victim: u3 = 0,

        fn matches(self: *const Bucket, h: u64) u8 {
            const tag: u32 = @truncate((h >> 32) | 1);
            const tags: @Vector(8, u32) = self.tags;
            return @bitCast(tags == @as(@TypeOf(tags), @splat(tag)));
        }

        fn publish(self: *Bucket, h: u64) void {
            self.tags[self.victim] = @truncate((h >> 32) | 1);
            self.victim +%= 1;
        }
    };
    const set_count = short_count + long_count + 1;
    // Learn one-glyph, context-independent cells from real Latin misses.
    // Keep the grid and smaller labels hot together. OpenType glyph
    // indices fit in 16 bits, so two sizes cost as much as one u32 map.
    const Independent = struct {
        px: u16 = 0,
        ids: [95]u16 = @splat(0),
        // A counter changes at its right edge first. A glyph learned in
        // final position needs only a safe left join when reused there;
        // it must never authorize a join to another cell on its right.
        tails: [95]u16 = @splat(0),

        fn learn(self: *Independent, cp: u32, id: u32, last: bool) void {
            const index = std.math.cast(u16, id) orelse return;
            self.tails[cp - 32] = index;
            if (!last) self.ids[cp - 32] = index;
        }

        fn glyph(self: *const Independent, style: u2, id: u32, col: u16) Glyph {
            return .{
                .key = .{ .face = 0, .px = self.px, .style = style, .glyph = id, .ascii = true },
                .col = col,
                .x = 0,
                .y = 0,
            };
        }

        // Validate and emit together. An unsafe join discards the entire
        // tentative prefix without publishing it or touching a word slot.
        fn emit(self: *const Independent, style: u2, points: []const u32, cols: []const u16, glyphs: *std.ArrayList(Glyph), comptime unchecked: bool) !bool {
            const last = points.len - 1;
            const tail = self.tails[points[last] - 32];
            if (tail == 0) return false;
            try glyphs.ensureUnusedCapacity(alloc, points.len);
            const out = glyphs.unusedCapacitySlice();
            for (points[0..last], cols[0..last], 0..) |cp, col, i| {
                if (unchecked and (!isAscii(cp) or col == cols[i + 1])) return false;
                const index = cp - 32;
                var id = self.ids[index];
                if (id == 0) {
                    if (!unchecked or @as(u32, col) + 1 == cols[i + 1]) return false;
                    id = self.tails[index];
                    if (id == 0) return false;
                }
                out[i] = self.glyph(style, id, col);
            }
            out[last] = self.glyph(style, tail, cols[last]);
            glyphs.items.len += points.len;
            return true;
        }
    };
    independent: [4][2]Independent = @splat(@splat(.{})),
    recent: [4]u1 = @splat(0),
    marks: [128]Word = @splat(.{}),
    buckets: [set_count]Bucket = @splat(.{}),
    entries: [set_count][8]Word = @splat(@splat(.{})),
    // Avoid caching one-off stacks and independently replayable rows.
    // Alternating mixed-script fields mustn't permanently veto each
    // other on a collision. A tag admits a word, never authorizes a hit.
    seen: [8]Bucket = @splat(.{}),

    fn deinit(self: *Words) void {
        for (&self.marks) |*entry| alloc.free(entry.storage);
        for (&self.entries) |*ways| {
            for (ways) |*entry| alloc.free(entry.storage);
        }
    }

    fn hash(px: u16, style: u2, points: []const u32) u64 {
        return std.hash.Wyhash.hash((@as(u64, px) << 2) | style, std.mem.sliceAsBytes(points));
    }

    fn learned(self: *Words, px: u16, style: u2) ?*Independent {
        if (px == 0) return null;
        const pair = &self.independent[style];
        const hot = &self.recent[style];
        if (pair[hot.*].px != px) {
            if (pair[hot.* ^ 1].px != px) return null;
            hot.* ^= 1;
        }
        return &pair[hot.*];
    }

    fn training(self: *Words, px: u16, style: u2) *Independent {
        if (self.learned(px, style)) |map| return map;
        self.recent[style] ^= 1;
        const map = &self.independent[style][self.recent[style]];
        map.* = .{ .px = px };
        return map;
    }

    fn marked(self: *Words, px: u16, style: u2, points: []const u32) *Word {
        const hash_key = points[0] +% points[1] *% 31 +% @as(u32, style) * 53 +% @as(u32, px) * 17;
        // Stacks with the same first and last mark often differ only
        // in an interior accent. Don't evict each other on every cell.
        var slot = hash_key;
        for (points[2..]) |cp| slot = slot *% 13 +% cp;
        return &self.marks[slot % self.marks.len];
    }

    fn learnMarks(self: *Words, map: *Independent, px: u16, style: u2, points: []const u32, cols: []const u16, info: []const c.hb_glyph_info_t, ink: []const Glyph) !void {
        const unicode = c.hb_unicode_funcs_get_default();
        var i: usize = 0;
        while (i < info.len) {
            var end = i + 1;
            while (end < info.len and info[end].cluster == info[i].cluster) end += 1;
            defer i = end;
            const last = end == info.len;
            const first = info[i].cluster;
            const next = if (last) points.len else info[end].cluster;
            if (!isAscii(points[first]) or next - first > short_limit or
                end - i > short_limit or cols[first] != cols[next - 1]) continue;
            // Never learn a partial cell or a cross-cell ligature.
            for (info[i..if (last) end else end + 1]) |g| {
                if (g.mask & c.HB_GLYPH_FLAG_UNSAFE_TO_CONCAT != 0) break;
            } else {
                if (next == first + 1) {
                    if (end == i + 1 and ink[i].x == 0 and ink[i].y == 0)
                        map.learn(points[first], ink[i].key.glyph, last);
                    continue;
                }
                const cell = points[first..next];
                const origins = cols[first..next];
                // Both learning and replay already prove all origins in
                // this cell are equal. Only the scalar sequence is needed.
                const entry = self.marked(px, style, cell);
                if (entry.lookup(px, style, cell, origins, true) != null) {
                    if (!last) entry.last_only = false;
                    continue;
                }
                // Restrict this path to Latin starters and combining marks.
                // Selectors and join controls can change scripts or faces.
                for (cell[1..]) |cp| {
                    if (c.hb_unicode_combining_class(unicode, cp) == 0) break;
                } else {
                    const dest = try entry.prepare(px, style, cell, origins, true, end - i);
                    entry.last_only = last;
                    @memcpy(dest, ink[i..end]);
                }
            }
        }
    }

    fn bucket(h: u64, len: usize) usize {
        if (len <= short_limit) return h % short_count;
        if (len <= long_limit) return short_count + h % long_count;
        return set_count - 1;
    }

    const Hit = struct {
        glyphs: []Glyph,
        origin: *u16,

        // For a whole-run hit we can publish the cached glyphs directly,
        // even after relocation. Input columns stay unchanged for matching.
        fn whole(self: Hit, col: u16) []const Glyph {
            if (col != self.origin.*) {
                for (self.glyphs) |*g| g.col = col + (g.col - self.origin.*);
                self.origin.* = col;
            }
            return self.glyphs;
        }
    };

    fn lookup(self: *Words, h: u64, px: u16, style: u2, points: []const u32, cols: []const u16, plain: bool) ?Hit {
        const index = bucket(h, points.len);
        const b = &self.buckets[index];
        var matches = b.matches(h);
        while (matches != 0) : (matches &= matches - 1) {
            const way = @ctz(matches);
            // A tag only rejects misses. Always compare the full key.
            if (self.entries[index][way].lookup(px, style, points, cols, plain)) |value| {
                if (b.victim == way) b.victim +%= 1;
                return value;
            }
        }
        return null;
    }

    fn store(self: *Words, h: u64, px: u16, style: u2, points: []const u32, cols: []const u16, plain: bool, glyphs: []const Glyph) !void {
        // Short plain fields always probe the independent map first.
        // Training on this miss may have made a word slot redundant.
        if (plain and points.len <= short_limit and points.len == glyphs.len) {
            if (self.learned(px, style)) |map| {
                const last = points.len - 1;
                if (map.tails[points[last] - 32] != 0) {
                    for (points[0..last]) |cp| {
                        if (map.ids[cp - 32] == 0) break;
                    } else return;
                }
            }
        } else if (!plain and points.len >= 2 and points.len <= short_limit and
            cols[0] == cols[cols.len - 1] and isAscii(points[0]))
        {
            // A learned accent already owns this entire cell. Admit a
            // second copy only on repeat misses (colliding mark slots).
            if (self.marked(px, style, points).lookup(px, style, points, cols, true) != null and !self.repeated(h)) return;
        }
        if (try self.reserve(h, px, style, points, cols, plain, glyphs.len)) |out| @memcpy(out, glyphs);
    }

    fn repeated(self: *Words, h: u64) bool {
        const previous = &self.seen[h / short_count % self.seen.len];
        if (previous.matches(h) != 0) return true;
        previous.publish(h);
        return false;
    }

    // The slot is published here. Only infallible writes may follow.
    fn reserve(self: *Words, h: u64, px: u16, style: u2, points: []const u32, cols: []const u16, plain: bool, count: usize) !?[]Glyph {
        const index = bucket(h, points.len);
        if (index == set_count - 1) {
            if (count > retained_run or !self.repeated(h)) return null;
        } else if (count > (if (index < short_count) @as(usize, short_limit) else long_limit)) return null;
        const b = &self.buckets[index];
        const way = b.victim;
        const out = try self.entries[index][way].prepare(px, style, points, cols, plain, count);
        b.publish(h);
        return out;
    }
};

// One grow-only allocation per occupied way, laid out as points, glyphs,
// then optional column origins. Plain text needs no column storage. Keep
// the high-water mark bounded by the same per-way limits as the tags.
const Word = struct {
    storage: []u32 = &.{},
    origin: u16 = undefined,
    px: u16 = undefined,
    style: u2 = undefined,
    layout: enum { plain, cell, columns } = undefined,
    len: u16 = 0,
    count: u16 = undefined,
    // Only the mark table needs this bit. Without a right witness, a
    // positioned cell may be replayed only at the end of a shaping run.
    last_only: bool = undefined,

    const stride = @divExact(@sizeOf(Glyph), @sizeOf(u32));

    fn lookup(self: *Word, px: u16, style: u2, points: []const u32, cols: []const u16, plain: bool) ?Words.Hit {
        if (self.len != points.len or self.px != px or self.style != style or (self.layout == .plain) != plain or
            !std.mem.eql(u32, self.storage[0..points.len], points)) return null;
        const end = points.len + @as(usize, self.count) * stride;
        if (self.layout == .cell) {
            if (!std.mem.allEqual(u16, cols[1..], cols[0])) return null;
        } else if (self.layout == .columns) {
            const stored: []const u16 = @ptrCast(self.storage[end..]);
            if (stored[0] == cols[0]) {
                if (!std.mem.eql(u16, stored[1..cols.len], cols[1..])) return null;
            } else {
                // Only the stored span is known monotone at this point. A
                // non-wrapping translation of its last (largest) offset
                // proves every translated offset fits in u16. We can then
                // compare modular deltas, including when moving left.
                const last = cols.len - 1;
                if (@as(u32, cols[last]) + stored[0] != @as(u32, stored[last]) + cols[0]) return null;
                const delta = cols[0] -% stored[0];
                var i: usize = 1;
                const V = @Vector(8, u16);
                while (i + 8 <= last) : (i += 8) {
                    const a: V = cols[i..][0..8].*;
                    const b: V = stored[i..][0..8].*;
                    if (@reduce(.Or, a -% b != @as(V, @splat(delta)))) return null;
                }
                for (cols[i..last], stored[i..last]) |a, b| if (a -% b != delta) return null;
            }
        }
        return .{ .glyphs = @ptrCast(self.storage[points.len..end]), .origin = &self.origin };
    }

    fn prepare(self: *Word, px: u16, style: u2, points: []const u32, cols: []const u16, plain: bool, count: usize) ![]Glyph {
        const end = points.len + count * stride;
        // Only monotone spans reach the cache. Equal endpoints identify
        // a single cell, including an entire stack of marks.
        const cell = cols[0] == cols[cols.len - 1];
        const need = if (plain or cell) end else end + (cols.len + 1) / 2;
        if (need > self.storage.len) {
            if (alloc.resize(self.storage, need)) {
                self.storage.len = need;
            } else {
                // Never copy the evicted word into a larger allocation.
                const fresh = try alloc.alloc(u32, need);
                alloc.free(self.storage);
                self.storage = fresh;
            }
        }
        self.origin = cols[0];
        self.px = px;
        self.style = style;
        self.len = @intCast(points.len);
        self.count = @intCast(count);
        self.layout = if (plain) .plain else if (cell) .cell else .columns;
        @memcpy(self.storage[0..points.len], points);
        if (self.layout == .columns) {
            const stored: []u16 = @ptrCast(self.storage[end..]);
            @memcpy(stored[0..cols.len], cols);
        }
        return @ptrCast(self.storage[points.len..end]);
    }
};

const Run = struct {
    start: usize,
    face: u16,
    script: c.hb_script_t,
    end_col: u32,
    clustered: bool = false,
    preserve_emoji: bool = false,
    ascii: bool = true,
    mirrored: bool = false,

    // Common punctuation can adopt an adjacent script on either side,
    // except when doing so would flip a mirrored symbol in its VT cell.
    fn accepts(self: Run, script: c.hb_script_t, mirrored: bool) bool {
        if (self.script == script) return true;
        if (script == c.HB_SCRIPT_COMMON) return !mirrored or c.hb_script_get_horizontal_direction(self.script) != c.HB_DIRECTION_RTL;
        if (self.script == c.HB_SCRIPT_COMMON) return !self.mirrored or c.hb_script_get_horizontal_direction(script) != c.HB_DIRECTION_RTL;
        return false;
    }

    // Only reuse a complete shaping run as a standalone word. The default
    // shaper and the CJK shapers have no joining context. For other
    // scripts an adjacent printable ASCII character stops joining on its
    // side, even when the run itself contains joining letters or marks.
    fn standalone(self: Run, context: []const u32, columns: []const u16) bool {
        const end = columns.len;
        switch (self.script) {
            c.HB_SCRIPT_LATIN, c.HB_SCRIPT_GREEK, c.HB_SCRIPT_CYRILLIC, c.HB_SCRIPT_HAN, c.HB_SCRIPT_HIRAGANA, c.HB_SCRIPT_KATAKANA, c.HB_SCRIPT_HANGUL, c.HB_SCRIPT_COMMON => {},
            else => {
                if (end != context.len and !isAscii(context[end])) return false;
                if (self.start != 0) {
                    const prev = context[self.start - 1];
                    if (!isAscii(prev)) return false;
                    // The Indic shaper consults pre-context for the init
                    // form of a left matra. A Latin letter suppresses it,
                    // unlike a counter or punctuation before the same word.
                    switch (self.script) {
                        c.HB_SCRIPT_BENGALI, c.HB_SCRIPT_DEVANAGARI, c.HB_SCRIPT_GUJARATI, c.HB_SCRIPT_GURMUKHI, c.HB_SCRIPT_KANNADA, c.HB_SCRIPT_MALAYALAM, c.HB_SCRIPT_ORIYA, c.HB_SCRIPT_TAMIL, c.HB_SCRIPT_TELUGU => if (std.ascii.isAlphabetic(@intCast(prev))) return false,
                        else => {},
                    }
                }
            },
        }
        // The saved origins prove every interior span. A two-column step
        // already passed shape()'s grapheme check, but a narrow allocation
        // may truncate a wide final cell, including an emoji with VS16.
        const col: u32 = columns[end - 1];
        if (end == context.len or self.end_col == col + 2) return true;
        var last = end - 1;
        while (last > self.start and columns[last - 1] == col) last -= 1;
        return vt.unicode.graphemeWidth(u32, context[last..end]).width != 2;
    }

    fn transparentMark(unicode: ?*c.hb_unicode_funcs_t, cp: u32) bool {
        // Unicode Joining_Type=T defaults to Mn, Me and Cf. These are
        // the exceptions from ArabicShaping.txt, including bidi isolates
        // and the join controls themselves, which must reach HarfBuzz.
        return switch (c.hb_unicode_general_category(unicode, cp)) {
            c.HB_UNICODE_GENERAL_CATEGORY_NON_SPACING_MARK, c.HB_UNICODE_GENERAL_CATEGORY_ENCLOSING_MARK => true,
            c.HB_UNICODE_GENERAL_CATEGORY_FORMAT => switch (cp) {
                0x600...0x605, 0x6dd, 0x890, 0x891, 0x8e2, 0x180e, 0x200c, 0x200d, 0x2066...0x2069, 0x110bd, 0x110cd => false,
                else => true,
            },
            else => cp == 0x1e94b, // Adlam nasalization mark
        };
    }

    // The Universal Shaping Engine also uses HarfBuzz's Arabic joining
    // state machine for the cursive scripts in ArabicShaping.txt.
    fn joining(self: Run) bool {
        return switch (self.script) {
            c.HB_SCRIPT_ARABIC, c.HB_SCRIPT_SYRIAC, c.HB_SCRIPT_ADLAM, c.HB_SCRIPT_CHORASMIAN, c.HB_SCRIPT_HANIFI_ROHINGYA, c.HB_SCRIPT_MANDAIC, c.HB_SCRIPT_MANICHAEAN, c.HB_SCRIPT_MONGOLIAN, c.HB_SCRIPT_NKO, c.HB_SCRIPT_OLD_UYGHUR, c.HB_SCRIPT_PHAGS_PA, c.HB_SCRIPT_PSALTER_PAHLAVI, c.HB_SCRIPT_SOGDIAN => true,
            else => false,
        };
    }

    // HarfBuzz keeps only five surrounding codepoints. Its Arabic shaper
    // skips transparent marks to find the first joining type on each side;
    // a stacked cell in another face can otherwise hide that letter. Supply
    // the context separately without copying text or consuming a joiner.
    fn addContext(self: Run, buf: *c.hb_buffer_t, context: []const u32, end: usize) u32 {
        var before = self.start;
        var after = end;
        if ((before > 5 or context.len - end > 5) and self.joining()) {
            const unicode = c.hb_unicode_funcs_get_default();
            // A mark-only run has no joining action. Don't rescan a long
            // stack for every face change inside it.
            for (context[self.start..end]) |cp| {
                if (transparentMark(unicode, cp)) continue;
                while (before != 0 and transparentMark(unicode, context[before - 1])) before -= 1;
                while (after != context.len and transparentMark(unicode, context[after])) after += 1;
                break;
            }
        }
        if (before != self.start and before != 0)
            c.hb_buffer_add_codepoints(buf, context.ptr, @intCast(before), @intCast(before), 0);
        const base = if (before == self.start) 0 else self.start;
        const first: u32 = @intCast(self.start - base);
        c.hb_buffer_add_codepoints(buf, context[base..].ptr, @intCast(context.len - base), first, @intCast(end - self.start));
        if (after != end)
            c.hb_buffer_add_codepoints(buf, context[after..].ptr, @intCast(context.len - after), 0, 0);
        return first;
    }
};

fn isAscii(cp: u32) bool {
    return cp >= 32 and cp < 127;
}

// The first scalar is known ASCII. Compare against widened columns so a
// wrap at 65535 is a real gap even when the low bits look consecutive.
fn asciiEnd(points: []const u32, cols: []const u16, start: usize) usize {
    var end = start + 1;
    const Lanes = @Vector(8, u32);
    while (end + 8 <= points.len) : (end += 8) {
        const cp: Lanes = points[end..][0..8].*;
        const col: @Vector(8, u16) = cols[end..][0..8].*;
        const expected = @as(Lanes, @splat(@as(u32, cols[end - 1]) + 1)) + std.simd.iota(u32, 8);
        const other: u8 = @bitCast(cp -% @as(Lanes, @splat(32)) >= @as(Lanes, @splat(95)));
        const gaps: u8 = @bitCast(@as(Lanes, col) != expected);
        if (other | gaps != 0) return end + @ctz(other | gaps);
    }
    while (end < points.len and cols[end] == @as(u32, cols[end - 1]) + 1 and isAscii(points[end])) end += 1;
    return end;
}

// A wide Common character may be CJK punctuation or a text-default
// symbol. Probing color first would select the wrong face and, for plain
// punctuation, walk the entire Fontconfig set before trying a text face.
fn emojiPresentation(cluster: []const u32) bool {
    // The VT ignores VS15/VS16 on bases without a standardized sequence.
    if (cluster.len > 1 and (cluster[1] == 0xfe0e or cluster[1] == 0xfe0f) and
        cluster[0] <= 0x10ffff and uucode.get(.is_emoji_vs_base, @intCast(cluster[0])))
        return cluster[1] == 0xfe0f;
    // A modifier or a selected component later in a ZWJ sequence can
    // request emoji presentation even when the first base is text-default.
    for (cluster, 0..) |cp, i| {
        if (cp > 0x10ffff) continue;
        if (uucode.get(.is_emoji_presentation, @intCast(cp))) return true;
        if (cp == 0xfe0f and i > 1 and cluster[i - 1] <= 0x10ffff and
            uucode.get(.is_emoji_vs_base, @intCast(cluster[i - 1]))) return true;
    }
    return false;
}

// A mark can supply the shaping script, but presentation belongs to the
// base. Keep that distinction without a second Unicode lookup per cell.
fn scriptOf(unicode: ?*c.hb_unicode_funcs_t, cluster: []const u32) struct { c.hb_script_t, bool } {
    // ASCII punctuation and digits belong to the terminal's LTR grid.
    if (isAscii(cluster[0])) return .{ c.HB_SCRIPT_LATIN, false };
    for (cluster, 0..) |cp, i| {
        const script = c.hb_unicode_script(unicode, cp);
        switch (script) {
            c.HB_SCRIPT_COMMON, c.HB_SCRIPT_INHERITED, c.HB_SCRIPT_UNKNOWN => continue,
            else => return .{ script, i != 0 },
        }
    }
    return .{ c.HB_SCRIPT_COMMON, true };
}

// The caller has proved monotone columns. Equal endpoints and the next
// origin suffice to exclude both a split cell and a longer mark stack.
fn sameCell(points: []const u32, cols: []const u16, at: usize, cluster: []const u32) bool {
    const next = at + cluster.len;
    return points[at] == cluster[0] and cols[next - 1] == cols[at] and
        (next == points.len or cols[next] != cols[at]) and
        std.mem.eql(u32, points[at + 1 .. next], cluster[1..]);
}

/// Codepoints in the same terminal cell carry the same column. The output
/// remains valid until the next shape(), independent of raster/cache churn.
pub fn shape(self: *Font, px: u16, style: u2, points: []const u32, cols: []const u16) ![]const Glyph {
    if (points.len != cols.len or points.len > std.math.maxInt(c_int)) return error.InvalidTextRun;
    if (self.glyphs.capacity > 2 * retained_run and points.len <= retained_run)
        self.glyphs.clearAndFree(alloc)
    else
        self.glyphs.clearRetainingCapacity();
    if (points.len == 0) return self.glyphs.items;
    // Only a primary with full ASCII coverage can train these maps.
    // Color changes often leave exactly one cell. Return a positioned
    // cell in place, without copying its glyphs into shaping scratch.
    if (points.len <= Words.short_limit and isAscii(points[0])) {
        if (points.len > 1 and cols[0] == cols[1]) {
            if (cols[0] == cols[cols.len - 1] and std.mem.allEqual(u16, cols[2..], cols[0])) {
                if (self.words.marked(px, style, points).lookup(px, style, points, cols, true)) |hit|
                    return hit.whole(cols[0]);
            }
        } else if (try self.emitShort(px, style, points, cols, .unchecked)) return self.glyphs.items;
    }
    const cat = try self.catalog(style);
    var probed_suffix = false;
    var sparse: ?struct { h: u64, start: usize, base: usize } = null;
    var start: usize = 0;
    while (start < points.len) {
        const starts_ascii = isAscii(points[start]);
        var end = if (starts_ascii) asciiEnd(points, cols, start) else start + 1;
        var marked = starts_ascii and end < points.len and cols[end] == cols[end - 1];
        const ascii = starts_ascii and !marked and (end == points.len or cols[end] != @as(u32, cols[end - 1]) + 1);
        // A mixed miss can reuse the scan up to (but not including) a
        // marked starter. The mark replay probe may clear `marked` below.
        const prefix = if (starts_ascii) end - start - @intFromBool(marked) else 0;
        // Every learned cell has its own safe boundaries. Even a
        // changed accent field with gaps can bypass whole-word churn.
        if (marked and cat.primary_ascii and points.len - start <= Words.short_limit) {
            if (try self.emitMarked(px, style, points[start..], cols[start..])) break;
            marked = false;
        }
        // Probe a whole sparse row even when its first field is plain.
        // Keep one mixed suffix probe after a changing ASCII prefix, but
        // never hash each successive field's suffix (quadratic on tables).
        const spaced = start == 0 and end != points.len and points.len > Words.short_limit;
        var probe: ?u64 = null;
        if ((spaced or (!ascii and !probed_suffix)) and points.len - start <= retained_run) {
            probed_suffix = !ascii;
            const h = Words.hash(px, style, points[start..]);
            if (self.words.lookup(h, px, style, points[start..], cols[start..], false)) |hit| {
                if (start == 0) return hit.whole(cols[0]);
                try self.relocate(hit, cols[start]);
                break;
            }
            probe = h;
        }
        if (!ascii) {
            while (end < points.len) : (end += 1) {
                const prev: u32 = cols[end - 1];
                if (cols[end] == prev + 1 or cols[end] == prev) continue;
                if (cols[end] != prev + 2) break;
                // A two-column step is contiguous only after a wide cell.
                // Include selectors when measuring that cell.
                var cell = end - 1;
                while (cell > start and cols[cell - 1] == prev) cell -= 1;
                // The previous identical cell already passed this check,
                // even for an entire ZWJ sequence or a selected keycap.
                const cluster = points[cell..end];
                if (cell - start >= cluster.len and prev == @as(u32, cols[cell - 1]) + 2) {
                    const prior = cell - cluster.len;
                    if ((prior == start or cols[prior - 1] != cols[prior]) and sameCell(points, cols, prior, cluster)) continue;
                }
                if (vt.unicode.graphemeWidth(u32, cluster).width != 2) break;
            }
        }
        // Reuse the full hash. Only a repeated layout warrants copying
        // the fields into a single slot, including on long sparse rows.
        if (end != points.len and sparse == null) {
            if (probe) |h| {
                if (self.words.repeated(h)) {
                    sparse = .{ .h = h, .start = start, .base = self.glyphs.items.len };
                } else if (spaced and ascii and cat.primary_ascii and isAscii(points[end]) and
                    try self.emitShort(px, style, points, cols, .unchecked))
                {
                    // A table of changing fields needs one reservation and
                    // one independent-cell pass, not a scan per gap. Keep
                    // the normal admission path for layouts seen twice.
                    return self.glyphs.items;
                }
            }
        }
        const text = points[start..end];
        const columns = cols[start..end];
        const whole = start == 0 and end == points.len;
        start = end;
        // Short independent fields (counters, offsets, hex dumps) are
        // cheaper to emit than to hash, copy and evict another word for.
        // Keep whole-word hits for long runs where zero-copy wins.
        if (!whole and ascii and cat.primary_ascii and try self.emitShort(px, style, text, columns, .plain)) continue;
        if (text.len > retained_run) {
            if (marked and cat.primary_ascii and try self.emitMarked(px, style, text, columns)) continue;
            _ = try self.shapeSpan(cat, px, style, text, columns, prefix);
            continue;
        }
        const miss = if (end == points.len) probe else null;
        const h = miss orelse Words.hash(px, style, text);
        if (miss == null) {
            if (self.words.lookup(h, px, style, text, columns, ascii)) |hit| {
                if (whole) return hit.whole(columns[0]);
                try self.relocate(hit, columns[0]);
                continue;
            }
        }
        if (whole and ascii and cat.primary_ascii) return self.primary(cat, px, style, text, columns, h);
        const base = self.glyphs.items.len;
        // A changing counter beside a reusable accent or a separate
        // script label needn't copy and evict a whole word every frame.
        // Long stacks already have their own admission filter in reserve().
        const replayed = marked and cat.primary_ascii and try self.emitMarked(px, style, text, columns);
        const split = !replayed and try self.shapeSpan(cat, px, style, text, columns, prefix);
        if ((replayed or split) and text.len <= Words.long_limit and !self.words.repeated(h)) continue;
        try self.words.store(h, px, style, text, columns, ascii, self.glyphs.items[base..]);
    }
    if (sparse) |suffix| {
        // A wrap or backwards jump invalidates the endpoint proof used
        // by Word.lookup. Check only on admission, never on a hit.
        const columns = cols[suffix.start..];
        for (columns[1..], columns[0 .. columns.len - 1]) |next, prev| {
            if (next < prev) break;
        } else try self.words.store(suffix.h, px, style, points[suffix.start..], columns, false, self.glyphs.items[suffix.base..]);
    }
    return self.glyphs.items;
}

fn emitShort(self: *Font, px: u16, style: u2, points: []const u32, cols: []const u16, comptime kind: enum { unchecked, plain }) !bool {
    if (kind == .plain and points.len > Words.short_limit) return false;
    const last = points.len - 1;
    if (kind == .unchecked and last != 0 and !isAscii(points[last])) return false;
    const map = self.words.learned(px, style) orelse return false;
    if (last == 0) {
        const id = map.tails[points[0] - 32];
        if (id == 0) return false;
        try self.glyphs.append(alloc, map.glyph(style, id, cols[0]));
        return true;
    }
    return map.emit(style, points, cols, &self.glyphs, kind == .unchecked);
}

fn relocate(self: *Font, hit: Words.Hit, col: u16) !void {
    if (col == hit.origin.*) return self.glyphs.appendSlice(alloc, hit.glyphs);
    const out = try self.glyphs.addManyAsSlice(alloc, hit.glyphs.len);
    for (out, hit.glyphs) |*dst, g| {
        dst.* = g;
        dst.col = col + (g.col - hit.origin.*);
    }
}

fn primary(self: *Font, cat: *collection.Catalog, px: u16, style: u2, points: []const u32, cols: []const u16, direct: ?u64) ![]const Glyph {
    const run: Run = .{ .start = 0, .face = 0, .script = c.HB_SCRIPT_LATIN, .end_col = @as(u32, cols[cols.len - 1]) + 1 };
    return self.finish(cat, run, px, style, points, cols, direct);
}

// An edited run may miss as a word but consist solely of previously
// witnessed independent cells. Either reuse every cell or reshape the
// entire span, including the tentative prefix and both sides of every join.
fn emitMarked(self: *Font, px: u16, style: u2, points: []const u32, cols: []const u16) !bool {
    const learned = self.words.learned(px, style);
    const base = self.glyphs.items.len;
    var complete = false;
    defer if (!complete) self.glyphs.shrinkRetainingCapacity(base);
    var i: usize = 0;
    while (i < points.len) {
        if (!isAscii(points[i])) return false;
        var end = i + 1;
        while (end < points.len and cols[end] == cols[i]) : (end += 1) {
            if (end - i == Words.short_limit) return false;
        }
        const col = cols[i];
        if (end == i + 1) {
            const map = learned orelse return false;
            const index = points[i] - 32;
            const id = if (end == points.len or @as(u32, col) + 1 != cols[end]) map.tails[index] else map.ids[index];
            if (id == 0) return false;
            try self.glyphs.append(alloc, map.glyph(style, id, col));
        } else {
            const entry = self.words.marked(px, style, points[i..end]);
            const hit = entry.lookup(px, style, points[i..end], cols[i..end], true) orelse return false;
            if (entry.last_only and end != points.len) {
                const step = @as(u32, cols[end]) -% col;
                if (step == 1 or (step == 2 and vt.unicode.graphemeWidth(u32, points[i..end]).width == 2)) return false;
            }
            const out = try self.glyphs.addManyAsSlice(alloc, hit.glyphs.len);
            for (out, hit.glyphs) |*dest, g| {
                dest.* = g;
                dest.col = col;
            }
        }
        i = end;
    }
    complete = true;
    return true;
}

// A split span has already probed its individual run caches in finish().
fn shapeSpan(self: *Font, cat: *collection.Catalog, px: u16, style: u2, points: []const u32, cols: []const u16, prefix: usize) !bool {
    if (prefix == points.len and cat.primary_ascii) {
        _ = try self.primary(cat, px, style, points, cols, null);
        return false;
    }
    const unicode = c.hb_unicode_funcs_get_default();
    var run: Run = undefined;
    var i: usize = 0;
    while (i < points.len) {
        const col = cols[i];
        var end = i + 1;
        while (end < points.len and cols[end] == col) end += 1;
        const cluster = points[i..end];
        const ascii = cluster.len == 1 and isAscii(cluster[0]);
        if (ascii and cat.primary_ascii) {
            // Consecutive plain ASCII already has the same script, face
            // and unit advance. Leave a marked base for its own cluster.
            if (i == 0) {
                end = prefix;
            } else {
                end = asciiEnd(points, cols, i);
                if (end < cols.len and cols[end] == cols[end - 1]) end -= 1;
            }
        } else {
            // Resolve repeated cells once, including accent stacks and ZWJ sequences.
            while (end + cluster.len <= points.len and sameCell(points, cols, end, cluster)) end += cluster.len;
        }
        const resolved, const weak_base = scriptOf(unicode, cluster);
        // A Hebrew or Arabic mark can supply the only strong script in
        // a cell. It mustn't turn a mirrored Common base into RTL ink.
        const mirrored = (resolved == c.HB_SCRIPT_COMMON or (cluster.len > 1 and
            c.hb_script_get_horizontal_direction(resolved) == c.HB_DIRECTION_RTL)) and
            c.hb_unicode_mirroring(unicode, cluster[0]) != cluster[0];
        const script: c.hb_script_t = if (mirrored) c.HB_SCRIPT_COMMON else resolved;
        const weak = script == c.HB_SCRIPT_COMMON;
        // The following origin gives the occupied width. Measure only the
        // final cell or an emoji candidate with a narrow VT allocation.
        const emoji = (weak_base or (cluster.len > 1 and cluster[1] == 0xfe0f)) and emojiPresentation(cluster);
        const wide = if (end == cols.len)
            !ascii and vt.unicode.graphemeWidth(u32, cluster).width == 2
        else
            emoji and (cols[end] - cols[end - 1] == 2 or vt.unicode.graphemeWidth(u32, cluster).width == 2);
        const color = wide and emoji;
        const id = if (ascii and cat.primary_ascii) 0 else switch (script) {
            c.HB_SCRIPT_THAI, c.HB_SCRIPT_LAO => try cat.resolveThai(cluster, color),
            else => try cat.resolve(cluster, color),
        };
        // A monochrome face can supply both programming ligatures and
        // emoji sequences. Keep their feature sets in separate runs.
        const preserve_emoji = !self.ligatures and emoji;
        if (i == 0 or id != run.face or preserve_emoji != run.preserve_emoji or !run.accepts(script, mirrored)) {
            // Give HarfBuzz both sides of the span, even when transparent
            // marks lie between joining characters in different faces.
            if (i != 0) _ = try self.finish(cat, run, px, style, points, cols[0..i], null);
            run = .{ .start = i, .face = id, .script = script, .end_col = undefined, .preserve_emoji = preserve_emoji };
        }
        if (!weak) run.script = script;
        run.mirrored = run.mirrored or mirrored;
        // In non-grapheme mode a selector may not have widened the VT cell.
        // Never fit a fallback over an occupied neighboring column.
        run.end_col = if (end < cols.len) cols[end] else @as(u32, cols[end - 1]) + 1 + @intFromBool(wide);
        run.clustered = run.clustered or cluster.len > 1;
        run.ascii = run.ascii and ascii;
        i = end;
    }
    _ = try self.finish(cat, run, px, style, points, cols, null);
    return run.start != 0;
}

fn offset(value: i64, unit: f64) i16 {
    if (value == 0) return 0;
    return @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(value)) * unit), -32768, 32767));
}

fn latinDest(self: *Font, px: u16, style: u2, points: []const u32, cols: []const u16, direct: ?u64, count: usize) ![]Glyph {
    if (direct) |h| if (try self.words.reserve(h, px, style, points, cols, true, count)) |out| return out;
    return self.glyphs.addManyAsSlice(alloc, count);
}

fn finish(self: *Font, cat: *collection.Catalog, run: Run, px: u16, style: u2, context: []const u32, columns: []const u16, direct: ?u64) ![]const Glyph {
    const cols = columns[run.start..];
    const points = context[run.start..columns.len];
    const part = points.len != context.len;
    // Long fields and labels share the repeat-only set with whole rows.
    const isolated = part and run.ascii and cat.primary_ascii and points.len <= retained_run;
    const label = part and !run.ascii and points.len <= retained_run and run.standalone(context, columns);
    // Apply the same short-field shortcut as shape() for Latin runs
    // inside a mixed word. A changing counter next to a CJK label need
    // not hash, copy or evict a word once every cell is independent.
    if (isolated and try self.emitShort(px, style, points, cols, .plain)) return self.glyphs.items;
    // A standalone Latin label is shaped with exactly the same context
    // as a whole row. A neighboring script shouldn't force a changing
    // counter and its accent cells back through HarfBuzz on each edit.
    const marked = run.clustered and run.face == 0 and cat.primary_ascii and run.script == c.HB_SCRIPT_LATIN and (!part or label);
    if (marked and label and points.len <= Words.short_limit and try self.emitMarked(px, style, points, cols)) return self.glyphs.items;
    const hash = if (isolated or label) Words.hash(px, style, points) else null;
    if (hash) |h| {
        if (self.words.lookup(h, px, style, points, cols, run.ascii)) |hit| {
            try self.relocate(hit, cols[0]);
            return self.glyphs.items;
        }
    }
    const source = &cat.sources[run.face];
    const fit = run.face != 0 or source.color;
    const simple = run.ascii and !fit and cat.primary_ascii;
    // Do not splice a fast prefix into an otherwise contextual run. Either
    // every boundary is independent on both sides or HB shapes all of it.
    const learned = if (simple and points.len > Words.short_limit) self.words.learned(px, style) else null;
    if (learned != null or (marked and label and points.len > Words.short_limit)) {
        const base = self.glyphs.items.len;
        const replayed = if (learned) |map|
            try map.emit(style, points, cols, &self.glyphs, false)
        else
            try self.emitMarked(px, style, points, cols);
        if (replayed) {
            const dest = self.glyphs.items[base..];
            if (direct orelse hash) |h| {
                if (points.len > Words.long_limit or self.words.repeated(h)) try self.words.store(h, px, style, points, cols, run.ascii, dest);
            }
            return dest;
        }
    }
    const face = try self.faces.get(source, px);
    const hb = try face.shaper();
    // Snapshot the scale while the face is borrowed. A later metrics()
    // lookup can evict it; the shaped buffer is independent of the font.
    const native_unit = face.scale / 64;
    const buf = if (points.len > retained_run) try newBuffer() else self.buffer;
    defer if (buf != self.buffer) c.hb_buffer_destroy(buf);
    c.hb_buffer_clear_contents(buf);
    const first: u32 = if (!part or run.ascii or label) blk: {
        c.hb_buffer_add_codepoints(buf, points.ptr, @intCast(points.len), 0, @intCast(points.len));
        break :blk 0;
    } else run.addContext(buf, context, columns.len);
    if (c.hb_buffer_allocation_successful(buf) == 0) return error.OutOfMemory;
    if (run.clustered) {
        // Bulk addition numbers codepoints, not cells. Collapse marks to
        // their base index before normalization or RTL reordering.
        const input = c.hb_buffer_get_glyph_infos(buf, null);
        for (1..cols.len) |j| {
            if (cols[j] == cols[j - 1]) input[j].cluster = input[j - 1].cluster;
        }
    }
    const rtl = run.script != c.HB_SCRIPT_LATIN and c.hb_script_get_horizontal_direction(run.script) == c.HB_DIRECTION_RTL;
    const props: c.hb_segment_properties_t = .{
        .script = run.script,
        .direction = if (rtl) c.HB_DIRECTION_RTL else c.HB_DIRECTION_LTR,
        .language = c.hb_language_get_default(),
    };
    c.hb_buffer_set_segment_properties(buf, &props);
    const ligatures = self.ligatures or run.preserve_emoji or source.color or run.joining();
    const plan = try face.shapePlan(&props, ligatures);
    const learn = if ((simple or marked) and c.strcmp(c.hb_shape_plan_get_shaper(plan), "ot") == 0)
        learned orelse self.words.training(px, style)
    else
        null;
    if (learn != null) c.hb_buffer_set_flags(buf, c.HB_BUFFER_FLAG_PRODUCE_UNSAFE_TO_CONCAT);
    defer if (learn != null) c.hb_buffer_set_flags(buf, c.HB_BUFFER_FLAG_DEFAULT);
    const features = collection.ligatureFeatures(ligatures);
    if (c.hb_shape_plan_execute(plan, hb, buf, features.ptr, @intCast(features.len)) == 0) return error.ShapeText;
    if (c.hb_buffer_allocation_successful(buf) == 0) return error.OutOfMemory;
    // Shape with native script direction for contextual forms. The VT owns
    // cell order, so restore ascending cluster indices without reversing the
    // shaped glyphs *within* an RTL cluster.
    if (rtl) c.hb_buffer_reverse_clusters(buf);
    var count: c_uint = 0;
    const info = c.hb_buffer_get_glyph_infos(buf, &count);
    // Leading controls and trailing selectors need no glyph storage, but
    // their original clusters still constrain the visible cells' spans.
    var i: usize = 0;
    while (i < count and info[i].codepoint == c.HB_CODEPOINT_INVALID) i += 1;
    if (i == count) return self.glyphs.items;
    var limit: usize = count;
    while (info[limit - 1].codepoint == c.HB_CODEPOINT_INVALID) limit -= 1;
    const pos = c.hb_buffer_get_glyph_positions(buf, null) orelse return error.ShapeText;
    // Only a primary with full printable coverage guarantees that even
    // a space has a real glyph rather than HB's invisible fallback.
    // A whole word can be shaped straight into the cache, even on a miss.
    if (simple) {
        // Keep direct-to-cache output for long words and substitutions.
        // A short one-to-one miss may train every cell, in which case the
        // next lookup bypasses the word cache altogether.
        const train_short = learn != null and points.len <= Words.short_limit and points.len == count;
        const dest = try self.latinDest(px, style, points, cols, if (train_short) null else direct, count);
        var x: i64 = 0;
        var y: i64 = 0;
        for (dest, 0..) |*g, j| {
            const p = pos[j];
            const first_in_cluster = j == 0 or info[j].cluster != info[j - 1].cluster;
            // Flags describe the boundary *before* a cluster. Reject
            // ligatures, multiple substitutions, offsets and unsafe joins.
            if (learn) |map| {
                if (first_in_cluster and p.x_offset == 0 and p.y_offset == 0 and
                    info[j].mask & c.HB_GLYPH_FLAG_UNSAFE_TO_CONCAT == 0)
                {
                    const last = j + 1 == count;
                    const next = if (last) points.len else info[j + 1].cluster;
                    if (next == info[j].cluster + 1 and (last or info[j + 1].mask & c.HB_GLYPH_FLAG_UNSAFE_TO_CONCAT == 0))
                        map.learn(points[info[j].cluster], info[j].codepoint, last);
                }
            }
            if (first_in_cluster) {
                x = 0;
                y = 0;
            }
            g.* = .{
                .key = .{ .face = run.face, .px = px, .style = style, .glyph = info[j].codepoint, .ascii = true },
                .col = cols[info[j].cluster],
                .x = offset(x + p.x_offset, native_unit),
                .y = offset(-(y + p.y_offset), native_unit),
            };
            x += p.x_advance;
            y += p.y_advance;
        }
        const store = if (train_short) direct orelse hash else hash;
        if (store) |h| try self.words.store(h, px, style, points, cols, true, dest);
        return dest;
    }
    // Interior controls still delimit clusters. On outlier rows count
    // visible glyphs before growing scratch, without a second pass over
    // ordinary rows or a buffer that already has enough room.
    var needed = limit - i;
    if (needed > retained_run and needed > self.glyphs.capacity - self.glyphs.items.len) {
        for (info[i..limit]) |g| needed -= @intFromBool(g.codepoint == c.HB_CODEPOINT_INVALID);
    }
    try self.glyphs.ensureUnusedCapacity(alloc, needed);
    const before = self.glyphs.items.len;
    const requested: RasterFace = .{ .style = style, .face = run.face };
    const raster_face = if (source.color) try self.colorFace(source, requested) else requested;
    var cw: u16 = 0;
    while (i < limit) {
        if (info[i].codepoint == c.HB_CODEPOINT_INVALID) {
            i += 1;
            continue;
        }
        const cluster = info[i].cluster;
        const start = cluster - first;
        const col = cols[start];
        // A trailing selector doesn't turn a singleton into positioned ink.
        var end = i + 1;
        var ink_end = end;
        while (end < count and info[end].cluster == cluster) : (end += 1) {
            if (info[end].codepoint != c.HB_CODEPOINT_INVALID) ink_end = end + 1;
        }
        const next = if (end == count) points.len else info[end].cluster - first;
        var key: Key = .{
            .face = raster_face.face,
            .px = px,
            .style = raster_face.style,
            .glyph = info[i].codepoint,
            .ascii = !source.color and (run.ascii or (isAscii(points[start]) and (next == start + 1 or cols[start + 1] != col))),
        };
        const span = if (fit) (if (end == count) run.end_col else @as(u32, cols[next])) - col else 0;
        // Ordinary text needs no pen or grid calculations. The raster
        // thread fits a standalone fallback by its actual ink and bearings.
        if (ink_end == i + 1 and pos[i].x_offset == 0 and pos[i].y_offset == 0 and span <= std.math.maxInt(u16)) {
            key.span = @intCast(span);
            self.glyphs.appendAssumeCapacity(.{ .key = key, .col = col, .x = 0, .y = 0 });
            i = end;
            continue;
        }
        var unit = native_unit;
        var shift: i16 = 0;
        if (fit) {
            // Positioned marks must share their base's transform.
            if (cw == 0) cw = (try self.metrics(px)).cw;
            const target: f64 = @floatFromInt(@as(u64, span) * cw);
            var advance: i64 = 0;
            for (pos[i..ink_end]) |p| advance += p.x_advance;
            const natural = @as(f64, @floatFromInt(advance)) * unit;
            if (natural > target) {
                key.fit = @intFromFloat(@max(1, @round(target * 65535 / natural)));
                unit *= @as(f64, @floatFromInt(key.fit)) / 65535;
            } else if (natural > 0) {
                shift = @intFromFloat(@min(32767, @round((target - natural) / 2)));
            }
        }
        // Preserve fractional advances inside a cluster, but snap the pen
        // back to the grid at its boundary so no error accumulates down a row.
        var x: i64 = 0;
        var y: i64 = 0;
        for (i..ink_end) |j| {
            key.glyph = info[j].codepoint;
            if (key.glyph == c.HB_CODEPOINT_INVALID) continue;
            self.glyphs.appendAssumeCapacity(.{
                .key = key,
                .col = col,
                .x = shift +| offset(x + pos[j].x_offset, unit),
                .y = offset(-(y + pos[j].y_offset), unit),
            });
            x += pos[j].x_advance;
            y += pos[j].y_advance;
        }
        i = end;
    }
    // A hidden control would invalidate the one-to-one info/ink indices.
    if (marked and learn != null and self.glyphs.items.len - before == count)
        try self.words.learnMarks(learn.?, px, style, points, cols, info[0..count], self.glyphs.items[before..]);
    if (hash) |h| try self.words.store(h, px, style, points, cols, false, self.glyphs.items[before..]);
    return self.glyphs.items;
}

const testing = std.testing;

test "configured family survives a move and settings reuse before lazy style matching" {
    var family: [5:0]u8 = "serif".*;
    var staged: Font = undefined;
    try staged.initConfigured(&family, true);
    var font = staged;
    staged = undefined;
    defer font.deinit();
    @memset(&family, 'x');
    const patterns = [_][*:0]const u8{
        "serif:spacing=mono",        "serif:spacing=mono:bold",
        "serif:spacing=mono:italic", "serif:spacing=mono:bold:italic",
    };
    for (patterns, 0..) |pattern, style| {
        const pat = c.FcNameParse(pattern) orelse return error.FontConfig;
        defer c.FcPatternDestroy(pat);
        try testing.expect(c.FcConfigSubstitute(null, pat, c.FcMatchPattern) != 0);
        c.FcDefaultSubstitute(pat);
        var result: c.FcResult = undefined;
        const match = c.FcFontMatch(null, pat, &result) orelse return error.NoFonts;
        defer c.FcPatternDestroy(match);
        var file: [*c]u8 = null;
        try testing.expect(c.FcPatternGetString(match, c.FC_FILE, 0, &file) == c.FcResultMatch);
        const cat = try font.catalog(@intCast(style));
        try testing.expectEqualStrings(std.mem.span(file), std.mem.span(cat.sources[0].file));
    }
}

test "disabled ligatures keep letters and programming operators in separate cells" {
    for ([_][:0]const u8{ "serif", "Fira Code" }) |family| {
        var font: Font = undefined;
        try font.initConfigured(family, false);
        defer font.deinit();
        const text = [_]u32{ 'f', 'f', 'i', '-', '>', '=', '=', '!' };
        const cols = [_]u16{ 0, 1, 2, 3, 4, 5, 6, 7 };
        const row = try font.shape(16, 0, &text, &cols);
        try testing.expectEqual(text.len, row.len);
        var ids: [text.len]u32 = undefined;
        for (row, cols, &ids) |g, col, *id| {
            try testing.expectEqual(col, g.col);
            id.* = g.key.glyph;
        }
        for (text, ids) |cp, id| {
            const single = try font.shape(16, 0, &.{cp}, &.{0});
            try testing.expectEqual(id, single[0].key.glyph);
        }
    }
}

test "disabling ligatures preserves Arabic joining and emoji sequences" {
    var normal: Font = undefined;
    try normal.init();
    defer normal.deinit();
    var plain: Font = undefined;
    try plain.initConfigured(collection.default_family, false);
    defer plain.deinit();
    const text = [_]u32{ 'ب', 'ل', 'ا', '👩', 0x200d, '💻', '1', 0xfe0f, 0x20e3 };
    const cols = [_]u16{ 0, 1, 2, 4, 4, 4, 7, 7, 7 };
    try testing.expectEqualSlices(Glyph, try normal.shape(16, 0, &text, &cols), try plain.shape(16, 0, &text, &cols));
}

test "grid origins survive cluster composition, style changes and face eviction" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    try testing.expectError(error.FontSize, font.metrics(0));
    try testing.expectError(error.InvalidTextRun, font.shape(16, 0, &.{'a'}, &.{}));
    try testing.expectEqual(0, (try font.shape(16, 0, &.{}, &.{})).len);
    const m = try font.metrics(16);
    try testing.expect(m.cw > 0 and m.baseline > 0 and m.ch >= m.baseline);
    const composed = try font.shape(16, 0, &.{ 'a', 0x301, 'B', 'X' }, &.{ 7, 7, 8, 65535 });
    try testing.expect(composed.len >= 3);
    for (composed[0 .. composed.len - 2]) |mark| try testing.expectEqual(7, mark.col);
    try testing.expectEqual(8, composed[composed.len - 2].col);
    const x = composed[composed.len - 1];
    try testing.expectEqual(65535, x.col);
    const pixels = (try font.raster(x.key)).?;
    try testing.expect(!pixels.color and pixels.w > 0 and pixels.h > 0);
    try testing.expectEqual(@as(usize, pixels.w) * pixels.h, pixels.pixels.len);
    try testing.expectEqualDeep(x, composed[composed.len - 1]);
    for (0..4) |s| {
        const styled = (try font.shape(16, @intCast(s), &.{'X'}, &.{0}))[0];
        try testing.expectEqual(s, styled.key.style);
        try testing.expect((try font.raster(styled.key)).?.pixels.len != 0);
    }
    for (17..48) |px| _ = try font.metrics(@intCast(px));
    const larger = (try font.shape(32, 0, &.{'X'}, &.{0}))[0];
    try testing.expect(!std.meta.eql(x.key, larger.key));
    try testing.expect((try font.raster(larger.key)).?.h > pixels.h);
    const again = (try font.shape(16, 0, &.{'X'}, &.{0}))[0];
    try testing.expectEqualDeep(x.key, again.key);
}

test "grid metrics survive independent face eviction and pixel size reuse" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const small = try font.metrics(12);
    const normal = try font.metrics(16);
    const source = &font.catalogs[0].?.sources[0];
    for (20..20 + collection.Faces.capacity) |px| _ = try font.faces.get(source, @intCast(px));
    try testing.expectEqualDeep(small, try font.metrics(12));
    try testing.expectEqualDeep(normal, try font.metrics(16));
    for (20..20 + collection.Faces.capacity) |px| _ = try font.metrics(@intCast(px));
    try testing.expectEqualDeep(normal, try font.metrics(16));
    try testing.expectEqualDeep(small, try font.metrics(12));
    try testing.expectError(error.FontSize, font.metrics(0));
}

test "outlier rows release shaping scratch without losing subsequent cached output" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const expected = (try font.shape(16, 0, &.{'X'}, &.{7}))[0];
    const points: [2 * retained_run + 1]u32 = @splat('X');
    var cols: [points.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i);
    const long = try font.shape(16, 0, &points, &cols);
    try testing.expectEqual(cols[cols.len - 1], long[long.len - 1].col);
    try testing.expectEqualDeep(expected, (try font.shape(16, 0, &.{'X'}, &.{7}))[0]);
    try testing.expect(font.glyphs.capacity <= 2 * retained_run);
    try testing.expect(c.hb_buffer_get_length(font.buffer) <= retained_run);
    try testing.expectEqual(2, (try font.shape(16, 0, &.{ 'X', 'Y' }, &.{ 1, 3 })).len);
}

test "relocated ASCII runs keep HarfBuzz substitutions and never join across gaps" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = [_]u32{ 'f', 'f', 'i', '-', '>', '=', '=' };
    const origin = [_]u16{ 0, 1, 2, 3, 4, 5, 6 };
    const first = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &text, &origin));
    defer testing.allocator.free(first);
    const high = [_]u16{ 65529, 65530, 65531, 65532, 65533, 65534, 65535 };
    const shifted = try font.shape(16, 0, &text, &high);
    try testing.expectEqual(first.len, shifted.len);
    for (first, shifted) |g, actual| {
        var expected = g;
        expected.col += high[0];
        try testing.expectEqualDeep(expected, actual);
    }
    const gap = [_]u16{ 2, 4, 6, 8, 10, 12, 14 };
    const separate = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &text, &gap));
    defer testing.allocator.free(separate);
    var count: usize = 0;
    for (text, gap) |cp, col| {
        const one = try font.shape(16, 0, &.{cp}, &.{col});
        try testing.expectEqualSlices(Glyph, one, separate[count..][0..one.len]);
        count += one.len;
    }
    try testing.expectEqual(separate.len, count);
    for (try font.shape(24, 1, &text, &origin)) |g| {
        try testing.expectEqual(24, g.key.px);
        try testing.expectEqual(1, g.key.style);
    }
}

test "long ASCII rows relocate contextual operators and reshape across a new gap" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const pattern = [_]u32{ 'f', 'f', 'i', '-', '>', '=' };
    var text: [48 * pattern.len]u32 = undefined;
    for (&text, 0..) |*cp, i| cp.* = pattern[i % pattern.len];
    var cols: [text.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i);
    const original = try testing.allocator.dupe(Glyph, try font.shape(16, 1, &text, &cols));
    defer testing.allocator.free(original);
    _ = try font.shape(16, 1, &text, &cols);
    for (&cols) |*col| col.* += 65000;
    for (original, try font.shape(16, 1, &text, &cols)) |*g, actual| {
        g.col += 65000;
        try testing.expectEqualDeep(g.*, actual);
    }
    for (cols[145..]) |*col| col.* += 1;
    var cold: Font = undefined;
    try cold.init();
    defer cold.deinit();
    try testing.expectEqualSlices(Glyph, try cold.shape(16, 1, &text, &cols), try font.shape(16, 1, &text, &cols));
}

test "sparse ASCII rows relocate without crossing edited gaps or wrapped fields" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const field = [_]u32{ 'f', 'f', 'i', '-', '>', '9' };
    var text: [field.len * 48]u32 = undefined;
    for (&text, 0..) |*cp, i| cp.* = field[i % field.len];
    var cols: [text.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i + i / field.len);
    for ([_]usize{ field.len * 4, text.len }) |n| {
        const end = cols[n - 1];
        for ([_]u16{ 0, 0, 65535 - end, 0, 65530 }, 0..) |origin, pass| {
            var moved = cols;
            for (moved[0..n]) |*col| col.* +%= origin;
            // Move a gap inside ffi while preserving the same endpoints.
            if (pass == 3) for (moved[1..field.len]) |*col| {
                col.* += 1;
            };
            var cold: Font = undefined;
            try cold.init();
            defer cold.deinit();
            try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, text[0..n], moved[0..n]), try font.shape(16, 0, text[0..n], moved[0..n]));
        }
    }
}

test "changing numeric fields and contextual operators match cold HarfBuzz runs" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var cols: [96]u16 = undefined;
    var warm: [cols.len]u32 = undefined;
    for (&cols, &warm, 0..) |*col, *cp, i| {
        col.* = @intCast(i + 100);
        cp.* = @intCast(32 + i % 95);
    }
    _ = try font.shape(16, 0, &warm, &cols);
    for ([_][]const u8{ "9537210864", "feedfaceBADC0DE", "ffi->!==<=>", "1/2=>AVi:j", "21279863" }, [_]u16{ 16, 16, 16, 16, 24 }) |text, px| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        for (text, 0..) |cp, i| warm[i] = cp;
        const points = warm[0..text.len];
        const columns = cols[0..text.len];
        const expected = try cold.shape(px, 0, points, columns);
        try testing.expectEqualSlices(Glyph, expected, try font.shape(px, 0, points, columns));
        // Move the same field and append Han text. The cold word and
        // any learned cells must agree even at the script boundary.
        warm[text.len] = '中';
        const mixed = try font.shape(px, 0, warm[0 .. text.len + 1], cols[1 .. text.len + 2]);
        try testing.expectEqual(cols[text.len + 1], mixed[expected.len].col);
        for (expected, mixed[0..expected.len]) |g, actual| {
            var shifted = g;
            shifted.col += 1;
            try testing.expectEqualDeep(shifted, actual);
        }
    }
}

test "learned field endings stay at safe boundaries across gaps, marks and ligatures" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    for ("0123456789fi>") |cp| _ = try font.shape(16, 0, &.{ '0', cp }, &.{ 0, 1 });
    const text = [_]u32{ '0', '7', '0', 'f', 'f', 'i', '0', '9' };
    const positions = [_][text.len]u16{
        .{ 0, 1, 2, 3, 4, 5, 6, 7 },
        .{ 0, 1, 4, 5, 6, 7, 11, 12 },
        .{ 0, 1, 2, 3, 4, 4, 5, 6 },
        .{ 65534, 65535, 0, 1, 2, 3, 4, 5 },
    };
    for (positions) |cols| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &text, &cols), try font.shape(16, 0, &text, &cols));
    }
}

test "aligned fields keep final-only digits, wrapped gaps and late graphemes separate" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    for ("0123456789fi>") |cp| _ = try font.shape(16, 0, &.{ '0', cp }, &.{ 0, 1 });
    var text = [_]u32{ '0', '0', '0', '0', '7', '0', '3', '0', '1', '0', '0', '0', '0', '9', '0', '2', '0', '0', '0', '0', '3' };
    var cols = [_]u16{ 65531, 65532, 65533, 65534, 65535, 0, 1, 4, 5, 8, 9, 10, 11, 12, 18, 19, 23, 24, 25, 26, 27 };
    for ([_]u32{ '0', 'f', 0x301, 0xfe0f }) |cp| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        text[17] = if (cp == 'f') 'f' else '0';
        text[18] = cp;
        text[19] = if (cp == 'f') 'i' else '0';
        cols[18] = if (isAscii(cp)) 25 else 24;
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &text, &cols), try font.shape(16, 0, &text, &cols));
    }
}

test "reused mixed spans distinguish occupied cells and relocate complete fallback clusters" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = [_]u32{ 'A', '❤', 0xfe0f, '中', 'x', 'a', 0x301, 'f', 'f', 'i', '=', '>', 'א', 'ב', '(', 'é', ')' };
    const cols = [_]u16{ 0, 1, 1, 3, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const expected = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &text, &cols));
    defer testing.allocator.free(expected);
    try testing.expectEqualSlices(Glyph, expected, try font.shape(16, 0, &text, &cols));
    var moved = cols;
    for (&moved) |*col| col.* += 65519;
    const shifted = try font.shape(16, 0, &text, &moved);
    try testing.expectEqual(expected.len, shifted.len);
    for (expected, shifted) |g, actual| {
        var relocated = g;
        relocated.col += 65519;
        try testing.expectEqualDeep(relocated, actual);
    }
    // Identical text and origin, but the selector hasn't widened its cell.
    var narrow = cols;
    for (narrow[3..]) |*col| col.* -= 1;
    const changed = try font.shape(16, 0, &text, &narrow);
    try testing.expectEqual(15, changed[changed.len - 1].col);
    try testing.expectEqualSlices(Glyph, expected, try font.shape(16, 0, &text, &cols));
}

test "Latin words between changing scripts retain substitutions and mark boundaries" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const word = [_]u32{ 'f', 'f', 'i', '=', '>' };
    const expected = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &word, &.{ 2, 3, 4, 5, 6 }));
    defer testing.allocator.free(expected);
    for ([_]u32{ '中', '日', '本' }, [_]u16{ 0, 65527, 1 }) |cp, start| {
        const text = [_]u32{cp} ++ word ++ [_]u32{cp};
        const cols = [_]u16{ start, start + 2, start + 3, start + 4, start + 5, start + 6, start + 7 };
        const mixed = try font.shape(16, 0, &text, &cols);
        const latin = mixed[1 .. mixed.len - 1];
        try testing.expectEqual(expected.len, latin.len);
        for (expected, latin) |g, actual| {
            var relocated = g;
            relocated.col += start;
            try testing.expectEqualDeep(relocated, actual);
        }
    }
    const marked = try font.shape(16, 0, &.{ '中', 'f', 'f', 'i', 0x301, '=', '>', '文' }, &.{ 0, 2, 3, 4, 4, 5, 6, 7 });
    try testing.expectEqual(7, marked[marked.len - 1].col);
    try testing.expectEqualSlices(Glyph, expected, try font.shape(16, 0, &word, &.{ 2, 3, 4, 5, 6 }));
}

test "CJK labels beside counters keep the last cell span and variation selectors" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    _ = try font.shape(16, 0, &.{ '中', '日' }, &.{ 0, 2 });
    for ([_]u16{ 5, 4, 5 }, 0..) |end, n| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        const start: u16 = if (n == 2) 65530 else 20;
        const points = [_]u32{ @intCast('1' + n), '中', '日', 'X' };
        const cols = [_]u16{ start, start + 1, start + 3, start + end };
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &points, &cols), try font.shape(16, 0, &points, &cols));
        const selected = [_]u32{ points[0], '中', '日', 0xe0100, 'X' };
        const positions = [_]u16{ start, start + 1, start + 3, start + 3, start + end };
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &selected, &positions), try font.shape(16, 0, &selected, &positions));
    }
}

test "mixed script fields retain interior gaps and wrapping origins after relocation" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var text = [_]u32{ '0', 'Δ', '2', '中', 'Δ', '中', 'é', 'я', 'e', 0x301 };
    const normal = [_]u16{ 0, 4, 5, 6, 10, 11, 13, 15, 19, 19 };
    const wrapped = [_]u16{ 0, 4, 5, 6, 1, 2, 4, 6, 19, 19 };
    for ([_][text.len]u16{ normal, normal, normal, wrapped, wrapped, wrapped, normal }, 0..) |positions, i| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        var cols = positions;
        if (i == 2 or i == 5) for (&cols) |*col| {
            col.* += 65535 - 19;
        };
        text[0] = @intCast('0' + i);
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 1, &text, &cols), try font.shape(16, 1, &text, &cols));
    }
}

test "long Arabic labels relocate between changing counters without losing joining or marks" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var points: [Words.long_limit + 4]u32 = undefined;
    var cols: [points.len]u16 = undefined;
    for (1..points.len - 1) |i| points[i] = if (i % 2 == 1) 'ب' else 0x64e;
    for ([_]u16{ 0, 24, 65000 }, 0..) |origin, n| {
        points[0] = @intCast('0' + n);
        points[points.len - 1] = @intCast('9' - n);
        for (&cols, 0..) |*col, i| col.* = origin + @as(u16, @intCast((i + 1) / 2));
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &points, &cols), try font.shape(16, 0, &points, &cols));
    }
}

test "mixed Latin prefixes keep marked bases and changed gaps out of plain word hits" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = [_]u32{ 'a', 'b', 'c', 'e', 0x301, '中', '文', 'X', 'Y' };
    const cols = [_]u16{ 0, 1, 2, 3, 3, 4, 6, 8, 9 };
    const original = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &text, &cols));
    defer testing.allocator.free(original);
    const mark = try font.shape(16, 0, text[3..5], cols[3..5]);
    const start = for (original, 0..) |g, i| {
        if (g.col == 3) break i;
    } else return error.MissingMarkedCell;
    try testing.expectEqualSlices(Glyph, mark, original[start..][0..mark.len]);
    var split = cols;
    for (split[2..]) |*col| col.* += 1;
    const separated = try font.shape(16, 0, &text, &split);
    try testing.expectEqual(10, separated[separated.len - 1].col);
    try testing.expectEqualSlices(Glyph, original, try font.shape(16, 0, &text, &cols));
}

test "ASCII batches break at wrapped columns and keep a marked final lane attached" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const points = [_]u32{ 'f', 'f', 'i', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'e', 0x301, 'X' };
    const cols = [_]u16{ 65534, 65535, 0, 1, 2, 3, 4, 5, 6, 7, 8, 8, 9 };
    const left = try testing.allocator.dupe(Glyph, try font.shape(16, 0, points[0..2], cols[0..2]));
    defer testing.allocator.free(left);
    const right = try testing.allocator.dupe(Glyph, try font.shape(16, 0, points[2..], cols[2..]));
    defer testing.allocator.free(right);
    const full = try font.shape(16, 0, &points, &cols);
    try testing.expectEqualSlices(Glyph, left, full[0..left.len]);
    try testing.expectEqualSlices(Glyph, right, full[left.len..]);
}

test "mixed ASCII batches leave a marked starter intact at every vector boundary" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = [_]u32{'中'} ++ @as([17]u32, @splat('1')) ++ [_]u32{ 'e', 0x301, '文' };
    var cols: [text.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i + 1);
    cols[0] = 0;
    cols[19] = cols[18];
    cols[20] = cols[18] + 1;
    const expected = try testing.allocator.dupe(Glyph, try font.shape(16, 0, text[18..20], cols[18..20]));
    defer testing.allocator.free(expected);
    for ([_]usize{ 8, 9, 10, 16, 17, 18 }) |n| {
        var points = text;
        const start = 18 - n;
        points[start] = '中';
        var columns = cols;
        columns[start] = columns[start + 1] - 2;
        const row = try font.shape(16, 0, points[start..], columns[start..]);
        try testing.expectEqualSlices(Glyph, expected, row[row.len - 1 - expected.len .. row.len - 1]);
        try testing.expectEqual(cols[20], row[row.len - 1].col);
    }
}

test "cached wide rows relocate safely and never span backwards origins" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text: [32]u32 = @splat('中');
    var cols: [text.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(2 * i);
    const original = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &text, &cols));
    defer testing.allocator.free(original);
    for (&cols) |*col| col.* += 65535 - 2 * (text.len - 1);
    const shifted = try font.shape(16, 0, &text, &cols);
    try testing.expectEqual(original.len, shifted.len);
    for (original, shifted) |g, actual| {
        var expected = g;
        expected.col += cols[0];
        try testing.expectEqualDeep(expected, actual);
    }
    cols[cols.len - 1] = 0;
    const split = try font.shape(16, 0, &text, &cols);
    try testing.expectEqual(0, split[split.len - 1].col);
}

test "relocated word hits reject interior shifts, wrapped endpoints and split cells" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const points: [19]u32 = @splat('中');
    var cols: [points.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i * 2 + 50);
    _ = try font.shape(16, 0, &points, &cols);
    for (&cols) |*col| col.* -= 50;
    const moved = try font.shape(16, 0, &points, &cols);
    for (moved, cols) |g, col| try testing.expectEqual(col, g.col);
    cols[8] -= 1;
    const split = try font.shape(16, 0, &points, &cols);
    for (split, cols) |g, col| try testing.expectEqual(col, g.col);
    for (&cols, 0..) |*col, i| col.* = 65520 +% @as(u16, @intCast(i * 2));
    const wrapped = try font.shape(16, 0, &points, &cols);
    for (wrapped, cols) |g, col| try testing.expectEqual(col, g.col);
    _ = try font.shape(16, 0, points[0..3], &.{ 4, 4, 4 });
    const apart = try font.shape(16, 0, points[0..3], &.{ 8, 10, 8 });
    try testing.expectEqual(10, apart[1].col);
}

test "changed accent combinations and late contextual tails match untrained shaping" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const warm = [_]u32{ 'A', 0x301, 'B', 0x301, 'c', 0x323, 0x301, 'f', 0x301, 'X' };
    _ = try font.shape(16, 0, &warm, &.{ 1, 1, 2, 2, 3, 3, 3, 4, 4, 5 });
    const text = [_]u32{ 'c', 0x323, 0x301, 'B', 0x301, 'A', 0x301, 'f', 'f', 'i', 'א' };
    const cols = [_]u16{ 9, 9, 9, 10, 10, 11, 11, 12, 13, 14, 15 };
    for ([_]usize{ 7, 10, 11, 7 }, [_]u16{ 16, 16, 16, 24 }) |n, px| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        const expected = try cold.shape(px, 0, text[0..n], cols[0..n]);
        try testing.expectEqualSlices(Glyph, expected, try font.shape(px, 0, text[0..n], cols[0..n]));
    }
}

test "changing fields retain final-only glyphs and positioned accents across sizes and styles" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = [_]u32{ '1', '1', '1', 'a', 0x323, 0x301, '2', 'a', 0x323, 0x302, '7' };
    const cols = [_]u16{ 5, 6, 7, 8, 8, 8, 10, 11, 11, 11, 12 };
    for ([_]u16{ 16, 12, 16, 22, 12, 16 }, [_]u2{ 0, 0, 1, 0, 0, 0 }) |px, style| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        _ = try font.shape(px, style, &.{'7'}, &.{10});
        _ = try font.shape(px, style, &.{ '1', '2', 'a', 0x323, 0x302, 'a', 0x323, 0x301, '1' }, &.{ 0, 1, 2, 2, 2, 3, 3, 3, 4 });
        try testing.expectEqualSlices(Glyph, try cold.shape(px, style, &text, &cols), try font.shape(px, style, &text, &cols));
        const digits = @as([20]u32, @splat('1')) ++ [_]u32{'7'};
        var positions: [digits.len]u16 = undefined;
        for (&positions, 0..) |*col, i| col.* = @intCast(65535 - positions.len + 1 + i);
        try testing.expectEqualSlices(Glyph, try cold.shape(px, style, &digits, &positions), try font.shape(px, style, &digits, &positions));
    }
}

test "isolated accents relocate without merging split or wrapped cells with the same endpoints" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const points = [_]u32{ 'a', 0x323, 0x302, 0x301 };
    const original = try testing.allocator.dupe(Glyph, try font.shape(16, 0, &points, &@as([points.len]u16, @splat(0))));
    defer testing.allocator.free(original);
    for ([_]u16{ 65535, 7, 0 }) |col| {
        const same: [points.len]u16 = @splat(col);
        const moved = try font.shape(16, 0, &points, &same);
        try testing.expectEqual(original.len, moved.len);
        for (original, moved) |g, actual| {
            var expected = g;
            expected.col = col;
            try testing.expectEqualDeep(expected, actual);
        }
        const split = [_]u16{ col, col, col +% 1, col };
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &points, &split), try font.shape(16, 0, &points, &split));
    }
}

test "counter edits beside a marked label preserve its script and right boundary" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var text = [_]u32{ '中', '1', 'a', 0x323, 0x302, 0x301, 'a', 0x323, 0x308, 0x301, 'f', '文' };
    var cols = [_]u16{ 0, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 6 };
    for ([_]u32{ '1', '2', '1', '2' }, 0..) |cp, i| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        text[1] = cp;
        if (i == 2) std.mem.swap(u32, &text[4], &text[8]);
        if (i == 3) text[11] = 'i';
        for (&cols) |*col| col.* += 3;
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &text, &cols), try font.shape(16, 0, &text, &cols));
    }
}

test "a varying plain prefix keeps final accents and contextual tails at their own origins" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    _ = try font.shape(16, 0, &.{ '1', '2', 'e', 0x301, 'a', 0x308 }, &.{ 0, 1, 2, 2, 3, 3 });
    const text = [_]u32{ '2', '1', 'e', 0x301, 'a', 0x308, 'f', 'f', 'i' };
    const cols = [_]u16{ 10, 11, 12, 12, 13, 13, 14, 15, 16 };
    for ([_]usize{ 6, 9, 4 }) |n| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        const expected = try cold.shape(16, 0, text[0..n], cols[0..n]);
        try testing.expectEqualSlices(Glyph, expected, try font.shape(16, 0, text[0..n], cols[0..n]));
    }
}

test "changing long counters keep terminal accents at gaps and reshape a late joined suffix" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    _ = try font.shape(16, 0, &.{ '1', '2', 'a', 0x301 }, &.{ 0, 1, 2, 2 });
    var text = @as([19]u32, @splat('1')) ++ [_]u32{ 'a', 0x301, '1', '2', 'a', 0x301 };
    var cols: [text.len]u16 = undefined;
    for (cols[0..20], 0..) |*col, i| col.* = @intCast(i);
    cols[20..].* = .{ 19, 21, 22, 23, 23 };
    for ([_]u32{ '2', '1', 'f' }) |digit| {
        var cold: Font = undefined;
        try cold.init();
        defer cold.deinit();
        text[18] = digit;
        if (digit == 'f') {
            text[21..24].* = .{ 'f', 'f', 'i' };
            cols[21..].* = .{ 20, 21, 22, 22 };
        }
        try testing.expectEqualSlices(Glyph, try cold.shape(16, 0, &text, &cols), try font.shape(16, 0, &text, &cols));
    }
}

test "long marked suffixes relocate across a changing field and respect interior gaps" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var text: [321]u32 = undefined;
    var cols: [text.len]u16 = undefined;
    text[0] = '1';
    cols[0] = 0;
    for (0..160) |i| {
        text[1 + 2 * i] = @intCast('A' + i % 26);
        text[2 + 2 * i] = 0x301;
        cols[1 + 2 * i] = @intCast(i + 2);
        cols[2 + 2 * i] = @intCast(i + 2);
    }
    const first = try testing.allocator.dupe(Glyph, try font.shape(16, 0, text[1..], cols[1..]));
    defer testing.allocator.free(first);
    for ([_]u16{ 3, 4, 65000 }) |origin| {
        text[0] += 1;
        for (cols[1..], 0..) |*col, i| col.* = @intCast(origin + i / 2);
        const mixed = try font.shape(16, 0, &text, &cols);
        try testing.expectEqual(first.len + 1, mixed.len);
        for (first, mixed[1..]) |g, actual| {
            var expected = g;
            expected.col += origin - 2;
            try testing.expectEqualDeep(expected, actual);
        }
    }
    for (cols[161..]) |*col| col.* += 1;
    const split = try font.shape(16, 0, &text, &cols);
    try testing.expectEqual(cols[cols.len - 1], split[split.len - 1].col);
    for (split) |g| try testing.expect(g.col != 65080);
}

test "script direction never reorders grid columns or separates combining marks" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const row = try font.shape(16, 0, &.{ 'A', 'א', 0x5b0, 'ב', 'X', 'Y' }, &.{ 4, 5, 5, 6, 7, 10 });
    var previous: u16 = 0;
    var seen: u16 = 0;
    for (row) |glyph| {
        try testing.expect(glyph.col >= previous);
        previous = glyph.col;
        seen |= @as(u16, 1) << @intCast(glyph.col);
    }
    try testing.expectEqual(0b10011110000, seen);
    const open = (try font.shape(16, 0, &.{'('}, &.{0}))[0];
    const close = (try font.shape(16, 0, &.{')'}, &.{3}))[0];
    const bracketed = try font.shape(16, 0, &.{ '(', 'ا', 'ب', ')' }, &.{ 0, 1, 2, 3 });
    try testing.expectEqualDeep(open, bracketed[0]);
    try testing.expectEqualDeep(close, bracketed[bracketed.len - 1]);
    const marked_open = (try font.shape(16, 0, &.{ '(', 0x34f }, &.{ 0, 0 }))[0];
    const marked_row = try font.shape(16, 0, &.{ '(', 0x34f, 'א' }, &.{ 0, 0, 1 });
    try testing.expectEqualDeep(marked_open, marked_row[0]);
}

test "invisible controls never inherit or expand neighboring grid cells" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const x = (try font.shape(16, 0, &.{'X'}, &.{9}))[0];
    const text = [_]u32{ 0x200e, 0x2066, 'X', 0x2069 };
    try testing.expectEqualSlices(Glyph, &.{x}, try font.shape(16, 0, &text, &.{ 7, 8, 9, 10 }));
    var moved = x;
    moved.col = 65534;
    try testing.expectEqualSlices(Glyph, &.{moved}, try font.shape(16, 0, &text, &.{ 65532, 65533, 65534, 65535 }));
    try testing.expectEqual(0, (try font.shape(16, 0, &.{ 0x200e, 0x2066, 0x2069 }, &.{ 0, 1, 2 })).len);
}

test "leading control bursts preserve the final cell without reserving a glyph per control" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var points: [2 * retained_run + 1]u32 = @splat(0x200e);
    points[points.len - 1] = 'X';
    var cols: [points.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i);
    const x = (try font.shape(16, 0, &.{'X'}, cols[cols.len - 1 ..]))[0];
    try testing.expectEqualSlices(Glyph, &.{x}, try font.shape(16, 0, &points, &cols));
    try testing.expect(font.glyphs.capacity <= retained_run);
}

test "interior controls preserve both cell origins without reserving invisible glyphs" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var points: [2 * retained_run + 1]u32 = @splat(0x200e);
    points[0] = 'X';
    points[points.len - 1] = 'X';
    var cols: [points.len]u16 = undefined;
    for (&cols, 0..) |*col, i| col.* = @intCast(i);
    const first = (try font.shape(16, 0, &.{'X'}, &.{0}))[0];
    var last = first;
    last.col = cols[cols.len - 1];
    try testing.expectEqualSlices(Glyph, &.{ first, last }, try font.shape(16, 0, &points, &cols));
    try testing.expect(font.glyphs.capacity <= retained_run);
}

test "a repeated symbol followed by a selector keeps the marked cell independent" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = (try font.shape(16, 0, &.{'❤'}, &.{0}))[0];
    const selected = (try font.shape(16, 0, &.{ '❤', 0xfe0f }, &.{ 2, 2 }))[0];
    const row = try font.shape(16, 0, &.{ '❤', '❤', '❤', 0xfe0f, 'X' }, &.{ 0, 1, 2, 2, 4 });
    try testing.expectEqualDeep(text, row[0]);
    try testing.expectEqualDeep(text.key, row[1].key);
    try testing.expectEqual(1, row[1].col);
    try testing.expectEqualDeep(selected, row[2]);
    try testing.expectEqual(4, row[3].col);
}

test "non-ASCII quotes keep their orientation in a shared RTL face" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    // Select one text face for the whole run. If the default resolver puts
    // the quotes in another face it already splits the HarfBuzz buffer.
    const cat = try font.catalog(0);
    try cat.loadAll();
    const sources = cat.sources;
    const colors = cat.colors;
    const face = for (sources, 0..) |source, i| {
        if (!source.color and c.FcCharSetHasChar(source.charset, '‹') != 0 and c.FcCharSetHasChar(source.charset, '›') != 0) break i;
    } else 0;
    cat.sources = sources[face..][0..1];
    cat.colors = .empty;
    defer {
        cat.sources = sources;
        cat.colors = colors;
    }
    const angle = (try font.shape(16, 0, &.{'‹'}, &.{1}))[0];
    const close = (try font.shape(16, 0, &.{'›'}, &.{3}))[0];
    const quoted = try font.shape(16, 0, &.{ '‹', 'א', '›' }, &.{ 1, 2, 3 });
    try testing.expectEqualDeep(angle, quoted[0]);
    try testing.expectEqualDeep(close, quoted[quoted.len - 1]);
    // The quotes themselves are Common. A script-specific mark in the
    // same cell must not reverse either of them in the terminal grid.
    const marked = try font.shape(16, 0, &.{ '‹', 0x5b0, 'א', '›', 0x5b0 }, &.{ 1, 1, 2, 3, 3 });
    for ([_]Glyph{ angle, close }) |base| {
        for (marked) |g| {
            if (g.col == base.col and g.key.glyph == base.key.glyph) break;
        } else return error.MissingQuote;
    }
}

test "a cached Bengali word preserves left matra forms after letters and counters" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const cat = try font.catalog(0);
    for ([_]u32{ '1', 'a', 'Z', '2' }) |prefix| {
        const text = [_]u32{ prefix, 0x995, 0x9c7 };
        const row = try font.shape(16, 0, &text, &.{ 0, 1, 1 });
        const word = for (row, 0..) |g, i| {
            if (g.col == 1) break row[i..];
        } else return error.MissingMarkedCell;
        // Compare with the actual font's init feature, shaping the same
        // single cell with the preceding character visible to HarfBuzz.
        const face = try font.faces.get(&cat.sources[word[0].key.face], 16);
        const hb = try face.shaper();
        const buf = font.buffer;
        c.hb_buffer_clear_contents(buf);
        c.hb_buffer_add_codepoints(buf, &text, text.len, 1, 2);
        try testing.expect(c.hb_buffer_allocation_successful(buf) != 0);
        const input = c.hb_buffer_get_glyph_infos(buf, null);
        input[1].cluster = input[0].cluster;
        c.hb_buffer_guess_segment_properties(buf);
        try testing.expect(c.hb_shape_full(hb, buf, null, 0, null) != 0);
        var count: c_uint = 0;
        const info = c.hb_buffer_get_glyph_infos(buf, &count);
        try testing.expectEqual(count, word.len);
        for (word, info[0..count]) |g, expected| try testing.expectEqual(expected.codepoint, g.key.glyph);
    }
}

test "Arabic joining survives a fallback face but stops at a missing grid column" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    // U+0750 is dual-joining like BEH, but often needs a different face.
    const pair = [_]u32{ 'ب', 0x0750 };
    const isolated = (try font.shape(16, 0, pair[0..1], &.{3}))[0];
    const spaced = try font.shape(16, 0, &.{ 'ب', 0x0750, 'ب' }, &.{ 3, 5, 7 });
    try testing.expectEqualDeep(isolated, spaced[0]);
    try testing.expectEqual(isolated.key.glyph, spaced[spaced.len - 1].key.glyph);
    // A separate transparent mark can be in another face. It must not
    // hide the next joining letter from HarfBuzz's post-context.
    const initial = (try font.shape(16, 0, &.{ 'ب', 'ب' }, &.{ 3, 4 }))[0];
    const marked = try font.shape(16, 0, &.{ 'ب', 0x301, 'ب' }, &.{ 3, 4, 5 });
    try testing.expectEqual(initial.key.glyph, marked[0].key.glyph);
    const connected = try font.shape(16, 0, &.{ 'ب', 0x0750, 'ب' }, &.{ 3, 4, 5 });
    try testing.expectEqual(3, connected[0].col);
    const cat = try font.catalog(0);
    if (try cat.resolve(pair[0..1], false) != try cat.resolve(pair[1..], false)) {
        // Use HarfBuzz's initial and final forms on this exact font as the
        // reference; a font may lack Arabic or contextual alternates.
        const face = try font.faces.get(&cat.sources[isolated.key.face], 16);
        const hb = try face.shaper();
        const buf = font.buffer;
        const text = [_]u32{ 'ب', 0x0750, 'ب' };
        for ([_]u32{ 0, 2 }, [_]Glyph{ connected[0], connected[connected.len - 1] }) |index, g| {
            c.hb_buffer_clear_contents(buf);
            c.hb_buffer_add_codepoints(buf, &text, text.len, index, 1);
            c.hb_buffer_guess_segment_properties(buf);
            try testing.expect(c.hb_shape_full(hb, buf, null, 0, null) != 0);
            const info = c.hb_buffer_get_glyph_infos(buf, null);
            try testing.expectEqual(info[0].codepoint, g.key.glyph);
        }
    }
}

test "a fallback run sees joining letters and non-joiners beyond a stack of transparent marks" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const cat = try font.catalog(0);
    const face = try cat.resolve(&.{'ب'}, false);
    // Directional marks are transparent too. A bidi isolate, unlike
    // those marks, must still interrupt joining on either side.
    const stacks = [_][8]u32{ @splat(0x64e), .{ 0x61c, 0x64e, 0x200e, 0x64e, 0x64e, 0x200f, 0x64e, 0x61c } };
    const cols = @as([stacks[0].len + 1]u16, @splat(0)) ++ [_]u16{1};
    // Shape only the BEH on the near side of each face boundary. Compare
    // with the same run when the neighbor is visible in HB's context.
    for (stacks) |marks| for ([_]u32{ 'ب', 0x200c, 0x200d, 0x2067 }) |neighbor| {
        for ([_]bool{ false, true }) |left| {
            const a: u32 = if (left) neighbor else 'ب';
            const b: u32 = if (left) 'ب' else neighbor;
            const text = [_]u32{a} ++ marks ++ [_]u32{b};
            const short = [_]u32{ a, b };
            var expected: Glyph = undefined;
            for ([_][]const u32{ &short, &text }) |context| {
                const start = if (left) context.len - 1 else 0;
                const run: Run = .{ .start = start, .face = face, .script = c.HB_SCRIPT_ARABIC, .end_col = if (left) 2 else 1, .ascii = false };
                const origins = if (left) cols[cols.len - context.len ..] else cols[0..1];
                font.glyphs.clearRetainingCapacity();
                const glyphs = try font.finish(cat, run, 16, 0, context, origins, null);
                if (context.len == short.len) expected = glyphs[0] else try testing.expectEqualDeep(expected, glyphs[0]);
            }
        }
    };
}

/// Test synchronization for asynchronous glyph rasterization.
pub fn waitReady(font: *Font) !void {
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.TestEpoll;
    defer _ = c.close(ep);
    var event: c.struct_epoll_event = .{ .events = c.EPOLLIN };
    if (c.epoll_ctl(ep, c.EPOLL_CTL_ADD, font.fd, &event) != 0) return error.TestEpoll;
    while (true) {
        const n = c.epoll_wait(ep, &event, 1, 2000);
        if (n == 1) return font.drain();
        if (n == 0) return error.MissingCompletion;
        if (c.__errno_location().* != c.EINTR) return error.TestEpoll;
    }
}

test "pending and ready aliases share a raster across fallback discovery" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const immediate = (try font.shape(16, 0, &.{'X'}, &.{0}))[0].key;
    var queued = immediate;
    queued.ascii = false;
    try testing.expect(try font.raster(queued) == null);
    const cat = try font.catalog(0);
    try cat.loadAll();
    try testing.expect(try font.raster(immediate) == null);
    try waitReady(&font);
    const image = (try font.raster(immediate)).?;
    try testing.expect(image.pixels.len > 0);
    try testing.expectEqual(image.pixels.ptr, (try font.raster(queued)).?.pixels.ptr);
}

test "raster slot survives refitting but not metric loads, another style or a failed glyph" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var key = (try font.shape(16, 0, &.{'X'}, &.{0}))[0].key;
    const source = &font.catalogs[0].?.sources[key.face];
    const image = try bitmap.render(&font.faces, source, key, null);
    defer image.deinit();
    key.fit = 32768;
    const small = try bitmap.render(&font.faces, source, key, null);
    defer small.deinit();
    try testing.expectEqual(@max(1, (image.w + 1) / 2), small.w);
    key.fit = 65535;
    _ = try (try font.faces.get(source, 16)).metrics();
    const after_metrics = try bitmap.render(&font.faces, source, key, null);
    defer after_metrics.deinit();
    try testing.expectEqualSlices(u8, image.pixels, after_metrics.pixels);
    key.style = 3;
    const styled = try bitmap.render(&font.faces, source, key, null);
    defer styled.deinit();
    key.style = 0;
    const regular = try bitmap.render(&font.faces, source, key, null);
    defer regular.deinit();
    try testing.expectEqualSlices(u8, image.pixels, regular.pixels);
    var bad = key;
    bad.glyph = std.math.maxInt(u32);
    try testing.expectError(error.LoadGlyph, bitmap.render(&font.faces, source, bad, null));
    const recovered = try bitmap.render(&font.faces, source, key, null);
    defer recovered.deinit();
    try testing.expectEqualSlices(u8, image.pixels, recovered.pixels);
}

// Exercise the worker with known ink even when the primary only covers
// printable ASCII. The scheduling hint is independent of glyph identity.
fn queuedTestKey(font: *Font, px: u16) !Key {
    var key = (try font.shape(px, 0, &.{'A'}, &.{0}))[0].key;
    key.ascii = false;
    return key;
}

test "a full FIFO and duplicate requests cannot strand a later window without a redraw" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    try font.drain();
    var keys: [Worker.capacity * 4 + 3]Key = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = try queuedTestKey(&font, @intCast(12 + i));
        try testing.expect(try font.raster(key.*) == null);
        try testing.expect(try font.raster(key.*) == null);
    }
    try testing.expectEqual(Worker.capacity, font.worker.submitted);
    // Queued overflow advances on completion even if the compositor has
    // not permitted another frame yet.
    while (font.worker.drained < keys.len) try waitReady(&font);
    for (keys) |key| try testing.expect((try font.raster(key)).?.pixels.len != 0);
    try testing.expectEqual(keys.len, font.worker.submitted);
    try font.drain();
}

test "a saturated queue cannot discard a new window's first glyph" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var key = try queuedTestKey(&font, 16);
    for (0..Worker.pending_limit) |i| {
        key.fit = @intCast(65535 - i);
        try testing.expect(try font.raster(key) == null);
    }
    const other = try queuedTestKey(&font, 17);
    const ready = (try font.raster(other)).?;
    try testing.expect(ready.pixels.len != 0);
    try testing.expect(try font.raster(key) == null);
    var tail = other;
    for (1..Worker.capacity) |i| {
        tail.fit = @intCast(65535 - i);
        try testing.expect((try font.raster(tail)).?.pixels.len != 0);
    }
    tail.fit -= 1;
    try testing.expect(try font.raster(tail) == null);
    try testing.expectEqual(ready.pixels.ptr, (try font.raster(other)).?.pixels.ptr);
    const ascii = (try font.shape(16, 0, &.{'X'}, &.{0}))[0].key;
    try testing.expect((try font.raster(ascii)).?.pixels.len != 0);
    // Another window can still progress before the event loop drains.
    font.finishUploads();
    try testing.expect((try font.raster(tail)).?.pixels.len != 0);
    try waitReady(&font);
    try testing.expect((try font.raster(other)).?.pixels.len != 0);
}

test "failed raster jobs release reservations without losing subsequent completions" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const good = try queuedTestKey(&font, 16);
    const x = (try font.shape(16, 0, &.{'X'}, &.{0}))[0].key;
    const pixels = try testing.allocator.dupe(u8, (try font.raster(x)).?.pixels);
    defer testing.allocator.free(pixels);
    var broken = x;
    for (0..32) |i| {
        broken.glyph = std.math.maxInt(u32) - @as(u32, @intCast(i));
        try testing.expectError(error.LoadGlyph, font.raster(broken));
    }
    try testing.expectEqualSlices(u8, pixels, (try font.raster(x)).?.pixels);
    var bad = good;
    bad.glyph = std.math.maxInt(u32);
    try testing.expect(try font.raster(bad) == null);
    try testing.expect(try font.raster(good) == null);
    try testing.expectError(error.LoadGlyph, waitReady(&font));
    if (try font.raster(good) == null) try waitReady(&font);
    try testing.expect((try font.raster(good)).?.pixels.len != 0);
    try testing.expect(try font.raster(bad) == null);
    try testing.expectError(error.LoadGlyph, waitReady(&font));
}

test "a script-specific combining mark does not switch an emoji base to text presentation" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const cat = try font.catalog(0);
    // A complete text face still beats an incomplete color face. When
    // neither covers the mark, retain the emoji preference for the base.
    for ([_]u32{ 0x5b0, 0xe48, 0x10ef6 }) |mark| {
        const cluster = [_]u32{ '😀', mark };
        const expected = try cat.resolve(&cluster, true);
        const row = try font.shape(16, 0, &.{ '😀', mark, 'X' }, &.{ 1, 1, 3 });
        try testing.expectEqual(3, row[row.len - 1].col);
        try testing.expect(row.len > 1);
        for (row[0 .. row.len - 1]) |g| {
            try testing.expectEqual(1, g.col);
            try testing.expectEqual(expected, g.key.face);
        }
    }
}

test "wide text-default symbols use the ordered text fallback until VS16" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const cat = try font.catalog(0);
    for ([_]u32{ 0x3030, 0x1f202 }) |cp| {
        const plain = (try font.shape(16, 0, &.{cp}, &.{1}))[0];
        try testing.expectEqual(try cat.resolve(&.{cp}, false), plain.key.face);
        const selected = (try font.shape(16, 0, &.{ cp, 0xfe0f }, &.{ 1, 1 }))[0];
        try testing.expectEqual(try cat.resolve(&.{cp}, true), selected.key.face);
    }
    try testing.expect(!emojiPresentation(&.{'。'}));
    try testing.expect(!emojiPresentation(&.{ '。', 0xfe0f }));
    try testing.expect(emojiPresentation(&.{ '👬', 0xfe0e }));
    try testing.expect(emojiPresentation(&.{ '☝', 0x1f3fd }));
}

test "a later VS16 selects emoji for a joined pair of text-default symbols" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const cat = try font.catalog(0);
    const flag = [_]u32{ 0x1f3f3, 0x200d, 0x26a7, 0xfe0f };
    try testing.expect(!emojiPresentation(flag[0..3]));
    try testing.expect(emojiPresentation(&flag));
    try testing.expect(!emojiPresentation(&.{ 0x1f3f3, 0x200d, '。', 0xfe0f }));
    const expected = try cat.resolve(&flag, true);
    const row = try font.shape(16, 0, &(flag ++ [_]u32{'X'}), &.{ 4, 4, 4, 4, 6 });
    try testing.expect(row.len >= 2);
    try testing.expectEqual(6, row[row.len - 1].col);
    for (row[0 .. row.len - 1]) |g| {
        try testing.expectEqual(4, g.col);
        try testing.expectEqual(expected, g.key.face);
    }
}

test "identical color faces share pending and ready pixels across style catalogs" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const cell = [_]u32{'😀'};
    const first = (try font.shape(16, 3, &cell, &.{0}))[0].key;
    const source = &font.catalogs[3].?.sources[first.face];
    try testing.expect(try font.raster(first) == null);
    var keys: [3]Key = undefined;
    for (&keys, 0..) |*key, i| {
        const style: u2 = @intCast(i);
        const cat = try font.catalog(style);
        const id = try cat.resolve(&cell, true);
        const selected = &cat.sources[id];
        key.* = (try font.shape(16, style, &cell, &.{1}))[0].key;
        if (source.color and selected.color and source.sameFace(selected)) {
            try testing.expectEqualDeep(first, key.*);
            try testing.expect(try font.raster(key.*) == null);
        } else if (!selected.color) {
            try testing.expectEqual(style, key.style);
        } else try testing.expect(!source.sameFace(&font.catalogs[key.style].?.sources[key.face]));
    }
    try waitReady(&font);
    const image = (try font.raster(first)).?;
    for (keys) |key| {
        if (key.style == first.style) try testing.expectEqual(image.pixels.ptr, (try font.raster(key)).?.pixels.ptr);
    }
    try testing.expectEqual(1, font.worker.submitted);
}

test "emoji selector respects adjacent narrow cells and text presentation" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const text = (try font.shape(16, 0, &.{ '❤', 0xfe0e }, &.{ 7, 7 }))[0];
    const wide = (try font.shape(16, 0, &.{ '❤', 0xfe0f }, &.{ 7, 7 }))[0];
    const narrow = try font.shape(16, 0, &.{ '❤', 0xfe0f, 'x' }, &.{ 7, 7, 8 });
    try testing.expectEqual(8, narrow[narrow.len - 1].col);
    try testing.expectEqual(wide.key.face, narrow[0].key.face);
    try font.catalogs[0].?.loadAll();
    const sources = font.catalogs[0].?.sources;
    for (sources) |source| {
        if (c.FcCharSetHasChar(source.charset, '❤') == 0) continue;
        if (source.color) {
            try testing.expect(sources[wide.key.face].color);
        } else try testing.expect(!sources[text.key.face].color);
    }
    if (sources[wide.key.face].color) {
        const grid = try font.metrics(16);
        const key = narrow[0].key;
        try testing.expect(try font.raster(key) == null);
        try waitReady(&font);
        try testing.expect((try font.raster(key)).?.w <= grid.cw + 1);
    }
}

test "emoji ZWJ, VS text and CJK fallback retain terminal columns and scaled pixels" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    const grid = try font.metrics(16);
    const glyphs = try font.shape(16, 0, &.{ '👩', 0x200d, '💻', '中', '❤', 0xfe0e, '!' }, &.{ 2, 2, 2, 4, 6, 6, 7 });
    try testing.expect(glyphs.len >= 4);
    try testing.expectEqual(2, glyphs[0].col);
    try testing.expectEqual(4, glyphs[glyphs.len - 3].col);
    try testing.expectEqual(6, glyphs[glyphs.len - 2].col);
    try testing.expectEqual(7, glyphs[glyphs.len - 1].col);
    const key = glyphs[0].key;
    try testing.expect(try font.raster(key) == null);
    try waitReady(&font);
    const image = (try font.raster(key)).?;
    try font.catalogs[0].?.loadAll();
    const sources = font.catalogs[0].?.sources;
    for (sources) |source| {
        if (source.color and c.FcCharSetHasChar(source.charset, '👩') != 0 and c.FcCharSetHasChar(source.charset, '💻') != 0) {
            try testing.expect(sources[key.face].color);
            break;
        }
    }
    if (sources[key.face].color) {
        try testing.expect(image.color);
        try testing.expect(image.w <= grid.cw * 2 + 1 and image.h <= grid.ch);
        try testing.expectEqual(@as(usize, image.w) * image.h * 4, image.pixels.len);
    }
}
