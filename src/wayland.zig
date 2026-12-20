//! The main thread owns the default Wayland queue. Vulkan WSI shares the
//! connection, but dispatches only its private queues on the render thread.
const std = @import("std");
const c = @import("c");
const vt = @import("vt");
const alloc = std.heap.c_allocator;
const Wayland = @This();
pub const Window = @import("wayland/window.zig");
const Seat = @import("wayland/seat.zig");
const Clipboard = @import("wayland/clipboard.zig");

// Leave room for VT replies and bracketed-paste framing in the PTY queue.
pub const max_paste = 32 * 1024 * 1024 - 65536 - vt.input.max_paste_frame_size;

pub const Preedit = struct {
    text: []const u8 = "",
    /// UTF-8 byte offsets in text, or {-1, -1} for a hidden cursor.
    cursor: [2]i32 = .{ 0, 0 },
};

// Only a navigation press can repeat locally, even if a new XKB level
// turns a different held shortcut into a navigation keysym.
pub const Shortcut = struct { code: u32, navigation: bool = false };

pub const Event = union(enum) {
    configure: struct { width: u32, height: u32, scale: u32 },
    close,
    frame,
    focus: bool,
    // Consume local shortcuts on the originating keyboard, including
    // releases synthesized after its input serial has expired.
    key: struct { input: Key, shortcuts: *std.ArrayList(Shortcut) },
    pointer: Pointer,
    // The handler may take the c_allocator buffer by swapping in an empty list.
    paste: *std.ArrayList(u8),
    preedit: Preedit,
    commit: []const u8,
};

pub const Key = struct {
    sym: u32,
    base: u32,
    code: u32,
    text: []const u8,
    mods: vt.input.KeyMods,
    consumed: vt.input.KeyMods,
    action: vt.input.KeyAction,
    // One timer read can represent multiple identical repeats.
    count: u32 = 1,
};

pub const Pointer = struct {
    x: f64,
    y: f64,
    action: enum { motion, press, release, wheel },
    button: u32,
    clicks: u32,
    dy: f64,
    // Never combine a fractional step with an earlier pointer gesture.
    scroll_start: bool = false,
    mods: vt.input.KeyMods,
};

// epoll can return a timer or pipe event in the same batch as a Wayland
// callback that closes and replaces it. Keep the fd at offset zero for
// epoll_data.fd, but match the whole registration before acting on HUP.
pub const Watch = struct {
    fd: c_int = -1,
    generation: u32 = 0,

    pub fn token(self: Watch) u64 {
        return @bitCast([2]c_int{ self.fd, @bitCast(self.generation) });
    }
};

display: *c.struct_wl_display,
registry: *c.struct_wl_registry,
epfd: c_int,
fd: c_int,
generation: u32 = 0,
blocked: bool = false,
repeat_dirty: bool = false,
failure: ?anyerror = null,
compositor: ?*c.struct_wl_compositor = null,
shm: ?*c.struct_wl_shm = null,
shell: ?*c.struct_xdg_wm_base = null,
decorations: ?*c.struct_zxdg_decoration_manager_v1 = null,
viewporter: ?*c.struct_wp_viewporter = null,
fractional: ?*c.struct_wp_fractional_scale_manager_v1 = null,
data_manager: ?*c.struct_wl_data_device_manager = null,
text_manager: ?*c.struct_zwp_text_input_manager_v3 = null,
cursor_shapes: ?*c.struct_wp_cursor_shape_manager_v1 = null,
// A removed global becomes inert. Keep its registry name so a replacement
// can attach to existing seats without disturbing unrelated input devices.
surface_names: struct {
    compositor: ?u32 = null,
    shm: ?u32 = null,
    shell: ?u32 = null,
    decorations: ?u32 = null,
    viewporter: ?u32 = null,
    fractional: ?u32 = null,
} = .{},
input_names: struct {
    data_manager: ?u32 = null,
    text_manager: ?u32 = null,
    cursor_shapes: ?u32 = null,
} = .{},
xkb: *c.struct_xkb_context,
compose_table: ?*c.struct_xkb_compose_table = null,
seats: std.ArrayList(*Seat) = .empty,
transfers: Clipboard = .{},
windows: std.ArrayList(*Window) = .empty,

pub fn init(self: *Wayland, epfd: c_int) !void {
    {
        const display = c.wl_display_connect(null) orelse return error.WaylandDisplayUnavailable;
        errdefer c.wl_display_disconnect(display);
        const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
        errdefer c.wl_registry_destroy(registry);
        self.* = .{
            .display = display,
            .registry = registry,
            .epfd = epfd,
            .fd = c.wl_display_get_fd(display),
            .xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContext,
        };
    }
    errdefer self.deinit();
    try listen(c.wl_registry_add_listener(self.registry, &registry_listener, self));
    if (c.wl_display_roundtrip(self.display) < 0) return error.WaylandRegistry;
    if (self.failure) |err| return err;
    if (self.compositor == null or self.shell == null or (self.cursor_shapes == null and self.surface_names.shm == null)) return error.MissingWaylandGlobals;
    _ = try self.watch(self.fd, c.EPOLLIN);
}

pub fn deinit(self: *Wayland) void {
    std.debug.assert(self.windows.items.len == 0);
    for (self.seats.items) |seat| seat.destroy();
    self.seats.deinit(alloc);
    self.transfers.deinit();
    self.windows.deinit(alloc);
    if (self.compose_table) |table| c.xkb_compose_table_unref(table);
    c.xkb_context_unref(self.xkb);
    if (self.cursor_shapes) |manager| c.wp_cursor_shape_manager_v1_destroy(manager);
    if (self.text_manager) |manager| c.zwp_text_input_manager_v3_destroy(manager);
    if (self.data_manager) |manager| c.wl_data_device_manager_destroy(manager);
    if (self.fractional) |manager| c.wp_fractional_scale_manager_v1_destroy(manager);
    if (self.viewporter) |manager| c.wp_viewporter_destroy(manager);
    if (self.decorations) |manager| c.zxdg_decoration_manager_v1_destroy(manager);
    if (self.shell) |shell| c.xdg_wm_base_destroy(shell);
    if (self.shm) |shm| c.wl_shm_destroy(shm);
    if (self.compositor) |compositor| c.wl_compositor_destroy(compositor);
    c.wl_registry_destroy(self.registry);
    c.wl_display_disconnect(self.display);
}

pub fn listen(result: c_int) !void {
    if (result != 0) return error.WaylandListener;
}

pub fn fail(self: *Wayland, err: anyerror) void {
    if (self.failure == null) self.failure = err;
}

pub fn watch(self: *Wayland, fd: c_int, events: u32) !Watch {
    self.generation +%= 1;
    const registration: Watch = .{ .fd = fd, .generation = self.generation };
    var ev: c.struct_epoll_event = .{ .events = events, .data = .{ .u64 = registration.token() } };
    if (c.epoll_ctl(self.epfd, c.EPOLL_CTL_ADD, fd, &ev) < 0) return error.WaylandEpoll;
    return registration;
}

fn pending(self: *Wayland) !void {
    if (c.wl_display_dispatch_pending(self.display) < 0) return error.WaylandDispatch;
    if (self.failure) |err| return err;
    // A key burst may replace or cancel the repeating key several times.
    // Apply only the surviving timers, before handling any queued expirations.
    if (self.repeat_dirty) {
        self.repeat_dirty = false;
        for (self.seats.items) |seat| try seat.keyboard.syncRepeat();
    }
}

pub fn dispatch(self: *Wayland, token: u64, events: u32) !void {
    const registration: [2]c_int = @bitCast(token);
    if (registration[0] == self.fd) {
        if (events & (c.EPOLLHUP | c.EPOLLERR) != 0) return error.WaylandDisconnected;
        return;
    }
    for (self.seats.items) |seat| {
        if (token == seat.keyboard.timer.token()) {
            try seat.keyboard.repeat();
            break;
        }
    } else {
        // A transfer already owns its pipe even if the seat disappeared
        // earlier in this same dispatch batch.
        _ = try self.transfers.dispatch(token, events);
    }
    if (self.failure) |err| return err;
}

pub fn flush(self: *Wayland) !void {
    if (self.failure) |err| return err;
    const blocked = while (c.wl_display_flush(self.display) < 0) {
        switch (c.__errno_location().*) {
            c.EINTR => continue,
            c.EAGAIN => break true,
            else => return error.WaylandFlush,
        }
    } else false;
    if (self.blocked == blocked) return;
    var ev: c.struct_epoll_event = .{
        .events = if (blocked) c.EPOLLIN | c.EPOLLOUT else c.EPOLLIN,
        .data = .{ .u64 = (Watch{ .fd = self.fd }).token() },
    };
    if (c.epoll_ctl(self.epfd, c.EPOLL_CTL_MOD, self.fd, &ev) < 0) return error.WaylandEpoll;
    self.blocked = blocked;
}

/// Bracket epoll_wait with prepare/finish. While prepared, no other reader
/// can drain the socket and strand a main-thread event on the default queue.
pub fn prepare(self: *Wayland) !bool {
    // prepare_read already tests the default queue under the display lock.
    // Normally finish drained it; only a concurrent WSI read needs another
    // dispatch. Apply those callbacks before deciding what to draw next.
    if (c.wl_display_prepare_read(self.display) == 0) return true;
    if (c.__errno_location().* != c.EAGAIN) return error.WaylandPrepare;
    try self.pending();
    return false;
}

/// Complete the prepared read before any other work, including on EINTR.
/// Cancelling and preparing again on stale readiness can deadlock with a
/// WSI reader already waiting for the *next* event on its private queue.
pub fn finish(self: *Wayland, events: []const c.struct_epoll_event) !void {
    for (events) |event| {
        if (event.data.fd != self.fd or event.events & (c.EPOLLIN | c.EPOLLHUP | c.EPOLLERR) == 0) continue;
        if (c.wl_display_read_events(self.display) < 0) return error.WaylandRead;
        // epoll does not order simultaneous readiness. Apply releases, focus
        // changes and seat removals before any timer or transfer in the batch.
        return self.pending();
    }
    c.wl_display_cancel_read(self.display);
}

pub fn window(self: *Wayland, surface: ?*c.struct_wl_surface) ?*Window {
    for (self.windows.items) |win| if (win.surface == surface) return win;
    return null;
}

pub fn words(array: [*c]const c.struct_wl_array) []const u32 {
    if (array.*.size == 0) return &.{};
    const values: [*]const u32 = @ptrCast(@alignCast(array.*.data.?));
    return values[0 .. array.*.size / @sizeOf(u32)];
}

// Toplevels and client-side cursors each receive an independent scale.
// Other queues may bind outputs; membership alone does not select a scale.
pub fn surfaceListener(scale: @FieldType(c.struct_wl_surface_listener, "preferred_buffer_scale")) c.struct_wl_surface_listener {
    return .{
        .enter = outputMembership,
        .leave = outputMembership,
        .preferred_buffer_scale = scale,
        .preferred_buffer_transform = preferredTransform,
    };
}

fn outputMembership(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: ?*c.struct_wl_output) callconv(.c) void {}

// Cursor bitmaps and swapchain images use their original orientation.
fn preferredTransform(_: ?*anyopaque, _: ?*c.struct_wl_surface, _: u32) callconv(.c) void {}

pub fn integerScale(factor: i32) !u32 {
    if (factor <= 0 or factor > std.math.maxInt(u32) / 120) return error.InvalidWaylandScale;
    return @as(u32, @intCast(factor)) * 120;
}

const registry_listener: c.struct_wl_registry_listener = .{ .global = global, .global_remove = globalRemove };
const shell_listener: c.struct_xdg_wm_base_listener = .{ .ping = ping };

fn from(data: ?*anyopaque) *Wayland {
    return @ptrCast(@alignCast(data.?));
}

fn ping(_: ?*anyopaque, shell: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
    c.xdg_wm_base_pong(shell, serial);
}

fn global(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    const self = from(data);
    self.addGlobal(name, std.mem.span(interface), version) catch |err| self.fail(err);
}

fn bind(self: *Wayland, comptime class: []const u8, name: u32, version: u32) !*@field(c, "struct_" ++ class) {
    const interface = &@field(c, class ++ "_interface");
    return @ptrCast(c.wl_registry_bind(self.registry, name, interface, version) orelse return error.WaylandBind);
}

// Only client-side cursors need wl_shm. Avoid binding and receiving its
// format list when the compositor supplies shapes or no pointer enters.
pub fn cursorShm(self: *Wayland) !?*c.struct_wl_shm {
    if (self.shm == null) {
        const name = self.surface_names.shm orelse return null;
        self.shm = try self.bind("wl_shm", name, 1);
    }
    return self.shm;
}

fn addGlobal(self: *Wayland, name: u32, class: []const u8, version: u32) !void {
    if (std.mem.eql(u8, class, "wl_seat")) {
        if (version < 5) return error.UnsupportedSeatVersion;
        try self.seats.ensureUnusedCapacity(alloc, 1);
        const proxy = try self.bind("wl_seat", name, @min(version, 11));
        const seat = try Seat.create(self, proxy, name);
        self.seats.appendAssumeCapacity(seat);
        return seat.connectDevices();
    }
    // Bind only the versions whose events we consume. Registry ordering is
    // unspecified: managers and their seats may arrive in either order.
    inline for (.{
        .{ "wl_compositor", "compositor", 6, 6 },
        .{ "wl_shm", "shm", 1, 1 },
        .{ "xdg_wm_base", "shell", 1, 7 },
        .{ "zxdg_decoration_manager_v1", "decorations", 1, 1 },
        .{ "wp_viewporter", "viewporter", 1, 1 },
        .{ "wp_fractional_scale_manager_v1", "fractional", 1, 1 },
        .{ "wl_data_device_manager", "data_manager", 2, 3 },
        .{ "zwp_text_input_manager_v3", "text_manager", 1, 1 },
        .{ "wp_cursor_shape_manager_v1", "cursor_shapes", 1, 1 },
    }) |spec| {
        if (std.mem.eql(u8, class, spec[0])) {
            const names = if (comptime @hasField(@TypeOf(self.surface_names), spec[1])) &self.surface_names else &self.input_names;
            if (version < spec[2] or @field(names.*, spec[1]) != null) return;
            if (comptime !std.mem.eql(u8, spec[1], "shm")) {
                const proxy = try self.bind(spec[0], name, @min(version, spec[3]));
                @field(self, spec[1]) = proxy;
                if (comptime std.mem.eql(u8, spec[1], "shell")) try listen(c.xdg_wm_base_add_listener(proxy, &shell_listener, self));
            }
            @field(names.*, spec[1]) = name;
            if (comptime std.mem.eql(u8, spec[1], "viewporter") or std.mem.eql(u8, spec[1], "fractional")) {
                for (self.windows.items) |win| try win.connectScale();
            }
            if (comptime std.mem.eql(u8, spec[1], "compositor") or std.mem.eql(u8, spec[1], "shm") or std.mem.eql(u8, spec[1], "viewporter")) {
                if (self.cursor_shapes == null) for (self.seats.items) |seat| try seat.pointer.cursor(seat);
            }
            if (comptime @hasField(@TypeOf(self.input_names), spec[1])) {
                for (self.seats.items) |seat| {
                    if (comptime std.mem.eql(u8, spec[1], "cursor_shapes")) try seat.pointer.cursor(seat) else try seat.connectDevices();
                }
            }
            return;
        }
    }
}

fn globalRemove(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
    const self = from(data);
    // xdg_wm_base must outlive *all* its xdg_surfaces. Leave the inert
    // proxy with its existing windows while allowing a new binding.
    if (self.surface_names.shell == name) {
        const shell = self.shell.?;
        self.shell = null;
        self.surface_names.shell = null;
        var in_use = false;
        for (self.windows.items) |win| {
            if (win.retired_shell != null) continue;
            win.retired_shell = shell;
            in_use = true;
        }
        if (!in_use) c.xdg_wm_base_destroy(shell);
        return;
    }
    // The remaining surface objects outlive their factories. Keep existing
    // mappings intact, but never create another child from an inert global.
    inline for (.{
        .{ "compositor", c.wl_compositor_destroy },
        .{ "shm", c.wl_shm_destroy },
        .{ "decorations", c.zxdg_decoration_manager_v1_destroy },
        .{ "viewporter", c.wp_viewporter_destroy },
        .{ "fractional", c.wp_fractional_scale_manager_v1_destroy },
    }) |spec| {
        if (@field(self.surface_names, spec[0]) == name) {
            if (@field(self, spec[0])) |proxy| spec[1](proxy);
            @field(self, spec[0]) = null;
            @field(self.surface_names, spec[0]) = null;
            return;
        }
    }
    if (self.input_names.data_manager == name) {
        // Pipes already handed to us are display-owned and keep running.
        for (self.seats.items) |seat| seat.clipboard.deinit();
        c.wl_data_device_manager_destroy(self.data_manager);
        self.data_manager = null;
        self.input_names.data_manager = null;
        return;
    }
    if (self.input_names.text_manager == name) {
        for (self.seats.items) |seat| seat.ime.deinit();
        c.zwp_text_input_manager_v3_destroy(self.text_manager);
        self.text_manager = null;
        self.input_names.text_manager = null;
        return;
    }
    if (self.input_names.cursor_shapes == name) {
        c.wp_cursor_shape_manager_v1_destroy(self.cursor_shapes);
        self.cursor_shapes = null;
        self.input_names.cursor_shapes = null;
        for (self.seats.items) |seat| seat.pointer.cursor(seat) catch |err| self.fail(err);
        return;
    }
    for (self.seats.items, 0..) |seat, i| {
        if (seat.name != name) continue;
        _ = self.seats.swapRemove(i);
        seat.destroy();
        return;
    }
}

test "withdrawn factories never supply new cursors or windows and existing viewports survive" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = registry, .xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext };
    defer wl.deinit();
    try wl.addGlobal(1, "wl_compositor", 6);
    try wl.addGlobal(2, "xdg_wm_base", 1);
    try wl.addGlobal(3, "wp_viewporter", 1);
    try wl.addGlobal(4, "wp_fractional_scale_manager_v1", 1);
    try wl.addGlobal(5, "zxdg_decoration_manager_v1", 1);
    // Withdraw one provider before the first themed cursor, another after.
    try wl.addGlobal(10, "wl_shm", 1);
    try std.testing.expect(wl.shm == null);
    globalRemove(&wl, registry, 10);
    try std.testing.expect(try wl.cursorShm() == null);
    try wl.addGlobal(11, "wl_shm", 1);
    const shm = (try wl.cursorShm()).?;
    try std.testing.expect(try wl.cursorShm() == shm);
    globalRemove(&wl, registry, 11);
    try std.testing.expect(try wl.cursorShm() == null);
    var first: Window = undefined;
    try first.init(&wl, &wl, undefined);
    defer first.deinit();
    const viewport = first.viewport.?;
    const scale = first.fractional.?;
    globalRemove(&wl, registry, 4);
    globalRemove(&wl, registry, 5);
    var second: Window = undefined;
    try second.init(&wl, &wl, undefined);
    defer second.deinit();
    try std.testing.expect(second.viewport == null and second.fractional == null and second.decoration == null);
    globalRemove(&wl, registry, 3);
    try wl.addGlobal(6, "wp_viewporter", 1);
    try wl.addGlobal(7, "wp_fractional_scale_manager_v1", 1);
    var third: Window = undefined;
    try third.init(&wl, &wl, undefined);
    defer third.deinit();
    try std.testing.expect(second.viewport != null and second.fractional != null);
    try std.testing.expect(third.viewport != null and third.fractional != null);
    try std.testing.expect(first.viewport == viewport and first.fractional == scale and first.decoration != null);

    const shell = wl.shell.?;
    globalRemove(&wl, registry, 2);
    var replacement: Window = undefined;
    try std.testing.expectError(error.MissingWaylandGlobals, replacement.init(&wl, &wl, undefined));
    try wl.addGlobal(8, "xdg_wm_base", 7);
    globalRemove(&wl, registry, 1);
    try std.testing.expectError(error.MissingWaylandGlobals, replacement.init(&wl, &wl, undefined));
    try wl.addGlobal(9, "wl_compositor", 6);
    try replacement.init(&wl, &wl, undefined);
    defer replacement.deinit();
    globalRemove(&wl, registry, 8);
    try std.testing.expect(first.retired_shell == shell and third.retired_shell == shell);
    try std.testing.expect(replacement.retired_shell != null and replacement.retired_shell != shell);
}

test "late viewporter switches an integer surface to fractional scale on a serial-less frame" {
    const Events = struct {
        fn event(user: *anyopaque, ev: Event) !void {
            const width: *u32 = @ptrCast(@alignCast(user));
            width.* = ev.configure.width;
        }
    };
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = registry, .xkb = c.xkb_context_new(c.XKB_CONTEXT_NO_ENVIRONMENT_NAMES) orelse return error.XkbContext };
    defer wl.deinit();
    try wl.addGlobal(1, "wl_compositor", 6);
    try wl.addGlobal(2, "xdg_wm_base", 1);
    try wl.addGlobal(3, "wp_fractional_scale_manager_v1", 1);
    var width: u32 = 0;
    var win: Window = undefined;
    try win.init(&wl, &width, Events.event);
    defer win.deinit();
    win.configured = true;
    win.scale = 240;
    win.state.size = .{ .width = 802, .height = 600 };
    win.buffer = .{ .width = 1604, .height = 1200 };
    try win.requestFrame(false);
    // The second surface keeps the same integer scale throughout. It
    // still needs to move to the viewport on its next ordinary frame.
    var stable: Window = undefined;
    try stable.init(&wl, &width, Events.event);
    defer stable.deinit();
    stable.configured = true;
    stable.scale = win.scale;
    stable.state.size = win.state.size;
    stable.buffer = win.buffer;
    try stable.requestFrame(false);
    try wl.addGlobal(4, "wp_viewporter", 1);
    try wl.flush();
    var wire: [256]u32 = undefined;
    try std.testing.expect(c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))) > 0);
    const event = [_]u32{ c.wl_proxy_get_id(@ptrCast(win.fractional.?)), 12 << 16, 150 };
    try std.testing.expectEqual(@sizeOf(@TypeOf(event)), c.write(pair[1], &event, @sizeOf(@TypeOf(event))));
    try std.testing.expect(try wl.prepare());
    try wl.finish(&.{.{ .events = c.EPOLLIN, .data = .{ .fd = pair[0] } }});
    try std.testing.expectEqual(1003, width);
    try std.testing.expectEqual(1604, win.mapped.buffer.width);
    try win.requestFrame(true);
    try stable.requestFrame(true);
    try wl.flush();
    const expected = [_]u32{
        c.wl_proxy_get_id(@ptrCast(win.surface)),    (12 << 16) | c.WL_SURFACE_SET_BUFFER_SCALE,     1,
        c.wl_proxy_get_id(@ptrCast(win.viewport.?)), (16 << 16) | c.WP_VIEWPORT_SET_DESTINATION,     802,
        600,                                         c.wl_proxy_get_id(@ptrCast(stable.surface)),    (12 << 16) | c.WL_SURFACE_SET_BUFFER_SCALE,
        1,                                           c.wl_proxy_get_id(@ptrCast(stable.viewport.?)), (16 << 16) | c.WP_VIEWPORT_SET_DESTINATION,
        802,                                         600,
    };
    try std.testing.expectEqual(@sizeOf(@TypeOf(expected)), c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))));
    try std.testing.expectEqualSlices(u32, &expected, wire[0..expected.len]);
    try std.testing.expectEqual(1003, win.mapped.buffer.width);
}

test "replacing input managers reconnects existing seats without reviving a stale IME transaction" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    defer c.wl_registry_destroy(registry);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = registry, .xkb = undefined };
    defer {
        for (wl.seats.items) |seat| seat.destroy();
        wl.seats.deinit(alloc);
        if (wl.text_manager) |manager| c.zwp_text_input_manager_v3_destroy(manager);
        if (wl.data_manager) |manager| c.wl_data_device_manager_destroy(manager);
    }
    try wl.addGlobal(1, "wl_seat", 5);
    try wl.addGlobal(2, "wl_data_device_manager", 3);
    try wl.addGlobal(3, "zwp_text_input_manager_v3", 1);
    try wl.addGlobal(4, "wl_seat", 11);
    const first = wl.seats.items[0];
    const second = wl.seats.items[1];
    first.ime.serial = 42;
    try first.ime.commit.appendSlice(alloc, "previous seat transaction");
    globalRemove(&wl, registry, 2);
    try std.testing.expect(first.clipboard.device == null and second.clipboard.device == null);
    try std.testing.expect(first.ime.proxy != null and first.ime.serial == 42);
    try wl.addGlobal(5, "wl_data_device_manager", 2);
    globalRemove(&wl, registry, 3);
    try std.testing.expect(first.ime.proxy == null and second.ime.proxy == null);
    try wl.addGlobal(6, "zwp_text_input_manager_v3", 1);
    for (wl.seats.items) |seat| {
        try std.testing.expect(seat.clipboard.device != null and seat.ime.proxy != null);
        try std.testing.expect(seat.ime.serial == 0 and seat.ime.commit.items.len == 0);
    }
    globalRemove(&wl, registry, 1);
    try std.testing.expect(wl.seats.items.len == 1 and wl.seats.items[0] == second);
    if (wl.failure) |err| return err;
}

test "an event queued by a different reader after flush is delivered before rescheduling" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    var wl: Wayland = .{ .display = display, .fd = pair[0], .epfd = -1, .registry = undefined, .xkb = undefined };
    const callback = c.wl_display_sync(display) orelse return error.WaylandSync;
    defer c.wl_callback_destroy(callback);
    var observed: u32 = 0;
    const listener: c.struct_wl_callback_listener = .{ .done = struct {
        fn done(data: ?*anyopaque, _: ?*c.struct_wl_callback, serial: u32) callconv(.c) void {
            const value: *u32 = @ptrCast(@alignCast(data.?));
            value.* = serial;
        }
    }.done };
    try listen(c.wl_callback_add_listener(callback, &listener, &observed));
    try wl.flush();
    // wl_callback.done: object ID, size/opcode, callback data. Drain the
    // socket without dispatching the main queue, as a WSI reader would.
    const event = [_]u32{ c.wl_proxy_get_id(@ptrCast(callback)), 12 << 16, 42 };
    try std.testing.expectEqual(@sizeOf(@TypeOf(event)), c.write(pair[1], &event, @sizeOf(@TypeOf(event))));
    try std.testing.expectEqual(0, c.wl_display_prepare_read(display));
    try std.testing.expectEqual(0, c.wl_display_read_events(display));
    try std.testing.expect(!try wl.prepare());
    try std.testing.expectEqual(42, observed);
    try std.testing.expect(try wl.prepare());
    try wl.finish(&.{});
}

test {
    _ = Window;
    _ = Seat;
}
