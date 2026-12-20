const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const Pty = @import("pty.zig");
const Terminal = @import("terminal.zig");
const Input = @import("input.zig");
const Session = @This();
const linux = std.os.linux;
const io = vt.TinyIo.init.io();
const max_paste = @import("wayland.zig").max_paste;
const alloc = std.heap.c_allocator;
const write_budget = 64 * 1024;
// XTVERSION expands five input bytes into 21 reply bytes. Keep room for
// a full read plus ArrayList growth, not a multi-read blocked backlog.
const reply_budget = 5 * read_size;
const retained_replies = std.ArrayList(u8).growCapacity(reply_budget);
const direct_limit = 4096;
// Even a wrapped tile and surrounding ordinary bytes fit Linux's eight
// inline iovecs, avoiding a kernel allocation on short-write retries.
const repeat_vectors = 4;
const framed_limit = max_paste + vt.input.max_paste_frame_size;
const max_queued = framed_limit + write_budget;

// With at most three participants, FIFO admission prevents a continuously
// readable PTY from reacquiring the grid ahead of a waiting frame or key.
// Only contended unlocks go to the kernel. Futex queue order isn't FIFO;
// a ticket bit selects the next owner without waking a later waiter.
next: std.atomic.Value(u32) = .init(0),
serving: std.atomic.Value(u32) = .init(0),
terminal: Terminal = undefined,
input: Input = .{},
pty: Pty,
thread: std.Thread = undefined,
app_fd: c_int,
wake_fd: c_int,
stop: std.atomic.Value(bool) = .init(false),
// Stop accepting input as soon as poll reports shell exit. The final
// VT read and its grid lock can delay publishing closure and failure.
input_closed: std.atomic.Value(bool) = .init(false),
// Either side may arrive first. Closed publishes the pump result;
// detached hands the grid back after the last input and render borrow.
handoff: std.atomic.Value(Handoff) = .init(.attached),
ended: std.atomic.Value(bool) = .init(false),
failure: ?anyerror = null,
// Published under the grid lock. Scheduling never waits for VT parsing:
// -1 = clean, 0 = ready, positive = DEC 2026 absolute deadline (us).
pending: std.atomic.Value(i64) = .init(0),
// The compositor or worker owns a blocked frame. Ready means the main
// thread already owes us a scheduling pass. Only an armed window needs
// a notification from the PTY, even across many DEC 2026 transitions.
frame_gate: std.atomic.Value(enum(u8) { blocked, ready, armed }) = .init(.blocked),
sync_deadline: i64 = 0,
sync_epoch: u64 = 0,
// Filter high-frequency no-op input without queuing behind VT parsing.
// Hints only: actual encoding still consults the grid under the lock.
interest: std.atomic.Value(u8) = .init(0),
input_warned: bool = false,
sent: usize = 0,
// Only interactive transitions spend this credit. VT replies can push
// the queue past the high-water mark in a single read without using it.
transition_bytes: usize = 0,
// Splice positions are wrapping stream offsets. Compaction advances a single
// base instead of rebasing every pending paste and wheel burst.
base: usize = 0,
splices: std.Deque(Splice) = .empty,
splice_bytes: usize = 0,

const Handoff = enum(u32) { attached, closed, detached };

const Interest = packed struct(u8) {
    releases: bool = false,
    modifiers: bool = false,
    hover: bool = false,
    drag: bool = false,
    motion_stale: bool = false,
    repeat_disabled: bool = false,
    wheel: enum(u2) { local, mouse, disabled, mouse_shift } = .local,
};

const Splice = struct {
    bytes: std.ArrayList(u8),
    at: usize,
    // A zero period is a single owned body. Otherwise bytes is a
    // whole number of identical encoded reports.
    period: u32 = 0,
    bracketed: bool = false,
    remaining: usize,
    consumed: usize = 0,
    prepared: usize = 0,

    fn offset(self: *const Splice, base: usize) usize {
        return self.at -% base;
    }

    // Only touch bytes entering this write budget. An EAGAIN or a short
    // write must not rescan the entire blocked clipboard under the grid lock.
    fn prepare(self: *Splice, budget: usize) []const u8 {
        const end = @min(self.consumed + @min(self.remaining, budget), self.bytes.items.len);
        if (self.period == 0 and end > self.prepared) {
            const range = self.bytes.items[self.prepared..end];
            if (self.bracketed) translate(range, true) else translate(range, false);
            self.prepared = end;
        }
        return self.bytes.items[self.consumed..end];
    }
};

// Ghostty defines a byte-wise substitution, plus framing. Derive both
// translation tables from its encoder instead of duplicating the VT policy.

fn pasteMap(comptime framed: bool) [256]u8 {
    return comptime blk: {
        @setEvalBranchQuota(50_000);
        var map: [256]u8 = undefined;
        for (&map, 0..) |*byte, i| byte.* = @intCast(i);
        _ = vt.input.encodePaste(@as([]u8, &map), .{ .bracketed = framed });
        break :blk map;
    };
}

// Compile consecutive byte substitutions into vector range tests. Compare
// against the original lanes: a replacement must never be translated twice.
fn translate(bytes: []u8, comptime framed: bool) void {
    const table = comptime pasteMap(framed);
    const width = std.simd.suggestVectorLength(u8) orelse 1;
    const Vec = @Vector(width, u8);
    var i: usize = 0;
    // Typical code contains tabs and line breaks, but no terminal control
    // bytes. Exclude the safe run around LF (its own substitution is cheap)
    // from the full map, even after an earlier vector contained an escape.
    const text = comptime blk: {
        var lo: u8 = '\n';
        var hi: u8 = '\n';
        while (lo > 0 and table[lo - 1] == lo - 1) lo -= 1;
        while (hi < 255 and table[hi + 1] == hi + 1) hi += 1;
        var limit: u8 = 0;
        for (table, 0..) |replacement, b| {
            if (replacement != b and b != 127) limit = @intCast(b);
        }
        break :blk .{ .lo = lo, .span = hi - lo, .limit = limit };
    };
    if (width > 1) while (bytes.len - i >= width) : (i += width) {
        const chunk = bytes[i..][0..width];
        const input: Vec = chunk.*;
        const non_space = input -% @as(Vec, @splat(text.lo)) > @as(Vec, @splat(text.span));
        const control = input <= @as(Vec, @splat(text.limit));
        const del = input == @as(Vec, @splat(127));
        // Reduce once. Inside the low range, only the whitespace run is
        // clean; outside it only DEL needs the full substitution table.
        if (!@reduce(.Or, @select(bool, control, non_space, del))) {
            if (table['\n'] != '\n') {
                const lf = input == @as(Vec, @splat('\n'));
                if (@reduce(.Or, lf)) chunk.* = @select(u8, lf, @as(Vec, @splat(table['\n'])), input);
            }
            continue;
        }
        var out = input;
        comptime var pending = table;
        comptime var start: usize = 0;
        inline while (start < pending.len) {
            const replacement = pending[start];
            const low = start;
            start += 1;
            if (replacement != low) {
                inline while (start < pending.len and pending[start] == replacement) start += 1;
                // Equal runs one power of two apart share a range test:
                // clearing bit 2 folds offsets 4..6 onto 0..2, for example.
                const len = start - low;
                const mask: u8 = comptime blk: {
                    var bit: usize = 1;
                    while (start + bit <= pending.len) : (bit *= 2) {
                        if (bit < len) continue;
                        const peer = low + bit;
                        if (pending[peer - 1] == replacement or (peer + len < pending.len and pending[peer + len] == replacement)) continue;
                        if (!std.mem.allEqual(u8, pending[peer..][0..len], replacement)) continue;
                        for (peer..peer + len) |b| pending[b] = @intCast(b);
                        break :blk ~@as(u8, @intCast(bit));
                    }
                    break :blk 0xff;
                };
                const relative = (input -% @as(Vec, @splat(low))) & @as(Vec, @splat(mask));
                out = @select(u8, relative < @as(Vec, @splat(len)), @as(Vec, @splat(replacement)), out);
            }
        }
        chunk.* = out;
    };
    for (bytes[i..]) |*b| b.* = table[b.*];
}

pub fn inputInterest(self: *const Session) Interest {
    return @bitCast(self.interest.load(.acquire));
}

fn updateInterest(self: *Session) void {
    const term = &self.terminal.term;
    const tracking = term.flags.mouse_event;
    const kitty = term.screens.active.kitty_keyboard.current();
    const wanted: Interest = .{
        .releases = kitty.report_events,
        .modifiers = kitty.report_all,
        .repeat_disabled = !term.modes.get(.autorepeat),
        .hover = tracking == .any,
        .drag = tracking == .button or tracking == .any,
        .wheel = switch (tracking) {
            .x10 => .disabled,
            .none => if (self.terminal.alternate() and !term.modes.get(.mouse_alternate_scroll)) .disabled else .local,
            else => if (term.flags.mouse_shift_capture == .true) .mouse_shift else .mouse,
        },
        .motion_stale = if (self.input.last_mouse) |last|
            last.event != tracking or last.format != term.flags.mouse_format or last.epoch != self.terminal.mouseEpoch()
        else
            false,
    };
    const bits: u8 = @bitCast(wanted);
    if (self.interest.load(.monotonic) != bits) self.interest.store(bits, .release);
}

// Live tickets are consecutive and fewer than 32, including across wrap.
fn ticketMask(ticket: u32) u32 {
    return @as(u32, 1) << @truncate(ticket);
}

pub fn lock(self: *Session) void {
    const ticket = self.next.fetchAdd(1, .seq_cst);
    while (true) {
        const owner = self.serving.load(.seq_cst);
        if (owner == ticket) return;
        const n = linux.futex(&self.serving.raw, .{ .cmd = .WAIT_BITSET, .private = true }, owner, .{ .timeout = null }, null, ticketMask(ticket));
        switch (linux.errno(n)) {
            .SUCCESS, .INTR, .AGAIN => continue,
            else => @panic("waiting for grid lock"),
        }
    }
}

pub fn unlock(self: *Session) void {
    const next = self.serving.fetchAdd(1, .seq_cst) +% 1;
    if (self.next.load(.seq_cst) == next) return;
    const n = linux.futex(&self.serving.raw, .{ .cmd = .WAKE_BITSET, .private = true }, 1, .{ .timeout = null }, null, ticketMask(next));
    if (linux.errno(n) != .SUCCESS) @panic("waking grid owner");
}

pub fn epoll() !c_int {
    const fd = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (fd < 0) return error.CreateEpoll;
    return fd;
}

pub fn eventFd() !c_int {
    const fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    if (fd < 0) return error.CreateEventFd;
    return fd;
}

pub fn watch(ep: c_int, fd: c_int, op: c_int, events: u32) !void {
    var event: c.struct_epoll_event = .{ .data = .{ .fd = fd }, .events = events };
    if (c.epoll_ctl(ep, op, fd, &event) != 0) return error.RegisterDescriptor;
}

pub fn signal(fd: c_int) void {
    while (c.eventfd_write(fd, 1) < 0) switch (c.__errno_location().*) {
        c.EINTR => continue,
        c.EAGAIN => return, // counter already saturated and readable
        else => @panic("eventfd lifetime violation"),
    };
}

pub fn drain(fd: c_int) !void {
    var count: u64 = undefined;
    while (c.eventfd_read(fd, &count) < 0) switch (c.__errno_location().*) {
        c.EINTR => continue,
        c.EAGAIN => return,
        else => return error.ReadNotification,
    };
}

pub fn init(self: *Session, app_fd: c_int, settings: *const @import("config.zig").Settings) !void {
    // Approximate the initial 1004×652 surface until real metrics arrive.
    const cols = 98;
    const rows = 32;
    const wake = try eventFd();
    errdefer _ = c.close(wake);
    self.* = .{ .pty = try Pty.spawn(cols, rows, settings.shell), .app_fd = app_fd, .wake_fd = wake };
    errdefer self.pty.deinit();
    try self.terminal.initConfigured(cols, rows, settings);
    errdefer self.terminal.deinit();
    self.thread = try std.Thread.spawn(.{}, run, .{self});
}

// Closing a surface must not wait for the shell's hangup grace period.
// The app retains the session and both notification fds until join.
pub fn requestStop(self: *Session) void {
    self.input_closed.store(true, .release);
    if (!self.stop.swap(true, .acq_rel)) signal(self.wake_fd);
}

pub fn detach(self: *Session) void {
    switch (self.handoff.swap(.detached, .acq_rel)) {
        .attached => self.requestStop(),
        .closed => io.futexWake(Handoff, &self.handoff.raw, 1),
        .detached => unreachable,
    }
}

pub fn deinit(self: *Session) void {
    if (self.handoff.load(.acquire) != .detached) self.detach();
    self.thread.join();
    _ = c.close(self.wake_fd);
    self.pty.release();
}

// The caller holds the grid lock; both VT replies and keystrokes share the
// same byte order even when the slave isn't currently accepting input.
pub fn send(self: *Session, event: Input.Event) !bool {
    return self.sendRepeated(event, 1);
}

fn freeSplices(self: *Session) void {
    while (self.splices.popFront()) |item| {
        var bytes = item.bytes;
        bytes.deinit(alloc);
    }
    self.splices.deinit(alloc);
}

fn queued(self: *const Session) usize {
    return self.terminal.replies.items.len - self.sent + self.splice_bytes;
}

fn reserveInput(self: *Session, size: usize) !void {
    const queue = &self.terminal.replies;
    if (size <= queue.capacity - queue.items.len) return;
    if (self.sent != 0 and self.sent >= queue.items.len / 2) self.compact();
    try queue.ensureUnusedCapacity(alloc, size);
}

pub fn paste(self: *Session, data: *std.ArrayList(u8)) !bool {
    if (data.items.len == 0 or self.input_closed.load(.acquire)) return false;
    const prev = self.queued();
    if (data.items.len > max_paste -| prev) {
        std.log.warn("Paste cancelled: insufficient space in the PTY input queue", .{});
        return false;
    }
    const adopt = data.items.len > direct_limit;
    const opts = vt.input.PasteOptions.fromTerminal(&self.terminal.term);
    const prefix, _, const suffix = vt.input.encodePaste(@as([]u8, &.{}), opts);
    const body = data.items[0..if (adopt) 0 else data.items.len];
    if (opts.bracketed) translate(body, true) else translate(body, false);
    const queue = &self.terminal.replies;
    const size = prefix.len + body.len + suffix.len;
    // The clipboard already owns a writable buffer. A short paste on an
    // idle PTY needn't grow or copy through the response queue at all.
    if (!adopt and prev == 0 and size <= direct_limit) {
        if (!opts.bracketed) return self.sendBytes(body);
        var batch_data: Batch = .{};
        batch_data.add(prefix);
        batch_data.add(body);
        batch_data.add(suffix);
        return self.sendDirect(&batch_data);
    }
    try self.reserveInput(size);
    if (adopt) {
        try self.splices.pushBack(alloc, .{ .bytes = data.*, .at = self.base +% (queue.items.len + prefix.len), .bracketed = opts.bracketed, .remaining = data.items.len });
        self.splice_bytes += data.items.len;
        data.* = .empty;
    }
    queue.appendSliceAssumeCapacity(prefix);
    queue.appendSliceAssumeCapacity(body);
    queue.appendSliceAssumeCapacity(suffix);
    return self.submit(prev);
}

// A pointer frame or a repeat timer can deliver several identical events.
// Encode once, retaining byte order with any intervening VT replies.
pub fn sendRepeated(self: *Session, event: Input.Event, count: u32) !bool {
    // Display events can outlive the pump until the renderer releases this
    // window. A descendant may still have the slave open at that point.
    if (count == 0 or self.input_closed.load(.acquire)) return false;
    const queue = &self.terminal.replies;
    const prev = self.queued();
    // Borrow raw bytes until admission. Even a repeated XKB string needs
    // neither a speculative queue append nor a copy through it into a tile.
    const text = self.input.plainText(&self.terminal, event);
    if (text) |bytes| {
        if (bytes.len == 0) return false;
        if (prev == 0 and bytes.len <= direct_limit) {
            if (count == 1) return self.sendBytes(bytes);
            // A coalesced timer burst fits the inline vector array. Borrow
            // the level once per tick and retain only a blocked suffix.
            var out: Batch = .{};
            if (count <= out.vectors.len and bytes.len * count <= direct_limit) {
                for (0..count) |_| out.add(bytes);
                return self.sendDirect(&out);
            }
        }
    }
    // No repeat, motion or wheel report can use the transition reserve.
    // Reject an impossible burst before encoding a possibly long XKB level,
    // growing the response buffer or disturbing mouse deduplication.
    const room = max_paste -| prev;
    if (count > room and transitionCredit(event, count) == 0) return self.inputFull(prev);
    var start = queue.items.len;
    const previous = if (event == .mouse) self.input else null;
    // A report merged into a repeat tile also establishes a new cell
    // after an application stops and restarts mouse reporting.
    defer if (event == .mouse and self.inputInterest().motion_stale) self.updateInterest();
    // Encoding and repeating can each fail after appending a partial
    // report. Never leave those bytes ahead of the next accepted event.
    errdefer {
        queue.shrinkRetainingCapacity(start);
        if (previous) |state| self.input = state;
    }
    if (text == null) try self.input.encodeReport(&self.terminal, event);
    const unit = if (text) |bytes| bytes.len else queue.items.len - start;
    if (unit == 0) return false;
    const total = unit *| count;
    var extra: usize = 0;
    if (total > room) {
        // An IME or compose commit is typed input, not a paste. Kitty
        // decimal codepoints can expand it well past a direct write. Use
        // up to half the ordinary headroom before spending key credit.
        // A full burst of replies cannot consume that credit, and new
        // presses cannot spend the final release/focus reserve.
        const credit = transitionCredit(event, count);
        const limit: usize = if (event == .commit) framed_limit + write_budget / 2 else framed_limit;
        extra = total -| (limit -| prev);
        if (credit == 0 or extra > credit -| self.transition_bytes) {
            if (text == null) {
                // Kitty associated text can outgrow the entire press
                // reserve. A blocked slave may not drain again for hours.
                queue.shrinkRetainingCapacity(start);
                self.trimReplies();
            }
            if (previous) |state| self.input = state;
            return self.inputFull(prev);
        }
    }
    // A short write may have stopped mid-report. The tail still ends
    // on a report boundary, so subsequent identical bursts need neither
    // a new tile nor expansion into the ordinary queue. Never span a reply.
    if (self.splices.backPtr()) |tail| {
        if (tail.period == unit and tail.offset(self.base) == start and
            std.mem.eql(u8, tail.bytes.items[0..unit], text orelse queue.items[start..]))
        {
            tail.remaining += total;
            self.splice_bytes += total;
            self.transition_bytes += extra;
            if (text == null) queue.shrinkRetainingCapacity(start);
            return true;
        }
    }
    if (count > 1 and total > write_budget) {
        // Round up to whole reports. Reuse the same tile across iovecs
        // rather than expanding a wheel burst to a full write budget.
        const tile = std.math.divCeil(usize, write_budget / repeat_vectors, unit) catch unreachable;
        const tile_bytes = tile * unit;
        var bytes = try std.ArrayList(u8).initCapacity(alloc, tile_bytes);
        errdefer bytes.deinit(alloc);
        bytes.appendSliceAssumeCapacity(text orelse queue.items[start..]);
        repeatBytes(&bytes, 0, tile_bytes);
        try self.splices.pushBack(alloc, .{ .bytes = bytes, .at = self.base +% start, .period = @intCast(unit), .remaining = total });
        self.splice_bytes += total;
        if (text == null) queue.shrinkRetainingCapacity(start);
    } else {
        if (text != null or count > 1) {
            // The encoded first report moves with the live queue during
            // compaction. Rebase rollback even if the subsequent growth fails.
            const appended = queue.items.len - start;
            defer start = queue.items.len - appended;
            try self.reserveInput(total - appended);
        }
        if (text) |bytes| queue.appendSliceAssumeCapacity(bytes);
        if (count > 1) repeatBytes(queue, start, total);
    }
    const accepted = try self.submit(prev);
    self.transition_bytes += extra;
    return accepted;
}

fn transitionCredit(event: Input.Event, count: u32) usize {
    if (count != 1) return 0;
    return switch (event) {
        .key => |k| switch (k.action) {
            .press => direct_limit,
            .release => 2 * direct_limit,
            .repeat => 0,
        },
        .mouse => |m| switch (m.pointer.action) {
            .press => direct_limit,
            .release => 2 * direct_limit,
            else => 0,
        },
        .focus => 2 * direct_limit,
        .commit => direct_limit,
        .arrow => 0,
    };
}

fn inputFull(self: *Session, prev: usize) bool {
    // Don't turn a blocked slave into a stream of synchronous stderr
    // writes under the grid lock. Warn once per outstanding backlog.
    if (!self.input_warned) {
        std.log.warn("Input cancelled: insufficient space in the PTY input queue", .{});
        self.input_warned = prev != 0;
    }
    return false;
}

fn repeatBytes(queue: *std.ArrayList(u8), start: usize, total: usize) void {
    var filled = queue.items.len - start;
    if (filled == 1) {
        queue.appendNTimesAssumeCapacity(queue.items[start], total - 1);
        return;
    }
    while (filled < total) {
        const copy = @min(filled, total - filled);
        queue.appendSliceAssumeCapacity(queue.items[start..][0..copy]);
        filled += copy;
    }
}

fn directResult(self: *Session, n: usize) !?usize {
    return switch (linux.errno(n)) {
        .SUCCESS => n,
        .AGAIN, .INTR => 0,
        .IO => {
            // A later poll can miss HUP if the slave is reopened. Never
            // retry this input on a different peer; wake for a final read.
            self.input_closed.store(true, .release);
            signal(self.wake_fd);
            return null;
        },
        else => error.WritePty,
    };
}

// The borrowed text is only valid until the input callback returns. Keep
// the ordinary key path free of vector setup and copy only a blocked tail.
fn sendBytes(self: *Session, bytes: []const u8) !bool {
    const n = try self.directResult(linux.write(self.pty.fd, bytes.ptr, bytes.len)) orelse return false;
    if (n == bytes.len) return true;
    try self.terminal.replies.appendSlice(alloc, bytes[n..]);
    signal(self.wake_fd);
    return true;
}

fn sendDirect(self: *Session, out: *const Batch) !bool {
    const size = write_budget - out.remaining;
    var skip = try self.directResult(out.write(self.pty.fd).n) orelse return false;
    if (skip == size) return true;
    const queue = &self.terminal.replies;
    try queue.ensureUnusedCapacity(alloc, size - skip);
    for (out.vectors[0..out.len]) |v| {
        const n = @min(skip, v.len);
        queue.appendSliceAssumeCapacity(v.base[n..v.len]);
        skip -= n;
    }
    signal(self.wake_fd);
    return true;
}

fn submit(self: *Session, prev: usize) !bool {
    // The master is nonblocking. The usual keystroke fits in one write;
    // avoid waking the I/O worker for a round trip through an empty queue.
    if (prev == 0) {
        const queue = &self.terminal.replies;
        const len = self.queued();
        if (len <= direct_limit) {
            const n = try self.directResult(linux.write(self.pty.fd, queue.items.ptr, len)) orelse {
                queue.clearRetainingCapacity();
                return false;
            };
            if (n == len) {
                queue.clearRetainingCapacity();
                return true;
            }
            self.sent = n;
        }
        signal(self.wake_fd);
    }
    return true;
}

// Only called for an actual compositor transition. Queries and DECSET
// read this flag in the VT parser even when unsolicited reports are off.
// Like a resize report, a resume must survive a full interactive queue.
pub fn setVisible(self: *Session, visible: bool) !void {
    self.lock();
    defer self.unlock();
    if (self.input_closed.load(.acquire)) return;
    const term = &self.terminal.term;
    term.flags.visible = visible;
    if (!term.modes.get(.report_visibility)) return;
    var buf: [vt.device_status.max_visibility_report_encode_size]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try vt.device_status.encodeVisibilityReport(&writer, if (visible) .potentially_visible else .not_visible);
    if (self.queued() == 0) {
        _ = try self.sendBytes(writer.buffered());
    } else {
        try self.reserveInput(writer.end);
        self.terminal.replies.appendSliceAssumeCapacity(writer.buffered());
    }
}

pub fn resize(self: *Session, cols: u16, rows: u16, cw: u16, ch: u16) !void {
    // A real surface resize can change only the padding. The renderer
    // must present even then, so release DEC 2026 under the capture lock.
    // Omitting cell_size_px preserves the existing pixels and suppresses
    // a duplicate DEC 2048 report. The kernel geometry hasn't changed.
    const t = &self.terminal;
    if (cols == t.cols and rows == t.rows and t.term.width_px == @as(u32, cols) * cw and t.term.height_px == @as(u32, rows) * ch) {
        if (t.synchronized()) {
            try t.stream.handler.core.resize(.{ .cols = cols, .rows = rows });
            self.sync_deadline = 0;
        }
        return;
    }
    const empty = self.queued() == 0;
    try t.resize(cols, rows, cw, ch);
    self.updateInterest();
    self.sync_deadline = 0;
    self.input.last_cell = null;
    // An in-flight draw still needs a consistent grid, but a descendant
    // retaining the slave after shell exit must not receive a SIGWINCH.
    if (self.input_closed.load(.acquire)) return;
    try self.pty.resize(cols, rows, cw, ch);
    // DEC 2048 reports are short too. Flush an idle master now, but never
    // bypass already queued input or a partially written paste.
    if (empty and self.terminal.replies.items.len != 0) _ = try self.submit(0);
}

fn run(self: *Session) void {
    self.pump() catch |err| {
        self.failure = err;
    };
    // Poll and parser errors can also end the pump. Reject new input
    // before waiting behind a draw or a previously admitted direct write.
    self.input_closed.store(true, .release);
    self.lock();
    // A last capture may still resize and append a geometry report. Give
    // it an empty queue, then free the old backlog off the grid lock and
    // off the display thread, before waiting for the shell to exit.
    var replies = self.terminal.replies;
    self.terminal.replies = .empty;
    self.sent = 0;
    self.splice_bytes = 0;
    self.unlock();
    // Close the surface as soon as the last VT update is complete. A
    // shell ignoring HUP must not leave a dead window around while reaping.
    if (self.handoff.cmpxchgStrong(.attached, .closed, .acq_rel, .acquire) == null and
        !self.stop.load(.acquire)) signal(self.app_fd);
    replies.deinit(alloc);
    self.freeSplices();
    self.pty.shutdown();
    // Wait for the last grid borrow, not surface destruction. Scrollback
    // and command pins can be freed here while the GPU drains its chain.
    while (self.handoff.load(.acquire) != .detached)
        io.futexWaitUncancelable(Handoff, &self.handoff.raw, .closed);
    self.terminal.deinit();
    self.ended.store(true, .release);
    signal(self.app_fd);
}

fn compact(self: *Session) void {
    const queue = &self.terminal.replies;
    self.base +%= self.sent;
    const rest = queue.items[self.sent..];
    std.mem.copyForwards(u8, queue.items[0..rest.len], rest);
    queue.shrinkRetainingCapacity(rest.len);
    self.sent = 0;
}

// A timeout is scoped to the synchronized update, not the last write or
// frame. Once it expires an unterminated update can stream normally.
fn publish(self: *Session, notify: bool) void {
    // The pump still drains replies. A split escape or a query alone must
    // not dispatch a frame, or replace an existing repaint deadline.
    // XTSHIFTESCAPE changes mouse subscriptions without changing any
    // pixels. While tracking, publish it even in an input-only burst.
    if (self.terminal.invalidated()) return self.publishFrame(notify);
    if (self.terminal.mouseTracking()) self.updateInterest();
}

fn publishFrame(self: *Session, notify: bool) void {
    self.updateInterest();
    if (!self.terminal.synchronized()) {
        self.sync_deadline = 0;
    } else if (self.sync_deadline == 0 or self.sync_epoch != self.terminal.sync_epoch) {
        self.sync_epoch = self.terminal.sync_epoch;
        self.sync_deadline = Terminal.now() + 1_000_000;
    }
    const previous = self.pending.load(.monotonic);
    if (previous == self.sync_deadline) return;
    // Pair with Window.frameAt's arm-then-load. Postponing an existing
    // deadline (including an immediate local edit) never requires a wake.
    // Only the first new or earlier deadline needs to notify an armed gate.
    self.pending.store(self.sync_deadline, .seq_cst);
    if (!notify or (previous >= 0 and self.sync_deadline >= previous)) return;
    if (self.frame_gate.load(.seq_cst) == .armed and
        self.frame_gate.cmpxchgStrong(.armed, .ready, .seq_cst, .seq_cst) == null) signal(self.app_fd);
}

// Linux PTYs often hand back a single line-discipline buffer (~4 KiB).
// Gather a bounded burst outside the lock before parsing it, without ever
// waiting to fill a batch. Level triggering will reschedule excess data.
const Burst = struct { len: usize = 0, ended: bool = false, more: bool = false };

fn readBurst(fd: c_int, output: []u8, draining: bool) !Burst {
    var len: usize = 0;
    // A stream of tiny continuations or interruptions must not turn
    // a single read budget into thousands of syscalls ahead of input.
    for (0..32) |_| {
        const n = linux.read(fd, output[len..].ptr, output.len - len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) return .{ .len = len, .ended = true },
            .INTR => continue,
            .AGAIN => return .{ .len = len, .ended = draining },
            .IO => return .{ .len = len, .ended = true },
            else => return error.ReadPty,
        }
        len += n;
        if (len == output.len) break;
        // Don't probe after a key echo, or split the next line-discipline
        // buffer to fill a tiny gap (eight 4095-byte reads leave 8 bytes).
        // Parse this burst and give the next read the whole buffer again.
        // Never shorten the last read budget for a retiring shell.
        if (!draining and (len < 1024 or output.len - len < 1024)) break;
    }
    // Only probe again after a budget stop. EAGAIN above already told us
    // there is no more data, even when the preceding reads were large.
    return .{ .len = len, .more = len >= 4095 };
}

const Batch = struct {
    // Stay inside Linux's inline iovec array, including when gathering
    // several adjacent bodies or restarting mid-tile after a short write.
    vectors: [8]std.posix.iovec_const = undefined,
    len: usize = 0,
    remaining: usize = write_budget,

    fn full(self: *const Batch) bool {
        return self.remaining == 0 or self.len == self.vectors.len;
    }

    fn add(self: *Batch, bytes: []const u8) void {
        const n = @min(bytes.len, self.remaining);
        if (n == 0) return;
        self.vectors[self.len] = .{ .base = bytes.ptr, .len = n };
        self.len += 1;
        self.remaining -= n;
    }

    fn addBody(self: *Batch, body: *Splice) void {
        var left = @min(self.remaining, body.remaining);
        const part = body.prepare(left);
        self.add(part);
        left -= part.len;
        // Clipboard bodies always cover the requested range. Only a
        // repeating input report can wrap within a single writev.
        while (left != 0 and self.len < self.vectors.len) {
            const n = @min(left, body.bytes.items.len);
            self.add(body.bytes.items[0..n]);
            left -= n;
        }
    }

    fn first(self: *const Batch) []const u8 {
        return self.vectors[0].base[0..self.vectors[0].len];
    }

    const Write = struct { n: usize, full: bool };

    fn writeBytes(fd: c_int, bytes: []const u8) Write {
        const len = @min(write_budget, bytes.len);
        const n = linux.write(fd, bytes.ptr, len);
        return .{ .n = n, .full = n == len };
    }

    fn write(self: *const Batch, fd: c_int) Write {
        if (self.len == 1) return writeBytes(fd, self.first());
        const n = linux.writev(fd, &self.vectors, self.len);
        return .{ .n = n, .full = n == write_budget - self.remaining };
    }
};

// Fill one writev across consecutive frames. Equal insertion points are
// adjacent unbracketed bodies, not interchangeable positions in the stream.
fn batch(self: *Session) Batch {
    const bytes = self.terminal.replies.items;
    var out: Batch = .{};
    var start = self.sent;
    for (0..self.splices.len) |i| {
        const p = self.splices.atPtr(i);
        const at = p.offset(self.base);
        out.add(bytes[start..at]);
        if (out.full()) return out;
        out.addBody(p);
        if (out.full()) return out;
        start = at;
    }
    out.add(bytes[start..]);
    return out;
}

// Only the pump consumes splices. Their owned storage and Ghostty's
// static frame bytes survive unlocking; neither the ordinary reply buffer
// nor pointers into the relocatable deque do.
fn writePending(self: *Session, fd: c_int) Batch.Write {
    const front = self.splices.frontPtr() orelse return Batch.writeBytes(fd, self.terminal.replies.items[self.sent..]);
    const at = front.offset(self.base);
    const lead = at - self.sent;
    const prefix, _, const suffix = vt.input.encodePaste(@as([]u8, &.{}), .{ .bracketed = front.bracketed });
    // A short write may stop inside the opening delimiter. If other
    // input would fit in this writev, gather it with the ordinary batch.
    if (lead > prefix.len or (lead + front.remaining < write_budget and
        (self.splices.len != 1 or self.terminal.replies.items.len - at != suffix.len))) return self.batch().write(fd);

    var body = front.*;
    self.unlock();
    defer {
        self.lock();
        // Translation survives short writes and EAGAIN too.
        if (body.period == 0) self.splices.frontPtr().?.prepared = body.prepared;
    }
    if (body.period == 0 and lead == 0 and (body.remaining >= write_budget or suffix.len == 0))
        return Batch.writeBytes(fd, body.prepare(write_budget));
    var out: Batch = .{};
    out.add(prefix[prefix.len - lead ..]);
    out.addBody(&body);
    if (!out.full()) out.add(suffix);
    return out.write(fd);
}

fn consume(self: *Session, n: usize) void {
    const queue = &self.terminal.replies;
    var ordinary = n;
    while (self.splices.frontPtr()) |p| {
        // Subtract completed bodies, leaving ordinary bytes in the same
        // coordinate system as every remaining insertion point.
        const taken = @min(ordinary -| (p.offset(self.base) - self.sent), p.remaining);
        if (taken == 0) break;
        self.splice_bytes -= taken;
        ordinary -= taken;
        if (taken < p.remaining) {
            p.remaining -= taken;
            p.consumed += taken;
            if (p.consumed >= p.bytes.items.len) p.consumed %= p.bytes.items.len;
            break;
        }
        p.bytes.deinit(alloc);
        _ = self.splices.popFront();
        if (self.splices.len == 0 and self.splices.buffer.len * @sizeOf(Splice) > write_budget) {
            self.splices.deinit(alloc);
            self.splices = .empty;
        }
    }
    // Each byte written frees a slot regardless of its origin.
    self.transition_bytes -|= n;
    self.sent += ordinary;
    if (self.input_warned and self.queued() == 0) self.input_warned = false;
    if (self.sent == queue.items.len and (self.sent != 0 or queue.capacity > retained_replies)) {
        // All ordinary bytes can be retired even when a blocked paste
        // follows them. Its absolute insertion point moves to offset zero.
        self.base +%= self.sent;
        self.sent = 0;
        if (queue.capacity > retained_replies) queue.clearAndFree(alloc) else queue.clearRetainingCapacity();
    }
}

fn pump(self: *Session) !void {
    // Three descriptors for the lifetime of this worker. Polling them in
    // place avoids a per-window epoll fd and two epoll_ctl calls each time
    // a burst fills the master's input buffer and subsequently drains.
    var fds = [_]linux.pollfd{
        .{ .fd = self.pty.fd, .events = linux.POLL.IN },
        .{ .fd = self.pty.pidfd, .events = linux.POLL.IN },
        .{ .fd = self.wake_fd, .events = linux.POLL.IN },
    };
    while (!self.stop.load(.acquire)) {
        // Reopening the slave clears POLLHUP on Linux. After a hangup
        // crossed a transfer budget, never sleep waiting for it again or
        // resume writing to a new peer. Without HUP, limit the last read
        // just as for a writer which outlived the shell.
        const closing = self.input_closed.load(.monotonic);
        switch (linux.errno(linux.poll(&fds, fds.len, if (closing) 0 else -1))) {
            .INTR => continue,
            .SUCCESS => {},
            else => return error.WaitPty,
        }
        if ((fds[0].revents | fds[1].revents | fds[2].revents) & linux.POLL.NVAL != 0) return error.WaitPty;
        // A closing turn never sleeps again. Publish exit in transfer
        // immediately, without first spending a syscall on a stale wake.
        const exited = closing or fds[1].revents != 0;
        if (fds[2].revents != 0 and !exited and fds[0].revents & linux.POLL.HUP == 0) {
            try drain(self.wake_fd);
            if (self.stop.load(.acquire)) return;
        }
        const blocked = fds[0].events & linux.POLL.OUT != 0;
        fds[0].events = switch (try self.transfer(fds[0].fd, fds[0].revents, blocked, exited)) {
            .closed => return,
            .blocked => linux.POLL.IN | linux.POLL.OUT,
            .throttled => linux.POLL.OUT,
            .drained => linux.POLL.IN,
        };
    }
}

const Transfer = enum { closed, drained, blocked, throttled };

// A blocked final fragment can pin an entire backlog or clipboard.
// c_allocator's in-place shrink keeps the original malloc block. Only
// copy a small tail, and leave the original intact if reclamation fails.
fn trimBacklog(bytes: *std.ArrayList(u8), consumed: usize) bool {
    if (bytes.capacity <= retained_replies or bytes.items.len - consumed > direct_limit) return false;
    const tail = alloc.dupe(u8, bytes.items[consumed..]) catch |err| switch (err) {
        error.OutOfMemory => return false,
    };
    bytes.deinit(alloc);
    bytes.* = .fromOwnedSlice(tail);
    return true;
}

fn trimReplies(self: *Session) void {
    if (trimBacklog(&self.terminal.replies, self.sent)) {
        self.base +%= self.sent;
        self.sent = 0;
    }
}

// A single burst of queries can generate more than the entire reply
// reserve behind a paste. Stop admitting further bursts at the high-water
// mark instead of closing the window. HUP, pidfd and stop remain live.
fn backpressure(self: *Session) Transfer {
    if (self.splices.frontPtr()) |p| {
        // A repeat needs the whole tile only until the last wrap. Its
        // final suffix is already wire data, not text to paste-translate.
        // A paste may instead have prepared only part of its suffix.
        if (p.remaining == p.bytes.items.len - p.consumed and trimBacklog(&p.bytes, p.consumed)) {
            p.prepared = if (p.period == 0) p.prepared - p.consumed else p.remaining;
            p.period = 0;
            p.consumed = 0;
        }
    }
    if (self.queued() >= max_queued) return .throttled;
    // Only make room for another read when we are about to poll for one.
    // Consecutive full writes can drain a burst without moving its tail.
    self.trimReplies();
    const queue = &self.terminal.replies;
    // Reserve for the next read's amplified replies, not just a write.
    // Bound the dead prefix even if successive expansions jump over the
    // low-space threshold and force growth before we return here.
    if (self.sent >= write_budget and self.sent >= queue.items.len / 2 and
        (queue.capacity - queue.items.len < reply_budget or self.sent >= max_queued)) self.compact();
    return .blocked;
}

const read_size = 32 * 1024;

// Gather a full read even under load, but don't keep a waiting key or
// capture behind 32 KiB of escape sequences. Check for another ticket
// every two line-discipline buffers. Without contention keep a single
// publication: a query-only tail must not hide a change in an earlier part.
fn parseBurst(self: *Session, bytes: []const u8, notify: bool) !bool {
    var rest = bytes;
    var changed = false;
    while (true) {
        const n = @min(rest.len, 8192);
        try self.terminal.write(rest[0..n]);
        rest = rest[n..];
        if (self.stop.load(.acquire)) return false;
        if (rest.len != 0 and self.next.load(.monotonic) == self.serving.load(.monotonic) +% 1) {
            changed = changed or self.terminal.invalidated();
            continue;
        }
        if (changed) self.publishFrame(notify) else self.publish(notify);
        if (rest.len == 0) return true;
        self.unlock();
        self.lock();
        if (self.stop.load(.acquire)) return false;
        changed = false;
    }
}

// A full write or a streaming reader can make more progress without
// waiting. Share one budget, hand the grid back between batches, and
// poll again on backpressure or to service other descriptors.
fn transfer(self: *Session, fd: c_int, flags: i16, blocked: bool, exited: bool) !Transfer {
    var output: [read_size]u8 = undefined;
    var hung_up = flags & linux.POLL.HUP != 0;
    if (exited or hung_up) self.input_closed.store(true, .release);
    var reading = flags & (linux.POLL.IN | linux.POLL.ERR) != 0;
    var writing = true; // check the queue on the first turn, including wakeups
    var budget: usize = 8;
    while (!self.stop.load(.acquire)) {
        const draining = exited or hung_up or self.input_closed.load(.acquire);
        const burst = if (reading or draining) try readBurst(fd, &output, draining) else Burst{};
        if (burst.ended and !draining) self.input_closed.store(true, .release);
        if (burst.len == 0) {
            if (burst.ended) return .closed;
            // Concurrent enqueues after a speculative read wake poll.
            if (!writing and !draining) return .drained;
        }
        budget -= 1;
        self.lock();
        defer self.unlock();
        if (self.stop.load(.acquire)) return .closed;
        const reply_start = self.terminal.replies.items.len;
        if (burst.len != 0) {
            // Complete split sequences even while draining, without racing
            // the last notification with a draw request for a closing window.
            if (!try self.parseBurst(output[0..burst.len], !draining and !burst.ended)) return .closed;
        }
        if (burst.ended) return .closed;
        if (draining) {
            // HUP means the slave closed: finish its queued output, even if
            // the last marker crosses a read or syscall budget. A pidfd alone
            // may have a live orphan writer, so keep its single-burst limit.
            if (!hung_up) return .closed;
            // HUP stays ready. Yield without throwing away a finite tail
            // that spanned the entire turn (including interrupted reads).
            if (budget == 0) return .drained;
            continue;
        }
        // A direct write may have seen EIO while this read was in flight.
        // Repoll without sleeping, even if this burst produced a reply.
        if (self.input_closed.load(.monotonic)) return .drained;
        writing = false;
        if (self.queued() != 0) {
            const streaming = burst.more and reply_start == self.terminal.replies.items.len;
            if (blocked and flags & linux.POLL.OUT == 0) {
                // A blocked paste doesn't make the output stream any less
                // readable. Keep the normal bounded read burst until a query
                // needs a write, then repoll. Retain OUT even if our next
                // speculative read gets EAGAIN.
                if (streaming and budget != 0 and self.queued() < max_queued) {
                    writing = true;
                    continue;
                }
                return self.backpressure();
            }
            if (self.stop.load(.acquire)) return .closed;
            const result = self.writePending(fd);
            switch (linux.errno(result.n)) {
                .SUCCESS => self.consume(result.n),
                .INTR, .AGAIN => return self.backpressure(),
                .IO => {
                    // The last slave write can race a reply or a key. Read
                    // its tail before reporting the hangup to the app.
                    self.input_closed.store(true, .release);
                    if (budget == 0) return .drained;
                    hung_up = true;
                    continue;
                },
                else => return error.WritePty,
            }
            writing = self.queued() != 0;
            // Both directions are busy. Repoll for the next read and for
            // shell exit instead of spending the rest of this turn writing
            // up to seven more batches to a potentially orphaned slave.
            if (writing and (streaming or !result.full or budget == 0)) return self.backpressure();
        }
        // A query stream can generate more than a write budget per read.
        // Flush that backlog before another speculative read; the next poll
        // still services readable output even under write backpressure.
        reading = !writing and burst.more;
        if (budget == 0 or (!reading and !writing)) return .drained;
    }
    return .closed;
}

test "writable bursts progress across splices, yield and cancel without submitting more input" {
    const fd = c.memfd_create("writes", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateBurst;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "ab" }, write_budget + 1));
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "cd" }, write_budget * 8));
    const total = s.queued();
    try std.testing.expectEqual(.blocked, try s.transfer(fd, linux.POLL.OUT, true, false));
    const left = s.queued();
    try std.testing.expect(left != 0);
    const boundary = "ab\x1b[0ncd";
    var bytes: [boundary.len]u8 = undefined;
    try std.testing.expectEqual(bytes.len, linux.pread(fd, &bytes, bytes.len, 4 + write_budget * 2));
    try std.testing.expectEqualStrings(boundary, &bytes);
    s.stop.store(true, .release);
    try std.testing.expectEqual(.closed, try s.transfer(fd, linux.POLL.OUT, true, false));
    try std.testing.expectEqual(left, s.queued());
    try std.testing.expectEqual(0, linux.pread(fd, &bytes, bytes.len, @intCast(total - left)));
}

test "duplex streaming yields to shell exit before writing the next input batch" {
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, 2 * write_budget - 4));
    const tail = "\x1b[?1003h";
    var stream: [read_size + tail.len]u8 = @splat(0);
    @memcpy(stream[read_size..], tail);
    try std.testing.expectEqual(stream.len, linux.write(pair[1], &stream, stream.len));
    try std.testing.expectEqual(.blocked, try s.transfer(pair[0], linux.POLL.IN | linux.POLL.OUT, true, false));
    try std.testing.expect(!s.inputInterest().hover);
    try std.testing.expectEqual(.closed, try s.transfer(pair[0], linux.POLL.IN | linux.POLL.OUT, true, true));
    try std.testing.expect(s.inputInterest().hover);
    var bytes: [write_budget]u8 = undefined;
    const n = (try readBurst(pair[1], &bytes, false)).len;
    try std.testing.expect(n >= 4);
    try std.testing.expectEqualStrings("\x1b[0n", bytes[0..4]);
    try std.testing.expect(std.mem.allEqual(u8, bytes[4..n], 'x'));
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.read(pair[1], &bytes, bytes.len)));
}

test "blocked input keeps streaming output and stays writable after a speculative EAGAIN" {
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.send(.{ .commit = "key" }));
    const tail = "\x1b[?1003h";
    var bytes: [2 * read_size]u8 = @splat(0);
    @memcpy(bytes[bytes.len - tail.len ..], tail);
    try std.testing.expectEqual(bytes.len, linux.write(pair[1], &bytes, bytes.len));
    try std.testing.expectEqual(.blocked, try s.transfer(pair[0], linux.POLL.IN, true, false));
    try std.testing.expect(s.inputInterest().hover);
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.read(pair[1], &bytes, bytes.len)));
    try std.testing.expectEqual(.drained, try s.transfer(pair[0], linux.POLL.OUT, true, false));
    const reply = "\x1b[0nkey";
    try std.testing.expectEqual(reply.len, linux.read(pair[1], &bytes, bytes.len));
    try std.testing.expectEqualStrings(reply, bytes[0..reply.len]);
}

test "a query-only burst tail preserves the earlier synchronized frame and input modes" {
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    const app = try eventFd();
    defer _ = c.close(app);
    var s: Session = .{ .app_fd = app, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    s.pending.store(-1, .release);
    s.frame_gate.store(.armed, .release);
    var bytes: [read_size]u8 = @splat(0);
    const start = "\x1b[?2026h\x1b[>11uabc";
    @memcpy(bytes[0..start.len], start);
    const query = "\x1b[6n";
    @memcpy(bytes[bytes.len - query.len ..], query);
    try std.testing.expectEqual(bytes.len, linux.write(pair[1], &bytes, bytes.len));
    try std.testing.expectEqual(.drained, try s.transfer(pair[0], linux.POLL.IN, false, false));
    try std.testing.expect(s.pending.load(.acquire) > 0 and s.inputInterest().releases);
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(app, &wakes));
    try std.testing.expectEqual(1, wakes);
    const reply = "\x1b[1;4R";
    try std.testing.expectEqual(reply.len, linux.read(pair[1], &bytes, bytes.len));
    try std.testing.expectEqualStrings(reply, bytes[0..reply.len]);
}

test "burst drain answers a split query before consuming subsequent output" {
    const fd = c.memfd_create("burst", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateBurst;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    const query = "\x1b[5n";
    const later = "\x1b[?1003h";
    try std.testing.expectEqual(query.len, linux.pwrite(fd, query, query.len, read_size - 2));
    try std.testing.expectEqual(later.len, linux.pwrite(fd, later, later.len, 2 * read_size));
    try std.testing.expectEqual(.blocked, try s.transfer(fd, linux.POLL.IN, true, false));
    try std.testing.expectEqualStrings("\x1b[0n", s.terminal.replies.items);
    try std.testing.expect(!s.inputInterest().hover);
    try std.testing.expectEqual(.closed, try s.transfer(fd, linux.POLL.IN, true, true));
    try std.testing.expect(s.inputInterest().hover);
}

test "a writable stream drains amplified replies before another speculative read" {
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    const query = "\x1b[>0q";
    const reply = "\x1bP>|updown-terminal\x1b\\";
    const count = write_budget / reply.len + 1;
    const later = "\x1b[?1003h";
    var bytes: [read_size + later.len]u8 = @splat(0);
    for (0..count) |i| @memcpy(bytes[i * query.len ..][0..query.len], query);
    @memcpy(bytes[read_size..], later);
    try std.testing.expectEqual(bytes.len, linux.write(pair[1], &bytes, bytes.len));

    var progress = try s.transfer(pair[0], linux.POLL.IN, false, false);
    var offset: usize = 0;
    while (offset < count * reply.len) {
        const n = (try readBurst(pair[1], &bytes, false)).len;
        try std.testing.expect(n > 0);
        for (bytes[0..n], offset..) |byte, i| try std.testing.expectEqual(reply[i % reply.len], byte);
        offset += n;
        if (progress == .blocked) progress = try s.transfer(pair[0], linux.POLL.OUT, true, false);
    }
    try std.testing.expectEqual(count * reply.len, offset);
    try std.testing.expectEqual(.drained, progress);
    try std.testing.expect(!s.inputInterest().hover);
    try std.testing.expectEqual(.drained, try s.transfer(pair[0], linux.POLL.IN, false, false));
    try std.testing.expect(s.inputInterest().hover);
}

test "a full bulk queue cannot strand a mouse drag or a held Kitty key" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[?1002h\x1b[?1006h\x1b[?1004h\x1b[>11u");
    var button: Input.Event = .{ .mouse = .{ .pointer = .{ .action = .press, .button = 1, .x = 12, .y = 12, .dy = 0, .clicks = 1, .mods = .{} }, .cw = 10, .ch = 20 } };
    var key: Input.Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = "a", .action = .press, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.send(button));
    try std.testing.expect(try s.send(key));
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, @intCast(max_paste - s.queued())));
    button.mouse.pointer.action = .release;
    key.key.action = .release;
    try std.testing.expect(try s.send(button));
    try std.testing.expect(try s.send(key));
    try std.testing.expect(try s.send(.{ .focus = false }));
    s.consume(max_paste);
    try std.testing.expectEqualStrings("\x1b[<0;2;1m\x1b[97;1:3u\x1b[O", s.batch().first());
}

test "a rejected focus transition still allows reentry at the previous mouse position" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[?1003h\x1b[?1006h\x1b[?1004h\x1b[>11u");
    const motion: Input.Event = .{ .mouse = .{ .pointer = .{ .action = .motion, .button = 0, .x = 12, .y = 12, .dy = 0, .clicks = 0, .mods = .{} }, .cw = 10, .ch = 20 } };
    try std.testing.expect(try s.send(motion));
    const key: Input.Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = "a", .action = .release, .mods = .{}, .consumed = .{} } };
    const size = "\x1b[97;1:3u".len;
    const limit = framed_limit + transitionCredit(key, 1);
    const releases = (limit - max_paste + size - 1) / size;
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, @intCast(limit - releases * size - s.queued())));
    for (0..releases) |_| try std.testing.expect(try s.send(key));
    try std.testing.expect(!try s.send(.{ .focus = false }));
    s.consume(s.queued() - 1);
    try std.testing.expect(try s.send(motion));
    try std.testing.expectEqualStrings("u\x1b[<35;2;1M", s.batch().first());
}

test "motion rejected behind a bulk burst can be retried after a partial drain" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[?1003h\x1b[?1006h");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 4));
    const motion: Input.Event = .{ .mouse = .{ .pointer = .{ .action = .motion, .button = 0, .x = 12, .y = 12, .dy = 0, .clicks = 0, .mods = .{} }, .cw = 10, .ch = 20 } };
    try std.testing.expect(!try s.send(motion));
    try std.testing.expect(!try s.sendRepeated(.{ .commit = "b" }, 2));
    s.consume(max_paste - 1);
    try std.testing.expect(try s.send(motion));
    try std.testing.expect(!try s.send(motion));
    try std.testing.expectEqualStrings("x", s.batch().first());
    s.consume(1);
    try std.testing.expectEqualStrings("\x1b[<35;2;1M", s.batch().first());
}

test "a full bulk queue preserves composed text and a Kitty commit larger than a direct write" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 4));
    try std.testing.expect(try s.send(.{ .commit = "é" }));
    try s.terminal.write("\x1b[>27u");
    var text: [1100]u8 = @splat('x');
    try std.testing.expect(try s.send(.{ .commit = &text }));
    @memset(&text, 'y');
    try s.terminal.write("\x1b[5n");
    s.consume(max_paste);
    const prefix = "é\x1b[0;;120";
    const bytes = s.batch().first();
    try std.testing.expectEqualStrings(prefix, bytes[0..prefix.len]);
    for (0..text.len - 1) |i| try std.testing.expectEqualStrings(":120", bytes[prefix.len + 4 * i ..][0..4]);
    try std.testing.expectEqualStrings("u\x1b[0n", bytes[prefix.len + 4 * (text.len - 1) ..]);
}

test "identical single presses behind a repeat still spend their transition credit" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[>3u");
    const key: Input.Event = .{ .key = .{ .sym = 'x', .base = 'x', .code = c.KEY_X, .text = "x", .action = .press, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 4));
    for (0..framed_limit - max_paste + direct_limit) |_| try std.testing.expect(try s.send(key));
    try std.testing.expect(!try s.send(key));
    s.consume(1);
    try std.testing.expect(try s.send(key));
    try std.testing.expect(!try s.send(key));
    var release = key;
    release.key.action = .release;
    try std.testing.expect(try s.send(release));
    s.consume(framed_limit + direct_limit - 1);
    try s.terminal.write("\x1b[5n");
    try std.testing.expectEqualStrings("x", s.batch().first());
    s.consume(1);
    try std.testing.expectEqualStrings("\x1b[120;1:3u\x1b[0n", s.batch().first());
}

test "an impossible XKB burst cannot pin an oversized reply buffer behind a blocked slave" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    const text = try std.testing.allocator.alloc(u8, retained_replies + 1);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    var key: Input.Event = .{ .key = .{ .sym = c.XKB_KEY_NoSymbol, .base = 'x', .code = c.KEY_X, .text = text, .action = .repeat, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(!try s.sendRepeated(key, @intCast(max_paste / text.len + 1)));
    try std.testing.expect(s.terminal.replies.capacity <= retained_replies);
    s.consume(1);
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 3));
    try s.terminal.write("\x1b[>27u");
    try std.testing.expect(!try s.send(key));
    try std.testing.expect(s.terminal.replies.capacity <= retained_replies);
    // A press can spend transition credit, but its decimal expansion
    // cannot fit. Reclaim it without moving the partial reply past the tile.
    key.key.action = .press;
    key.key.text = text[0 .. retained_replies / 4 + 1];
    try std.testing.expect(!try s.send(key));
    try std.testing.expect(s.terminal.replies.capacity <= retained_replies);
    try std.testing.expectEqualStrings("[0n", s.batch().first());
    try s.terminal.write("\x1b[5n");
    s.consume(max_paste - 1);
    try std.testing.expectEqualStrings("x", s.batch().first());
    s.consume(1);
    try std.testing.expectEqualStrings("\x1b[0n", s.batch().first());
}

test "a raw key and Kitty release stay paired behind a blocked repeat tile" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[>3u");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 4));
    var text = "a".*;
    var key: Input.Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = &text, .action = .press, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.send(key));
    key.key.action = .repeat;
    try std.testing.expect(!try s.sendRepeated(key, 2));
    key.key.action = .release;
    try std.testing.expect(try s.send(key));
    text[0] = 'z';
    s.consume(max_paste);
    try std.testing.expectEqualStrings("a\x1b[97;1:3u", s.batch().first());
}

test "a blocked paste suffix releases the oversized reply prefix without changing stream offsets" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    s.base = std.math.maxInt(usize) - 1;
    try s.terminal.write("\x1b[?2004h");
    try s.terminal.replies.appendNTimes(alloc, 'x', retained_replies);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.appendNTimes(alloc, 'p', direct_limit + 1);
    try std.testing.expect(try s.paste(&data));
    try s.terminal.write("\x1b[5n");
    s.consume(retained_replies + "\x1b[200~".len + direct_limit);
    try std.testing.expectEqual(.blocked, s.backpressure());
    try std.testing.expect(s.terminal.replies.capacity <= retained_replies);
    try std.testing.expect(try s.send(.{ .commit = "next" }));
    try std.testing.expectEqualStrings("p", s.batch().first());
    s.consume(1);
    try std.testing.expectEqualStrings("\x1b[201~\x1b[0nnext", s.batch().first());
}

test "a blocked paste releases its consumed allocation across a partly translated tail" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.appendNTimes(alloc, 'a', retained_replies + 2);
    try data.appendSlice(alloc, "\n\x1b\n!");
    try std.testing.expect(try s.paste(&data));
    try s.terminal.write("\x1b[5n");
    const body = s.splices.frontPtr().?;
    _ = body.prepare(retained_replies + 3);
    s.consume(4 + retained_replies + 2);
    try std.testing.expectEqual(.blocked, s.backpressure());
    try std.testing.expect(body.bytes.capacity <= direct_limit);
    try std.testing.expectEqual(1, body.prepared);
    try std.testing.expectEqualStrings("\r \r!", s.batch().first());
    s.consume(4);
    try std.testing.expectEqualStrings("\x1b[0n", s.batch().first());
}

test "a stalled final repeat releases its tile without paste-translating the wire suffix" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    const text = try std.testing.allocator.alloc(u8, retained_replies + 2);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    @memcpy(text[retained_replies..], "\x1b\n");
    const key: Input.Event = .{ .key = .{ .sym = c.XKB_KEY_NoSymbol, .base = 'x', .code = c.KEY_X, .text = text, .action = .repeat, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.sendRepeated(key, 2));
    s.consume(4 + retained_replies);
    try std.testing.expectEqual(.blocked, s.backpressure());
    const wrapped = s.batch();
    try std.testing.expectEqualStrings("\x1b\n", wrapped.first());
    try std.testing.expectEqual('x', wrapped.vectors[1].base[0]);
    s.consume(text.len);
    try std.testing.expectEqual(.blocked, s.backpressure());
    try std.testing.expect(s.splices.frontPtr().?.bytes.capacity <= direct_limit);
    try s.terminal.write("\x1b[5n");
    try std.testing.expectEqualStrings("\x1b\n", s.batch().first());
    s.consume(2);
    try std.testing.expectEqualStrings("\x1b[0n", s.batch().first());
}

test "amplified replies behind full input throttle and resume without losing bytes" {
    const fd = c.memfd_create("pressure", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateBurst;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    // A repeated report fills the logical queue without a 32 MiB allocation.
    try s.terminal.write("\x1b[5n\x1b[?1004h");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 4));
    const query = "\x1b[>0q";
    const reply = "\x1bP>|updown-terminal\x1b\\";
    const count = read_size / query.len;
    var requests: [read_size]u8 = @splat(0);
    for (0..count) |i| @memcpy(requests[i * query.len ..][0..query.len], query);
    try std.testing.expectEqual(requests.len, linux.pwrite(fd, &requests, requests.len, 0));
    try std.testing.expectEqual(.throttled, try s.transfer(fd, linux.POLL.IN, true, false));
    try std.testing.expectEqual(max_paste + count * reply.len, s.queued());
    try std.testing.expect(try s.send(.{ .focus = false }));
    try std.testing.expectEqual(.blocked, try s.transfer(fd, linux.POLL.OUT, true, false));
    s.consume(s.splice_bytes);
    const replies = s.terminal.replies.items[s.sent..];
    try std.testing.expectEqualStrings("\x1b[O", replies[count * reply.len ..]);
    for (0..count) |i| try std.testing.expectEqualStrings(reply, replies[i * reply.len ..][0..reply.len]);
}

test "hangup drains the last split VT sequence without writing replies back" {
    const fd = c.memfd_create("hangup", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateBurst;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    const tail = "\x1b[5n\x1b[?1003h";
    try std.testing.expectEqual(tail.len, linux.pwrite(fd, tail, tail.len, read_size - 6));
    try std.testing.expectEqual(.closed, try s.transfer(fd, linux.POLL.IN | linux.POLL.HUP, false, true));
    try std.testing.expect(s.inputInterest().hover);
    try std.testing.expectEqualStrings("\x1b[0n", s.terminal.replies.items);
}

test "tiny reads yield after shell exit but drain a finite hangup tail" {
    // Semaphore reads deliver exactly eight bytes each. The entire backlog
    // fits the byte budget, but not a single turn's syscall budget.
    const fd = c.eventfd(128, c.EFD_CLOEXEC | c.EFD_NONBLOCK | c.EFD_SEMAPHORE);
    if (fd < 0) return error.CreateEventFd;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try std.testing.expectEqual(.closed, try s.transfer(fd, linux.POLL.IN, false, true));
    var count: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(fd, &count));
    try std.testing.expectEqual(.closed, try s.transfer(fd, linux.POLL.IN | linux.POLL.HUP, false, true));
    try std.testing.expect(c.eventfd_read(fd, &count) < 0 and c.__errno_location().* == c.EAGAIN);
}

test "the pump consumes pending output on shell exit without writing to a retained slave" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    const wake = try eventFd();
    defer _ = c.close(wake);
    const exited = try eventFd();
    defer _ = c.close(exited);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = pipe[0];
    s.pty.pidfd = exited;
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    const tail = "\x1b[5n\x1b[?1003h";
    try std.testing.expectEqual(tail.len, linux.write(pipe[1], tail, tail.len));
    signal(wake);
    signal(exited);
    try s.pump();
    try std.testing.expect(s.inputInterest().hover);
    // The final read released the grid lock, but run has not published
    // completion yet. A pending key must not follow the orphan's query.
    try std.testing.expect(!try s.send(.{ .commit = "key" }));
    try std.testing.expectEqualStrings("\x1b[0n", s.terminal.replies.items);
}

test "input cannot reach a retained slave after the pump announces exit" {
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    const app = try eventFd();
    defer _ = c.close(app);
    var s: Session = .{ .app_fd = app, .wake_fd = -1, .pty = undefined };
    s.pending.store(-1, .release);
    // The pump now owns shutdown and reaping. Retain an independent
    // descriptor so a stray write remains observable after it closes.
    const Child = struct {
        fn sendTail(fd: usize) callconv(.c) u8 {
            const tail = "\x1b[?2026h\x1b[?1003h";
            return @intFromBool(linux.write(@intCast(fd), tail, tail.len) != tail.len);
        }
    };
    {
        const master = c.fcntl(pair[0], c.F_DUPFD_CLOEXEC, @as(c_int, 3));
        if (master < 0) return error.DuplicateMaster;
        errdefer _ = c.close(master);
        var stack: [32 * 1024]u8 align(16) = undefined;
        var pidfd: c_int = undefined;
        const pid = linux.clone(Child.sendTail, @intFromPtr(&stack) + stack.len, linux.CLONE.PIDFD | @backingInt(linux.SIG.CHLD), @intCast(pair[1]), &pidfd, 0, null);
        if (linux.errno(pid) != .SUCCESS) return error.ForkPtyFailed;
        s.pty = .{ .fd = master, .pid = @intCast(pid), .pidfd = pidfd, .zsh = null };
    }
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    {
        errdefer s.pty.deinit();
        try s.terminal.init(40, 8);
        errdefer s.terminal.deinit();
        errdefer s.freeSplices();
        s.wake_fd = try eventFd();
        errdefer _ = c.close(s.wake_fd);
        var fds = [_]linux.pollfd{.{ .fd = s.pty.pidfd, .events = linux.POLL.IN }};
        try std.testing.expectEqual(1, linux.poll(&fds, 1, 1000));
        // The pump sees exit with a partial reply and an owned paste
        // outstanding. Neither can follow the slave into a later resize.
        try s.terminal.write("\x1b[5n\x1b[?2048h");
        s.consume(1);
        try body.appendNTimes(alloc, 'x', direct_limit + 1);
        try std.testing.expect(try s.paste(&body));
        s.thread = try std.Thread.spawn(.{}, run, .{&s});
    }
    defer s.deinit();
    var fds = [_]linux.pollfd{.{ .fd = app, .events = linux.POLL.IN }};
    try std.testing.expectEqual(1, linux.poll(&fds, 1, 1000));
    try std.testing.expectEqual(.closed, s.handoff.load(.acquire));
    if (s.failure) |err| return err;
    try std.testing.expect(s.inputInterest().hover);
    try std.testing.expect(s.pending.load(.acquire) > 0);
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(app, &wakes));
    try std.testing.expectEqual(1, wakes);
    // The socket has no winsize ioctl. Only the captured grid can resize.
    try std.testing.expectEqual(0, s.queued());
    try s.resize(41, 9, 8, 16);
    try std.testing.expectEqual(41, s.terminal.cols);
    try std.testing.expectEqualStrings("\x1b[48;9;41;144;328t", s.terminal.replies.items);
    try std.testing.expect(!try s.send(.{ .commit = "key" }));
    try body.appendSlice(alloc, "paste");
    try std.testing.expect(!try s.paste(&body));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.read(pair[1], &byte, 1)));
    s.detach();
    try std.testing.expectEqual(1, linux.poll(&fds, 1, 1000));
    try std.testing.expect(s.ended.load(.acquire));
}

test "a hangup spanning a whole transfer turn yields without losing the final bytes" {
    const fd = c.eventfd(300, c.EFD_CLOEXEC | c.EFD_NONBLOCK | c.EFD_SEMAPHORE);
    if (fd < 0) return error.CreateEventFd;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try std.testing.expectEqual(.drained, try s.transfer(fd, linux.POLL.IN | linux.POLL.HUP, false, true));
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.appendSlice(alloc, "late");
    s.pty.fd = fd;
    try std.testing.expect(!try s.paste(&data));
    try s.resize(41, 9, 8, 16);
    try std.testing.expectEqual(.closed, try s.transfer(fd, linux.POLL.HUP, false, true));
    var count: u64 = undefined;
    try std.testing.expect(c.eventfd_read(fd, &count) < 0 and c.__errno_location().* == c.EAGAIN);
}

test "a cleared hangup after a budget yield cannot restart pending writes" {
    // A semaphore imposes the syscall budget with a tail still readable
    // on the next poll. A four-byte VT reply cannot be written to it.
    const fd = c.eventfd(257, c.EFD_CLOEXEC | c.EFD_NONBLOCK | c.EFD_SEMAPHORE);
    if (fd < 0) return error.CreateEventFd;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    s.pty.fd = fd;
    s.pty.pidfd = -1;
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[5n");
    try std.testing.expectEqual(.drained, try s.transfer(fd, linux.POLL.IN | linux.POLL.HUP, false, false));
    try s.pump();
    try std.testing.expectEqualStrings("\x1b[0n", s.terminal.replies.items);
    var count: u64 = undefined;
    try std.testing.expect(c.eventfd_read(fd, &count) < 0 and c.__errno_location().* == c.EAGAIN);
}

test "a direct hangup takes precedence over stale writable readiness and drains the final query" {
    const wake = try eventFd();
    defer _ = c.close(wake);
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    s.pty.fd = pair[0];
    try std.testing.expectEqual(4, linux.write(pair[1], "\x1b[5n", 4));
    try std.testing.expectEqual(null, try s.directResult(0 -% @as(usize, @backingInt(linux.E.IO))));
    try std.testing.expect(!try s.send(.{ .commit = "late" }));
    try std.testing.expectEqual(.closed, try s.transfer(pair[0], linux.POLL.IN | linux.POLL.OUT, false, false));
    try std.testing.expectEqualStrings("\x1b[0n", s.terminal.replies.items);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(linux.E.AGAIN, linux.errno(linux.read(pair[1], &byte, 1)));
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(wake, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "a failed direct mouse write neither suppresses its retry nor duplicates its bytes" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?1003h\x1b[?1006h");
    const motion: Input.Event = .{ .mouse = .{ .pointer = .{ .action = .motion, .button = 0, .x = 12, .y = 12, .dy = 0, .clicks = 0, .mods = .{} }, .cw = 10, .ch = 20 } };
    s.pty.fd = pipe[0];
    try std.testing.expectError(error.WritePty, s.send(motion));
    s.pty.fd = pipe[1];
    try std.testing.expect(try s.send(motion));
    try std.testing.expect(!try s.send(motion));
    const report = "\x1b[<35;2;1M";
    var buf: [report.len * 2]u8 = undefined;
    try std.testing.expectEqual(report.len, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings(report, buf[0..report.len]);
}

test "focus transitions follow releases and precede new input across a blocked write" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    const wake = try eventFd();
    defer _ = c.close(wake);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?1004h\x1b[>3u");
    try std.testing.expect(try s.send(.{ .focus = true }));
    var buf: [direct_limit]u8 = @splat(0);
    try std.testing.expectEqual(3, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings("\x1b[I", buf[0..3]);
    while (true) {
        const n = linux.write(pipe[1], &buf, buf.len);
        if (linux.errno(n) == .AGAIN) break;
        try std.testing.expectEqual(buf.len, n);
    }
    try std.testing.expect(try s.send(.{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = "a", .action = .release, .mods = .{}, .consumed = .{} } }));
    try std.testing.expect(try s.send(.{ .focus = false }));
    try std.testing.expect(try s.send(.{ .focus = true }));
    try std.testing.expect(try s.send(.{ .commit = "b" }));
    try std.testing.expectEqualStrings("\x1b[97;1:3u\x1b[O\x1b[Ib", s.batch().first());
}

test "a visibility transition flushes immediately and resume follows backpressured input" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[?2033h");
    s.consume(s.queued());
    try s.setVisible(false);
    var buf: [32]u8 = undefined;
    const hidden = "\x1b[?999;2n";
    try std.testing.expectEqual(hidden.len, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings(hidden, buf[0..hidden.len]);
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, max_paste - 4));
    try s.setVisible(true);
    try s.terminal.write("\x1b[?998n");
    s.consume(max_paste);
    try std.testing.expectEqualStrings("\x1b[?999;1n\x1b[?999;1n", s.batch().first());
}

test "a padding-only resize ends the hold without repeating geometry or touching the PTY" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    s.pty.fd = -1;
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.resize(40, 8, 9, 18);
    try s.terminal.write("\x1b[?2048h");
    s.consume(s.queued());
    try s.terminal.write("\x1b[5n\x1b[?2026hpartial");
    s.publish(false);
    try std.testing.expect(s.pending.load(.acquire) > 0);
    try s.resize(40, 8, 9, 18);
    try s.terminal.write("\x1b[?2026$p\x1b[14tmore");
    s.publish(false);
    try std.testing.expectEqual(0, s.pending.load(.acquire));
    try std.testing.expectEqualStrings("\x1b[0n\x1b[?2026;2$y\x1b[4;144;360t", s.terminal.replies.items);
}

test "resize reports flush on an idle PTY and remain behind earlier replies when blocked" {
    const master = c.posix_openpt(c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC | c.O_NONBLOCK);
    if (master < 0) return error.OpenPtyFailed;
    defer _ = c.close(master);
    if (c.unlockpt(master) < 0) return error.OpenPtyFailed;
    const slave = c.ioctl(master, linux.T.IOCGPTPEER, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC | c.O_NONBLOCK);
    if (slave < 0) return error.OpenPtyFailed;
    defer _ = c.close(slave);
    const wake = try eventFd();
    defer _ = c.close(wake);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = master;
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?2048h");
    s.consume(s.queued());
    try s.resize(20, 5, 9, 18);
    // Complete the line for the slave's canonical line discipline.
    try std.testing.expectEqual(1, linux.write(master, "\n", 1));
    var fds = [_]linux.pollfd{.{ .fd = slave, .events = linux.POLL.IN }};
    try std.testing.expectEqual(1, linux.poll(&fds, 1, 1000));
    const expected = "\x1b[48;5;20;90;180t\n";
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(expected.len, linux.read(slave, &buf, buf.len));
    try std.testing.expectEqualStrings(expected, buf[0..expected.len]);
    try s.terminal.write("\x1b[5n");
    try s.resize(21, 6, 9, 18);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[48;6;21;108;189t", s.batch().first());
}

test "idle IME commits follow the active Kitty stack without paste framing" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    const text = "éa";
    try s.terminal.write("\x1b[?2004h\x1b[>24u");
    try std.testing.expect(try s.send(.{ .commit = text }));
    try s.terminal.write("\x1b[<u");
    try std.testing.expect(try s.send(.{ .commit = text }));
    var buf: [64]u8 = undefined;
    const expected = "\x1b[0;;233:97u" ++ text;
    try std.testing.expectEqual(expected.len, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings(expected, buf[0..expected.len]);
}

test "IME commits stay raw and retain blocked bytes after their source is reused" {
    const wake = try eventFd();
    defer _ = c.close(wake);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?2004h");
    const text = "編集\n";
    var commit = text.*;
    try std.testing.expect(try s.send(.{ .commit = &commit }));
    var buf: [direct_limit]u8 = @splat(0);
    try std.testing.expectEqual(text.len, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings(text, buf[0..text.len]);
    while (true) {
        const n = linux.write(pipe[1], &buf, buf.len);
        if (linux.errno(n) == .AGAIN) break;
        try std.testing.expectEqual(buf.len, n);
    }
    try std.testing.expect(try s.send(.{ .commit = &commit }));
    @memset(&commit, 'x');
    try s.terminal.write("\x1b[5n");
    try std.testing.expectEqualStrings(text ++ "\x1b[0n", s.batch().first());
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(wake, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "a blocked printable press survives XKB buffer reuse ahead of its Kitty release" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    const wake = try eventFd();
    defer _ = c.close(wake);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[>3u");
    const chunk: [direct_limit]u8 = @splat(0);
    while (true) {
        const n = linux.write(pipe[1], &chunk, chunk.len);
        if (linux.errno(n) == .AGAIN) break;
        try std.testing.expectEqual(chunk.len, n);
    }
    var text = "a".*;
    var key: Input.Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = &text, .action = .press, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.send(key));
    text[0] = 'b';
    try s.terminal.write("\x1b[5n");
    key.key.action = .release;
    key.key.text = "a";
    try std.testing.expect(try s.send(key));
    try std.testing.expectEqualStrings("a\x1b[0n\x1b[97;1:3u", s.batch().first());
}

test "a borrowed repeat burst survives backpressure before a framed paste and key-up" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    const wake = try eventFd();
    defer _ = c.close(wake);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[>3u\x1b[?2004h");
    var text = "с".*;
    var key: Input.Event = .{ .key = .{ .sym = c.XKB_KEY_Cyrillic_es, .base = c.XKB_KEY_Cyrillic_es, .code = c.KEY_C, .text = &text, .action = .repeat, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.sendRepeated(key, 3));
    var buf: [direct_limit]u8 = @splat(0);
    const burst = "ссс";
    try std.testing.expectEqual(burst.len, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings(burst, buf[0..burst.len]);
    while (true) {
        const n = linux.write(pipe[1], &buf, buf.len);
        if (linux.errno(n) == .AGAIN) break;
        try std.testing.expectEqual(buf.len, n);
    }
    try std.testing.expect(try s.sendRepeated(key, 3));
    @memset(&text, 'x');
    var paste_data: std.ArrayList(u8) = .empty;
    defer paste_data.deinit(alloc);
    try paste_data.appendSlice(alloc, "v\n");
    try std.testing.expect(try s.paste(&paste_data));
    key.key.action = .release;
    key.key.text = "с";
    try std.testing.expect(try s.send(key));
    try std.testing.expectEqualStrings(burst ++ "\x1b[200~v\n\x1b[201~\x1b[1089;1:3u", s.batch().first());
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(wake, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "short pastes send one translated frame or retain it ahead of subsequent input" {
    const wake = try eventFd();
    defer _ = c.close(wake);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    s.pty.fd = pipe[1];
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?2004h");
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.appendSlice(alloc, "one\x1b\ntwo");
    const frame = "\x1b[200~one \ntwo\x1b[201~";
    try std.testing.expect(try s.paste(&data));
    var buf: [direct_limit]u8 = @splat(0);
    try std.testing.expectEqual(frame.len, linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings(frame, buf[0..frame.len]);
    while (true) {
        const n = linux.write(pipe[1], &buf, buf.len);
        if (linux.errno(n) == .AGAIN) break;
        try std.testing.expectEqual(buf.len, n);
    }
    try std.testing.expect(try s.paste(&data));
    try std.testing.expect(try s.send(.{ .commit = "!" }));
    try std.testing.expectEqualStrings(frame ++ "!", s.batch().first());
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(wake, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "partial writes preserve ordered VT replies and framed input across compaction" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(80, 24);
    defer s.terminal.deinit();
    const q = &s.terminal.replies;
    try s.terminal.write("\x1b[?2004h");
    try q.appendSlice(std.heap.c_allocator, "sentpending");
    s.sent = 4;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, "first\nsecond");
    try std.testing.expect(try s.paste(&body));
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.send(.{ .commit = "last" }));
    try std.testing.expectEqualStrings("pending\x1b[200~first\nsecond\x1b[201~\x1b[0nlast", q.items[s.sent..]);
}

test "paste translation after a long clean prefix handles DEL and a short tail" {
    inline for (.{ true, false }) |framed| {
        var data: [4227]u8 = @splat('A');
        data[253] = '\n';
        data[4097] = 127;
        @memcpy(data[data.len - 2 ..], "\x1b\n");
        var expected = data;
        _ = vt.input.encodePaste(@as([]u8, &expected), .{ .bracketed = framed });
        translate(&data, framed);
        try std.testing.expectEqualSlices(u8, &expected, &data);
    }
}

test "isolated paste controls and common whitespace agree with VT encoding" {
    inline for (.{ true, false }) |framed| {
        var sample: [256 * 64]u8 = undefined;
        for (0..256) |i| {
            const chunk = sample[i * 64 ..][0..64];
            @memset(chunk, 'x');
            @memcpy(chunk[5..8], "\t\r\n");
            chunk[42] = @intCast(i);
        }
        var expected = sample;
        _ = vt.input.encodePaste(@as([]u8, &expected), .{ .bracketed = framed });
        translate(&sample, framed);
        try std.testing.expectEqualSlices(u8, &expected, &sample);
    }
}

test "large paste preserves ordering across short writes, a second paste and VT queries" {
    const fd = try eventFd();
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = fd, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    const eq = std.testing.expectEqualStrings;
    for ([_]bool{ true, false }) |framed| {
        try s.terminal.write(if (framed) "\x1b[?2004h" else "\x1b[?2004l");
        try data.appendSlice(alloc, "\x1b\n");
        try data.appendNTimes(alloc, 'x', 8192);
        const original = data.items.ptr;
        try std.testing.expect(try s.paste(&data));
        try std.testing.expectEqual(0, data.items.len);
        if (framed) {
            try eq("\x1b[200~", s.batch().first());
            s.consume(2);
            s.compact();
            try eq("200~", s.batch().first());
            s.consume(4);
        }
        try std.testing.expect(original == s.batch().first().ptr);
        try eq(if (framed) " \n" else " \r", s.batch().first()[0..2]);
        s.consume(4098);
        try data.appendSlice(alloc, "y");
        try std.testing.expect(try s.paste(&data));
        data.clearRetainingCapacity();
        try s.terminal.write("\x1b[5n");
        try std.testing.expectEqual(4096, s.batch().first().len);
        s.consume(4096);
        try eq(if (framed) "\x1b[201~\x1b[200~y\x1b[201~\x1b[0n" else "y\x1b[0n", s.batch().first());
        s.consume(s.batch().first().len);
        try std.testing.expectEqual(0, s.queued());
    }
}

test "concurrent blocked pastes keep framing, full byte translation and reply order" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    s.base = std.math.maxInt(usize) - 7;
    try s.terminal.replies.appendSlice(alloc, "input");
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    try expected.appendSlice(alloc, "input");
    for ([_]bool{ true, false, false, true }) |framed| {
        try s.terminal.write(if (framed) "\x1b[?2004h" else "\x1b[?2004l");
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(alloc);
        try data.resize(alloc, write_budget + 317);
        for (data.items, 0..) |*b, i| b.* = @truncate(i);
        const copy = try alloc.dupe(u8, data.items);
        defer alloc.free(copy);
        for (vt.input.encodePaste(copy, .{ .bracketed = framed })) |part| try expected.appendSlice(alloc, part);
        try std.testing.expect(try s.paste(&data));
        try std.testing.expectEqual(0, data.items.len);
    }
    try s.terminal.write("\x1b[5n");
    try expected.appendSlice(alloc, "\x1b[0n");
    var offset: usize = 0;
    while (offset < expected.items.len) {
        const pending = s.batch();
        const n = write_budget - pending.remaining;
        try std.testing.expect(n > 0);
        var check = offset;
        for (pending.vectors[0..pending.len]) |vec| {
            try std.testing.expectEqualSlices(u8, expected.items[check..][0..vec.len], vec.base[0..vec.len]);
            check += vec.len;
        }
        const written = @min(4369, n);
        s.consume(written);
        s.compact();
        offset += written;
        try std.testing.expectEqual(expected.items.len - offset, s.queued());
    }
}

test "adjacent pastes coalesce across a partial body and a vector-limited repeated report" {
    const wake = try eventFd();
    defer _ = c.close(wake);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    s.base = std.math.maxInt(usize) - 1;
    const size = direct_limit + 1;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    const letters = "abcdefghi";
    for (letters) |letter| {
        try data.appendNTimes(alloc, letter, size);
        try std.testing.expect(try s.paste(&data));
    }
    try s.terminal.write("\x1b[5n");
    const unit = "XYZ";
    try std.testing.expect(try s.sendRepeated(.{ .commit = unit }, write_budget));
    const fd = c.memfd_create("adjacent", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateBurst;
    defer _ = c.close(fd);
    s.lock();
    defer s.unlock();
    const n = s.writePending(fd).n;
    try std.testing.expectEqual(8 * size, n);
    var actual: [size]u8 = undefined;
    for (letters[0..8], 0..) |letter, i| {
        try std.testing.expectEqual(size, linux.pread(fd, &actual, size, @intCast(i * size)));
        try std.testing.expect(std.mem.allEqual(u8, &actual, letter));
    }
    // Simulate a short write into the second body. The next vector budget
    // ends at the ninth paste, before the reply and its trailing repeats.
    s.consume(size + 3);
    const rest = s.batch();
    try std.testing.expectEqual(size - 3, rest.first().len);
    try std.testing.expect(std.mem.allEqual(u8, rest.first(), 'b'));
    try std.testing.expectEqual(8 * size - 3, write_budget - rest.remaining);
    s.consume(3 * size - 3);
    const mixed = s.batch();
    try std.testing.expectEqualStrings("\x1b[0n", mixed.vectors[5].base[0..mixed.vectors[5].len]);
    const written = write_budget - mixed.remaining;
    try std.testing.expect(written > 5 * size + 4 and written < write_budget);
    s.consume(written - 1);
    s.compact();
    try std.testing.expectEqual('Z', s.batch().first()[0]);
    try std.testing.expectEqual(unit.len * write_budget - (written - 1 - 5 * size - 4), s.queued());
}

test "a compacted partial paste delimiter survives a mode change and a write budget boundary" {
    const wake = try eventFd();
    defer _ = c.close(wake);
    const fd = c.memfd_create("framed", c.MFD_CLOEXEC);
    if (fd < 0) return error.CreateBurst;
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.appendNTimes(alloc, 'x', write_budget - 5);
    try data.appendSlice(alloc, "\n\x1b\n");
    try s.terminal.write("\x1b[?2004h");
    try std.testing.expect(try s.paste(&data));
    s.consume(2);
    s.compact();
    try s.terminal.write("\x1b[?2004l");
    s.lock();
    defer s.unlock();
    const first = s.writePending(fd).n;
    try std.testing.expectEqual(write_budget, first);
    s.consume(first);
    const tail = " \n\x1b[201~";
    try std.testing.expectEqual(tail.len, s.writePending(fd).n);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(5, linux.pread(fd, &buf, 5, 0));
    try std.testing.expectEqualStrings("200~x", buf[0..5]);
    try std.testing.expectEqual(tail.len + 2, linux.pread(fd, &buf, buf.len, write_budget - 2));
    try std.testing.expectEqualStrings("x\n" ++ tail, buf[0 .. tail.len + 2]);
}

test "backpressured bulk writes preserve translated bytes before later replies" {
    const wake = try eventFd();
    defer _ = c.close(wake);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var s: Session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    try data.resize(alloc, write_budget * 2 + 17);
    for (data.items, 0..) |*byte, i| byte.* = @truncate(i);
    const expected = try std.testing.allocator.dupe(u8, data.items);
    defer std.testing.allocator.free(expected);
    _ = vt.input.encodePaste(expected, .{ .bracketed = false });
    s.lock();
    defer s.unlock();
    try std.testing.expect(try s.paste(&data));
    try s.terminal.write("\x1b[5n");
    var received: [write_budget]u8 = undefined;
    var offset: usize = 0;
    const reply = "\x1b[0n";
    while (s.queued() != 0) {
        const n = s.writePending(pipe[1]).n;
        try std.testing.expect(linux.errno(n) == .SUCCESS and n > 0);
        s.consume(n);
        const got = (try readBurst(pipe[0], &received, false)).len;
        try std.testing.expectEqual(n, got);
        const body = @min(expected.len -| offset, got);
        if (body != 0) try std.testing.expectEqualSlices(u8, expected[offset..][0..body], received[0..body]);
        if (got > body) try std.testing.expectEqualSlices(u8, reply[offset + body - expected.len ..][0 .. got - body], received[body..got]);
        offset += got;
    }
    try std.testing.expectEqual(expected.len + reply.len, offset);
}

test "large wheel bursts preserve byte order across tile wraps and backpressure" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[?1049h\x1b[?1007h");
    const unit = "\x1b[B";
    const count = 100_001;
    try std.testing.expect(try s.sendRepeated(.{ .arrow = .arrow_down }, count));
    try s.terminal.write("\x1b[5n");
    try std.testing.expectEqual(8, s.terminal.replies.items.len);
    try std.testing.expect(s.splices.frontPtr().?.bytes.items.len <= write_budget);
    const reply = "\x1b[0n";
    var offset: usize = 0;
    while (s.queued() != 0) {
        const b = s.batch();
        const n = @min(5131, b.first().len);
        for (b.first()[0..n]) |byte| {
            const wanted = if (offset < reply.len) reply[offset] else if (offset < reply.len + count * unit.len)
                unit[(offset - reply.len) % unit.len]
            else
                reply[offset - (reply.len + count * unit.len)];
            try std.testing.expectEqual(wanted, byte);
            offset += 1;
        }
        s.consume(n);
    }
    try std.testing.expectEqual(reply.len * 2 + unit.len * count, offset);
}

test "adjacent repeats extend a partially drained tile but never cross a different report or a VT reply" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n\x1b[?1049h\x1b[?1007h");
    const down: Input.Event = .{ .arrow = .arrow_down };
    const up: Input.Event = .{ .arrow = .arrow_up };
    try std.testing.expect(try s.sendRepeated(down, write_budget));
    s.consume(4 + 3 * write_budget - 1);
    try std.testing.expect(try s.sendRepeated(down, 2));
    try std.testing.expect(try s.sendRepeated(up, 2));
    try s.terminal.write("\x1b[5n");
    try std.testing.expect(try s.sendRepeated(down, 2));
    const expected = "B\x1b[B\x1b[B\x1b[A\x1b[A\x1b[0n\x1b[B\x1b[B";
    try std.testing.expectEqual(expected.len, s.queued());
    const pending = s.batch();
    var offset: usize = 0;
    for (pending.vectors[0..pending.len]) |v| {
        try std.testing.expectEqualStrings(expected[offset..][0..v.len], v.base[0..v.len]);
        offset += v.len;
    }
    try std.testing.expectEqual(expected.len, offset);
}

test "repeated reports resume mid-tile after a write spanning multiple vectors" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    defer s.freeSplices();
    try s.terminal.write("\x1b[5n");
    const unit = "ABCDE";
    const count = 30_007;
    try std.testing.expect(try s.sendRepeated(.{ .commit = unit }, count));
    try std.testing.expect(try s.send(.{ .commit = "end" }));
    const reply = "\x1b[0n";
    var offset: usize = 0;
    while (s.queued() != 0) {
        const pending = s.batch();
        var pos = offset;
        for (pending.vectors[0..pending.len]) |vec| {
            for (vec.base[0..vec.len]) |byte| {
                const expected = if (pos < reply.len) reply[pos] else if (pos < reply.len + unit.len * count)
                    unit[(pos - reply.len) % unit.len]
                else
                    "end"[pos - reply.len - unit.len * count];
                try std.testing.expectEqual(expected, byte);
                pos += 1;
            }
        }
        const written = @min(pos - offset, write_budget - 11);
        try std.testing.expect(written > 0);
        s.consume(written);
        offset += written;
    }
    try std.testing.expectEqual(reply.len + unit.len * count + 3, offset);
}

test "cached pointer motion respects tracking restarts, pixel mode, modifiers and focus" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[5n\x1b[?1003h\x1b[?1006h");
    s.publish(true);
    var p: @import("wayland.zig").Pointer = .{ .action = .motion, .button = 0, .x = 12.25, .y = 8, .dy = 0, .clicks = 0, .mods = .{} };
    const sendMotion = struct {
        fn emit(session: *Session, pointer: @import("wayland.zig").Pointer) !void {
            if (!session.inputInterest().motion_stale and session.input.sameMotion(pointer, 10, 20)) return;
            _ = try session.send(.{ .mouse = .{ .pointer = pointer, .cw = 10, .ch = 20 } });
        }
    }.emit;
    try sendMotion(&s, p);
    p.x = 19.999999;
    try sendMotion(&s, p);
    p.x = 20;
    try sendMotion(&s, p);
    try s.terminal.write("\x1b[?1003l\x1b[?1003h");
    s.publish(true);
    try sendMotion(&s, p);
    try s.terminal.write("\x1b[?1016h");
    s.publish(true);
    try sendMotion(&s, p);
    p.x += 0.5;
    try sendMotion(&s, p);
    p.mods.ctrl = true;
    try sendMotion(&s, p);
    _ = try s.send(.{ .focus = false });
    try sendMotion(&s, p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<35;2;1M\x1b[<35;3;1M\x1b[<35;3;1M\x1b[<35;21;9M\x1b[<51;21;9M\x1b[<51;21;9M", s.terminal.replies.items);
}

test "clipped motion still reports changes along the edge, modifiers and reentry" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[5n\x1b[?1003h\x1b[?1006h");
    s.publish(true);
    var ev: Input.Event = .{ .mouse = .{ .pointer = .{ .action = .press, .button = 1, .x = 395, .y = 8, .dy = 0, .clicks = 1, .mods = .{} }, .cw = 10, .ch = 20 } };
    const p = &ev.mouse.pointer;
    try std.testing.expect(try s.send(ev));
    p.action = .motion;
    p.x = 800;
    try std.testing.expect(s.input.sameMotion(p.*, 10, 20));
    p.y = 20;
    if (!s.input.sameMotion(p.*, 10, 20)) _ = try s.send(ev);
    try s.terminal.write("\x1b[?1016h");
    s.publish(true);
    try std.testing.expect(try s.send(ev));
    p.x = 410;
    try std.testing.expect(s.input.sameMotion(p.*, 10, 20));
    p.mods.alt = true;
    if (!s.input.sameMotion(p.*, 10, 20)) _ = try s.send(ev);
    p.x = 398.99;
    if (!s.input.sameMotion(p.*, 10, 20)) _ = try s.send(ev);
    p.action = .release;
    try std.testing.expect(try s.send(ev));
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<0;40;1M\x1b[<32;40;2M\x1b[<32;400;21M\x1b[<40;400;21M\x1b[<40;399;21M\x1b[<8;399;21m", s.terminal.replies.items);
}

test "DECARM changes take effect before a pending repeat batch and leave its release in order" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[5n\x1b[>3u");
    var key: Input.Event = .{ .key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = "a", .action = .press, .mods = .{}, .consumed = .{} } };
    try std.testing.expect(try s.send(key));
    try s.terminal.write("\x1b[?8l");
    s.publish(true);
    try std.testing.expect(s.inputInterest().repeat_disabled);
    key.key.action = .repeat;
    try std.testing.expect(!try s.sendRepeated(key, 8));
    key.key.action = .release;
    try std.testing.expect(try s.send(key));
    try s.terminal.write("\x1b[?8h");
    s.publish(true);
    try std.testing.expect(!s.inputInterest().repeat_disabled);
    key.key.action = .repeat;
    try std.testing.expect(try s.sendRepeated(key, 2));
    try std.testing.expectEqualStrings("\x1b[0na\x1b[97;1:3uaa", s.terminal.replies.items);
}

test "input hints follow held updates and the active screen's keyboard stack" {
    const fd = try eventFd();
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = fd, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(32, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?2026h\x1b[>11u\x1b[?1002h");
    s.publish(true);
    var interest = s.inputInterest();
    try std.testing.expect(interest.releases and interest.modifiers and interest.drag and !interest.hover);
    try s.terminal.write("\x1b[?1049h\x1b[?1003h");
    s.publish(true);
    interest = s.inputInterest();
    try std.testing.expect(!interest.releases and !interest.modifiers and interest.drag and interest.hover);
    try s.terminal.write("\x1b[?1049l\x1b[?1003l\x1b[?1002l\x1b[?2026l");
    s.publish(true);
    interest = s.inputInterest();
    try std.testing.expect(interest.releases and !interest.drag and !interest.hover);
}

test "wheel interest follows the current screen and reporting mode" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?1049h\x1b[?1007l");
    s.publish(true);
    try std.testing.expectEqual(.disabled, s.inputInterest().wheel);
    try s.terminal.write("\x1b[?1000h");
    s.publish(true);
    try std.testing.expectEqual(.mouse, s.inputInterest().wheel);
    try s.terminal.write("\x1b[?1000l\x1b[?1007h");
    s.publish(true);
    try std.testing.expectEqual(.local, s.inputInterest().wheel);
    try s.terminal.write("\x1b[?1049l\x1b[?9h");
    s.publish(true);
    try std.testing.expectEqual(.disabled, s.inputInterest().wheel);
    try s.terminal.write("\x1b[?9l");
    s.publish(true);
    try std.testing.expectEqual(.local, s.inputInterest().wheel);
}

test "a split Shift capture request updates mouse dispatch without requesting a frame" {
    var s: Session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(40, 8);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[?1003h\x1b[?1006h\x1b[>1");
    s.publish(true);
    try std.testing.expectEqual(.mouse, s.inputInterest().wheel);
    s.pending.store(-1, .release);
    try s.terminal.write("s");
    s.publish(true);
    try std.testing.expectEqual(.mouse_shift, s.inputInterest().wheel);
    try s.terminal.write("\x1b[>0s");
    s.publish(true);
    try std.testing.expectEqual(.mouse, s.inputInterest().wheel);
    try std.testing.expectEqual(-1, s.pending.load(.acquire));
}

test "closed frame gates still answer queries and rearming coalesces synchronized bursts" {
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.CreateSocketPair;
    defer _ = c.close(pair[0]);
    defer _ = c.close(pair[1]);
    const app = try eventFd();
    defer _ = c.close(app);
    var s: Session = .{ .app_fd = app, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(32, 8);
    defer s.terminal.deinit();
    s.pending.store(-1, .release);
    const request = "\x1b[?2026htext\x1b[5n";
    try std.testing.expectEqual(request.len, linux.write(pair[1], request, request.len));
    try std.testing.expectEqual(.drained, try s.transfer(pair[0], linux.POLL.IN, false, false));
    var bytes: [4]u8 = undefined;
    try std.testing.expectEqual(bytes.len, linux.read(pair[1], &bytes, bytes.len));
    try std.testing.expectEqualStrings("\x1b[0n", &bytes);
    try std.testing.expect(s.pending.load(.acquire) > 0);
    var wakes: u64 = undefined;
    try std.testing.expect(c.eventfd_read(app, &wakes) < 0 and c.__errno_location().* == c.EAGAIN);
    s.frame_gate.store(.armed, .seq_cst);
    for ([_][]const u8{ "\x1b[?2026l", "\x1b[?2026hmore", "\x1b[?2026l" }) |piece| {
        try s.terminal.write(piece);
        s.publish(true);
    }
    try std.testing.expectEqual(0, s.pending.load(.acquire));
    try std.testing.expectEqual(0, c.eventfd_read(app, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "split queries answer immediately without waking the renderer or dropping pending work" {
    const fd = try eventFd();
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = fd, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(32, 8);
    defer s.terminal.deinit();
    s.pending.store(-1, .release);
    s.frame_gate.store(.armed, .seq_cst);
    for ([_][]const u8{ "\x1b[", "5n" }) |piece| {
        try s.terminal.write(piece);
        s.publish(true);
        try std.testing.expectEqual(-1, s.pending.load(.acquire));
    }
    try std.testing.expectEqualStrings("\x1b[0n", s.batch().first());
    try s.terminal.write("x");
    s.publish(true);
    try s.terminal.write("\x1b[5n");
    s.publish(true);
    try std.testing.expectEqual(0, s.pending.load(.acquire));
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(fd, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "synchronization postpones an immediate local edit without spending its release wake" {
    const fd = try eventFd();
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = fd, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(32, 8);
    defer s.terminal.deinit();
    s.frame_gate.store(.armed, .seq_cst);
    s.pending.store(0, .release);
    try s.terminal.write("\x1b[?2026hpartial");
    s.publish(true);
    try std.testing.expect(s.pending.load(.acquire) > 0);
    var wakes: u64 = undefined;
    try std.testing.expect(c.eventfd_read(fd, &wakes) < 0 and c.__errno_location().* == c.EAGAIN);
    try s.terminal.write("done\x1b[?2026l");
    s.publish(true);
    try std.testing.expectEqual(0, c.eventfd_read(fd, &wakes));
    try std.testing.expectEqual(1, wakes);
    try std.testing.expectEqual(0, s.pending.load(.acquire));
}

test "a synchronized restart within one PTY read does not inherit an expired deadline" {
    const fd = try eventFd();
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = fd, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(32, 8);
    defer s.terminal.deinit();
    s.pending.store(-1, .release);
    s.frame_gate.store(.armed, .seq_cst);
    try s.terminal.write("\x1b[?2026hfirst");
    s.publish(true);
    s.sync_deadline = 1;
    s.pending.store(1, .release);
    try drain(fd);
    s.frame_gate.store(.armed, .seq_cst);
    try s.terminal.write("\x1b[?2026l\x1b[?2026hsecond");
    const now = Terminal.now();
    s.publish(true);
    try std.testing.expect(s.pending.load(.acquire) >= now + 1_000_000);
    var wakes: u64 = undefined;
    try std.testing.expect(c.eventfd_read(fd, &wakes) < 0 and c.__errno_location().* == c.EAGAIN);
    try s.terminal.write("\x1b[?2026l");
    s.publish(true);
    try std.testing.expectEqual(0, c.eventfd_read(fd, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "synchronized output coalesces wakes and preserves its deadline across frames" {
    const fd = try eventFd();
    defer _ = c.close(fd);
    var s: Session = .{ .app_fd = fd, .wake_fd = -1, .pty = undefined };
    try s.terminal.init(32, 8);
    defer s.terminal.deinit();
    s.pending.store(-1, .release);
    s.frame_gate.store(.armed, .seq_cst);
    try s.terminal.write("\x1b[?2026hfirst");
    s.publish(true);
    const deadline = s.pending.load(.acquire);
    try std.testing.expect(deadline > 0);
    try s.terminal.write("second");
    s.publish(true);
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(fd, &wakes));
    try std.testing.expectEqual(1, wakes);
    s.pending.store(-1, .release);
    s.frame_gate.store(.armed, .seq_cst);
    s.publish(true);
    try std.testing.expectEqual(deadline, s.pending.load(.acquire));
    // Once the scheduler observes the deadline, release must wake it again.
    s.frame_gate.store(.armed, .seq_cst);
    try s.terminal.write("\x1b[?2026l");
    s.publish(true);
    try std.testing.expectEqual(0, s.pending.load(.acquire));
    try std.testing.expectEqual(0, c.eventfd_read(fd, &wakes));
    try std.testing.expectEqual(2, wakes);
}
