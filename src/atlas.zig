//! Bucketed shelf packing. A page is both an eviction unit and a dependency
//! bit in retained geometry. Pin all reused rows before packing any new text.
const std = @import("std");
const Font = @import("font.zig");
const Gpu = @import("gpu.zig");
const Atlas = @This();
const alloc = std.heap.c_allocator;
const size = Font.max_bitmap_size;
const gray_count = 4 * (2048 / size) * (2048 / size);
const page_count = gray_count + 8 * (1024 / size) * (1024 / size);

pub const Use = struct {
    pages: std.bit_set.Static(page_count) = .empty,
    validated: u64 = 0,
};

const Entry = struct {
    page: u16,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    left: i16,
    top: i16,
    layer: u8,
    color: bool,
};

const Shelf = struct { x: u16, y: u16, h: u16, right: u16 = size };
const Page = struct {
    used: u64 = 0,
    generation: u64 = 0,
    // Keep only open gaps. A full shelf needn't take up a slot or be
    // scanned again; the frontier advances independently of the gaps.
    shelves: std.ArrayList(Shelf) = .empty,
    tail: u16 = 0,
    // At the height of the newest shelf, no earlier gap can take this
    // width. CJK runs commonly leave a narrow sliver on every shelf.
    newest_min_w: u16 = size + 1,
    // A failed search bounds a whole range of shapes, not just the
    // rectangle we tried. These gaps can only shrink until recycling.
    rejected_w: u16 = size + 1,
    rejected_h: u16 = size + 1,
    keys: std.ArrayList(Font.Key) = .empty,

    // Don't pin an entire cold page just for the gaps in its old shelves.
    // A burst of small glyphs could otherwise strand every eviction unit
    // before the next wider glyph arrives. An open tail can start a new
    // shelf, and pinned pages can use every last gap.
    fn closed(self: *const Page, keep_since: u64, h: u16) bool {
        return self.used < keep_since and self.tail + h > size;
    }

    // The shelf grid has 64 four-pixel bands. Encode one vertical
    // interval without shifting by 64 for a page-high rectangle.
    fn bands(y: u16, h: u16) u64 {
        const bits = @as(u64, std.math.maxInt(u64)) >> @intCast((size - h) / 4);
        return bits << @intCast(y / 4);
    }

    // At saturation a rectangle can cross partial shelf edges and even
    // extend into the unallocated tail. Find it in the union of the gaps;
    // never move live ink or touch the ordinary insertion path.
    fn spanGaps(self: *Page, w: u16, h: u16) !?struct { u16, u16 } {
        const gaps = self.shelves.items;
        if (gaps.len == 0 or (gaps.len == 1 and self.tail == size)) return null;
        const height = std.mem.alignForward(u16, h, 4);
        // The tail alone already failed. At least one row must be in
        // the shelves, and sliding a fit upward stops at a gap's top.
        // In particular, reject pages of narrow CJK slivers before
        // building the column map, regardless of their combined area.
        var left: u16 = size;
        var end: u16 = 0;
        var starts: u64 = 0;
        var area: usize = (size - self.tail) * @as(usize, size);
        for (gaps) |s| {
            left = @min(left, s.x);
            end = @max(end, s.right);
            starts |= @as(u64, 1) << @intCast(s.y / 4);
            area += @as(usize, s.right - s.x) * s.h;
        }
        if (end - left < w or area < @as(usize, w) * height) return null;

        const tail = if (self.tail < size) bands(self.tail, size - self.tail) else 0;
        var free: [size]u64 = @splat(tail);
        for (gaps) |s| {
            const mask = bands(s.y, s.h);
            for (free[s.x..s.right]) |*column| column.* |= mask;
        }
        while (starts != 0) : (starts &= starts - 1) {
            const y = @as(u16, @ctz(starts)) * 4;
            if (y + height > size) break;
            const mask = bands(y, height);
            var width: u16 = 0;
            for (free[left..end], left + 1..) |column, right| {
                width = if (column & mask == mask) width + 1 else 0;
                if (width != w) continue;
                const x: u16 = @intCast(right - w);
                for (free[x..right]) |*used| used.* &= ~mask;
                try self.rebuild(&free, @max(self.tail, y + height));
                return .{ x, y };
            }
        }
        return null;
    }

    // Recover disjoint gaps by extending each vertical interval across
    // all of its free neighbors. Reuse the page's existing shelf storage.
    fn rebuild(self: *Page, free: *[size]u64, tail: u16) !void {
        if (tail < size) {
            const used = bands(0, tail);
            for (free) |*column| column.* &= used;
        }
        self.tail = tail;
        self.newest_min_w = size + 1;
        self.rejected_w = size + 1;
        self.rejected_h = size + 1;
        self.shelves.clearRetainingCapacity();
        for (free, 0..) |*column, x| {
            while (column.* != 0) {
                const first: u6 = @intCast(@ctz(column.*));
                const y = @as(u16, first) * 4;
                const h = @as(u16, @ctz(~(column.* >> first))) * 4;
                const mask = bands(y, h);
                var right = x;
                while (right < size and free[right] & mask == mask) : (right += 1) free[right] &= ~mask;
                try self.shelves.append(alloc, .{ .x = @intCast(x), .y = y, .h = h, .right = @intCast(right) });
            }
        }
    }

    fn insert(self: *Page, w: u16, h: u16) !?struct { u16, u16 } {
        if (w >= self.rejected_w and h >= self.rejected_h) return null;
        var best: ?usize = null;
        var widest: u16 = 0;
        var shorter: u16 = 0;
        const height = std.mem.alignForward(u16, h, 4);
        const shelves = self.shelves.items;
        // Even when the newest shelf is exhausted, earlier gaps of this
        // height are still too narrow. Carry their upper bounds forward
        // instead of rescanning the page at every CJK shelf transition.
        var first: usize = 0;
        if (w >= self.newest_min_w and shelves[shelves.len - 1].h == height) {
            first = shelves.len - 1;
            widest = self.newest_min_w - 1;
            shorter = height - 4;
        }
        for (shelves[first..], first..) |s, i| {
            if (s.h < height) {
                shorter = @max(shorter, s.h);
                continue;
            }
            if (s.x + w > s.right) {
                widest = @max(widest, s.right - s.x);
                continue;
            }
            if (s.h == height) {
                best = i;
                break;
            }
            if (best == null or shelves[best.?].h > s.h) best = i;
        }
        if (best) |i| {
            const s = shelves[i];
            const right = s.x + w;
            if (height < s.h) {
                // Keep the full-height gap to the right for taller ink.
                // The strip below a short mark is also free, but ends at
                // the mark's right edge, not the next shelf's frontier.
                const below: Shelf = .{ .x = s.x, .y = s.y + height, .h = s.h - height, .right = right };
                if (right == s.right) {
                    shelves[i] = below;
                } else {
                    try self.shelves.append(alloc, below);
                    self.shelves.items[i].x = right;
                }
                self.newest_min_w = size + 1;
            } else if (right == s.right) {
                _ = self.shelves.swapRemove(i);
                self.newest_min_w = size + 1;
            } else shelves[i].x = right;
            return .{ s.x, s.y };
        }
        const y = self.tail;
        if (y + height > size) {
            // A request taller than every shorter shelf and the unallocated
            // tail must fit in a remaining gap of at most this width.
            self.rejected_w = widest + 1;
            self.rejected_h = @max(shorter, size - y) + 1;
            return null;
        }
        if (w < size) {
            try self.shelves.append(alloc, .{ .x = w, .y = y, .h = height });
            self.newest_min_w = widest + 1;
        }
        self.tail = y + height;
        return .{ 0, y };
    }
};

// A page hint per height class keeps insertion local as the atlas grows.
// The hot lookup contains values, never pointers into a movable hash table.
const Hot = struct { key: Font.Key, entry: Entry };
const Buckets = std.bit_set.Static(256);
// Keep the hot payload to one key and one rectangle. Pending requests
// expire together when the font worker can deliver new results.
hot: [256]Hot = undefined,
ready: Buckets = .empty,
pending: Buckets = .empty,
hint: [2][size / 4]?u16 = @splat(@splat(null)),
// Pinned pages cannot be recycled or gain room until the next frame.
// Remember the leading range that already rejected this size or smaller.
blocked: [2]struct { count: usize = 0, w: u16 = 0, h: u16 = 0 } = @splat(.{}),
removed: usize = 0,
pages: [page_count]Page = @splat(.{}),
entries: std.HashMapUnmanaged(Font.Key, Entry, Font.Key.Context, std.hash_map.default_max_load_percentage) = .empty,
serial: u64 = 0,
last_recycle: u64 = 0,
uploads: std.ArrayList(Gpu.Upload) = .empty,
// Fold page pins from both retained rows and fresh lookups. Materialize
// LRU timestamps only at the next eviction search or frame boundary.
retained: std.bit_set.Static(page_count) = .empty,

pub fn deinit(self: *Atlas) void {
    for (&self.pages) |*p| {
        p.shelves.deinit(alloc);
        p.keys.deinit(alloc);
    }
    self.entries.deinit(alloc);
    self.uploads.deinit(alloc);
}

pub fn begin(self: *Atlas) void {
    self.flushRetained();
    self.serial += 1;
    self.pending = .empty;
    self.blocked = @splat(.{});
    std.debug.assert(self.uploads.items.len == 0);
}

// The upload slices are borrowed until Vulkan copies them into staging.
// Do not keep an unusually large batch alive while all windows are idle.
pub fn finishUploads(self: *Atlas, font: *Font) void {
    font.finishUploads();
    if (self.uploads.items.len == 0) return;
    if (self.uploads.capacity > 4096) self.uploads.clearAndFree(alloc) else self.uploads.clearRetainingCapacity();
}

pub fn retain(self: *Atlas, usage: *Use) bool {
    if (usage.validated < self.last_recycle) {
        var check = usage.pages.iterator(.{});
        while (check.next()) |i| if (self.pages[i].generation > usage.validated) return false;
        usage.validated = self.serial;
    }
    self.retained.setUnion(usage.pages);
    return true;
}

fn flushRetained(self: *Atlas) void {
    var it = self.retained.iterator(.{});
    while (it.next()) |i| self.pages[i].used = self.serial;
    self.retained = .empty;
}

fn recycle(self: *Atlas, i: usize) !void {
    const p = &self.pages[i];
    std.debug.assert(p.used != self.serial);
    for (p.keys.items) |key| {
        const removed = self.entries.remove(key);
        std.debug.assert(removed);
    }
    self.removed += p.keys.items.len;
    // Sweep once per pressure burst. Each subsequent hot insertion pins
    // its page for the frame, so none can reference a later victim. Keep
    // empty outlines, current pages and outstanding jobs intact.
    if (self.last_recycle != self.serial) {
        var hits = self.ready.iterator(.{});
        while (hits.next()) |slot| {
            const entry = &self.hot[slot].entry;
            if (entry.w != 0 and self.pages[entry.page].used != self.serial) self.ready.unset(slot);
        }
    }
    if (p.keys.capacity > 4096) p.keys.clearAndFree(alloc) else p.keys.clearRetainingCapacity();
    p.shelves.clearRetainingCapacity();
    p.tail = 0;
    p.newest_min_w = size + 1;
    p.rejected_w = size + 1;
    p.rejected_h = size + 1;
    p.generation = self.serial;
    self.last_recycle = self.serial;

    // After a zoom change, hundreds of small glyphs per page can give
    // way to just a handful. At the usual tombstone sweep, reclaim a
    // sparse high-water table instead of rehashing it at the old size.
    // Finish invalidating the victim before any fallible allocation.
    const capacity = self.entries.capacity();
    if (self.removed != 0 and self.removed >= capacity / 2) {
        if (capacity > 4 * page_count and self.entries.count() < capacity / 8) {
            const compact = try self.entries.clone(alloc);
            self.entries.deinit(alloc);
            self.entries = compact;
        } else self.entries.rehash(Font.Key.Context{});
        self.removed = 0;
    }
}

fn place(self: *Atlas, color: bool, w: u16, h: u16) !struct { usize, u16, u16 } {
    if (w > size or h > size) return error.GlyphTooLarge;
    const start: usize = if (color) gray_count else 0;
    const end: usize = if (color) page_count else gray_count;
    const across: usize = if (color) 1024 / size else 2048 / size;
    // Once the last layer is in use, untouched pages no longer cost an
    // image expansion. Prefer pinned shelves and that space to a cold
    // hint: pinning the last victim can strand the very next large glyph.
    const last_layer = end - across * across;
    const full = self.pages[last_layer].used != 0 or self.retained.isSet(last_layer);
    const keep_since = self.serial -| 2;
    const hint = &self.hint[@intFromBool(color)][(h - 1) / 4];
    if (hint.*) |i| {
        const page = &self.pages[i];
        if (page.used == self.serial or self.retained.isSet(i) or (!full and !page.closed(keep_since, h))) {
            if (try page.insert(w, h)) |xy| return .{ i, xy[0], xy[1] };
        }
    }
    // A successful shelf hint never evicts. Only the slow path needs
    // materialized LRU timestamps for the current capture.
    self.flushRetained();
    // Filling successive pages with similar glyphs used to rescan every
    // full page at each transition. Stop the proof at the first unpinned
    // page: even a completely full cold page is an eviction candidate.
    const blocked = &self.blocked[@intFromBool(color)];
    if (w < blocked.w or h < blocked.h) blocked.* = .{};
    const first = start + blocked.count;
    var oldest: ?usize = null;
    for (first..end) |i| {
        const p = &self.pages[i];
        // Prefer recycling stale pages to growing the GPU image array.
        if (p.used == 0 and (i - start) % (across * across) == 0 and oldest != null and self.pages[oldest.?].used + 2 < self.serial) break;
        // Pages open in order. In the final layer, defer even the first
        // unused page until we've checked the pinned shelves for spans.
        if (p.used == 0 and full) {
            oldest = i;
            break;
        }
        // A new height class can adopt a recent page. Once it has a
        // hint, exhaust pinned or unused pages before recycling. Walking
        // other cold tails can pin one page per short shelf even when the
        // last page is still untouched, leaving no victims for taller ink.
        const available = p.used == self.serial or p.used == 0 or
            (hint.* == null and !full and !p.closed(keep_since, h));
        if ((hint.* == null or hint.*.? != i) and available) {
            if (try p.insert(w, h)) |xy| {
                hint.* = @intCast(i);
                return .{ i, xy[0], xy[1] };
            }
        }
        if (p.used == self.serial) {
            // Intersect the pages' proven rejection ranges. A slightly
            // narrower or shorter glyph often still fails on every page.
            if (oldest == null) {
                blocked.count += 1;
                blocked.w = @max(blocked.w, p.rejected_w);
                blocked.h = @max(blocked.h, p.rejected_h);
            }
        } else if (oldest == null or p.used < self.pages[oldest.?].used) oldest = i;
    }
    // A run of large glyphs can need every remaining page. Don't spend
    // one on a narrow spanning glyph just because another victim exists.
    if (full or oldest == null) {
        for (self.pages[start..end], start..) |*p, index| {
            if (p.used != self.serial) continue;
            if (try p.spanGaps(w, h)) |xy| {
                blocked.* = .{};
                hint.* = @intCast(index);
                return .{ index, xy[0], xy[1] };
            }
        }
    }
    const i = oldest orelse return error.VisibleGlyphsExceedAtlas;
    // Pin a full page's worth of space, not the tail of a warmer page.
    // Spending that tail first can strand the next large glyph even when
    // the entire burst of small glyphs fits together on the LRU victim.
    if (self.pages[i].tail != 0) try self.recycle(i);
    hint.* = @intCast(i);
    const xy = (try self.pages[i].insert(w, h)).?;
    return .{ i, xy[0], xy[1] };
}

pub fn lookup(self: *Atlas, font: *Font, key: Font.Key, usage: *Use) !?Entry {
    // Keep sequential glyphs local while separating equal low bytes from
    // different Unicode ranges, faces, styles and sizes.
    const bucket: u8 = @truncate((key.glyph ^ (key.glyph >> 8)) +% (@as(u32, key.px) * 41) +% (@as(u32, key.style) * 97) +%
        (@as(u32, key.face) * 61) +% (@as(u32, key.span) * 83) +% (key.fit ^ (key.fit >> 8)));
    const cached = &self.hot[bucket];
    const ctx: Font.Key.Context = .{};
    const e = blk: {
        if (self.ready.isSet(bucket)) {
            if (ctx.eql(cached.key, key)) break :blk cached.entry;
        } else if (self.pending.isSet(bucket) and (!key.ascii or cached.key.ascii) and ctx.eql(cached.key, key)) {
            // A deferred miss under pressure need not have a reservation.
            // Let an immediate alias probe the CPU cache before deferring it.
            return null;
        }
        const entry = try self.fetch(font, key) orelse {
            cached.key = key;
            self.ready.unset(bucket);
            self.pending.set(bucket);
            return null;
        };
        cached.* = .{ .key = key, .entry = entry };
        self.ready.set(bucket);
        self.pending.unset(bucket);
        break :blk entry;
    };
    if (e.w == 0) return e;
    // An existing row dependency is not proof of a pin in this frame.
    usage.pages.set(e.page);
    self.retained.set(e.page);
    return e;
}

fn fetch(self: *Atlas, font: *Font, key: Font.Key) !?Entry {
    if (self.entries.get(key)) |entry| return entry;
    const bmp = try font.raster(key) orelse return null;
    // Empty outlines (notably label spaces) have no texels or lifetime
    // dependency. Cache them only in the bounded hot table.
    if (bmp.pixels.len == 0) return std.mem.zeroes(Entry);
    const index, const x, const y = try self.place(bmp.color, bmp.w, bmp.h);
    const across: usize = if (bmp.color) 1024 / size else 2048 / size;
    const offset = if (bmp.color) index - gray_count else index;
    const layer: u16 = @intCast(offset / (across * across));
    const entry: Entry = .{
        .page = @intCast(index),
        .x = @intCast((offset % across) * size + x),
        .y = @intCast((offset / across % across) * size + y),
        .w = bmp.w,
        .h = bmp.h,
        .left = bmp.left,
        .top = bmp.top,
        .layer = @intCast(layer),
        .color = bmp.color,
    };
    try self.uploads.append(alloc, .{
        .x = entry.x,
        .y = entry.y,
        .w = bmp.w,
        .h = bmp.h,
        .color = bmp.color,
        .layer = layer,
        .pixels = bmp.pixels,
    });
    try self.entries.ensureUnusedCapacity(alloc, 1);
    try self.pages[index].keys.append(alloc, key);
    self.entries.putAssumeCapacityNoClobber(key, entry);
    return entry;
}

test "a failed packing probe preserves narrower gaps and resets on reuse" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    const page = &atlas.pages[0];
    _ = try page.insert(size - 6, size);
    try std.testing.expect(try page.insert(7, 16) == null);
    try std.testing.expect(try page.insert(8, 16) == null);
    const gap = (try page.insert(6, size)).?;
    try std.testing.expectEqual(size - 6, gap[0]);
    try atlas.recycle(0);
    const origin = (try page.insert(size, size)).?;
    try std.testing.expectEqual(0, origin[0]);
    try std.testing.expectEqual(0, origin[1]);
}

test "filling out of order leaves the frontier beyond every occupied shelf" {
    var p: Page = .{};
    defer p.shelves.deinit(alloc);
    _ = try p.insert(200, 8);
    _ = try p.insert(210, 12);
    _ = try p.insert(220, 16);
    _ = try p.insert(56, 8);
    const gap = (try p.insert(36, 16)).?;
    try std.testing.expectEqual(20, gap[1]);
    const wide = (try p.insert(size, 20)).?;
    try std.testing.expectEqual(36, wide[1]);
    const remaining = (try p.insert(46, 12)).?;
    try std.testing.expectEqual(8, remaining[1]);
    const bottom = (try p.insert(size, 200)).?;
    try std.testing.expectEqual(56, bottom[1]);
    try std.testing.expect(try p.insert(1, 1) == null);
}

test "a run of wide glyphs leaves earlier shelf gaps available to small marks" {
    var page: Page = .{};
    defer page.shelves.deinit(alloc);
    for (0..35) |_| _ = try page.insert(15, 15);
    const accent = (try page.insert(1, 13)).?;
    try std.testing.expectEqual(255, accent[0]);
    try std.testing.expectEqual(0, accent[1]);
    const wide = (try page.insert(15, 16)).?;
    try std.testing.expectEqual(15, wide[0]);
    try std.testing.expectEqual(32, wide[1]);
    _ = try page.insert(226, 16);
    const dot = (try page.insert(1, 14)).?;
    try std.testing.expectEqual(255, dot[0]);
    try std.testing.expectEqual(16, dot[1]);
}

test "repeated shelf transitions do not hide shorter gaps or an earlier wider sliver" {
    var page: Page = .{};
    defer page.shelves.deinit(alloc);
    _ = try page.insert(100, 16);
    _ = try page.insert(246, 80);
    _ = try page.insert(250, 80);
    _ = try page.insert(251, 80);
    try std.testing.expect(try page.insert(11, 80) == null);
    const high = (try page.insert(10, 80)).?;
    try std.testing.expectEqual(16, high[1]);
    const low = (try page.insert(156, 16)).?;
    try std.testing.expectEqual(0, low[1]);
}

test "packing failures preserve short shelves, narrow tall gaps and an unallocated tail" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    const page = &atlas.pages[0];
    _ = try page.insert(180, 32);
    _ = try page.insert(249, 204);
    try std.testing.expect(try page.insert(36, 88) == null);
    try std.testing.expect(try page.insert(8, 33) == null);
    const short = (try page.insert(76, 32)).?;
    try std.testing.expectEqual(180, short[0]);
    const narrow = (try page.insert(7, 201)).?;
    try std.testing.expectEqual(249, narrow[0]);
    const tail = (try page.insert(size, 20)).?;
    try std.testing.expectEqual(236, tail[1]);
    try std.testing.expect(try page.insert(1, 1) == null);
}

test "spaces leave no atlas allocations or eviction dependencies" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var a: Atlas = .{};
    defer a.deinit();
    const key = (try font.shape(16, 0, &.{' '}, &.{0}))[0].key;
    for (0..2) |_| {
        a.begin();
        var usage: Use = .{ .validated = a.serial };
        const e = (try a.lookup(&font, key, &usage)).?;
        try std.testing.expectEqual(0, e.w);
        try std.testing.expectEqual(0, usage.pages.count());
        try std.testing.expectEqual(0, a.entries.count());
        try std.testing.expectEqual(0, a.uploads.items.len);
        a.finishUploads(&font);
    }
}

test "a deferred unreserved glyph cannot suppress its immediate ASCII alias" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    defer atlas.finishUploads(&font);
    var usage: Use = .{ .validated = atlas.serial };
    const x = (try font.shape(16, 0, &.{'X'}, &.{0}))[0].key;
    var delayed = x;
    delayed.ascii = false;
    font.cache.overflow_rasters = @TypeOf(font.worker.*).capacity;
    try std.testing.expect(try atlas.lookup(&font, delayed, &usage) == null);
    const immediate = (try atlas.lookup(&font, x, &usage)).?;
    try std.testing.expect(immediate.w > 0);
    try std.testing.expectEqual(immediate, (try atlas.lookup(&font, delayed, &usage)).?);
    try std.testing.expectEqual(1, atlas.uploads.items.len);
}

test "recycled glyphs upload fresh texels even after a hot-table hit" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var a: Atlas = .{};
    defer a.deinit();
    const key = (try font.shape(16, 0, &.{'A'}, &.{0}))[0].key;
    a.begin();
    var usage: Use = .{ .validated = a.serial };
    const first = (try a.lookup(&font, key, &usage)).?;
    // Shaping the same glyph inside a non-ASCII cluster changes the
    // scheduling priority, not the atlas rectangle or its lifetime.
    var alias = key;
    alias.ascii = !key.ascii;
    var other: Use = .{ .validated = a.serial };
    try std.testing.expectEqual(first, (try a.lookup(&font, alias, &other)).?);
    try std.testing.expectEqual(1, a.uploads.items.len);
    try std.testing.expect(other.pages.isSet(first.page));
    const pixels = try std.testing.allocator.dupe(u8, a.uploads.items[0].pixels);
    defer std.testing.allocator.free(pixels);
    try std.testing.expectEqual((try font.raster(key)).?.pixels.ptr, a.uploads.items[0].pixels.ptr);
    a.finishUploads(&font);
    a.begin();
    var retained: Use = .{ .validated = a.serial };
    _ = try a.lookup(&font, key, &retained);
    try std.testing.expectEqual(0, a.uploads.items.len);
    a.begin();
    try a.recycle(first.page);
    try std.testing.expect(!a.retain(&retained));
    try std.testing.expect(!a.retain(&other));
    var fresh: Use = .{ .validated = a.serial };
    _ = try a.lookup(&font, key, &fresh);
    try std.testing.expectEqual(1, a.uploads.items.len);
    try std.testing.expectEqualSlices(u8, pixels, a.uploads.items[0].pixels);
}

test "a repeated lookup pins its page even when the row already records it" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    const key = (try font.shape(16, 0, &.{'X'}, &.{0}))[0].key;
    var usage: Use = .{ .validated = atlas.serial };
    const glyph = (try atlas.lookup(&font, key, &usage)).?;
    atlas.finishUploads(&font);
    for (atlas.pages[0..gray_count]) |*page| page.used = atlas.serial;
    atlas.begin();
    _ = try atlas.lookup(&font, key, &usage);
    const victim, _, _ = try atlas.place(false, size, size);
    try std.testing.expect(victim != glyph.page);
    try std.testing.expect(atlas.retain(&usage));
}

test "multiple evictions in one frame invalidate every displaced hot glyph" {
    var font: Font = undefined;
    try font.init();
    defer font.deinit();
    var atlas: Atlas = .{};
    defer atlas.deinit();
    const a = (try font.shape(16, 0, &.{'A'}, &.{0}))[0].key;
    const b = (try font.shape(16, 0, &.{'B'}, &.{0}))[0].key;
    atlas.begin();
    var old: Use = .{ .validated = atlas.serial };
    const first = (try atlas.lookup(&font, a, &old)).?;
    atlas.hint[0] = @splat(1);
    const second = (try atlas.lookup(&font, b, &old)).?;
    try std.testing.expect(first.page != second.page);
    atlas.finishUploads(&font);
    atlas.begin();
    defer atlas.finishUploads(&font);
    try atlas.recycle(first.page);
    try atlas.recycle(second.page);
    try std.testing.expect(!atlas.retain(&old));
    var fresh: Use = .{ .validated = atlas.serial };
    _ = try atlas.lookup(&font, a, &fresh);
    _ = try atlas.lookup(&font, b, &fresh);
    try std.testing.expectEqual(2, atlas.uploads.items.len);
}

test "successive pinned page misses keep narrower gaps and the next frame's victims" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (gray_count..page_count) |expected| {
        const index, _, _ = try atlas.place(true, size - 8, size);
        try std.testing.expectEqual(expected, index);
        atlas.retained.set(index);
    }
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 9, size));
    const accent, const x, _ = try atlas.place(true, 8, size - 4);
    try std.testing.expectEqual(gray_count, accent);
    try std.testing.expectEqual(size - 8, x);
    const gray, _, _ = try atlas.place(false, size, size);
    try std.testing.expectEqual(0, gray);
    atlas.begin();
    const recycled, _, _ = try atlas.place(true, size, size);
    try std.testing.expectEqual(gray_count, recycled);
}

test "a short glyph closing the last pinned shelf leaves room below it" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..], gray_count..) |*page, i| {
        _ = try page.insert(if (i == gray_count) size - 12 else size, size);
        page.used = atlas.serial;
    }
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 13, 12));
    const small = try atlas.place(true, 12, 13);
    try std.testing.expectEqual(size - 12, small[1]);
    try std.testing.expectEqual(0, small[2]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 12, size - 15));
    const rest = try atlas.place(true, 12, size - 16);
    try std.testing.expectEqual(small[0], rest[0]);
    try std.testing.expectEqual(small[1], rest[1]);
    try std.testing.expectEqual(16, rest[2]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 1, 1));
}

test "short ink leaves both a tall neighbor and a bounded strip beneath it on a pinned page" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..], gray_count..) |*page, i| {
        _ = try page.insert(if (i == gray_count) size - 18 else size, size);
        page.used = atlas.serial;
    }
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 32, 16));
    const mark = try atlas.place(true, 6, 11);
    try std.testing.expectEqual(size - 18, mark[1]);
    const side = try atlas.place(true, 12, size);
    try std.testing.expectEqual(size - 12, side[1]);
    try std.testing.expectEqual(0, side[2]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 7, 4));
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 6, size - 11));
    const below = try atlas.place(true, 6, size - 12);
    try std.testing.expectEqual(mark[1], below[1]);
    try std.testing.expectEqual(12, below[2]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 1, 1));
}

test "pinned shelves can share a continuous vertical strip without moving their glyphs" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..], gray_count..) |*page, i| {
        if (i == gray_count) {
            for (0..4) |_| _ = try page.insert(size - 24, 64);
        } else _ = try page.insert(size, size);
        page.used = atlas.serial;
    }
    const tall = try atlas.place(true, 16, size);
    try std.testing.expectEqual(gray_count, tall[0]);
    try std.testing.expectEqual(size - 24, tall[1]);
    try std.testing.expectEqual(0, tall[2]);
    const rest = try atlas.place(true, 8, size);
    try std.testing.expectEqual(size - 8, rest[1]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 1, 1));
}

test "a pinned glyph spans unequal shelf ends and the tail without losing surrounding space" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..], gray_count..) |*page, i| {
        if (i == gray_count) {
            _ = try page.insert(200, 80);
            _ = try page.insert(232, 88);
        } else _ = try page.insert(size, size);
        page.used = atlas.serial;
    }
    // The first two shelves overlap in exactly 24 columns. Keep both
    // the short left-hand piece and the unallocated bottom after fitting.
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 25, 204));
    const tall = try atlas.place(true, 24, 203);
    try std.testing.expectEqual(gray_count, tall[0]);
    try std.testing.expectEqual(232, tall[1]);
    try std.testing.expectEqual(0, tall[2]);
    const upper = try atlas.place(true, 32, 80);
    try std.testing.expectEqual(200, upper[1]);
    try std.testing.expectEqual(0, upper[2]);
    const lower = try atlas.place(true, 232, 36);
    try std.testing.expectEqual(0, lower[1]);
    try std.testing.expectEqual(168, lower[2]);
    const bottom = try atlas.place(true, size, 52);
    try std.testing.expectEqual(204, bottom[2]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 1, 1));
}

test "adjacent marks leave one wide strip below them on a pinned page" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..], gray_count..) |*page, i| {
        _ = try page.insert(if (i == gray_count) size - 25 else size, size);
        page.used = atlas.serial;
    }
    _ = try atlas.place(true, 12, 11);
    _ = try atlas.place(true, 13, 12);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 25, size - 11));
    const below = try atlas.place(true, 25, size - 12);
    try std.testing.expectEqual(size - 25, below[1]);
    try std.testing.expectEqual(12, below[2]);
    try std.testing.expectError(error.VisibleGlyphsExceedAtlas, atlas.place(true, 1, 1));
}

test "cold shelf fragments cannot strand the entire atlas during a narrow glyph burst" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[0..gray_count]) |*p| {
        _ = try p.insert(size - 1, size);
        p.used = atlas.serial;
    }
    // Every old page has room for exactly one narrow glyph. Leave the
    // first page in a retained row, with its timestamp still deferred.
    var retained: Use = .{ .validated = atlas.serial };
    retained.pages.set(0);
    atlas.begin();
    atlas.begin();
    atlas.begin();
    try std.testing.expect(atlas.retain(&retained));
    atlas.hint[0][0] = 0;
    const gap = try atlas.place(false, 1, 4);
    try std.testing.expectEqual(0, gap[0]);
    try std.testing.expectEqual(size - 1, gap[1]);
    for (1..gray_count) |_| {
        const index, _, _ = try atlas.place(false, 1, 4);
        atlas.pages[index].used = atlas.serial;
    }
    const wider = try atlas.place(false, 8, 12);
    try std.testing.expect(wider[0] != 0);
    try std.testing.expect(atlas.retain(&retained));
}

test "recent shelf fragments cannot exhaust the eviction pool on consecutive frames" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..]) |*p| {
        _ = try p.insert(size - 1, size);
        p.used = atlas.serial;
    }
    var pinned: Use = .{ .validated = atlas.serial };
    pinned.pages.set(gray_count);
    atlas.begin();
    try std.testing.expect(atlas.retain(&pinned));
    atlas.hint[1][0] = gray_count;
    for (gray_count..page_count) |_| {
        const index, _, _ = try atlas.place(true, 1, 4);
        atlas.pages[index].used = atlas.serial;
    }
    const wider = try atlas.place(true, 24, 24);
    try std.testing.expect(wider[0] != gray_count);
    try std.testing.expect(atlas.retain(&pinned));
}

test "short new shelves cannot pin every cold page before taller glyphs arrive" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count..]) |*p| {
        _ = try p.insert(size, size - 4);
        p.used = atlas.serial;
    }
    atlas.begin();
    atlas.hint[1][0] = gray_count;
    for (gray_count..page_count) |_| {
        const index, _, _ = try atlas.place(true, size, 4);
        atlas.pages[index].used = atlas.serial;
    }
    const taller = try atlas.place(true, 32, 32);
    try std.testing.expect(taller[0] != gray_count);
}

test "two cold fragments leave room for both short shelves and a full-page glyph" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    var retained: Use = .{ .validated = atlas.serial };
    for (gray_count..page_count) |i| {
        _ = try atlas.pages[i].insert(size, if (i < gray_count + 2) size - 4 else size);
        atlas.pages[i].used = atlas.serial;
        if (i >= gray_count + 2) retained.pages.set(i);
    }
    atlas.begin();
    try std.testing.expect(atlas.retain(&retained));
    atlas.hint[1][0] = gray_count;
    for (0..2) |_| {
        const index, _, _ = try atlas.place(true, size, 4);
        atlas.pages[index].used = atlas.serial;
    }
    const tall, _, _ = try atlas.place(true, size, size);
    try std.testing.expect(!retained.pages.isSet(tall));
    try std.testing.expect(atlas.retain(&retained));
}

test "a warmer tail cannot strand a tall glyph behind two short shelves" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    var retained: Use = .{ .validated = atlas.serial };
    for (gray_count..page_count) |i| {
        _ = try atlas.pages[i].insert(size, if (i == gray_count) size - 4 else size);
        atlas.pages[i].used = atlas.serial;
        if (i >= gray_count + 2) retained.pages.set(i);
    }
    atlas.begin();
    atlas.pages[gray_count].used = atlas.serial;
    atlas.begin();
    try std.testing.expect(atlas.retain(&retained));
    atlas.hint[1][0] = gray_count;
    for (0..2) |_| {
        const index, _, _ = try atlas.place(true, size, 4);
        atlas.pages[index].used = atlas.serial;
    }
    const tall, _, _ = try atlas.place(true, size, size);
    try std.testing.expect(!retained.pages.isSet(tall));
    try std.testing.expect(atlas.retain(&retained));
}

test "a stale hint cannot pin the last victim ahead of room on a retained page" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    var retained: Use = .{ .validated = atlas.serial };
    for (gray_count..page_count) |i| {
        _ = try atlas.pages[i].insert(size, if (i <= gray_count + 1) size - 4 else size);
        atlas.pages[i].used = atlas.serial;
        if (i != gray_count) retained.pages.set(i);
    }
    atlas.begin();
    try std.testing.expect(atlas.retain(&retained));
    atlas.hint[1][0] = gray_count;
    const small, _, _ = try atlas.place(true, size, 4);
    atlas.pages[small].used = atlas.serial;
    const tall, _, _ = try atlas.place(true, size, size);
    try std.testing.expectEqual(gray_count, tall);
    try std.testing.expect(atlas.retain(&retained));
}

test "a cold hint cannot consume the last victim while the final layer still has space" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    var retained: Use = .{ .validated = atlas.serial };
    for (gray_count..page_count - 1) |i| {
        _ = try atlas.pages[i].insert(size, if (i < gray_count + 2) size - 4 else size);
        atlas.pages[i].used = atlas.serial;
        if (i != gray_count) retained.pages.set(i);
    }
    atlas.begin();
    try std.testing.expect(atlas.retain(&retained));
    atlas.hint[1][0] = gray_count;
    const small, _, _ = try atlas.place(true, size, 4);
    atlas.pages[small].used = atlas.serial;
    const first, _, _ = try atlas.place(true, size, size);
    atlas.pages[first].used = atlas.serial;
    const second, _, _ = try atlas.place(true, size, size);
    try std.testing.expect(first != second);
    try std.testing.expect(atlas.retain(&retained));
}

test "a glyph spanning pinned shelves leaves the last fresh or cold page for larger ink" {
    for ([_]bool{ false, true }) |cold| {
        var atlas: Atlas = .{};
        defer atlas.deinit();
        atlas.begin();
        const last = page_count - 1;
        if (cold) {
            _ = try atlas.pages[last].insert(size, size);
            atlas.pages[last].used = atlas.serial;
        }
        atlas.begin();
        for (atlas.pages[gray_count..last], gray_count..) |*page, i| {
            if (i == gray_count) {
                for (0..4) |_| _ = try page.insert(size - 16, 64);
            } else _ = try page.insert(size, size);
            atlas.retained.set(i);
        }
        const strip, const x, _ = try atlas.place(true, 16, size);
        atlas.retained.set(strip);
        const large, _, _ = try atlas.place(true, size, size);
        try std.testing.expectEqual(gray_count, strip);
        try std.testing.expectEqual(size - 16, x);
        try std.testing.expectEqual(last, large);
    }
}

test "a pinned strip preserves consecutive full pages for a burst of large glyphs" {
    for ([_]bool{ false, true }) |cold| {
        var atlas: Atlas = .{};
        defer atlas.deinit();
        atlas.begin();
        const first = page_count - 2;
        if (cold) for (atlas.pages[first..]) |*page| {
            _ = try page.insert(size, size);
            page.used = atlas.serial;
        };
        atlas.begin();
        for (atlas.pages[gray_count..first], gray_count..) |*page, i| {
            if (i == gray_count) {
                _ = try page.insert(size - 8, size / 2);
                _ = try page.insert(size - 12, size / 2);
            } else _ = try page.insert(size, size);
            atlas.retained.set(i);
        }
        const strip = try atlas.place(true, 8, size);
        atlas.retained.set(strip[0]);
        const a = try atlas.place(true, size, size);
        atlas.retained.set(a[0]);
        const b = try atlas.place(true, size, size);
        try std.testing.expectEqual(gray_count, strip[0]);
        try std.testing.expectEqual(size - 8, strip[1]);
        try std.testing.expect(a[0] >= first and b[0] >= first and a[0] != b[0]);
    }
}

test "one untouched page cannot hide eviction pressure from fragmented shelves" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    for (atlas.pages[gray_count .. page_count - 1]) |*p| {
        _ = try p.insert(size, size - 4);
        p.used = atlas.serial;
    }
    atlas.begin();
    for (gray_count..page_count - 1) |_| {
        const index, _, _ = try atlas.place(true, size, 4);
        atlas.pages[index].used = atlas.serial;
    }
    const first, _, _ = try atlas.place(true, size, size);
    atlas.pages[first].used = atlas.serial;
    const second, _, _ = try atlas.place(true, size, size);
    try std.testing.expect(first != second);
}

test "a second window cannot evict retained glyphs used by the current frame" {
    var atlas: Atlas = .{};
    defer atlas.deinit();
    atlas.begin();
    var first: Use = .{ .validated = atlas.serial };
    first.pages.set(0);
    atlas.pages[0].used = atlas.serial;
    var other: Use = .{ .validated = atlas.serial };
    other.pages.set(1);
    for (atlas.pages[0..gray_count]) |*p| _ = try p.insert(size, size);
    atlas.begin();
    try std.testing.expect(atlas.retain(&first));
    const chosen = try atlas.place(false, 17, 24);
    try std.testing.expectEqual(1, chosen[0]);
    try std.testing.expect(!atlas.retain(&other));
    try std.testing.expect(atlas.retain(&first));
    atlas.begin();
    try atlas.recycle(0);
    try std.testing.expect(!atlas.retain(&first));
}
