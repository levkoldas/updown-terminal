//! Size-class slabs of mapped geometry. A draw reads immutable blocks directly
//! via device addresses. Changing a row whose old version is still in flight
//! is copy-on-write; moving a row only changes the frame's segment table.
const std = @import("std");
const vk = @import("vk");
const Device = @import("Device.zig");
const Damage = @import("Damage.zig");
const Geometry = @This();
const alloc = std.heap.c_allocator;

pub const Row = struct {
    /// Unique placement for damage, independent of the immutable quad stream.
    slot: u32,
    content: u32,
    version: u64,
    y: i32,
    height: u32,
    quads: []const Quad,
};

pub const Quad = extern struct {
    x: i16,
    y: i16,
    w: u16,
    h: u16,
    // Two 11-bit coordinates address a full 2048² layer. Keep the complete
    // instance in one naturally aligned vec4 load in the vertex shader.
    tex: packed struct(u32) {
        u: u11 = 0,
        v: u11 = 0,
        kind: enum(u2) { solid, mask, color } = .solid,
        layer: u8 = 0,
    } = .{},
    color: u32,
};

const segment_width = 8;
const max_segments = std.math.maxInt(u32) / segment_width;
// One CPU bounding box per 512 bytes of long rows. Reuse the ink reduction
// to skip unrelated groups for every disjoint scissor, without sorting quads.
const group_width = 32;
const slab_size = 256 * 1024;
const warm_slab_size = 32 * 1024;
const Segment = extern struct {
    address: vk.DeviceAddress,
    y: i32,
    count: u32,
};

comptime {
    std.debug.assert(@sizeOf(Quad) == 16 and @sizeOf(Segment) == 16);
}

pub const Batch = struct {
    first_instance: u32,
    count: u32,
    // The strip has four vertices and no vertex buffer. Use the high
    // bits of firstVertex to convey log2(lanes per segment) to the shader.
    first_vertex: u32 = 4 * std.math.log2_int(u32, segment_width),

    fn range(start: u32, end: u32, widest: u32, tail: u32) Batch {
        // Only intermediate segments need padding. In particular, a
        // cursor column across N rows needs N instances, not 8*(N-1)+1.
        if (end - start <= 1) {
            if (tail <= segment_width) return .{ .first_instance = start * segment_width, .count = tail };
            const shift: u5 = @intCast(std.math.log2_int_ceil(u32, tail));
            return .{ .first_instance = start << shift, .first_vertex = @as(u32, shift) * 4, .count = tail };
        }
        const shift: u5 = @intCast(std.math.log2_int_ceil(u32, widest));
        return .{
            .first_instance = start << shift,
            .first_vertex = @as(u32, shift) * 4,
            .count = ((end - start - 1) << shift) + tail,
        };
    }
};

const Slab = struct {
    next: ?*Slab,
    next_free: ?*Slab = null,
    buffer: Device.Buffer,
    stride: usize,
    free: u64,
    mask: u64,
    groups: []Ink,
    pending: u64 = 0,
    next_pending: ?*Slab = null,

    fn allocGroups(stride: usize, blocks: usize) ![]Ink {
        const count = stride / (@sizeOf(Quad) * group_width);
        if (count <= 1) return &.{};
        return alloc.alloc(Ink, count * blocks);
    }

    fn acquire(self: *Slab, head: *?*Slab) Block {
        const index: u6 = @intCast(@ctz(self.free));
        self.free &= self.free - 1;
        if (self.free == 0) head.* = self.next_free;
        return .{ .slab = self, .index = index };
    }

    fn destroy(self: *Slab, device: *Device) void {
        self.buffer.deinit(device);
        alloc.free(self.groups);
        alloc.destroy(self);
    }
};

const Block = struct {
    slab: *Slab,
    index: u6,

    fn offset(self: Block) usize {
        return self.slab.stride * self.index;
    }

    fn address(self: Block) vk.DeviceAddress {
        return self.slab.buffer.address + self.offset();
    }

    fn groups(self: Block, count: usize) []Ink {
        if (self.slab.groups.len == 0) return &.{};
        const first = self.offset() / (@sizeOf(Quad) * group_width);
        return self.slab.groups[first..][0..((count + group_width - 1) / group_width)];
    }

    fn measure(self: Block, quads: []const Quad, edit: ?Edit) Ink {
        const boxes = self.groups(quads.len);
        if (boxes.len == 0) return Ink.measure(quads);
        // Even a pure truncation must remeasure its last partial group.
        const first = if (edit) |e| @max(e.first, e.paint_end) / group_width else 0;
        const end = if (edit) |e| (e.end + group_width - 1) / group_width else boxes.len;
        for (boxes[first..end], first..) |*box, i| {
            const start = i * group_width;
            if (edit) |e| {
                if (e.unchanged(start, start + group_width)) continue;
            }
            box.* = Ink.measure(quads[start..@min(start + group_width, quads.len)]);
        }
        return Ink.combine(.{}, boxes);
    }
};

const Ink = struct {
    top: i32 = std.math.maxInt(i32),
    bottom: i32 = std.math.minInt(i32),
    left: i32 = std.math.maxInt(i32),
    right: i32 = std.math.minInt(i32),

    fn combine(self: Ink, boxes: []const Ink) Ink {
        var ink = self;
        for (boxes) |box| {
            ink.top = @min(ink.top, box.top);
            ink.bottom = @max(ink.bottom, box.bottom);
            ink.left = @min(ink.left, box.left);
            ink.right = @max(ink.right, box.right);
        }
        return ink;
    }

    fn measure(quads: []align(1) const Quad) Ink {
        var ink: Ink = .{};
        var i: usize = 0;
        // Separate signed positions from unsigned dimensions before
        // widening. Texture coordinates and color contribute no bounds.
        // Leave short repairs to the scalar loop without a horizontal fold.
        if (quads.len >= 16) {
            const Words = @Vector(32, i16);
            const Lanes = @Vector(8, i32);
            const index = @Vector(8, i32){ 0, 8, 16, 24, ~@as(i32, 0), ~@as(i32, 8), ~@as(i32, 16), ~@as(i32, 24) };
            var left: Lanes = @splat(std.math.maxInt(i32));
            var top = left;
            var right: Lanes = @splat(std.math.minInt(i32));
            var bottom = right;
            while (i + 8 <= quads.len) : (i += 8) {
                const pair: *align(1) const [2]Words = @ptrCast(quads.ptr + i);
                const a = pair[0];
                const b = pair[1];
                const x: Lanes = @intCast(@shuffle(i16, a, b, index));
                const y: Lanes = @intCast(@shuffle(i16, a, b, index ^ @as(Lanes, @splat(1))));
                const w: @Vector(8, u16) = @bitCast(@shuffle(i16, a, b, index ^ @as(Lanes, @splat(2))));
                const h: @Vector(8, u16) = @bitCast(@shuffle(i16, a, b, index ^ @as(Lanes, @splat(3))));
                left = @min(left, x);
                top = @min(top, y);
                right = @max(right, x + @as(Lanes, @intCast(w)));
                bottom = @max(bottom, y + @as(Lanes, @intCast(h)));
            }
            ink = .{ .left = @reduce(.Min, left), .top = @reduce(.Min, top), .right = @reduce(.Max, right), .bottom = @reduce(.Max, bottom) };
        }
        for (quads[i..]) |q| {
            ink.top = @min(ink.top, q.y);
            ink.bottom = @max(ink.bottom, @as(i32, q.y) + q.h);
            ink.left = @min(ink.left, q.x);
            ink.right = @max(ink.right, @as(i32, q.x) + q.w);
        }
        return ink;
    }

    // Test the actual ink, not the already clamped damage. A row can
    // straddle opposite viewport edges without a single visible glyph.
    fn inside(self: Ink, y: i32, band: Damage.Band) bool {
        return self.left >= band.left and self.right <= band.right and self.insideY(y, band);
    }

    fn insideY(self: Ink, y: i32, band: Damage.Band) bool {
        return @as(i64, y) + self.top >= band.top and @as(i64, y) + self.bottom <= band.bottom;
    }

    // Overhanging accents, underlines, and panel margins must be repaired on
    // both sides of a move, even when outside the row's nominal cell bounds.
    fn bounds(self: Ink, row: Row, extent: vk.Extent2D) Damage.Band {
        const y: i64 = row.y;
        if (row.quads.len == 0) return .empty;
        return .{
            .top = @intCast(std.math.clamp(y + self.top, 0, extent.height)),
            .bottom = @intCast(std.math.clamp(y + self.bottom, 0, extent.height)),
            .left = @intCast(std.math.clamp(@as(i64, self.left), 0, extent.width)),
            .right = @intCast(std.math.clamp(@as(i64, self.right), 0, extent.width)),
        };
    }
};

const Slot = struct {
    seen: u64 = 0,
    content: u32 = 0,
    version: u64 = 0,
    order: u32 = 0,
    // Indexed by paint order, not slot ID. This inverse map fits beside
    // the forward index because placements have unique u32 IDs.
    at_order: u32 = 0,
    first_segment: usize = 0,
    y: i32 = 0,
    bounds: Damage.Band = .empty,
};

// The last read belongs to the allocation, not to any one placement.
const Content = struct {
    const Read = struct { first: u32, end: u32 };

    seen: u64 = 0,
    version: u64 = 0,
    last_read: u64 = 0,
    // A background and a distant glyph often share a scissor but not a
    // segment. Preserve the gap without a per-quad GPU ownership map.
    reads: [2]Read = undefined, // valid only while last_read is in flight
    ink: Ink = .{},
    // Row allocations and read endpoints already have a u32 limit. Keep
    // the previous draw's sharing bit here without growing the index.
    count: u32 = 0,
    repeated: bool = false,
    block: Block = undefined, // owned iff count != 0

    fn noteRead(self: *Content, serial: u64, span: Read) void {
        // The two frame slots retire the preceding draw before the next
        // edit. Never inherit its wider read through successive repairs.
        if (self.last_read != serial) {
            self.last_read = serial;
            self.reads = @splat(span);
            return;
        }
        // Repeated complete placements read exactly the same range.
        if (self.reads[0].first <= span.first and self.reads[0].end >= span.end) return;
        // Scissors and shared placements visit the block in arbitrary order.
        // Sort the three intervals and bridge only the cheaper gap. Overlaps
        // have zero cost; a bridge can only overestimate the protected bytes.
        var left, var middle = self.reads;
        var right = span;
        if (right.first < middle.first) std.mem.swap(Read, &right, &middle);
        if (middle.first < left.first) std.mem.swap(Read, &middle, &left);
        if (middle.first -| left.end <= right.first -| middle.end) {
            left.end = @max(left.end, middle.end);
        } else {
            right.first = middle.first;
            right.end = @max(right.end, middle.end);
        }
        self.reads = .{ left, right };
    }
};

slots: std.ArrayList(Slot) = .empty,
contents: std.ArrayList(Content) = .empty,
active_contents: usize = 0,
slabs: [32]?*Slab = @splat(null),
// Growth and trimming walk the allocation list in creation order. Admission
// never walks past full slabs, even during a burst of one-block rows.
available: [32]?*Slab = @splat(null),
trim_mask: u32 = 0,
// With two frame slots, only the latest submission can still own blocks
// when update runs. Retire all of its reads together, one mask per slab.
retired: ?*Slab = null,
retire_after: u64 = 0,
generation: u64 = 1,
background: u32 = 0,
extent: vk.Extent2D = .{ .width = 0, .height = 0 },
row_segments: usize = 0,
min_top: i32 = std.math.maxInt(i32),
max_bottom: i32 = std.math.minInt(i32),
active: usize = 0,
ordered: bool = true,
clipped: bool = false,

pub fn deinit(self: *Geometry, device: *Device) void {
    self.slots.deinit(alloc);
    self.contents.deinit(alloc);
    for (self.slabs) |first| {
        var current = first;
        while (current) |slab| {
            current = slab.next;
            slab.destroy(device);
        }
    }
}

fn acquireBlock(self: *Geometry, device: *Device, count: usize) !Block {
    const class = std.math.log2_int_ceil(usize, @max(segment_width, count));
    if (class >= self.slabs.len) return error.RowTooWide;
    if (self.available[class]) |slab| return slab.acquire(&self.available[class]);
    // A short prompt or status line need not open another size class in
    // each window. Borrow spare blocks only from the next warm class, and
    // only within the same shrink threshold used by replace. Busy classes
    // still grow independently; never pin a large burst slab this way.
    if (self.slabs[class] == null and class + 1 < self.slabs.len) {
        if (self.available[class + 1]) |larger| {
            if (larger.buffer.bytes.len <= warm_slab_size and larger.stride <= 4 * count * @sizeOf(Quad))
                return larger.acquire(&self.available[class + 1]);
        }
    }
    const stride = (@as(usize, 1) << @intCast(class)) * @sizeOf(Quad);
    // A single long prompt, decoration or combining run need not reserve a
    // full slab. Grow only busy classes, leaving room for copy-on-write in
    // the initial allocation whenever two rows still fit within the cap.
    const budget = if (self.slabs[class]) |head| @min(slab_size, 2 *| head.buffer.bytes.len) else warm_slab_size;
    const blocks = @min(std.math.clamp(slab_size / stride, 1, 64), @max(2, budget / stride));
    const mask = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - blocks);
    const slab = try alloc.create(Slab);
    errdefer alloc.destroy(slab);
    const groups = try Slab.allocGroups(stride, blocks);
    errdefer alloc.free(groups);
    slab.* = .{
        .next = self.slabs[class],
        .groups = groups,
        .buffer = try Device.Buffer.create(device, stride * blocks, .geometry),
        .stride = stride,
        .free = mask,
        .mask = mask,
    };
    self.slabs[class] = slab;
    self.available[class] = slab;
    return slab.acquire(&self.available[class]);
}

fn release(self: *Geometry, slab: *Slab, mask: u64) void {
    const class = std.math.log2_int(usize, slab.stride / @sizeOf(Quad));
    if (slab.free == 0) {
        slab.next_free = self.available[class];
        self.available[class] = slab;
    }
    slab.free |= mask;
    if (slab.free != slab.mask) return;
    self.trim_mask |= @as(u32, 1) << @intCast(class);
}

// A completed frame can free a whole slab just before copy-on-write needs
// it again. Only trim after admitting the new rows, once per affected class.
fn trim(self: *Geometry, device: *Device) void {
    while (self.trim_mask != 0) : (self.trim_mask &= self.trim_mask - 1) {
        const class = @ctz(self.trim_mask);
        const first = &self.slabs[class];
        var free = &self.available[class];
        var link = first;
        while (link.*) |slab| {
            if (slab.free == slab.mask and (link != first or slab.next != null or slab.buffer.bytes.len > warm_slab_size)) {
                link.* = slab.next;
                slab.destroy(device);
            } else {
                if (slab.free != 0) {
                    free.* = slab;
                    free = &slab.next_free;
                }
                link = &slab.next;
            }
        }
        free.* = null;
    }
}

fn entry(comptime T: type, list: *std.ArrayList(T), index: u32) !*T {
    if (index >= list.items.len) {
        const added = try list.addManyAsSlice(alloc, @as(usize, index) + 1 - list.items.len);
        @memset(added, .{});
    }
    return &list.items[index];
}

// A large grid can collapse to a handful of placements or just one shared
// stream. IDs need not be dense: retain the last live entry, not just the
// number of entries. Unique slots also leave room for the inverse order map.
fn trimIndex(comptime T: type, list: *std.ArrayList(T), generation: u64, active: usize) void {
    if (list.capacity <= warm_slab_size / @sizeOf(T) or active >= list.capacity / 4) return;
    var end = list.items.len;
    while (end > active and list.items[end - 1].seen != generation) end -= 1;
    if (end < list.capacity / 4) list.shrinkAndFree(alloc, end);
}

fn discard(self: *Geometry, device: *Device, content: *Content) void {
    if (content.count == 0) return;
    const slab = content.block.slab;
    const bit = @as(u64, 1) << content.block.index;
    if (content.last_read > device.completed) {
        std.debug.assert(self.retired == null or self.retire_after == content.last_read);
        self.retire_after = content.last_read;
        if (slab.pending == 0) {
            slab.next_pending = self.retired;
            self.retired = slab;
        }
        slab.pending |= bit;
    } else self.release(slab, bit);
    content.count = 0;
}

fn releaseCompleted(self: *Geometry, completed: u64) void {
    if (self.retire_after > completed) return;
    while (self.retired) |slab| {
        self.retired = slab.next_pending;
        self.release(slab, slab.pending);
        slab.pending = 0;
    }
}

/// Between draws (including after a resize), no imminent writes can
/// reuse the released blocks before trimming empty slabs.
pub fn collectIdle(self: *Geometry, device: *Device) void {
    self.releaseCompleted(device.completed);
    self.trim(device);
}

// Equal geometry need not be rewritten, even if an atlas upload changed
// its pixels. Only narrow the actual damage when texels are also stable.
// Compare the existing coherent mapping, never an uncached BAR.
const Edit = struct {
    first: usize,
    end: usize,
    // Through this quad offset only texture or tint changed. The GPU
    // still needs the writes, but the CPU ink boxes remain exact.
    paint_end: usize = 0,
    // Keep the two widest clean gaps in stream order, prioritizing gaps
    // that protect an in-flight read. Both fit in the space of one pair
    // of usize offsets: they lie in the old block.
    gaps: [2]Content.Read = @splat(.{ .first = 0, .end = 0 }),

    fn unchanged(self: Edit, first: usize, end: usize) bool {
        inline for (self.gaps) |gap| {
            if (first >= gap.first and end <= gap.end) return true;
        }
        return false;
    }

    fn overlapsRead(self: Edit, content: *const Content) bool {
        for (content.reads) |span| {
            const first = @max(self.first, span.first);
            const end = @min(self.end, span.end);
            // A read can extend past a truncation. Only the intersection
            // with the edit must fit in the untouched gap, not the whole read.
            if (first < end and !self.unchanged(first, end)) return true;
        }
        return false;
    }

    fn gapPriority(gap: Content.Read, busy: ?*const Content) u32 {
        // A read crossing two gaps also crosses an actual write and must
        // copy anyway. Otherwise at most two gaps can protect either read.
        if (busy) |content| for (content.reads) |span| {
            if (gap.first < span.end and gap.end > span.first) return std.math.maxInt(u32);
        };
        return gap.end - gap.first;
    }

    fn extend(self: *Edit, start: usize, end: usize, busy: ?*const Content) void {
        const previous = self.end;
        self.end = end;
        if (start <= previous) return;
        const gap = Content.Read{ .first = @intCast(previous), .end = @intCast(start) };
        const a, const b = self.gaps;
        if (a.end == 0) {
            self.gaps[0] = b;
        } else {
            const left = gapPriority(a, busy);
            const right = gapPriority(b, busy);
            if (gapPriority(gap, busy) <= @min(left, right)) return;
            if (left < right) self.gaps[0] = b;
        }
        self.gaps[1] = gap;
    }

    // Bound positional matching on unrelated scrolling text. Compare each
    // trailing edge at its own offset (counters can gain a digit), and probe
    // the middle for tables where both the ID and value columns change.
    fn similar(old: *const Content, new: []const Quad) bool {
        const common = @min(old.count, new.len);
        if (common == 0 or @max(old.count, new.len) - common > segment_width) return false;
        const buffer = &old.block.slab.buffer;
        if (!buffer.host_cached) return false;
        const base: [*]align(1) const Quad = @ptrCast(buffer.bytes.ptr + old.block.offset());
        if (common < segment_width * 2) return equal(base[0], new[0]) or
            equal(base[old.count - 1], new[new.len - 1]) or equal(base[common / 2], new[common / 2]);
        if (sameSegment(base, new.ptr) or
            sameSegment(base + (old.count - segment_width), new.ptr + (new.len - segment_width))) return true;
        // An isolated matching segment inside two unrelated lines is not
        // evidence of sparse damage. For two changing edges, probe both
        // ends of the stable interior before paying for a full row diff.
        if (old.count != new.len) return false;
        const left = @min(segment_width, (common - segment_width) / 2);
        const right = common - segment_width - left;
        return sameSegment(base + left, new.ptr + left) and
            (left == right or sameSegment(base + right, new.ptr + right));
    }

    fn between(content: *const Content, row: Row, extent: vk.Extent2D, damage: ?*Damage, busy: bool) ?Edit {
        const new = row.quads;
        const common = @min(content.count, new.len);
        if (common == 0) return null;
        const block = content.block;
        const buffer = &block.slab.buffer;
        if (!buffer.host_cached) return null;
        const base: [*]align(1) const Quad = @ptrCast(buffer.bytes.ptr + block.offset());
        const old = base[0..content.count];
        const first = skipEqual(old, new, 0, common);
        const dirty = damage orelse {
            // Translation, resize or recycled texels invalidate pixels, not
            // the mapping. Probe just the two outstanding reads inside the
            // write, not the entire intervening row. A read past a previous
            // truncation cannot be compared against the old stream.
            const tail = if (old.len == new.len) equalTail(old, new, common - first) else 0;
            var edit: Edit = .{ .first = first, .end = new.len - tail };
            if (busy and first < edit.end) for (content.reads, 0..) |span, i| {
                if (span.end <= first or span.first >= edit.end) continue;
                const start = @max(span.first, edit.gaps[0].end);
                const end = @min(span.end, edit.end);
                if (start >= end) continue;
                if (start <= first or end > common or skipEqual(old, new, start, end) != end) return null;
                if (span.first < start) {
                    edit.gaps[0].end = @intCast(end);
                } else edit.gaps[i] = .{ .first = start, .end = @intCast(end) };
            };
            return edit;
        };
        // A shifted suffix (e.g. the pinned label) moves in the block but
        // not on screen. Still diff the aligned part: the block cursor is
        // painted before text, so typing changes both ends of that part.
        const suffix = if (old.len != new.len) equalTail(old, new, common - first) else 0;
        const aligned = common - suffix;
        // A new selection or block cursor inserts a fill *before* the text
        // and can recolor a glyph far into it. If the streams line up after
        // that insertion, compare the shifted text for damage, not against
        // its previous neighbour. The mapped suffix still has to move.
        const removed = old.len - common;
        const inserted = new.len - common;
        const shifted = old.len != new.len and first < aligned and equal(old[first + removed], new[first + inserted]);
        const a = old[(if (shifted) removed else 0)..];
        const b = new[(if (shifted) inserted else 0)..];
        var start = if (shifted) skipEqual(a, b, first + 1, aligned) else first;
        var edit: Edit = .{ .first = first, .end = first, .paint_end = first };
        while (start < aligned) {
            // Start a paint run on an actual tint change. Adjacent glyph
            // replacements often share a box by chance: splitting there
            // fragments a dense edit into many separate damage searches.
            if (!shifted and a[start].color != b[start].color and sameRect(a[start], b[start])) {
                const end = skipPaint(a, b, start, aligned);
                markPaint(dirty, row, extent, content, start, end);
                if (edit.paint_end == edit.end) edit.paint_end = end;
                edit.extend(start, end, if (busy) content else null);
                start = skipEqual(a, b, end, aligned);
                continue;
            }
            const end = skipDifferent(a, b, start + 1, aligned);
            var ink = start;
            while (ink < end and markFill(dirty, row, extent, a[ink], b[ink])) ink += 1;
            // Adjacent entries need not be adjacent cells: spaces do not
            // generate glyphs. Preserve wide gutters between short changing
            // fields, without rescanning dense full-row replacements.
            if (end - ink > 1 and end - ink <= Damage.limit) {
                for (ink + 1..end) |i| {
                    // A changed glyph may precede a resizing rule or bar.
                    // Keep its unchanged interior even in a mixed run.
                    const fill = markFill(dirty, row, extent, a[i], b[i]);
                    if (!fill and !separated(a[i - 1], a[i]) and !separated(b[i - 1], b[i])) continue;
                    if (ink < i) mark(dirty, row, extent, a[ink..i], b[ink..i]);
                    ink = i + @intFromBool(fill);
                }
            }
            if (ink == 0 and end == common) return null;
            if (!shifted) edit.extend(start, end, if (busy) content else null);
            if (ink != end) mark(dirty, row, extent, a[ink..end], b[ink..end]);
            start = skipEqual(a, b, end + 1, aligned);
        }
        if (old.len != new.len) {
            // The unmatched quads precede either the shifted run or just
            // the common suffix. Spaces leave no entries between fields.
            const longer: []align(1) const Quad = if (removed != 0) old else new;
            const offset = if (shifted) first else aligned;
            const extra = longer[offset..][0 .. longer.len - common];
            markFields(dirty, row, extent, extra);
            if (shifted) return .{ .first = first, .end = new.len };
            edit.extend(aligned, new.len, if (busy) content else null);
        }
        return edit;
    }

    fn markPaint(damage: *Damage, row: Row, extent: vk.Extent2D, content: *const Content, first: usize, end: usize) void {
        if (end - first <= Damage.limit) return markFields(damage, row, extent, row.quads[first..end]);
        // Whole groups, including a short final one, already have exact
        // bounds. Only reduce the edges cut by this particular paint run.
        var ink: Ink = .{};
        var i = first;
        while (i < end) {
            const stop = @min(end, std.mem.alignForward(usize, i + 1, group_width));
            const box = if (i == 0 and stop == content.count)
                content.ink
            else if (i % group_width == 0 and (stop % group_width == 0 or stop == content.count))
                content.block.groups(content.count)[i / group_width]
            else
                Ink.measure(row.quads[i..stop]);
            // Group boundaries need not line up with field boundaries.
            // Only inspect the quads if the box is unusually wide for
            // this many cells. A compact group still costs one box read.
            if (box.right - box.left > (stop - i) * row.height) {
                if (ink.left < ink.right) damage.add(ink.bounds(row, extent));
                markFields(damage, row, extent, row.quads[i..stop]);
                ink = .{};
            } else if (ink.left < ink.right and @max(ink.left, box.left) - @min(ink.right, box.right) > row.height / 2) {
                damage.add(ink.bounds(row, extent));
                ink = box;
            } else ink = ink.combine(&.{box});
            i = stop;
        }
        if (ink.left < ink.right) damage.add(ink.bounds(row, extent));
    }

    fn markFields(damage: *Damage, row: Row, extent: vk.Extent2D, quads: []align(1) const Quad) void {
        var field: usize = 0;
        if (quads.len <= group_width) for (1..quads.len) |i| {
            if (!separated(quads[i - 1], quads[i])) continue;
            damage.add(Ink.measure(quads[field..i]).bounds(row, extent));
            field = i;
        };
        damage.add(Ink.measure(quads[field..]).bounds(row, extent));
    }

    fn separated(a: Quad, b: Quad) bool {
        const end = @min(@as(i32, a.x) + a.w, @as(i32, b.x) + b.w);
        return @as(i32, @max(a.x, b.x)) - end > @max(a.w, b.w);
    }

    // Selection fills, progress bars and rules can span the whole line.
    // At the same paint position an overlapping solid contributes exactly
    // the same color on the intersection, even with translucent blending.
    fn markFill(damage: *Damage, row: Row, extent: vk.Extent2D, a: Quad, b: Quad) bool {
        if (a.tex.kind != .solid or b.tex.kind != .solid or a.color != b.color) return false;
        const a_end = @as(i32, a.x) + a.w;
        const b_end = @as(i32, b.x) + b.w;
        if (@max(a.x, b.x) >= @min(a_end, b_end)) return false;
        const a_bottom = @as(i32, a.y) + a.h;
        const b_bottom = @as(i32, b.y) + b.h;
        const top = @max(a.y, b.y);
        const bottom = @min(a_bottom, b_bottom);
        if (top >= bottom) return false;
        // Both axes can change in one edit. The upper and lower strips
        // belong to just one fill; only the common scanlines have sides.
        if (a.y != b.y) {
            const upper = if (a.y < b.y) a else b;
            const strip: Ink = .{ .top = upper.y, .bottom = top, .left = upper.x, .right = @as(i32, upper.x) + upper.w };
            damage.add(strip.bounds(row, extent));
        }
        if (a_bottom != b_bottom) {
            const lower = if (a_bottom > b_bottom) a else b;
            const strip: Ink = .{ .top = bottom, .bottom = @max(a_bottom, b_bottom), .left = lower.x, .right = @as(i32, lower.x) + lower.w };
            damage.add(strip.bounds(row, extent));
        }
        var strip: Ink = .{ .top = top, .bottom = bottom, .left = @min(a.x, b.x), .right = @max(a.x, b.x) };
        if (a.x != b.x) damage.add(strip.bounds(row, extent));
        if (a_end != b_end) {
            strip.left = @min(a_end, b_end);
            strip.right = @max(a_end, b_end);
            damage.add(strip.bounds(row, extent));
        }
        return true;
    }

    fn mark(damage: *Damage, row: Row, extent: vk.Extent2D, old: []align(1) const Quad, new: []const Quad) void {
        const before = Ink.measure(old).bounds(row, extent);
        const after = Ink.measure(new).bounds(row, extent);
        // Equal-height replacement ink with touching or overlapping
        // edges has an exact rectangular union. Submit it once, before
        // either fragment can force a premature merge at the band limit.
        if (before.top == after.top and before.bottom == after.bottom and
            before.left <= after.right and after.left <= before.right)
            return damage.add(before.cover(after));
        damage.add(before);
        damage.add(after);
    }

    // Compare both halves of each quad, including texture and color. One
    // mismatching half suffices. Keep the mask interleaved so both forward
    // and reverse scans can locate the boundary without reloading a group.
    inline fn differences(a: [*]align(1) const Quad, b: [*]const Quad) u16 {
        const Words = @Vector(segment_width * 2, u64);
        const old: *align(1) const Words = @ptrCast(a);
        const new: *align(@alignOf(Quad)) const Words = @ptrCast(b);
        return @bitCast(old.* != new.*);
    }

    inline fn sameRect(a: Quad, b: Quad) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a)[0..8], std.mem.asBytes(&b)[0..8]);
    }

    // The first quad is known to differ only in texture or color. In the
    // comparison mask each even bit is XYWH and each odd bit is paint.
    fn skipPaint(a: []align(1) const Quad, b: []const Quad, start: usize, limit: usize) usize {
        var i = start + 1;
        if (i == limit or equal(a[i], b[i])) return i;
        while (i + segment_width <= limit) : (i += segment_width) {
            const mismatch = differences(a.ptr + i, b.ptr + i) ^ 0xaaaa;
            if (mismatch != 0) return i + @ctz(mismatch) / 2;
        }
        while (i < limit and sameRect(a[i], b[i]) and !equal(a[i], b[i])) i += 1;
        return i;
    }

    fn skipDifferent(a: []align(1) const Quad, b: []const Quad, start: usize, limit: usize) usize {
        var i = start;
        // Most cursor and typing edits are just one glyph. Only enter the
        // vector loop if the second entry has changed as well.
        if (i >= limit or equal(a[i], b[i])) return i;
        i += 1;
        while (i + segment_width <= limit) : (i += segment_width) {
            const diff = differences(a.ptr + i, b.ptr + i);
            const matches = ~(diff | (diff >> 1)) & 0x5555;
            if (matches != 0) return i + @ctz(matches) / 2;
        }
        while (i < limit and !equal(a[i], b[i])) i += 1;
        return i;
    }

    // A narrow cursor edit can leave a long common middle as well as a
    // prefix. Compare whole segments, including on unaligned mappings.
    fn skipEqual(a: []align(1) const Quad, b: []const Quad, start: usize, limit: usize) usize {
        if (start >= limit or !equal(a[start], b[start])) return start;
        var i = start + 1;
        while (i + segment_width <= limit) : (i += segment_width) {
            const diff = differences(a.ptr + i, b.ptr + i);
            if (diff != 0) return i + @ctz(diff) / 2;
        }
        while (i < limit and equal(a[i], b[i])) i += 1;
        return i;
    }

    fn equalTail(a: []align(1) const Quad, b: []const Quad, limit: usize) usize {
        var n: usize = 0;
        while (n + segment_width <= limit) : (n += segment_width) {
            const offset = n + segment_width;
            const diff = differences(a.ptr + (a.len - offset), b.ptr + (b.len - offset));
            if (diff != 0) return n + @clz(diff) / 2;
        }
        while (n < limit and equal(a[a.len - 1 - n], b[b.len - 1 - n])) n += 1;
        return n;
    }

    inline fn sameSegment(a: [*]align(1) const Quad, b: [*]const Quad) bool {
        return std.mem.eql(u8, std.mem.asBytes(a[0..segment_width]), std.mem.asBytes(b[0..segment_width]));
    }

    fn equal(a: Quad, b: Quad) bool {
        return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    }
};

// The first placement overwrites the only old stream. For a repeated
// run, diff once in local coordinates and clip separately at each origin.
// Bias signed quad Y so even ink above a clipped first copy survives.
const SharedEdit = struct {
    const origin = -@as(i32, std.math.minInt(i16));
    content: ?u32 = null,
    local: Damage = .{},

    fn measure(self: *SharedEdit, old: *const Content, row: Row, width: u32, busy: bool) ?Edit {
        var relative = row;
        relative.y = origin;
        self.local.len = 0;
        const edit = Edit.between(old, relative, .{ .width = width, .height = std.math.maxInt(u32) }, &self.local, busy);
        self.content = if (edit != null) row.content else null;
        return edit;
    }

    fn apply(self: *const SharedEdit, damage: *Damage, y: i32, height: u32) void {
        const offset = @as(i64, y) - origin;
        for (self.local.items()) |band| {
            var placed = band;
            placed.top = @intCast(std.math.clamp(offset + band.top, 0, height));
            placed.bottom = @intCast(std.math.clamp(offset + band.bottom, 0, height));
            damage.add(placed);
        }
    }
};

fn replace(self: *Geometry, device: *Device, content: *Content, row: Row, edit: ?Edit) !void {
    if (edit) |e| {
        if (e.first == content.count and e.first == row.quads.len) {
            // Preserve last_read: an earlier submission still owns the block.
            content.version = row.version;
            return;
        }
    }
    const bytes = std.mem.sliceAsBytes(row.quads);
    const repaint = edit != null and edit.?.paint_end == edit.?.end and content.count == row.quads.len;
    if (content.count != 0) {
        const stride = content.block.slab.stride;
        // Coherent mappings need separation only at the bytes accessed. A
        // truncation writes nothing: keep the old read range intact so even a
        // later append cannot overwrite a previous, longer submission.
        const busy = content.last_read > device.completed and (if (edit) |e| e.overlapsRead(content) else true);
        if (busy or bytes.len > stride or bytes.len == 0 or
            stride > @max(4 * bytes.len, segment_width * @sizeOf(Quad))) self.discard(device, content);
    }
    if (content.count == 0) content.last_read = 0;
    if (bytes.len != 0) {
        const reuse = content.count != 0;
        if (!reuse) {
            const next = try self.acquireBlock(device, row.quads.len);
            if (repaint) {
                // Discard leaves the old CPU boxes alive until trim. A
                // borrowed larger class may introduce a single box where
                // the old block only needed the content-wide reduction.
                const boxes = next.groups(row.quads.len);
                if (boxes.len == 1) boxes[0] = content.ink else if (boxes.len != 0)
                    @memcpy(boxes, content.block.groups(row.quads.len));
            }
            content.block = next;
        }
        const block = content.block;
        const dest = block.slab.buffer.bytes[block.offset()..][0..bytes.len];
        if (reuse and edit != null) {
            const e = edit.?;
            var first = e.first * @sizeOf(Quad);
            const end = e.end * @sizeOf(Quad);
            for (e.gaps) |gap| {
                if (gap.end == 0) continue;
                const stop = @as(usize, gap.first) * @sizeOf(Quad);
                @memcpy(dest[first..stop], bytes[first..stop]);
                first = @as(usize, gap.end) * @sizeOf(Quad);
            }
            @memcpy(dest[first..end], bytes[first..end]);
        } else @memcpy(dest, bytes);
        if (!repaint) content.ink = block.measure(row.quads, if (reuse) edit else null);
    } else content.ink = .{};
    content.count = @intCast(row.quads.len);
    content.version = row.version;
}

// A scroll rotates slot IDs, but often only a few columns at each screen
// position change. Pair the incoming row with the unclaimed old placement
// at that position. Pass its displaced history on to the other slot, so
// every old placement is still consumed (or erased) exactly once. Never
// move the content blocks or their in-flight ownership with the history.
fn matchPosition(self: *Geometry, slot: *Slot, order: usize, row: Row, previous: u64) void {
    const index = self.slots.items[order].at_order;
    const other = &self.slots.items[index];
    if (other.seen != previous or other.order != order or other.y != row.y) return;
    // Even an unrelated incoming line must pass on its history. Stopping
    // here would strand every subsequent slot on a downward scroll.
    std.mem.swap(Slot, slot, other);
    // The inverse map belongs to the index, not to the placement.
    std.mem.swap(u32, &slot.at_order, &other.at_order);
    // A new top line has no displaced history. The following slot can
    // still claim the next position, even when the grid gained a row.
    if (other.seen == previous) self.slots.items[other.order].at_order = index;
}

pub fn update(self: *Geometry, device: *Device, rows: []const Row, bg: u32, extent: vk.Extent2D, mode: enum { full, atlas_changed, incremental }) !Damage {
    self.releaseCompleted(device.completed);
    // A failed admission can leave both generations partially represented.
    // Never interpret those partial counters as a committed scene. Discard
    // through normal retirement so outstanding reads remain protected.
    errdefer {
        for (self.contents.items) |*content| self.discard(device, content);
        self.contents.clearAndFree(alloc);
        self.slots.clearAndFree(alloc);
        self.active = 0;
        self.active_contents = 0;
        self.extent = .{ .width = 0, .height = 0 };
        self.trim(device);
    }
    const previous = self.generation;
    self.generation += 1;
    const invalidate = mode == .full or self.background != bg or !std.meta.eql(self.extent, extent);
    self.extent = extent;
    self.background = bg;
    self.row_segments = 0;
    self.min_top = std.math.maxInt(i32);
    self.max_bottom = std.math.minInt(i32);
    self.ordered = true;
    self.clipped = false;
    var previous_y: i32 = std.math.minInt(i32);
    var missing = self.active;
    var displaced = false;
    var missing_contents = self.active_contents;
    self.active_contents = 0;
    try self.slots.ensureTotalCapacity(alloc, rows.len);
    var damage: Damage = .{};
    if (invalidate) damage.add(.full(extent));
    var shared: SharedEdit = .{};
    var highest_order: usize = 0;
    for (rows, 0..) |row, order| {
        const slot = try entry(Slot, &self.slots, row.slot);
        std.debug.assert(slot.seen != self.generation);
        const fresh = slot.seen != previous;
        const moved = fresh or slot.y != row.y;
        if (moved and !invalidate and mode == .incremental and order < self.active and (fresh or slot.order > order)) {
            self.matchPosition(slot, order, row, previous);
            displaced = displaced or (fresh and slot.seen == previous);
        }
        const retained = slot.seen == previous;
        missing -= @intFromBool(retained);
        self.slots.items[order].at_order = row.slot;
        const changed = !retained or slot.content != row.content or slot.version != row.version;

        const stationary = !invalidate and retained and slot.y == row.y and slot.order >= highest_order;
        const content = try entry(Content, &self.contents, row.content);
        var narrowed = false;
        if (content.seen != self.generation) {
            const resident = content.seen == previous;
            missing_contents -= @intFromBool(resident);
            if (!resident or content.version != row.version) {
                // Resize and translation can require repainting every pixel
                // without requiring a new copy of the row's unchanged bytes.
                const narrow = stationary and slot.content == row.content and mode == .incremental;
                const busy = content.last_read > device.completed;
                const edit = if (!resident)
                    null
                else if (narrow and content.repeated)
                    shared.measure(content, row, extent.width, busy)
                else
                    Edit.between(content, row, extent, if (narrow) &damage else null, busy);
                narrowed = edit != null and narrow;
                try self.replace(device, content, row, edit);
            }
            content.seen = self.generation;
            content.repeated = false;
            self.active_contents += 1;
        } else content.repeated = true;
        // Replacing an earlier occurrence here would also change its draw.
        if (content.version != row.version or content.count != row.quads.len) return error.ConflictingRowContent;
        const bounds = if (invalidate or changed or slot.y != row.y)
            content.ink.bounds(row, extent)
        else
            slot.bounds;
        if (row.y < previous_y) self.ordered = false;
        previous_y = row.y;
        slot.first_segment = self.row_segments;
        const visible = bounds.top < bounds.bottom and bounds.left < bounds.right;
        if (visible) {
            self.row_segments += (row.quads.len + segment_width - 1) / segment_width;
            if (row.quads.len > 1 and !self.clipped and !content.ink.inside(row.y, .full(extent))) self.clipped = true;
            self.min_top = @min(self.min_top, content.ink.top);
            self.max_bottom = @max(self.max_bottom, content.ink.bottom);
        }
        if (!invalidate) {
            if (changed and stationary and slot.content == row.content and shared.content == row.content) {
                shared.apply(&damage, row.y, extent.height);
                narrowed = true;
            }
            // A cursor or selection can split one copy off a shared row, or
            // merge it back. Compare against the old stream if it still holds
            // that version. Never apply this diff to the new allocation.
            if (stationary and slot.content != row.content and mode == .incremental) {
                const old = &self.contents.items[slot.content];
                if (old.version == slot.version and (!moved or Edit.similar(old, row.quads)))
                    narrowed = Edit.between(old, row, extent, &damage, false) != null;
            }
            // Fully damaged rows already repaint both sides of every overlap.
            // A bottom slot reused at the top must not invalidate the stationary
            // rows it crossed. Keep order only among rows with surviving ink,
            // including narrow edits whose untouched parts can still overlap.
            if (!narrowed and (changed or slot.y != row.y or slot.order < highest_order)) {
                if (retained and !std.meta.eql(slot.bounds, bounds)) damage.add(slot.bounds);
                damage.add(bounds);
            } else if (visible) highest_order = slot.order;
        }
        slot.y = row.y;
        slot.order = @intCast(order);
        slot.content = row.content;
        slot.version = row.version;
        slot.bounds = bounds;
        slot.seen = self.generation;
    }
    // Most frames retain every slot. Only visit the spare capacity when a
    // row actually vanished, and retire it even if the extent did not change.
    self.active = rows.len;
    if (missing != 0 or displaced) {
        // A new slot can consume the last high ID's history without
        // leaving any unclaimed ink to erase.
        if (missing != 0) for (self.slots.items) |*slot| {
            if (slot.seen != previous) continue;
            if (!invalidate) damage.add(slot.bounds);
            slot.seen = 0; // at_order may already describe a surviving row.
            missing -= 1;
            if (missing == 0) break;
        };
        trimIndex(Slot, &self.slots, self.generation, self.active);
    }
    // A stream can survive even when every old placement was removed.
    // Defer the sweep until all new references are known, and skip it when
    // every old stream was encountered (including in-place replacements).
    if (missing_contents != 0) {
        for (self.contents.items) |*content| {
            if (content.seen != previous) continue;
            self.discard(device, content);
            content.* = .{};
            missing_contents -= 1;
            if (missing_contents == 0) break;
        }
        trimIndex(Content, &self.contents, self.generation, self.active_contents);
    }
    self.trim(device);
    return damage;
}

const BandRows = struct {
    rows: []const Row,
    segments: usize,
    width: u32 = segment_width,
    // One row commonly has two runs: an overlapping fill and distant
    // glyphs. Keep both spans through sizing and emission so we don't
    // search the row again or pin the clean gap between them.
    leading: ?Content.Read = null,
    crop: ?Content.Read = null,

    fn compactCrop(self: *BandRows, visible: Runs, copies: usize, preceding: usize) void {
        var runs = visible;
        const head = runs.next() orelse {
            self.rows = &.{};
            self.segments = 0;
            return;
        };
        var first = head.first;
        var end = first + head.count;
        var leading: ?Content.Read = null;
        var starts: usize = 0;
        var count = head.segments();
        while (runs.next()) |run| {
            if (run.first != end) {
                if (starts != 0) return;
                starts = count;
                leading = .{ .first = @intCast(first), .end = @intCast(end) };
                first = run.first;
            }
            end = run.first + run.count;
            count += run.segments();
        }
        // Several decorations can overlap a clipped word (panel, selection,
        // underline). Split at the first gap inside the head segment when
        // both runs fit a smaller draw within the existing table bound.
        if (leading == null and count <= 2 and head.count >= 3 and self.segments >= 2 * copies) {
            var stop = first + 1;
            const last = first + head.count - 1;
            while (stop < last and !Runs.outside(visible.quads[stop], visible.y, visible.clip)) stop += 1;
            if (stop < last) {
                runs.offset = stop + 1;
                const next = runs.seek();
                const tail = end - next;
                const width = std.math.ceilPowerOfTwoAssert(usize, @max(stop - first, tail));
                if (width + tail < end - first) {
                    leading = .{ .first = @intCast(first), .end = @intCast(stop) };
                    first = next;
                    starts = 1;
                    count = 2;
                }
            }
        }
        self.leading = leading;
        self.crop = .{ .first = @intCast(first), .end = @intCast(end) };
        // Align the second run and each repeat; later copies start at
        // multiples of the same count. Only the very last tail is unpadded.
        if (copies > 1) starts |= count;
        self.pack(starts, count * copies, preceding);
    }

    // Coalesce adjacent segments without adding a single padding instance.
    // Every row start must remain aligned to the wider stride; the final
    // row may end anywhere. This includes a lone long prompt as well as
    // scrolling runs of fixed-width output. Clipped runs keep their own gaps.
    fn compact(self: *BandRows, geometry: *const Geometry, band: Damage.Band, preceding: usize) void {
        // Packing shrinks the table, not the u32 instance count.
        if (self.segments <= 1 or self.segments > max_segments) return;
        var starts: usize = 0;
        var next: usize = 0;
        for (self.rows, 0..) |row, i| {
            if (row.quads.len == 0) continue;
            // The overhang search is conservative. A nearby row outside
            // the scissor consumes no table entries or alignment padding.
            if (row.quads.len == 1) {
                if (!geometry.slots.items[row.slot].bounds.intersects(band)) continue;
            } else if (Runs.clipped(row, band, &geometry.contents.items[row.content])) |visible| {
                if (!geometry.slots.items[row.slot].bounds.intersects(band)) continue;
                if (next != 0) return;
                // Horizontal scissors through repeated text see the same
                // runs on every complete placement. Search the stream once,
                // unless either edge also cuts through a placement vertically.
                const ink = geometry.contents.items[row.content].ink;
                var copies: usize = 1;
                var end = i + 1;
                for (self.rows[end..], end..) |later, j| {
                    if (!geometry.slots.items[later.slot].bounds.intersects(band)) continue;
                    if (later.content != row.content or !ink.insideY(later.y, band)) return;
                    copies += 1;
                    end = j + 1;
                }
                if (copies > 1 and !ink.insideY(row.y, band)) return;
                self.rows = self.rows[i..end];
                self.compactCrop(visible, copies, preceding);
                return;
            }
            if (next & 1 != 0) return;
            starts |= next;
            next += (row.quads.len + segment_width - 1) / segment_width;
        }
        self.pack(starts, next, preceding);
    }

    fn pack(self: *BandRows, starts: usize, next: usize, preceding: usize) void {
        self.segments = next;
        if (next <= 1 or starts & 1 != 0) return;
        const shift: u5 = @intCast(if (starts == 0) std.math.log2_int_ceil(usize, next) else @ctz(starts));
        const width = @as(u32, segment_width) << shift;
        const last = (next - 1) >> shift;
        // firstInstance and every index through the last segment must fit.
        if (preceding +| last > @as(u32, max_segments) >> shift) return;
        self.width = width;
        self.segments = last + 1;
    }

    fn before(y: i64, row: Row) bool {
        return row.y < y;
    }
};

// A single tall accent or panel can invert the order of the ink bounds,
// but not the grid origins. Expand the search by the actual local extrema
// and still test each candidate's ink before drawing. Keep painter order.
fn bandRows(self: *const Geometry, rows: []const Row, band: Damage.Band) BandRows {
    if (self.row_segments == 0) return .{ .rows = &.{}, .segments = 0 };
    if (!self.ordered) return .{ .rows = rows, .segments = self.row_segments };
    const first_y = @as(i64, band.top) - self.max_bottom + 1;
    const end_y = @as(i64, band.bottom) - self.min_top;
    const start = if (rows[0].y < first_y) std.sort.partitionPoint(Row, rows, first_y, BandRows.before) else 0;
    const end = if (rows[rows.len - 1].y >= end_y) start + std.sort.partitionPoint(Row, rows[start..], end_y, BandRows.before) else rows.len;
    if (start == end) return .{ .rows = &.{}, .segments = 0 };
    const limit = if (end == rows.len) self.row_segments else self.slots.items[rows[end].slot].first_segment;
    return .{ .rows = rows[start..end], .segments = limit - self.slots.items[rows[start].slot].first_segment };
}

// Backgrounds, decorations, glyphs and cursors are not sorted by X. For a
// narrow repair, start each segment on the next visible quad and trim its
// tail without gathering or copying quads. Advancing by a whole segment from
// that start keeps the original ceil(len / segment_width) upper bound.
const Runs = struct {
    quads: []const Quad,
    clip: Damage.Band,
    groups: []const Ink,
    y: i32,
    offset: usize = 0,

    fn clipped(row: Row, band: Damage.Band, content: *const Content) ?Runs {
        if (row.quads.len == 1 or content.ink.inside(row.y, band)) return null;
        return .{ .quads = row.quads, .clip = band, .groups = content.block.groups(row.quads.len), .y = row.y };
    }

    fn seek(self: *const Runs) usize {
        var first = self.offset;
        while (first < self.quads.len) {
            var limit = self.quads.len;
            if (self.groups.len != 0) {
                const i = first / group_width;
                const box = self.groups[i];
                limit = @min(limit, (i + 1) * group_width);
                const y: i64 = self.y;
                if (box.left >= self.clip.right or box.right <= self.clip.left or
                    y + box.top >= self.clip.bottom or y + box.bottom <= self.clip.top)
                {
                    first = limit;
                    continue;
                }
            }
            while (first < limit) : (first += 1) {
                if (!outside(self.quads[first], self.y, self.clip)) return first;
            }
        }
        return first;
    }

    fn outside(q: Quad, y: i32, band: Damage.Band) bool {
        const top = @as(i64, y) + q.y;
        return q.x >= band.right or @as(i32, q.x) + q.w <= band.left or
            top >= band.bottom or top + q.h <= band.top;
    }

    const Run = struct {
        first: usize,
        count: u32,

        fn segments(self: Run) usize {
            return (@as(usize, self.count) + segment_width - 1) / segment_width;
        }
    };

    fn next(self: *Runs) ?Run {
        const first = self.seek();
        if (first == self.quads.len) return null;
        // A narrow label can be the only unpainted part of a long row.
        // Complete groups are already aligned to the segment stride: emit
        // the whole covered span without probing each segment's edges.
        if (first % group_width == 0 and self.groups.len != 0) {
            const start = first / group_width;
            var i = start;
            while (i < self.groups.len and self.groups[i].inside(self.y, self.clip)) i += 1;
            if (i != start) {
                self.offset = @min(i * group_width, self.quads.len);
                return .{ .first = first, .count = @intCast(self.offset - first) };
            }
        }
        var end = @min(first + segment_width, self.quads.len);
        const head = self.offset == 0;
        self.offset = end;
        while (end > first + 1 and outside(self.quads[end - 1], self.y, self.clip)) end -= 1;
        // A fill and a clipped word can share a segment even when the word
        // doesn't straddle its boundary. Keep the clean middle editable on
        // distinct rows too. Spend two entries only when two natural segments
        // remain and every visible quad in them fits the two half-width runs.
        if (head and end - first >= 3 and self.offset < self.quads.len) split: {
            // Search from the latest possible split. A centered probe
            // alone misses a short clipped suffix after several fills.
            const half = segment_width / 2;
            var gap = @min(first + half, end - 2);
            while (!outside(self.quads[gap], self.y, self.clip)) {
                if (gap == first + 1 or end - gap > half) break :split;
                gap -= 1;
            }
            var restart = gap + 1;
            while (outside(self.quads[restart], self.y, self.clip)) restart += 1;
            const limit = @min(self.offset + segment_width, self.quads.len);
            for (self.quads[@min(restart + half, limit)..limit]) |q| {
                if (!outside(q, self.y, self.clip)) break :split;
            }
            self.offset = restart;
            end = gap;
            while (end > first + 1 and outside(self.quads[end - 1], self.y, self.clip)) end -= 1;
        }
        return .{ .first = first, .count = @intCast(end - first) };
    }
};

inline fn emitSpan(segments: [*]align(1) Segment, cursor: *u32, widest: *u32, address: vk.DeviceAddress, y: i32, width: u32, read: Content.Read) u32 {
    var remaining = read.end - read.first;
    widest.* = @max(widest.*, @min(remaining, width));
    var base = address + @as(usize, read.first) * @sizeOf(Quad);
    while (remaining > width) : (remaining -= width) {
        segments[cursor.*] = .{ .address = base, .y = y, .count = width };
        cursor.* += 1;
        base += @as(usize, width) * @sizeOf(Quad);
    }
    segments[cursor.*] = .{ .address = base, .y = y, .count = remaining };
    cursor.* += 1;
    return remaining;
}

/// Each scanline band takes exactly one instanced triangle-strip draw, including
/// overlapping backgrounds, glyphs, decorations, and cursor in caller order.
pub fn batch(self: *Geometry, device: *Device, rows: []const Row, repair: *const Damage, table: *Device.Buffer, batches: *[Damage.limit]Batch) !usize {
    const full = repair.len == 1 and std.meta.eql(repair.bands[0], Damage.Band.full(self.extent));
    const uncut = full and !self.clipped;
    var ranges: [Damage.limit]BandRows = undefined;
    // Prefix counts exclude long rows outside these bands. A single very
    // wide row elsewhere should not force a second pass over every run.
    var upper: usize = 0;
    for (repair.items(), 0..) |band, i| {
        var range: BandRows = if (full) .{ .rows = rows, .segments = self.row_segments } else self.bandRows(rows, band);
        range.compact(self, band, upper);
        // An empty scene or a band through blank placements only needs
        // the clear. Neither sizing nor emission needs a second row walk.
        if (range.segments == 0) range.rows = &.{};
        ranges[i] = range;
        upper +|= range.segments;
    }
    // Retain capacity for a full redraw without multiplying the entire scene
    // by the number of narrow repairs in this frame.
    table.trim(device, (if (full) upper else @max(self.row_segments, upper)) *| @sizeOf(Segment));
    const capacity = @min(table.bytes.len / @sizeOf(Segment), max_segments);
    if (upper > capacity) {
        // For an uncut redraw the visible count from update is exact.
        var needed: usize = if (uncut) upper else 0;
        if (!uncut) for (repair.items(), 0..) |band, i| {
            if (ranges[i].crop != null or ranges[i].width > segment_width) {
                needed += ranges[i].segments;
                continue;
            }
            for (ranges[i].rows) |row| {
                const bounds = self.slots.items[row.slot].bounds;
                if (!bounds.intersects(band)) continue;
                if (Runs.clipped(row, band, &self.contents.items[row.content])) |visible| {
                    var runs = visible;
                    while (runs.next()) |run| needed += run.segments();
                } else needed += (row.quads.len + segment_width - 1) / segment_width;
            }
        };
        if (needed > max_segments) return error.TooManyInstances;
        try table.ensure(device, needed * @sizeOf(Segment), .segments);
    }
    var cursor: u32 = 0;
    for (repair.items(), 0..) |band, i| {
        const first = cursor;
        const width = ranges[i].width;
        var widest: u32 = 0;
        var tail: u32 = 0;
        if (ranges[i].crop) |crop| {
            const content = &self.contents.items[ranges[i].rows[0].content];
            const address = content.block.address();
            const segments: [*]align(1) Segment = @ptrCast(table.bytes.ptr);
            const leading = ranges[i].leading;
            if (leading) |span| content.noteRead(device.submitted + 1, span);
            content.noteRead(device.submitted + 1, crop);
            for (ranges[i].rows) |row| {
                if (!self.slots.items[row.slot].bounds.intersects(band)) continue;
                if (leading) |span| _ = emitSpan(segments, &cursor, &widest, address, row.y, width, span);
                tail = emitSpan(segments, &cursor, &widest, address, row.y, width, crop);
            }
        } else for (ranges[i].rows) |row| {
            const slot = &self.slots.items[row.slot];
            if (row.quads.len == 0 or !slot.bounds.intersects(band)) continue;
            const content = &self.contents.items[row.content];
            const address = content.block.address();
            const clip = if (uncut or width > segment_width) null else Runs.clipped(row, band, content);
            var read: Content.Read = .{ .first = 0, .end = @intCast(row.quads.len) };
            if (clip) |visible| {
                var runs = visible;
                var run = runs.next() orelse continue;
                read.first = @intCast(run.first);
                const segments: [*]align(1) Segment = @ptrCast(table.bytes.ptr);
                while (true) {
                    const start: u32 = @intCast(run.first);
                    read.end = start + run.count;
                    tail = emitSpan(segments, &cursor, &widest, address, row.y, width, .{ .first = start, .end = read.end });
                    run = runs.next() orelse break;
                    if (run.first != read.end) {
                        content.noteRead(device.submitted + 1, read);
                        read.first = @intCast(run.first);
                    }
                }
            } else {
                const segments: [*]align(1) Segment = @ptrCast(table.bytes.ptr);
                tail = emitSpan(segments, &cursor, &widest, address, row.y, width, read);
            }
            content.noteRead(device.submitted + 1, read);
        }
        batches[i] = .range(first, cursor, widest, tail);
    }
    return cursor;
}

fn mappedSlab(geometry: *Geometry, mapped: []Quad, width: usize) !*Slab {
    const class = std.math.log2_int(usize, width);
    const mask = (@as(u64, 1) << @intCast(mapped.len / width)) - 1;
    const slab = try alloc.create(Slab);
    errdefer alloc.destroy(slab);
    const stride = width * @sizeOf(Quad);
    slab.* = .{ .next = geometry.slabs[class], .buffer = .{ .bytes = std.mem.sliceAsBytes(mapped), .address = @intFromPtr(mapped.ptr), .host_cached = true }, .stride = stride, .free = mask, .mask = mask, .groups = try Slab.allocGroups(stride, mapped.len / width) };
    geometry.slabs[class] = slab;
    slab.next_free = geometry.available[class];
    geometry.available[class] = slab;
    return slab;
}

test "shrinking sparse identities retires unused slabs and preserves the surviving placement" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var first: [segment_width]Quad = undefined;
    var other: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &other, segment_width);
    _ = try mappedSlab(&geometry, &first, segment_width);
    const extent = vk.Extent2D{ .width = 60, .height = 20 };
    const line = [_]Quad{.{ .x = 5, .y = 0, .w = 8, .h = 8, .color = 0xffffffff }};
    const keep = Row{ .slot = 17, .content = 9, .version = 1, .y = 0, .height = 10, .quads = &line };
    const drop = Row{ .slot = 2047, .content = 2047, .version = 1, .y = 10, .height = 10, .quads = &line };
    _ = try geometry.update(&device, &.{ keep, drop }, 0, extent, .full);
    const damage = try geometry.update(&device, &.{keep}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 10, .bottom = 18, .left = 5, .right = 13 }}, damage.items());
    try std.testing.expect(geometry.slots.capacity < drop.slot and geometry.contents.capacity < drop.content);
    try std.testing.expectEqual(0, (try geometry.update(&device, &.{keep}, 0, extent, .incremental)).len);
    var relocated = keep;
    relocated.slot = drop.slot;
    try std.testing.expectEqual(0, (try geometry.update(&device, &.{relocated}, 0, extent, .incremental)).len);
    try std.testing.expectEqual(0, (try geometry.update(&device, &.{keep}, 0, extent, .incremental)).len);
    try std.testing.expect(geometry.slots.capacity < drop.slot);
    const class = std.math.log2_int(usize, segment_width);
    try std.testing.expect(geometry.available[class] == null);
    _ = try geometry.update(&device, &.{}, 0, extent, .incremental);
    var next = keep;
    next.version += 1;
    next.quads = &.{.{ .x = 22, .y = 0, .w = 8, .h = 8, .color = 0xffffffff }};
    _ = try geometry.update(&device, &.{next}, 0, extent, .incremental);
    try std.testing.expectEqual(22, first[0].x);
}

test "viewport clipping does not submit offscreen rows even during a full clear" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var quads: [64]Quad = undefined;
    @memset(quads[0..32], .{ .x = -10, .y = 0, .w = 10, .h = 8, .color = 0xffffffff });
    @memset(quads[32..], .{ .x = 80, .y = 0, .w = 10, .h = 8, .color = 0xffffffff });
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 80, .height = 10 };
    const clear = try geometry.update(&device, &.{row}, 0, extent, .full);
    var table: Device.Buffer = .{};
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(0, try geometry.batch(&device, &.{row}, &clear, &table, &batches));
    try std.testing.expectEqual(0, batches[0].count);
    try std.testing.expectEqual(0, geometry.contents.items[0].last_read);
    row.version += 1;
    quads[37].x -= 1;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    var segment: Segment = undefined;
    table.bytes = std.mem.asBytes(&segment);
    try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &clear, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[37]), segment.address);
    try std.testing.expectEqual(1, batches[0].count);
}

test "single-row repairs compact long streams without shifting preceding draws" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var quads: [97]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    const rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads },
        .{ .slot = 1, .content = 0, .version = 1, .y = 30, .height = 10, .quads = &quads },
    };
    _ = try geometry.update(&device, &rows, 0, .{ .width = 1000, .height = 40 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 50, .right = 58 });
    repair.add(.{ .top = 30, .bottom = 38, .left = 0, .right = 968 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[5]), segments[0].address);
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[1].address);
    try std.testing.expectEqual(30, segments[1].y);
    try std.testing.expectEqual(97, segments[1].count);
    try std.testing.expectEqual(Batch{ .first_vertex = 28, .first_instance = 128, .count = 97 }, batches[1]);
}

test "a cropped run crossing segment boundaries uses one exact read after another band" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 64);
    var quads: [64]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 640, .height = 10 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 0, .right = 8 });
    repair.add(.{ .top = 0, .bottom = 8, .left = 135, .right = 431 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[13]), segments[1].address);
    try std.testing.expectEqual(31, segments[1].count);
    try std.testing.expectEqual(Batch{ .first_vertex = 20, .first_instance = 32, .count = 31 }, batches[1]);
    device.submitted = 1;
    row.version += 1;
    quads[12].color = 0xff00ff00;
    quads[44].color = 0xff00ff00;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(quads[12].color, mapped[12].color);
    try std.testing.expectEqual(quads[44].color, mapped[44].color);
    row.version += 1;
    quads[43].color = 0xff0000ff;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[43].color);
    try std.testing.expectEqual(quads[43].color, mapped[64 + 43].color);
}

test "a stale scissor packs two separated runs without reading the gap or dropping a third run" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var quads: [64]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{
        .x = @intCast(i * 10),
        .y = if (i < 16 or (i >= 32 and i < 45)) 0 else if (i == 56) 10 else 20,
        .w = 8,
        .h = 8,
        .color = 0xffffffff,
    };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 30, .quads = &quads };
    const extent = vk.Extent2D{ .width = 640, .height = 30 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 0, .right = 640 });
    var segments: [5]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    try std.testing.expectEqual(Batch{ .first_instance = 0, .first_vertex = 16, .count = 29 }, batches[0]);
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[0].address);
    try std.testing.expectEqual(16, segments[0].count);
    try std.testing.expectEqual(@intFromPtr(&mapped[32]), segments[1].address);
    try std.testing.expectEqual(13, segments[1].count);
    device.submitted = 1;
    row.version += 1;
    quads[25].color = 0xff00ff00;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(quads[25].color, mapped[25].color);

    repair.bands[0].bottom = 18;
    try std.testing.expectEqual(5, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    for (segments, [_]usize{ 0, 8, 32, 40, 56 }) |segment, i| try std.testing.expectEqual(@intFromPtr(&mapped[i]), segment.address);
    try std.testing.expectEqual(1, segments[4].count);
}

test "clipped groups retain both sides of a hidden field and the last partial segment" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [256]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 128);
    var streams: [2][99]Quad = undefined;
    var rows: [2]Row = undefined;
    for (&rows, &streams, 0..) |*row, *stream, i| {
        const id: u32 = @intCast(i);
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = stream };
        for (stream, 0..) |*q, j| q.* = .{ .x = if (j >= 32 and j < 64) 500 else @intCast(2 * j), .y = 0, .w = 2, .h = 10, .color = 0xffffffff - id };
    }
    _ = try geometry.update(&device, &rows, 0, .{ .width = 512, .height = 20 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .left = 0, .right = 200, .top = 0, .bottom = 20 });
    var storage: [18]Segment = undefined;
    var table: Device.Buffer = .{ .bytes = std.mem.sliceAsBytes(&storage) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(storage.len, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(72 + 67, batches[0].count);
    for (storage, 0..) |segment, i| {
        const j = i % 9;
        const offset = i / 9 * 128 + j * 8 + @as(usize, if (j < 4) 0 else 32);
        try std.testing.expectEqual(@intFromPtr(&mapped[offset]), segment.address);
        try std.testing.expectEqual(@as(u32, if (j == 8) 3 else 8), segment.count);
    }
}

test "overhang candidates outside a repair do not fragment a long visible row" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var small: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &small, small.len);
    var quads: [49]Quad = undefined;
    for (&quads, 0..) |*quad, i| quad.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    const tall = [_]Quad{.{ .x = 500, .y = -12, .w = 8, .h = 32, .color = 0xffffffff }};
    const rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &tall },
        .{ .slot = 1, .content = 1, .version = 1, .y = 10, .height = 10, .quads = &quads },
        .{ .slot = 2, .content = 0, .version = 1, .y = 20, .height = 10, .quads = &tall },
    };
    _ = try geometry.update(&device, &rows, 0, .{ .width = 510, .height = 30 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 10, .bottom = 18, .left = 0, .right = 488 });
    var segments: [7]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(1, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[0].address);
    try std.testing.expectEqual(quads.len, segments[0].count);
    try std.testing.expectEqual(10, segments[0].y);
    try std.testing.expectEqual(0, geometry.contents.items[0].last_read);
}

test "a clipped prompt still compacts when a tall neighbouring glyph misses the repair" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var small: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &small, small.len);
    var quads: [48]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    const tall = [_]Quad{.{ .x = 500, .y = -12, .w = 8, .h = 32, .color = 0xffffffff }};
    const rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &tall },
        .{ .slot = 1, .content = 1, .version = 1, .y = 10, .height = 10, .quads = &quads },
        .{ .slot = 2, .content = 0, .version = 1, .y = 20, .height = 10, .quads = &tall },
    };
    _ = try geometry.update(&device, &rows, 0, .{ .width = 510, .height = 30 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 10, .bottom = 18, .left = 60, .right = 310 });
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(1, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[6]), segment.address);
    try std.testing.expectEqual(25, segment.count);
    try std.testing.expectEqual(25, batches[0].count);
}

test "repeated clipped rows pack both visible spans, skipping blank placements and the in-flight gap" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 64);
    var quads: [64]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{
        .x = @intCast((i % 32) * 10),
        .y = if (i < 32) 0 else 6,
        .w = 8,
        .h = 4,
        .color = 0xffffffff,
    };
    var rows: [4]Row = undefined;
    for (&rows, 0..) |*row, i| row.* = .{ .slot = @intCast(i), .content = 0, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = &quads };
    rows[1].content = 1;
    rows[1].quads = &.{};
    const extent = vk.Extent2D{ .width = 320, .height = 40 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 40, .left = 40, .right = 200 });
    var segments: [12]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(6, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(96, batches[0].count);
    for (segments[0..6], [_]i32{ 0, 0, 20, 20, 30, 30 }, 0..) |segment, y, i| {
        try std.testing.expectEqual(y, segment.y);
        try std.testing.expectEqual(16, segment.count);
        try std.testing.expectEqual(@intFromPtr(&mapped[4 + 32 * (i % 2)]), segment.address);
    }
    device.submitted = 1;
    quads[25].color = 0xff00ff00;
    for (&rows) |*row| row.version += 1;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(quads[25].color, mapped[25].color);

    // Clip away the first copy's upper span and the last copy's lower
    // one. They must not reuse the complete middle placement's crop.
    repair.bands[0].top = 6;
    repair.bands[0].bottom = 34;
    _ = try geometry.batch(&device, &rows, &repair, &table, &batches);
    try std.testing.expectEqual(64, batches[0].count);
    try std.testing.expectEqual(@intFromPtr(&mapped[36]), segments[0].address);
    try std.testing.expectEqual(30, segments[7].y);
    try std.testing.expectEqual(@intFromPtr(&mapped[12]), segments[7].address);
}

test "dense scrolling rows share a wider stride without extra instances or cross-row reads" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var quads: [125]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    var rows: [5]Row = undefined;
    for (&rows, 0..) |*row, i| row.* = .{ .slot = @intCast(i), .content = 0, .version = 1, .y = @intCast(20 * i), .height = 10, .quads = &quads };
    _ = try geometry.update(&device, &rows, 0, .{ .width = 1300, .height = 100 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 50, .right = 58 });
    repair.add(.{ .top = 20, .bottom = 88, .left = 0, .right = 1248 });
    var segments: [5]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(5, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[5]), segments[0].address);
    const draw = batches[1];
    try std.testing.expectEqual(3 * 128 + quads.len, draw.count);
    const shift: u5 = @intCast(draw.first_vertex >> 2);
    for (0..draw.count) |i| {
        const instance = draw.first_instance + @as(u32, @intCast(i));
        const segment = segments[instance >> shift];
        const lane = instance & ((@as(u32, 1) << shift) - 1);
        try std.testing.expectEqual(rows[1 + i / 128].y, segment.y);
        try std.testing.expectEqual(i % 128 < quads.len, lane < segment.count);
        if (lane < segment.count) try std.testing.expectEqual(@intFromPtr(&mapped[i % 128]), segment.address + lane * @sizeOf(Quad));
    }
}

test "resizing and moving a rebuilt row can append behind an in-flight prefix" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [2 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const quads = [_]Quad{
        .{ .x = 0, .y = 0, .w = 8, .h = 8, .color = 0xffffffff },
        .{ .x = 20, .y = 0, .w = 8, .h = 8, .color = 0xff00ffff },
    };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = quads[0..1] };
    const initial = try geometry.update(&device, &.{row}, 0, .{ .width = 20, .height = 10 }, .full);
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    _ = try geometry.batch(&device, &.{row}, &initial, &table, &batches);
    device.submitted = 1;
    row.y = 10;
    row.version += 1;
    row.quads = &quads;
    const extent = vk.Extent2D{ .width = 30, .height = 20 };
    const resized = try geometry.update(&device, &.{row}, 0, extent, .full);
    try std.testing.expectEqualSlices(Damage.Band, &.{.full(extent)}, resized.items());
    try std.testing.expectEqual(segment.address, geometry.contents.items[0].block.address());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..2]));
    row.y = 0;
    row.version += 1;
    const moved = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 0, .bottom = 18, .left = 0, .right = 28 }}, moved.items());
    try std.testing.expectEqual(1, geometry.contents.items[0].last_read);
}

test "a retired full redraw does not force copy-on-write through successive clipped frames" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 160, .height = 10 };
    const clear = try geometry.update(&device, &.{row}, 0, extent, .full);
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    _ = try geometry.batch(&device, &.{row}, &clear, &table, &batches);
    device.submitted = 1;
    var narrow: Damage = .{};
    narrow.add(.{ .top = 0, .bottom = 8, .left = 30, .right = 38 });
    _ = try geometry.batch(&device, &.{row}, &narrow, &table, &batches);
    device.submitted = 2;
    device.completed = 1;
    row.version += 1;
    quads[10].color = 0xffff0000;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(quads[10].color, mapped[10].color);
    row.version += 1;
    quads[3].color = 0xff00ff00;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[3].color);
    try std.testing.expectEqual(quads[3].color, mapped[19].color);
}

test "narrow edits keep overlapping backgrounds and skip unrelated glyphs on an in-flight row" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 64);
    var segments: [5]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    const extent = vk.Extent2D{ .width = 400, .height = 40 };
    var quads: [40]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    quads[0] = .{ .x = -4, .y = 0, .w = 404, .h = 10, .color = 0xff000000 };
    quads[14].tex.kind = .mask;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 12, .height = 10, .quads = &quads };
    const initial = try geometry.update(&device, &.{row}, 0, extent, .full);
    _ = try geometry.batch(&device, &.{row}, &initial, &table, &batches);
    device.submitted = 1;
    row.version += 1;
    quads[14].color = 0xffff0000;
    const edit = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 140, .right = 148, .top = 12, .bottom = 22 }}, edit.items());
    table.bytes = std.mem.sliceAsBytes(segments[0..2]);
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &edit, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[64]), segments[0].address);
    try std.testing.expectEqual(1, segments[0].count);
    try std.testing.expectEqual(@intFromPtr(&mapped[64 + 14]), segments[1].address);
    try std.testing.expectEqual(1, segments[1].count);
    try std.testing.expectEqual(Batch{ .first_instance = 0, .count = 2, .first_vertex = 0 }, batches[0]);
    try std.testing.expectEqual(0xffffffff, mapped[14].color);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[64..][0..quads.len]));
    device.submitted = 2;
    device.completed = 1;
    row.version += 1;
    const same = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0, same.len);
    try std.testing.expectEqual(2, geometry.contents.items[0].last_read);
    // A new atlas occupant can use the same coordinates as the previous glyph.
    row.version += 1;
    const changed = try geometry.update(&device, &.{row}, 0, extent, .atlas_changed);
    // New texels require repainting, not a new block. It must remain pinned
    // if another edit happens before the repaint is submitted.
    try std.testing.expectEqual(2, geometry.contents.items[0].last_read);
    try std.testing.expectEqual(@intFromPtr(&mapped[64]), geometry.contents.items[0].block.address());
    // Invalidate the entire affected row, not the untouched surface above and below.
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 0, .right = 400, .top = 12, .bottom = 22 }}, changed.items());
}

test "edits on both sides of a clipped GPU read avoid copying, but a second placement stays protected" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    var rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads },
        .{ .slot = 1, .content = 0, .version = 1, .y = 20, .height = 10, .quads = &quads },
    };
    const extent = vk.Extent2D{ .width = 160, .height = 30 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 90, .right = 98 });
    repair.add(.{ .top = 20, .bottom = 28, .left = 40, .right = 48 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &rows, &repair, &table, &batches));
    device.submitted = 1;
    for (&rows) |*row| row.version += 1;
    quads[0].color = 0xff00ff00;
    quads[15].color = 0xffff0000;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(quads[0].color, mapped[0].color);
    try std.testing.expectEqual(quads[15].color, mapped[15].color);
    for (&rows) |*row| row.version += 1;
    quads[9].color = 0xff0000ff;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[9].color);
    try std.testing.expectEqual(quads[9].color, mapped[16 + 9].color);
}

test "a shared edit clips each placement independently and skips the gap beside a leading fill" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = -2, .w = 8, .h = 8, .tex = .{ .kind = .mask }, .color = 0xffffffff };
    quads[0] = .{ .x = 0, .y = -2, .w = 160, .h = 8, .color = 0xff000000 };
    var rows: [3]Row = undefined;
    for (&rows, [_]i32{ -4, 12, 28 }, 0..) |*row, y, i| row.* = .{ .slot = @intCast(i), .content = 0, .version = 1, .y = y, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 160, .height = 30 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    quads[7].color = 0xff00ff00;
    for (&rows) |*row| row.version += 1;
    const damage = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 0, .bottom = 2, .left = 70, .right = 78 },
        .{ .top = 10, .bottom = 18, .left = 70, .right = 78 },
        .{ .top = 26, .bottom = 30, .left = 70, .right = 78 },
    }, damage.items());
    var segments: [6]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(6, try geometry.batch(&device, &rows, &damage, &table, &batches));
    for (rows, 0..) |row, i| {
        try std.testing.expectEqual(2, batches[i].count);
        try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[2 * i].address);
        try std.testing.expectEqual(@intFromPtr(&mapped[7]), segments[2 * i + 1].address);
        try std.testing.expectEqual(row.y, segments[2 * i + 1].y);
    }
    device.submitted = 1;
    quads[3].color = 0xff0000ff;
    for (&rows) |*row| row.version += 1;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(quads[3].color, mapped[3].color);
    quads[7].color = 0xffff0000;
    for (&rows) |*row| row.version += 1;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(0xff00ff00, mapped[7].color);
    try std.testing.expectEqual(quads[7].color, mapped[16 + 7].color);
}

test "a fill and a word across a lane boundary leave the gap free in each clipped copy" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    quads[0].w = 160;
    var rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads },
        .{ .slot = 1, .content = 0, .version = 1, .y = 10, .height = 10, .quads = &quads },
    };
    const extent = vk.Extent2D{ .width = 160, .height = 20 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 20, .left = 70, .right = 88 });
    var segments: [4]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(Batch{ .first_vertex = 4, .first_instance = 0, .count = 8 }, batches[0]);
    for (segments, 0..) |segment, i| {
        try std.testing.expectEqual(rows[i / 2].y, segment.y);
        try std.testing.expectEqual(@intFromPtr(&mapped[7 * (i % 2)]), segment.address);
        try std.testing.expectEqual(1 + i % 2, segment.count);
    }
    device.submitted = 1;
    for (&rows) |*row| row.version += 1;
    quads[5].color ^= 1;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(quads[5].color, mapped[5].color);
    for (&rows) |*row| row.version += 1;
    quads[8].color ^= 1;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[8].color);
    try std.testing.expectEqual(quads[8].color, mapped[16 + 8].color);
}

test "a clipped column inside the first segment leaves distinct rows editable between fill and glyph" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var streams: [2][16]Quad = undefined;
    var rows: [2]Row = undefined;
    for (&rows, &streams, 0..) |*row, *stream, i| {
        const id: u32 = @intCast(i);
        for (stream, 0..) |*q, j| q.* = .{ .x = @intCast(10 * j), .y = 0, .w = 8, .h = 10, .color = 0xffffffff - id };
        stream[0].w = 160;
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(10 * i), .height = 10, .quads = stream };
    }
    const extent: vk.Extent2D = .{ .width = 160, .height = 20 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 20, .left = 60, .right = 68 });
    var segments: [4]Segment = undefined;
    var table: Device.Buffer = .{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(4, batches[0].count);
    for (segments, [_]usize{ 0, 6, 16, 22 }) |segment, i| {
        try std.testing.expectEqual(@intFromPtr(&mapped[i]), segment.address);
        try std.testing.expectEqual(1, segment.count);
    }
    device.submitted = 1;
    for (&rows, &streams) |*row, *stream| {
        row.version += 1;
        stream[3].color ^= 1;
    }
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    for (streams, 0..) |stream, i| try std.testing.expectEqual(stream[3].color, mapped[16 * i + 3].color);

    // A gap inside the restarted word must not consume a third segment.
    rows[1].version += 1;
    streams[1][4].x = 60;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[20]), segments[3].address);
    try std.testing.expectEqual(3, segments[3].count);
}

test "off-center gaps after overlapping fills remain editable across distinct clipped rows" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var rows: [2]Row = undefined;
    var streams: [2][16]Quad = undefined;
    for (&rows, &streams, 0..) |*row, *stream, i| {
        const id: u32 = @intCast(i);
        for (stream, 0..) |*q, j| q.* = .{ .x = @intCast(j * 10), .y = 0, .w = if (j < 4) 96 else 8, .h = 10, .color = 0x80112233 + id };
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = stream };
    }
    const extent: vk.Extent2D = .{ .width = 160, .height = 20 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 20, .left = 50, .right = 68 });
    var segments: [4]Segment = undefined;
    var table: Device.Buffer = .{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    for (segments, [_]usize{ 0, 5, 16, 21 }, [_]u32{ 4, 2, 4, 2 }) |segment, offset, count| {
        try std.testing.expectEqual(@intFromPtr(&mapped[offset]), segment.address);
        try std.testing.expectEqual(count, segment.count);
    }
    device.submitted = 1;
    for (&rows, &streams) |*row, *stream| {
        row.version += 1;
        stream[4].color ^= 1;
    }
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    for (streams, 0..) |stream, i| try std.testing.expectEqual(stream[4].color, mapped[16 * i + 4].color);
}

test "a clipped word across distinct decorated rows preserves the editable gaps and a later overhang" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var streams: [2][16]Quad = undefined;
    var rows: [2]Row = undefined;
    for (&rows, &streams, 0..) |*row, *quads, i| {
        const id: u32 = @intCast(i);
        for (quads, 0..) |*q, j| q.* = .{ .x = @intCast(10 * j), .y = 0, .w = 8, .h = 10, .color = 0xffffffff - id };
        quads[0].w = 160;
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = quads };
    }
    const extent = vk.Extent2D{ .width = 160, .height = 20 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 20, .left = 70, .right = 88 });
    var segments: [4]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(8, batches[0].count);
    for (segments, [_]usize{ 0, 7, 16, 23 }, [_]u32{ 1, 2, 1, 2 }) |segment, offset, count| {
        try std.testing.expectEqual(@intFromPtr(&mapped[offset]), segment.address);
        try std.testing.expectEqual(count, segment.count);
    }
    device.submitted = 1;
    for (&rows, &streams) |*row, *quads| {
        row.version += 1;
        quads[5].color ^= 1;
    }
    streams[1][15].x = 71;
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(streams[0][5].color, mapped[5].color);
    try std.testing.expectEqual(streams[1][5].color, mapped[21].color);
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[24]), segments[3].address);
    try std.testing.expectEqual(8, segments[3].count);
}

test "a moved prompt can rewrite the gap between two decorations and a clipped word" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    quads[1].w = 150;
    quads[2].w = 120;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 160, .height = 30 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 10, .left = 80, .right = 98 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    try std.testing.expectEqual(4, batches[0].count);
    for (segments, [_]usize{ 1, 8 }) |segment, i| {
        try std.testing.expectEqual(@intFromPtr(&mapped[i]), segment.address);
        try std.testing.expectEqual(2, segment.count);
    }
    device.submitted = 1;
    row.y = 20;
    row.version += 1;
    for ([_]usize{ 0, 5, 14 }) |i| quads[i].color ^= 1;
    const moved = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .left = 0, .right = 160, .top = 0, .bottom = 10 },
        .{ .left = 0, .right = 160, .top = 20, .bottom = 30 },
    }, moved.items());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..16]));
    // A pure truncation through the word writes nothing, but its tail
    // still belongs to the earlier draw when the next version appends.
    row.version += 1;
    row.quads = quads[0..9];
    _ = try geometry.update(&device, &.{row}, 0, extent, .atlas_changed);
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), geometry.contents.items[0].block.address());
    row.version += 1;
    row.quads = &quads;
    quads[9].color ^= 1;
    _ = try geometry.update(&device, &.{row}, 0, extent, .atlas_changed);
    try std.testing.expectEqual(0xffffffff, mapped[9].color);
    try std.testing.expectEqual(quads[9].color, mapped[16 + 9].color);
}

test "a clipped background and glyph leave the middle editable but pin both reads" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*quad, i| quad.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    quads[0].w = 160;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 160, .height = 10 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 130, .right = 138 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    device.submitted = 1;
    row.version += 1;
    quads[6].color = 0xffff0000;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(quads[6].color, mapped[6].color);
    row.version += 1;
    quads[13].color = 0xff00ff00;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[13].color);
    try std.testing.expectEqual(quads[13].color, mapped[16 + 13].color);
}

test "an edit before an in-flight read may truncate through it but not rewrite its tail" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*quad, i| quad.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 160, .height = 10 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 8, .left = 40, .right = 118 });
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    device.submitted = 1;
    row.version += 1;
    row.quads = quads[0..9];
    quads[1].color = 0xffff0000;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(quads[1].color, mapped[1].color);
    row.version += 1;
    row.quads = &quads;
    quads[11].color = 0xff00ff00;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[11].color);
    try std.testing.expectEqual(quads[11].color, mapped[16 + 11].color);
}

test "in-flight append retains the prefix until a truncation separates the next overwrite" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 64);
    var quads: [35]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = quads[0..33] };
    const extent = vk.Extent2D{ .width = 340, .height = 20 };
    var segments: [5]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    const first = try geometry.update(&device, &.{row}, 0, extent, .full);
    _ = try geometry.batch(&device, &.{row}, &first, &table, &batches);
    device.submitted = 1;
    row.version += 1;
    row.quads = quads[0..34];
    const appended = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 0, .bottom = 10, .left = 330, .right = 338 }}, appended.items());
    try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &appended, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[33]), segments[0].address);
    device.submitted = 2;
    device.completed = 1;

    // This suffix is off screen, so no new batch will refresh last_read.
    row.version += 1;
    row.quads = &quads;
    const invisible = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0, invisible.len);
    row.version += 1;
    row.quads = quads[0..33];
    const removed = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 0, .bottom = 10, .left = 330, .right = 340 }}, removed.items());
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), geometry.contents.items[0].block.address());
    row.version += 1;
    quads[33].color = 0xff0000ff;
    row.quads = quads[0..34];
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[33].color);
    try std.testing.expectEqual(quads[33].color, mapped[64 + 33].color);
}

test "three edited fields retain two in-flight islands without copying the entire row" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [256]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 128);
    var quads: [128]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    quads[40].y = -3;
    quads[94].h = 14;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 4, .height = 12, .quads = &quads };
    const extent = vk.Extent2D{ .width = 1280, .height = 20 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 20, .left = 400, .right = 408 });
    repair.add(.{ .top = 0, .bottom = 20, .left = 940, .right = 948 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    device.submitted = 1;
    row.version += 1;
    for ([_]usize{ 0, 65, 127 }) |i| quads[i].color ^= 1;
    const fields = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(3, fields.len);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..128]));
    try std.testing.expectEqual(Damage.Band{ .left = 0, .right = 1278, .top = 1, .bottom = 18 }, geometry.slots.items[0].bounds);
    row.version += 1;
    quads[94].color ^= 1;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[94].color);
    try std.testing.expectEqual(quads[94].color, mapped[128 + 94].color);
}

test "short protected gaps outrank wider idle fields when a busy row changes at both ends" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [256]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 128);
    var quads: [128]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads };
    const extent = vk.Extent2D{ .width = 1280, .height = 10 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 10, .left = 10, .right = 18 });
    repair.add(.{ .top = 0, .bottom = 10, .left = 1260, .right = 1268 });
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    device.submitted = 1;
    row.version += 1;
    for ([_]usize{ 0, 2, 64, 125, 127 }) |i| quads[i].color ^= 1;
    const fields = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(5, fields.len);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..128]));
    row.version += 1;
    quads[126].color ^= 1;
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0xffffffff, mapped[126].color);
    try std.testing.expectEqual(quads[126].color, mapped[128 + 126].color);
}

test "unaligned ink reductions preserve signed overhangs and full unsigned lengths in every lane" {
    var bytes: [@sizeOf(Quad) * 33 + 1]u8 align(16) = undefined;
    const quads = std.mem.bytesAsSlice(Quad, bytes[1..]);
    for (0..quads.len) |i| {
        @memset(quads, .{ .x = 0, .y = 0, .w = 10, .h = 10, .color = 0xffffffff });
        quads[i] = .{ .x = -32768, .y = 32767, .w = 1, .h = 65535, .color = 0 };
        quads[(i + 5) % quads.len] = .{ .x = 32767, .y = -32767, .w = 65534, .h = 3, .color = 0 };
        try std.testing.expectEqual(Ink{ .left = -32768, .top = -32767, .right = 98301, .bottom = 98302 }, Ink.measure(quads));
    }
}

test "sparse edits preserve middle overhangs and trim the final group on offset mappings" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [129]Quad = undefined;
    const slab = try mappedSlab(&geometry, mapped[0..128], 128);
    // Aligning the device address can shift the CPU mapping by a byte.
    slab.buffer.bytes = std.mem.sliceAsBytes(&mapped)[1..][0 .. 128 * @sizeOf(Quad)];
    var quads: [112]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    quads[60].y = -5;
    quads[111].y = 9;
    const extent = vk.Extent2D{ .width = 1200, .height = 40 };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 10, .height = 10, .quads = &quads };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    quads[0].color = 0xff000000;
    quads[99].x += 1;
    row.quads = quads[0..111];
    _ = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    const bytes = std.mem.sliceAsBytes(row.quads);
    try std.testing.expectEqualSlices(u8, bytes, slab.buffer.bytes[0..bytes.len]);
    try std.testing.expectEqual(Damage.Band{ .top = 5, .bottom = 20, .left = 0, .right = 1108 }, geometry.slots.items[0].bounds);
    var repair: Damage = .{};
    repair.add(.{ .top = 5, .bottom = 6, .left = 600, .right = 608 });
    var storage: [@sizeOf(Segment) + 1]u8 align(8) = undefined;
    var table = Device.Buffer{ .bytes = storage[1..] };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    const segment: *align(1) const Segment = @ptrCast(table.bytes.ptr);
    try std.testing.expectEqual(slab.buffer.address + 60 * @sizeOf(Quad), segment.address);
    try std.testing.expectEqual(1, segment.count);
}

test "edits around every SIMD boundary preserve a clean island on misaligned mappings" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [129]Quad = undefined;
    const slab = try mappedSlab(&geometry, mapped[0..128], 128);
    slab.buffer.bytes = std.mem.sliceAsBytes(&mapped)[3..][0 .. 128 * @sizeOf(Quad)];
    var quads: [96]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(8 * i), .y = 0, .w = 8, .h = 12, .color = 0xffffffff };
    const extent = vk.Extent2D{ .width = 768, .height = 16 };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = &quads };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    for (0..segment_width) |lane| {
        row.version += 1;
        const first = 16 + lane;
        const end = 32 + 2 * lane;
        const last = 72 + lane;
        for (quads[first..end]) |*q| q.color ^= 1;
        quads[last].h = if (quads[last].h == 12) 11 else 12;
        const repair = try geometry.update(&device, &.{row}, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{
            .{ .left = @intCast(first * 8), .right = @intCast(end * 8), .top = 0, .bottom = 12 },
            .{ .left = @intCast(last * 8), .right = @intCast(last * 8 + 8), .top = 11, .bottom = 12 },
        }, repair.items());
        const bytes = std.mem.sliceAsBytes(&quads);
        try std.testing.expectEqualSlices(u8, bytes, slab.buffer.bytes[0..bytes.len]);
    }
}

test "short, narrow and dense repairs address the same packed table without padding between bands" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [2 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    var dense: [16]Quad = undefined;
    _ = try mappedSlab(&geometry, &dense, dense.len);
    var quads: [11]Quad = undefined;
    for (&quads, 0..) |*quad, i| quad.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    const rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 20, .quads = quads[0..3] },
        .{ .slot = 1, .content = 1, .version = 1, .y = 20, .height = 20, .quads = quads[0..1] },
        .{ .slot = 2, .content = 2, .version = 1, .y = 40, .height = 20, .quads = &quads },
    };
    _ = try geometry.update(&device, &rows, 0, .{ .width = 120, .height = 60 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 0, .bottom = 28, .left = 0, .right = 30 });
    repair.add(.{ .top = 40, .bottom = 48, .left = 0, .right = 120 });
    var segments: [3]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(3, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(Batch{ .first_instance = 0, .first_vertex = 8, .count = 5 }, batches[0]);
    // Decode the dense draw as the shader does, including its old segment
    // boundary. Every vertex must fetch the original quad in painter order.
    const draw = batches[1];
    const shift: u5 = @intCast(draw.first_vertex >> 2);
    try std.testing.expectEqual(quads.len, draw.count);
    for (0..draw.count) |i| {
        const instance = draw.first_instance + @as(u32, @intCast(i));
        const entry_index = instance >> shift;
        const lane = instance & ((@as(u32, 1) << shift) - 1);
        const segment = segments[entry_index];
        try std.testing.expect(lane < segment.count);
        try std.testing.expectEqual(@intFromPtr(&dense[i]), segment.address + lane * @sizeOf(Quad));
    }
    // A clipped column through all three rows should now select one lane.
    repair = .{};
    repair.add(.{ .top = 0, .bottom = 48, .left = 0, .right = 8 });
    try std.testing.expectEqual(3, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(Batch{ .first_instance = 0, .first_vertex = 0, .count = 3 }, batches[0]);
    for (segments[0..3], rows) |segment, row| try std.testing.expectEqual(row.y, segment.y);
}

test "scattered edits share a row but clip unrelated ink on both axes" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [16]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    const extent = vk.Extent2D{ .width = 400, .height = 20 };
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = if (i < 8) 1 else 301, .y = 0, .w = 8, .h = 11, .color = 0xffffffff };
    quads[0].y = 11;
    quads[0].h = 2;
    quads[15].y = 11;
    quads[15].h = 2;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = -1, .height = 18, .quads = &quads };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    quads[0].color = 0xff0000ff;
    quads[15].color = 0xff00ff00;
    const edit = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 10, .bottom = 12, .left = 1, .right = 9 },
        .{ .top = 10, .bottom = 12, .left = 301, .right = 309 },
    }, edit.items());
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &edit, &table, &batches));
    try std.testing.expectEqual(Batch{ .first_instance = 0, .count = 1 }, batches[0]);
    try std.testing.expectEqual(Batch{ .first_instance = segment_width, .count = 1 }, batches[1]);
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[0].address);
    try std.testing.expectEqual(@intFromPtr(&mapped[15]), segments[1].address);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(&mapped));
}

test "simultaneous replacements of tightly packed fields leave their blank gutter clean" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    var quads = [_]Quad{
        .{ .x = 8, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 18, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 800, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
    };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 820, .height = 16 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var missed: Damage = .{};
    for (0..3) |_| {
        row.version += 1;
        for (&quads) |*q| q.color ^= 0xff;
        const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
        missed.include(&damage);
    }
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 0, .bottom = 12, .left = 8, .right = 26 },
        .{ .top = 0, .bottom = 12, .left = 800, .right = 808 },
    }, missed.items());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..quads.len]));
}

test "inserting and deleting sparse fields before a retained label skips the blank gutter" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const fields = [_]Quad{
        .{ .x = -2, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 8, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 800, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 900, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
    };
    const label = fields[3..];
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = -1, .height = 16, .quads = label };
    const extent = vk.Extent2D{ .width = 920, .height = 16 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    for ([_][]const Quad{ &fields, label }) |quads| {
        row.version += 1;
        row.quads = quads;
        const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{
            .{ .top = 0, .bottom = 11, .left = 0, .right = 16 },
            .{ .top = 0, .bottom = 11, .left = 800, .right = 808 },
        }, damage.items());
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(quads), std.mem.sliceAsBytes(mapped[0..quads.len]));
    }
}

test "retinting sparse fields keeps both gutters inside the same ink group clear" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 64);
    var quads: [41]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 4 + i / 11 * 240), .y = 0, .w = 4, .h = 12, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 900, .height = 16 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    for (&quads) |*q| q.color ^= 1;
    const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .left = 0, .right = 44, .top = 0, .bottom = 12 },
        .{ .left = 284, .right = 328, .top = 0, .bottom = 12 },
        .{ .left = 568, .right = 612, .top = 0, .bottom = 12 },
        .{ .left = 852, .right = 884, .top = 0, .bottom = 12 },
    }, damage.items());
}

test "retinting two dense columns leaves the gutter clean and preserves clipped reads after copy-on-write" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 64);
    var quads: [64]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i % 32 * 2 + i / 32 * 800), .y = 0, .w = 2, .h = 8, .color = 0xffffffff };
    quads[50].y = -3;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 3, .height = 12, .quads = &quads };
    const extent = vk.Extent2D{ .width = 864, .height = 12 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    var repair: Damage = .{};
    repair.add(.{ .left = 0, .right = 864, .top = 0, .bottom = 3 });
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    for (0..2) |i| {
        for (&quads) |*q| q.color ^= 1;
        row.version += 1;
        const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{
            .{ .left = 800, .right = 864, .top = 0, .bottom = 11 },
            .{ .left = 0, .right = 64, .top = 3, .bottom = 11 },
        }, damage.items());
        try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
        try std.testing.expectEqual(@intFromPtr(&mapped[i * 64 + 50]), segment.address);
        try std.testing.expectEqual(quads[50].color, mapped[i * 64 + 50].color);
        device.submitted += 1;
    }
}

test "a dense retint preserves the gutter before a moving label and its new overhang" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [256]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 128);
    var quads: [97]Quad = undefined;
    for (quads[0..96], 0..) |*q, i| q.* = .{ .x = @intCast(i * 2), .y = 2, .w = 2, .h = 8, .color = 0xffffffff };
    quads[44].y = -4;
    quads[96] = .{ .x = 800, .y = 2, .w = 8, .h = 8, .tex = .{ .kind = .mask }, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 4, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 820, .height = 32 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    for (quads[0..96], 0..) |*q, i| q.color ^= @intCast(i + 1);
    quads[96].y = 4;
    quads[96].h = 16;
    const repair = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .left = 0, .right = 192, .top = 0, .bottom = 14 },
        .{ .left = 800, .right = 808, .top = 6, .bottom = 24 },
    }, repair.items());
    var overhang: Damage = .{};
    overhang.add(.{ .left = 0, .right = 820, .top = 20, .bottom = 24 });
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &overhang, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[96]), segment.address);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..quads.len]));
}

test "a short retint stops at a growing rule inside a SIMD group" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [16]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var quads: [12]Quad = undefined;
    for (quads[0..10], 0..) |*q, i| q.* = .{ .x = @intCast(i * 2), .y = @intCast(i % 3), .w = 2, .h = 8, .color = 0xff000000 };
    quads[10] = .{ .x = 36, .y = 0, .w = 360, .h = 10, .color = 0xff123456 };
    quads[11] = .{ .x = 480, .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 12, .quads = &quads };
    const extent = vk.Extent2D{ .width = 500, .height = 12 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    for (quads[0..10], 1..) |*q, i| q.color += @intCast(i);
    quads[10].w += 10;
    row.version += 1;
    const repair = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .left = 0, .right = 20, .top = 0, .bottom = 10 },
        .{ .left = 396, .right = 406, .top = 0, .bottom = 10 },
    }, repair.items());
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{row}, &repair, &table, &batches));
    try std.testing.expectEqual(10, batches[0].count);
    try std.testing.expectEqual(@intFromPtr(&mapped[10]), segments[1].address);
    try std.testing.expectEqual(quads[10], mapped[10]);
}

test "a changing glyph before a growing rule does not dirty the full rule" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    var quads = [_]Quad{
        .{ .x = 10, .y = 1, .w = 8, .h = 10, .tex = .{ .kind = .mask }, .color = 0xffffffff },
        .{ .x = 20, .y = 12, .w = 780, .h = 2, .color = 0xffffffff },
    };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 820, .height = 16 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    quads[0].tex.u += 8;
    quads[1].w += 10;
    const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 1, .bottom = 11, .left = 10, .right = 18 },
        .{ .top = 12, .bottom = 14, .left = 800, .right = 810 },
    }, damage.items());
}

test "dragging a selection repairs only its visible edges and any independently changed text" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    var quads = [_]Quad{
        .{ .x = -4, .y = 0, .w = 190, .h = 16, .color = 0x80808080 },
        .{ .x = 50, .y = 2, .w = 8, .h = 12, .color = 0xffffffff, .tex = .{ .kind = .mask } },
    };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 4, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 192, .height = 24 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    quads[0].x = 8;
    quads[1].color = 0xff000000;
    const drag = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 4, .bottom = 20, .left = 0, .right = 8 },
        .{ .top = 4, .bottom = 20, .left = 186, .right = 192 },
        .{ .top = 6, .bottom = 18, .left = 50, .right = 58 },
    }, drag.items());
    row.version += 1;
    quads[0].w = 170;
    const shrink = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 4, .bottom = 20, .left = 178, .right = 192 }}, shrink.items());
    try std.testing.expectEqual(quads[0].w, mapped[0].w);
    row.version += 1;
    quads[0].color = 0xff000000;
    const tint = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 4, .bottom = 20, .left = 8, .right = 178 }}, tint.items());
}

test "fractional block bars repair the exposed strip and redraw only the growing edge" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var quads = [_]Quad{
        .{ .x = -2, .y = 4, .w = 202, .h = 12, .color = 0x80808080 },
        .{ .x = 220, .y = 0, .w = 200, .h = 14, .color = 0xffffffff },
    };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = -3, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 400, .height = 20 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    quads[0].y = 2;
    quads[0].h = 14;
    quads[1].h = 12;
    const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 0, .bottom = 1, .left = 0, .right = 200 },
        .{ .top = 9, .bottom = 11, .left = 220, .right = 400 },
    }, damage.items());
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(1, try geometry.batch(&device, &.{row}, &damage, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segment.address);
    try std.testing.expectEqual(1, batches[0].count);
    try std.testing.expectEqual(0, batches[1].count);
}

test "a translucent fill changing both axes retains the overlap across clipped old and new edges" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const extent = vk.Extent2D{ .width = 200, .height = 32 };
    const a = [_]Quad{.{ .x = -2, .y = 0, .w = 192, .h = 30, .color = 0x80808080 }};
    const b = [_]Quad{.{ .x = 6, .y = 4, .w = 196, .h = 32, .color = 0x80808080 }};
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = -2, .height = 32, .quads = &a };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    for ([_][]const Quad{ &b, &a }) |quads| {
        row.version += 1;
        row.quads = quads;
        const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{
            .{ .top = 0, .bottom = 2, .left = 0, .right = 190 },
            .{ .top = 2, .bottom = 28, .left = 0, .right = 6 },
            .{ .top = 2, .bottom = 28, .left = 190, .right = 200 },
            .{ .top = 28, .bottom = 32, .left = 6, .right = 200 },
        }, damage.items());
        try std.testing.expectEqual(quads[0], mapped[0]);
    }
}

test "scattered repairs track changed groups and a truncated overhang" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [256]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    const extent = vk.Extent2D{ .width = 2600, .height = 60 };
    var quads: [250]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    quads[249].y = 19;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 10, .height = 10, .quads = &quads };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    row.version += 1;
    row.quads = quads[0..249];
    const removed = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 2490, .right = 2498, .top = 29, .bottom = 39 }}, removed.items());
    try std.testing.expectEqual(20, geometry.slots.items[0].bounds.bottom);
    row.version += 1;
    for (0..Damage.limit) |i| quads[i * 32 + 3].y = -7;
    const edit = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(Damage.limit, edit.len);
    var segments: [Damage.limit]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(Damage.limit, try geometry.batch(&device, &.{row}, &edit, &table, &batches));
    for (segments, batches, 0..) |segment, draw, i| {
        try std.testing.expectEqual(@intFromPtr(&mapped[i * 32 + 3]), segment.address);
        try std.testing.expectEqual(1, draw.count);
    }
}

test "inserting and removing a background before text only repaints the recolored cells" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    var normal: [50]Quad = undefined;
    for (&normal, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 2, .w = 8, .h = 12, .tex = .{ .kind = .mask }, .color = 0xffffffff };
    var selected: [normal.len + 1]Quad = undefined;
    selected[0] = .{ .x = 410, .y = 0, .w = 10, .h = 16, .color = 0xffffffff };
    @memcpy(selected[1..], &normal);
    selected[42].color = 0xff000000;
    selected[17].color = 0xff00ff00;
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = &normal };
    const extent = vk.Extent2D{ .width = 500, .height = 16 };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    for ([_][]const Quad{ &selected, &normal }) |quads| {
        row.version += 1;
        row.quads = quads;
        const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{
            .{ .left = 410, .right = 420, .top = 0, .bottom = 16 },
            .{ .left = 160, .right = 168, .top = 2, .bottom = 14 },
        }, damage.items());
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(quads), std.mem.sliceAsBytes(mapped[0..quads.len]));
    }
}

test "typing under a block cursor repairs just the two cells even with a shifted label" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, mapped.len);
    const extent = vk.Extent2D{ .width = 420, .height = 20 };
    var quads: [30]Quad = undefined;
    quads[0] = .{ .x = 270, .y = 0, .w = 10, .h = 16, .color = 0xffffffff };
    for (quads[1..28], 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 2, .w = 8, .h = 12, .color = 0xffffffff, .tex = .{ .kind = .mask } };
    quads[28] = .{ .x = 400, .y = 2, .w = 8, .h = 12, .color = 0xffffffff, .tex = .{ .kind = .mask } };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = quads[0..29] };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    quads[0].x += 10;
    quads[29] = quads[28];
    quads[28].x = 270;
    row.quads = &quads;
    row.version += 1;
    const typed = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 270, .right = 290, .top = 0, .bottom = 16 }}, typed.items());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(row.quads), std.mem.sliceAsBytes(mapped[0..30]));
    quads[0].x -= 10;
    quads[28] = quads[29];
    row.quads = quads[0..29];
    row.version += 1;
    const deleted = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, typed.items(), deleted.items());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(row.quads), std.mem.sliceAsBytes(mapped[0..29]));
}

test "deleting a quad moves the retained suffix but damages only old ink" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [16]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 16);
    const extent = vk.Extent2D{ .width = 200, .height = 20 };
    var quads: [16]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(10 * i), .y = 0, .w = 10, .h = 12, .color = 0xffffffff };
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 12, .quads = &quads };
    _ = try geometry.update(&device, &.{row}, 0, extent, .full);
    @memmove(quads[8..15], quads[9..16]);
    row.quads = quads[0..15];
    row.version += 1;
    const edit = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 80, .right = 90, .top = 0, .bottom = 12 }}, edit.items());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(row.quads), std.mem.sliceAsBytes(mapped[0..15]));
    var table: Device.Buffer = .{};
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(0, try geometry.batch(&device, &.{row}, &edit, &table, &batches));
    try std.testing.expectEqual(0, batches[0].count);
    try std.testing.expectEqual(0, geometry.contents.items[0].last_read);
}

test "a repeated label across a blank row keeps its clipped edit and retires only the old mapping" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [128]Quad = undefined;
    const slab = try mappedSlab(&geometry, &mapped, 64);
    var quads: [43]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 8, .tex = .{ .kind = .mask }, .color = 0xffffffff };
    quads[36].y = -2;
    var rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 12, .quads = &quads },
        .{ .slot = 1, .content = 1, .version = 1, .y = 12, .height = 12, .quads = &.{} },
        .{ .slot = 2, .content = 0, .version = 1, .y = 24, .height = 12, .quads = &quads },
    };
    const extent = vk.Extent2D{ .width = 430, .height = 36 };
    const full = try geometry.update(&device, &rows, 0, extent, .full);
    var segments: [12]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    _ = try geometry.batch(&device, &rows, &full, &table, &batches);
    device.submitted = 1;
    quads[36].tex.u = 8;
    rows[0].version += 1;
    rows[2].version += 1;
    const repair = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .left = 360, .right = 368, .top = 0, .bottom = 6 },
        .{ .left = 360, .right = 368, .top = 22, .bottom = 30 },
    }, repair.items());
    try std.testing.expectEqual(2, try geometry.batch(&device, &rows, &repair, &table, &batches));
    for (segments[0..2]) |segment| try std.testing.expectEqual(@intFromPtr(&mapped[64 + 36]), segment.address);
    try std.testing.expectEqual(0, mapped[36].tex.u);
    try std.testing.expectEqual(8, mapped[64 + 36].tex.u);
    device.submitted = 2;
    device.completed = 1;
    geometry.collectIdle(&device);
    try std.testing.expectEqual(0b01, slab.free);
}

test "one shared upload survives the last partial read and retires only once" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [4 * segment_width]Quad = undefined;
    const slab = try mappedSlab(&geometry, &mapped, segment_width);
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    const extent = vk.Extent2D{ .width = 80, .height = 60 };
    var quads = [_]Quad{.{ .x = 1, .y = 0, .w = 4, .h = 8, .color = 0xffffffff }};
    var rows = [_]Row{
        .{ .slot = 0, .content = 0, .version = 1, .y = 5, .height = 8, .quads = &quads },
        .{ .slot = 1, .content = 0, .version = 1, .y = 35, .height = 8, .quads = &quads },
    };
    const first = try geometry.update(&device, &rows, 0, extent, .full);
    try std.testing.expectEqual(2, try geometry.batch(&device, &rows, &first, &table, &batches));
    try std.testing.expectEqual(0b1110, slab.free);
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[0].address);
    try std.testing.expectEqual(segments[0].address, segments[1].address);
    try std.testing.expectEqual(5, segments[0].y);
    try std.testing.expectEqual(35, segments[1].y);
    device.submitted = 1;

    // A stale swapchain image needs only the second placement. Completing
    // the original draw must not make the shared bytes writable yet.
    const stable = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(0, stable.len);
    var partial: Damage = .{};
    partial.add(.{ .top = 35, .bottom = 43, .left = 0, .right = 80 });
    try std.testing.expectEqual(1, try geometry.batch(&device, &rows, &partial, &table, &batches));
    try std.testing.expectEqual(35, segments[0].y);
    device.submitted = 2;
    device.completed = 1;

    quads[0].x = 17;
    for (&rows) |*row| row.version += 1;
    const changed = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 5, .bottom = 13, .left = 1, .right = 5 },
        .{ .top = 5, .bottom = 13, .left = 17, .right = 21 },
        .{ .top = 35, .bottom = 43, .left = 1, .right = 5 },
        .{ .top = 35, .bottom = 43, .left = 17, .right = 21 },
    }, changed.items());
    try std.testing.expectEqual(2, try geometry.batch(&device, &rows, &changed, &table, &batches));
    try std.testing.expectEqual(0, batches[0].count);
    try std.testing.expectEqual(0, batches[2].count);
    try std.testing.expectEqual(segment_width, batches[3].first_instance);
    try std.testing.expectEqual(1, mapped[0].x);
    try std.testing.expectEqual(17, mapped[segment_width].x);
    try std.testing.expectEqual(@intFromPtr(&mapped[segment_width]), segments[0].address);
    try std.testing.expectEqual(segments[0].address, segments[1].address);
    try std.testing.expectEqual(0b1100, slab.free);
    try std.testing.expect(geometry.retired == slab);
    try std.testing.expectEqual(0b0001, slab.pending);
    device.submitted = 3;
    device.completed = 2;
    _ = try geometry.update(&device, &.{}, 0, extent, .incremental);
    try std.testing.expectEqual(0b1101, slab.free);
    try std.testing.expect(geometry.retired == slab);
    try std.testing.expectEqual(0b0010, slab.pending);
    device.completed = 3;
    _ = try geometry.update(&device, &.{}, 0, extent, .incremental);
    try std.testing.expectEqual(slab.mask, slab.free);
}

test "rotating grid rows repairs changed cells at their destinations in both scroll directions" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [4 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    var quads: [4][3]Quad = undefined;
    var rows: [4]Row = undefined;
    const ids = [_]u32{ 3, 0, 2, 1 };
    for (&quads, &rows, ids, 0..) |*stream, *row, id, i| {
        for (stream, 0..) |*q, col| q.* = .{ .x = @intCast(100 * col), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
        stream[1].color -= id;
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(10 * i), .height = 10, .quads = stream };
    }
    const extent = vk.Extent2D{ .width = 220, .height = 40 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    const original = rows;
    for ([_]usize{ 1, 0, 3, 0 }) |offset| {
        for (&rows, 0..) |*row, i| {
            row.* = original[(i + offset) % rows.len];
            row.y = @intCast(10 * i);
        }
        const repair = try geometry.update(&device, &rows, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 100, .right = 108, .top = 0, .bottom = 40 }}, repair.items());
        var segments: [rows.len]Segment = undefined;
        var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
        var batches: [Damage.limit]Batch = undefined;
        try std.testing.expectEqual(rows.len, try geometry.batch(&device, &rows, &repair, &table, &batches));
        try std.testing.expectEqual(rows.len, batches[0].count);
        for (segments, 0..) |segment, i| {
            try std.testing.expectEqual(@intFromPtr(&mapped[((i + offset) % rows.len) * segment_width + 1]), segment.address);
            try std.testing.expectEqual(rows[i].y, segment.y);
        }
        device.completed = device.submitted;
        device.submitted += 1;
    }
}

test "scrolling with a new slot or a removed row still compares the surviving positions" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [4 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    var quads: [4][3]Quad = undefined;
    var rows: [4]Row = undefined;
    for (&rows, &quads, [_]u32{ 9, 4, 8, 1 }, 0..) |*row, *stream, id, i| {
        for (stream, 0..) |*q, col| q.* = .{ .x = @intCast(100 * col), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
        stream[1].color -= id;
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = stream };
    }
    const extent = vk.Extent2D{ .width = 220, .height = 40 };
    var shorter = rows[1..].*;
    for (&shorter) |*row| row.y -= 10;
    _ = try geometry.update(&device, &shorter, 0, extent, .full);
    const expected = [_]Damage.Band{
        .{ .left = 100, .right = 108, .top = 0, .bottom = 30 },
        .{ .left = 0, .right = 208, .top = 30, .bottom = 40 },
    };
    const inserted = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &expected, inserted.items());
    const removed = try geometry.update(&device, &shorter, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &expected, removed.items());
    try std.testing.expectEqual(0, (try geometry.update(&device, &shorter, 0, extent, .incremental)).len);
}

test "a new top line does not break sparse reverse scrolling through two changing columns" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [4 * 32]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 32);
    var quads: [4][32]Quad = undefined;
    var rows: [4]Row = undefined;
    for (&rows, &quads, 0..) |*row, *stream, i| {
        const id: u32 = @intCast(i);
        for (stream, 0..) |*q, j| q.* = .{ .x = @intCast(j * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
        stream[0].color -= id;
        stream[31].color -= id;
        row.* = .{ .slot = id, .content = id, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = stream };
    }
    const extent = vk.Extent2D{ .width = 320, .height = 40 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    const old = rows;
    // A blank line reuses the displaced slot but not its content. The
    // former bottom row is still needed to diff the last destination.
    rows[0] = .{ .slot = 3, .content = 4, .version = 2, .y = 0, .height = 10, .quads = &.{} };
    for (rows[1..], old[0..3]) |*row, before| {
        row.* = before;
        row.y += 10;
    }
    const damage = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 0, .bottom = 10, .left = 0, .right = 318 },
        .{ .top = 10, .bottom = 40, .left = 0, .right = 8 },
        .{ .top = 10, .bottom = 40, .left = 310, .right = 318 },
    }, damage.items());
}

test "scrolling across a digit boundary keeps a shared trailing field clean" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [64]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, 32);
    var quads: [21]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 10, .color = 0xffffffff };
    var rows = [_]Row{
        .{ .slot = 1, .content = 1, .version = 1, .y = 0, .height = 10, .quads = quads[1..] },
        .{ .slot = 0, .content = 0, .version = 1, .y = 10, .height = 10, .quads = &quads },
    };
    const extent = vk.Extent2D{ .width = 210, .height = 20 };
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    for (0..2) |i| {
        std.mem.swap(Row, &rows[0], &rows[1]);
        rows[0].y = 0;
        rows[1].y = 10;
        const repair = try geometry.update(&device, &rows, 0, extent, .incremental);
        try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 0, .right = 8, .top = 0, .bottom = 20 }}, repair.items());
        var segment: Segment = undefined;
        var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
        var batches: [Damage.limit]Batch = undefined;
        try std.testing.expectEqual(1, try geometry.batch(&device, &rows, &repair, &table, &batches));
        try std.testing.expectEqual(@intFromPtr(&mapped[32]), segment.address);
        try std.testing.expectEqual(rows[i].y, segment.y);
    }
}

test "same-version edits and moves distinguish placement slots from content indices" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [6 * segment_width]Quad = undefined;
    const slab = try mappedSlab(&geometry, &mapped, segment_width);
    var segments: [4]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    const extent = vk.Extent2D{ .width = 80, .height = 80 };
    const a = [_]Quad{.{ .x = 1, .y = 0, .w = 4, .h = 8, .color = 0xff0000ff }};
    const b = [_]Quad{.{ .x = 1, .y = 0, .w = 4, .h = 8, .color = 0xff00ff00 }};
    const c = [_]Quad{.{ .x = 1, .y = 0, .w = 4, .h = 8, .color = 0xffff0000 }};
    var rows = [_]Row{
        .{ .slot = 0, .content = 2, .version = 1, .y = 0, .height = 8, .quads = &a },
        .{ .slot = 1, .content = 0, .version = 1, .y = 20, .height = 8, .quads = &b },
        .{ .slot = 2, .content = 0, .version = 1, .y = 40, .height = 8, .quads = &b },
        .{ .slot = 3, .content = 1, .version = 1, .y = 60, .height = 8, .quads = &c },
    };
    const first = try geometry.update(&device, &rows, 0, extent, .full);
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &first, &table, &batches));
    try std.testing.expectEqual(a[0].color, mapped[0].color);
    try std.testing.expectEqual(b[0].color, mapped[segment_width].color);
    try std.testing.expectEqual(c[0].color, mapped[2 * segment_width].color);
    const survivor = segments[2].address;
    const replacement = segments[3].address;
    device.submitted = 1;

    // Only one occurrence changes color; neither bounds nor version change.
    rows[1].content = 1;
    rows[1].quads = &c;
    const edit = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 20, .bottom = 28, .left = 1, .right = 5 }}, edit.items());
    try std.testing.expectEqual(1, try geometry.batch(&device, &rows, &edit, &table, &batches));
    try std.testing.expectEqual(replacement, segments[0].address);
    device.submitted = 2;

    // The last old placement of B disappears while a new slot takes it.
    rows[2].slot = 4;
    rows[2].y = 45;
    const moved = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 40, .bottom = 53, .left = 1, .right = 5 }}, moved.items());
    try std.testing.expectEqual(1, try geometry.batch(&device, &rows, &moved, &table, &batches));
    try std.testing.expectEqual(survivor, segments[0].address);
    try std.testing.expectEqual(45, segments[0].y);
    try std.testing.expectEqual(0b111000, slab.free);
    try std.testing.expect(geometry.retired == null);
}

test "splitting and rejoining a shared row repaints only the changed glyph" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [2 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const extent = vk.Extent2D{ .width = 200, .height = 40 };
    const normal = [_]Quad{
        .{ .x = 5, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 95, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
        .{ .x = 185, .y = 0, .w = 8, .h = 12, .color = 0xffffffff },
    };
    var highlighted = normal;
    highlighted[1].color = 0xff0000ff;
    const original = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 16, .quads = &normal };
    const copy = Row{ .slot = 1, .content = 0, .version = 1, .y = 20, .height = 16, .quads = &normal };
    const selected = Row{ .slot = 1, .content = 1, .version = 2, .y = 20, .height = 16, .quads = &highlighted };
    _ = try geometry.update(&device, &.{ original, copy }, 0, extent, .full);
    const split = try geometry.update(&device, &.{ original, selected }, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 95, .right = 103, .top = 20, .bottom = 32 }}, split.items());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&normal), std.mem.sliceAsBytes(mapped[0..normal.len]));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&highlighted), std.mem.sliceAsBytes(mapped[segment_width..][0..normal.len]));
    const merged = try geometry.update(&device, &.{ original, copy }, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, split.items(), merged.items());
    const recycled = try geometry.update(&device, &.{ original, selected }, 0, extent, .atlas_changed);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .left = 5, .right = 193, .top = 20, .bottom = 32 }}, recycled.items());
}

test "a draw cannot replace an earlier occurrence of the same content index" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [2 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const rows = [_]Row{
        .{ .slot = 0, .content = 2, .version = 5, .y = 0, .height = 8, .quads = &.{.{ .x = 1, .y = 0, .w = 4, .h = 8, .color = 0xffffffff }} },
        .{ .slot = 1, .content = 2, .version = 6, .y = 8, .height = 8, .quads = &.{.{ .x = 9, .y = 0, .w = 4, .h = 8, .color = 0xffffffff }} },
    };
    const extent = vk.Extent2D{ .width = 80, .height = 40 };
    try std.testing.expectError(error.ConflictingRowContent, geometry.update(&device, &rows, 0, extent, .full));
    try std.testing.expectEqual(1, mapped[0].x);
    const repair = try geometry.update(&device, rows[0..1], 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.full(extent)}, repair.items());
    try std.testing.expectEqual(0, (try geometry.update(&device, rows[0..1], 0, extent, .incremental)).len);
}

test "clearing a large scene sheds the recycled frame's oversized mapped table" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    const bytes = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var table = Device.Buffer{ .bytes = bytes };
    var batches: [Damage.limit]Batch = undefined;
    const clear = try geometry.update(&device, &.{}, 0, .{ .width = 80, .height = 40 }, .full);
    try std.testing.expectEqual(0, try geometry.batch(&device, &.{}, &clear, &table, &batches));
    try std.testing.expectEqual(0, batches[0].count);
    try std.testing.expectEqual(0, table.bytes.len);

    // An upload for a clipped glyph can take the other frame slot without
    // any visible repair. Its old, oversized table is equally disposable.
    var mapped: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const glyph = [_]Quad{.{ .x = 4, .y = 0, .w = 8, .h = 8, .tex = .{ .kind = .mask }, .color = 0xffffffff }};
    const rows = [_]Row{.{ .slot = 0, .content = 0, .version = 1, .y = 48, .height = 10, .quads = &glyph }};
    const unchanged = try geometry.update(&device, &rows, 0, geometry.extent, .incremental);
    try std.testing.expectEqual(0, unchanged.len);
    table.bytes = bytes;
    try std.testing.expectEqual(0, try geometry.batch(&device, &rows, &unchanged, &table, &batches));
    try std.testing.expectEqual(0, table.bytes.len);
}

test "a resize can reassign a growing stream and fit a shorter row in the same warm mapping" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [3 * 64]Quad = undefined;
    const slab = try mappedSlab(&geometry, &mapped, 64);
    var quads: [36]Quad = undefined;
    for (&quads, 0..) |*q, i| q.* = .{ .x = @intCast(i * 10), .y = 0, .w = 8, .h = 8, .color = 0xffffffff };
    const initial = Row{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 10, .quads = quads[0..35] };
    const full = try geometry.update(&device, &.{initial}, 0, .{ .width = 350, .height = 10 }, .full);
    var segment: Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.asBytes(&segment) };
    var batches: [Damage.limit]Batch = undefined;
    _ = try geometry.batch(&device, &.{initial}, &full, &table, &batches);
    device.submitted = 1;
    const resized = [_]Row{
        .{ .slot = 1, .content = 0, .version = 2, .y = 0, .height = 10, .quads = &quads },
        .{ .slot = 2, .content = 1, .version = 2, .y = 10, .height = 10, .quads = quads[0..20] },
    };
    const extent = vk.Extent2D{ .width = 360, .height = 20 };
    _ = try geometry.update(&device, &resized, 0, extent, .full);
    try std.testing.expectEqual(segment.address, geometry.contents.items[0].block.address());
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&quads), std.mem.sliceAsBytes(mapped[0..36]));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(quads[0..20]), std.mem.sliceAsBytes(mapped[64..84]));
    try std.testing.expectEqual(0b100, slab.free);
    _ = try geometry.update(&device, &.{}, 0, extent, .incremental);
    try std.testing.expectEqual(0b110, slab.free);
    device.completed = 1;
    geometry.collectIdle(&device);
    try std.testing.expectEqual(slab.mask, slab.free);
}

test "a resize keeps the previous submission's row alive until the timeline advances" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    // Two mapped blocks and a segment table suffice without a Vulkan queue.
    var mapped: [2 * segment_width]Quad = undefined;
    const slab = try mappedSlab(&geometry, &mapped, segment_width);
    const extent = vk.Extent2D{ .width = 100, .height = 80 };
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    var quads = [_]Quad{.{ .x = 1, .y = 0, .w = 10, .h = 20, .color = 0xff00ffff }};
    var row = Row{ .slot = 0, .content = 0, .version = 1, .y = 10, .height = 20, .quads = &quads };
    const first = try geometry.update(&device, &.{row}, 0, .{ .width = 100, .height = 100 }, .full);
    _ = try geometry.batch(&device, &.{row}, &first, &table, &batches);
    try std.testing.expectEqual(1, batches[0].count);
    device.submitted = 1;
    _ = try geometry.update(&device, &.{}, 0, extent, .full);
    quads[0].x = 17;
    row.version += 1;
    const damage = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 10, .bottom = 30, .left = 17, .right = 27 }}, damage.items());
    try std.testing.expectEqual(1, mapped[0].x);
    try std.testing.expectEqual(17, mapped[segment_width].x);
    device.completed = 1;
    const unchanged = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqual(0, unchanged.len);
    try std.testing.expectEqual(1, slab.free);
    row.quads = &.{};
    row.version += 1;
    const cleared = try geometry.update(&device, &.{row}, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, damage.items(), cleared.items());
    const empty = try geometry.update(&device, &.{}, 0, extent, .incremental);
    try std.testing.expectEqual(0, empty.len);
}

test "a large one-off row releases its idle class only after its final GPU read" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    const width = 2 * warm_slab_size / @sizeOf(Quad);
    const mapped = try std.testing.allocator.alloc(Quad, width);
    defer std.testing.allocator.free(mapped);
    _ = try mappedSlab(&geometry, mapped, width);
    const quads = try std.testing.allocator.alloc(Quad, width);
    defer std.testing.allocator.free(quads);
    @memset(quads, .{ .x = 0, .y = 0, .w = 10, .h = 12, .color = 0xff0000ff });
    const rows = [_]Row{.{ .slot = 0, .content = 0, .version = 1, .y = 0, .height = 12, .quads = quads }};
    const extent = vk.Extent2D{ .width = 100, .height = 40 };
    const draw = try geometry.update(&device, &rows, 0, extent, .full);
    var segments: [width / segment_width]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    _ = try geometry.batch(&device, &rows, &draw, &table, &batches);
    device.submitted = 1;
    _ = try geometry.update(&device, &.{}, 0, extent, .incremental);
    const class = std.math.log2_int(usize, width);
    geometry.collectIdle(&device);
    try std.testing.expect(geometry.slabs[class] != null);
    device.completed = 1;
    geometry.collectIdle(&device);
    try std.testing.expect(geometry.slabs[class] == null);
    try std.testing.expect(geometry.retired == null);
}

test "copy-on-write reuses a completed slab before trimming it" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var a: [segment_width]Quad = undefined;
    var b: [segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &b, segment_width);
    _ = try mappedSlab(&geometry, &a, segment_width);
    const extent = vk.Extent2D{ .width = 80, .height = 40 };
    var segments: [1]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    var quads = [_]Quad{.{ .x = 0, .y = 0, .w = 4, .h = 10, .color = 0xffffffff }};
    for (0..3) |i| {
        quads[0].x = @intCast(10 * i);
        const row = Row{ .slot = 0, .content = 0, .version = i, .y = 5, .height = 10, .quads = &quads };
        const damage = try geometry.update(&device, &.{row}, 0, extent, if (i == 0) .full else .incremental);
        if (i == 2) try std.testing.expectEqualSlices(Damage.Band, &.{
            .{ .top = 5, .bottom = 15, .left = 10, .right = 14 },
            .{ .top = 5, .bottom = 15, .left = 20, .right = 24 },
        }, damage.items());
        _ = try geometry.batch(&device, &.{row}, &damage, &table, &batches);
        device.completed = device.submitted;
        device.submitted += 1;
    }
    try std.testing.expectEqual(20, a[0].x);
    try std.testing.expectEqual(10, b[0].x);
}

test "moving a slot across retained ink keeps narrow edits and still repairs an overlapping reversal" {
    var device: Device = undefined;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [3 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const extent = vk.Extent2D{ .width = 100, .height = 100 };
    var quads = [_]Quad{
        .{ .x = 10, .y = 0, .w = 8, .h = 8, .color = 0xff0000ff },
        .{ .x = 80, .y = 0, .w = 8, .h = 8, .color = 0xff00ff00 },
    };
    const below = Row{ .slot = 0, .content = 0, .version = 1, .y = 40, .height = 8, .quads = &.{.{ .x = 10, .y = 0, .w = 8, .h = 8, .color = 0xffffffff }} };
    var above = Row{ .slot = 1, .content = 1, .version = 1, .y = 40, .height = 8, .quads = &quads };
    var moving = Row{ .slot = 2, .content = 0, .version = 1, .y = 80, .height = 8, .quads = below.quads };
    _ = try geometry.update(&device, &.{ below, above, moving }, 0, extent, .full);
    moving.y = 0;
    above.version += 1;
    quads[1].color = 0xffff0000;
    const moved = try geometry.update(&device, &.{ moving, below, above }, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 0, .bottom = 8, .left = 10, .right = 18 },
        .{ .top = 40, .bottom = 48, .left = 80, .right = 88 },
        .{ .top = 80, .bottom = 88, .left = 10, .right = 18 },
    }, moved.items());
    above.version += 1;
    quads[1].color = 0xff00ff00;
    const swapped = try geometry.update(&device, &.{ moving, above, below }, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{
        .{ .top = 40, .bottom = 48, .left = 10, .right = 18 },
        .{ .top = 40, .bottom = 48, .left = 80, .right = 88 },
    }, swapped.items());
}

test "retained painter order ignores insertions but repairs swapped overlapping ink" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [3 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const extent = vk.Extent2D{ .width = 80, .height = 90 };
    const first = Row{ .slot = 0, .content = 0, .version = 1, .y = 40, .height = 10, .quads = &.{.{ .x = -2, .y = 0, .w = 8, .h = 10, .color = 0xffffffff }} };
    const second = Row{ .slot = 1, .content = 1, .version = 1, .y = 40, .height = 10, .quads = &.{.{ .x = 5, .y = 0, .w = 10, .h = 10, .color = 0xff000000 }} };
    const inserted = Row{ .slot = 2, .content = second.content, .version = 1, .y = 5, .height = 10, .quads = second.quads };
    _ = try geometry.update(&device, &.{ first, second }, 0, extent, .full);
    const added = try geometry.update(&device, &.{ inserted, first, second }, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 5, .bottom = 15, .left = 5, .right = 15 }}, added.items());
    const swapped = try geometry.update(&device, &.{ inserted, second, first }, 0, extent, .incremental);
    try std.testing.expectEqualSlices(Damage.Band, &.{.{ .top = 40, .bottom = 50, .left = 0, .right = 6 }}, swapped.items());
    var segments: [2]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(2, try geometry.batch(&device, &.{ inserted, second, first }, &swapped, &table, &batches));
    try std.testing.expectEqual(@intFromPtr(&mapped[segment_width]), segments[0].address);
    try std.testing.expectEqual(@intFromPtr(&mapped[0]), segments[1].address);
}

test "partial repairs find overhangs across blank rows and do not assume painter order" {
    var device: Device = undefined;
    device.submitted = 0;
    device.completed = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [3 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const extent = vk.Extent2D{ .width = 80, .height = 90 };
    const quads = [_]Quad{.{ .x = 0, .y = -3, .w = 10, .h = 16, .color = 0xffffffff }};
    var rows = [_]Row{
        .{ .slot = 3, .content = 0, .version = 1, .y = 0, .height = 10, .quads = &quads },
        .{ .slot = 1, .content = 1, .version = 1, .y = 10, .height = 10, .quads = &.{} },
        .{ .slot = 0, .content = 0, .version = 1, .y = 20, .height = 10, .quads = &quads },
        .{ .slot = 2, .content = 0, .version = 1, .y = 30, .height = 10, .quads = &quads },
    };
    var repair: Damage = .{};
    repair.add(.{ .top = 12, .bottom = 18, .left = 0, .right = 10 });
    repair.add(.{ .top = 29, .bottom = 30, .left = 0, .right = 10 });
    var segments: [4]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    _ = try geometry.update(&device, &rows, 0, extent, .full);
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(0, segments[0].y);
    try std.testing.expectEqual(20, segments[1].y);
    try std.testing.expectEqual(20, segments[2].y);
    try std.testing.expectEqual(30, segments[3].y);
    std.mem.swap(Row, &rows[0], &rows[3]);
    _ = try geometry.update(&device, &rows, 0, extent, .incremental);
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    try std.testing.expectEqual(20, segments[0].y);
    try std.testing.expectEqual(0, segments[1].y);
    try std.testing.expectEqual(30, segments[2].y);
    try std.testing.expectEqual(20, segments[3].y);
}

test "inverted overhangs keep narrow row searches bounded and include both touching glyphs" {
    var device: Device = undefined;
    device.completed = 0;
    device.submitted = 0;
    var geometry: Geometry = .{};
    defer geometry.deinit(&device);
    var mapped: [2 * segment_width]Quad = undefined;
    _ = try mappedSlab(&geometry, &mapped, segment_width);
    const normal = [_]Quad{.{ .x = 4, .y = 0, .w = 4, .h = 7, .color = 0xffffffff }};
    const tall = [_]Quad{.{ .x = 4, .y = -13, .w = 4, .h = 35, .color = 0xff0000ff }};
    var rows: [32]Row = undefined;
    for (&rows, 0..) |*row, i| row.* = .{ .slot = @intCast(rows.len - 1 - i), .content = 0, .version = 1, .y = @intCast(i * 10), .height = 10, .quads = &normal };
    rows[14].content = 1;
    rows[14].quads = &tall;
    _ = try geometry.update(&device, &rows, 0, .{ .width = 80, .height = 320 }, .full);
    var repair: Damage = .{};
    repair.add(.{ .top = 130, .bottom = 131, .left = 4, .right = 8 });
    repair.add(.{ .top = 161, .bottom = 162, .left = 4, .right = 8 });
    const near = geometry.bandRows(&rows, repair.bands[0]);
    try std.testing.expectEqual(4, near.segments);
    var segments: [4]Segment = undefined;
    var table = Device.Buffer{ .bytes = std.mem.sliceAsBytes(&segments) };
    var batches: [Damage.limit]Batch = undefined;
    try std.testing.expectEqual(4, try geometry.batch(&device, &rows, &repair, &table, &batches));
    for (segments, [_]i32{ 130, 140, 140, 160 }) |segment, y| try std.testing.expectEqual(y, segment.y);
    try std.testing.expectEqual(Batch{ .first_instance = 2, .first_vertex = 0, .count = 2 }, batches[1]);
}

test "a moved row repairs overhangs and its old and new positions" {
    const quads = [_]Quad{.{ .x = 0, .y = -4, .w = 12, .h = 26, .color = 0xffffffff }};
    const ink = Ink.measure(&quads);
    var row: Row = .{ .slot = 1, .content = 1, .version = 1, .y = 2, .height = 16, .quads = &quads };
    const extent = vk.Extent2D{ .width = 10, .height = 60 };
    try std.testing.expectEqual(Damage.Band{ .top = 0, .bottom = 24, .left = 0, .right = 10 }, ink.bounds(row, extent));
    row.y = 42;
    try std.testing.expectEqual(Damage.Band{ .top = 38, .bottom = 60, .left = 0, .right = 10 }, ink.bounds(row, extent));
}
