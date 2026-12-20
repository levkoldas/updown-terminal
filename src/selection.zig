const std = @import("std");
const Terminal = @import("terminal.zig");
const Selection = @This();
const alloc = std.heap.c_allocator;
// A source ID follows a page row across scrolling, but a TUI or progress
// display can also replace that row in place between a drag and a copy.
const Point = struct {
    id: u64,
    fingerprint: u64,
    col: u16,
    first: u16,
    limit: u16,
    // Grid indices fit in the point's padding. Only the ID and content
    // checks establish identity; a scroll can move a row between events.
    hint: u16 = 0,

    fn init(line: Terminal.Line, col: u16) Point {
        return .{ .id = line.id, .fingerprint = line.fingerprint, .col = @min(col, line.limit - line.first), .first = line.first, .limit = line.limit };
    }

    fn matches(self: Point, line: *const Terminal.Line) bool {
        // A blank row has a zero hash regardless of clipping. The same
        // ink can also reappear at a different offset on a shared row.
        return self.id == line.id and self.first == line.first and self.limit == line.limit and self.fingerprint == line.fingerprint;
    }

    fn find(self: Point, lines: []const Terminal.Line) ?usize {
        // Projected IDs are unique. Replacement at the hinted row cannot
        // have another matching copy further down the grid.
        if (self.hint < lines.len and lines[self.hint].id == self.id)
            return if (self.matches(&lines[self.hint])) self.hint else null;
        for (lines, 0..) |*line, i| if (self.matches(line)) return i;
        return null;
    }
};

anchor: Point,
focus: Point,
interior: u64 = 0,

pub fn start(line: Terminal.Line, col: u16) Selection {
    const point = Point.init(line, col);
    return .{ .anchor = point, .focus = point };
}

// The drag owner resolves the existing selection before extending it.
// Capture only the rows between the endpoints, never borrowed page pins.
pub fn extend(self: *Selection, lines: []const Terminal.Line, index: usize, col: u16) void {
    if (lines[index].id == self.focus.id) {
        if (index != self.focus.hint) {
            self.anchor.hint = @intCast(index + self.anchor.hint - self.focus.hint);
            self.focus.hint = @intCast(index);
        }
        self.focus.col = @min(col, self.focus.limit - self.focus.first);
        return;
    }
    const anchor = self.anchor.find(lines).?;
    var row = index;
    var column = col;
    // The pointer can cross several rows in one Wayland frame. Landing
    // in a separator still selects all text crossed on the anchor side.
    if (lines[row].role == .divider) {
        if (anchor < row) {
            while (lines[row].role == .divider) row -= 1;
            // A drag starting to the right of a clipped row crosses
            // its end, not its final character.
            column = lines[row].limit - lines[row].first;
        } else {
            while (lines[row].role == .divider) row += 1;
            column = 0;
        }
    }
    // Both endpoints move together on scroll. Toggle only the boundaries
    // crossed by this motion, even when shrinking a long selection.
    const prev = anchor + self.focus.hint - self.anchor.hint;
    self.interior = if (row == anchor or (row < anchor) != (prev < anchor))
        digest(lines, anchor, anchor, row)
    else
        self.interior ^ digest(lines, anchor, prev, row);
    self.anchor.hint = @intCast(anchor);
    self.focus = .init(lines[row], column);
    self.focus.hint = @intCast(row);
}

fn bounds(line: *const Terminal.Line) u64 {
    return (@as(u64, line.first) << 17) | (@as(u64, line.limit) << 1) | @intFromBool(line.wrapped);
}

fn digest(lines: []const Terminal.Line, anchor: usize, from: usize, to: usize) u64 {
    // Each break belongs to its upper row. Seed by its position relative
    // to the anchor so swaps change the digest but scrolling doesn't.
    var hash: u64 = 0;
    const first = @min(from, to);
    for (lines[first..@max(from, to)], first..) |*line, i| {
        const key = [3]u64{ line.id, line.fingerprint, bounds(line) };
        hash ^= std.hash.Wyhash.hash(i -% anchor, std.mem.asBytes(&key));
    }
    return hash;
}

pub const Span = struct { first: u16 = 0, end: u16 = 0 };
const Range = struct {
    top: usize,
    bottom: usize,
    first: u16,
    last: u16,

    pub fn span(self: Range, index: usize, line: Terminal.Line) Span {
        if (index < self.top or index > self.bottom) return .{};
        const width = line.limit - line.first;
        var first = if (index == self.top) @min(width, self.first) else 0;
        var end = if (index == self.bottom) @min(width, self.last +| 1) else width;
        if (first == end) return .{};
        // Expand either half of a wide glyph for both highlighting and
        // copying. The unused cell before a soft-wrapped glyph is neither.
        if (first != 0 or end < width or line.wrapped) {
            const cells = line.pin.cells(.all)[line.first..line.limit];
            if (first != 0 and cells[first - 1].wide == .wide) first -= 1;
            if (end < width and cells[end - 1].wide == .wide) end += 1;
            if (cells[end - 1].wide == .spacer_head) {
                end -= 1;
                // A drag starting on the spacer paints nothing here.
                // Keep the same decoration key as an unselected row.
                if (first == end) return .{};
            }
        }
        return .{ .first = first, .end = end };
    }
};

pub fn resolve(self: Selection, lines: []const Terminal.Line) ?Range {
    const a = self.anchor.find(lines) orelse return null;
    // A changed distance implies an inserted or lost row. Check the only
    // possible focus position; underflow puts it outside the slice too.
    const b = a + self.focus.hint -% self.anchor.hint;
    if (a != b and (b >= lines.len or !self.focus.matches(&lines[b]) or digest(lines, a, a, b) != self.interior)) return null;
    const reverse = a > b or (a == b and self.anchor.col > self.focus.col);
    return .{
        .top = @min(a, b),
        .bottom = @max(a, b),
        .first = if (reverse) self.focus.col else self.anchor.col,
        .last = if (reverse) self.anchor.col else self.focus.col,
    };
}

// A streamed line or a taller pinned edit can move the entire drag.
// Keep both hints current for subsequent paints and pointer motion, but
// only after verifying the intervening rows at their new positions.
pub fn project(self: *Selection, lines: []const Terminal.Line) ?Range {
    const range = self.resolve(lines) orelse return null;
    const backwards = self.anchor.hint > self.focus.hint;
    self.anchor.hint = @intCast(if (backwards) range.bottom else range.top);
    self.focus.hint = @intCast(if (backwards) range.top else range.bottom);
    return range;
}

// Trimming blank rows gives the entire surviving Ghostty page a new
// serial. Only across a locked, primary, height-only contraction are
// absolute row coordinates stable enough to bridge that change. Don't
// retain pins or accept a matching string at a different address.
pub const Contraction = struct {
    row: u32,
    block: u64,
    role: @FieldType(Terminal.Line, "role"),
    count: usize,
    signature: u64,

    fn signatureOf(lines: []const Terminal.Line) u64 {
        var hash: u64 = 0;
        for (lines) |*line| {
            const address = (@as(u64, line.row) << 8) | @backingInt(line.role);
            const key = [4]u64{ address, line.block_id, line.fingerprint, bounds(line) };
            hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&key));
        }
        return hash;
    }

    pub fn save(s: *Selection, t: *Terminal) !?Contraction {
        try t.frameForCopy();
        const range = s.project(t.lines.items) orelse return null;
        const lines = t.lines.items[range.top .. range.bottom + 1];
        return .{
            .row = lines[0].row,
            .block = lines[0].block_id,
            .role = lines[0].role,
            .count = lines.len,
            .signature = signatureOf(lines),
        };
    }

    pub fn restore(self: Contraction, s: Selection, t: *Terminal) !?Selection {
        try t.frameForCopy();
        const lines = t.lines.items;
        for (lines, 0..) |*line, top| {
            if (line.row != self.row or line.role != self.role or line.block_id != self.block) continue;
            if (lines.len - top < self.count or signatureOf(lines[top..][0..self.count]) != self.signature) return null;
            const bottom = top + self.count - 1;
            const reverse = s.anchor.hint > s.focus.hint;
            var renewed = start(lines[if (reverse) bottom else top], s.anchor.col);
            renewed.extend(lines, if (reverse) top else bottom, s.focus.col);
            return renewed;
        }
        return null;
    }
};

pub fn text(self: Selection, t: *Terminal) !?[]u8 {
    const range = self.resolve(t.lines.items) orelse return null;
    var result: Terminal.Copy = .{};
    defer result.deinit();
    var previous: ?*const Terminal.Line = null;
    for (range.top..range.bottom + 1) |i| {
        const line = &t.lines.items[i];
        // Dividers, title strips, and a drag starting beyond a clipped
        // OSC boundary have no selected columns. Real blank rows do.
        const span = range.span(i, line.*);
        if (span.first == span.end) continue;
        if (previous) |prev| {
            if (!prev.wrapped or prev.row + 1 != line.row or prev.block_id != line.block_id or prev.role != line.role) try result.newline();
        }
        previous = line;
        try result.append(t.lines.items[i .. range.bottom + 1], span.first, span.end);
    }
    return try result.bytes.toOwnedSlice(alloc);
}

test "selection follows a scrolling row but not a replacement at that address" {
    var t: Terminal = undefined;
    try t.init(20, 4);
    defer t.deinit();
    try t.write("first\r\nselect\r\nthis\r\nlast");
    try t.frame();
    var s = start(t.lines.items[1], 0);
    s.extend(t.lines.items, 2, 3);
    try t.write("\r\nmore");
    try t.frameForCopy();
    const copied = (try s.text(&t)).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("select\nthis", copied);
    try t.write("\x1b[2;1Helse");
    try t.frameForCopy();
    try std.testing.expect(try s.text(&t) == null);
    try t.frame();
    try std.testing.expect(s.resolve(t.lines.items) == null);
}

test "a new shell edit or RIS cannot inherit a selection from identical grid cells" {
    var t: Terminal = undefined;
    try t.init(20, 6);
    defer t.deinit();
    try t.write("same");
    try t.frame();
    const old = start(t.lines.items[0], 0);
    try t.write("\x1bcsame");
    try t.frameForCopy();
    try std.testing.expect(try old.text(&t) == null);

    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07same";
    try t.write("\r\x1b[K" ++ prompt);
    try t.frame();
    var edit = start(t.lines.items[0], 2);
    edit.extend(t.lines.items, 0, 5);
    try t.write("\r\x1b[K" ++ prompt);
    try t.frameForCopy();
    const unchanged = (try edit.text(&t)).?;
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("same", unchanged);
    try t.write("\r\n\x1b]133;C\x07\x1b[H\x1b[2J\x1b]133;D;0\x07" ++ prompt);
    try t.frameForCopy();
    try std.testing.expect(try edit.text(&t) == null);
    var replacement = start(t.lines.items[0], 2);
    replacement.extend(t.lines.items, 0, 5);
    const copied = (try replacement.text(&t)).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("same", copied);
}

test "a scrolling selection follows its middle rows but not replacement text there" {
    var t: Terminal = undefined;
    try t.init(16, 5);
    defer t.deinit();
    try t.write("first\r\nstart\r\ninside\r\nend\r\nlast");
    try t.frame();
    var s = start(t.lines.items[3], 2);
    s.extend(t.lines.items, 1, 0);
    try t.write("\r\nnext");
    try t.frameForCopy();
    const original = (try s.text(&t)).?;
    defer alloc.free(original);
    try std.testing.expectEqualStrings("start\ninside\nend", original);
    try t.write("\x1b[2;1Hsecret");
    try t.frameForCopy();
    try std.testing.expect(try s.text(&t) == null);
    try t.frame();
    try std.testing.expect(s.resolve(t.lines.items) == null);
}

test "reordering intact rows within a selection invalidates its copy" {
    var t: Terminal = undefined;
    try t.init(16, 5);
    defer t.deinit();
    try t.write("first\r\none\r\ntwo\r\nlast");
    try t.frame();
    const lines = t.lines.items;
    var s = start(lines[3], 3);
    s.extend(lines, 0, 0);
    std.mem.swap(Terminal.Line, &lines[1], &lines[2]);
    try std.testing.expect(try s.text(&t) == null);
}

test "a drag can shrink, cross its anchor, scroll and keep extending" {
    var t: Terminal = undefined;
    try t.init(16, 7);
    defer t.deinit();
    try t.write("zero\r\none\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix");
    try t.frame();
    var s = start(t.lines.items[3], 1);
    s.extend(t.lines.items, 2, 0);
    s.extend(t.lines.items, 1, 0);
    const up = (try s.text(&t)).?;
    defer alloc.free(up);
    try std.testing.expectEqualStrings("one\ntwo\nth", up);
    s.extend(t.lines.items, 2, 1);
    const shorter = (try s.text(&t)).?;
    defer alloc.free(shorter);
    try std.testing.expectEqualStrings("wo\nth", shorter);
    s.extend(t.lines.items, 4, 1);
    s.extend(t.lines.items, 5, 1);
    try t.write("\r\nseven");
    try t.frameForCopy();
    const moved = (try s.text(&t)).?;
    defer alloc.free(moved);
    try std.testing.expectEqualStrings("hree\nfour\nfi", moved);
    s.extend(t.lines.items, 4, 2);
    const across = (try s.text(&t)).?;
    defer alloc.free(across);
    try std.testing.expectEqualStrings("hree\nfour\nfiv", across);
    s.extend(t.lines.items, 5, 2);
    const down = (try s.text(&t)).?;
    defer alloc.free(down);
    try std.testing.expectEqualStrings("hree\nfour\nfive\nsix", down);
}

test "dragging onto a divider includes crossed rows but never the opposite command" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 12, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "\r\n\x1b]133;C\x07";
    const done = "\r\n\x1b]133;D;0\x07";
    try t.write(prompt ++ "old" ++ run ++ "first" ++ done ++ prompt ++ "new" ++ run ++ "second" ++ done ++ prompt);
    try t.frame();
    var s = start(t.lines.items[2], 1);
    s.extend(t.lines.items, 4, 0);
    const down = (try s.text(&t)).?;
    defer alloc.free(down);
    try std.testing.expectEqualStrings("ew\nsecond", down);
    s = start(t.lines.items[6], 2);
    s.extend(t.lines.items, 4, 12);
    const up = (try s.text(&t)).?;
    defer alloc.free(up);
    try std.testing.expectEqualStrings("old\nfir", up);
}

test "dragging from beyond clipped output onto its divider cannot pick up the last glyph" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 10, &.{ .show_command_separators = .full });
    defer t.deinit();
    const split = "\x1b]133;D;0\x07\x1b]133;P;k=i\x07> \x1b]133;B\x07";
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07old\x1b]133;C\x07first" ++ split ++ "new\x1b]133;C\x07second" ++ split);
    try t.frame();
    const lines = t.lines.items;
    var s = start(lines[3], 20);
    s.extend(lines, 4, 0);
    const empty = (try s.text(&t)).?;
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("", empty);
    s.extend(lines, 5, 2);
    const next = (try s.text(&t)).?;
    defer alloc.free(next);
    try std.testing.expectEqualStrings("old", next);
}

test "dragging across a title-only prompt does not copy a phantom line" {
    var t: Terminal = undefined;
    try t.initConfigured(20, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ run\r\n\x1b]133;C\x07one\r\n\r\ntwo");
    try t.frameForCopy();
    const lines = t.lines.items;
    for ([_]bool{ true, false }) |reverse| {
        var s = start(lines[if (reverse) 5 else 0], 2);
        s.extend(lines, if (reverse) 0 else 5, 2);
        const copied = (try s.text(&t)).?;
        defer alloc.free(copied);
        try std.testing.expectEqualStrings("$ run\none\n\ntwo", copied);
    }
}

test "a drag outside a clipped command does not prepend a phantom break to output" {
    var t: Terminal = undefined;
    try t.initConfigured(32, 9, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07echo\x1b]133;C\x07value\r\n\r\nend\r\n\x1b]133;D;0\x07");
    try t.frame();
    const lines = t.lines.items;
    for ([_]bool{ false, true }) |reverse| {
        var s = if (reverse) start(lines[5], 2) else start(lines[2], 12);
        if (reverse) s.extend(lines, 2, 12) else s.extend(lines, 5, 2);
        const copied = (try s.text(&t)).?;
        defer alloc.free(copied);
        try std.testing.expectEqualStrings("value\n\nend", copied);
    }
}

test "a blank prompt clipping the selected columns invalidates the selection" {
    var t: Terminal = undefined;
    try t.initConfigured(16, 6, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07\x1b[4G\x1b]133;B\x07");
    try t.frame();
    const s = start(t.lines.items[0], 9);
    try t.write("\r\n\x1b]133;C\x07output");
    try t.frameForCopy();
    try std.testing.expect(s.resolve(t.lines.items) == null);
}

test "backwards selection unwraps soft lines and keeps combining text" {
    var t: Terminal = undefined;
    try t.init(8, 6);
    defer t.deinit();
    try t.write("12345678e\u{301}\r\nend");
    try t.frame();
    var s = start(t.lines.items[2], 1);
    s.extend(t.lines.items, 0, 6);
    const copied = (try s.text(&t)).?;
    defer alloc.free(copied);
    try std.testing.expectEqualStrings("78e\u{301}\nen", copied);
}

test "a reverse drag follows wrapped output below a growing pinned edit, then crosses its anchor" {
    var t: Terminal = undefined;
    try t.initConfigured(8, 10, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A;redraw=0\x07$ \x1b]133;B\x07";
    const run = "\r\n\x1b]133;C\x07";
    const done = "\r\n\x1b]133;D;0\x07";
    try t.write(prompt ++ "old" ++ run ++ "log" ++ done ++ prompt ++ "go" ++ run ++ "1234567界end\r\nlast");
    try t.frame();
    var s = start(t.lines.items[4], 2);
    s.extend(t.lines.items, 3, 6);
    try t.write(done ++ prompt ++ "draft\r\nextra");
    try t.frame();
    const moved = s.project(t.lines.items).?;
    try std.testing.expectEqual(4, moved.top);
    try std.testing.expectEqual(5, moved.bottom);
    try std.testing.expectEqual(7, moved.span(4, t.lines.items[4]).end);
    const wrapped = (try s.text(&t)).?;
    defer alloc.free(wrapped);
    try std.testing.expectEqualStrings("7界e", wrapped);
    s.extend(t.lines.items, 6, 1);
    const crossed = (try s.text(&t)).?;
    defer alloc.free(crossed);
    try std.testing.expectEqualStrings("end\nla", crossed);
    t.scroll(1);
    try t.frame();
    try std.testing.expectEqual(4, s.project(t.lines.items).?.top);
    try t.resize(8, 6, 10, 20);
    try t.frame();
    try std.testing.expect(s.project(t.lines.items) == null);
}

test "trimming blank rows keeps an intact reverse selection but not an intervening edit" {
    var t: Terminal = undefined;
    try t.init(32, 14);
    defer t.deinit();
    try t.write("first\r\nmiddle\r\nlast");
    try t.frame();
    var s = start(t.lines.items[2], 1);
    s.extend(t.lines.items, 0, 2);
    const saved = (try Contraction.save(&s, &t)).?;
    try t.resize(32, 9, 10, 20);
    var renewed = (try saved.restore(s, &t)).?;
    const text_after = (try renewed.text(&t)).?;
    defer alloc.free(text_after);
    try std.testing.expectEqualStrings("rst\nmiddle\nla", text_after);
    renewed.extend(t.lines.items, 1, 2);
    const shorter = (try renewed.text(&t)).?;
    defer alloc.free(shorter);
    try std.testing.expectEqualStrings("ddle\nla", shorter);
    try t.write("\x1b[2;1Hchange");
    try std.testing.expect(try Contraction.save(&renewed, &t) == null);
    try std.testing.expect(try saved.restore(s, &t) == null);
}

test "identical cells cannot silently change a selected hard break into a wrap" {
    var t: Terminal = undefined;
    try t.init(4, 5);
    defer t.deinit();
    try t.write("abcd\r\nef");
    try t.frame();
    const last_cell = start(t.lines.items[0], 3);
    var across = start(t.lines.items[1], 1);
    across.extend(t.lines.items, 0, 3);
    const original = (try across.text(&t)).?;
    defer alloc.free(original);
    try std.testing.expectEqualStrings("d\nef", original);
    try t.write("\x1b[Habcdef");
    try t.frameForCopy();
    try std.testing.expect(try across.text(&t) == null);
    const single = (try last_cell.text(&t)).?;
    defer alloc.free(single);
    try std.testing.expectEqualStrings("d", single);
}

test "selection includes both halves of a wide glyph but not its wrap spacer" {
    var t: Terminal = undefined;
    try t.init(6, 6);
    defer t.deinit();
    try t.write("abcde中Z\r\nA\x1b[8m界\x1b[0mB");
    try t.frame();
    var s = start(t.lines.items[0], 4);
    s.extend(t.lines.items, 1, 0);
    const range = s.resolve(t.lines.items).?;
    try std.testing.expectEqual(5, range.span(0, t.lines.items[0]).end);
    try std.testing.expectEqual(2, range.span(1, t.lines.items[1]).end);
    const wrapped = (try s.text(&t)).?;
    defer alloc.free(wrapped);
    var spacer = start(t.lines.items[0], 5);
    try std.testing.expectEqual(Span{}, spacer.resolve(t.lines.items).?.span(0, t.lines.items[0]));
    spacer.extend(t.lines.items, 1, 0);
    try std.testing.expectEqual(Span{}, spacer.resolve(t.lines.items).?.span(0, t.lines.items[0]));
    const continuation = (try spacer.text(&t)).?;
    defer alloc.free(continuation);
    try std.testing.expectEqualStrings("中", continuation);
    try std.testing.expectEqualStrings("e中", wrapped);
    s = start(t.lines.items[1], 1);
    s.extend(t.lines.items, 2, 5);
    try std.testing.expectEqual(0, s.resolve(t.lines.items).?.span(1, t.lines.items[1]).first);
    const hidden = (try s.text(&t)).?;
    defer alloc.free(hidden);
    try std.testing.expectEqualStrings("中Z\nA  B", hidden);
}
