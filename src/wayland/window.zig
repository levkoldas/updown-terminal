const std = @import("std");
const c = @import("c");
const Wayland = @import("../wayland.zig");
const Seat = @import("seat.zig");
const Ime = @import("ime.zig");
const alloc = std.heap.c_allocator;
const Window = @This();
const Handler = *const fn (*anyopaque, Wayland.Event) anyerror!void;
const Size = struct { width: i32 = 1004, height: i32 = 652 };
// The viewport stretches the rounded buffer to the exact logical size.
// Keep that mapping paired with the submitted frame even if a new
// configure arrives while the renderer is still producing its caret.
pub const Mapping = struct {
    logical: Size = .{},
    buffer: Size = .{},
};
const unbounded: Size = .{ .width = 0, .height = 0 };
const SavedSize = struct { size: Size = .{}, bounds: Size = unbounded };
const State = struct {
    size: Size = .{},
    bounds: Size = unbounded,
    maximized: bool = false,
    fullscreen: bool = false,
    suspended: bool = false,
    tiled: bool = false,
    constrained: u32 = 0,
    server_decorated: bool = false,
    can_maximize: bool = true,
    can_menu: bool = true,

    // Tiling flags may change beneath maximized or fullscreen geometry.
    // They don't turn a state-only configure into a return to normal size.
    fn mode(self: *const State) enum { floating, tiled, maximized, fullscreen } {
        if (self.fullscreen) return .fullscreen;
        if (self.maximized) return .maximized;
        return if (self.tiled) .tiled else .floating;
    }

    fn savedSize(self: *const State) SavedSize {
        return .{ .size = self.size, .bounds = self.bounds };
    }

    fn resizeEdges(self: State) ?u32 {
        if (self.server_decorated or self.fullscreen) return null;
        if (self.maximized) return 0;
        const all: u32 = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT | c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT | c.XDG_TOPLEVEL_RESIZE_EDGE_TOP | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
        return all & ~self.constrained;
    }
};

wl: *Wayland,
user: *anyopaque,
handler: Handler,
// Query live terminal interest once per pointer frame, before translating
// a hover into buffer pixels. Drags and cursor hit testing are independent.
wants_hover: ?*const fn (*anyopaque, bool) bool = null,
surface: *c.struct_wl_surface,
xdg: *c.struct_xdg_surface,
toplevel: *c.struct_xdg_toplevel,
retired_shell: ?*c.struct_xdg_wm_base = null,
decoration: ?*c.struct_zxdg_toplevel_decoration_v1 = null,
viewport: ?*c.struct_wp_viewport = null,
fractional: ?*c.struct_wp_fractional_scale_v1 = null,
fractional_received: bool = false,
state: State = .{},
pending: State = .{},
normal: SavedSize = .{},
// Fullscreen can cover a maximized window, and both can cover a tile.
// Only keep the modes still underneath the current configuration.
tile_size: ?SavedSize = null,
maximized_size: ?SavedSize = null,
scale: u32 = 120,
configured: bool = false,
serial: ?u32 = null,
scale_dirty: bool = true,
// The submitted integer buffer scale, or null once a viewport destination
// owns the mapping. Creating a viewport alone does not change surface state.
surface_factor: ?i32 = 1,
buffer: Size = .{},
mapped: Mapping = .{},
// Null means no client decorations; zero leaves just the title strip.
// Like mapped, change this only when submitting the matching configure.
resize_edges: ?u32 = (State{}).resizeEdges(),
frame: ?*c.struct_wl_callback = null,
seat: ?*Seat = null,
pointer_grab: ?*Seat = null,
last_click_seat: ?u32 = null,
scroll_stream: ?struct { seat: u32, source: ?u32 } = null,
focus_count: usize = 0,
rect: Ime.Rect = .{},
caret_pixels: ?Ime.Rect = null,
preedit_owner: ?*Ime = null,

pub fn init(self: *Window, wl: *Wayland, user: *anyopaque, handler: Handler) !void {
    if (wl.compositor == null or wl.shell == null) return error.MissingWaylandGlobals;
    const surface = c.wl_compositor_create_surface(wl.compositor) orelse return error.WaylandSurface;
    errdefer c.wl_surface_destroy(surface);
    const xdg = c.xdg_wm_base_get_xdg_surface(wl.shell, surface) orelse return error.XdgSurface;
    errdefer c.xdg_surface_destroy(xdg);
    const toplevel = c.xdg_surface_get_toplevel(xdg) orelse return error.XdgToplevel;
    errdefer c.xdg_toplevel_destroy(toplevel);
    self.* = .{ .wl = wl, .user = user, .handler = handler, .surface = surface, .xdg = xdg, .toplevel = toplevel };
    try Wayland.listen(c.wl_surface_add_listener(surface, &surface_listener, self));
    try Wayland.listen(c.xdg_surface_add_listener(xdg, &xdg_listener, self));
    try Wayland.listen(c.xdg_toplevel_add_listener(toplevel, &toplevel_listener, self));
    c.xdg_toplevel_set_app_id(toplevel, "updown");
    c.xdg_toplevel_set_title(toplevel, "Updown");
    c.xdg_toplevel_set_min_size(toplevel, 240, 160);

    errdefer self.destroyExtensions();
    if (wl.decorations) |manager| {
        self.decoration = c.zxdg_decoration_manager_v1_get_toplevel_decoration(manager, toplevel) orelse return error.XdgDecoration;
        try Wayland.listen(c.zxdg_toplevel_decoration_v1_add_listener(self.decoration, &decoration_listener, self));
        c.zxdg_toplevel_decoration_v1_set_mode(self.decoration, c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }
    try self.connectScale();
    try wl.windows.append(alloc, self);
    // xdg-shell requires an empty initial commit. Only WSI commits buffers.
    c.wl_surface_commit(surface);
}

pub fn connectScale(self: *Window) !void {
    if (self.viewport != null) return;
    const viewporter = self.wl.viewporter orelse return;
    const fractional = self.wl.fractional orelse return;
    self.viewport = c.wp_viewporter_get_viewport(viewporter, self.surface) orelse return error.WaylandViewport;
    self.fractional = c.wp_fractional_scale_manager_v1_get_fractional_scale(fractional, self.surface) orelse return error.WaylandFractionalScale;
    try Wayland.listen(c.wp_fractional_scale_v1_add_listener(self.fractional, &fractional_listener, self));
    // A late manager may prefer exactly the integer scale already in
    // use. Switch to a unit buffer scale on the next submission even
    // when there is no resize to invalidate the mapping.
    self.scale_dirty = true;
}

fn destroyExtensions(self: *Window) void {
    if (self.fractional) |proxy| c.wp_fractional_scale_v1_destroy(proxy);
    if (self.viewport) |proxy| c.wp_viewport_destroy(proxy);
    if (self.decoration) |proxy| c.zxdg_toplevel_decoration_v1_destroy(proxy);
}

pub fn deinit(self: *Window) void {
    self.wl.transfers.cancel(self);
    for (self.wl.seats.items) |seat| seat.detach(self);
    const windows = &self.wl.windows;
    _ = windows.swapRemove(std.mem.findScalar(*Window, windows.items, self).?);
    if (self.frame) |proxy| c.wl_callback_destroy(proxy);
    self.destroyExtensions();
    c.xdg_toplevel_destroy(self.toplevel);
    c.xdg_surface_destroy(self.xdg);
    if (self.retired_shell) |shell| {
        for (windows.items) |win| {
            if (win.retired_shell == shell) break;
        } else c.xdg_wm_base_destroy(shell);
    }
    c.wl_surface_destroy(self.surface);
}

pub fn emit(self: *Window, event: Wayland.Event) void {
    if (self.wl.failure != null) return;
    self.handler(self.user, event) catch |err| self.wl.fail(err);
}

// A serial is valid for the seat that triggered this action. Do not keep a
// last-used seat across focus changes, capability removal, or window moves.
pub fn emitInput(self: *Window, seat: *Seat, event: Wayland.Event) void {
    self.seat = seat;
    defer self.seat = null;
    self.emit(event);
}

/// Takes ownership of c_allocator memory on success only.
pub fn copy(self: *Window, text: []u8) !void {
    const seat = self.seat orelse return error.NoInputSerial;
    try seat.clipboard.copy(seat, text);
}

pub fn paste(self: *Window) !void {
    const seat = self.seat orelse return;
    try self.wl.transfers.paste(self, &seat.clipboard);
}

pub fn cursorRect(self: *Window, x: i32, y: i32, width: i32, height: i32) void {
    // Typing usually moves only the column. Keep the exact edge rounding
    // of the stationary axis until requestFrame invalidates the mapping.
    const old = self.caret_pixels;
    const horizontal = old == null or old.?.x != x or old.?.width != width;
    const vertical = old == null or old.?.y != y or old.?.height != height;
    if (!horizontal and !vertical) return;
    self.caret_pixels = .{ .x = x, .y = y, .width = width, .height = height };
    const map = self.mapped;
    const rect: Ime.Rect = if (horizontal and vertical) Ime.Rect.fromPixels(x, y, width, height, map) else if (horizontal) blk: {
        const axis = Ime.Rect.axis(x, width, map.logical.width, map.buffer.width);
        break :blk .{ .x = axis.start, .width = axis.length, .y = self.rect.y, .height = self.rect.height };
    } else blk: {
        const axis = Ime.Rect.axis(y, height, map.logical.height, map.buffer.height);
        break :blk .{ .x = self.rect.x, .width = self.rect.width, .y = axis.start, .height = axis.length };
    };
    if (std.meta.eql(self.rect, rect)) return;
    self.rect = rect;
    if (self.wl.text_manager == null) return;
    for (self.wl.seats.items) |seat| {
        if (seat.ime.focus == self) seat.ime.update();
    }
}

pub fn requestFrame(self: *Window, reuse: bool) !void {
    std.debug.assert(self.configured);
    // Keep configure and viewport requests on the same side of the last
    // in-flight WSI commit. A configure can arrive while that frame draws.
    var update_cursor = false;
    if (self.scale_dirty) {
        const resized = !std.meta.eql(self.state.size, self.mapped.logical);
        if (self.viewport) |viewport| {
            // The managers can arrive after the first integer-scaled frame.
            // Switch both requests together, even on a scale-only frame
            // with no new xdg configure. Neither belongs on the old buffer.
            if (self.surface_factor) |factor| {
                if (factor != 1) c.wl_surface_set_buffer_scale(self.surface, 1);
            }
            if (self.surface_factor != null or resized) c.wp_viewport_set_destination(viewport, self.state.size.width, self.state.size.height);
            self.surface_factor = null;
        } else {
            const factor: i32 = @intCast(self.scale / 120);
            if (factor != self.surface_factor) c.wl_surface_set_buffer_scale(self.surface, factor);
            self.surface_factor = factor;
        }
        // Only the right and bottom grips move with the window extent.
        // A theme can additionally take its bootstrap scale from this window.
        const moving_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT | c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM;
        update_cursor = (resized and (self.resize_edges orelse 0) & moving_edges != 0) or self.wl.cursor_shapes == null;
        if (resized or !std.meta.eql(self.buffer, self.mapped.buffer)) self.caret_pixels = null;
        self.mapped = .{ .logical = self.state.size, .buffer = self.buffer };
        self.scale_dirty = false;
    }
    if (self.serial) |serial| {
        const edges = self.state.resizeEdges();
        update_cursor = update_cursor or self.resize_edges != edges;
        self.resize_edges = edges;
        c.xdg_surface_ack_configure(self.xdg, serial);
        self.serial = null;
    }
    if (update_cursor) {
        for (self.wl.seats.items) |seat| {
            if (seat.pointer.focus == self) try seat.pointer.cursor(seat);
        }
    }
    // A frame callback only takes effect on commit. Reuse the outstanding
    // request when the last capture didn't produce any new pixels.
    if (reuse) return;
    if (self.frame) |old| c.wl_callback_destroy(old);
    self.frame = c.wl_surface_frame(self.surface);
    const callback = self.frame orelse return error.WaylandFrame;
    try Wayland.listen(c.wl_callback_add_listener(callback, &frame_listener, self));
}

const surface_listener = Wayland.surfaceListener(preferredScale);
const toplevel_listener: c.struct_xdg_toplevel_listener = .{
    .configure = toplevelConfigure,
    .close = close,
    .configure_bounds = configureBounds,
    .wm_capabilities = capabilities,
};
const xdg_listener: c.struct_xdg_surface_listener = .{ .configure = configure };
const fractional_listener: c.struct_wp_fractional_scale_v1_listener = .{ .preferred_scale = fractionalScale };
const decoration_listener: c.struct_zxdg_toplevel_decoration_v1_listener = .{ .configure = decorationConfigure };
const frame_listener: c.struct_wl_callback_listener = .{ .done = frameDone };

fn from(data: ?*anyopaque) *Window {
    return @ptrCast(@alignCast(data.?));
}

fn capabilities(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, caps: [*c]c.struct_wl_array) callconv(.c) void {
    const state = &from(data).pending;
    state.can_maximize = false;
    state.can_menu = false;
    for (Wayland.words(caps)) |item| switch (item) {
        c.XDG_TOPLEVEL_WM_CAPABILITIES_MAXIMIZE => state.can_maximize = true,
        c.XDG_TOPLEVEL_WM_CAPABILITIES_WINDOW_MENU => state.can_menu = true,
        else => {},
    };
}

fn configureBounds(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32) callconv(.c) void {
    from(data).pending.bounds = .{ .width = width, .height = height };
}

fn decorationConfigure(data: ?*anyopaque, _: ?*c.struct_zxdg_toplevel_decoration_v1, mode: u32) callconv(.c) void {
    from(data).pending.server_decorated = mode == c.ZXDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE;
}

fn dimension(hint: i32, normal: i32, bound: i32) i32 {
    if (hint > 0) return hint;
    return if (bound > 0) @min(normal, bound) else normal;
}

fn toplevelConfigure(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel, width: i32, height: i32, states: [*c]c.struct_wl_array) callconv(.c) void {
    const self = from(data);
    self.pending.maximized = false;
    self.pending.fullscreen = false;
    self.pending.suspended = false;
    self.pending.tiled = false;
    self.pending.constrained = 0;
    for (Wayland.words(states)) |item| switch (item) {
        c.XDG_TOPLEVEL_STATE_MAXIMIZED => self.pending.maximized = true,
        c.XDG_TOPLEVEL_STATE_FULLSCREEN => self.pending.fullscreen = true,
        c.XDG_TOPLEVEL_STATE_SUSPENDED => self.pending.suspended = true,
        c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_TILED_RIGHT, c.XDG_TOPLEVEL_STATE_TILED_TOP, c.XDG_TOPLEVEL_STATE_TILED_BOTTOM => self.pending.tiled = true,
        c.XDG_TOPLEVEL_STATE_CONSTRAINED_LEFT => self.pending.constrained |= c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT,
        c.XDG_TOPLEVEL_STATE_CONSTRAINED_RIGHT => self.pending.constrained |= c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
        c.XDG_TOPLEVEL_STATE_CONSTRAINED_TOP => self.pending.constrained |= c.XDG_TOPLEVEL_RESIZE_EDGE_TOP,
        c.XDG_TOPLEVEL_STATE_CONSTRAINED_BOTTOM => self.pending.constrained |= c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM,
        else => {},
    };
    // Interactive resizes usually specify both axes. Only unspecified
    // dimensions need to consult the saved geometry or work-area hints.
    if (width > 0 and height > 0) {
        self.pending.size = .{ .width = width, .height = height };
        return;
    }
    // A state-only configure may leave either dimension up to us. Keep
    // the current tiled/maximized geometry until that mode actually ends;
    // the saved floating size belongs to the return to normal mode.
    const mode = self.state.mode();
    const next = self.pending.mode();
    const same_mode = next == mode;
    // When adding a mode, inherit unspecified axes from the immediately
    // covered geometry. A fullscreen request over a maximized window must
    // not shrink back to the last floating width.
    const fallback = if (same_mode) self.state.savedSize() else switch (next) {
        .tiled => self.tile_size orelse self.normal,
        .maximized => self.maximized_size orelse self.tile_size orelse self.normal,
        .floating => self.normal,
        .fullscreen => self.state.savedSize(),
    };
    // An explicit size can exceed the suggested work area. Restoring a
    // covered mode must not clamp it to the same suggestion a second time.
    // A changed bound still applies independently on the affected axis.
    const bounds = if (same_mode and mode != .floating) unbounded else self.pending.bounds;
    self.pending.size = .{
        .width = dimension(width, fallback.size.width, if (fallback.bounds.width != bounds.width) bounds.width else 0),
        .height = dimension(height, fallback.size.height, if (fallback.bounds.height != bounds.height) bounds.height else 0),
    };
}

fn configure(data: ?*anyopaque, _: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
    const self = from(data);
    const queued = self.serial != null;
    const resized = !self.configured or !std.meta.eql(self.state.size, self.pending.size);
    const visibility_changed = self.state.suspended != self.pending.suspended;
    self.serial = serial;
    self.state = self.pending;
    switch (self.state.mode()) {
        .floating => {
            self.normal = self.state.savedSize();
            self.tile_size = null;
            self.maximized_size = null;
        },
        .tiled => {
            self.tile_size = self.state.savedSize();
            self.maximized_size = null;
        },
        .maximized => self.maximized_size = self.state.savedSize(),
        .fullscreen => {},
    }
    self.configured = true;
    // A suspended window may not submit the queued frame until resume.
    if (resized) self.resize() else if (!queued or visibility_changed) self.emitConfigure();
}

fn close(data: ?*anyopaque, _: ?*c.struct_xdg_toplevel) callconv(.c) void {
    from(data).emit(.close);
}

fn frameDone(data: ?*anyopaque, proxy: ?*c.struct_wl_callback, _: u32) callconv(.c) void {
    const self = from(data);
    c.wl_callback_destroy(proxy);
    self.frame = null;
    self.emit(.frame);
}

fn physical(logical: i32, scale: u32) !i32 {
    // fractional-scale-v1 specifies halfway away from zero for toplevels.
    const size = (@as(u64, @intCast(logical)) * scale + 60) / 120;
    if (size > std.math.maxInt(i32)) return error.InvalidWaylandSize;
    return @intCast(@max(size, 1));
}

fn resize(self: *Window) void {
    const size = self.state.size;
    self.scale_dirty = true;
    self.buffer = .{
        .width = physical(size.width, self.scale) catch |err| return self.wl.fail(err),
        .height = physical(size.height, self.scale) catch |err| return self.wl.fail(err),
    };
    self.emitConfigure();
}

fn emitConfigure(self: *Window) void {
    self.emit(.{ .configure = .{
        .width = @intCast(self.buffer.width),
        .height = @intCast(self.buffer.height),
        .scale = self.scale,
    } });
}

fn setScale(self: *Window, scale: u32) void {
    if (self.scale == scale) return;
    if (scale == 0) return self.wl.fail(error.InvalidWaylandScale);
    self.scale = scale;
    if (self.configured) self.resize();
}

fn fractionalScale(data: ?*anyopaque, _: ?*c.struct_wp_fractional_scale_v1, scale: u32) callconv(.c) void {
    const self = from(data);
    self.fractional_received = true;
    self.setScale(scale);
}

fn preferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
    const self = from(data);
    // Binding fractional-scale doesn't guarantee a preference has been
    // sent. Honor the integer hint until the first fractional-scale event.
    if (!self.fractional_received) self.setScale(Wayland.integerScale(factor) catch |err| return self.wl.fail(err));
}

test "toplevel half pixels round up and unset dimensions restore normal size" {
    try std.testing.expectEqual(1003, try physical(802, 150));
    try std.testing.expectEqual(1001, try physical(801, 150));
    try std.testing.expectEqual(800, dimension(0, 1004, 800));
    try std.testing.expectEqual(1004, dimension(0, 1004, 0));
    try std.testing.expectEqual(1024, dimension(1024, 1004, 800));
    try std.testing.expectError(error.InvalidWaylandSize, physical(std.math.maxInt(i32), 240));
    try std.testing.expectError(error.InvalidWaylandScale, Wayland.integerScale(std.math.maxInt(i32)));
}

test "each surface applies its preferred scale without overriding fractional scaling" {
    const Events = struct {
        fn resizeEvent(user: *anyopaque, ev: Wayland.Event) !void {
            const width: *u32 = @ptrCast(@alignCast(user));
            width.* = ev.configure.width;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    wl.seats = .empty;
    var widths: [2]u32 = @splat(0);
    var a: Window = .{ .wl = &wl, .user = &widths[0], .handler = Events.resizeEvent, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var b: Window = .{ .wl = &wl, .user = &widths[1], .handler = Events.resizeEvent, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    b.fractional = @ptrCast(&b);
    a.pending.size.width = 802;
    b.pending.size.width = 802;
    preferredScale(&a, null, 2);
    preferredScale(&b, null, 2);
    configure(&a, null, 1);
    configure(&b, null, 2);
    try std.testing.expectEqual([2]u32{ 1604, 1604 }, widths);
    fractionalScale(&b, b.fractional, 150);
    try std.testing.expectEqual([2]u32{ 1604, 1003 }, widths);
    preferredScale(&b, null, 2);
    preferredScale(&a, null, 1);
    try std.testing.expectEqual([2]u32{ 802, 1003 }, widths);
    if (wl.failure) |err| return err;
}

test "the same pixel caret is remapped on a scale-only frame" {
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var win: Window = .{ .wl = &wl, .user = undefined, .handler = undefined, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.cursorRect(10, 15, 10, 15);
    try std.testing.expectEqual(10, win.rect.x);
    win.configured = true;
    win.viewport = @ptrCast(&win);
    win.surface_factor = null;
    win.state.size = .{ .width = 800, .height = 600 };
    win.mapped = .{ .logical = win.state.size, .buffer = win.state.size };
    win.buffer = .{ .width = 1000, .height = 750 };
    win.scale = 150;
    try win.requestFrame(true);
    win.cursorRect(10, 15, 10, 15);
    try std.testing.expectEqual(Ime.Rect{ .x = 8, .y = 12, .width = 8, .height = 12 }, win.rect);
    win.cursorRect(-1, 15, 10, 15);
    try std.testing.expectEqual(Ime.Rect{ .x = -1, .y = 12, .width = 9, .height = 12 }, win.rect);
    win.cursorRect(-1, 15, 10, 16);
    try std.testing.expectEqual(Ime.Rect{ .x = -1, .y = 12, .width = 9, .height = 13 }, win.rect);
}

test "same-size configures use the latest constraints and serial without replacing the queued frame" {
    const Events = struct {
        fn resizeEvent(user: *anyopaque, ev: Wayland.Event) !void {
            const width: *u32 = @ptrCast(@alignCast(user));
            if (width.* == ev.configure.width) return error.DuplicateResize;
            width.* = ev.configure.width;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var width: u32 = 0;
    var win: Window = .{ .wl = &wl, .user = &width, .handler = Events.resizeEvent, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.pending.size.width = 802;
    configure(&win, null, 1);
    fractionalScale(&win, null, 150);
    win.pending.constrained = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    configure(&win, null, 2);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(1003, width);
    try std.testing.expectEqual(2, win.serial.?);
    try std.testing.expectEqual(@as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT), win.state.constrained);
}

test "suspend and resume notify with an unacked serial and preserve fullscreen geometry" {
    const Output = struct {
        win: *Window,
        count: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            try std.testing.expectEqual(1080, ev.configure.height);
            try std.testing.expectEqual(self.count == 1, self.win.state.suspended);
            self.count += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Window = undefined;
    var output: Output = .{ .win = &win };
    win = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var modes = [_]u32{ c.XDG_TOPLEVEL_STATE_FULLSCREEN, c.XDG_TOPLEVEL_STATE_SUSPENDED };
    var states: c.struct_wl_array = .{ .size = @sizeOf(u32), .data = &modes };
    configureBounds(&win, null, 1920, 1040);
    toplevelConfigure(&win, null, 1920, 1080, &states);
    configure(&win, null, 1);
    states.size = @sizeOf(@TypeOf(modes));
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 2);
    configure(&win, null, 3);
    states.size = @sizeOf(u32);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 4);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(3, output.count);
    try std.testing.expectEqual(4, win.serial.?);
}

test "a state-only configure does not undo an explicit floating resize past suggested bounds" {
    const Events = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const width: *u32 = @ptrCast(@alignCast(user));
            width.* = ev.configure.width;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var width: u32 = 0;
    var win: Window = .{ .wl = &wl, .user = &width, .handler = Events.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var states: c.struct_wl_array = .{};
    configureBounds(&win, null, 800, 600);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 1);
    try std.testing.expectEqual(800, width);
    toplevelConfigure(&win, null, 900, 700, &states);
    configure(&win, null, 2);
    try std.testing.expectEqual(900, width);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 3);
    try std.testing.expectEqual(900, width);
    try std.testing.expectEqual(700, win.state.size.height);
    configureBounds(&win, null, 800, 560);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 4);
    try std.testing.expectEqual(900, width);
    try std.testing.expectEqual(560, win.state.size.height);
    configureBounds(&win, null, 720, 540);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 5);
    try std.testing.expectEqual(720, width);
    try std.testing.expectEqual(540, win.state.size.height);

    var modes = [_]u32{ c.XDG_TOPLEVEL_STATE_FULLSCREEN, c.XDG_TOPLEVEL_STATE_MAXIMIZED };
    states = .{ .size = @sizeOf(@TypeOf(modes)), .data = &modes };
    toplevelConfigure(&win, null, 1920, 1080, &states);
    configure(&win, null, 6);
    states.size = @sizeOf(u32);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 7);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(1920, width);
    try std.testing.expectEqual(1080, win.state.size.height);
}

test "leaving fullscreen and maximize restores each underlying size for unspecified dimensions" {
    const Events = struct {
        fn resizeEvent(user: *anyopaque, ev: Wayland.Event) !void {
            const size: *[2]u32 = @ptrCast(@alignCast(user));
            size.* = .{ ev.configure.width, ev.configure.height };
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var size: [2]u32 = undefined;
    var win: Window = .{ .wl = &wl, .user = &size, .handler = Events.resizeEvent, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var modes = [_]u32{ c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_MAXIMIZED, c.XDG_TOPLEVEL_STATE_FULLSCREEN };
    var states: c.struct_wl_array = .{ .data = &modes };
    // The compositor explicitly sized all three modes above these hints.
    configureBounds(&win, null, 750, 480);
    toplevelConfigure(&win, null, 800, 500, &states);
    configure(&win, null, 1);
    states.size = @sizeOf(u32);
    toplevelConfigure(&win, null, 960, 1020, &states);
    configure(&win, null, 2);
    states.size *= 2;
    toplevelConfigure(&win, null, 1920, 1040, &states);
    configure(&win, null, 3);
    states.size = @sizeOf(@TypeOf(modes));
    toplevelConfigure(&win, null, 1920, 1080, &states);
    configure(&win, null, 4);
    states.size -= @sizeOf(u32);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 5);
    try std.testing.expectEqual([2]u32{ 1920, 1040 }, size);
    states.size -= @sizeOf(u32);
    toplevelConfigure(&win, null, 930, 0, &states);
    configure(&win, null, 6);
    try std.testing.expectEqual([2]u32{ 930, 1020 }, size);
    states.size = 0;
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 7);
    try std.testing.expectEqual([2]u32{ 800, 500 }, size);

    states.size = @sizeOf(@TypeOf(modes));
    configureBounds(&win, null, 750, 450);
    toplevelConfigure(&win, null, 1920, 1080, &states);
    configure(&win, null, 8);
    states.size = 0;
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 9);
    try std.testing.expectEqual([2]u32{ 800, 450 }, size);

    // Each covering mode specifies just one axis. A change of work area
    // still constrains the other axis, even when inheriting a larger tile.
    states.size = @sizeOf(u32);
    toplevelConfigure(&win, null, 980, 990, &states);
    configure(&win, null, 10);
    states.size *= 2;
    toplevelConfigure(&win, null, 1920, 0, &states);
    configure(&win, null, 11);
    try std.testing.expectEqual([2]u32{ 1920, 990 }, size);
    states.size = @sizeOf(@TypeOf(modes));
    toplevelConfigure(&win, null, 0, 1080, &states);
    configure(&win, null, 12);
    try std.testing.expectEqual([2]u32{ 1920, 1080 }, size);
    states.size -= @sizeOf(u32);
    configureBounds(&win, null, 1600, 900);
    toplevelConfigure(&win, null, 0, 0, &states);
    configure(&win, null, 13);
    try std.testing.expectEqual([2]u32{ 1600, 900 }, size);
    if (wl.failure) |err| return err;
}

test "untile restores floating geometry and clears constrained edges" {
    const Events = struct {
        fn resizeEvent(user: *anyopaque, ev: Wayland.Event) !void {
            const width: *u32 = @ptrCast(@alignCast(user));
            width.* = ev.configure.width;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    wl.seats = .empty;
    var width: u32 = 0;
    var win: Window = .{ .wl = &wl, .user = &width, .handler = Events.resizeEvent, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var empty: c.struct_wl_array = .{};
    var states = [_]u32{ c.XDG_TOPLEVEL_STATE_TILED_LEFT, c.XDG_TOPLEVEL_STATE_CONSTRAINED_TOP };
    var tiled: c.struct_wl_array = .{ .size = @sizeOf(@TypeOf(states)), .data = &states };
    toplevelConfigure(&win, null, 850, 500, &empty);
    configure(&win, null, 1);
    toplevelConfigure(&win, null, 600, 1000, &tiled);
    configure(&win, null, 2);
    try std.testing.expectEqual(600, width);
    try std.testing.expectEqual(@as(u32, c.XDG_TOPLEVEL_RESIZE_EDGE_TOP), win.state.constrained);
    toplevelConfigure(&win, null, 0, 0, &tiled);
    configure(&win, null, 3);
    try std.testing.expectEqual(600, width);
    try std.testing.expectEqual(1000, win.state.size.height);
    toplevelConfigure(&win, null, 640, 0, &tiled);
    configure(&win, null, 4);
    try std.testing.expectEqual(640, width);
    try std.testing.expectEqual(1000, win.state.size.height);
    toplevelConfigure(&win, null, 0, 0, &empty);
    configure(&win, null, 5);
    try std.testing.expectEqual(850, width);
    try std.testing.expectEqual(500, win.state.size.height);
    try std.testing.expectEqual(0, win.state.constrained);
    if (wl.failure) |err| return err;
}
