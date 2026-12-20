//! A single producer and single consumer share a FIFO of jobs. A slot is
//! owned by the worker until completion, then the renderer until drain().
//! No FT handles, cache entries or mutable glyph pixels cross threads.
const std = @import("std");
const c = @import("c");
const collection = @import("collection.zig");
const raster = @import("raster.zig");
const Key = raster.Key;
const Bitmap = raster.Bitmap;
const alloc = std.heap.c_allocator;
const Worker = @This();

pub const capacity = 64;
const Request = struct { key: Key, source: *const collection.Source, grid: ?collection.Metrics };
// At most one ready cache's worth of outstanding work can be retained
// before the next redraw. Bound stale requests during rapid scrolling.
pub const pending_limit = Cache.max_entries;

fd: c_int,
thread: c.pthread_t = undefined,
mutex: c.pthread_mutex_t = undefined,
condition: c.pthread_cond_t = undefined,
closing: bool = false,
faces: collection.Faces = undefined,
// Keep requests in stable batches. Publishing a spill only moves the
// submitted limit; it never relocates jobs or copies them into a ring.
// Only the first capacity requests can own decoded images at a time.
requests: Requests = .{},
results: [capacity]anyerror!Bitmap = undefined,
submitted: usize = 0,
completed: usize = 0,
drained: usize = 0,

const Requests = struct {
    const Batch = [capacity]Request;
    batches: [pending_limit / capacity]?*Batch = @splat(null),
    spare: ?*Batch = null,
    queued: usize = 0,

    fn deinit(self: *Requests) void {
        for (self.batches) |slot| if (slot) |batch| alloc.destroy(batch);
        if (self.spare) |batch| alloc.destroy(batch);
    }

    fn append(self: *Requests, job: Request) !void {
        const slot = &self.batches[self.queued % pending_limit / capacity];
        if (slot.* == null) {
            slot.* = self.spare orelse try alloc.create(Batch);
            self.spare = null;
        }
        slot.*.?[self.queued % capacity] = job;
        self.queued += 1;
    }

    fn at(self: *const Requests, i: usize) *const Request {
        return &self.batches[i % pending_limit / capacity].?[i % capacity];
    }

    // A full queue can wrap into the beginning of a partially drained
    // batch. In that case its next generation already owns the storage.
    fn release(self: *Requests, i: usize) void {
        if ((i + 1) % capacity != 0 or self.queued > i + 1 - capacity + pending_limit) return;
        const slot = &self.batches[i % pending_limit / capacity];
        if (self.spare == null) self.spare = slot.*.? else alloc.destroy(slot.*.?);
        slot.* = null;
    }
};

pub fn create() !*Worker {
    const self = try alloc.create(Worker);
    errdefer alloc.destroy(self);
    const fd = c.eventfd(0, c.EFD_NONBLOCK | c.EFD_CLOEXEC);
    if (fd < 0) return error.EventFd;
    self.* = .{ .fd = fd };
    return self;
}

// The display loop needs an eventfd at registration time, but the ASCII
// path needs neither a second FreeType library nor a sleeping pthread.
fn start(self: *Worker) !void {
    self.faces = try .init();
    errdefer self.faces.deinit();
    if (c.pthread_mutex_init(&self.mutex, null) != 0) return error.WorkerMutex;
    errdefer _ = c.pthread_mutex_destroy(&self.mutex);
    if (c.pthread_cond_init(&self.condition, null) != 0) return error.WorkerCondition;
    errdefer _ = c.pthread_cond_destroy(&self.condition);
    if (c.pthread_create(&self.thread, null, run, self) != 0) return error.WorkerThread;
}

pub fn destroy(self: *Worker) void {
    defer alloc.destroy(self);
    defer _ = c.close(self.fd);
    defer self.requests.deinit();
    if (self.submitted == 0) return;
    self.lock();
    self.closing = true;
    if (c.pthread_cond_signal(&self.condition) != 0) unreachable;
    self.unlock();
    if (c.pthread_join(self.thread, null) != 0) unreachable;
    for (self.drained..self.completed) |i| {
        if (self.results[i % capacity]) |bitmap| bitmap.deinit() else |err| {
            std.log.warn("discarding failed raster on shutdown: {t}", .{err});
        }
    }
    _ = c.pthread_cond_destroy(&self.condition);
    _ = c.pthread_mutex_destroy(&self.mutex);
    self.faces.deinit();
}

fn lock(self: *Worker) void {
    if (c.pthread_mutex_lock(&self.mutex) != 0) unreachable;
}

fn unlock(self: *Worker) void {
    if (c.pthread_mutex_unlock(&self.mutex) != 0) unreachable;
}

pub fn enqueue(self: *Worker, source: *const collection.Source, key: Key, grid: ?collection.Metrics) !bool {
    if (self.requests.queued - self.drained == pending_limit) return false;
    try self.requests.append(.{ .source = source, .key = key, .grid = grid });
    // Publish only after both allocation and thread startup succeeded.
    errdefer self.requests.queued -= 1;
    if (self.submitted == 0) try self.start();
    if (self.submitted - self.drained < capacity) self.publish(self.submitted + 1);
    return true;
}

fn publish(self: *Worker, limit: usize) void {
    self.lock();
    defer self.unlock();
    const idle = self.submitted == self.completed;
    self.submitted = limit;
    if (idle and c.pthread_cond_signal(&self.condition) != 0) unreachable;
}

fn run(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const self: *Worker = @ptrCast(@alignCast(ctx.?));
    self.lock();
    defer self.unlock();
    while (true) {
        while (!self.closing and self.completed == self.submitted) {
            if (c.pthread_cond_wait(&self.condition, &self.mutex) != 0) unreachable;
        }
        if (self.closing) return null;
        const job = self.requests.at(self.completed);
        const result = &self.results[self.completed % capacity];
        self.unlock();
        result.* = raster.render(&self.faces, job.source, job.key, job.grid);
        self.lock();
        self.completed += 1;
        // Only the first ready result arms the level-triggered event. The
        // same mutex protects consuming the event and detaching its batch.
        if (self.completed == self.drained + 1) {
            while (c.eventfd_write(self.fd, 1) != 0) {
                if (c.__errno_location().* != c.EINTR) @panic("font completion eventfd unavailable");
            }
        }
    }
}

pub fn drain(self: *Worker, cache: *Cache) !void {
    const first = self.drained;
    if (first == self.submitted) return;
    self.lock();
    // The worker publishes the count and arms the event under this
    // lock. No completion means there is no counter to consume.
    if (first == self.completed) {
        self.unlock();
        return;
    }
    var value: c.eventfd_t = undefined;
    while (c.eventfd_read(self.fd, &value) != 0) {
        const err = c.__errno_location().*;
        if (err == c.EINTR) continue;
        self.unlock();
        return error.EventFd;
    }
    self.drained = self.completed;
    self.unlock();
    cache.overflow_rasters = 0;
    // The old submitted limit still protects every detached result. Publish
    // new work only after transferring all pixels, including on failure.
    var failure: ?anyerror = null;
    for (first..self.drained) |i| {
        const key = self.requests.at(i).key;
        self.requests.release(i);
        const result: anyerror!void = if (self.results[i % capacity]) |bitmap|
            cache.insert(key, bitmap, .ready)
        else |err|
            err;
        result catch |err| {
            cache.cancel(key);
            // Drain every detached result, but don't replace the first
            // failure with a later one from the same wakeup.
            if (failure == null) {
                failure = err;
            } else std.log.warn("additional raster failure for face {d}, glyph {d} at {d}px: {t}", .{ key.face, key.glyph, key.px, err });
        };
    }
    const limit = @min(self.requests.queued, self.drained + capacity);
    if (limit != self.submitted) self.publish(limit);
    if (failure) |err| return err;
}

/// The GPU atlas is the first-level cache. This FIFO backs atlas eviction
/// and keeps a whole batch of new results resident regardless of insertion
/// order. Both pixel memory and bookkeeping (including spaces) are bounded.
pub const Cache = struct {
    const max_entries = 4096;
    const budget = capacity * raster.max_bytes;
    // Keep only an index per hash bucket, including pending requests. The
    // larger bitmap records occupy exactly the ready FIFO, not every empty
    // bucket or job still waiting for the worker.
    const pending = std.math.maxInt(u16);
    const Entry = struct { key: Key, bitmap: Bitmap };
    map: std.HashMapUnmanaged(Key, u16, Key.Context, std.hash_map.default_max_load_percentage) = .empty,
    fifo: []Entry = &.{},
    first: usize = 0,
    ready: usize = 0,
    removed: usize = 0,
    bytes: usize = 0,
    // Limit synchronous overflow to one batch between draws or drains.
    overflow_rasters: usize = 0,
    // Ready slots may be recycled while the renderer still has an upload
    // pointing at their pixels. Keep just those evicted allocations alive.
    borrowed: std.bit_set.Static(max_entries) = .empty,
    borrowing: bool = false,
    retired: std.ArrayList([]const u8) = .empty,

    fn borrow(self: *Cache, index: usize) void {
        self.borrowed.set(index);
        self.borrowing = true;
    }

    pub fn finishUploads(self: *Cache) void {
        self.overflow_rasters = 0;
        // A frame served by the GPU atlas has no borrowed bits to clear.
        if (!self.borrowing) return;
        self.borrowing = false;
        self.borrowed = .empty;
        for (self.retired.items) |pixels| alloc.free(pixels);
        self.retired.clearAndFree(alloc);
    }

    pub fn deinit(self: *Cache) void {
        self.finishUploads();
        for (0..self.ready) |i| self.fifo[(self.first + i) & (self.fifo.len - 1)].bitmap.deinit();
        self.map.deinit(alloc);
        alloc.free(self.fifo);
    }

    /// Outer null grants a reservation. Inner null means retry after a
    /// completion. Once saturated, probe without growing the table or
    /// leaving reservations for work that wasn't actually submitted.
    pub fn reserve(self: *Cache, key: Key) !??Bitmap {
        const index = if (!key.ascii and self.overflow_rasters == capacity)
            self.map.get(key) orelse return @as(?Bitmap, null)
        else blk: {
            // getOrPut grows before probing. At the load limit another
            // row asking for the same queued glyph mustn't double the map.
            if (self.map.available == 0) {
                if (self.map.get(key)) |existing| break :blk existing;
            }
            const entry = try self.map.getOrPut(alloc, key);
            if (!entry.found_existing) {
                entry.value_ptr.* = pending;
                return null;
            }
            break :blk entry.value_ptr.*;
        };
        if (index == pending) return @as(?Bitmap, null);
        const bitmap = self.fifo[index].bitmap;
        if (bitmap.pixels.len != 0) self.borrow(index);
        return bitmap;
    }

    // Failed reservations leave tombstones too. Rehash on the same budget
    // as evictions so failed loads don't degrade all subsequent lookups.
    fn remove(self: *Cache, key: Key) u16 {
        const value = self.map.fetchRemove(key).?.value;
        self.removed += 1;
        // A burst of canceled jobs can leave a large table of tombstones
        // and nothing else. Don't rehash or retain an empty screenful.
        if (self.map.count() == 0 and self.map.capacity() > 4 * capacity) {
            self.map.clearAndFree(alloc);
            self.removed = 0;
        } else if (self.removed >= self.map.capacity() / 2) {
            self.map.rehash(Key.Context{});
            self.removed = 0;
        }
        return value;
    }

    pub fn cancel(self: *Cache, key: Key) void {
        const index = self.remove(key);
        std.debug.assert(index == pending);
    }

    // Takes ownership of the bitmap even on failure. The caller still
    // owns its pending reservation and can cancel it on error.
    pub fn insert(self: *Cache, key: Key, bitmap: Bitmap, use: enum { ready, borrowed }) !void {
        errdefer bitmap.deinit();
        while (self.ready == max_entries or self.bytes + bitmap.pixels.len > budget) {
            const evicted = &self.fifo[self.first];
            if (self.borrowing and self.borrowed.isSet(self.first)) {
                try self.retired.append(alloc, evicted.bitmap.pixels);
                self.borrowed.unset(self.first);
            } else evicted.bitmap.deinit();
            const index = self.remove(evicted.key);
            std.debug.assert(index == self.first);
            self.ready -= 1;
            self.bytes -= evicted.bitmap.pixels.len;
            self.first = (self.first + 1) & (self.fifo.len - 1);
        }
        // Byte pressure can evict most of a ring before its tail wraps.
        // Move and reindex only the shorter side of a wrapped ring. The
        // suffix can run to the new end and still wrap into the old prefix.
        if (self.ready == self.fifo.len) {
            const end = self.fifo.len;
            self.fifo = try alloc.realloc(self.fifo, @max(capacity, 2 * end));
            const suffix = self.first > end / 2;
            const begin = if (suffix) self.first else 0;
            const stop = if (suffix) end else self.first;
            if (suffix) self.first += end;
            for (begin..stop) |i| {
                self.fifo[end + i] = self.fifo[i];
                self.map.getPtr(self.fifo[i].key).?.* = @intCast(end + i);
                if (self.borrowed.isSet(i)) {
                    self.borrowed.unset(i);
                    self.borrowed.set(end + i);
                }
            }
        }
        const index = (self.first + self.ready) & (self.fifo.len - 1);
        self.bytes += bitmap.pixels.len;
        if (use == .borrowed and bitmap.pixels.len != 0) self.borrow(index);
        self.fifo[index] = .{ .key = key, .bitmap = bitmap };
        self.ready += 1;
        self.map.getPtr(key).?.* = @intCast(index);
    }
};

test "refilling a saturated raster queue preserves both sides of a split batch" {
    var catalog = try collection.Catalog.init(0);
    defer catalog.deinit();
    var requests: Requests = .{};
    defer requests.deinit();
    const extra = capacity + 3;
    for (0..pending_limit + extra) |i| {
        if (i >= pending_limit) requests.release(i - pending_limit);
        try requests.append(.{
            .source = &catalog.sources[0],
            .key = .{ .glyph = @intCast(i), .px = 16, .style = 0, .face = 0 },
            .grid = null,
        });
    }
    for (extra..pending_limit + extra) |i| {
        try std.testing.expectEqual(i, requests.at(i).key.glyph);
        requests.release(i);
    }
}

test "a fully canceled queue accepts the same keys again without stale reservations" {
    var cache: Cache = .{};
    defer cache.deinit();
    var key: Key = .{ .glyph = 0, .px = 16, .style = 0, .face = 0 };
    for (0..pending_limit) |i| {
        key.glyph = @intCast(i);
        try std.testing.expect(try cache.reserve(key) == null);
    }
    for (0..pending_limit) |i| {
        key.glyph = @intCast(i);
        cache.cancel(key);
    }
    try std.testing.expectEqual(0, cache.map.capacity());
    try std.testing.expect(try cache.reserve(key) == null);
    try cache.insert(key, .{ .w = 1, .h = 1, .left = 0, .top = 1, .pixels = try alloc.dupe(u8, &.{221}), .color = false }, .ready);
    try std.testing.expectEqualSlices(u8, &.{221}, (try cache.reserve(key)).?.?.pixels);
}

test "ready pixels survive FIFO growth with cancellations and reversed completions" {
    var cache: Cache = .{};
    defer cache.deinit();
    var keys: [capacity * 2 + 1]Key = undefined;
    for (&keys, 0..) |*key, i| {
        key.* = .{ .glyph = @intCast(i), .px = 16, .style = 0, .face = 0 };
        try std.testing.expect(try cache.reserve(key.*) == null);
        if (i % 3 == 0) {
            try cache.insert(key.*, .{ .w = 1, .h = 1, .left = 0, .top = 1, .pixels = try alloc.dupe(u8, &.{@intCast(i)}), .color = false }, .ready);
        }
    }
    var n = keys.len;
    while (n != 0) {
        n -= 1;
        if (n % 3 == 0) continue;
        if (n % 3 == 1) cache.cancel(keys[n]) else try cache.insert(keys[n], .{ .w = 1, .h = 1, .left = 0, .top = 1, .pixels = try alloc.dupe(u8, &.{@intCast(n)}), .color = false }, .ready);
    }
    for (keys, 0..) |key, i| {
        if (i % 3 == 1) {
            try std.testing.expect(try cache.reserve(key) == null);
            cache.cancel(key);
        } else try std.testing.expectEqualSlices(u8, &.{@intCast(i)}, (try cache.reserve(key)).?.?.pixels);
    }
}

test "byte-limited FIFO wraps before growth and transfers outstanding uploads" {
    var cache: Cache = .{};
    defer cache.deinit();
    var key: Key = .{ .glyph = 0, .px = 16, .style = 0, .face = 0 };
    for (0..capacity + 1) |i| {
        key.glyph = @intCast(i);
        try std.testing.expect(try cache.reserve(key) == null);
        const pixels = try alloc.alloc(u8, raster.max_bytes);
        pixels[0] = @intCast(i);
        try cache.insert(key, .{ .w = 256, .h = 256, .left = 0, .top = 0, .pixels = pixels, .color = true }, .ready);
    }
    try std.testing.expectEqual(capacity, cache.fifo.len);
    const wrapped = key;
    const upload = (try cache.reserve(wrapped)).?.?;
    // An empty outline fits the byte budget but needs one more live slot.
    key.glyph += 1;
    try std.testing.expect(try cache.reserve(key) == null);
    try cache.insert(key, .{ .w = 0, .h = 0, .left = 0, .top = 0, .pixels = &.{}, .color = false }, .ready);
    try std.testing.expectEqual(upload.pixels.ptr, (try cache.reserve(wrapped)).?.?.pixels.ptr);
    for (0..capacity) |_| {
        key.glyph += 1;
        try std.testing.expect(try cache.reserve(key) == null);
        try cache.insert(key, .{ .w = 256, .h = 256, .left = 0, .top = 0, .pixels = try alloc.alloc(u8, raster.max_bytes), .color = true }, .ready);
    }
    try std.testing.expectEqual(1, cache.retired.items.len);
    try std.testing.expectEqual(upload.pixels.ptr, cache.retired.items[0].ptr);
    try std.testing.expectEqual(capacity, upload.pixels[0]);
}

test "growing near the end of a ring preserves FIFO order and both borrowed segments" {
    var cache: Cache = .{};
    defer cache.deinit();
    var key: Key = .{ .glyph = 0, .px = 16, .style = 0, .face = 0 };
    for (0..2 * capacity - 1) |i| {
        key.glyph = @intCast(i);
        try std.testing.expect(try cache.reserve(key) == null);
        const pixels = try alloc.alloc(u8, raster.max_bytes);
        pixels[0] = @intCast(i);
        try cache.insert(key, .{ .w = 256, .h = 256, .left = 0, .top = 0, .pixels = pixels, .color = true }, .ready);
    }
    const newest = key;
    key.glyph = capacity - 1;
    const oldest = key;
    const first = (try cache.reserve(oldest)).?.?;
    const last = (try cache.reserve(newest)).?.?;
    key.glyph = newest.glyph + 1;
    try std.testing.expect(try cache.reserve(key) == null);
    try cache.insert(key, .{ .w = 0, .h = 0, .left = 0, .top = 0, .pixels = &.{}, .color = false }, .ready);
    try std.testing.expectEqual(first.pixels.ptr, (try cache.reserve(oldest)).?.?.pixels.ptr);
    key.glyph += 1;
    try std.testing.expect(try cache.reserve(key) == null);
    try cache.insert(key, .{ .w = 1, .h = 1, .left = 0, .top = 0, .pixels = try alloc.dupe(u8, &.{1}), .color = false }, .ready);
    try std.testing.expect(try cache.reserve(oldest) == null);
    cache.cancel(oldest);
    try std.testing.expectEqual(first.pixels.ptr, cache.retired.items[0].ptr);
    try std.testing.expectEqual(capacity - 1, first.pixels[0]);
    try std.testing.expectEqual(last.pixels.ptr, (try cache.reserve(newest)).?.?.pixels.ptr);
    try std.testing.expectEqual(2 * capacity - 2, last.pixels[0]);
}

test "evicting spaces stays bounded and retains live pixels across a full FIFO wrap" {
    var cache: Cache = .{};
    defer cache.deinit();
    const empty: Bitmap = .{ .w = 0, .h = 0, .left = 0, .top = 0, .pixels = &.{}, .color = false };
    var key: Key = .{ .glyph = 0, .px = 16, .style = 0, .face = 0 };
    const oldest = key;
    for (0..Cache.max_entries * 2) |i| {
        key.glyph = @intCast(i);
        try std.testing.expect(try cache.reserve(key) == null);
        if (i == Cache.max_entries) {
            const pixels = try alloc.dupe(u8, &.{137});
            try cache.insert(key, .{ .w = 1, .h = 1, .left = 0, .top = 1, .pixels = pixels, .color = false }, .ready);
        } else try cache.insert(key, empty, .ready);
    }
    try std.testing.expect(cache.map.get(oldest) == null);
    key.glyph = Cache.max_entries;
    const hit = (try cache.reserve(key)).?.?;
    try std.testing.expectEqualSlices(u8, &.{137}, hit.pixels);
    key.glyph = Cache.max_entries * 2;
    try std.testing.expect(try cache.reserve(key) == null);
    try cache.insert(key, empty, .ready);
    try std.testing.expectEqual(0, cache.bytes);
    // A queued completion can evict a hit already referenced by an upload.
    try std.testing.expectEqual(1, cache.retired.items.len);
    try std.testing.expectEqualSlices(u8, &.{137}, hit.pixels);
    cache.finishUploads();
    try std.testing.expectEqual(0, cache.retired.items.len);
}

test "synchronous pixels survive FIFO slot reuse only for their upload batch" {
    var cache: Cache = .{};
    defer cache.deinit();
    var key: Key = .{ .glyph = 0, .px = 16, .style = 0, .face = 0 };
    var upload: []const u8 = undefined;
    for (0..Cache.max_entries + 3) |i| {
        key.glyph = @intCast(i);
        try std.testing.expect(try cache.reserve(key) == null);
        if (i < 3) {
            const pixels = try alloc.dupe(u8, &.{@intCast(i)});
            try cache.insert(key, .{ .w = 1, .h = 1, .left = 0, .top = 1, .pixels = pixels, .color = false }, if (i == 1) .ready else .borrowed);
            if (i == 0) cache.finishUploads();
            if (i == 2) upload = pixels;
        } else try cache.insert(key, .{ .w = 0, .h = 0, .left = 0, .top = 0, .pixels = &.{}, .color = false }, .borrowed);
    }
    // The previous batch and an unobserved completion are already free.
    try std.testing.expectEqual(1, cache.retired.items.len);
    try std.testing.expectEqual(upload.ptr, cache.retired.items[0].ptr);
    try std.testing.expectEqualSlices(u8, &.{2}, upload);
}
