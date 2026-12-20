const std = @import("std");
const c = @import("c");
const Wayland = @import("../wayland.zig");
const Seat = @import("seat.zig");
const Pointer = @This();
const Action = @FieldType(Wayland.Pointer, "action");
const Mods = @FieldType(Wayland.Pointer, "mods");

proxy: ?*c.struct_wl_pointer = null,
focus: ?*Wayland.Window = null,
enter_serial: u32 = 0,
x: f64 = 0,
y: f64 = 0,
held: u8 = 0,
// Presses owned by decorations or blocked by another seat are still
// physically down. Their drags aren't button-free terminal motion.
ignored: u8 = 0,
pending_motion: ?Mods = null,
frame_mapping: ?FrameMapping = null,
cursor_dirty: bool = false,
click: Click = .{},
title_return: ?*Wayland.Window = null,
scroll: ?Scroll = null,
// Only a second gesture before frame needs storage. axis_source can
// follow both, so neither gesture can be delivered early.
stopped: std.ArrayList(Scroll) = .empty,
axis_source: ?u32 = null,
shape_device: ?*c.struct_wp_cursor_shape_device_v1 = null,
surface: ?*c.struct_wl_surface = null,
viewport: ?*c.struct_wp_viewport = null,
theme: ?*c.struct_wl_cursor_theme = null,
theme_scale: u32 = 0,
buffer_factor: u32 = 1,
surface_scale: ?u32 = null,
shape: ?Shape = null,

pub fn init(self: *Pointer, seat: *Seat) !void {
    self.proxy = c.wl_seat_get_pointer(seat.proxy) orelse return error.WaylandPointer;
    errdefer self.deinit(seat);
    try Wayland.listen(c.wl_pointer_add_listener(self.proxy, &listener, seat));
}

pub fn deinit(self: *Pointer, seat: *Seat) void {
    self.finishScroll(seat.name);
    self.flushFrame();
    self.stopped.deinit(std.heap.c_allocator);
    self.cancelGrab(seat);
    if (self.shape_device) |device| c.wp_cursor_shape_device_v1_destroy(device);
    if (self.proxy) |proxy| c.wl_pointer_release(proxy);
    self.releaseTheme();
    self.* = .{};
}

fn releaseTheme(self: *Pointer) void {
    if (self.viewport) |viewport| c.wp_viewport_destroy(viewport);
    if (self.surface) |surface| c.wl_surface_destroy(surface);
    if (self.theme) |theme| c.wl_cursor_theme_destroy(theme);
    self.viewport = null;
    self.surface = null;
    self.theme = null;
    self.theme_scale = 0;
    self.buffer_factor = 1;
    self.surface_scale = null;
}

pub fn reset(self: *Pointer) void {
    if (self.held != 0) self.focus.?.pointer_grab = null;
    self.focus = null;
    self.held = 0;
    self.ignored = 0;
    self.pending_motion = null;
    self.frame_mapping = null;
    self.cursor_dirty = false;
    self.click = .{};
    self.title_return = null;
    self.shape = null;
}

// The submitted decoration and resize constraints can change without a
// size change. A button must use the same grips as its position, even if
// a newer configure has already changed the live cursor shape.
const FrameMapping = struct {
    map: Wayland.Window.Mapping,
    edges: ?u32,

    fn capture(win: *const Wayland.Window) FrameMapping {
        return .{ .map = win.mapped, .edges = win.resize_edges };
    }
};

const Click = struct {
    target: Shape = .text,
    button: u32 = 0,
    count: u32 = 0,
    shift: bool = false,
    time: u32 = 0,
    x: f64 = 0,
    y: f64 = 0,

    fn near(self: Click, x: f64, y: f64) bool {
        return @abs(self.x - x) <= 4 and @abs(self.y - y) <= 4;
    }

    fn press(self: *Click, target: Shape, number: u32, time: u32, x: f64, y: f64, shift: bool) void {
        // Shift routes a press away from a mouse-reporting application to
        // local selection. Its first click must not trigger double-click copy.
        const again = self.target == target and self.button == number and self.shift == shift and time -% self.time <= 400 and self.near(x, y);
        self.* = .{ .target = target, .button = number, .shift = shift, .time = time, .x = x, .y = y, .count = if (again) self.count +| 1 else 1 };
    }
};

const Scroll = struct {
    // axis is also sent for wheel steps. Use it only for continuous sources
    // lacking the more precise axis_value120/axis_discrete companion event.
    // Both axes in a diagonal swipe form one vector. The first component
    // owns it even across leave/enter; null rejects the entire gesture.
    target: ?*Wayland.Window,
    seat: u32 = undefined,
    stop: enum { none, focus, axis } = .none,
    discrete_pending: bool = false,
    position: [2]f64 = undefined,
    // Accumulate the original 24.8 fixed-point distances. A legacy
    // discrete step replaces its coupled axis, not the entire vector.
    distance: i64 = 0,
    value120: ?i64 = null,
    mods: Mods = .{},

    const step = 10 * 256;

    fn begin(self: *const Scroll, win: *Wayland.Window, source: ?u32) bool {
        const previous = win.scroll_stream;
        win.scroll_stream = .{ .seat = self.seat, .source = source };
        return previous == null or !std.meta.eql(previous.?, win.scroll_stream.?);
    }

    fn amount(self: *const Scroll) f64 {
        return if (self.value120) |units| @as(f64, @floatFromInt(units)) / 120 else @as(f64, @floatFromInt(self.distance)) / step;
    }
};

const listener: c.struct_wl_pointer_listener = .{
    .enter = enter,
    .leave = leave,
    .motion = motion,
    .button = button,
    .axis = axis,
    .frame = frame,
    .axis_source = axisSource,
    .axis_stop = axisStop,
    .axis_discrete = axisDiscrete,
    .axis_value120 = axisValue120,
    .axis_relative_direction = axisDirection,
    .warp = warp,
};

fn enter(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface, x: i32, y: i32) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.pointer;
    const win = seat.wl.window(surface);
    if (self.title_return != win) self.click = .{};
    self.title_return = null;
    self.focus = win orelse return;
    self.enter_serial = serial;
    self.move(x, y, seat.keyboard.mods);
}

fn leave(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, _: ?*c.struct_wl_surface) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.pointer;
    // xdg_toplevel.move takes pointer focus even when the user just clicks.
    // Keep the first title click only for a return to this same surface.
    const win = self.focus;
    const click = self.click;
    self.finishScroll(seat.name);
    // Finish a drag's accumulated wheel before its synthetic release.
    // A direction or horizontal component alone has no vertical amount
    // yet: keep the original target for its coupled axis through frame.
    if (self.held != 0 and self.scroll != null and self.scroll.?.target == win and
        (self.scroll.?.distance != 0 or self.scroll.?.value120 != null))
    {
        self.flushFrame();
        self.scroll = .{ .target = null };
    } else self.flushMotion();
    self.cancelGrab(seat);
    if (click.target == .title and click.button == 1 and click.count == 1) {
        self.title_return = win;
        self.click = click;
    }
}

fn finishScroll(self: *Pointer, seat: u32) void {
    const win = self.focus orelse return;
    // Enter serials authorize cursor changes, not unique gesture IDs.
    // A final wheel frame still belongs to the old focus; retire its
    // fraction after delivering it, even on reentry to the same window.
    if (self.scroll) |*scroll| {
        if (scroll.target == win) {
            if (scroll.stop == .none) scroll.stop = .focus;
            return;
        }
    }
    endScroll(win, seat);
}

fn cancelGrab(self: *Pointer, seat: *Seat) void {
    // The compositor need not send releases after the pointer leaves or
    // loses its capability. Complete only presses delivered to the terminal.
    while (self.held != 0) {
        const number: u32 = @as(u32, @ctz(self.held)) + 1;
        self.held &= self.held - 1;
        // A synthetic button-up has no input serial of its own.
        self.send(null, .release, number, seat.keyboard.mods);
    }
    self.reset();
}

fn motion(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, x: i32, y: i32) callconv(.c) void {
    const seat = Seat.from(data);
    seat.pointer.move(x, y, seat.keyboard.mods);
}

fn warp(data: ?*anyopaque, _: ?*c.struct_wl_pointer, x: i32, y: i32) callconv(.c) void {
    const seat = Seat.from(data);
    seat.pointer.move(x, y, seat.keyboard.mods);
}

fn blocked(self: *const Pointer, win: *const Wayland.Window) bool {
    const owner = win.pointer_grab orelse return false;
    return &owner.pointer != self;
}

fn move(self: *Pointer, x: i32, y: i32, mods: Mods) void {
    const win = self.focus orelse return;
    self.x = fixed(x);
    self.y = fixed(y);
    // A drag away and back can be hidden by frame coalescing. It must not
    // make the next click a double-click copy at the original position.
    if (self.held | self.ignored != 0 and self.click.button != 0 and !self.click.near(self.x, self.y)) self.click = .{};
    // The other seat may release before our frame. Keep the new cursor
    // position for subsequent clicks, but never replay a blocked motion.
    // A render submission can change the viewport before wl_pointer.frame.
    // The last motion, warp or enter also locates buttons and wheel events
    // in this frame, even after a button has flushed the motion itself.
    self.frame_mapping = FrameMapping.capture(win);
    self.pending_motion = if (self.blocked(win) or (self.held == 0 and self.ignored != 0)) null else mods;
    // During an implicit grab hit() always returns text, independent of
    // position. Only the last release needs to reconsider the decoration.
    // On a decorated or fullscreen surface movement cannot change a text
    // cursor. Changes to the decoration mode and scale update it on configure.
    if (self.held == 0 and (self.shape != .text or win.resize_edges != null)) self.cursor_dirty = true;
}

fn flushMotion(self: *Pointer) void {
    const pending = self.pending_motion orelse return;
    defer self.pending_motion = null;
    if (self.held == 0) {
        const win = self.focus.?;
        if (win.wants_hover) |wants| if (!wants(win.user, pending.shift)) return;
    }
    const number: u32 = if (self.held == 0) 0 else @as(u32, @ctz(self.held)) + 1;
    self.send(null, .motion, number, pending);
}

fn frameMapping(self: *Pointer, win: *const Wayland.Window) FrameMapping {
    // Even a decoration button that sends nothing to the terminal pins
    // the stationary pointer's geometry until the next frame or motion.
    if (self.frame_mapping == null) self.frame_mapping = FrameMapping.capture(win);
    return self.frame_mapping.?;
}

fn position(self: *Pointer, win: *const Wayland.Window) [2]f64 {
    const map = self.frameMapping(win).map;
    if (std.meta.eql(map.logical, map.buffer)) return .{ self.x, self.y };
    return .{
        self.x * @as(f64, @floatFromInt(map.buffer.width)) / @as(f64, @floatFromInt(map.logical.width)),
        self.y * @as(f64, @floatFromInt(map.buffer.height)) / @as(f64, @floatFromInt(map.logical.height)),
    };
}

fn send(self: *Pointer, input: ?*Seat, action: Action, number: u32, mods: Mods) void {
    const win = self.focus orelse return;
    // A terminal has just one selection and mouse reporting stream. A
    // second seat must not drag or release the first seat's selection.
    if (self.blocked(win)) return;
    if (action == .release and self.held == 0) win.pointer_grab = null;
    const pos = self.position(win);
    const event: Wayland.Event = .{ .pointer = .{
        .x = pos[0],
        .y = pos[1],
        .action = action,
        .button = number,
        .clicks = if (number != 0 and number == self.click.button) self.click.count else 0,
        .dy = 0,
        .mods = mods,
    } };
    if (input) |seat| win.emitInput(seat, event) else win.emit(event);
}

fn button(data: ?*anyopaque, _: ?*c.struct_wl_pointer, serial: u32, time: u32, button_code: u32, state: u32) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.pointer;
    const win = self.focus orelse return;
    const number: u32 = switch (button_code) {
        c.BTN_LEFT => 1,
        c.BTN_MIDDLE => 2,
        c.BTN_RIGHT => 3,
        else => {
            // The five auxiliary mouse buttons occupy the remaining bits
            // above the three terminal buttons. Preserve earlier hover, but
            // don't present their own drags as button-free TUI motion.
            const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
            if (button_code >= c.BTN_SIDE and button_code <= c.BTN_TASK) {
                const mask = @as(u8, 1) << @intCast(button_code - c.BTN_LEFT);
                if (pressed) {
                    self.flushMotion();
                    self.ignored |= mask;
                } else self.ignored &= ~mask;
            }
            if (pressed and !self.blocked(win)) {
                self.click = .{};
                win.last_click_seat = null;
            }
            return;
        },
    };
    // Button coordinates come from the immediately preceding motion, not
    // necessarily the last motion in this frame.
    self.flushMotion();
    const mask = @as(u8, 1) << @intCast(number - 1);
    const pressed = state == c.WL_POINTER_BUTTON_STATE_PRESSED;
    if (!pressed) self.ignored &= ~mask;
    if (self.blocked(win)) {
        if (pressed) self.ignored |= mask;
        self.click = .{};
        return;
    }
    seat.serial = serial;
    if (pressed) {
        // Selection is shared by all seats. Don't double-click another
        // seat's selection when returning to the same cell.
        if (win.last_click_seat != seat.name) self.click = .{};
        win.last_click_seat = seat.name;
        const mapped = self.frameMapping(win);
        self.click.press(self.hitMapped(mapped), number, time, self.x, self.y, seat.keyboard.mods.shift);
        if (self.decorationAction(seat, win, number)) {
            self.ignored |= mask;
            return;
        }
        // A rejected frame (including a finger stop) carries no target.
        // Retire the other seat's fraction before its events are blocked.
        if (win.scroll_stream) |stream| {
            if (stream.seat != seat.name) win.scroll_stream = null;
        }
        win.pointer_grab = seat;
        self.held |= mask;
        // The frame's text position can already be a resize grip in a
        // newer configure. Keep a text cursor for the entire grab.
        if (self.shape != .text) self.cursor_dirty = true;
        self.send(seat, .press, number, seat.keyboard.mods);
    } else if (self.held & mask != 0) {
        self.held &= ~mask;
        if (self.held == 0 and win.resize_edges != null) self.cursor_dirty = true;
        self.send(seat, .release, number, seat.keyboard.mods);
    }
}

fn fixed(value: i32) f64 {
    return @as(f64, @floatFromInt(value)) / 256;
}

fn verticalScroll(data: ?*anyopaque, kind: u32) ?*Scroll {
    const seat = Seat.from(data);
    const self = &seat.pointer;
    const vertical = kind == c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    // A grab can end between axis_discrete and its coupled axis. Never
    // turn the second half of a rejected gesture into a fresh scroll.
    if (self.scroll) |*scroll| {
        if (scroll.stop != .axis) return if (vertical and scroll.target != null) scroll else null;
        // Unlike leave, an explicit stop divides vertical motion even
        // within one frame. Re-evaluate focus, grab and chord at restart.
        if (scroll.target != null) self.stopped.append(std.heap.c_allocator, scroll.*) catch |err| {
            seat.wl.fail(err);
            return null;
        };
    }
    if (self.focus == null or self.blocked(self.focus.?)) {
        self.scroll = .{ .target = null };
        return null;
    }
    const win = self.focus.?;
    // Interrupt double-click copy only once, even when a button lands
    // between the horizontal and vertical components of a swipe.
    win.last_click_seat = null;
    self.click = .{};
    self.scroll = .{ .target = win, .seat = seat.name, .position = self.position(win), .mods = seat.keyboard.mods };
    return if (vertical) &self.scroll.? else null;
}

fn axis(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, kind: u32, value: i32) callconv(.c) void {
    const scroll = verticalScroll(data, kind) orelse return;
    if (scroll.discrete_pending) {
        scroll.discrete_pending = false;
    } else if (scroll.value120 == null) scroll.distance += value;
}

fn axisDiscrete(data: ?*anyopaque, _: ?*c.struct_wl_pointer, kind: u32, steps: i32) callconv(.c) void {
    const scroll = verticalScroll(data, kind) orelse return;
    scroll.distance += @as(i64, steps) * Scroll.step;
    scroll.discrete_pending = true;
}

fn axisValue120(data: ?*anyopaque, _: ?*c.struct_wl_pointer, kind: u32, value: i32) callconv(.c) void {
    const scroll = verticalScroll(data, kind) orelse return;
    scroll.value120 = (scroll.value120 orelse 0) + value;
}

// Source applies to the entire frame and may follow the wheel detail.
fn axisSource(data: ?*anyopaque, _: ?*c.struct_wl_pointer, source: u32) callconv(.c) void {
    Seat.from(data).pointer.axis_source = source;
}

fn axisStop(data: ?*anyopaque, _: ?*c.struct_wl_pointer, _: u32, kind: u32) callconv(.c) void {
    if (kind != c.WL_POINTER_AXIS_VERTICAL_SCROLL) return;
    const seat = Seat.from(data);
    seat.pointer.finishScroll(seat.name);
    if (seat.pointer.scroll) |*scroll| scroll.stop = .axis;
}

fn endScroll(win: *Wayland.Window, seat: u32) void {
    if (win.scroll_stream) |stream| {
        if (stream.seat == seat) win.scroll_stream = null;
    }
}

fn axisDirection(data: ?*anyopaque, _: ?*c.struct_wl_pointer, kind: u32, _: u32) callconv(.c) void {
    // Like axis_discrete, this may precede its axis by a motion, button
    // or grab change. Capture the target now, not the physical direction.
    _ = verticalScroll(data, kind);
}

fn frame(data: ?*anyopaque, _: ?*c.struct_wl_pointer) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.pointer;
    if (self.cursor_dirty) {
        self.cursor_dirty = false;
        const win = self.focus.?;
        const shape = self.hit(win);
        if (shape != self.shape) self.setCursor(seat, win, shape) catch |err| return seat.wl.fail(err);
    }
    self.flushFrame();
    self.frame_mapping = null;
}

fn flushFrame(self: *Pointer) void {
    self.flushMotion();
    defer self.axis_source = null;
    const scroll = if (self.scroll) |*s| s else return;
    for (self.stopped.items) |*prior| self.sendScroll(prior);
    self.stopped.clearRetainingCapacity();
    self.sendScroll(scroll);
    self.scroll = null;
}

fn sendScroll(self: *const Pointer, scroll: *const Scroll) void {
    const win = scroll.target orelse return;
    const dy = scroll.amount();
    if (dy != 0 and !self.blocked(win)) win.emit(.{ .pointer = .{
        .x = scroll.position[0],
        .y = scroll.position[1],
        .action = .wheel,
        .button = 0,
        .clicks = 0,
        .dy = dy,
        .scroll_start = scroll.begin(win, self.axis_source),
        .mods = scroll.mods,
    } });
    if (scroll.stop != .none) endScroll(win, scroll.seat);
}

// A compositor that declines server decorations gets a borderless window
// with resize grips on the perimeter and a draggable top margin.
const Shape = enum(u32) {
    n = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP,
    s = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM,
    w = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT,
    nw = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_LEFT,
    sw = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_LEFT,
    e = c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT,
    ne = c.XDG_TOPLEVEL_RESIZE_EDGE_TOP_RIGHT,
    se = c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT,
    title,
    text,

    fn protocol(self: Shape) u32 {
        return switch (self) {
            .text => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT,
            .title => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_DEFAULT,
            .n => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_N_RESIZE,
            .ne => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NE_RESIZE,
            .e => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_E_RESIZE,
            .se => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_SE_RESIZE,
            .s => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_S_RESIZE,
            .sw => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_SW_RESIZE,
            .w => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_W_RESIZE,
            .nw => c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_NW_RESIZE,
        };
    }

    fn name(self: Shape) [*:0]const u8 {
        return switch (self) {
            .text => "text",
            .title => "default",
            inline else => |tag| @tagName(tag) ++ "-resize",
        };
    }
};

fn hit(self: *Pointer, win: *Wayland.Window) Shape {
    return self.hitMapped(FrameMapping.capture(win));
}

fn hitMapped(self: *Pointer, mapped: FrameMapping) Shape {
    if (self.held != 0) return .text;
    const allowed = mapped.edges orelse return .text;
    if (allowed != 0) {
        const map = mapped.map;
        // Pointer coordinates refer to the submitted surface, not a resize
        // waiting for the rendering thread to become available.
        const width: f64 = @floatFromInt(map.logical.width);
        const height: f64 = @floatFromInt(map.logical.height);
        const horizontal: u32 = if (self.x < 4) c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT else if (self.x >= width - 4) c.XDG_TOPLEVEL_RESIZE_EDGE_RIGHT else 0;
        const vertical: u32 = if (self.y < 4) c.XDG_TOPLEVEL_RESIZE_EDGE_TOP else if (self.y >= height - 4) c.XDG_TOPLEVEL_RESIZE_EDGE_BOTTOM else 0;
        const edges = (horizontal | vertical) & allowed;
        if (edges != 0) return @fromBackingInt(@intCast(edges));
    }
    return if (self.y < 10) .title else .text;
}

fn decorationAction(self: *Pointer, seat: *Seat, win: *Wayland.Window, number: u32) bool {
    switch (self.click.target) {
        .text => return false,
        .title => {
            if (number == 3 and win.state.can_menu) {
                c.xdg_toplevel_show_window_menu(win.toplevel, seat.proxy, seat.serial, @intFromFloat(self.x), @intFromFloat(self.y));
            } else if (number == 1) {
                if (self.click.count == 2 and win.state.can_maximize) {
                    if (win.state.maximized) c.xdg_toplevel_unset_maximized(win.toplevel) else c.xdg_toplevel_set_maximized(win.toplevel);
                } else c.xdg_toplevel_move(win.toplevel, seat.proxy, seat.serial);
            }
        },
        else => |edge| if (number == 1) c.xdg_toplevel_resize(win.toplevel, seat.proxy, seat.serial, @backingInt(edge)),
    }
    // The decoration owns the press even without a binding (for example
    // a title right-click when the compositor offers no window menu).
    // Never start a terminal button grab in the margin.
    return true;
}

const surface_listener = Wayland.surfaceListener(preferredScale);

fn preferredScale(data: ?*anyopaque, _: ?*c.struct_wl_surface, factor: i32) callconv(.c) void {
    const seat = Seat.from(data);
    const self = &seat.pointer;
    self.surface_scale = Wayland.integerScale(factor) catch |err| return seat.wl.fail(err);
    if (self.theme_scale != factor) self.cursor(seat) catch |err| seat.wl.fail(err);
}

fn cursorScale(self: *const Pointer, win: *const Wayland.Window) u32 {
    // While a window straddles outputs the cursor can cross onto another
    // one without a window configure. Use the toplevel only at bootstrap.
    return ((self.surface_scale orelse win.scale) - 1) / 120 + 1;
}

fn cursorSize() u32 {
    const raw = c.getenv("XCURSOR_SIZE");
    if (raw == null or raw[0] == 0) return 24;
    const size = std.fmt.parseInt(u32, std.mem.span(raw), 10) catch {
        std.log.warn("Ignoring invalid XCURSOR_SIZE", .{});
        return 24;
    };
    return std.math.clamp(size, 1, 512);
}

const CursorAxis = struct {
    size: i32,
    hotspot: i32,

    fn map(pixels: u32, hotspot: u32, scale: u32) CursorAxis {
        // The viewport scales the whole image, not necessarily by an exact
        // integer. Map the hotspot through the actual rounded destination.
        const size = @max(1, (@as(u64, pixels) + scale / 2) / scale);
        return .{ .size = @intCast(size), .hotspot = @intCast(hotspot * size / pixels) };
    }
};

pub fn cursor(self: *Pointer, seat: *Seat) !void {
    if (seat.wl.cursor_shapes == null) {
        if (self.shape_device) |device| {
            c.wp_cursor_shape_device_v1_destroy(device);
            self.shape_device = null;
            self.shape = null;
        }
    }
    const win = self.focus orelse return;
    self.cursor_dirty = false;
    try self.setCursor(seat, win, self.hit(win));
}

fn setCursor(self: *Pointer, seat: *Seat, win: *Wayland.Window, shape: Shape) !void {
    if (seat.wl.cursor_shapes) |manager| {
        // Manager and pointer can appear in either order. Seats that
        // never enter our surfaces need no cursor resources at all.
        if (self.shape_device == null) {
            self.shape_device = c.wp_cursor_shape_manager_v1_get_pointer(manager, self.proxy) orelse return error.CursorShapeDevice;
            self.shape = null;
            if (self.surface != null) self.releaseTheme();
        }
        const device = self.shape_device.?;
        if (self.shape != shape) {
            c.wp_cursor_shape_device_v1_set_shape(device, self.enter_serial, shape.protocol());
            self.shape = shape;
        }
        return;
    }
    // A withdrawn factory cannot create cursor resources. Its replacement
    // retries focused pointers; existing surfaces and themes remain usable.
    if (self.surface == null) {
        const compositor = seat.wl.compositor orelse return;
        self.surface = c.wl_compositor_create_surface(compositor) orelse return error.CursorSurface;
        try Wayland.listen(c.wl_surface_add_listener(self.surface, &surface_listener, seat));
    }
    if (self.viewport == null) {
        if (seat.wl.viewporter) |manager| {
            self.viewport = c.wp_viewporter_get_viewport(manager, self.surface) orelse return error.CursorViewport;
            // A late viewporter can map a previously indivisible bitmap
            // to the requested size even when the shape hasn't changed.
            self.shape = null;
        }
    }
    const scale = self.cursorScale(win);
    if (self.theme_scale != scale) {
        const shm = try seat.wl.cursorShm() orelse return;
        const pixels = std.math.cast(c_int, @as(u64, cursorSize()) * scale) orelse return error.InvalidWaylandScale;
        const theme = c.wl_cursor_theme_load(c.getenv("XCURSOR_THEME"), pixels, shm) orelse return error.CursorTheme;
        if (self.theme) |old| c.wl_cursor_theme_destroy(old);
        self.theme = theme;
        self.theme_scale = scale;
        self.shape = null;
    }
    if (shape == self.shape) return;
    var selected = c.wl_cursor_theme_get_cursor(self.theme, shape.name());
    if (selected == null and shape == .text) selected = c.wl_cursor_theme_get_cursor(self.theme, "xterm");
    if (selected == null) selected = c.wl_cursor_theme_get_cursor(self.theme, "left_ptr");
    if (selected == null or selected.*.image_count == 0) return error.MissingCursor;
    const image = selected.*.images[0];
    const buffer = c.wl_cursor_image_get_buffer(image) orelse return error.CursorBuffer;
    const width = image.*.width;
    const height = image.*.height;
    if (width == 0 or height == 0) return error.MissingCursor;
    var divisor = scale;
    if (self.viewport == null) {
        // A theme may not contain an exact multiple of the output scale.
        divisor = @min(divisor, width, height);
        while (width % divisor != 0 or height % divisor != 0) divisor -= 1;
    }
    const factor = if (self.viewport == null) divisor else 1;
    if (factor != self.buffer_factor) {
        c.wl_surface_set_buffer_scale(self.surface, @intCast(factor));
        self.buffer_factor = factor;
    }
    const x = CursorAxis.map(width, image.*.hotspot_x, divisor);
    const y = CursorAxis.map(height, image.*.hotspot_y, divisor);
    if (self.viewport) |viewport| c.wp_viewport_set_destination(viewport, x.size, y.size);
    c.wl_pointer_set_cursor(self.proxy, self.enter_serial, self.surface, x.hotspot, y.hotspot);
    c.wl_surface_attach(self.surface, buffer, 0, 0);
    c.wl_surface_damage_buffer(self.surface, 0, 0, @intCast(width), @intCast(height));
    c.wl_surface_commit(self.surface);
    self.shape = shape;
}

test "a cursor crossing outputs follows its own surface until that surface is retired" {
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var win: Wayland.Window = .{ .wl = &wl, .user = undefined, .handler = undefined, .surface = undefined, .xdg = undefined, .toplevel = undefined, .scale = 150 };
    var seat: Seat = .{ .wl = &wl, .name = 1, .proxy = undefined };
    const p = &seat.pointer;
    try std.testing.expectEqual(2, p.cursorScale(&win));
    preferredScale(&seat, null, 1);
    try std.testing.expectEqual(1, p.cursorScale(&win));
    win.scale = 240;
    try std.testing.expectEqual(1, p.cursorScale(&win));
    preferredScale(&seat, null, 3);
    try std.testing.expectEqual(3, p.cursorScale(&win));
    p.releaseTheme();
    try std.testing.expectEqual(2, p.cursorScale(&win));
    if (wl.failure) |err| return err;
}

test "cursor hotspots stay in the rounded destination even at the last pixel" {
    try std.testing.expectEqual(CursorAxis{ .size = 8, .hotspot = 7 }, CursorAxis.map(25, 24, 3));
    try std.testing.expectEqual(CursorAxis{ .size = 13, .hotspot = 12 }, CursorAxis.map(25, 24, 2));
    try std.testing.expectEqual(CursorAxis{ .size = 24, .hotspot = 11 }, CursorAxis.map(48, 23, 2));
}

test "a title double-click survives compositor move focus loss only on the original surface" {
    var wl: Wayland = undefined;
    wl.windows = .empty;
    defer wl.windows.deinit(std.heap.c_allocator);
    var windows: [2]Wayland.Window = undefined;
    for (&windows) |*win| {
        win.* = .{ .wl = &wl, .user = undefined, .handler = undefined, .surface = @ptrCast(win), .xdg = undefined, .toplevel = undefined };
        try wl.windows.append(std.heap.c_allocator, win);
    }
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const p = &seat.pointer;
    for (0..3) |scenario| {
        p.reset();
        p.focus = &windows[0];
        p.click.press(.title, 1, 100, 50, 7, false);
        leave(&seat, null, 1, windows[0].surface);
        if (scenario == 2) seat.detach(&windows[0]);
        const next = &windows[@intFromBool(scenario == 1)];
        enter(&seat, null, 2, next.surface, 50 * 256, 7 * 256);
        p.click.press(p.hit(next), 1, 200, p.x, p.y, false);
        try std.testing.expectEqual(if (scenario == 0) @as(u32, 2) else 1, p.click.count);
    }
}

test "Shift override starts its own click sequence instead of copying a TUI click" {
    const Output = struct {
        presses: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .press) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const counts = [_]u32{ 1, 1, 2, 1 };
            try std.testing.expectEqual(counts[self.presses], ev.pointer.clicks);
            self.presses += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    for ([_]bool{ false, true, true, false }, 0..) |shift, i| {
        seat.keyboard.mods.shift = shift;
        const time: u32 = @intCast(100 * i);
        button(&seat, null, time, time, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
        button(&seat, null, time + 1, time + 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.presses);
}

test "interleaved seats cannot double-click each other's selections" {
    const Output = struct {
        n: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .press) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const counts = [_]u32{ 1, 1, 1, 2 };
            try std.testing.expectEqual(counts[self.n], ev.pointer.clicks);
            self.n += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    for ([_]*Seat{ &a, &b, &a, &a }, 0..) |seat, i| {
        const time: u32 = @intCast(i * 80);
        button(seat, null, time, time, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
        button(seat, null, time + 1, time + 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.n);
}

test "auxiliary mouse drags suppress only motion while an unreported button is down" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const count: *u8 = @ptrCast(user);
            const positions = [_]f64{ 20, 60 };
            try std.testing.expect(count.* < positions.len);
            try std.testing.expectEqual(Action.motion, ev.pointer.action);
            try std.testing.expectEqual(positions[count.*], ev.pointer.x);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .shape = .text } };
    motion(&seat, null, 0, 20 * 256, 30 * 256);
    button(&seat, null, 1, 1, c.BTN_SIDE, c.WL_POINTER_BUTTON_STATE_PRESSED);
    motion(&seat, null, 2, 30 * 256, 30 * 256);
    button(&seat, null, 2, 3, c.BTN_TASK, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&seat, null, 3, 4, c.BTN_SIDE, c.WL_POINTER_BUTTON_STATE_RELEASED);
    motion(&seat, null, 5, 40 * 256, 30 * 256);
    frame(&seat, null);
    button(&seat, null, 4, 6, c.BTN_TASK, c.WL_POINTER_BUTTON_STATE_RELEASED);
    motion(&seat, null, 7, 60 * 256, 30 * 256);
    frame(&seat, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(2, count);
}

test "vertical scroll fractions belong to one gesture, seat, focus and source" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const count: *u8 = @ptrCast(user);
            const starts = [_]bool{ true, false, true, false, true, true, false, true, true };
            try std.testing.expect(count.* < starts.len);
            try std.testing.expectEqual(starts[count.*], ev.pointer.scroll_start);
            try std.testing.expectEqual(0.25, ev.pointer.dy);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    defer wl.windows.deinit(std.heap.c_allocator);
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = @ptrCast(&wl), .xdg = undefined, .toplevel = undefined };
    try wl.windows.append(std.heap.c_allocator, &win);
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win } };
    const vertical = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    for ([_]*Seat{ &a, &a, &a, &a, &a, &b, &b, &b, &b }, 0..) |seat, i| {
        if (i == 1 or i == 2 or i == 6) {
            axisStop(&a, null, 1, if (i == 1) c.WL_POINTER_AXIS_HORIZONTAL_SCROLL else vertical);
            frame(&a, null);
        }
        if (i == 7) {
            leave(&b, null, 2, win.surface);
            enter(&b, null, 3, win.surface, 30 * 256, 30 * 256);
        }
        if (i == 8) {
            axisValue120(seat, null, vertical, 30);
            axisSource(seat, null, c.WL_POINTER_AXIS_SOURCE_WHEEL);
        } else {
            axisSource(seat, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
            axis(seat, null, 4, vertical, 640);
        }
        if (i == 3) axisStop(seat, null, 5, vertical);
        frame(seat, null);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(9, count);
}

test "a vertical restart within a frame separates fractions even when source arrives last" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const count: *u8 = @ptrCast(user);
            const starts = [_]bool{ true, false, true, false };
            try std.testing.expect(count.* < starts.len);
            try std.testing.expectEqual(starts[count.*], ev.pointer.scroll_start);
            try std.testing.expectEqual(count.* >= 2, ev.pointer.mods.ctrl);
            try std.testing.expectEqual(if (count.* >= 2) @as(f64, 60) else 30, ev.pointer.x);
            try std.testing.expectEqual(0.5, ev.pointer.dy);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30, .shape = .text } };
    defer seat.pointer.deinit(&seat);
    const vertical = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    for (0..3) |i| {
        axis(&seat, null, 0, vertical, 1280);
        if (i == 1) {
            axisStop(&seat, null, 1, vertical);
            motion(&seat, null, 2, 60 * 256, 30 * 256);
            seat.keyboard.mods.ctrl = true;
            axis(&seat, null, 3, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 256);
            seat.keyboard.mods.ctrl = false;
            axis(&seat, null, 3, vertical, 1280);
            seat.keyboard.mods.ctrl = true;
        }
        axisSource(&seat, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
        frame(&seat, null);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, count);
}

test "a final scroll frame preserves the old gesture but reentry and pointer removal end it" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const count: *u8 = @ptrCast(user);
            const starts = [_]bool{ true, false, true, true };
            try std.testing.expect(count.* < starts.len);
            try std.testing.expectEqual(starts[count.*], ev.pointer.scroll_start);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    defer wl.windows.deinit(std.heap.c_allocator);
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = @ptrCast(&wl), .xdg = undefined, .toplevel = undefined };
    try wl.windows.append(std.heap.c_allocator, &win);
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    enter(&seat, null, 1, win.surface, 2560, 2560);
    for (0..4) |i| {
        axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 30);
        if (i == 1) {
            leave(&seat, null, 2, win.surface);
            enter(&seat, null, 1, win.surface, 2560, 2560);
        }
        frame(&seat, null);
        if (i == 2) {
            seat.pointer.deinit(&seat);
            enter(&seat, null, 1, win.surface, 2560, 2560);
        }
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, count);
}

test "a coalesced drag or scroll between clicks cannot trigger double-click copy" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .press) return;
            const presses: *u8 = @ptrCast(user);
            try std.testing.expectEqual(1, ev.pointer.clicks);
            presses.* += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var presses: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &presses, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    button(&seat, null, 1, 0, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    motion(&seat, null, 1, 60 * 256, 30 * 256);
    motion(&seat, null, 2, 30 * 256, 30 * 256);
    button(&seat, null, 2, 3, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    button(&seat, null, 3, 4, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&seat, null, 4, 5, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    seat.pointer.flushFrame();
    button(&seat, null, 5, 6, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&seat, null, 6, 7, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    button(&seat, null, 7, 8, c.BTN_SIDE, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&seat, null, 8, 9, c.BTN_SIDE, c.WL_POINTER_BUTTON_STATE_RELEASED);
    button(&seat, null, 9, 10, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, presses);
}

test "a button between axis_discrete and axis starts a new click sequence only once" {
    const Output = struct {
        presses: usize = 0,
        wheels: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (ev.pointer.action) {
                .press => {
                    const counts = [_]u32{ 1, 1, 2 };
                    try std.testing.expectEqual(counts[self.presses], ev.pointer.clicks);
                    self.presses += 1;
                },
                .wheel => {
                    try std.testing.expectEqual(1, ev.pointer.dy);
                    self.wheels += 1;
                },
                else => {},
            }
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    button(&seat, null, 1, 0, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&seat, null, 2, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    axisDiscrete(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 1);
    button(&seat, null, 3, 2, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    axis(&seat, null, 3, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    seat.pointer.flushFrame();
    button(&seat, null, 4, 4, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    button(&seat, null, 5, 5, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(3, output.presses);
    try std.testing.expectEqual(1, output.wheels);
}

test "horizontal swipes interrupt double-click copy once without emitting vertical scroll" {
    const Output = struct {
        presses: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action == .wheel) return error.UnexpectedVerticalScroll;
            if (ev.pointer.action != .press) return;
            const self: *@This() = @ptrCast(@alignCast(user));
            const counts = [_]u32{ 1, 1, 2, 1 };
            try std.testing.expectEqual(counts[self.presses], ev.pointer.clicks);
            self.presses += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    const horizontal_axis = c.WL_POINTER_AXIS_HORIZONTAL_SCROLL;
    for (0..4) |i| {
        if (i == 1) axisValue120(&seat, null, horizontal_axis, 120);
        if (i == 3) axis(&seat, null, 8, horizontal_axis, -2560);
        const time: u32 = @intCast(i * 100);
        button(&seat, null, time, time, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
        button(&seat, null, time + 1, time + 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
        if (i == 1) axis(&seat, null, 4, horizontal_axis, 2560);
        seat.pointer.flushFrame();
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.presses);
}

test "frame delivery preserves motion and wheel modifiers and cannot double click across a wheel" {
    const Output = struct {
        win: *Wayland.Window,
        step: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const p = ev.pointer;
            switch (self.step) {
                0 => try std.testing.expect(p.action == .motion and p.mods.shift and !p.mods.ctrl),
                1 => try std.testing.expect(p.action == .press and p.clicks == 1 and self.win.seat != null),
                2 => try std.testing.expect(p.action == .wheel and !p.mods.shift and p.mods.ctrl and p.dy == 1),
                3 => try std.testing.expect(p.action == .release and self.win.seat == null),
                else => return error.ExtraPointerEvent,
            }
            self.step += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var win: Wayland.Window = undefined;
    var output: Output = .{ .win = &win };
    win = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win } };
    seat.pointer.click.press(.text, 1, 100, 30, 30, false);
    seat.keyboard.mods = .{ .shift = true };
    motion(&seat, null, 101, 30 * 256, 30 * 256);
    seat.keyboard.mods = .{ .ctrl = true };
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    axis(&seat, null, 102, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    seat.keyboard.mods = .{};
    button(&seat, null, 1, 103, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    leave(&seat, null, 2, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.step);
}

test "motion after an axis cannot retarget a wheel report outside the grid" {
    const Output = struct {
        motion: bool = false,
        wheel: bool = false,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const p = ev.pointer;
            switch (p.action) {
                .motion => {
                    try std.testing.expect(!self.motion and p.x == -2 and p.y == 6);
                    self.motion = true;
                },
                .wheel => {
                    try std.testing.expect(!self.wheel and p.x == 30 and p.y == 60 and p.dy == 1);
                    self.wheel = true;
                },
                else => return error.UnexpectedButton,
            }
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.mapped = .{ .logical = .{ .width = 400, .height = 300 }, .buffer = .{ .width = 800, .height = 600 } };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 15, .y = 30 } };
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    motion(&seat, null, 1, -256, 3 * 256);
    axis(&seat, null, 2, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    seat.pointer.flushFrame();
    if (wl.failure) |err| return err;
    try std.testing.expect(output.motion and output.wheel);
}

test "hover interest follows the motion's Shift state without suppressing clicks or drags" {
    const Output = struct {
        hover: bool = false,
        n: usize = 0,

        fn wants(user: *anyopaque, shift: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(user));
            return self.hover and !shift;
        }

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const p = ev.pointer;
            const expected = [_]Action{ .motion, .press, .motion, .release };
            try std.testing.expect(self.n < expected.len);
            try std.testing.expectEqual(expected[self.n], p.action);
            try std.testing.expectEqual(if (self.n == 0) @as(u32, 0) else 1, p.button);
            const positions = [_]f64{ 60, 80, 100, 100 };
            try std.testing.expectEqual(positions[self.n], p.x);
            self.n += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .wants_hover = Output.wants, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.mapped = .{ .logical = .{ .width = 400 }, .buffer = .{ .width = 800 } };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .shape = .text } };
    motion(&seat, null, 0, 20 * 256, 30 * 256);
    frame(&seat, null);
    output.hover = true;
    motion(&seat, null, 1, 30 * 256, 30 * 256);
    seat.keyboard.mods.shift = true;
    frame(&seat, null);
    motion(&seat, null, 2, 40 * 256, 30 * 256);
    seat.keyboard.mods.shift = false;
    button(&seat, null, 1, 3, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    output.hover = false;
    motion(&seat, null, 4, 50 * 256, 30 * 256);
    button(&seat, null, 2, 5, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(4, output.n);
}

test "a viewport change before pointer frame cannot split motion and wheel across different cells" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const count: *u8 = @ptrCast(user);
            const actions = [_]Action{ .motion, .wheel, .motion };
            try std.testing.expect(count.* < actions.len);
            try std.testing.expectEqual(actions[count.*], ev.pointer.action);
            try std.testing.expectEqual(if (count.* < 2) @as(f64, 30) else 15, ev.pointer.x);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.mapped = .{ .logical = .{ .width = 400, .height = 300 }, .buffer = .{ .width = 800, .height = 600 } };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win } };
    motion(&seat, null, 1, 15 * 256, 30 * 256);
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    win.mapped.buffer = win.mapped.logical;
    seat.pointer.flushFrame();
    motion(&seat, null, 2, 15 * 256, 31 * 256);
    seat.pointer.flushFrame();
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(3, count);
}

test "a grab crossing a configure restores the text cursor using the enter serial" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    defer c.wl_registry_destroy(registry);
    const manager: *c.struct_wp_cursor_shape_manager_v1 = @ptrCast(c.wl_registry_bind(registry, 1, &c.wp_cursor_shape_manager_v1_interface, 1) orelse return error.WaylandBind);
    defer c.wp_cursor_shape_manager_v1_destroy(manager);
    const proxy: *c.struct_wl_seat = @ptrCast(c.wl_registry_bind(registry, 2, &c.wl_seat_interface, 5) orelse return error.WaylandBind);
    defer c.wl_seat_release(proxy);
    var wl: Wayland = .{ .display = display, .registry = registry, .fd = pair[0], .epfd = -1, .xkb = undefined, .cursor_shapes = manager };
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action == .press) {
                const pressed: *bool = @ptrCast(user);
                pressed.* = true;
            }
        }
    };
    var pressed = false;
    var win: Wayland.Window = .{ .wl = &wl, .user = &pressed, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = proxy, .name = 2 };
    const p = &seat.pointer;
    try p.init(&seat);
    defer p.deinit(&seat);
    p.focus = &win;
    p.enter_serial = 73;
    motion(&seat, null, 1, 299 * 256, 30 * 256);
    win.mapped.logical.width = 300;
    try p.cursor(&seat);
    try std.testing.expectEqual(.e, p.shape.?);
    try wl.flush();
    var wire: [128]u32 = undefined;
    try std.testing.expect(c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))) > 0);
    button(&seat, null, 74, 2, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    frame(&seat, null);
    try wl.flush();
    try std.testing.expect(pressed);
    const expected = [_]u32{ c.wl_proxy_get_id(@ptrCast(p.shape_device)), (16 << 16) | c.WP_CURSOR_SHAPE_DEVICE_V1_SET_SHAPE, 73, c.WP_CURSOR_SHAPE_DEVICE_V1_SHAPE_TEXT };
    try std.testing.expectEqual(@sizeOf(@TypeOf(expected)), c.read(pair[1], &wire, @sizeOf(@TypeOf(wire))));
    try std.testing.expectEqualSlices(u32, &expected, wire[0..expected.len]);
}

test "a stationary wheel and button use the same cell and resize boundary across a configure" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const count: *u8 = @ptrCast(user);
            const actions = [_]Action{ .press, .wheel, .release };
            try std.testing.expect(count.* < actions.len);
            try std.testing.expectEqual(actions[count.*], ev.pointer.action);
            try std.testing.expectEqual(if (count.* < 2) @as(f64, 598) else 299, ev.pointer.x);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.mapped = .{ .logical = .{ .width = 400 }, .buffer = .{ .width = 800 } };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 299, .y = 30 } };
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    // On the new surface this point belongs to the right resize grip.
    win.mapped = .{ .logical = .{ .width = 300 }, .buffer = .{ .width = 300 } };
    button(&seat, null, 1, 1, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_PRESSED);
    frame(&seat, null);
    button(&seat, null, 2, 2, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_RELEASED);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(3, count);
}

test "a change of decorations cannot turn a frame's resize grip into a terminal press" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const presses: *u8 = @ptrCast(user);
            if (ev.pointer.action == .press) presses.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var presses: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &presses, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .shape = .text } };
    motion(&seat, null, 0, 2 * 256, 30 * 256);
    win.resize_edges = null;
    button(&seat, null, 1, 1, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&seat, null, 2, 2, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_RELEASED);
    frame(&seat, null);
    try std.testing.expectEqual(0, presses);
    // The same position now belongs to the terminal. A wheel pins that
    // mapping before a new configure restores client-side decorations.
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    win.resize_edges = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    button(&seat, null, 3, 3, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_PRESSED);
    try std.testing.expectEqual(1, presses);
    if (wl.failure) |err| return err;
}

test "a viewport change cannot split a pointer frame at a button or a synthetic release" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const count: *usize = @ptrCast(@alignCast(user));
            const actions = [_]Action{ .motion, .press, .wheel, .release, .press, .motion, .release };
            try std.testing.expect(count.* < actions.len);
            try std.testing.expectEqual(actions[count.*], ev.pointer.action);
            try std.testing.expectEqual(if (count.* < 3) @as(f64, 60) else 30, ev.pointer.x);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var count: usize = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    const doubled: Wayland.Window.Mapping = .{ .logical = .{ .width = 400, .height = 300 }, .buffer = .{ .width = 800, .height = 600 } };
    win.mapped = doubled;
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .shape = .text } };
    warp(&seat, null, 30 * 256, 40 * 256);
    win.mapped.buffer = win.mapped.logical;
    button(&seat, null, 1, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    frame(&seat, null);
    button(&seat, null, 2, 2, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    button(&seat, null, 3, 3, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    motion(&seat, null, 4, 30 * 256, 60 * 256);
    win.mapped = doubled;
    leave(&seat, null, 5, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(7, count);
}

test "the horizontal component of a diagonal swipe pins both coordinates and grab eligibility" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const wheels: *u8 = @ptrCast(user);
            try std.testing.expectEqual(30, ev.pointer.x);
            try std.testing.expect(ev.pointer.mods.ctrl);
            try std.testing.expectEqual(-1, ev.pointer.dy);
            wheels.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var wheels: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &wheels, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 40, .y = 30 } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    button(&a, null, 1, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    axis(&b, null, 2, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 256);
    button(&a, null, 2, 3, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    axis(&b, null, 4, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    frame(&b, null);
    b.keyboard.mods.ctrl = true;
    axisValue120(&b, null, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 60);
    b.keyboard.mods.ctrl = false;
    motion(&b, null, 5, 60 * 256, 40 * 256);
    axisValue120(&b, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, -120);
    axis(&b, null, 6, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 1280);
    axis(&b, null, 6, c.WL_POINTER_AXIS_VERTICAL_SCROLL, -2560);
    b.pointer.flushFrame();
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(1, wheels);
}

test "axis direction pins the scroll target and chord before intervening motion" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const wheels: *u8 = @ptrCast(user);
            try std.testing.expectEqual(30, ev.pointer.x);
            try std.testing.expect(ev.pointer.mods.ctrl);
            try std.testing.expectEqual(-1, ev.pointer.dy);
            wheels.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var wheels: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &wheels, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 40 } };
    seat.keyboard.mods.ctrl = true;
    axisDirection(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, c.WL_POINTER_AXIS_RELATIVE_DIRECTION_INVERTED);
    seat.keyboard.mods.ctrl = false;
    motion(&seat, null, 1, -256, 40 * 256);
    axis(&seat, null, 2, c.WL_POINTER_AXIS_VERTICAL_SCROLL, -2560);
    seat.pointer.flushFrame();
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(1, wheels);
}

test "a wheel spanning leave and enter stays on its original live surface" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const count: *u8 = @ptrCast(user);
            try std.testing.expectEqual(-1, ev.pointer.dy);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    defer wl.windows.deinit(std.heap.c_allocator);
    var counts = [_]u8{ 0, 0 };
    var wins: [2]Wayland.Window = undefined;
    for (&wins, &counts) |*win, *count| {
        win.* = .{ .wl = &wl, .user = count, .handler = Output.event, .surface = @ptrCast(win), .xdg = undefined, .toplevel = undefined };
        try wl.windows.append(std.heap.c_allocator, win);
    }
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    for (0..3) |i| {
        enter(&seat, null, 1, wins[0].surface, 30 * 256, 30 * 256);
        if (i == 0) axisDirection(&seat, null, 0, 0) else axisDiscrete(&seat, null, 0, -1);
        leave(&seat, null, 2, wins[0].surface);
        enter(&seat, null, 3, wins[1].surface, 40 * 256, 40 * 256);
        if (i == 2) seat.detach(&wins[0]);
        axis(&seat, null, 4, 0, -2560);
        seat.pointer.flushFrame();
        leave(&seat, null, 5, wins[1].surface);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual([2]u8{ 2, 0 }, counts);
}

test "a drag ending between axis direction and distance preserves the wheel's original target" {
    const Output = struct {
        releases: usize = 0,
        wheels: usize = 0,

        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            switch (ev.pointer.action) {
                .release => self.releases += 1,
                .wheel => {
                    try std.testing.expectEqual(30, ev.pointer.x);
                    try std.testing.expectEqual(-0.5, ev.pointer.dy);
                    try std.testing.expect(ev.pointer.mods.ctrl);
                    self.wheels += 1;
                },
                else => {},
            }
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    defer wl.windows.deinit(std.heap.c_allocator);
    var outputs = [_]Output{ .{}, .{} };
    var wins: [2]Wayland.Window = undefined;
    for (&wins, &outputs) |*win, *output| {
        win.* = .{ .wl = &wl, .user = output, .handler = Output.event, .surface = @ptrCast(win), .xdg = undefined, .toplevel = undefined };
        try wl.windows.append(std.heap.c_allocator, win);
    }
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    const vertical = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    enter(&seat, null, 1, wins[0].surface, 30 * 256, 30 * 256);
    button(&seat, null, 2, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    seat.keyboard.mods.ctrl = true;
    axisDirection(&seat, null, vertical, c.WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL);
    leave(&seat, null, 3, wins[0].surface);
    seat.keyboard.mods.ctrl = false;
    enter(&seat, null, 4, wins[1].surface, 60 * 256, 30 * 256);
    axis(&seat, null, 2, vertical, -1280);
    frame(&seat, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(Output{ .releases = 1, .wheels = 1 }, outputs[0]);
    try std.testing.expectEqual(Output{}, outputs[1]);
}

test "clicks span wrapping timestamps but do not cross buttons or locations" {
    var clicks: Click = .{};
    clicks.press(.text, 1, 0xfffffff0, 10, 10, false);
    clicks.press(.text, 1, 32, 12, 10, false);
    try std.testing.expectEqual(2, clicks.count);
    clicks.press(.text, 1, 40, 20, 10, false);
    try std.testing.expectEqual(1, clicks.count);
    clicks.press(.text, 3, 41, 20, 10, false);
    try std.testing.expectEqual(1, clicks.count);
    clicks.press(.title, 3, 42, 20, 9, false);
    try std.testing.expectEqual(1, clicks.count);
}

test "legacy wheel steps replace only their coupled axis in a combined frame" {
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var win: Wayland.Window = .{ .wl = &wl, .user = undefined, .handler = undefined, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win } };
    const vertical = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    axis(&seat, null, 1, vertical, 640);
    axis(&seat, null, 2, vertical, 1280);
    axisDiscrete(&seat, null, vertical, -2);
    axis(&seat, null, 3, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 2560);
    axis(&seat, null, 3, vertical, -4096);
    try std.testing.expectEqual(-1.25, seat.pointer.scroll.?.amount());
}

test "high resolution wheel detail supersedes rather than adds to the continuous axis" {
    var win: Wayland.Window = undefined;
    win.mapped = .{};
    win.resize_edges = null;
    win.pointer_grab = null;
    var seat: Seat = .{ .wl = undefined, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win } };
    axis(&seat, null, 0, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, -30);
    axisValue120(&seat, null, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 120);
    try std.testing.expectEqual(-0.25, seat.pointer.scroll.?.amount());
    for (0..15) |_| axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 10);
    try std.testing.expectEqual(1.0, seat.pointer.scroll.?.amount());
}

test "pointer frame coalesces motion and cancellation releases a drag at the mapped buffer position" {
    const Output = struct {
        n: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const p = ev.pointer;
            try std.testing.expectEqual(@as(f64, 501.5), p.x);
            try std.testing.expectEqual(@as(f64, 500.5), p.y);
            switch (self.n) {
                0 => try std.testing.expect(p.action == .motion and p.button == 1),
                1 => try std.testing.expect(p.action == .wheel and p.dy == -0.5),
                2 => try std.testing.expect(p.action == .release and p.button == 1 and p.mods.shift),
                else => return error.ExtraPointerEvent,
            }
            self.n += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{
        .wl = &wl,
        .user = &output,
        .handler = Output.event,
        .surface = undefined,
        .xdg = undefined,
        .toplevel = undefined,
        .mapped = .{ .logical = .{ .width = 802, .height = 801 }, .buffer = .{ .width = 1003, .height = 1001 } },
    };
    var seat: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1 };
    seat.keyboard.mods.shift = true;
    seat.pointer = .{ .focus = &win, .held = 1 };
    win.pointer_grab = &seat;
    motion(&seat, null, 1, 50, 50);
    motion(&seat, null, 2, 401 * 256, 400 * 256 + 128);
    axisValue120(&seat, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, -60);
    leave(&seat, null, 3, null);
    frame(&seat, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(3, output.n);
    try std.testing.expect(seat.pointer.focus == null and seat.pointer.held == 0 and win.seat == null);
}

test "a second seat cannot move or release an active terminal drag" {
    const Output = struct {
        n: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            const p = ev.pointer;
            const expected = [_]Action{ .press, .motion, .release, .press, .release };
            try std.testing.expect(self.n < expected.len);
            try std.testing.expectEqual(expected[self.n], p.action);
            try std.testing.expectEqual(if (self.n < 3) @as(f64, 30) else 65, p.x);
            try std.testing.expectEqual(1, p.button);
            self.n += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win } };
    button(&a, null, 1, 0, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    motion(&b, null, 1, 60 * 256, 30 * 256);
    button(&b, null, 2, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    motion(&a, null, 2, 30 * 256, 40 * 256);
    motion(&b, null, 2, 65 * 256, 30 * 256);
    axisValue120(&b, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 120);
    axis(&b, null, 2, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    leave(&a, null, 3, null);
    b.pointer.flushFrame();
    // The second seat is still dragging its rejected press. Don't turn
    // that into button-free hover once the first seat drops the grab.
    motion(&b, null, 3, 67 * 256, 30 * 256);
    motion(&b, null, 4, 65 * 256, 30 * 256);
    button(&b, null, 4, 2, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    button(&b, null, 5, 3, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&b, null, 6, 4, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(5, output.n);
    try std.testing.expect(win.pointer_grab == null);
}

test "a finger stop during a different seat's grab cannot leak fractions into the next gesture" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const count: *u8 = @ptrCast(user);
            try std.testing.expect(ev.pointer.scroll_start);
            try std.testing.expectEqual(0.5, ev.pointer.dy);
            count.* += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var count: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &count, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win } };
    const vertical = c.WL_POINTER_AXIS_VERTICAL_SCROLL;
    for (0..2) |i| {
        if (i == 1) {
            button(&a, null, 1, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
            axisSource(&b, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
            axis(&b, null, 2, c.WL_POINTER_AXIS_HORIZONTAL_SCROLL, 256);
            axisStop(&b, null, 2, vertical);
            frame(&b, null);
            button(&a, null, 2, 3, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
        }
        axisSource(&b, null, c.WL_POINTER_AXIS_SOURCE_FINGER);
        axis(&b, null, 4, vertical, 5 * 256);
        frame(&b, null);
    }
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(2, count);
}

test "ending a different seat's grab between coupled axes cannot replay a blocked wheel" {
    const Output = struct {
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            if (ev.pointer.action != .wheel) return;
            const count: *u8 = @ptrCast(user);
            try std.testing.expectEqual(-1, ev.pointer.dy);
            count.* += 1;
        }
    };
    var wl: Wayland = undefined;
    wl.failure = null;
    var wheels: u8 = 0;
    var win: Wayland.Window = .{ .wl = &wl, .user = &wheels, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win, .x = 40, .y = 40 } };
    button(&a, null, 1, 0, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    axisDiscrete(&b, null, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 1);
    button(&a, null, 2, 1, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    axis(&b, null, 2, c.WL_POINTER_AXIS_VERTICAL_SCROLL, 2560);
    frame(&b, null);
    axis(&b, null, 3, c.WL_POINTER_AXIS_VERTICAL_SCROLL, -2560);
    frame(&b, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(1, wheels);
}

test "unbound decoration buttons do not steal a terminal grab from another seat" {
    const Output = struct {
        count: usize = 0,
        fn event(user: *anyopaque, ev: Wayland.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(user));
            try std.testing.expectEqual(1, ev.pointer.button);
            try std.testing.expectEqual(if (self.count == 0) Action.press else Action.release, ev.pointer.action);
            self.count += 1;
        }
    };
    var wl: Wayland = .{ .display = undefined, .registry = undefined, .fd = -1, .epfd = -1, .xkb = undefined };
    var output: Output = .{};
    var win: Wayland.Window = .{ .wl = &wl, .user = &output, .handler = Output.event, .surface = undefined, .xdg = undefined, .toplevel = undefined };
    win.state.can_menu = false;
    var a: Seat = .{ .wl = &wl, .proxy = undefined, .name = 1, .pointer = .{ .focus = &win, .x = 30, .y = 6 } };
    var b: Seat = .{ .wl = &wl, .proxy = undefined, .name = 2, .pointer = .{ .focus = &win, .x = 30, .y = 30 } };
    button(&a, null, 1, 0, c.BTN_RIGHT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    a.pointer.y = 1;
    button(&a, null, 2, 1, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_PRESSED);
    motion(&a, null, 2, 30 * 256, 40 * 256);
    button(&a, null, 3, 3, c.BTN_MIDDLE, c.WL_POINTER_BUTTON_STATE_RELEASED);
    motion(&a, null, 4, 30 * 256, 60 * 256);
    a.pointer.flushFrame();
    button(&b, null, 4, 5, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_PRESSED);
    button(&b, null, 5, 6, c.BTN_LEFT, c.WL_POINTER_BUTTON_STATE_RELEASED);
    leave(&a, null, 6, null);
    if (wl.failure) |err| return err;
    try std.testing.expectEqual(2, output.count);
    try std.testing.expect(win.pointer_grab == null);
}

test "resize corners exclude only constrained edges of the submitted configuration" {
    const linux = std.os.linux;
    var pair: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair) != 0) return error.SocketPair;
    defer _ = c.close(pair[1]);
    const display = c.wl_display_connect_to_fd(pair[0]) orelse return error.WaylandDisplayUnavailable;
    defer c.wl_display_disconnect(display);
    const registry = c.wl_display_get_registry(display) orelse return error.WaylandRegistry;
    defer c.wl_registry_destroy(registry);
    const compositor: *c.struct_wl_compositor = @ptrCast(c.wl_registry_bind(registry, 1, &c.wl_compositor_interface, 6) orelse return error.WaylandBind);
    defer c.wl_compositor_destroy(compositor);
    const shell: *c.struct_xdg_wm_base = @ptrCast(c.wl_registry_bind(registry, 2, &c.xdg_wm_base_interface, 7) orelse return error.WaylandBind);
    defer c.xdg_wm_base_destroy(shell);
    var wl: Wayland = .{ .display = display, .registry = registry, .fd = pair[0], .epfd = -1, .xkb = undefined, .compositor = compositor, .shell = shell };
    defer wl.windows.deinit(std.heap.c_allocator);
    var win: Wayland.Window = undefined;
    try win.init(&wl, &wl, undefined);
    defer win.deinit();
    win.configured = true;
    win.scale_dirty = false;
    win.mapped = .{ .logical = .{ .width = 802, .height = 801 }, .buffer = .{ .width = 1003, .height = 1001 } };
    var seat: Seat = .{ .wl = &wl, .name = 1, .proxy = undefined, .pointer = .{ .focus = &win } };
    const pointer = &seat.pointer;
    warp(&seat, null, 801 * 256, 800 * 256);
    try std.testing.expectEqual(.se, pointer.hit(&win));
    warp(&seat, null, 1 * 256, 2 * 256);
    try std.testing.expectEqual(.nw, pointer.hit(&win));
    win.serial = 1;
    win.state.constrained = c.XDG_TOPLEVEL_RESIZE_EDGE_LEFT;
    try std.testing.expectEqual(.nw, pointer.hit(&win));
    try win.requestFrame(false);
    try std.testing.expectEqual(.n, pointer.hit(&win));
    win.serial = 2;
    win.state.constrained |= c.XDG_TOPLEVEL_RESIZE_EDGE_TOP;
    try win.requestFrame(true);
    try std.testing.expectEqual(.title, pointer.hit(&win));
    win.serial = 3;
    win.state.server_decorated = true;
    try std.testing.expectEqual(.title, pointer.hit(&win));
    try win.requestFrame(true);
    try std.testing.expectEqual(.text, pointer.hit(&win));
}
