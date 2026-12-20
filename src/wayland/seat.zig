const std = @import("std");
const c = @import("c");
const Wayland = @import("../wayland.zig");
const Keyboard = @import("keyboard.zig");
const Pointer = @import("pointer.zig");
const Clipboard = @import("clipboard.zig");
const Ime = @import("ime.zig");
const Seat = @This();
const alloc = std.heap.c_allocator;

wl: *Wayland,
proxy: *c.struct_wl_seat,
name: u32,
serial: u32 = 0,
keyboard: Keyboard = .{},
pointer: Pointer = .{},
clipboard: Clipboard.Device = .{},
ime: Ime = .{},

pub fn create(wl: *Wayland, proxy: *c.struct_wl_seat, name: u32) !*Seat {
    errdefer c.wl_seat_release(proxy);
    const self = try alloc.create(Seat);
    errdefer alloc.destroy(self);
    self.* = .{ .wl = wl, .proxy = proxy, .name = name };
    try Wayland.listen(c.wl_seat_add_listener(proxy, &listener, self));
    return self;
}

pub fn connectDevices(self: *Seat) !void {
    const adding_clipboard = self.wl.data_manager != null and self.clipboard.device == null;
    if (adding_clipboard) try self.clipboard.init(self);
    errdefer if (adding_clipboard) self.clipboard.deinit();
    if (self.wl.text_manager != null and self.ime.proxy == null) try self.ime.init(self);
}

pub fn destroy(self: *Seat) void {
    self.pointer.deinit(self);
    self.keyboard.deinit();
    self.ime.deinit();
    self.clipboard.deinit();
    c.wl_seat_release(self.proxy);
    alloc.destroy(self);
}

pub fn detach(self: *Seat, win: *Wayland.Window) void {
    if (self.keyboard.focus == win) self.keyboard.blur(false);
    if (self.pointer.focus == win or self.pointer.title_return == win) self.pointer.reset();
    if (self.pointer.scroll) |*scroll| {
        if (scroll.target == win) scroll.target = null;
        for (self.pointer.stopped.items) |*prior| {
            if (prior.target == win) prior.target = null;
        }
    }
    if (self.ime.focus == win) self.ime.detach();
}

pub fn from(data: ?*anyopaque) *Seat {
    return @ptrCast(@alignCast(data.?));
}

const listener: c.struct_wl_seat_listener = .{ .capabilities = capabilities, .name = seatName };

// The registry name, unlike this human-readable label, identifies removals.
fn seatName(_: ?*anyopaque, _: ?*c.struct_wl_seat, _: [*c]const u8) callconv(.c) void {}

fn capabilities(data: ?*anyopaque, _: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
    const self = from(data);
    // Release any implicit button grab with the original modifier state.
    if (caps & c.WL_SEAT_CAPABILITY_POINTER != 0) {
        if (self.pointer.proxy == null) self.pointer.init(self) catch |err| return self.wl.fail(err);
    } else if (self.pointer.proxy != null) self.pointer.deinit(self);
    if (caps & c.WL_SEAT_CAPABILITY_KEYBOARD != 0) {
        if (self.keyboard.proxy == null) self.keyboard.init(self) catch |err| return self.wl.fail(err);
    } else if (self.keyboard.proxy != null) self.keyboard.deinit();
}

test {
    _ = Keyboard;
    _ = Pointer;
    _ = Clipboard;
    _ = Ime;
}
