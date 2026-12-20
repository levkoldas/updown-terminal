const std = @import("std");
const vk = @import("vk");
const dispatch = @import("dispatch.zig");
const Device = @import("Device.zig");
const Damage = @import("Damage.zig");
const image = @import("image.zig");
const Swapchain = @This();
const alloc = std.heap.c_allocator;
const local_capacity = 8;
// VK_KHR_wayland_surface requires MAILBOX. Configures bypass the UI's
// frame callback; never queue stale frames behind a hidden window.
const mode: vk.SurfacePresentModeKHR = .{ .present_mode = .mailbox_khr };

handle: vk.SwapchainKHR = .null,
images: []Image = &.{},
extent: vk.Extent2D = .{ .width = 0, .height = 0 },
format_index: usize = 0,
translucent: bool = false,
last_submit: u64 = 0,
presents: u64 = 0,
completed_present: u64 = 0,
suboptimal: bool = false,
acquired_suboptimal: bool = false,
matched: bool = false,

/// A frame's timeline value only retires rendering. WSI may still be using its
/// wait semaphore. Give each image its own semaphore, reused *after* acquisition
/// and its device-side wait, and a present fence for safe retirement.
pub const Image = struct {
    handle: vk.Image,
    view: vk.ImageView = .null,
    finished: vk.Semaphore = .null,
    fence: vk.Fence = .null,
    pending: u64 = 0,
    repair: Damage = .{},

    // A resize generation often presents just one image. Like its deferred
    // backing memory, only create presentation resources on first acquire.
    pub fn prepare(self: *Image, device: *Device, format: vk.Format, extent: vk.Extent2D) !void {
        const dev = device.dev;
        const view = try image.view(dev, self.handle, format, null);
        errdefer dev.destroyImageView(view, null);
        if (device.spare_present) |pair| {
            try dev.resetFences(&.{pair.fence});
            self.fence = pair.fence;
            self.finished = pair.finished;
            device.spare_present = null;
        } else {
            const finished = try dev.createSemaphore(&.{}, null);
            errdefer dev.destroySemaphore(finished, null);
            self.fence = try dev.createFence(&.{}, null);
            self.finished = finished;
        }
        self.view = view;
        self.repair.add(.full(extent));
    }

    fn deinit(self: *Image, dev: dispatch.Device, reuse: ?*Device) void {
        if (self.view == .null) return;
        dev.destroyImageView(self.view, null);
        // Only completed generations reach the reuse path. A pending
        // serial identifies a signaled fence and a consumed binary wait,
        // including when a direct present exchanged the semaphore.
        if (reuse) |device| {
            if (self.pending != 0 and device.spare_present == null) {
                device.spare_present = .{ .finished = self.finished, .fence = self.fence };
                return;
            }
        }
        dev.destroyFence(self.fence, null);
        dev.destroySemaphore(self.finished, null);
    }
};

// A capability query can fail or reject a transient resize before WSI
// ever sees oldSwapchain. Keep both generations intact until that point.
fn retire(self: *Swapchain, device: *Device, extent: vk.Extent2D, caps: *const vk.SurfaceCapabilitiesKHR, retired: *Swapchain) !vk.SwapchainKHR {
    if (extent.width < caps.min_image_extent.width or extent.width > caps.max_image_extent.width or
        extent.height < caps.min_image_extent.height or extent.height > caps.max_image_extent.height) return error.InvalidSurfaceExtent;
    const old = self.handle;
    // A resize can go out of date on its very first acquire. Keep the
    // previous frame retiring asynchronously: the unused chain needs no
    // retirement slot, only a live oldSwapchain until creation returns.
    if (old != .null and self.last_submit == 0 and self.presents == 0) return old;
    try retired.drain(device);
    retired.release(device.dev, device);
    retired.* = self.*;
    self.* = .{};
    return old;
}

fn capabilities(device: *const Device, surface: vk.SurfaceKHR) !vk.SurfaceCapabilitiesKHR {
    var result: vk.SurfaceCapabilities2KHR = .{ .surface_capabilities = undefined };
    try device.instance.getPhysicalDeviceSurfaceCapabilities2KHR(device.physical, &.{
        .surface = surface,
        .p_next = &mode,
    }, &result);
    return result.surface_capabilities;
}

pub fn supportsOpacity(device: *const Device, surface: vk.SurfaceKHR) !bool {
    return (try capabilities(device, surface)).supported_composite_alpha.pre_multiplied_khr;
}

fn compositeAlpha(supported: vk.CompositeAlphaFlagsKHR, translucent: bool) !vk.CompositeAlphaFlagsKHR {
    if (!translucent and supported.opaque_khr) return .{ .opaque_khr = true };
    if (supported.pre_multiplied_khr) return .{ .pre_multiplied_khr = true };
    // Only fully opaque pixels are independent of the composition convention.
    if (translucent) return error.UnsupportedBackgroundOpacity;
    if (supported.inherit_khr) return .{ .inherit_khr = true };
    return .{ .post_multiplied_khr = true };
}

pub fn init(self: *Swapchain, device: *Device, surface: vk.SurfaceKHR, extent: vk.Extent2D, translucent: bool, retired: *Swapchain) !void {
    const dev = device.dev;
    const format_index = try device.formatIndex(device.physical, surface) orelse return error.NoSurfaceFormat;
    const format = Device.formats[format_index];
    const caps = try capabilities(device, surface);
    const alpha = try compositeAlpha(caps.supported_composite_alpha, translucent);
    const old = try self.retire(device, extent, &caps, retired);
    const modes = vk.SwapchainPresentModesCreateInfoKHR{ .present_mode_count = 1, .p_present_modes = &.{mode.present_mode} };
    // Allow an image on screen, one pending and one being rendered. Some
    // mailbox implementations require more; memory is deferred to acquire.
    var count = @max(3, caps.min_image_count);
    if (caps.max_image_count != 0) count = @min(count, caps.max_image_count);
    const replacement = dev.createSwapchainKHR(&.{
        .p_next = &modes,
        .flags = .{ .deferred_memory_allocation_khr = true },
        .surface = surface,
        .min_image_count = count,
        .image_format = format,
        .image_color_space = .srgb_nonlinear_khr,
        .image_extent = extent,
        .image_array_layers = 1,
        .image_usage = .{ .color_attachment = true },
        .image_sharing_mode = .exclusive,
        .pre_transform = caps.current_transform,
        .composite_alpha = alpha,
        .present_mode = mode.present_mode,
        // Occluded pixels still belong to the retained image on reacquire.
        .clipped = .false,
        .old_swapchain = old,
    }, null);
    // WSI retires oldSwapchain even on failure. A submitted generation
    // has already moved to retired; only an unused one remains here.
    self.deinit(dev);
    const handle = try replacement;
    errdefer dev.destroySwapchainKHR(handle, null);
    var local: [local_capacity]vk.Image = undefined;
    var image_count: u32 = local.len;
    const status = try dev.getSwapchainImagesKHR(handle, &image_count, &local);
    const handles = if (status == .incomplete) try dev.getSwapchainImagesAllocKHR(handle, alloc) else local[0..image_count];
    defer if (status == .incomplete) alloc.free(handles);
    const images = try alloc.alloc(Image, handles.len);
    for (handles, images) |raw, *item| item.* = .{ .handle = raw };
    self.* = .{ .handle = handle, .images = images, .extent = extent, .format_index = format_index, .translucent = translucent };
}

// KHR_swapchain_maintenance1 orders fence signals on one queue and
// swapchain. The latest outstanding fence covers all preceding presents,
// even when the last submission never reached vkQueuePresentKHR.
fn waitPresent(self: *Swapchain, item: *Image, dev: dispatch.Device) !void {
    // Mailbox can return images out of presentation order. A later fence
    // already waited on for reuse also proves this one safe to reset.
    if (item.pending <= self.completed_present) return;
    if (try dev.waitForFences(&.{item.fence}, .true, std.math.maxInt(u64)) != .success) return error.PresentTimeout;
    self.completed_present = item.pending;
}

const FenceGroup = struct {
    handles: [local_capacity]vk.Fence = undefined,
    count: usize = 0,
};

fn lastPending(self: *Swapchain, group: ?*FenceGroup) ?*Image {
    var last: ?*Image = null;
    for (self.images) |*item| {
        if (item.pending == 0) continue;
        // Earlier out-of-order presents can be known complete without
        // having had their fences reset yet. Include those in the group.
        if (group) |set| {
            set.handles[set.count] = item.fence;
            set.count += 1;
        }
        if (item.pending > self.completed_present and (last == null or item.pending > last.?.pending)) last = item;
    }
    return last;
}

pub fn drain(self: *Swapchain, device: *Device) !void {
    try device.wait(self.last_submit);
    if (self.lastPending(null)) |item| {
        try self.waitPresent(item, device.dev);
        // A direct present can accompany a newer, independent atlas copy.
        // Observe its completion on close without waiting for that transfer.
        if (device.completed != device.submitted) device.completed = try device.dev.getSemaphoreCounterValue(device.timeline);
    }
}

pub fn collect(self: *Swapchain, device: *Device) !void {
    if (self.handle == .null) return;
    if (self.last_submit > device.completed) {
        device.completed = try device.dev.getSemaphoreCounterValue(device.timeline);
        if (self.last_submit > device.completed) return;
    }
    if (self.lastPending(null)) |item| {
        if (try device.dev.getFenceStatus(item.fence) == .not_ready) return;
    }
    self.release(device.dev, device);
}

pub fn deinit(self: *Swapchain, dev: dispatch.Device) void {
    self.release(dev, null);
}

fn release(self: *Swapchain, dev: dispatch.Device, reuse: ?*Device) void {
    if (self.handle == .null) return;
    for (self.images) |*item| item.deinit(dev, reuse);
    alloc.free(self.images);
    dev.destroySwapchainKHR(self.handle, null);
    self.* = .{};
}

pub fn acquire(self: *Swapchain, dev: dispatch.Device, available: vk.Semaphore) !u32 {
    // A finite timeout is required when WSI cannot guarantee forward progress.
    const acquired = try dev.acquireNextImageKHR(self.handle, 2_000_000_000, available, .null);
    switch (acquired.result) {
        .suboptimal_khr, .success => self.acquired_suboptimal = acquired.result == .suboptimal_khr,
        .timeout, .not_ready => return error.AcquireTimeout,
        else => unreachable,
    }
    return acquired.image_index;
}

fn enqueued(self: *Swapchain, item: *Image, direct: ?*vk.Semaphore) void {
    // On a direct present, the previous fence wait makes the image's old
    // semaphore available for the next acquire. Leave the new WSI wait with
    // the image, protected by its fence even across a resize or window close.
    if (direct) |available| std.mem.swap(vk.Semaphore, available, &item.finished);
    self.presents += 1;
    item.pending = self.presents;
    item.repair.len = 0;
}

fn presentRegion(damage: *const Damage, rects: *[Damage.limit]vk.RectLayerKHR) vk.PresentRegionKHR {
    // Zero rectangles request a full repaint, and validation rejects a
    // zero-area origin rectangle. A required commit of identical content
    // only needs the smallest nonempty hint; it does not need GPU repair.
    const pixel = Damage.Band.full(.{ .width = 1, .height = 1 });
    const bands: []const Damage.Band = if (damage.len == 0) &.{pixel} else damage.items();
    for (bands, 0..) |band, i| {
        const rect = band.rect();
        rects[i] = .{ .offset = rect.offset, .extent = rect.extent, .layer = 0 };
    }
    return .{ .rectangle_count = @intCast(bands.len), .p_rectangles = rects };
}

// Frame-paced draws often find every previous present complete. A single
// successful status query on the newest fence lets us reset the whole
// group, including images acquired out of order. Never wait for a newer
// image just to batch resets, or include an unused/already reset fence.
fn resetForPresent(self: *Swapchain, device: *Device, item: *Image, rendered: bool) !void {
    if (item.pending == 0) return;
    const dev = device.dev;
    if (item.pending < self.presents and self.images.len <= local_capacity and
        device.submitted - device.completed <= @intFromBool(rendered))
    {
        var group: FenceGroup = .{};
        if (self.lastPending(&group)) |last| {
            if (try dev.getFenceStatus(last.fence) == .success) {
                try dev.resetFences(group.handles[0..group.count]);
                self.completed_present = last.pending;
                for (self.images) |*entry| entry.pending = 0;
                return;
            }
        }
    }
    try self.waitPresent(item, dev);
    try dev.resetFences(&.{item.fence});
    item.pending = 0;
}

pub fn present(self: *Swapchain, device: *Device, index: u32, damage: *const Damage, direct: ?*vk.Semaphore) !void {
    const item = &self.images[index];
    // Acquiring and waiting on the device already orders semaphore reuse.
    // Only fence reset needs a host wait; let rendering overlap it.
    try self.resetForPresent(device, item, direct == null);
    var info: vk.PresentInfoKHR = .{
        .wait_semaphore_count = 1,
        .p_wait_semaphores = @ptrCast(direct orelse &item.finished),
        .swapchain_count = 1,
        .p_swapchains = @ptrCast(&self.handle),
        .p_image_indices = @ptrCast(&index),
    };
    // Incremental present describes changes since the last *presentation*,
    // unlike render-area damage which includes missed frames for this image.
    var rects: [Damage.limit]vk.RectLayerKHR = undefined;
    var region: vk.PresentRegionKHR = undefined;
    const regions: vk.PresentRegionsKHR = .{ .swapchain_count = 1, .p_regions = @ptrCast(&region) };
    if (device.features.incremental) {
        region = presentRegion(damage, &rects);
        info.p_next = &regions;
    }
    const fence = vk.SwapchainPresentFenceInfoKHR{ .p_next = info.p_next, .swapchain_count = 1, .p_fences = @ptrCast(&item.fence) };
    info.p_next = &fence;
    const result = device.dev.queuePresentKHR(device.queue, &info) catch |err| {
        // WSI rejection still enqueues the wait operations and present fence.
        if (err == error.OutOfDateKHR or err == error.SurfaceLostKHR) self.enqueued(item, direct);
        return err;
    };
    self.enqueued(item, direct);
    self.presented(result);
}

fn presented(self: *Swapchain, result: vk.Result) void {
    // SUBOPTIMAL is advisory. If even a newly negotiated generation is
    // suboptimal, recreating it on every draw just discards the retained
    // images. Re-arm when a complete acquire/present pair matches again.
    // Extent changes and OUT_OF_DATE are always handled independently.
    const advisory = self.acquired_suboptimal or result == .suboptimal_khr;
    self.suboptimal = self.matched and advisory;
    self.matched = !advisory;
}

test "translucent surfaces require premultiplied composition even when opaque is preferred" {
    const both: vk.CompositeAlphaFlagsKHR = .{ .opaque_khr = true, .pre_multiplied_khr = true };
    try std.testing.expectEqual(vk.CompositeAlphaFlagsKHR{ .opaque_khr = true }, try compositeAlpha(both, false));
    try std.testing.expectEqual(vk.CompositeAlphaFlagsKHR{ .pre_multiplied_khr = true }, try compositeAlpha(both, true));
    const fallback: vk.CompositeAlphaFlagsKHR = .{ .inherit_khr = true, .post_multiplied_khr = true };
    try std.testing.expectError(error.UnsupportedBackgroundOpacity, compositeAlpha(fallback, true));
    try std.testing.expectError(error.UnsupportedBackgroundOpacity, compositeAlpha(.{ .opaque_khr = true }, true));
    try std.testing.expect((try compositeAlpha(fallback, false)).inherit_khr);
}

test "a rejected surface resize retains the presentable image and its pending predecessor" {
    var device: Device = undefined;
    var caps: vk.SurfaceCapabilitiesKHR = undefined;
    caps.min_image_extent = .{ .width = 2, .height = 2 };
    caps.max_image_extent = .{ .width = 2048, .height = 1024 };
    var current: Swapchain = .{ .handle = @fromBackingInt(2), .presents = 7 };
    var retired: Swapchain = .{ .handle = @fromBackingInt(1), .last_submit = 3 };
    try std.testing.expectError(error.InvalidSurfaceExtent, current.retire(&device, .{ .width = 1, .height = 500 }, &caps, &retired));
    try std.testing.expectError(error.InvalidSurfaceExtent, current.retire(&device, .{ .width = 500, .height = 1025 }, &caps, &retired));
    try std.testing.expectEqual(2, @backingInt(current.handle));
    try std.testing.expectEqual(7, current.presents);
    try std.testing.expectEqual(1, @backingInt(retired.handle));
    try std.testing.expectEqual(3, retired.last_submit);
}

test "a resize superseded before its first submit need not drain the last visible frame" {
    var device: Device = undefined;
    device.completed = 6;
    var caps: vk.SurfaceCapabilitiesKHR = undefined;
    caps.min_image_extent = .{ .width = 1, .height = 1 };
    caps.max_image_extent = .{ .width = 2048, .height = 1024 };
    var images = [_]Image{.{ .handle = .null, .pending = 4 }};
    var retired: Swapchain = .{ .handle = @fromBackingInt(1), .images = &images, .last_submit = 7, .presents = 4 };
    var current: Swapchain = .{ .handle = @fromBackingInt(2) };
    const old = try current.retire(&device, .{ .width = 800, .height = 600 }, &caps, &retired);
    try std.testing.expectEqual(2, @backingInt(old));
    try std.testing.expectEqual(old, current.handle);
    try std.testing.expectEqual(1, @backingInt(retired.handle));
    try std.testing.expectEqual(7, retired.last_submit);
    try std.testing.expect(retired.lastPending(null) == &images[0]);
    try std.testing.expectEqual(6, device.completed);
}

test "persistent WSI advisories do not recreate fresh images until the surface changes again" {
    var chain: Swapchain = .{};
    chain.acquired_suboptimal = true;
    chain.presented(.success);
    try std.testing.expect(!chain.suboptimal);
    chain.acquired_suboptimal = false;
    chain.presented(.suboptimal_khr);
    try std.testing.expect(!chain.suboptimal);
    chain.presented(.success);
    chain.presented(.suboptimal_khr);
    try std.testing.expect(chain.suboptimal);
    chain = .{};
    chain.presented(.success);
    chain.acquired_suboptimal = true;
    chain.presented(.success);
    try std.testing.expect(chain.suboptimal);
}

test "direct presentations transfer the acquire wait and retire in order without a timeline advance" {
    var images = [_]Image{
        .{ .handle = .null, .finished = @fromBackingInt(1) },
        .{ .handle = .null, .finished = @fromBackingInt(2) },
    };
    var chain: Swapchain = .{ .images = &images, .last_submit = 5 };
    var available: vk.Semaphore = @fromBackingInt(3);
    chain.enqueued(&images[0], &available);
    try std.testing.expectEqual(1, @backingInt(available));
    chain.enqueued(&images[1], &available);
    try std.testing.expectEqual(2, @backingInt(available));
    try std.testing.expectEqual(3, @backingInt(images[0].finished));
    try std.testing.expectEqual(1, @backingInt(images[1].finished));
    try std.testing.expect(chain.lastPending(null) == &images[1]);
    try std.testing.expectEqual(5, chain.last_submit);
}

test "unchanged commits give WSI a nonempty region valid even for a one-pixel image" {
    var rects: [Damage.limit]vk.RectLayerKHR = undefined;
    const region = presentRegion(&.{}, &rects);
    try std.testing.expectEqual(1, region.rectangle_count);
    try std.testing.expectEqual(vk.RectLayerKHR{
        .offset = .{ .x = 0, .y = 0 },
        .extent = .{ .width = 1, .height = 1 },
        .layer = 0,
    }, rects[0]);
}

test "a newer completed mailbox fence retires earlier images but not a fresh direct present" {
    var images = [_]Image{
        .{ .handle = .null, .pending = 7 },
        .{ .handle = .null, .pending = 4 },
    };
    var chain: Swapchain = .{ .images = &images, .presents = 7, .completed_present = 7 };
    try std.testing.expect(chain.lastPending(null) == null);
    var available: vk.Semaphore = @fromBackingInt(5);
    chain.enqueued(&images[0], &available);
    try std.testing.expect(chain.lastPending(null) == &images[0]);
    try std.testing.expectEqual(8, images[0].pending);
}

test "a mailbox reset covers older completed waits but excludes already reset and unused images" {
    var images = [_]Image{
        .{ .handle = .null, .fence = @fromBackingInt(1), .pending = 4 },
        .{ .handle = .null, .fence = @fromBackingInt(2) },
        .{ .handle = .null, .fence = @fromBackingInt(3), .pending = 8 },
        .{ .handle = .null },
        .{ .handle = .null, .fence = @fromBackingInt(5), .pending = 7 },
    };
    var chain: Swapchain = .{ .images = &images, .presents = 8, .completed_present = 6 };
    var group: FenceGroup = .{};
    try std.testing.expect(chain.lastPending(&group) == &images[2]);
    try std.testing.expectEqualSlices(vk.Fence, &.{ images[0].fence, images[2].fence, images[4].fence }, group.handles[0..group.count]);
    // If probing the newest fence found it unsignaled, all three waits
    // are still associated with their respective images.
    try std.testing.expectEqual(4, images[0].pending);
    try std.testing.expectEqual(8, images[2].pending);
    try std.testing.expectEqual(7, images[4].pending);
}

test "retirement follows presentation order, not acquisition index or an abandoned submit" {
    var images = [_]Image{
        .{ .handle = .null, .finished = .null, .fence = .null, .pending = 8 },
        .{ .handle = .null, .finished = .null, .fence = .null, .pending = 4 },
    };
    var chain: Swapchain = .{ .images = &images, .last_submit = 11 };
    try std.testing.expect(chain.lastPending(null) == &images[0]);
    images[0].pending = 0;
    try std.testing.expect(chain.lastPending(null) == &images[1]);
    images[1].pending = 0;
    try std.testing.expect(chain.lastPending(null) == null);
}
