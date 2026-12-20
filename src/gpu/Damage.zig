//! Disjoint pixel rectangles in top, then left order. Several may share a row.
//! Track both compositor damage and missed updates on each swapchain image.
const std = @import("std");
const vk = @import("vk");
const Damage = @This();

pub const Band = struct {
    top: u32,
    bottom: u32,
    left: u32,
    right: u32,

    pub const empty: Band = .{ .top = 0, .bottom = 0, .left = 0, .right = 0 };

    pub fn full(extent: vk.Extent2D) Band {
        return .{ .top = 0, .bottom = extent.height, .left = 0, .right = extent.width };
    }

    pub fn rect(self: Band) vk.Rect2D {
        return .{
            .offset = .{ .x = @intCast(self.left), .y = @intCast(self.top) },
            .extent = .{ .width = self.right - self.left, .height = self.bottom - self.top },
        };
    }

    pub fn intersects(a: Band, b: Band) bool {
        return @max(a.top, b.top) < @min(a.bottom, b.bottom) and @max(a.left, b.left) < @min(a.right, b.right);
    }

    pub fn cover(a: Band, b: Band) Band {
        return .{ .top = @min(a.top, b.top), .bottom = @max(a.bottom, b.bottom), .left = @min(a.left, b.left), .right = @max(a.right, b.right) };
    }

    fn contains(self: Band, other: Band) bool {
        return self.top <= other.top and self.bottom >= other.bottom and self.left <= other.left and self.right >= other.right;
    }

    fn area(self: Band) u64 {
        return @as(u64, self.right - self.left) * (self.bottom - self.top);
    }

    inline fn relation(a: Band, b: Band) enum { separate, join, crossing } {
        if (a.top == b.top and a.bottom == b.bottom)
            return if (a.left <= b.right and a.right >= b.left) .join else .separate;
        if (a.left >= b.right or a.right <= b.left) return .separate;
        // Split overlaps only when the cover more than doubles the work.
        if (a.top < b.bottom and a.bottom > b.top)
            return if (a.cover(b).area() / 2 > a.area() +| b.area()) .crossing else .join;
        // Both bearings can change on each line of a scrolling column.
        // Charge for the extra strips on both sides as well as the leading.
        const gap = @max(a.top, b.top) - @min(a.bottom, b.bottom);
        if (gap > @min(a.bottom - a.top, b.bottom - b.top) / 2) return .separate;
        if (a.left == b.left and a.right == b.right) return .join;
        const extra = a.cover(b).area() - a.area() - b.area();
        return if (extra <= @min(a.area(), b.area()) / 2) .join else .separate;
    }
};

pub const limit = 8;
// A single horizontal edit can split every scrolling column. Compare
// all the pieces before choosing which clean gaps to bridge.
bands: [2 * limit + 1]Band = undefined,
len: usize = 0,

pub fn items(self: *const Damage) []const Band {
    return self.bands[0..self.len];
}

pub fn include(self: *Damage, other: *const Damage) void {
    if (self.len == 0) {
        @memcpy(self.bands[0..other.len], other.items());
        self.len = other.len;
        return;
    }
    // Repeated sparse updates often revisit exactly the same columns on
    // a still-pending image. Don't search the whole list for each one.
    var first: usize = 0;
    while (first < @min(self.len, other.len) and std.meta.eql(self.bands[first], other.bands[first])) first += 1;
    const incoming = other.items()[first..];
    if (incoming.len <= 1 or self.len + incoming.len <= limit) {
        for (incoming) |band| self.add(band);
        return;
    }
    // A later strip can cover old fields or join their edges without
    // covering either one. Admit those first: spending an extra scissor
    // on an isolated edit could otherwise bridge a clean gap permanently.
    const Mask = @Int(.unsigned, limit);
    var deferred: Mask = 0;
    next: for (incoming, 0..) |band, i| {
        for (self.items()) |old| {
            if (old.top -| band.bottom > (band.bottom - band.top) / 2) break;
            if (old.contains(band)) continue :next;
            if (old.relation(band) == .join) {
                self.add(band);
                continue :next;
            }
        }
        deferred |= @as(Mask, 1) << @intCast(i);
    }
    while (deferred != 0) : (deferred &= deferred - 1) self.add(incoming[@ctz(deferred)]);
}

fn remove(self: *Damage, index: usize) void {
    self.len -= 1;
    @memmove(self.bands[index..self.len], self.bands[index + 1 .. self.len + 1]);
}

// An edit can end inside a scrolling column or cut off one end of it.
// Keep the part outside the overlap without spending another rectangle.
fn tailOutside(a: Band, b: Band) ?Band {
    var tail = a;
    if (a.left >= b.left and a.right <= b.right) {
        if (a.top < b.top and a.bottom <= b.bottom) {
            tail.bottom = b.top;
        } else if (a.bottom > b.bottom and a.top >= b.top) {
            tail.top = b.bottom;
        } else return null;
    } else if (a.top >= b.top and a.bottom <= b.bottom) {
        if (a.left < b.left and a.right <= b.right) {
            tail.right = b.left;
        } else if (a.right > b.right and a.left >= b.left) {
            tail.left = b.right;
        } else return null;
    } else return null;
    return tail;
}

fn splitCrossing(self: *Damage, index: usize, band: Band) bool {
    // Keep both pieces inside the old rectangle and in top/left order.
    // Neither can overlap peers.
    const head = &self.bands[index];
    var tail = head.*;
    if (head.left >= band.left and head.right <= band.right and head.top < band.top and head.bottom > band.bottom) {
        head.bottom = band.top;
        tail.top = band.bottom;
    } else if (head.top >= band.top and head.bottom <= band.bottom and head.left < band.left and head.right > band.right) {
        head.right = band.left;
        tail.left = band.right;
    } else {
        // A corner overlap (for example a cursor sticking past the end of
        // a status line) leaves an L. Cut at the horizontal edge, then
        // shorten just the piece sharing scanlines with the incoming band.
        const above = head.top < band.top and head.bottom < band.bottom;
        const below = head.top > band.top and head.bottom > band.bottom;
        if (!above and !below) return false;
        const side = if (above) &tail else head;
        if (head.left < band.left and head.right < band.right) {
            side.right = band.left;
        } else if (head.left > band.left and head.right > band.right) {
            side.left = band.right;
        } else return false;
        head.bottom = if (above) band.top else band.bottom;
        tail.top = head.bottom;
        // The upper piece may now start farther right, but no peer on its
        // first scanline could have started inside the original rectangle.
    }
    self.insertSorted(tail, self.len);
    return true;
}

fn insert(self: *Damage, rect: Band, capacity: usize) void {
    var band = rect;
    var i: usize = 0;
    while (i < self.len) {
        const b = self.bands[i];
        // Glyph ink rarely fills the line height. A separate scissor and
        // draw per line costs more than clearing the intervening leading.
        // Limit the extra area to half the smaller rectangle; never
        // bridge whitespace between columns or across a whole blank line.
        if (b.top -| band.bottom > (band.bottom - band.top) / 2) break;
        // Dense edits visit the same earlier rows and unrelated fields
        // many times. A join across leading cannot span more than half
        // the incoming height, even if the previous band is very tall.
        if (b.right < band.left or band.right < b.left or band.top -| b.bottom > (band.bottom - band.top) / 2) {
            i += 1;
            continue;
        }
        if (b.contains(band)) return;
        switch (b.relation(band)) {
            .separate => {
                i += 1;
                continue;
            },
            .crossing => {
                if (self.len + 2 <= capacity and self.splitCrossing(i, band)) {
                    i += 1;
                    continue;
                }
                if (tailOutside(band, b)) |tail| {
                    band = tail;
                    i += 1;
                    continue;
                }
                if (tailOutside(b, band)) |tail| {
                    // Shrinking the old band cannot create intersections,
                    // but its new top can sort after another column.
                    self.remove(i);
                    self.insertSorted(tail, self.len);
                    continue;
                }
            },
            .join => {},
        }
        if (self.len == 1) {
            self.bands[0] = band.cover(b);
            return;
        }
        // An edge join or a bridge across leading can reach another
        // rectangle that already owns the entire edit. Don't inflate
        // both rectangles for a change the image already needs to draw.
        if (i + 1 < self.len and !band.intersects(b)) {
            for (self.bands[i + 1 .. self.len]) |later| {
                if (later.top > band.top) break;
                if (later.contains(band)) return;
            }
        }
        band = band.cover(b);
        self.remove(i);
        // The enlarged cover may now reach an earlier rectangle.
        i = 0;
    }
    self.insertSorted(band, i);
}

fn insertSorted(self: *Damage, band: Band, end: usize) void {
    var i = end;
    while (i != 0) : (i -= 1) {
        const before = self.bands[i - 1];
        if (before.top < band.top or (before.top == band.top and before.left < band.left)) break;
    }
    @memmove(self.bands[i + 1 .. self.len + 1], self.bands[i..self.len]);
    self.bands[i] = band;
    self.len += 1;
}

pub fn add(self: *Damage, rect: Band) void {
    if (rect.top >= rect.bottom or rect.left >= rect.right) return;
    self.insert(rect, self.bands.len);
    while (self.len > limit) self.mergeCheapest();
}

const Merge = struct {
    first: usize,
    second: usize,
    extra: u64,

    // Joining the halves of a split column looks nearly free, but the
    // cover can force an expensive crossing on reinsertion. End clips
    // can still be trimmed in place without consuming another scissor.
    fn crossingCost(pair: Merge, damage: *const Damage, ceiling: u64) u64 {
        const box = damage.bands[pair.first].cover(damage.bands[pair.second]);
        var cost = pair.extra;
        for (damage.items(), 0..) |peer, k| {
            if (peer.top >= box.bottom) break;
            if (k == pair.first or k == pair.second or !box.intersects(peer)) continue;
            const area = box.cover(peer).area();
            const occupied = box.area() +| peer.area();
            if (area <= occupied) continue;
            // An ordinary overlap also forces a join on reinsertion. Only
            // crossings can shed an end without expanding the whole cover.
            if (area / 2 > occupied and (tailOutside(box, peer) != null or tailOutside(peer, box) != null)) continue;
            cost = @max(cost, pair.extra + (area - occupied));
            if (cost >= ceiling) break;
        }
        return cost;
    }
};

// An ordinary insertion overflows by one. Compare the new set of
// candidate right endpoints in parallel, keeping a minimum for each.
// The sorted top edges eliminate one min per pair. Only j > i is valid;
// the masked lanes can therefore wrap when measuring the empty gap.
fn cheapestGap(self: *const Damage) Merge {
    const V = @Vector(limit, u32);
    const Area = @Vector(limit, u64);
    const none: Area = @splat(std.math.maxInt(u64));
    var left: V = undefined;
    var right: V = undefined;
    var bottom: V = undefined;
    var top: V = undefined;
    inline for (0..limit) |i| {
        const b = self.bands[i + 1];
        left[i] = b.left;
        right[i] = b.right;
        bottom[i] = b.bottom;
        top[i] = b.top;
    }
    const areas = @as(Area, right - left) * @as(Area, bottom - top);
    var cost = none;
    var rows: V = @splat(0);
    for (self.bands[0..limit], 0..) |a, i| {
        const width = @max(right, @as(V, @splat(a.right))) - @min(left, @as(V, @splat(a.left)));
        const height = @max(bottom, @as(V, @splat(a.bottom))) - @as(V, @splat(a.top));
        const extra = @as(Area, width) * @as(Area, height) -% areas -% @as(Area, @splat(a.area()));
        const row: V = @splat(@intCast(i));
        const valid = @select(u64, std.simd.iota(u32, limit) >= row, extra, none);
        rows = @select(u32, valid < cost, row, rows);
        cost = @min(cost, valid);
    }
    // Preserve row-major tie breaking, including identical gap areas.
    const least = @reduce(.Min, cost);
    const matches = @select(u32, cost == @as(Area, @splat(least)), rows, @as(V, @splat(limit)));
    const first = @reduce(.Min, matches);
    const mask: @Int(.unsigned, limit) = @bitCast(matches == @as(V, @splat(first)));
    return .{ .first = first, .second = @as(usize, @ctz(mask)) + 1, .extra = least };
}

fn cheapest(self: *const Damage) Merge {
    var best: Merge = .{ .first = undefined, .second = undefined, .extra = std.math.maxInt(u64) };
    for (0..self.len - 1) |i| {
        const a = self.bands[i];
        for (i + 1..self.len) |j| {
            const b = self.bands[j];
            const extra = a.cover(b).area() - a.area() - b.area();
            if (extra >= best.extra) continue;
            var pair: Merge = .{ .first = i, .second = j, .extra = extra };
            pair.extra = pair.crossingCost(self, best.extra);
            if (pair.extra < best.extra) best = pair;
        }
    }
    return best;
}

fn mergeCheapest(self: *Damage) void {
    // Alternating edits on one line can overflow on every other glyph.
    // With equal scanlines the cost is just gap width times a constant;
    // the cheapest pair must be neighbours, and no peer can cross it.
    const first = self.bands[0];
    if (first.top == self.bands[self.len - 1].top) {
        var best: usize = 0;
        var gap: u32 = std.math.maxInt(u32);
        for (self.bands[1..self.len], 0..) |band, i| {
            if (band.bottom != first.bottom) break;
            const width = band.left - self.bands[i].right;
            if (width < gap) {
                gap = width;
                best = i;
            }
        } else {
            self.bands[best].right = self.bands[best + 1].right;
            self.remove(best + 1);
            return;
        }
    }
    // Area is a lower bound. Only the winning pair needs a peer scan
    // unless it really straddles a third band. Most overflows are just
    // several counters changing independently on successive rows.
    const pair = pick: {
        if (self.len == limit + 1) {
            const best = self.cheapestGap();
            if (best.crossingCost(self, std.math.maxInt(u64)) == best.extra) break :pick best;
        }
        break :pick self.cheapest();
    };
    const cover = self.bands[pair.first].cover(self.bands[pair.second]);
    self.remove(pair.second);
    self.remove(pair.first);
    // Reinsertion may cut through another column. Only split if the
    // pieces fit in the final budget, so every merge reduces overflow.
    self.insert(cover, limit);
}

test "reacquired images repair missed frames, retaining clean gaps and old columns" {
    var image: Damage = .{};
    const middle: Band = .{ .top = 30, .bottom = 60, .left = 30, .right = 50 };
    image.add(middle);
    var update: Damage = .{};
    const first: Band = .{ .top = 0, .bottom = 30, .left = 5, .right = 10 };
    const last: Band = .{ .top = 70, .bottom = 90, .left = 20, .right = 60 };
    update.add(last);
    update.add(first);
    image.include(&update);
    try std.testing.expectEqualSlices(Band, &.{ first, middle, last }, image.items());
    image.add(.{ .top = 40, .bottom = 75, .left = 30, .right = 40 });
    const separate: Band = .{ .top = 40, .bottom = 45, .left = 70, .right = 80 };
    image.add(separate);
    try std.testing.expectEqualSlices(Band, &.{ first, .{ .top = 30, .bottom = 90, .left = 20, .right = 60 }, separate }, image.items());
}

test "updates inside pending scroll damage cannot pull a neighboring edit across the viewport" {
    const label: Band = .{ .top = 0, .bottom = 10, .left = 0, .right = 100 };
    const scroll: Band = .{ .top = 12, .bottom = 120, .left = 0, .right = 1200 };
    var image: Damage = .{};
    image.add(label);
    image.add(scroll);
    var missed: Damage = .{};
    missed.add(.{ .top = 12, .bottom = 20, .left = 0, .right = 100 });
    image.include(&missed);
    try std.testing.expectEqualSlices(Band, &.{ label, scroll }, image.items());

    const panel: Band = .{ .top = 0, .bottom = 120, .left = 100, .right = 1200 };
    image = .{};
    image.add(label);
    image.add(panel);
    image.add(.{ .top = 0, .bottom = 10, .left = 100, .right = 110 });
    try std.testing.expectEqualSlices(Band, &.{ label, panel }, image.items());
}

test "an expanding cover revisits earlier columns and fuses aligned edges" {
    var damage: Damage = .{};
    damage.add(.{ .top = 0, .bottom = 5, .left = 0, .right = 4 });
    damage.add(.{ .top = 0, .bottom = 10, .left = 8, .right = 12 });
    damage.add(.{ .top = 7, .bottom = 10, .left = 0, .right = 10 });
    damage.add(.{ .top = 10, .bottom = 20, .left = 0, .right = 12 });
    damage.add(.{ .top = 0, .bottom = 20, .left = 12, .right = 16 });
    try std.testing.expectEqualSlices(Band, &.{.{ .top = 0, .bottom = 20, .left = 0, .right = 16 }}, damage.items());
}

test "scrolling joins aligned ink through leading but keeps blank rows and separate columns clean" {
    var damage: Damage = .{};
    for (0..24) |i| {
        const top: u32 = @intCast((23 - i) * 26);
        damage.add(.{ .top = top, .bottom = top + 22, .left = 10, .right = 420 });
    }
    const other: Band = .{ .top = 3, .bottom = 25, .left = 440, .right = 455 };
    const below: Band = .{ .top = 650, .bottom = 672, .left = 10, .right = 420 };
    damage.add(other);
    damage.add(below);
    try std.testing.expectEqualSlices(Band, &.{ .{ .top = 0, .bottom = 620, .left = 10, .right = 420 }, other, below }, damage.items());
}

test "small ink width changes join scrolling columns without sweeping short labels or empty rows" {
    var damage: Damage = .{};
    for (0..20) |i| {
        const top: u32 = @intCast(i * 20);
        damage.add(.{ .top = top, .bottom = top + 16, .left = 12, .right = 200 - @as(u32, @intCast(i % 4)) });
    }
    const label: Band = .{ .top = 400, .bottom = 416, .left = 12, .right = 25 };
    const after_gap: Band = .{ .top = 440, .bottom = 456, .left = 12, .right = 198 };
    damage.add(label);
    damage.add(after_gap);
    try std.testing.expectEqualSlices(Band, &.{ .{ .top = 0, .bottom = 396, .left = 12, .right = 200 }, label, after_gap }, damage.items());
}

test "variable first and last bearings coalesce without sweeping the gutter or short labels" {
    var damage: Damage = .{};
    for (0..20) |i| {
        const top: u32 = @intCast(i * 20);
        const inset: u32 = @intCast(i % 3);
        damage.add(.{ .top = top, .bottom = top + 16, .left = 10 + inset, .right = 200 - inset });
        damage.add(.{ .top = top, .bottom = top + 16, .left = 206 + inset, .right = 390 - inset });
    }
    const label: Band = .{ .top = 400, .bottom = 416, .left = 15, .right = 50 };
    damage.add(label);
    try std.testing.expectEqualSlices(Band, &.{
        .{ .top = 0, .bottom = 396, .left = 10, .right = 200 },
        .{ .top = 0, .bottom = 396, .left = 206, .right = 390 },
        label,
    }, damage.items());
}

test "a status line intersecting a sparse scroll does not repaint the whole viewport" {
    const line: Band = .{ .top = 0, .bottom = 26, .left = 0, .right = 1200 };
    const column: Band = .{ .top = 20, .bottom = 900, .left = 780, .right = 790 };
    const side: Band = .{ .top = 24, .bottom = 34, .left = 1300, .right = 1310 };
    for ([_]bool{ false, true }) |reverse| {
        var damage: Damage = .{};
        damage.add(side);
        damage.add(if (reverse) line else column);
        var missed: Damage = .{};
        missed.add(if (reverse) column else line);
        damage.include(&missed);
        damage.include(&missed);
        try std.testing.expectEqualSlices(Band, &.{ line, side, .{ .top = 26, .bottom = 900, .left = 780, .right = 790 } }, damage.items());
    }
}

test "a missed horizontal edit through a scrolling column leaves the four corners untouched" {
    const column: Band = .{ .top = 0, .bottom = 900, .left = 780, .right = 790 };
    const line: Band = .{ .top = 360, .bottom = 380, .left = 0, .right = 1200 };
    const neighbor: Band = .{ .top = 370, .bottom = 400, .left = 1300, .right = 1310 };
    for ([_]bool{ false, true }) |reverse| {
        var image: Damage = .{};
        image.add(neighbor);
        image.add(if (reverse) line else column);
        var missed: Damage = .{};
        missed.add(if (reverse) column else line);
        image.include(&missed);
        image.add(column);
        image.add(line);
        var pixels: u64 = 0;
        for (image.items(), 0..) |band, i| {
            pixels += band.area();
            if (i != 0) try std.testing.expect(image.bands[i - 1].top <= band.top);
            for (image.items()[i + 1 ..]) |other| try std.testing.expect(!band.intersects(other));
        }
        try std.testing.expectEqual(column.area() + line.area() - 10 * 20 + neighbor.area(), pixels);
        try std.testing.expectEqualSlices(Band, &.{
            .{ .top = 0, .bottom = 360, .left = 780, .right = 790 },
            line,
            neighbor,
            .{ .top = 380, .bottom = 900, .left = 780, .right = 790 },
        }, image.items());
    }
}

test "status edits ending in or just past a scroll column leave the viewport clean" {
    const column: Band = .{ .top = 10, .bottom = 910, .left = 780, .right = 790 };
    const cases = [_]Band{
        .{ .top = 400, .bottom = 418, .left = 0, .right = 785 },
        .{ .top = 400, .bottom = 418, .left = 785, .right = 1600 },
        .{ .top = 0, .bottom = 18, .left = 0, .right = 785 },
        .{ .top = 0, .bottom = 18, .left = 785, .right = 1600 },
        .{ .top = 902, .bottom = 920, .left = 0, .right = 785 },
        .{ .top = 902, .bottom = 920, .left = 785, .right = 1600 },
    };
    for (cases) |line| {
        for ([_]bool{ false, true }) |reverse| {
            var image: Damage = .{};
            image.add(if (reverse) line else column);
            var missed: Damage = .{};
            missed.add(if (reverse) column else line);
            image.include(&missed);
            const overlap = @min(column.bottom, line.bottom) - @max(column.top, line.top);
            var pixels: u64 = 0;
            for (image.items(), 0..) |band, i| {
                pixels += band.area();
                if (i != 0) try std.testing.expect(image.bands[i - 1].top <= band.top);
                for (image.items()[i + 1 ..]) |other| try std.testing.expect(!band.intersects(other));
                // All emitted pixels must be part of at least one dirty strip.
                try std.testing.expect(std.meta.eql(band.cover(line), line) or std.meta.eql(band.cover(column), column));
            }
            try std.testing.expectEqual(column.area() + line.area() - 5 * overlap, pixels);
        }
    }
}

test "a crossing at the scissor limit bridges small gaps instead of repainting the viewport" {
    const column: Band = .{ .top = 0, .bottom = 900, .left = 780, .right = 790 };
    const line: Band = .{ .top = 360, .bottom = 380, .left = 0, .right = 1200 };
    for ([_]bool{ false, true }) |reverse| {
        var image: Damage = .{};
        image.add(if (reverse) line else column);
        for (0..limit - 1) |i| {
            const x: u32 = @intCast(1300 + i * 2);
            image.add(.{ .top = 50, .bottom = 51, .left = x, .right = x + 1 });
        }
        var missed: Damage = .{};
        missed.add(if (reverse) column else line);
        image.include(&missed);
        try std.testing.expectEqual(limit, image.len);
        var pixels: u64 = 0;
        for (image.items(), 0..) |band, i| {
            pixels += band.area();
            for (image.items()[i + 1 ..]) |other| try std.testing.expect(!band.intersects(other));
        }
        // Only two one-pixel gaps in the small edits need filling.
        try std.testing.expectEqual(column.area() + line.area() - 10 * 20 + (limit - 1) + 2, pixels);
    }
}

test "bridging two fields must also pay for widening the taller cursor between them" {
    var image: Damage = .{};
    const cursor: Band = .{ .top = 0, .bottom = 22, .left = 13, .right = 17 };
    image.add(cursor);
    image.add(.{ .top = 0, .bottom = 10, .left = 0, .right = 10 });
    image.add(.{ .top = 0, .bottom = 10, .left = 20, .right = 30 });
    for (0..limit - 2) |i| {
        const x: u32 = @intCast(200 + i * 22);
        image.add(.{ .top = 0, .bottom = 10, .left = x, .right = x + 10 });
    }
    // A clean twelve-pixel gap is cheaper than the ten-pixel gap that
    // would pull both short fields through the full height of the cursor.
    try std.testing.expectEqual(cursor, image.bands[1]);
    var pixels: u64 = 0;
    for (image.items()) |band| pixels += band.area();
    try std.testing.expectEqual(cursor.area() + limit * 100 + 120, pixels);
}

test "overflow does not rejoin split columns through a missed status line" {
    var damage: Damage = .{};
    for (0..6) |i| {
        const x: u32 = @intCast(100 + i * 30);
        damage.add(.{ .top = 0, .bottom = 900, .left = x, .right = x + 8 });
    }
    const line: Band = .{ .top = 400, .bottom = 420, .left = 0, .right = 1200 };
    damage.add(line);
    var pixels: u64 = 0;
    for (damage.items(), 0..) |band, i| {
        pixels += band.area();
        for (damage.items()[i + 1 ..]) |other| try std.testing.expect(!band.intersects(other));
    }
    // Fit six columns and one full-width line by bridging only the five
    // narrow gutters above it, never the full width of the viewport.
    try std.testing.expectEqual(line.area() + 6 * 8 * 880 + 5 * 22 * 400, pixels);
}

test "late status damage frees stale scissors before a new top edit bridges clean fields" {
    var image: Damage = .{};
    for (0..limit) |i| {
        const x: u32 = @intCast(i * 16);
        image.add(.{ .top = 100, .bottom = 110, .left = x, .right = x + 1 });
    }
    const top: Band = .{ .top = 0, .bottom = 10, .left = 300, .right = 301 };
    const status: Band = .{ .top = 100, .bottom = 110, .left = 96, .right = 113 };
    var next: Damage = .{};
    next.add(top);
    next.add(status);
    image.include(&next);
    try std.testing.expectEqual(limit, image.len);
    try std.testing.expectEqual(top, image.bands[0]);
    for (image.items()[1 .. limit - 1], 0..) |band, i| {
        const x: u32 = @intCast(i * 16);
        try std.testing.expectEqual(Band{ .top = 100, .bottom = 110, .left = x, .right = x + 1 }, band);
    }
    try std.testing.expectEqual(status, image.bands[limit - 1]);
}

test "changed glyph bearings can bridge two stale fields before an isolated top edit" {
    var image: Damage = .{};
    for (0..limit) |i| {
        const x: u32 = @intCast(i * 16);
        image.add(.{ .top = 100, .bottom = 110, .left = x, .right = x + 8 });
    }
    var next: Damage = .{};
    next.add(.{ .top = 0, .bottom = 10, .left = 300, .right = 310 });
    next.add(.{ .top = 102, .bottom = 112, .left = 99, .right = 117 });
    image.include(&next);
    try std.testing.expectEqual(limit, image.len);
    try std.testing.expectEqual(Band{ .top = 100, .bottom = 112, .left = 96, .right = 120 }, image.bands[limit - 1]);
    var pixels: u64 = 0;
    for (image.items()) |band| pixels += band.area();
    try std.testing.expectEqual(100 + 6 * 8 * 10 + 24 * 12, pixels);
}

test "a late edge-to-edge bridge frees a stale scissor without touching other gaps" {
    for ([_]bool{ false, true }) |vertical| {
        var image: Damage = .{};
        for (0..limit) |i| {
            const p: u32 = @intCast(100 + i * 16);
            image.add(if (vertical)
                .{ .top = p, .bottom = p + 2, .left = 10, .right = 20 }
            else
                .{ .top = 10, .bottom = 20, .left = p, .right = p + 2 });
        }
        var next: Damage = .{};
        next.add(.{ .top = 0, .bottom = 1, .left = 500, .right = 501 });
        next.add(if (vertical)
            .{ .top = 198, .bottom = 212, .left = 10, .right = 20 }
        else
            .{ .top = 10, .bottom = 20, .left = 198, .right = 212 });
        image.include(&next);
        try std.testing.expectEqual(limit, image.len);
        var pixels: u64 = 0;
        for (image.items()) |band| pixels += band.area();
        try std.testing.expectEqual(limit * 20 + 1 + 140, pixels);
    }
}

test "dense horizontal edits keep distant gutters across repeated overflows and tied gaps" {
    var damage: Damage = .{};
    for (0..2) |field| {
        for (0..32) |i| {
            const x: u32 = @intCast((1 - field) * 1000 + (31 - i) * 10);
            damage.add(.{ .top = 30, .bottom = 50, .left = x, .right = x + 8 });
        }
    }
    try std.testing.expectEqual(limit, damage.len);
    try std.testing.expectEqual(Band{ .top = 30, .bottom = 50, .left = 0, .right = 318 }, damage.bands[0]);
    try std.testing.expectEqual(Band{ .top = 30, .bottom = 50, .left = 1000, .right = 1258 }, damage.bands[1]);
    for (damage.items()[2..], 0..) |band, i| {
        const x: u32 = @intCast(1260 + i * 10);
        try std.testing.expectEqual(Band{ .top = 30, .bottom = 50, .left = x, .right = x + 8 }, band);
    }
}

test "overflow bridges the smallest clean gap across nonconsecutive rectangles" {
    var damage: Damage = .{};
    for (0..limit - 1) |i| {
        const x: u32 = @intCast((i + 1) * 50);
        damage.add(.{ .top = 1, .bottom = 2, .left = x, .right = x + 1 });
    }
    damage.add(.{ .top = 0, .bottom = 1, .left = 0, .right = 1 });
    damage.add(.{ .top = 2, .bottom = 3, .left = 0, .right = 1 });
    try std.testing.expectEqual(limit, damage.len);
    try std.testing.expectEqual(Band{ .top = 0, .bottom = 3, .left = 0, .right = 1 }, damage.bands[0]);
}

test "overflow preserves row-major ties and wide pixel areas" {
    var damage: Damage = .{};
    // Two equally cheap merges, with the first pair ending later.
    // Distant columns have a cover area well beyond 32 bits.
    const far: u32 = 1 << 26;
    damage.add(.{ .top = 0, .bottom = 1, .left = 0, .right = 1 });
    damage.add(.{ .top = 1, .bottom = 2, .left = far, .right = far + 1 });
    damage.add(.{ .top = 1, .bottom = 2, .left = far + 4, .right = far + 5 });
    damage.add(.{ .top = 4, .bottom = 5, .left = 0, .right = 1 });
    for (0..limit - 3) |i| {
        const pos = far * @as(u32, @intCast(i + 2));
        damage.add(.{ .top = pos, .bottom = pos + 1, .left = pos, .right = pos + 1 });
    }
    try std.testing.expectEqual(limit, damage.len);
    try std.testing.expectEqual(Band{ .top = 0, .bottom = 5, .left = 0, .right = 1 }, damage.bands[0]);
    try std.testing.expectEqual(far + 1, damage.bands[1].right);
}

test "empty and boundary-touching bands do not intersect" {
    const visible: Band = .{ .top = 3, .bottom = 9, .left = 5, .right = 8 };
    try std.testing.expect(!visible.intersects(.{ .top = 7, .bottom = 7, .left = 5, .right = 8 }));
    try std.testing.expect(!visible.intersects(.{ .top = 9, .bottom = 17, .left = 5, .right = 8 }));
    try std.testing.expect(!visible.intersects(.{ .top = 8, .bottom = 11, .left = 8, .right = 10 }));
    try std.testing.expect(visible.intersects(.{ .top = 8, .bottom = 11, .left = 7, .right = 10 }));
}

test "fragmented damage never drops dirty pixels" {
    var damage: Damage = .{};
    for (0..32) |i| {
        const y: u32 = @intCast(((i * 13) % 32) * 5);
        const x: u32 = @intCast(i * 3);
        damage.add(.{ .top = y, .bottom = y + 1, .left = x, .right = x + 2 });
        try std.testing.expect(damage.len <= limit);
        for (damage.items(), 0..) |a, j| {
            for (damage.items()[j + 1 ..]) |b| try std.testing.expect(!a.intersects(b));
        }
    }
    for (0..32) |i| {
        const y = ((i * 13) % 32) * 5;
        for (damage.items()) |band| {
            if (band.top <= y and band.bottom > y and band.left <= i * 3 and band.right >= i * 3 + 2) break;
        } else return error.MissingDamage;
    }
}
