//! Discover the compositor's sampling device once, without dispatching any
//! callbacks owned by the UI thread. No dmabuf import/export is needed: Vulkan
//! WSI remains responsible for all buffer negotiation and surface attaches.
const std = @import("std");
const c = @import("c");
const vk = @import("vk");
const dispatch = @import("dispatch.zig");
const Feedback = ?*c.struct_zwp_linux_dmabuf_feedback_v1;
const Array = [*c]c.struct_wl_array;

// A v6 compositor may prefer an adapter unavailable to Vulkan or lacking
// our required features. Keep lower-ranked sampling tranches too, allocating
// only when feedback names more than one node.
pub const Targets = struct {
    first: ?c.dev_t = null,
    others: std.ArrayList(c.dev_t) = .empty,

    pub fn deinit(self: *Targets) void {
        self.others.deinit(std.heap.c_allocator);
    }

    fn add(self: *Targets, node: c.dev_t) !void {
        if (self.first == null) {
            self.first = node;
        } else if (self.first != node) {
            try self.others.append(std.heap.c_allocator, node);
        }
    }

    pub fn rank(self: *const Targets, instance: dispatch.Instance, physical: vk.PhysicalDevice) usize {
        if (self.first == null) return std.math.maxInt(usize);
        var drm: vk.PhysicalDeviceDrmPropertiesEXT = undefined;
        drm.s_type = .physical_device_drm_properties_ext;
        drm.p_next = null;
        var props: vk.PhysicalDeviceProperties2 = .{ .p_next = &drm, .properties = undefined };
        instance.getPhysicalDeviceProperties2(physical, &props);
        return self.priority(&drm);
    }

    fn priority(self: *const Targets, drm: *const vk.PhysicalDeviceDrmPropertiesEXT) usize {
        if (matches(drm, self.first.?)) return 0;
        for (self.others.items, 1..) |node, i| if (matches(drm, node)) return i;
        return std.math.maxInt(usize);
    }
};

pub fn preferred(display: *c.struct_wl_display, surface: *c.struct_wl_surface) !Targets {
    const queue = c.wl_display_create_queue(display) orelse return error.OutOfMemory;
    defer c.wl_event_queue_destroy(queue);
    const proxy = c.wl_proxy_create_wrapper(display) orelse return error.OutOfMemory;
    defer c.wl_proxy_wrapper_destroy(proxy);
    c.wl_proxy_set_queue(@ptrCast(proxy), queue);
    const registry = c.wl_display_get_registry(@ptrCast(proxy)) orelse return error.OutOfMemory;
    defer c.wl_registry_destroy(registry);
    var state: State = .{};
    defer state.pending.deinit();
    errdefer state.committed.deinit();
    if (c.wl_registry_add_listener(registry, &registry_listener, &state) < 0) return error.RegistryListener;
    if (c.wl_display_roundtrip_queue(display, queue) < 0) return error.DisplayDisconnected;
    if (state.version < 4) return .{};
    const dma: *c.struct_zwp_linux_dmabuf_v1 = @ptrCast(c.wl_registry_bind(registry, state.name, &c.zwp_linux_dmabuf_v1_interface, @min(state.version, 6)) orelse return error.OutOfMemory);
    defer c.zwp_linux_dmabuf_v1_destroy(dma);
    const feedback = c.zwp_linux_dmabuf_v1_get_surface_feedback(dma, surface) orelse return error.OutOfMemory;
    defer c.zwp_linux_dmabuf_feedback_v1_destroy(feedback);
    if (c.zwp_linux_dmabuf_feedback_v1_add_listener(feedback, &feedback_listener, &state) < 0) return error.FeedbackListener;
    if (c.wl_display_roundtrip_queue(display, queue) < 0) return error.DisplayDisconnected;
    if (state.failure) |err| return err;
    return state.committed;
}

fn matches(drm: *const vk.PhysicalDeviceDrmPropertiesEXT, device: c.dev_t) bool {
    const major = c.gnu_dev_major(device);
    const minor = c.gnu_dev_minor(device);
    return (drm.has_render == .true and major == drm.render_major and minor == drm.render_minor) or
        (drm.has_primary == .true and major == drm.primary_major and minor == drm.primary_minor);
}

const State = struct {
    name: u32 = 0,
    version: u32 = 0,
    pending: Targets = .{},
    committed: Targets = .{},
    failure: ?error{OutOfMemory} = null,
    target: ?c.dev_t = null,
    sampling: bool = false,

    fn from(data: ?*anyopaque) *State {
        return @ptrCast(@alignCast(data.?));
    }
};

const registry_listener = c.struct_wl_registry_listener{ .global = global, .global_remove = removed };
fn global(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32, interface: [*c]const u8, version: u32) callconv(.c) void {
    if (std.mem.eql(u8, std.mem.span(interface), "zwp_linux_dmabuf_v1")) {
        const state = State.from(data);
        state.name = name;
        state.version = version;
    }
}
fn removed(data: ?*anyopaque, _: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
    const state = State.from(data);
    if (state.name == name) state.version = 0;
}

const feedback_listener = c.struct_zwp_linux_dmabuf_feedback_v1_listener{
    .done = done,
    .format_table = formatTable,
    .main_device = mainDevice,
    .tranche_target_device = trancheTarget,
    .tranche_formats = trancheFormats,
    .tranche_flags = trancheFlags,
    .tranche_done = trancheDone,
};

fn readDevice(device: Array) ?c.dev_t {
    if (device.*.size != @sizeOf(c.dev_t)) return null;
    // Wayland arrays only guarantee four-byte alignment.
    const ptr: *align(1) const c.dev_t = @ptrCast(device.*.data.?);
    return ptr.*;
}
fn mainDevice(data: ?*anyopaque, _: Feedback, device: Array) callconv(.c) void {
    State.from(data).pending.first = readDevice(device);
}
fn trancheTarget(data: ?*anyopaque, _: Feedback, device: Array) callconv(.c) void {
    State.from(data).target = readDevice(device);
}
fn trancheFlags(data: ?*anyopaque, _: Feedback, flags: u32) callconv(.c) void {
    State.from(data).sampling = flags & c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SAMPLING != 0;
}
fn trancheDone(data: ?*anyopaque, _: Feedback) callconv(.c) void {
    const state = State.from(data);
    if (state.sampling and state.failure == null) {
        if (state.target) |node| state.pending.add(node) catch |err| {
            state.failure = err;
        };
    }
    state.sampling = false;
    state.target = null;
}
fn formatTable(_: ?*anyopaque, _: Feedback, fd: i32, _: u32) callconv(.c) void {
    _ = c.close(fd);
}
// Multiple updates can arrive during one roundtrip. Only done commits a
// complete set; a later partial update must not contaminate the selection.
fn done(data: ?*anyopaque, _: Feedback) callconv(.c) void {
    const state = State.from(data);
    std.mem.swap(Targets, &state.pending, &state.committed);
    state.pending.first = null;
    state.pending.others.clearRetainingCapacity();
}
// Vulkan WSI negotiates formats independently.
fn trancheFormats(_: ?*anyopaque, _: Feedback, _: Array) callconv(.c) void {}

test "sampling priority falls through unavailable GPUs and changes only at feedback done" {
    var state: State = .{};
    defer state.pending.deinit();
    defer state.committed.deinit();
    const sampling = c.ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SAMPLING;
    state.target = 3;
    trancheDone(&state, null);
    state.target = 4;
    trancheFlags(&state, null, sampling);
    trancheDone(&state, null);
    state.target = 5;
    trancheFlags(&state, null, sampling);
    trancheDone(&state, null);
    done(&state, null);
    var drm: vk.PhysicalDeviceDrmPropertiesEXT = undefined;
    drm.has_primary = .false;
    drm.has_render = .true;
    drm.render_major = c.gnu_dev_major(5);
    drm.render_minor = c.gnu_dev_minor(5);
    try std.testing.expectEqual(1, state.committed.priority(&drm));
    state.target = 5;
    trancheFlags(&state, null, sampling);
    trancheDone(&state, null);
    try std.testing.expectEqual(1, state.committed.priority(&drm));
    done(&state, null);
    try std.testing.expectEqual(0, state.committed.priority(&drm));
    drm.render_minor = c.gnu_dev_minor(4);
    try std.testing.expectEqual(std.math.maxInt(usize), state.committed.priority(&drm));
}
