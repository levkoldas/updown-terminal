//! Each seat owns its selection and offers. Once handed off, pipes belong
//! to the display: hot-unplug must not truncate them or reorder a window's
//! pastes when the next request comes from another seat.
const std = @import("std");
const c = @import("c");
const Wayland = @import("../wayland.zig");
const Seat = @import("seat.zig");
const Clipboard = @This();
const alloc = std.heap.c_allocator;
const utf8 = "text/plain;charset=utf-8";
const plain = "text/plain";
const bridge = "UTF8_STRING";
const text_targets = [_][:0]const u8{ utf8, plain, bridge };
const max_bytes = 64 * 1024 * 1024;
const max_transfers = 64;
const io_budget = 256 * 1024;
const read_block = 4096; // Linux PIPE_BUF: one atomic nonblocking pipe write.

reads: std.ArrayList(Receive) = .empty,
writes: std.ArrayList(Send) = .empty,
buffered: usize = 0,
pinned: usize = 0,
spare: std.ArrayList(u8) = .empty,
epfd: c_int = -1,
watchdog: Wayland.Watch = .{},
watchdog_armed: bool = false,

pub fn deinit(self: *Clipboard) void {
    for (self.reads.items) |*request| request.deinit();
    self.reads.deinit(alloc);
    for (self.writes.items) |request| request.deinit(self);
    self.writes.deinit(alloc);
    if (self.watchdog.fd >= 0) _ = c.close(self.watchdog.fd);
    self.spare.deinit(alloc);
}

const Payload = struct {
    // Listener userdata points directly at this generation. Pipe writers
    // can outlive both the source and its seat.
    seat: ?*Seat,
    node: std.DoublyLinkedList.Node = .{},
    writers: usize = 0,
    readers: usize = 0,
    text: []const u8,
    source: ?*c.struct_wl_data_source = null,
    barrier: ?*c.struct_wl_callback = null,

    fn from(data: ?*anyopaque) *Payload {
        return @ptrCast(@alignCast(data.?));
    }

    fn fromNode(node: *std.DoublyLinkedList.Node) *Payload {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn create(seat: *Seat, text: []u8) !*Payload {
        const self = try alloc.create(Payload);
        self.* = .{ .seat = seat, .text = text };
        return self;
    }

    fn release(self: *Payload) void {
        self.seat = null;
        self.destroyIfUnused();
    }

    fn destroyIfUnused(self: *Payload) void {
        if (self.seat != null or self.writers != 0 or self.readers != 0) return;
        alloc.free(self.text);
        alloc.destroy(self);
    }
};

pub const Device = struct {
    device: ?*c.struct_wl_data_device = null,
    sources: std.DoublyLinkedList = .{},
    source_count: usize = 0,
    source_bytes: usize = 0,
    // MIME events immediately follow data_offer, but a drag's enter can
    // follow another offer. Keep the usual single pending offer inline.
    pending: Offer = .{},
    earlier: std.ArrayList(Offer) = .empty,
    selection: Offer = .{},
    drag: ?*c.struct_wl_data_offer = null,

    pub fn init(self: *Device, seat: *Seat) !void {
        self.device = c.wl_data_device_manager_get_data_device(seat.wl.data_manager, seat.proxy) orelse return error.WaylandDataDevice;
        errdefer self.deinit();
        try Wayland.listen(c.wl_data_device_add_listener(self.device, &device_listener, seat));
    }

    pub fn deinit(self: *Device) void {
        while (self.sources.first) |node| self.releaseSource(Payload.fromNode(node));
        self.pending.deinit();
        for (self.earlier.items) |*offer| offer.deinit();
        self.earlier.deinit(alloc);
        self.selection.deinit();
        self.releaseDrag();
        if (self.device) |device| c.wl_data_device_release(device);
        self.* = .{};
    }

    pub fn copy(self: *Device, seat: *Seat, text: []u8) !void {
        if (self.device == null) return error.NoWaylandDataDevice;
        const source = c.wl_data_device_manager_create_data_source(seat.wl.data_manager) orelse return error.WaylandDataSource;
        errdefer c.wl_data_source_destroy(source);
        const payload = try Payload.create(seat, text);
        errdefer alloc.destroy(payload); // caller still owns the bytes
        try Wayland.listen(c.wl_data_source_add_listener(source, &source_listener, payload));
        for (text_targets) |name| c.wl_data_source_offer(source, name.ptr);
        c.wl_data_device_set_selection(self.device, source, seat.serial);
        // Until the compositor processes this request, selection can still
        // refer to the previous clipboard (or be empty). A rejected serial
        // need not produce either a selection or a cancelled event.
        const barrier = c.wl_display_sync(seat.wl.display) orelse return error.WaylandSync;
        errdefer c.wl_callback_destroy(barrier);
        try Wayland.listen(c.wl_callback_add_listener(barrier, &barrier_listener, payload));
        payload.barrier = barrier;
        payload.source = source;
        self.sources.append(&payload.node);
        self.source_count += 1;
        self.source_bytes += text.len;

        // Keep at least the immediately preceding selection, even if large.
        // Charge older generations incrementally: a burst of copies and
        // their out-of-order cancellations must not rescan the whole list.
        while (self.source_count > max_transfers + 1 or
            (self.source_count > 2 and self.source_bytes - text.len > max_bytes))
        {
            self.releaseSource(Payload.fromNode(self.sources.first.?));
        }
    }

    fn releaseSource(self: *Device, payload: *Payload) void {
        self.sources.remove(&payload.node);
        self.source_count -= 1;
        self.source_bytes -= payload.text.len;
        if (payload.barrier) |callback| c.wl_callback_destroy(callback);
        c.wl_data_source_destroy(payload.source);
        payload.release();
    }

    fn takeOffer(self: *Device, proxy: *c.struct_wl_data_offer) ?Offer {
        if (self.pending.proxy == proxy) {
            const offer = self.pending;
            self.pending = self.earlier.pop() orelse .{};
            return offer;
        }
        for (self.earlier.items, 0..) |offer, i| {
            if (offer.proxy == proxy) return self.earlier.swapRemove(i);
        }
        return null;
    }

    fn releaseDrag(self: *Device) void {
        if (self.drag) |proxy| c.wl_data_offer_destroy(proxy);
        self.drag = null;
    }
};

const source_listener: c.struct_wl_data_source_listener = .{
    .target = target,
    .send = send,
    .cancelled = cancelled,
    .dnd_drop_performed = targetDrop,
    .dnd_finished = targetDrop,
    .action = targetAction,
};

// These events concern drag sources only. This source is a selection.
fn target(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: [*c]const u8) callconv(.c) void {}
fn targetDrop(_: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {}
fn targetAction(_: ?*anyopaque, _: ?*c.struct_wl_data_source, _: u32) callconv(.c) void {}

const barrier_listener: c.struct_wl_callback_listener = .{ .done = replaced };

fn replaced(data: ?*anyopaque, callback: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const payload = Payload.from(data);
    c.wl_callback_destroy(callback);
    payload.barrier = null;
    // sync orders requests; it does not confirm selection ownership. A
    // rejected serial can leave the previous source live, including for
    // future sends. Retire it on cancelled (or at the generation cap).
}

fn cancelled(data: ?*anyopaque, _: ?*c.struct_wl_data_source) callconv(.c) void {
    const payload = Payload.from(data);
    payload.seat.?.clipboard.releaseSource(payload);
}

fn send(data: ?*anyopaque, _: ?*c.struct_wl_data_source, mime: [*c]const u8, fd: i32) callconv(.c) void {
    const requested = std.mem.span(mime);
    for (text_targets) |name| {
        if (std.mem.eql(u8, requested, name)) break;
    } else {
        _ = c.close(fd);
        return;
    }
    const payload = Payload.from(data);
    const seat = payload.seat.?;
    const transfers = &seat.wl.transfers;
    const local = transfers.loopback(fd) catch |err| {
        _ = c.close(fd);
        return seat.wl.fail(err);
    };
    if (local) |i| {
        _ = c.close(fd);
        transfers.forward(seat.wl, i, payload) catch |err| seat.wl.fail(err);
        return;
    }
    if (payload.text.len == 0) {
        _ = c.close(fd);
        return;
    }
    transfers.enqueueWrite(seat.wl, fd, payload) catch |err| {
        _ = c.close(fd);
        switch (err) {
            // The recipient supplies the fd; it need not be a pollable pipe.
            error.WaylandEpoll, error.ClipboardWriteLimit => std.log.warn("Cannot write clipboard stream: {t}", .{err}),
            else => seat.wl.fail(err),
        }
    };
}

const PipeId = struct {
    dev: @FieldType(c.struct_stat, "st_dev"),
    ino: @FieldType(c.struct_stat, "st_ino"),

    fn get(fd: c_int) !PipeId {
        var stat: c.struct_stat = undefined;
        if (c.fstat(fd, &stat) < 0) return error.ClipboardPipe;
        return .{ .dev = stat.st_dev, .ino = stat.st_ino };
    }
};

// After the copy barrier the offer alone cannot tell us who owns the
// selection. A compositor forwarding our own receive pipe back in send
// identifies both the exact request and its source generation. Compare
// live pipe endpoints, never fd numbers or advertised MIME strings.
fn loopback(self: *Clipboard, fd: c_int) !?usize {
    var writer: ?PipeId = null;
    for (self.reads.items, 0..) |*request, i| {
        if (request.watch.fd < 0 or request.local != null) continue;
        // A burst of sends can encounter the same stalled reader many
        // times. Its live pipe identity can't change before we close it.
        if (writer == null) writer = try PipeId.get(fd);
        if (request.pipe_id == null) request.pipe_id = try PipeId.get(request.watch.fd);
        if (std.meta.eql(writer.?, request.pipe_id.?)) return i;
    }
    return null;
}

fn snapshotWatch(wl: *Wayland) !Wayland.Watch {
    const fd = c.eventfd(1, c.EFD_NONBLOCK | c.EFD_CLOEXEC);
    if (fd < 0) return error.ClipboardEvent;
    errdefer _ = c.close(fd);
    return wl.watch(fd, c.EPOLLIN);
}

fn forward(self: *Clipboard, wl: *Wayland, i: usize, payload: *Payload) !void {
    const request = &self.reads.items[i];
    // A bridge can prepend bytes before passing the pipe on. Reserve the
    // whole response now, whether or not EPOLLIN already ran. Sending the
    // suffix through our writer queue could deliver just the prefix if the
    // queue is full or the write times out.
    const pending = try request.queued();
    const received = request.bytes.items.len;
    if ((received == 0 and pending == 0 and payload.text.len == 0) or !self.fits(payload, received, pending)) {
        const window = request.window;
        self.discard(i);
        self.drain(window, .paste);
        self.stopIfIdle();
        return;
    }
    if (pending == 0) try request.wakeSnapshot(wl);
    self.reserve(request, payload, pending);
}

fn enqueueWrite(self: *Clipboard, wl: *Wayland, fd: c_int, payload: *Payload) !void {
    var request: Send = .{ .watch = .{ .fd = fd }, .payload = payload };
    errdefer request.closePrivate();
    // Only an atomic pipe write may precede registration. A larger write
    // can expose a truncated selection if adding the watch then fails.
    // Leave streaming writes to EPOLLOUT rather than pumping a whole burst
    // of large recipients inside the Wayland dispatch.
    if (payload.text.len <= read_block and c.fcntl(fd, c.F_GETPIPE_SZ) >= 0 and request.pump()) {
        request.closePrivate();
        _ = c.close(fd);
        return;
    }
    // An atomic send needs neither a queue slot nor a pin. A stalled
    // recipient of an old copy must not block a new, ready recipient.
    // Charge each distinct queued payload once, allowing a large one alone.
    if (self.writes.items.len == max_transfers) return error.ClipboardWriteLimit;
    if (payload.writers == 0 and self.pinned != 0 and payload.text.len > max_bytes -| self.pinned) return error.ClipboardWriteLimit;
    try self.writes.ensureUnusedCapacity(alloc, 1);
    try self.ensureWatchdog(wl);
    errdefer self.stopIfIdle();
    request.watch = try wl.watch(fd, c.EPOLLOUT);
    if (payload.writers == 0) self.pinned += payload.text.len;
    payload.writers += 1;
    self.writes.appendAssumeCapacity(request);
}

const Send = struct {
    watch: Wayland.Watch,
    payload: *Payload,
    offset: usize = 0,
    private_fd: c_int = -1,
    active: bool = true,

    // Before Linux 6.4, and for pipes reopened through procfs even on
    // newer kernels, the file lacks FMODE_NOWAIT. Reopen only a writable
    // pipe: unlike dup this gives us independent status flags. Keep the
    // original epoll registration (both writers share the pipe waitqueue).
    fn privateWriter(fd: c_int) !c_int {
        if (c.fcntl(fd, c.F_GETPIPE_SZ) < 0) return error.NotClipboardPipe;
        const flags = c.fcntl(fd, c.F_GETFL);
        if (flags < 0 or flags & c.O_ACCMODE == c.O_RDONLY) return error.InvalidClipboardWriter;
        var buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
        const writer = c.open(path.ptr, c.O_WRONLY | c.O_CLOEXEC | c.O_NONBLOCK);
        if (writer < 0) return error.ReopenClipboardPipe;
        errdefer _ = c.close(writer);
        // Packet mode can be enabled on a pipe with F_SETFL, not open.
        if (flags & c.O_DIRECT != 0 and c.fcntl(writer, c.F_SETFL, @as(c_int, c.O_DIRECT | c.O_NONBLOCK)) < 0) return error.ClipboardFlags;
        return writer;
    }

    fn closePrivate(self: Send) void {
        if (self.private_fd >= 0) _ = c.close(self.private_fd);
    }

    fn deinit(self: Send, clipboard: *Clipboard) void {
        // Another process may retain a duplicate of the same open file
        // description. Closing our fd alone wouldn't remove the watch.
        if (c.epoll_ctl(clipboard.epfd, c.EPOLL_CTL_DEL, self.watch.fd, null) < 0) std.log.warn("Clipboard epoll removal failed: {d}", .{c.__errno_location().*});
        self.closePrivate();
        _ = c.close(self.watch.fd);
        self.payload.writers -= 1;
        if (self.payload.writers == 0) {
            clipboard.pinned -= self.payload.text.len;
            self.payload.destroyIfUnused();
        }
    }

    fn pump(self: *Send) bool {
        const text = self.payload.text;
        // A short nonblocking pipe write consumed the available space.
        // Level-triggered EPOLLOUT will resume this transfer; don't issue
        // another immediate write just to hit EAGAIN on the UI thread.
        const bytes = text[self.offset..@min(self.offset + io_budget, text.len)];
        // SCM_RIGHTS shares file status flags with the recipient. Even if
        // we set O_NONBLOCK, a duplicate can clear it during a large write.
        // Use per-operation NOWAIT wherever supported.
        const linux = std.os.linux;
        const vec = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
        while (true) {
            const n = if (self.private_fd >= 0)
                linux.write(self.private_fd, bytes.ptr, bytes.len)
            else
                linux.pwritev2(self.watch.fd, &vec, 1, -1, linux.RWF.NOWAIT);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return false,
                .PIPE => return true, // Recipient changed its mind.
                .OPNOTSUPP, .NOSYS => |err| {
                    if (self.private_fd >= 0) {
                        std.log.warn("Clipboard write failed: {t}", .{err});
                        return true;
                    }
                    self.private_fd = privateWriter(self.watch.fd) catch |reason| {
                        std.log.warn("Clipboard NOWAIT unavailable ({t}): {t}", .{ err, reason });
                        return true;
                    };
                    continue;
                },
                else => |err| {
                    std.log.warn("Clipboard write failed: {t}", .{err});
                    return true;
                },
            }
            if (n == 0) return true;
            self.offset += n;
            self.active = true;
            return self.offset == text.len;
        }
    }
};

const Offer = struct {
    proxy: ?*c.struct_wl_data_offer = null,
    priority: u8 = 0,
    mime: union(enum) { short: [inline_size]u8, long: [:0]u8 } = .{ .short = undefined },

    const inline_size = 32;

    fn mimeName(self: *const Offer) [*:0]const u8 {
        return switch (self.mime) {
            .short => |*s| @ptrCast(s),
            .long => |s| s.ptr,
        };
    }

    // RFC 2045 parameters use RFC 822 comments as whitespace. In particular,
    // "charset (label) = latin1" must not turn into a charset-less fallback.
    fn skipSpace(input: []const u8) ?[]const u8 {
        var rest = std.mem.trimStart(u8, input, " \t");
        while (rest.len != 0 and rest[0] == '(') {
            var depth: usize = 1;
            var i: usize = 1;
            while (i < rest.len and depth != 0) : (i += 1) switch (rest[i]) {
                '(' => depth += 1,
                ')' => depth -= 1,
                '\\' => i += 1,
                else => {},
            };
            if (depth != 0) return null;
            rest = std.mem.trimStart(u8, rest[i..], " \t");
        }
        return rest;
    }

    fn token(input: []const u8) []const u8 {
        for (input, 0..) |byte, i| switch (byte) {
            0...32, 127...255, '(', ')', '<', '>', '@', ',', ';', ':', '\\', '"', '/', '[', ']', '?', '=' => return input[0..i],
            else => {},
        };
        return input;
    }

    fn plainPriority(name: []const u8) u8 {
        // Keep the common target cheap, but allow the same RFC 822
        // whitespace around the type separator as around parameters.
        if (std.mem.eql(u8, name, plain)) return 1;
        const media = skipSpace(name) orelse return 0;
        if (!std.ascii.startsWithIgnoreCase(media, "text")) return 0;
        const separator = skipSpace(media["text".len..]) orelse return 0;
        if (separator.len == 0 or separator[0] != '/') return 0;
        const subtype = skipSpace(separator[1..]) orelse return 0;
        if (!std.ascii.startsWithIgnoreCase(subtype, "plain")) return 0;
        var params = skipSpace(subtype["plain".len..]) orelse return 0;
        var charset: ?u8 = null;
        while (params.len != 0) {
            if (params[0] != ';') return 0;
            params = skipSpace(params[1..]) orelse return 0;
            const key = token(params);
            // RFC 2231 can encode or split the charset itself. We can't
            // assume the ASCII default or trust a second, plain charset
            // when a source also supplies an extended one.
            if (key.len == 0 or std.ascii.startsWithIgnoreCase(key, "charset*")) return 0;
            params = skipSpace(params[key.len..]) orelse return 0;
            if (params.len == 0 or params[0] != '=') return 0;
            params = skipSpace(params[1..]) orelse return 0;
            if (params.len == 0) return 0;
            const encoding = std.ascii.eqlIgnoreCase(key, "charset");
            // Decode quoted pairs only for a charset. The other parameters
            // can be arbitrarily long; neither path changes the wire spelling.
            var decoded: ["us-ascii".len]u8 = undefined;
            const value = if (params[0] == '"') quoted: {
                var end: usize = 1;
                var len: usize = 0;
                while (end < params.len and params[end] != '"') : (end += 1) {
                    if (params[end] == '\\') {
                        end += 1;
                        if (end == params.len) return 0;
                    }
                    if (encoding) {
                        if (len == decoded.len) return 0;
                        decoded[len] = params[end];
                        len += 1;
                    }
                }
                if (end == params.len) return 0;
                params = params[end + 1 ..];
                break :quoted decoded[0..len];
            } else unquoted: {
                const text = token(params);
                if (text.len == 0) return 0;
                params = params[text.len..];
                break :unquoted text;
            };
            params = skipSpace(params) orelse return 0;
            if (!encoding) continue;
            if (charset != null) return 0;
            charset = if (std.ascii.eqlIgnoreCase(value, "utf-8") or std.ascii.eqlIgnoreCase(value, "utf8")) 3 else if (std.ascii.eqlIgnoreCase(value, "us-ascii")) 1 else return 0;
        }
        // Unrelated parameters leave the US-ASCII default (RFC 6657 §4).
        return charset orelse 1;
    }

    fn consider(self: *Offer, name: []const u8) !void {
        // Some sources offer multiple spellings but serve only the canonical
        // target. Once UTF-8 is known, only that exact name can improve it.
        const priority: u8 = if (std.mem.eql(u8, name, utf8)) 4 else blk: {
            if (self.priority >= 3) return;
            break :blk if (std.mem.eql(u8, name, bridge)) 2 else plainPriority(name);
        };
        if (priority <= self.priority) return;
        // Echo the exact offer even when replacing a long fallback with
        // a short bridge target. Allocate before retiring the old spelling.
        const owned = if (name.len >= inline_size) try alloc.dupeSentinel(u8, name, 0) else null;
        if (self.mime == .long) alloc.free(self.mime.long);
        if (owned) |bytes| {
            self.mime = .{ .long = bytes };
        } else {
            self.mime = .{ .short = undefined };
            @memcpy(self.mime.short[0..name.len], name);
            self.mime.short[name.len] = 0;
        }
        self.priority = priority;
    }

    fn deinit(self: *Offer) void {
        if (self.proxy) |proxy| c.wl_data_offer_destroy(proxy);
        if (self.mime == .long) alloc.free(self.mime.long);
        self.* = .{};
    }
};

const device_listener: c.struct_wl_data_device_listener = .{
    .data_offer = dataOffer,
    .enter = dragEnter,
    .leave = dragEnd,
    .motion = dragMotion,
    .drop = dragEnd,
    .selection = selectionChanged,
};
const offer_listener: c.struct_wl_data_offer_listener = .{ .offer = offerType, .source_actions = offerAction, .action = offerAction };

fn dataOffer(data: ?*anyopaque, _: ?*c.struct_wl_data_device, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.clipboard;
    if (self.pending.proxy != null) self.earlier.append(alloc, self.pending) catch |err| {
        c.wl_data_offer_destroy(proxy);
        return seat.wl.fail(err);
    };
    self.pending = .{ .proxy = proxy };
    Wayland.listen(c.wl_data_offer_add_listener(proxy, &offer_listener, seat)) catch |err| {
        self.pending.deinit();
        seat.wl.fail(err);
    };
}

fn offerType(data: ?*anyopaque, proxy: ?*c.struct_wl_data_offer, mime: [*c]const u8) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.clipboard;
    const offer = if (self.pending.proxy == proxy) &self.pending else if (self.selection.proxy == proxy) &self.selection else for (self.earlier.items) |*earlier| {
        if (earlier.proxy == proxy) break earlier;
    } else return; // MIME types on a declined drag are irrelevant.
    if (offer.priority != 4) offer.consider(std.mem.span(mime)) catch |err| seat.wl.fail(err);
}

fn selectionChanged(data: ?*anyopaque, _: ?*c.struct_wl_data_device, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.clipboard;
    self.selection.deinit();
    if (proxy) |offer| self.selection = self.takeOffer(offer) orelse return seat.wl.fail(error.UnknownWaylandDataOffer);
}

// An unrequested drop must never be treated as terminal input. Decline the
// offer on enter and dispose it on leave, independently of the clipboard.
fn dragEnter(data: ?*anyopaque, _: ?*c.struct_wl_data_device, serial: u32, _: ?*c.struct_wl_surface, _: i32, _: i32, proxy: ?*c.struct_wl_data_offer) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.clipboard;
    self.releaseDrag();
    const offer = proxy orelse return;
    var pending = self.takeOffer(offer) orelse return seat.wl.fail(error.UnknownWaylandDataOffer);
    self.drag = offer;
    pending.proxy = null;
    pending.deinit();
    c.wl_data_offer_accept(offer, serial, null);
}

fn dragMotion(_: ?*anyopaque, _: ?*c.struct_wl_data_device, _: u32, _: i32, _: i32) callconv(.c) void {}
fn offerAction(_: ?*anyopaque, _: ?*c.struct_wl_data_offer, _: u32) callconv(.c) void {}

fn dragEnd(data: ?*anyopaque, _: ?*c.struct_wl_data_device) callconv(.c) void {
    Seat.from(data).clipboard.releaseDrag();
}

fn fits(self: *const Clipboard, payload: *const Payload, received: usize, pending: usize) bool {
    const room = @min(Wayland.max_paste - received, max_bytes - self.buffered);
    if (pending <= room and payload.text.len <= room - pending) return true;
    std.log.warn("Clipboard exceeds the pending paste limit; paste cancelled", .{});
    return false;
}

fn reserve(self: *Clipboard, request: *Receive, payload: *Payload, pending: usize) void {
    payload.readers += 1;
    self.buffered += pending + payload.text.len;
    request.prefix_len = request.bytes.items.len + pending;
    request.local = payload;
}

pub fn paste(self: *Clipboard, window: *Wayland.Window, device: *const Device) !void {
    const offer = &device.selection;
    const latest = if (device.sources.last) |node| Payload.fromNode(node) else null;
    // Copy and paste may share a single keyboard dispatch. Snapshot the
    // pending generation; after sync only the compositor's offer is valid.
    const local = if (latest != null and latest.?.barrier != null) latest else null;
    if (local == null and offer.priority == 0) return;
    if (self.reads.items.len == max_transfers) {
        std.log.warn("Too many pending clipboard transfers", .{});
        return;
    }
    if (local) |payload| if (payload.text.len == 0 or !self.fits(payload, 0, 0)) return;
    try self.reads.ensureUnusedCapacity(alloc, 1);
    // Reserve the complete local paste now. Never route it through a pipe:
    // unrelated slow readers can exhaust the writer budget, and a partial
    // self-transfer could otherwise run out of space behind a later paste.
    if (local) |payload| {
        const watch = try snapshotWatch(window.wl);
        const request = self.reads.addOneAssumeCapacity();
        request.* = .{ .watch = watch, .window = window };
        self.reserve(request, payload, 0);
        return;
    }
    try self.ensureWatchdog(window.wl);
    errdefer self.stopIfIdle();
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) return error.ClipboardPipe;
    errdefer _ = c.close(pipe[0]);
    errdefer _ = c.close(pipe[1]);
    // The receiver uses per-call nonblocking I/O. Leave both endpoints
    // alone: producers need not handle EAGAIN.
    const watch = try window.wl.watch(pipe[0], c.EPOLLIN);
    self.reads.appendAssumeCapacity(.{ .watch = watch, .window = window });
    c.wl_data_offer_receive(offer.proxy, offer.mimeName(), pipe[1]);
    _ = c.close(pipe[1]);
}

const Receive = struct {
    watch: Wayland.Watch,
    window: *Wayland.Window,
    bytes: std.ArrayList(u8) = .empty,
    local: ?*Payload = null,
    prefix_len: usize = 0,
    pipe_id: ?PipeId = null,
    active: bool = true,

    // After draining a bridge prefix we need persistent HUP, not just
    // readability. A compositor may be holding another writer open.
    fn wakeSnapshot(self: *Receive, wl: *Wayland) !void {
        if (try ready(self.watch.fd, 0)) return;
        const watch = try snapshotWatch(wl);
        _ = c.close(self.watch.fd);
        self.watch = watch;
    }

    fn deinit(self: *Receive) void {
        if (self.watch.fd >= 0) _ = c.close(self.watch.fd);
        if (self.local != null) self.releaseLocal();
        self.bytes.deinit(alloc);
    }

    fn releaseLocal(self: *Receive) void {
        const payload = self.local.?;
        self.local = null;
        payload.readers -= 1;
        payload.destroyIfUnused();
    }

    fn queued(self: *const Receive) !usize {
        var available: c_int = undefined;
        if (c.ioctl(self.watch.fd, c.FIONREAD, &available) < 0) return error.ClipboardPipe;
        return @intCast(available);
    }

    fn widenPipe(self: *const Receive) !void {
        // Only our receive end is ours to tune. Let a streaming producer
        // queue a dispatch worth of bytes between main-thread wakeups.
        const capacity = c.fcntl(self.watch.fd, c.F_GETPIPE_SZ);
        if (capacity < 0) return error.ClipboardPipe;
        if (capacity >= io_budget) return;
        if (c.fcntl(self.watch.fd, c.F_SETPIPE_SZ, @as(c_int, io_budget)) < 0) switch (c.__errno_location().*) {
            // Resource limits leave the original pipe usable.
            c.EPERM, c.ENOMEM, c.EBUSY => {},
            else => return error.ClipboardPipe,
        };
    }

    fn grow(self: *Receive, needed: usize, limit: usize) !void {
        // Keep streaming allocations aligned to whole pipe bursts. Once the
        // pipe widens, a dispatch needn't split reads at odd growth boundaries.
        const capacity = std.math.ceilPowerOfTwoAssert(usize, @max(read_block, needed));
        try self.bytes.ensureTotalCapacityPrecise(alloc, @min(capacity, limit));
    }

    // A producer can switch O_DIRECT on mid-stream. Even a PIPE_BUF
    // read loses a packet suffix if a plain prefix shares that read.
    // Linux vmsplice from a pipe copies into our buffer as a byte
    // stream, retaining the unread suffix and batching small packets.
    fn readInto(self: *const Receive, space: []u8) !?usize {
        const vec: c.struct_iovec = .{ .iov_base = @ptrCast(space.ptr), .iov_len = space.len };
        while (true) {
            const n = c.vmsplice(self.watch.fd, &vec, 1, c.SPLICE_F_NONBLOCK);
            if (n >= 0) return @intCast(n);
            switch (c.__errno_location().*) {
                c.EINTR => continue,
                c.EAGAIN => return null,
                else => |err| {
                    std.log.warn("Clipboard read failed: {d}", .{err});
                    return error.ClipboardPipe;
                },
            }
        }
    }

    fn pump(self: *Receive, buffered: *usize, tail: ?usize) !enum { waiting, complete, abort } {
        const start = self.bytes.items.len;
        if (self.local) |payload| {
            // Cancellation can leave us the sole owner even mid-copy. The
            // source still contains the whole snapshot, so discard any
            // partial copy and let the PTY take the original allocation.
            if (self.prefix_len == 0 and payload.seat == null and payload.writers == 0 and payload.readers == 1) {
                self.bytes.deinit(alloc);
                self.bytes = .fromOwnedSlice(@constCast(payload.text));
                self.local = null;
                alloc.destroy(payload);
                return .complete;
            }
            // Both eventfd readiness and pipe HUP persist across dispatches.
            // Give input a turn between chunks of a large snapshot.
            const total = self.prefix_len + payload.text.len;
            if (start <= self.prefix_len) try self.bytes.ensureTotalCapacityPrecise(alloc, @max(read_block, total));
            const end = @min(start + io_budget, total);
            if (start < self.prefix_len) {
                const space = self.bytes.allocatedSlice()[start..@min(end, self.prefix_len)];
                const count = (self.readInto(space) catch return .abort) orelse return .waiting;
                if (count == 0) return .abort;
                self.bytes.items.len += count;
                self.active = true;
                if (self.bytes.items.len < self.prefix_len) return .waiting;
                if (end < total) try self.wakeSnapshot(self.window.wl);
            }
            self.bytes.appendSliceAssumeCapacity(payload.text[self.bytes.items.len - self.prefix_len .. end - self.prefix_len]);
            if (end < total) return .waiting;
            self.releaseLocal();
            return .complete;
        }
        const limit = @min(Wayland.max_paste, start + (max_bytes - buffered.*));
        var budget: usize = io_budget;
        // HUP fixes the exact size. A producer can enlarge its pipe, so
        // don't reserve the entire unread tail ahead of the I/O budget.
        const closed = tail != null;
        const final = if (tail) |available| blk: {
            if (available == 0) return .complete;
            if (available > limit - start) {
                std.log.warn("Clipboard exceeds the pending paste limit; paste cancelled", .{});
                return .abort;
            }
            if (available > budget) {
                try self.grow(start + budget, start + available);
                break :blk false;
            }
            try self.bytes.ensureTotalCapacityPrecise(alloc, @min(limit, @max(read_block, start + available)));
            budget = available;
            break :blk true;
        } else false;
        while (budget > 0) {
            const len = self.bytes.items.len;
            // A retained or geometrically grown buffer can span all the
            // remaining admission room. Check before copying a whole final
            // burst, not only when we need to allocate more space.
            if (!closed and len < limit and (len == self.bytes.capacity or limit - len <= budget)) {
                const available = try self.queued();
                // With no HUP and nothing queued, a one-byte probe only
                // races the producer. Level-triggered epoll reports new data
                // or EOF even if it arrives before we return to the loop.
                if (available == 0) return .waiting;
                // The producer may still be open, but these bytes already
                // make the paste too large. Don't allocate and copy a prefix
                // just to discard it on the subsequent one-byte probe.
                if (available > limit - len) {
                    std.log.warn("Clipboard exceeds the pending paste limit; paste cancelled", .{});
                    return .abort;
                }
                if (available > self.bytes.capacity - len) try self.grow(len + @min(budget, available), limit);
                if (self.bytes.capacity - len == available) budget = @min(budget, available);
            }
            // Only at the exact limit do we need to distinguish EOF from
            // an additional byte without allocating space for that byte.
            var probe: [1]u8 = undefined;
            const end = @min(limit, len + budget, self.bytes.capacity);
            const space = if (end == len) &probe else self.bytes.allocatedSlice()[len..end];
            const count = (self.readInto(space) catch return .abort) orelse return .waiting;
            if (count == 0) return .complete;
            if (len == limit) {
                std.log.warn("Clipboard exceeds the pending paste limit; paste cancelled", .{});
                return .abort;
            }
            self.bytes.items.len += count;
            buffered.* += count;
            const streaming = 64 * 1024;
            if (!closed and len < streaming and self.bytes.items.len >= streaming) try self.widenPipe();
            self.active = true;
            // A short read usually drained an open pipe. Don't immediately
            // probe for EAGAIN or chase a producer one tiny write at a time.
            // Level-triggered epoll reports both refills and a raced close.
            if (!closed and count < space.len) return .waiting;
            budget -= count;
        }
        return if (final) .complete else .waiting;
    }
};

pub fn cancel(self: *Clipboard, window: *Wayland.Window) void {
    if (self.reads.items.len == 0) return;
    self.drain(window, .discard);
    self.stopIfIdle();
}

fn finishBytes(self: *Clipboard, bytes: *std.ArrayList(u8), window: ?*Wayland.Window) void {
    self.buffered -= bytes.items.len;
    // The event handler may move the allocation into the PTY queue.
    if (window) |win| win.emit(.{ .paste = bytes });
    if (self.spare.capacity == 0 and bytes.capacity == read_block) {
        bytes.clearRetainingCapacity();
        self.spare = bytes.*;
    } else bytes.deinit(alloc);
}

fn abortRead(self: *Clipboard, request: *Receive) void {
    _ = c.close(request.watch.fd);
    if (request.local) |payload| {
        // finishBytes refunds the part already copied; cancellation must
        // also release the remainder of the snapshot's reservation.
        self.buffered -= request.prefix_len + payload.text.len - request.bytes.items.len;
        request.releaseLocal();
    }
}

fn discard(self: *Clipboard, i: usize) void {
    var request = self.reads.orderedRemove(i);
    self.abortRead(&request);
    self.finishBytes(&request.bytes, null);
}

fn drain(self: *Clipboard, window: *Wayland.Window, comptime disposition: enum { discard, paste }) void {
    // A single slow source can unblock a whole burst of later pastes. Move
    // only the list descriptors, compact other windows' requests once, and
    // remove the completed reads before handing ownership to the callback.
    var indexes: [max_transfers]usize = undefined;
    var ready_bytes: [max_transfers]std.ArrayList(u8) = undefined;
    var count: usize = 0;
    for (self.reads.items, 0..) |*request, i| {
        if (request.window != window) continue;
        if (request.watch.fd >= 0) {
            if (disposition == .paste) break;
            self.abortRead(request);
        }
        indexes[count] = i;
        ready_bytes[count] = request.bytes;
        count += 1;
    }
    self.reads.orderedRemoveMany(indexes[0..count]);
    for (ready_bytes[0..count]) |*bytes| self.finishBytes(bytes, if (disposition == .paste) window else null);
}

pub fn dispatch(self: *Clipboard, token: u64, events: u32) !bool {
    if (token == self.watchdog.token()) {
        try self.expire();
        return true;
    }
    // Read and write watches are disjoint. A streaming paste need not
    // search all the stalled consumers of our outgoing selection.
    if (events & c.EPOLLIN == 0) {
        for (self.writes.items, 0..) |*request, i| {
            if (request.watch.token() != token) continue;
            // A pipe without readers reports ERR, sometimes alongside OUT.
            if (events & (c.EPOLLERR | c.EPOLLHUP) != 0 or request.pump()) self.writes.swapRemove(i).deinit(self);
            self.stopIfIdle();
            return true;
        }
        if (events & c.EPOLLOUT != 0) return false;
    }
    for (self.reads.items, 0..) |*request, i| {
        if (request.watch.token() != token) continue;
        const window = request.window;
        // Linux pipe_poll samples the ring and writer count separately. A
        // final write and close between those loads can report HUP without
        // IN. Measure the tail even on a lone hangup. A forwarded paste
        // owns a snapshot instead (its watch can even be an eventfd).
        const tail = if (request.local) |payload| request.prefix_len + payload.text.len else if (events & c.EPOLLHUP != 0) try request.queued() else null;
        // Don't realloc the reusable short-paste buffer into a large one
        // that will immediately leave with the PTY queue.
        if (request.bytes.capacity == 0 and self.spare.capacity != 0 and (tail orelse 0) <= read_block) {
            std.mem.swap(std.ArrayList(u8), &request.bytes, &self.spare);
        }
        const result = try request.pump(&self.buffered, tail);
        if (result == .waiting) return true;
        // An empty transfer has no ordering effect. Never let it consume a
        // slot (or the spare buffer) behind a slow, unrelated producer.
        if (result == .abort or request.bytes.items.len == 0) {
            self.discard(i);
            if (self.reads.items.len != 0) self.drain(window, .paste);
        } else if (self.reads.items.len == 1) {
            // No ordering barrier or list compaction on the common path.
            var finished = self.reads.pop().?;
            _ = c.close(finished.watch.fd);
            self.finishBytes(&finished.bytes, window);
        } else {
            _ = c.close(request.watch.fd);
            request.watch = .{};
            self.drain(window, .paste);
        }
        self.stopIfIdle();
        return true;
    }
    return false;
}

// Reuse one epoll registration across successive pastes. Disarming the
// timer when the last pipe closes also clears any unread expirations.
fn ensureWatchdog(self: *Clipboard, wl: *Wayland) !void {
    if (self.watchdog_armed) return;
    if (self.watchdog.fd < 0) {
        const timer = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_NONBLOCK | c.TFD_CLOEXEC);
        if (timer < 0) return error.ClipboardTimer;
        errdefer _ = c.close(timer);
        self.watchdog = try wl.watch(timer, c.EPOLLIN);
        self.epfd = wl.epfd;
    }
    const spec: c.struct_itimerspec = .{ .it_interval = .{ .tv_sec = 15 }, .it_value = .{ .tv_sec = 15 } };
    if (c.timerfd_settime(self.watchdog.fd, 0, &spec, null) < 0) return error.ClipboardTimer;
    self.watchdog_armed = true;
}

fn stopIfIdle(self: *Clipboard) void {
    if (!self.watchdog_armed or self.reads.items.len != 0 or self.writes.items.len != 0) return;
    self.watchdog_armed = false;
    if (c.timerfd_settime(self.watchdog.fd, 0, &.{}, null) < 0) {
        std.log.warn("Clipboard watchdog disarm failed: {d}", .{c.__errno_location().*});
        _ = c.close(self.watchdog.fd);
        self.watchdog = .{};
    }
}

// epoll may return the watchdog before a pipe that became ready in the
// same batch. Probe only otherwise-expired transfers, including HUP/EOF,
// and leave their bounded I/O to the normal dispatch path.
fn ready(fd: c_int, events: i16) !bool {
    var p: std.c.pollfd = .{ .fd = fd, .events = events };
    while (true) {
        const n = std.c.poll(@ptrCast(&p), 1, 0);
        if (n >= 0) return n != 0;
        if (c.__errno_location().* != c.EINTR) return error.ClipboardPoll;
    }
}

fn expire(self: *Clipboard) !void {
    var ticks: u64 = undefined;
    if (c.read(self.watchdog.fd, &ticks, @sizeOf(u64)) < 0) switch (c.__errno_location().*) {
        c.EAGAIN, c.EINTR => return,
        else => return error.ClipboardTimer,
    };
    var i: usize = 0;
    while (i < self.writes.items.len) {
        const request = &self.writes.items[i];
        if (request.active or try ready(request.watch.fd, std.c.POLL.OUT)) {
            request.active = false;
            i += 1;
        } else self.writes.swapRemove(i).deinit(self);
    }
    i = 0;
    while (i < self.reads.items.len) {
        const request = &self.reads.items[i];
        if (request.watch.fd < 0 or request.active or try ready(request.watch.fd, std.c.POLL.IN)) {
            request.active = false;
            i += 1;
        } else {
            const window = request.window;
            std.log.warn("Clipboard source stopped responding; paste cancelled", .{});
            self.discard(i);
            self.drain(window, .paste);
        }
    }
    self.stopIfIdle();
}

test "a watchdog tick queued before the last clipboard bytes cannot discard a paste" {
    const Receiver = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const delivered: *bool = @ptrCast(user);
            try std.testing.expectEqualStrings("complete", ev.paste.items);
            delivered.* = true;
        }
    };
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    var delivered = false;
    var win: Wayland.Window = .{ .wl = &wl, .user = &delivered, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    try clipboard.ensureWatchdog(&wl);
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    const watch: Wayland.Watch = .{ .fd = pipe[0] };
    clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win, .active = false });
    {
        defer _ = c.close(pipe[1]);
        if (c.timerfd_settime(clipboard.watchdog.fd, c.TFD_TIMER_ABSTIME, &.{ .it_value = .{ .tv_nsec = 1 } }, null) < 0) return error.ClipboardTimer;
        var event: c.struct_epoll_event = undefined;
        try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 1000));
        try std.testing.expectEqual(8, c.write(pipe[1], "complete", 8));
    }
    try wl.dispatch(clipboard.watchdog.token(), c.EPOLLIN);
    try wl.dispatch(watch.token(), c.EPOLLIN | c.EPOLLHUP);
    if (wl.failure) |err| return err;
    try std.testing.expect(delivered);
}

test "an idle watchdog cannot time out a new paste on a stale epoll event" {
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    var win: Wayland.Window = undefined;
    try clipboard.ensureWatchdog(&wl);
    if (c.timerfd_settime(clipboard.watchdog.fd, c.TFD_TIMER_ABSTIME, &.{ .it_value = .{ .tv_nsec = 1 } }, null) < 0) return error.ClipboardTimer;
    var stale: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &stale, 1, 1000));
    clipboard.stopIfIdle();
    try clipboard.ensureWatchdog(&wl);
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[1]);
    clipboard.reads.appendAssumeCapacity(.{ .watch = .{ .fd = pipe[0] }, .window = &win, .active = false });
    try wl.dispatch(stale.data.u64, stale.events);
    try std.testing.expectEqual(1, clipboard.reads.items.len);
    // The real expiration still retires the stalled source.
    if (c.timerfd_settime(clipboard.watchdog.fd, c.TFD_TIMER_ABSTIME, &.{ .it_value = .{ .tv_nsec = 1 } }, null) < 0) return error.ClipboardTimer;
    var tick: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &tick, 1, 1000));
    try wl.dispatch(tick.data.u64, tick.events);
    try std.testing.expectEqual(0, clipboard.reads.items.len);
}

test "a queued hangup cannot truncate a paste reusing the same descriptor" {
    const Receiver = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const delivered: *bool = @ptrCast(user);
            try std.testing.expect(!delivered.*);
            try std.testing.expectEqualStrings("complete", ev.paste.items);
            delivered.* = true;
        }
    };
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    defer wl.transfers.deinit();
    var delivered = false;
    var win: Wayland.Window = .{ .wl = &wl, .user = &delivered, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    try wl.transfers.reads.ensureUnusedCapacity(alloc, 1);
    var event: c.struct_epoll_event = undefined;
    const writer = blk: {
        var old: [2]c_int = undefined;
        if (c.pipe2(&old, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        errdefer _ = c.close(old[0]);
        _ = c.close(old[1]);
        _ = try wl.watch(old[0], c.EPOLLIN);
        try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
        try std.testing.expect(event.data.fd == old[0] and event.events & c.EPOLLHUP != 0);

        var fresh: [2]c_int = undefined;
        if (c.pipe2(&fresh, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(fresh[0]);
        errdefer _ = c.close(fresh[1]);
        if (c.dup3(fresh[0], old[0], c.O_CLOEXEC) < 0) return error.ClipboardPipe;
        const watch = try wl.watch(old[0], c.EPOLLIN);
        wl.transfers.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
        break :blk fresh[1];
    };
    {
        defer _ = c.close(writer);
        try std.testing.expectEqual(3, c.write(writer, "com", 3));
        try wl.dispatch(event.data.u64, event.events);
        try std.testing.expect(!delivered and wl.transfers.buffered == 0);
        try std.testing.expectEqual(5, c.write(writer, "plete", 5));
    }
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
    try wl.dispatch(event.data.u64, event.events);
    if (wl.failure) |err| return err;
    try std.testing.expect(delivered);
}

test "a delayed drag and a simultaneous selection keep distinct MIME types and seat ownership" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = undefined, .xkb = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2 };
    defer a.clipboard.deinit();
    defer b.clipboard.deinit();
    const other: *c.struct_wl_data_offer = @ptrCast(c.wl_proxy_create(@ptrCast(display), &c.wl_data_offer_interface) orelse return error.WaylandDataOffer);
    dataOffer(&b, null, other);
    offerType(&b, other, bridge);
    selectionChanged(&b, null, other);
    for ([_]bool{ false, true }) |selection_first| {
        const drag: *c.struct_wl_data_offer = @ptrCast(c.wl_proxy_create(@ptrCast(display), &c.wl_data_offer_interface) orelse return error.WaylandDataOffer);
        const selection: *c.struct_wl_data_offer = @ptrCast(c.wl_proxy_create(@ptrCast(display), &c.wl_data_offer_interface) orelse return error.WaylandDataOffer);
        dataOffer(&a, null, drag);
        offerType(&a, drag, "text/plain; charset=utf-8; format=flowed");
        dataOffer(&a, null, selection);
        offerType(&a, selection, plain);
        if (selection_first) selectionChanged(&a, null, selection);
        dragEnter(&a, null, 1, null, 0, 0, drag);
        if (!selection_first) selectionChanged(&a, null, selection);
        if (wl.failure) |err| return err;
        try std.testing.expect(a.clipboard.drag == drag);
        dragEnd(&a, null);
        try std.testing.expect(a.clipboard.selection.proxy == selection);
        try std.testing.expectEqualStrings(plain, std.mem.span(a.clipboard.selection.mimeName()));
        selectionChanged(&a, null, null);
        try std.testing.expect(b.clipboard.selection.proxy == other);
        try std.testing.expectEqualStrings(bridge, std.mem.span(b.clipboard.selection.mimeName()));
    }
}

test "prefer explicit UTF-8 and echo MIME spelling exactly" {
    var offer: Offer = .{};
    defer offer.deinit();
    try offer.consider(plain);
    try offer.consider("text/plain; charset=UTF-8");
    try offer.consider(plain);
    try offer.consider("text/plain;charset=iso-8859-1");
    try std.testing.expectEqualStrings("text/plain; charset=UTF-8", std.mem.span(offer.mimeName()));
}

test "canonical UTF-8 wins over a differently spelled alias in either offer order" {
    for ([_]bool{ false, true }) |canonical_first| {
        var offer: Offer = .{};
        defer offer.deinit();
        if (canonical_first) try offer.consider(utf8);
        try offer.consider("text/plain;charset=UTF-8");
        if (!canonical_first) try offer.consider(utf8);
        try std.testing.expectEqualStrings(utf8, std.mem.span(offer.mimeName()));
    }
}

test "MIME comments cannot hide an encoding and quoted pairs preserve the offered target" {
    var offer: Offer = .{};
    defer offer.deinit();
    try offer.consider("text/plain; charset (label) = iso-8859-1");
    try offer.consider("text/plain; format=fixed charset=latin1");
    try offer.consider("text/plain; charset=utf8; (label) charset=latin1");
    try offer.consider("text/plain; charset=utf8 (missing end");
    try std.testing.expectEqual(0, offer.priority);
    try offer.consider(bridge);
    const spelling =
        \\Text/Plain (name); Charset=(nested (a\)b))"UT\F-\8" (selection)
    ;
    try offer.consider(spelling);
    try std.testing.expectEqualStrings(spelling, std.mem.span(offer.mimeName()));
}

test "extended charsets cannot displace a usable clipboard target" {
    var offer: Offer = .{};
    defer offer.deinit();
    try offer.consider("text/plain; Charset*=us-ascii''iso-8859-1");
    try offer.consider("text/plain; charset*0=iso-; charset*1=8859-1");
    try std.testing.expectEqual(0, offer.priority);
    try offer.consider(bridge);
    try offer.consider("text/plain; charset=utf-8; charset*0*=us-ascii''latin1");
    try std.testing.expectEqualStrings(bridge, std.mem.span(offer.mimeName()));
    const name = " (label) TEXT (type) /\tPlain; title*=utf-8''title; Charset=UTF-8";
    try offer.consider(name);
    try std.testing.expectEqualStrings(name, std.mem.span(offer.mimeName()));
}

test "UTF-8 bridge targets and quoted charsets beat ambiguous plain text" {
    var offer: Offer = .{};
    defer offer.deinit();
    try offer.consider("text/plain;charset=iso-8859-1");
    try offer.consider("text/html;charset=utf-8");
    try offer.consider("text/plain; charset=\"utf-8\"; charset=ascii");
    try std.testing.expectEqual(0, offer.priority);
    try offer.consider(plain);
    try offer.consider("UTF8_STRING");
    try offer.consider(plain);
    try std.testing.expectEqualStrings("UTF8_STRING", std.mem.span(offer.mimeName()));
    const quoted = "Text/Plain;\tCharset=\"UTF-8\"";
    try offer.consider(quoted);
    try offer.consider("UTF8_STRING");
    try std.testing.expectEqualStrings(quoted, std.mem.span(offer.mimeName()));
}

test "plain text parameters preserve ASCII fallback until an explicit UTF-8 offer arrives" {
    for ([_][]const u8{ "Text/Plain; format=fixed; description=selection", "text/plain; charset=US-ASCII; format=fixed" }) |spelling| {
        var offer: Offer = .{};
        defer offer.deinit();
        try offer.consider("text/plain; charset=us-ascii; charset=utf8");
        try offer.consider("text/plain; format=fixed; charset=iso-8859-1");
        try std.testing.expectEqual(0, offer.priority);
        try offer.consider(spelling);
        try std.testing.expectEqualStrings(spelling, std.mem.span(offer.mimeName()));
        try offer.consider("UTF8_STRING");
        try std.testing.expectEqualStrings("UTF8_STRING", std.mem.span(offer.mimeName()));
        try offer.consider(utf8);
        try std.testing.expectEqualStrings(utf8, std.mem.span(offer.mimeName()));
    }
}

test "an explicit UTF-8 clipboard charset can follow other plain text parameters" {
    var offer: Offer = .{};
    defer offer.deinit();
    try offer.consider("text/plain;format=fixed;charset=latin1");
    try offer.consider("text/plain;charset=utf8;format=fixed;charset=latin1");
    try std.testing.expectEqual(0, offer.priority);
    try offer.consider(plain);
    const advertised = "Text/Plain; format=fixed; Charset = \"UTF8\"";
    try offer.consider(advertised);
    try std.testing.expectEqualStrings(advertised, std.mem.span(offer.mimeName()));
}

test "long UTF-8 offers preserve quoted extension delimiters and cannot hide duplicate charsets" {
    var offer: Offer = .{};
    defer offer.deinit();
    const spelling =
        \\text/plain; description="a long label; charset=latin1; with \"quotes\""; charset="UTF-8"
    ;
    try offer.consider(spelling ++ "; charset=latin1");
    try std.testing.expectEqual(0, offer.priority);
    try offer.consider("UTF8_STRING");
    try offer.consider(spelling);
    try std.testing.expectEqualStrings(spelling, std.mem.span(offer.mimeName()));
}

test "a backpressured clipboard stream preserves every byte through short writes and reads" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    var input: Receive = .{ .watch = .{ .fd = pipe[0] }, .window = undefined };
    defer input.deinit();
    const text = try alloc.alloc(u8, io_budget + 17);
    defer alloc.free(text);
    var payload: Payload = .{ .seat = null, .text = text };
    for (text, 0..) |*byte, i| byte.* = @truncate(i);
    var output: Send = .{ .watch = .{ .fd = pipe[1] }, .payload = &payload };
    var buffered: usize = 0;
    {
        defer _ = c.close(pipe[1]);
        defer output.closePrivate();
        try std.testing.expect(!output.pump());
        for (0..1024) |_| {
            try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
            if (output.pump()) break;
        } else return error.ClipboardStalled;
        // Drain the last refill while the producer is still open. A short
        // read is not EOF; closing it must give us a separate completion.
        try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
        try std.testing.expectEqual(text.len, buffered);
    }
    try std.testing.expectEqual(.complete, try input.pump(&buffered, null));
    try std.testing.expectEqualSlices(u8, text, input.bytes.items);
}

test "a bridge can read UTF8_STRING but cannot request a lossy legacy encoding" {
    var wl: Wayland = .{ .epfd = -1, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var payload: Payload = .{ .seat = &seat, .text = "東京" };
    defer wl.transfers.deinit();
    for ([_][:0]const u8{ "UTF8_STRING", "STRING" }, [_][]const u8{ payload.text, "" }) |mime, expected| {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(pipe[0]);
        send(&payload, null, mime.ptr, pipe[1]);
        if (wl.failure) |err| return err;
        var bytes: [16]u8 = undefined;
        try std.testing.expectEqual(@as(isize, @intCast(expected.len)), c.read(pipe[0], &bytes, bytes.len));
        try std.testing.expectEqualStrings(expected, bytes[0..expected.len]);
        try std.testing.expectEqual(0, c.read(pipe[0], &bytes, bytes.len));
    }
}

test "a queued send targets the original selection even after two newer copies" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    defer c.wl_registry_destroy(registry);
    const manager: *c.struct_wl_data_device_manager = @ptrCast(c.wl_registry_bind(registry, 1, &c.wl_data_device_manager_interface, 3) orelse return error.WaylandBind);
    defer c.wl_data_device_manager_destroy(manager);
    const proxy: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, 2, &c.wl_seat_interface, 5) orelse return error.WaylandBind);
    defer c.wl_seat_release(proxy);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = registry, .xkb = undefined, .data_manager = manager };
    defer wl.transfers.deinit();
    var seat: Seat = .{ .wl = &wl, .name = 2, .proxy = proxy };
    const device = &seat.clipboard;
    try device.init(&seat);
    defer device.deinit();
    const texts = [_][]const u8{ "first", "second", "last" };
    var sources: [texts.len]*c.struct_wl_data_source = undefined;
    for (texts, &sources) |text, *source| {
        seat.serial += 1;
        const owned = try alloc.dupe(u8, text);
        errdefer alloc.free(owned);
        try device.copy(&seat, owned);
        source.* = Payload.fromNode(device.sources.last.?).source.?;
    }
    // sync completes even if the compositor rejected the last serial. A
    // later send to the middle source still needs the selected bytes.
    const last = Payload.fromNode(device.sources.last.?);
    replaced(last, last.barrier, 0);
    try std.testing.expectEqual(3, device.source_count);
    for ([_]usize{ 1, 0, 2 }) |i| {
        const text = texts[i];
        const source = sources[i];
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(pipe[0]);
        const data = c.wl_data_source_get_user_data(source);
        send(data, source, utf8, pipe[1]);
        cancelled(data, source);
        if (wl.failure) |err| return err;
        var buf: [16]u8 = undefined;
        try std.testing.expectEqual(@as(isize, @intCast(text.len)), c.read(pipe[0], &buf, buf.len));
        try std.testing.expectEqualStrings(text, buf[0..text.len]);
        try std.testing.expectEqual(0, c.read(pipe[0], &buf, buf.len));
    }
    try std.testing.expect(device.sources.first == null and device.sources.last == null);
    try std.testing.expectEqual(0, device.source_bytes);
    try std.testing.expectEqual(0, device.source_count);
}

test "copy then paste before a selection echo uses the right generation in request order" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            try std.testing.expectEqualStrings(if (self.count == 0) "first" else "second", ev.paste.items);
            self.count += 1;
        }
    };
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    defer c.wl_registry_destroy(registry);
    const manager: *c.struct_wl_data_device_manager = @ptrCast(c.wl_registry_bind(registry, 1, &c.wl_data_device_manager_interface, 3) orelse return error.WaylandBind);
    defer c.wl_data_device_manager_destroy(manager);
    const proxy: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, 2, &c.wl_seat_interface, 5) orelse return error.WaylandBind);
    defer c.wl_seat_release(proxy);
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = ep, .registry = registry, .xkb = undefined, .data_manager = manager };
    defer wl.transfers.deinit();
    var seat: Seat = .{ .wl = &wl, .name = 2, .proxy = proxy };
    const device = &seat.clipboard;
    try device.init(&seat);
    defer device.deinit();
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .seat = &seat };
    for ([_][]const u8{ "first", "second" }) |text| {
        seat.serial += 1;
        const owned = try alloc.dupe(u8, text);
        win.copy(owned) catch |err| {
            alloc.free(owned);
            return err;
        };
        try win.paste();
    }
    try std.testing.expectEqual(2, wl.transfers.reads.items.len);
    const latest = Payload.fromNode(device.sources.last.?);
    replaced(latest, latest.barrier, 0);
    // No compositor offer after sync: do not keep pasting a local shadow.
    try win.paste();
    try std.testing.expectEqual(2, wl.transfers.reads.items.len);
    var events: [2]c.struct_epoll_event = undefined;
    try std.testing.expectEqual(2, c.epoll_wait(ep, &events, events.len, 0));
    const first = wl.transfers.reads.items[0].watch.token();
    const second = wl.transfers.reads.items[1].watch.token();
    try std.testing.expect((events[0].data.u64 == first and events[1].data.u64 == second) or
        (events[1].data.u64 == first and events[0].data.u64 == second));
    try wl.dispatch(second, c.EPOLLIN);
    try std.testing.expectEqual(0, output.count);
    try wl.dispatch(first, c.EPOLLIN);
    try std.testing.expectEqual(2, output.count);
    try std.testing.expectEqual(0, wl.transfers.buffered);
}

test "a large local paste survives external backpressure and cancellation of its sibling" {
    const Receiver = struct {
        taken: std.ArrayList(u8) = .empty,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            try std.testing.expect(self.taken.items.len == 0);
            std.mem.swap(std.ArrayList(u8), &self.taken, ev.paste);
        }
    };
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = ep, .registry = registry, .xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext };
    defer wl.deinit();
    const manager: *c.struct_wl_data_device_manager = @ptrCast(c.wl_registry_bind(registry, 1, &c.wl_data_device_manager_interface, 3) orelse return error.WaylandBind);
    wl.data_manager = manager;
    const proxy: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, 2, &c.wl_seat_interface, 5) orelse return error.WaylandBind);
    const seat = try Seat.create(&wl, proxy, 2);
    defer seat.destroy();
    try seat.connectDevices();
    var receiver: Receiver = .{};
    defer receiver.taken.deinit(alloc);
    var win: Wayland.Window = .{ .wl = &wl, .user = &receiver, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined, .seat = seat };
    var sibling = win;
    const text = try alloc.alloc(u8, 2 * io_budget + 1);
    @memset(text, 'a');
    text[text.len - 1] = 'b';
    win.copy(text) catch |err| {
        alloc.free(text);
        return err;
    };
    const clipboard = &wl.transfers;
    clipboard.pinned = max_bytes;
    try sibling.paste();
    try win.paste();
    const first = clipboard.reads.items[0].watch.token();
    const second = clipboard.reads.items[1].watch.token();
    try wl.dispatch(first, c.EPOLLIN);
    try wl.dispatch(second, c.EPOLLIN);
    try std.testing.expect(receiver.taken.items.len == 0);
    clipboard.cancel(&sibling);
    try std.testing.expectEqual(text.len, clipboard.buffered);
    seat.clipboard.deinit();
    try wl.dispatch(second, c.EPOLLIN);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(text.ptr, receiver.taken.items.ptr);
    try std.testing.expectEqual(text.len, receiver.taken.items.len);
    try std.testing.expectEqual('a', receiver.taken.items[0]);
    try std.testing.expectEqual('b', receiver.taken.items[text.len - 1]);
    try std.testing.expectEqual(0, clipboard.buffered);
}

test "a compositor-forwarded self-paste bypasses stalled writers without overtaking another source" {
    const Output = struct {
        calls: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const bytes = ev.paste.items;
            switch (self.calls) {
                0 => try std.testing.expectEqualStrings("external", bytes),
                1 => {
                    try std.testing.expectEqual(io_budget + 1, bytes.len);
                    try std.testing.expect(std.mem.allEqual(u8, bytes[0..io_budget], 'a'));
                    try std.testing.expectEqual('b', bytes[io_budget]);
                },
                else => return error.ExtraPaste,
            }
            self.calls += 1;
        }
    };
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    clipboard.pinned = max_bytes;
    try clipboard.reads.ensureUnusedCapacity(alloc, 2);
    var writers: [2]c_int = undefined;
    for (&writers) |*writer| {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        clipboard.reads.appendAssumeCapacity(.{ .watch = try wl.watch(pipe[0], c.EPOLLIN), .window = &win });
        writer.* = pipe[1];
    }
    {
        defer _ = c.close(writers[0]);
        const text = try alloc.alloc(u8, io_budget + 1);
        @memset(text[0..io_budget], 'a');
        text[io_budget] = 'b';
        const selected = Payload.create(&seat, text) catch |err| {
            alloc.free(text);
            return err;
        };
        defer selected.release();
        send(selected, null, utf8, writers[1]);
        if (wl.failure) |err| return err;
        // A closed pipe with no bytes keeps waking the bounded snapshot
        // reader, even without a separate writer registered in epoll.
        for (0..2) |_| {
            var ev: c.struct_epoll_event = undefined;
            try std.testing.expectEqual(1, c.epoll_wait(ep, &ev, 1, 0));
            try std.testing.expectEqual(c.EPOLLHUP, ev.events);
            try wl.dispatch(ev.data.u64, ev.events);
        }
        try std.testing.expectEqual(0, output.calls);
        try std.testing.expectEqual(text.len, clipboard.buffered);
        try std.testing.expectEqual(8, c.write(writers[0], "external", 8));
    }
    var ev: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &ev, 1, 0));
    try wl.dispatch(ev.data.u64, ev.events);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(2, output.calls);
    try std.testing.expectEqual(0, clipboard.buffered);
}

test "a bridge prefix survives forwarding on either side of the first readable event" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const calls: *u8 = @ptrCast(user);
            try std.testing.expectEqualStrings("prefix: 東京", ev.paste.items);
            calls.* += 1;
        }
    };
    var wl: Wayland = .{ .epfd = -1, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var payload: Payload = .{ .seat = &seat, .text = "東京" };
    var calls: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &calls, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    for ([_]bool{ false, true }) |read_first| {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        const watch: Wayland.Watch = .{ .fd = pipe[0] };
        clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
        {
            errdefer _ = c.close(pipe[1]);
            try std.testing.expectEqual(8, c.write(pipe[1], "prefix: ", 8));
            if (read_first) try wl.dispatch(watch.token(), c.EPOLLIN);
        }
        send(&payload, null, utf8, pipe[1]);
        try wl.dispatch(watch.token(), c.EPOLLIN | c.EPOLLHUP);
    }
    try std.testing.expectEqual(2, calls);
    try std.testing.expectEqual(0, clipboard.buffered);
}

test "a prefixed self-paste cannot deliver a fragment when the clipboard writer budget is full" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const calls: *u8 = @ptrCast(user);
            const bytes = ev.paste.items;
            try std.testing.expectEqual(io_budget + 2, bytes.len);
            try std.testing.expectEqualStrings("ab", bytes[0..2]);
            try std.testing.expect(std.mem.allEqual(u8, bytes[2..], 'x'));
            calls.* += 1;
        }
    };
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var calls: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &calls, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    clipboard.pinned = max_bytes;
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    for (0..3) |cancel_at| {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(pipe[1]);
        const original = try wl.watch(pipe[0], c.EPOLLIN);
        clipboard.reads.appendAssumeCapacity(.{ .watch = original, .window = &win });
        try std.testing.expectEqual(1, c.write(pipe[1], "a", 1));
        try wl.dispatch(original.token(), c.EPOLLIN);
        try std.testing.expectEqual(1, c.write(pipe[1], "b", 1));
        const text = try alloc.alloc(u8, io_budget);
        @memset(text, 'x');
        const payload = Payload.create(&seat, text) catch |err| {
            alloc.free(text);
            return err;
        };
        {
            defer payload.release();
            const writer = c.dup(pipe[1]);
            if (writer < 0) return error.ClipboardPipe;
            send(payload, null, utf8, writer);
            if (wl.failure) |err| return err;
        }
        // The original writer stays open, even after the source disappears.
        // Cancel before or after draining the prefix, then run to completion.
        for (0..cancel_at) |_| {
            try std.testing.expectEqual(io_budget + 2, clipboard.buffered);
            var event: c.struct_epoll_event = undefined;
            try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
            try wl.dispatch(event.data.u64, event.events);
        }
        clipboard.cancel(&win);
        try std.testing.expectEqual(0, clipboard.buffered);
        try std.testing.expectEqual(@as(u8, @intFromBool(cancel_at == 2)), calls);
    }
}

test "a forwarded paste completes while the compositor retains a duplicate writer" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const delivered: *bool = @ptrCast(user);
            try std.testing.expect(!delivered.*);
            try std.testing.expectEqualStrings("selected", ev.paste.items);
            delivered.* = true;
        }
    };
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var delivered = false;
    var win: Wayland.Window = .{ .wl = &wl, .user = &delivered, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var payload: Payload = .{ .seat = &seat, .text = "selected" };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[1]);
    const original = try wl.watch(pipe[0], c.EPOLLIN);
    clipboard.reads.appendAssumeCapacity(.{ .watch = original, .window = &win });
    // An unrelated recipient may request the same selection before the
    // compositor forwards our pipe. Only that pipe may complete the paste.
    {
        var external: [2]c_int = undefined;
        if (c.pipe2(&external, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(external[0]);
        send(&payload, null, utf8, external[1]);
        if (wl.failure) |err| return err;
        var bytes: [16]u8 = undefined;
        try std.testing.expectEqual(8, c.read(external[0], &bytes, bytes.len));
        try std.testing.expectEqualStrings("selected", bytes[0..8]);
        try std.testing.expect(!delivered);
    }
    const forwarded = c.dup(pipe[1]);
    if (forwarded < 0) return error.ClipboardPipe;
    send(&payload, null, utf8, forwarded);
    if (wl.failure) |err| return err;
    try wl.dispatch(original.token(), c.EPOLLHUP);
    try std.testing.expect(!delivered);
    var ev: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &ev, 1, 0));
    try wl.dispatch(ev.data.u64, ev.events);
    if (wl.failure) |err| return err;
    try std.testing.expect(delivered and payload.readers == 0 and clipboard.buffered == 0);
}

test "an outgoing transfer keeps the selected bytes after ownership changes and seat removal" {
    var wl: Wayland = undefined;
    wl.generation = 0;
    wl.epfd = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (wl.epfd < 0) return error.WaylandEpoll;
    defer _ = c.close(wl.epfd);
    wl.fd = -1;
    wl.failure = null;
    wl.seats = .empty;
    wl.transfers = .{};
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[0]);
    var filler: [4096]u8 = @splat('x');
    {
        errdefer _ = c.close(pipe[1]);
        // Force the async path even for a small selection.
        while (c.write(pipe[1], &filler, filler.len) > 0) {}
        try std.testing.expectEqual(c.EAGAIN, c.__errno_location().*);
        const text = try alloc.dupe(u8, "original");
        var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
        const selected = Payload.create(&seat, text) catch |err| {
            alloc.free(text);
            return err;
        };
        defer selected.release();
        try clipboard.enqueueWrite(&wl, pipe[1], selected);
    }
    while (c.read(pipe[0], &filler, filler.len) > 0) {}
    try std.testing.expectEqual(c.EAGAIN, c.__errno_location().*);
    try wl.dispatch(clipboard.writes.items[0].watch.token(), c.EPOLLOUT);
    var bytes: [32]u8 = undefined;
    const n = c.read(pipe[0], &bytes, bytes.len);
    try std.testing.expect(n > 0);
    try std.testing.expectEqualStrings("original", bytes[0..@intCast(n)]);
    try std.testing.expectEqual(0, c.read(pipe[0], &bytes, bytes.len));
    var spec: c.struct_itimerspec = undefined;
    if (c.timerfd_gettime(clipboard.watchdog.fd, &spec) < 0) return error.ClipboardTimer;
    try std.testing.expect(spec.it_value.tv_sec == 0 and spec.it_value.tv_nsec == 0);
}

test "a blocking clipboard endpoint stays blocking for its owner across short writes and cancellation" {
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    defer wl.transfers.deinit();
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    const capacity = c.fcntl(pipe[1], c.F_SETPIPE_SZ, @as(c_int, read_block));
    if (capacity < 0) return error.ClipboardPipe;
    const block: usize = @intCast(capacity);
    {
        const text = try alloc.alloc(u8, block + 1);
        @memset(text[0..block], 'x');
        text[block] = 'y';
        const payload = Payload.create(&seat, text) catch |err| {
            alloc.free(text);
            return err;
        };
        defer payload.release();
        const writer = c.dup(pipe[1]);
        if (writer < 0) return error.ClipboardPipe;
        errdefer _ = c.close(writer);
        try wl.transfers.enqueueWrite(&wl, writer, payload);
    }
    // Retain the original endpoint as a compositor might. Only the copy
    // held by the in-flight transfer may disappear after the last write.
    const flags = c.fcntl(pipe[1], c.F_GETFL);
    try std.testing.expect(flags >= 0 and flags & c.O_NONBLOCK == 0);
    var event: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
    try wl.dispatch(event.data.u64, event.events);
    try std.testing.expectEqual(0, c.epoll_wait(ep, &event, 1, 0));
    const bytes = try alloc.alloc(u8, block);
    defer alloc.free(bytes);
    try std.testing.expect(try ready(pipe[0], std.c.POLL.IN));
    try std.testing.expectEqual(capacity, c.read(pipe[0], bytes.ptr, bytes.len));
    try std.testing.expect(std.mem.allEqual(u8, bytes, 'x'));
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
    try wl.dispatch(event.data.u64, event.events);
    try std.testing.expect(try ready(pipe[0], std.c.POLL.IN));
    try std.testing.expectEqual(1, c.read(pipe[0], bytes.ptr, bytes.len));
    try std.testing.expectEqual('y', bytes[0]);
    try std.testing.expectEqual(0, wl.transfers.pinned);
    try std.testing.expectEqual(0, c.epoll_wait(ep, &event, 1, 0));
}

test "a reopened clipboard pipe preserves repeated short writes without changing shared flags" {
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[0]);
    const capacity = c.fcntl(pipe[0], c.F_SETPIPE_SZ, @as(c_int, read_block));
    if (capacity < 0) return error.ClipboardPipe;
    const block: usize = @intCast(capacity);
    const text = try alloc.alloc(u8, block * 3 + 7);
    defer alloc.free(text);
    for (text, 0..) |*byte, i| byte.* = @intCast(i / block);
    var payload: Payload = .{ .seat = &seat, .text = text };
    defer wl.transfers.deinit();
    {
        defer _ = c.close(pipe[1]);
        // fifo_open, unlike pipe2, doesn't set FMODE_NOWAIT.
        const writer = try Send.privateWriter(pipe[1]);
        defer _ = c.close(writer);
        if (c.fcntl(writer, c.F_SETFL, @as(c_int, 0)) < 0) return error.ClipboardFlags;
        const copy = c.dup(writer);
        if (copy < 0) return error.ClipboardPipe;
        {
            errdefer _ = c.close(copy);
            try wl.transfers.enqueueWrite(&wl, copy, &payload);
        }
        const buf = try alloc.alloc(u8, block);
        defer alloc.free(buf);
        var pos: usize = 0;
        while (pos < text.len) {
            var event: c.struct_epoll_event = undefined;
            try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
            try wl.dispatch(event.data.u64, event.events);
            const flags = c.fcntl(writer, c.F_GETFL);
            try std.testing.expect(flags >= 0 and flags & c.O_NONBLOCK == 0);
            const size = @min(block, text.len - pos);
            try std.testing.expectEqual(@as(isize, @intCast(size)), c.read(pipe[0], buf.ptr, buf.len));
            try std.testing.expectEqualSlices(u8, text[pos..][0..size], buf[0..size]);
            pos += size;
        }
    }
    var byte: u8 = undefined;
    try std.testing.expectEqual(0, c.read(pipe[0], &byte, 1));
    try std.testing.expectEqual(0, wl.transfers.pinned);
}

test "closing a clipboard reader releases the pinned selection on the error wakeup" {
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var payload: Payload = .{ .seat = &seat, .text = "cancelled" };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(pipe[0]);
        errdefer _ = c.close(pipe[1]);
        const filler: [4096]u8 = @splat('x');
        while (c.write(pipe[1], &filler, filler.len) > 0) {}
        try std.testing.expectEqual(c.EAGAIN, c.__errno_location().*);
        try clipboard.enqueueWrite(&wl, pipe[1], &payload);
    }
    try std.testing.expectEqual(payload.text.len, clipboard.pinned);
    var event: c.struct_epoll_event = undefined;
    try std.testing.expectEqual(1, c.epoll_wait(ep, &event, 1, 0));
    try std.testing.expect(event.events & c.EPOLLERR != 0);
    try wl.dispatch(event.data.u64, event.events);
    try std.testing.expectEqual(0, payload.writers);
    try std.testing.expectEqual(0, clipboard.pinned);
    try std.testing.expect(!try clipboard.dispatch(event.data.u64, event.events));
}

test "slow readers share a single charge and cannot pin successive copies past the budget" {
    var wl: Wayland = undefined;
    wl.generation = 0;
    wl.epfd = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (wl.epfd < 0) return error.WaylandEpoll;
    defer _ = c.close(wl.epfd);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var payload: Payload = .{ .seat = &seat, .text = "original" };
    var other: Payload = .{ .seat = &seat, .text = "new" };
    const occupied = max_bytes - payload.text.len;
    var clipboard: Clipboard = .{ .pinned = occupied };
    defer clipboard.deinit();
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[0]);
    var filler: [4096]u8 = @splat('x');
    {
        errdefer _ = c.close(pipe[1]);
        while (c.write(pipe[1], &filler, filler.len) > 0) {}
        try std.testing.expectEqual(c.EAGAIN, c.__errno_location().*);
        try clipboard.enqueueWrite(&wl, pipe[1], &payload);
    }
    const second = c.dup(pipe[1]);
    if (second < 0) return error.ClipboardPipe;
    {
        errdefer _ = c.close(second);
        try clipboard.enqueueWrite(&wl, second, &payload);
    }
    try std.testing.expectEqual(max_bytes, clipboard.pinned);
    // A third blocked writer cannot pin the new selection. A fresh pipe
    // can receive the same bytes and EOF without waiting for either reader.
    {
        const blocked = c.dup(pipe[1]);
        if (blocked < 0) return error.ClipboardPipe;
        defer _ = c.close(blocked);
        try std.testing.expectError(error.ClipboardWriteLimit, clipboard.enqueueWrite(&wl, blocked, &other));
    }
    {
        var fresh: [2]c_int = undefined;
        if (c.pipe2(&fresh, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(fresh[0]);
        {
            errdefer _ = c.close(fresh[1]);
            try clipboard.enqueueWrite(&wl, fresh[1], &other);
        }
        try std.testing.expectEqual(3, c.read(fresh[0], &filler, filler.len));
        try std.testing.expectEqualStrings("new", filler[0..3]);
        try std.testing.expectEqual(0, c.read(fresh[0], &filler, filler.len));
        try std.testing.expectEqual(max_bytes, clipboard.pinned);
    }
    while (c.read(pipe[0], &filler, filler.len) > 0) {}
    try std.testing.expectEqual(c.EAGAIN, c.__errno_location().*);
    const first_token = clipboard.writes.items[0].watch.token();
    const second_token = clipboard.writes.items[1].watch.token();
    try std.testing.expect(try clipboard.dispatch(first_token, c.EPOLLOUT));
    try std.testing.expectEqual(max_bytes, clipboard.pinned);
    try std.testing.expect(try clipboard.dispatch(second_token, c.EPOLLOUT));
    try std.testing.expectEqual(occupied, clipboard.pinned);
    try std.testing.expectEqual(16, c.read(pipe[0], &filler, filler.len));
    try std.testing.expectEqualStrings("originaloriginal", filler[0..16]);
}

test "failed streaming registration cannot expose a partial selection" {
    const ep = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (ep < 0) return error.WaylandEpoll;
    defer _ = c.close(ep);
    var wl: Wayland = .{ .epfd = ep, .fd = -1, .display = undefined, .registry = undefined, .xkb = undefined };
    defer wl.transfers.deinit();
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    // An existing registration makes ADD fail deterministically, without
    // depending on global limits or another process filling the pipe.
    _ = try wl.watch(pipe[1], c.EPOLLOUT);
    const text = try alloc.alloc(u8, io_budget + 1);
    defer alloc.free(text);
    @memset(text, 'x');
    var payload: Payload = .{ .seat = null, .text = text };
    try std.testing.expectError(error.WaylandEpoll, wl.transfers.enqueueWrite(&wl, pipe[1], &payload));
    var byte: u8 = undefined;
    try std.testing.expectEqual(-1, c.read(pipe[0], &byte, 1));
    try std.testing.expectEqual(c.EAGAIN, c.__errno_location().*);
}

test "a ready pipe delivers the selection and EOF without a dispatch" {
    var wl: Wayland = undefined;
    wl.generation = 0;
    wl.epfd = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (wl.epfd < 0) return error.WaylandEpoll;
    defer _ = c.close(wl.epfd);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    var payload: Payload = .{ .seat = &seat, .text = "selected" };
    var clipboard: Clipboard = .{};
    defer clipboard.deinit();
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[0]);
    {
        errdefer _ = c.close(pipe[1]);
        try clipboard.enqueueWrite(&wl, pipe[1], &payload);
    }
    var bytes: [16]u8 = undefined;
    try std.testing.expectEqual(@as(isize, @intCast(payload.text.len)), c.read(pipe[0], &bytes, bytes.len));
    try std.testing.expectEqualStrings(payload.text, bytes[0..payload.text.len]);
    try std.testing.expectEqual(0, c.read(pipe[0], &bytes, bytes.len));
    try std.testing.expect(payload.seat == &seat and payload.writers == 0);
    try std.testing.expectEqual(0, clipboard.pinned);
}

test "an open writer at a buffer boundary does not force speculative growth" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    var input: Receive = .{ .watch = .{ .fd = pipe[0] }, .window = undefined };
    defer input.deinit();
    var buffered: usize = 0;
    const block: [read_block]u8 = @splat('x');
    {
        defer _ = c.close(pipe[1]);
        try std.testing.expectEqual(@as(isize, block.len), c.write(pipe[1], &block, block.len));
        try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
        try std.testing.expectEqual(block.len, input.bytes.capacity);
        try std.testing.expectEqual(1, c.write(pipe[1], "y", 1));
    }
    try std.testing.expectEqual(.complete, try input.pump(&buffered, try input.queued()));
    try std.testing.expectEqual(block.len + 1, buffered);
    try std.testing.expectEqualStrings(&block, input.bytes.items[0..block.len]);
    try std.testing.expectEqual('y', input.bytes.items[block.len]);
}

test "packetized clipboard writes cannot lose a suffix at a partially filled buffer" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK | c.O_DIRECT) < 0) return error.ClipboardPipe;
    var input: Receive = .{ .watch = .{ .fd = pipe[0] }, .window = undefined };
    defer input.deinit();
    var buffered: usize = 0;
    const prefix: [read_block - 1]u8 = @splat('x');
    {
        defer _ = c.close(pipe[1]);
        try std.testing.expectEqual(@as(isize, prefix.len), c.write(pipe[1], &prefix, prefix.len));
        try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
        try std.testing.expectEqual(4, c.write(pipe[1], "tail", 4));
        try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
    }
    try std.testing.expectEqual(.complete, try input.pump(&buffered, try input.queued()));
    try std.testing.expectEqualStrings("tail", input.bytes.items[prefix.len..]);
    try std.testing.expectEqual(prefix.len + 4, buffered);
}

test "switching to packet mode after a stream prefix preserves bytes across an allocation boundary" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) return error.ClipboardPipe;
    var input: Receive = .{ .watch = .{ .fd = pipe[0] }, .window = undefined };
    defer input.deinit();
    var buffered: usize = 0;
    const packet: [read_block]u8 = @splat('p');
    {
        defer _ = c.close(pipe[1]);
        // The spare buffer is large enough for either write but not both.
        try input.bytes.ensureTotalCapacityPrecise(alloc, read_block);
        try std.testing.expectEqual(1, c.write(pipe[1], "x", 1));
        if (c.fcntl(pipe[1], c.F_SETFL, @as(c_int, c.O_DIRECT | c.O_NONBLOCK)) < 0) return error.ClipboardFlags;
        try std.testing.expectEqual(@as(isize, packet.len), c.write(pipe[1], &packet, packet.len));
        try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
    }
    try std.testing.expectEqual(.complete, try input.pump(&buffered, try input.queued()));
    try std.testing.expectEqual(packet.len + 1, buffered);
    try std.testing.expectEqual('x', input.bytes.items[0]);
    try std.testing.expectEqualSlices(u8, &packet, input.bytes.items[1..]);
}

test "an open oversized tail unblocks the next paste without allocating a partial result" {
    const Receiver = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const delivered: *bool = @ptrCast(user);
            try std.testing.expect(!delivered.*);
            try std.testing.expectEqualStrings("next", ev.paste.items);
            delivered.* = true;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var delivered = false;
    var win: Wayland.Window = .{ .wl = &wl, .user = &delivered, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    try clipboard.reads.ensureUnusedCapacity(alloc, 2);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[1]);
    const watch: Wayland.Watch = .{ .fd = pipe[0] };
    clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
    clipboard.reads.appendAssumeCapacity(.{ .watch = .{}, .window = &win });
    try clipboard.reads.items[1].bytes.appendSlice(alloc, "next");
    const occupied = max_bytes - 4 - 3;
    clipboard.buffered = occupied + 4;
    try std.testing.expectEqual(4, c.write(pipe[1], "over", 4));
    // Keep a read endpoint so we can distinguish an early rejection from
    // reading the over-budget prefix into a throwaway allocation.
    const observer = c.dup(pipe[0]);
    if (observer < 0) return error.ClipboardPipe;
    defer _ = c.close(observer);
    try wl.dispatch(watch.token(), c.EPOLLIN);
    if (wl.failure) |err| return err;
    try std.testing.expect(delivered);
    try std.testing.expectEqual(occupied, clipboard.buffered);
    var bytes: [4]u8 = undefined;
    try std.testing.expectEqual(4, c.read(observer, &bytes, bytes.len));
    try std.testing.expectEqualStrings("over", &bytes);
}

test "a retained buffer cannot consume an already oversized final burst" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[1]);
    var input: Receive = .{ .watch = .{ .fd = pipe[0] }, .window = undefined };
    defer input.deinit();
    try input.bytes.ensureTotalCapacityPrecise(alloc, read_block * 2);
    input.bytes.appendSliceAssumeCapacity("first");
    var buffered: usize = max_bytes - read_block;
    const burst: [read_block + 1]u8 = @splat('x');
    try std.testing.expectEqual(@as(isize, burst.len), c.write(pipe[1], &burst, burst.len));
    try std.testing.expectEqual(.abort, try input.pump(&buffered, null));
    try std.testing.expectEqualStrings("first", input.bytes.items);
    try std.testing.expectEqual(burst.len, try input.queued());
    try std.testing.expectEqual(max_bytes - read_block, buffered);
}

test "a lone hangup delivers both the buffered prefix and any raced final write" {
    const Receiver = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const delivered: *bool = @ptrCast(user);
            try std.testing.expect(!delivered.*);
            try std.testing.expectEqualStrings("first", ev.paste.items);
            delivered.* = true;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var delivered = false;
    var win: Wayland.Window = .{ .wl = &wl, .user = &delivered, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const clipboard = &wl.transfers;
    defer clipboard.deinit();
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    const text: []const u8 = "first";
    for ([_]usize{ text.len, 2, 0 }) |prefix| {
        delivered = false;
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        const watch: Wayland.Watch = .{ .fd = pipe[0] };
        clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
        {
            defer _ = c.close(pipe[1]);
            if (prefix != 0) {
                try std.testing.expectEqual(@as(isize, @intCast(prefix)), c.write(pipe[1], text.ptr, prefix));
                try wl.dispatch(watch.token(), c.EPOLLIN);
                try std.testing.expect(!delivered and clipboard.buffered == prefix);
            }
            const tail = text[prefix..];
            if (tail.len != 0) try std.testing.expectEqual(@as(isize, @intCast(tail.len)), c.write(pipe[1], tail.ptr, tail.len));
        }
        try wl.dispatch(watch.token(), c.EPOLLHUP);
        if (wl.failure) |err| return err;
        try std.testing.expect(delivered and clipboard.buffered == 0);
    }

    // Conversely, the last writer can close after epoll reports only IN.
    // A short read can yield here without losing the subsequent HUP.
    delivered = false;
    wl.epfd = c.epoll_create1(c.EPOLL_CLOEXEC);
    if (wl.epfd < 0) return error.WaylandEpoll;
    defer _ = c.close(wl.epfd);
    var event: c.struct_epoll_event = undefined;
    {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC) < 0) return error.ClipboardPipe;
        defer _ = c.close(pipe[1]);
        const watch = wl.watch(pipe[0], c.EPOLLIN) catch |err| {
            _ = c.close(pipe[0]);
            return err;
        };
        clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
        try std.testing.expectEqual(@as(isize, @intCast(text.len)), c.write(pipe[1], text.ptr, text.len));
        try std.testing.expectEqual(1, c.epoll_wait(wl.epfd, &event, 1, 0));
        try std.testing.expectEqual(c.EPOLLIN, event.events);
    }
    try wl.dispatch(event.data.u64, event.events);
    if (!delivered) {
        try std.testing.expectEqual(1, c.epoll_wait(wl.epfd, &event, 1, 0));
        try std.testing.expect(event.events & c.EPOLLHUP != 0);
        try wl.dispatch(event.data.u64, event.events);
    }
    if (wl.failure) |err| return err;
    try std.testing.expect(delivered and clipboard.buffered == 0);
}

test "exact clipboard budget allows EOF without a second allocation" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    var input: Receive = .{ .watch = .{ .fd = pipe[0] }, .window = undefined };
    defer input.deinit();
    var buffered: usize = max_bytes - 3;
    {
        defer _ = c.close(pipe[1]);
        try std.testing.expectEqual(3, c.write(pipe[1], "abc", 3));
        try std.testing.expectEqual(.waiting, try input.pump(&buffered, null));
        try std.testing.expectEqual(max_bytes, buffered);
    }
    try std.testing.expectEqual(.complete, try input.pump(&buffered, null));
    try std.testing.expectEqualStrings("abc", input.bytes.items);
    try std.testing.expectEqual(3, input.bytes.capacity);
}

test "closed pipes do not carry stale bytes between small, empty and owned pastes" {
    const Receiver = struct {
        received: usize = 0,
        taken: std.ArrayList(u8) = .empty,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (self.received) {
                0 => try std.testing.expectEqualStrings("first", ev.paste.items),
                1 => std.mem.swap(std.ArrayList(u8), &self.taken, ev.paste),
                2 => try std.testing.expectEqualStrings("last", ev.paste.items),
                else => return error.ExtraPaste,
            }
            self.received += 1;
        }
    };
    var receiver: Receiver = .{};
    defer receiver.taken.deinit(alloc);
    var wl: Wayland = undefined;
    wl.fd = -1;
    wl.failure = null;
    wl.seats = .empty;
    wl.transfers = .{};
    defer wl.transfers.deinit();
    var win: Wayland.Window = .{ .wl = &wl, .user = &receiver, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    try wl.transfers.reads.ensureUnusedCapacity(alloc, 1);
    for ([_][]const u8{ "first", "", "owned", "last" }) |text| {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        const watch: Wayland.Watch = .{ .fd = pipe[0] };
        wl.transfers.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
        {
            defer _ = c.close(pipe[1]);
            try std.testing.expectEqual(@as(isize, @intCast(text.len)), c.write(pipe[1], text.ptr, text.len));
        }
        try wl.dispatch(watch.token(), c.EPOLLHUP | c.EPOLLIN);
    }
    try std.testing.expectEqual(3, receiver.received);
    try std.testing.expectEqualStrings("owned", receiver.taken.items);
}

test "paste can take the original read buffer after it leaves clipboard accounting" {
    const Receiver = struct {
        clipboard: Clipboard = .{},
        taken: std.ArrayList(u8) = .empty,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            try std.testing.expectEqual(0, self.clipboard.buffered);
            try std.testing.expectEqual(0, self.clipboard.reads.items.len);
            std.mem.swap(std.ArrayList(u8), &self.taken, ev.paste);
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var receiver: Receiver = .{};
    defer receiver.taken.deinit(alloc);
    var win: Wayland.Window = .{ .wl = &wl, .user = &receiver, .handler = Receiver.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const clipboard = &receiver.clipboard;
    defer clipboard.deinit();
    try clipboard.reads.append(alloc, .{ .watch = .{}, .window = &win });
    const bytes = &clipboard.reads.items[0].bytes;
    try bytes.appendSlice(alloc, "take these bytes");
    const ptr = bytes.items.ptr;
    clipboard.buffered = bytes.items.len;
    clipboard.drain(&win, .paste);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(ptr, receiver.taken.items.ptr);
    try std.testing.expectEqualStrings("take these bytes", receiver.taken.items);
}

test "empty clipboard replies do not exhaust the paste queue behind a slow producer" {
    var clipboard: Clipboard = .{};
    defer clipboard.deinit();
    var win: Wayland.Window = undefined;
    try clipboard.reads.ensureTotalCapacity(alloc, max_transfers);
    var slow: [2]c_int = undefined;
    if (c.pipe2(&slow, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(slow[1]);
    clipboard.reads.appendAssumeCapacity(.{ .watch = .{ .fd = slow[0] }, .window = &win });
    for (1..max_transfers) |_| {
        var empty: [2]c_int = undefined;
        if (c.pipe2(&empty, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        _ = c.close(empty[1]);
        const watch: Wayland.Watch = .{ .fd = empty[0] };
        clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &win });
        try std.testing.expect(try clipboard.dispatch(watch.token(), c.EPOLLHUP));
    }
    try std.testing.expectEqual(1, clipboard.reads.items.len);
    try std.testing.expectEqual(slow[0], clipboard.reads.items[0].watch.fd);
}

test "concurrent pastes preserve per-window order and cancel only the closing window" {
    const Receiver = struct {
        text: [4]u8 = undefined,
        n: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const receiver: *@This() = @ptrCast(@alignCast(user));
            try std.testing.expect(ev == .paste and ev.paste.items.len == 1);
            receiver.text[receiver.n] = ev.paste.items[0];
            receiver.n += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var windows: [2]Wayland.Window = undefined;
    var receivers: [2]Receiver = @splat(.{});
    for (&windows, &receivers) |*win, *receiver| {
        win.wl = &wl;
        win.user = receiver;
        win.handler = Receiver.event;
    }
    var clipboard: Clipboard = .{};
    defer clipboard.deinit();
    const targets = [_]usize{ 0, 0, 1, 0, 1, 0, 1 };
    var tokens: [targets.len]u64 = undefined;
    try clipboard.reads.ensureTotalCapacity(alloc, targets.len);
    for (targets, &tokens, "abcdefg") |target_index, *token, byte| {
        var pipe: [2]c_int = undefined;
        if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
        defer _ = c.close(pipe[1]);
        const watch: Wayland.Watch = .{ .fd = pipe[0] };
        token.* = watch.token();
        clipboard.reads.appendAssumeCapacity(.{ .watch = watch, .window = &windows[target_index] });
        try std.testing.expectEqual(1, c.write(pipe[1], &byte, 1));
    }
    for ([_]usize{ 1, 2, 3 }) |i| try std.testing.expect(try clipboard.dispatch(tokens[i], c.EPOLLIN | c.EPOLLHUP));
    try std.testing.expectEqual(0, receivers[0].n);
    try std.testing.expectEqualStrings("c", receivers[1].text[0..receivers[1].n]);
    try std.testing.expectEqual(2, clipboard.buffered);
    try std.testing.expect(try clipboard.dispatch(tokens[0], c.EPOLLIN | c.EPOLLHUP));
    try std.testing.expectEqualStrings("abd", receivers[0].text[0..receivers[0].n]);
    try std.testing.expect(try clipboard.dispatch(tokens[6], c.EPOLLIN | c.EPOLLHUP));
    try std.testing.expectEqual(1, clipboard.buffered);
    clipboard.cancel(&windows[1]);
    try std.testing.expect(!try clipboard.dispatch(tokens[4], c.EPOLLIN | c.EPOLLHUP));
    try std.testing.expect(try clipboard.dispatch(tokens[5], c.EPOLLIN | c.EPOLLHUP));
    try std.testing.expectEqualStrings("abdf", receivers[0].text[0..receivers[0].n]);
    try std.testing.expectEqualStrings("c", receivers[1].text[0..receivers[1].n]);
    try std.testing.expectEqual(0, clipboard.buffered);
    if (wl.failure) |err| return err;
}
