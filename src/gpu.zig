//! Vulkan 1.4 backend. Gpu and its dispatch tables stay at a stable address;
//! all windows share one render thread, graphics queue, pipeline cache and atlas.
const std = @import("std");
const c = @import("c");
const vk = @import("vk");
const Device = @import("gpu/Device.zig");
const Pipeline = @import("gpu/Pipeline.zig");
const Swapchain = @import("gpu/Swapchain.zig");
const Atlas = @import("gpu/Atlas.zig");
const Damage = @import("gpu/Damage.zig");
const Geometry = @import("gpu/Geometry.zig");
const image = @import("gpu/image.zig");
const Gpu = @This();

pub const Row = Geometry.Row;
pub const Quad = Geometry.Quad;
pub const Upload = Atlas.Upload;

device: Device,
pipeline: Pipeline,
atlas: Atlas,
// Before each Geometry.update at most the latest submission is still
// pending. Geometry uses this bound to retire mapped read ranges.
frames: [2]Frame,
retiring: std.DoublyLinkedList,

pub fn init(self: *Gpu, display: *c.struct_wl_display, surface: *c.struct_wl_surface) !void {
    try self.device.init(display, surface);
    errdefer self.device.deinit();
    self.pipeline = try Pipeline.init(&self.device);
    errdefer self.pipeline.deinit(&self.device);
    self.atlas = .{};
    self.retiring = .{};
    var initialized: usize = 0;
    errdefer for (self.frames[0..initialized]) |*frame| frame.deinit(&self.device);
    for (&self.frames) |*frame| {
        frame.* = try Frame.init(&self.device);
        initialized += 1;
    }
}

/// Only for a native window not yet owned by a GPU Window. Once initialized,
/// query the existing Vulkan surface with Window.supportsOpacity instead.
pub fn supportsOpacity(self: *Gpu, native: *c.struct_wl_surface) !bool {
    const surface = try Window.presentableSurface(&self.device, native);
    defer self.device.instance.destroySurfaceKHR(surface, null);
    return Swapchain.supportsOpacity(&self.device, surface);
}

pub fn deinit(self: *Gpu) void {
    self.device.wait(self.device.submitted) catch |err| std.log.err("Vulkan drain: {s}", .{@errorName(err)});
    for (&self.frames) |*frame| frame.deinit(&self.device);
    self.atlas.deinit(&self.device);
    self.pipeline.deinit(&self.device);
    self.device.deinit();
}

// Frame-paced draws usually find the GPU idle. Reuse the most recent
// pool and mappings instead of warming two sets. With work outstanding,
// wait only for the older slot, leaving at most the latest draw in flight.
fn nextFrame(self: *Gpu) *Frame {
    const latest = @intFromBool(self.frames[1].serial > self.frames[0].serial);
    return &self.frames[if (self.device.completed == self.device.submitted) latest else 1 - latest];
}

fn recycle(self: *Gpu, uploading: bool) !*Frame {
    const device = &self.device;
    if (device.completed != device.submitted) device.completed = try device.dev.getSemaphoreCounterValue(device.timeline);
    const next = self.nextFrame();
    try device.wait(next.serial);
    self.collectUploads(uploading);
    try self.collectRetired();
    return next;
}

fn collectRetired(self: *Gpu) !void {
    const device = &self.device;
    // A resize or a large scene replacement may be the last draw in a
    // window. Reap its resources on any window's timeline progress, without
    // waiting for unrelated presents or scanning all idle windows.
    var node = self.retiring.first;
    while (node) |link| {
        node = link.next;
        const window: *Window = @alignCast(@fieldParentPtr("retirement", link));
        window.geometry.collectIdle(device);
        if (window.retired.last_submit <= device.completed) try window.retired.collect(device);
        if (!window.pending()) self.retiring.remove(link);
    }
}

// Direct presents do not advance the timeline or rotate the frame index.
// Reap every completed growth copy, including the last submitted frame.
fn collectUploads(self: *Gpu, uploading: bool) void {
    for (&self.frames) |*frame| {
        if (!frame.recorded or frame.serial > self.device.completed) continue;
        frame.stage.recycle(&self.device);
        // The next upload can borrow either slot. Let reserve see its
        // byte count before shedding an idle but usable staging buffer.
        if (!uploading) frame.stage.buffer.trim(&self.device, 0);
        if (self.device.completed == self.device.submitted and self.device.submitted - frame.serial >= self.frames.len)
            frame.table.trim(&self.device, 0);
    }
}

const Frame = struct {
    pool: vk.CommandPool,
    cmd: vk.CommandBuffer,
    available: vk.Semaphore,
    serial: u64 = 0,
    recorded: bool = false,
    stage: Atlas.Staging = .{},
    table: Device.Buffer = .{},
    table_owner: ?*Window = null,

    fn init(device: *const Device) !Frame {
        const dev = device.dev;
        const pool = try dev.createCommandPool(&.{ .queue_family_index = device.family, .flags = .{ .transient = true } }, null);
        errdefer dev.destroyCommandPool(pool, null);
        var cmd: vk.CommandBuffer = undefined;
        try dev.allocateCommandBuffers(&.{ .command_pool = pool, .level = .primary, .command_buffer_count = 1 }, @ptrCast(&cmd));
        return .{ .pool = pool, .cmd = cmd, .available = try dev.createSemaphore(&.{}, null) };
    }

    fn deinit(self: *Frame, device: *Device) void {
        device.dev.destroyCommandPool(self.pool, null);
        device.dev.destroySemaphore(self.available, null);
        self.table.deinit(device);
        self.stage.deinit(device);
    }

    fn submit(self: *Frame, device: *Device, wait: vk.Semaphore, finished: vk.Semaphore) !void {
        // A render consumes acquire and produces a present wait. A pure
        // upload uses neither; an error drain consumes only the pending wait.
        const commands = wait == .null or finished != .null;
        const value = device.submitted + 1;
        try device.dev.queueSubmit2(device.queue, &.{.{
            .wait_semaphore_info_count = @intFromBool(wait != .null),
            .p_wait_semaphore_infos = &.{.{
                .semaphore = wait,
                .value = 0,
                .stage_mask = if (commands) .{ .color_attachment_output = true } else .{ .all_commands = true },
                .device_index = 0,
            }},
            .command_buffer_info_count = @intFromBool(commands),
            .p_command_buffer_infos = &.{.{ .command_buffer = self.cmd, .device_mask = 1 }},
            .signal_semaphore_info_count = if (finished == .null) 1 else 2,
            .p_signal_semaphore_infos = &.{
                .{ .semaphore = device.timeline, .value = value, .stage_mask = .{ .all_commands = true }, .device_index = 0 },
                .{ .semaphore = finished, .value = 0, .stage_mask = .{ .all_commands = true }, .device_index = 0 },
            },
        }}, .null);
        device.submitted = value;
        self.serial = value;
    }
};

pub const Window = struct {
    gpu: *Gpu,
    native: *c.struct_wl_surface,
    surface: vk.SurfaceKHR,
    chain: Swapchain = .{},
    retired: Swapchain = .{},
    // Windows stay pinned from init through deinit. Outside draw, membership
    // in gpu.retiring is exactly the presence of outstanding retirements.
    retirement: std.DoublyLinkedList.Node = .{},
    geometry: Geometry = .{},
    last_recycle: u64 = 0,
    background_opacity: f32 = 1,
    last_opacity: f32 = 1,

    pub fn init(self: *Window, gpu: *Gpu, surface: *c.struct_wl_surface) !void {
        self.* = .{ .gpu = gpu, .native = surface, .surface = try presentableSurface(&gpu.device, surface) };
    }

    fn presentableSurface(device: *const Device, native: *c.struct_wl_surface) !vk.SurfaceKHR {
        const surface = try device.createSurface(native);
        errdefer device.instance.destroySurfaceKHR(surface, null);
        if (try device.instance.getPhysicalDeviceSurfaceSupportKHR(device.physical, device.family, surface) != .true) return error.SurfaceNotPresentable;
        return surface;
    }

    pub fn supportsOpacity(self: *const Window) !bool {
        return Swapchain.supportsOpacity(&self.gpu.device, self.surface);
    }

    fn pending(self: *const Window) bool {
        return self.retired.handle != .null or self.geometry.retired != null;
    }

    pub fn deinit(self: *Window) void {
        if (self.pending()) self.gpu.retiring.remove(&self.retirement);
        const device = &self.gpu.device;
        for ([_]*Swapchain{ &self.chain, &self.retired }) |chain| {
            chain.drain(device) catch |err| std.log.err("Vulkan window drain: {s}", .{@errorName(err)});
            chain.deinit(device.dev);
        }
        // Both chains have drained every draw that read our tables. A
        // newer upload-only submission can still own the slot, not the table.
        for (&self.gpu.frames) |*frame| {
            if (frame.table_owner != self) continue;
            frame.table_owner = null;
            frame.table.trim(device, 0);
        }
        self.gpu.collectUploads(false);
        // Closing may be the last GPU work for a long time. Its drain
        // also retires earlier submissions from other, now idle windows.
        self.gpu.collectRetired() catch |err| std.log.err("Vulkan window retirement: {s}", .{@errorName(err)});
        self.geometry.deinit(device);
        if (self.surface != .null) device.instance.destroySurfaceKHR(self.surface, null);
    }

    fn rebuild(self: *Window, extent: vk.Extent2D, lost: bool) !void {
        const device = &self.gpu.device;
        // Surface image limits alone don't bound the render area. First use
        // must clear the entire attachment, even for an empty terminal.
        const limits = &device.properties.limits;
        if (extent.width > limits.max_framebuffer_width or extent.height > limits.max_framebuffer_height)
            return error.InvalidSurfaceExtent;
        if (!lost) {
            if (self.chain.init(device, self.surface, extent, self.background_opacity < 1, &self.retired)) |_| {
                return;
            } else |err| if (err != error.SurfaceLostKHR) return err;
        }
        // Surface loss can precede or follow retirement of the active chain.
        // No generation can outlive the lost surface or be handed to WSI.
        for ([_]*Swapchain{ &self.chain, &self.retired }) |chain| {
            try chain.drain(device);
            chain.deinit(device.dev);
        }
        device.instance.destroySurfaceKHR(self.surface, null);
        self.surface = .null;
        self.surface = try presentableSurface(device, self.native);
        try self.chain.init(device, self.surface, extent, self.background_opacity < 1, &self.retired);
    }

    fn compositionChanged(self: *const Window) bool {
        return self.chain.translucent != (self.background_opacity < 1);
    }

    // A rejected configure must be isolated before its frame can generate
    // glyph uploads shared by other windows. Leave recovery after submission
    // to draw: failures there cannot be treated as local resize errors.
    pub fn prepare(self: *Window, width: u32, height: u32) !void {
        if (width == 0 or height == 0) return error.InvalidSurfaceExtent;
        const extent: vk.Extent2D = .{ .width = width, .height = height };
        if (!self.chain.suboptimal and !self.compositionChanged() and std.meta.eql(self.chain.extent, extent)) return;
        if (self.pending()) self.gpu.retiring.remove(&self.retirement);
        defer if (self.pending()) self.gpu.retiring.append(&self.retirement);
        try self.rebuild(extent, false);
    }

    /// Slots identify individual placements. Equal content indices identify
    /// one immutable quad stream per draw; change its version when reassigning
    /// the index or changing geometry or atlas content, not on translation.
    /// Uploads are nonoverlapping, tightly packed and borrowed for this call.
    /// Advance atlas_recycle whenever previously occupied texels can be reused.
    pub fn draw(self: *Window, bg: u32, rows: []const Row, uploads: []const Upload, atlas_recycle: u64) !void {
        // Active windows reuse completed blocks before trimming. Restore list
        // membership even if acquisition, recording or presentation fails.
        if (self.pending()) self.gpu.retiring.remove(&self.retirement);
        defer if (self.pending()) self.gpu.retiring.append(&self.retirement);
        const extent = self.chain.extent;
        // A config reload can change the composite mode without a configure.
        if (self.compositionChanged()) try self.rebuild(extent, false);
        const before = self.chain.presents;
        self.render(bg, rows, uploads, atlas_recycle, false) catch |err| switch (err) {
            error.OutOfDateKHR, error.SurfaceLostKHR, error.AcquireTimeout => {
                // A rejected present, even a direct one with no timeline
                // advance, already committed the geometry and any uploads.
                // A failed acquire did neither. Snapshot before retirement.
                const presented = self.chain.presents != before;
                try self.rebuild(extent, err == error.SurfaceLostKHR);
                try self.render(bg, rows, if (presented) &.{} else uploads, atlas_recycle, presented);
            },
            else => return err,
        };
        self.last_recycle = atlas_recycle;
        self.last_opacity = self.background_opacity;
    }

    fn render(self: *Window, bg: u32, rows: []const Row, uploads: []const Upload, atlas_recycle: u64, replay: bool) !void {
        const gpu = self.gpu;
        const device = &gpu.device;
        const dev = device.dev;
        const frame = try gpu.recycle(uploads.len != 0);
        // The timeline poll above often retires the old generation. Drop
        // its backing memory before WSI backs the first replacement image;
        // don't wait for a pending present just to reduce the peak.
        if (self.retired.last_submit <= device.completed) try self.retired.collect(device);
        const chain = &self.chain;
        const presents = chain.presents;
        const index = try chain.acquire(dev, frame.available);
        var pending_signal = frame.available;
        errdefer if (chain.presents == presents) {
            // A failed enqueue leaves either the acquire or the render signal
            // unconsumed. The render timeline and binary signals in the same
            // submit are unordered; only a later wait retires both safely.
            // The image is still acquired, so retire its generation too.
            chain.suboptimal = true;
            frame.submit(device, pending_signal, .null) catch |failure| std.log.err("Vulkan semaphore drain: {s}", .{@errorName(failure)});
            chain.last_submit = device.submitted;
        };
        const target = &chain.images[index];
        const damage = try self.updateDamage(bg, rows, atlas_recycle, replay);
        if (target.view == .null) try target.prepare(device, Device.formats[chain.format_index], chain.extent);
        // An already-current image can go directly from acquire to WSI,
        // even if offscreen glyphs still need a transfer on the graphics
        // queue. Its sampling barrier orders only future draws, not present.
        const repair = target.repair.len != 0;
        if (repair or uploads.len != 0) {
            errdefer frame.stage.resolve(&gpu.atlas, false);
            try self.record(frame, target, bg, rows, uploads);
            if (repair) {
                try frame.submit(device, frame.available, target.finished);
                pending_signal = target.finished;
                frame.table_owner = self;
                chain.last_submit = device.submitted;
            } else try frame.submit(device, .null, .null);
            // A standalone transfer only pins device-wide resources. The
            // direct present below retires through its own WSI fence.
            frame.stage.resolve(&gpu.atlas, true);
            if (uploads.len != 0) frame.stage.last_upload = device.submitted;
        }
        // Drop any opaque hint with the first translucent buffer, not with
        // a separate wl_surface commit. WSI owns buffer attachment and commit.
        if (self.last_opacity == 1 and chain.translucent) c.wl_surface_set_opaque_region(self.native, null);
        try chain.present(device, index, &damage, if (repair) null else &frame.available);
        // The resize frame may be the last one before the window goes idle.
        // If the old chain's final timeline poll observed more completions,
        // reclaim displaced atlas images as well as row reads. Neither must
        // wait for the present fence or for another window to draw.
        if (self.retired.handle != .null) {
            const completed = device.completed;
            try self.retired.collect(device);
            if (device.completed != completed) {
                gpu.collectUploads(uploads.len != 0);
                self.geometry.collectIdle(device);
                try gpu.collectRetired();
            }
        }
    }

    fn updateDamage(self: *Window, bg: u32, rows: []const Row, atlas_recycle: u64, replay: bool) !Damage {
        const device = &self.gpu.device;
        const chain = &self.chain;
        // Fresh allocations cannot alter previously sampled texels. Recycling
        // by any window can, even if this draw has no uploads of its own.
        const damage = if (replay) blk: {
            // The replacement has the same extent and no image history.
            // Reap completed reads without indexing the same rows twice.
            self.geometry.collectIdle(device);
            var full: Damage = .{};
            full.add(.full(chain.extent));
            break :blk full;
        } else try self.geometry.update(device, rows, bg, chain.extent, if (chain.last_submit == 0 or self.last_opacity != self.background_opacity)
            .full
        else if (atlas_recycle != self.last_recycle)
            .atlas_changed
        else
            .incremental);
        if (damage.len != 0) for (chain.images) |*item| {
            if (item.view != .null) item.repair.include(&damage);
        };
        return damage;
    }

    fn record(self: *Window, frame: *Frame, target: *Swapchain.Image, bg: u32, rows: []const Row, uploads: []const Upload) !void {
        const gpu = self.gpu;
        const device = &gpu.device;
        const dev = device.dev;
        const chain = &self.chain;
        var batches: [Damage.limit]Geometry.Batch = undefined;
        // Even an upload-only submission reuses this slot. Let the empty
        // batch shed a previous large scene's scratch before reserving staging.
        const segments = try self.geometry.batch(device, rows, &target.repair, &frame.table, &batches);
        // Direct presentations and failed acquires need no pool reset. The
        // most recent submission using this frame has already retired.
        if (frame.recorded) try dev.resetCommandPool(frame.pool, .{});
        const cmd = frame.cmd;
        try dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true } });
        frame.recorded = true;
        var ready: image.Barriers = .{};
        const other = &gpu.frames[@intFromBool(frame == &gpu.frames[0])];
        try gpu.atlas.uploadRegions(device, cmd, &frame.stage, &other.stage, uploads, segments != 0, &ready);
        if (target.repair.len != 0) {
            // First use always has full damage. A later full clear can also
            // discard the old contents, but a partial repair must preserve them.
            const discard = target.repair.len == 1 and std.meta.eql(target.repair.bands[0], Damage.Band.full(chain.extent));
            ready.add(target.handle, .{}, if (discard) .acquired_new else .acquired, .attachment);
        }
        // Synchronization2 keeps the acquire wait at color output independent
        // of the atlas copy-to-fragment dependencies. Upload-only frames
        // still need those read transitions before the next draw.
        ready.record(dev, cmd);
        if (target.repair.len != 0) {
            if (segments != 0) {
                const pipeline = try gpu.pipeline.get(dev, chain.format_index);
                gpu.pipeline.bind(dev, cmd, pipeline, gpu.atlas.views(), frame.table.address, chain.extent);
            }
            const clear = clearColor(bg, self.background_opacity);
            const bands = target.repair.items();
            var area = bands[0];
            for (bands[1..]) |band| area = area.cover(band);
            dev.cmdBeginRendering(cmd, &.{
                .render_area = area.rect(),
                .layer_count = 1,
                .view_mask = 0,
                .color_attachment_count = 1,
                .p_color_attachments = &.{.{
                    .image_view = target.view,
                    .image_layout = .color_attachment_optimal,
                    .resolve_mode = .{},
                    .resolve_image_layout = .undefined,
                    .load_op = if (bands.len == 1) .clear else .load,
                    .store_op = .store,
                    .clear_value = clear,
                }},
            });
            if (bands.len > 1) {
                // Preserve the gaps. Attachment clears obey rasterization order
                // with the draws, even when adjacent bands share a tile.
                var rects: [Damage.limit]vk.ClearRect = undefined;
                for (bands, 0..) |band, i| rects[i] = .{ .rect = band.rect(), .base_array_layer = 0, .layer_count = 1 };
                dev.cmdClearAttachments(cmd, &.{.{ .aspect_mask = .{ .color = true }, .color_attachment = 0, .clear_value = clear }}, rects[0..bands.len]);
            }
            for (bands, 0..) |band, i| {
                const batch = batches[i];
                if (batch.count == 0) continue;
                dev.cmdSetScissor(cmd, 0, &.{band.rect()});
                dev.cmdDraw(cmd, 4, batch.count, batch.first_vertex, batch.first_instance);
            }
            dev.cmdEndRendering(cmd);
            image.transition(dev, cmd, target.handle, .{}, .attachment, .present);
        }
        try dev.endCommandBuffer(cmd);
    }
};

// The pipeline composites premultiplied quads over this clear. Only the
// canvas changes opacity; a solid foreground or cell fill still replaces it.
fn clearColor(rgba: u32, opacity: f32) vk.ClearValue {
    var channels: [4]f32 = undefined;
    inline for (0..3) |i| channels[i] = @as(f32, @floatFromInt((rgba >> (8 * i)) & 255)) / 255.0 * opacity;
    channels[3] = opacity;
    return .{ .color = .{ .float_32 = channels } };
}

test "background clear premultiplies packed terminal colors without tinting transparent pixels" {
    const bg = 0xff5533ff;
    try std.testing.expectEqual([4]f32{ 1, 0.2, 1.0 / 3.0, 1 }, clearColor(bg, 1).color.float_32);
    try std.testing.expectEqual([4]f32{ 0.5, 0.1, 1.0 / 6.0, 0.5 }, clearColor(bg, 0.5).color.float_32);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, clearColor(bg, 0).color.float_32);
}

test "opacity alone repaints every retained image without replacing a translucent swapchain" {
    var gpu: Gpu = undefined;
    gpu.device.completed = 5;
    var images = [_]Swapchain.Image{
        .{ .handle = .null, .view = @fromBackingInt(1) },
        .{ .handle = .null, .view = @fromBackingInt(2) },
    };
    const extent: vk.Extent2D = .{ .width = 200, .height = 100 };
    var window: Window = .{
        .gpu = &gpu,
        .native = undefined,
        .surface = .null,
        .chain = .{ .extent = extent, .images = &images, .last_submit = 5, .translucent = true },
        .background_opacity = 0.5,
        .last_opacity = 0.5,
    };
    const bg = 0xff123456;
    _ = try window.geometry.update(&gpu.device, &.{}, bg, extent, .full);
    try std.testing.expectEqual(0, (try window.updateDamage(bg, &.{}, 0, false)).len);
    images[1].repair.add(.{ .top = 1, .bottom = 5, .left = 4, .right = 6 });
    window.background_opacity = 0;
    try window.prepare(extent.width, extent.height);
    const damage = try window.updateDamage(bg, &.{}, 0, false);
    const full = [_]Damage.Band{.full(extent)};
    try std.testing.expectEqualSlices(Damage.Band, &full, damage.items());
    for (&images) |*item| try std.testing.expectEqualSlices(Damage.Band, &full, item.repair.items());
    window.background_opacity = 1;
    try std.testing.expect(window.compositionChanged());
    window.chain.translucent = false;
    window.background_opacity = 0.5;
    try std.testing.expect(window.compositionChanged());
}

test "an unrenderable resize leaves the last presentable generation intact" {
    var gpu: Gpu = undefined;
    gpu.device.properties.limits.max_framebuffer_width = 8192;
    gpu.device.properties.limits.max_framebuffer_height = 4096;
    var window: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    const current: vk.Extent2D = .{ .width = 8192, .height = 4096 };
    window.chain.extent = current;
    window.chain.last_submit = 5;
    try window.prepare(8192, 4096);
    try std.testing.expectError(error.InvalidSurfaceExtent, window.prepare(0, 4096));
    try std.testing.expectError(error.InvalidSurfaceExtent, window.prepare(8192, 0));
    try std.testing.expectError(error.InvalidSurfaceExtent, window.prepare(8193, 4096));
    try std.testing.expectError(error.InvalidSurfaceExtent, window.prepare(8192, 4097));
    try std.testing.expectEqual(current, window.chain.extent);
    try std.testing.expectEqual(5, window.chain.last_submit);
}

test "paced draws reuse mapped scratch but a burst never overwrites the last submission" {
    var gpu: Gpu = undefined;
    gpu.retiring = .{};
    const bytes = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    const first = &gpu.frames[0];
    const other = &gpu.frames[1];
    first.serial = 1;
    first.recorded = true;
    first.stage = .{};
    first.table = .{ .bytes = bytes };
    other.serial = 0;
    other.recorded = false;
    gpu.device.submitted = 1;
    gpu.device.completed = 0;
    try std.testing.expect(gpu.nextFrame() == other);
    gpu.device.completed = 1;
    const warm = try gpu.recycle(false);
    try std.testing.expectEqual(bytes.ptr, warm.table.bytes.ptr);
    other.serial = 2;
    other.recorded = true;
    other.stage = .{};
    other.table = .{};
    gpu.device.submitted = 2;
    try std.testing.expect(gpu.nextFrame() == first);
    gpu.device.completed = 2;
    try std.testing.expect(try gpu.recycle(false) == other);
    try std.testing.expectEqual(bytes.len, first.table.bytes.len);
    other.serial = 3;
    gpu.device.submitted = 3;
    gpu.device.completed = 3;
    _ = try gpu.recycle(false);
    try std.testing.expectEqual(0, first.table.bytes.len);
}

test "another window's frame releases only completed blocks of idle windows" {
    var gpu: Gpu = undefined;
    gpu.device.submitted = 4;
    gpu.device.completed = 4;
    gpu.retiring = .{};
    for (&gpu.frames) |*frame| {
        frame.serial = 0;
        frame.recorded = false;
    }
    var idle: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    // Noncontiguous blocks in two slabs retire together; bit zero remains
    // live in each slab even when the old read has completed.
    var slabs: [2]@TypeOf(idle.geometry.retired.?.*) = @splat(.{
        .next = null,
        .buffer = .{},
        .stride = 128,
        .free = 0b0100,
        .mask = 0b1111,
        .pending = 0b1010,
        .groups = &.{},
    });
    slabs[0].next_pending = &slabs[1];
    idle.geometry.retired = &slabs[0];
    idle.geometry.retire_after = 4;
    gpu.retiring.append(&idle.retirement);
    _ = try gpu.recycle(false);
    try std.testing.expectEqual(0b1110, slabs[0].free);
    try std.testing.expectEqual(0b1110, slabs[1].free);
    try std.testing.expect(!idle.pending());
    try std.testing.expect(gpu.retiring.first == null);
}

test "closing a large window sheds its last table without evicting another window's warm frame" {
    var gpu: Gpu = undefined;
    gpu.device.completed = 5;
    gpu.device.submitted = 5;
    gpu.retiring = .{};
    const size = 2 * 1024 * 1024;
    const bytes = try std.testing.allocator.alloc(u8, 2 * size);
    defer std.testing.allocator.free(bytes);
    for (&gpu.frames, 0..) |*frame, i| {
        frame.recorded = true;
        frame.serial = 4 + i;
        frame.stage = .{};
        frame.table = .{ .bytes = bytes[i * size ..][0..size] };
    }
    var window: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    var other: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    gpu.frames[0].table_owner = &other;
    gpu.frames[1].table_owner = &window;
    window.chain.last_submit = 5;
    window.retired.last_submit = 3;
    window.deinit();
    try std.testing.expectEqual(size, gpu.frames[0].table.bytes.len);
    try std.testing.expectEqual(0, gpu.frames[1].table.bytes.len);
}

test "closing after a two-frame burst sheds both oversized tables from one generation" {
    var gpu: Gpu = undefined;
    gpu.device.completed = 9;
    gpu.device.submitted = 9;
    gpu.retiring = .{};
    var window: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    window.chain.last_submit = 9;
    const size = 2 * 1024 * 1024;
    const bytes = try std.testing.allocator.alloc(u8, 2 * size);
    defer std.testing.allocator.free(bytes);
    for (&gpu.frames, 0..) |*frame, i| {
        frame.recorded = true;
        frame.serial = 8 + i;
        frame.stage = .{};
        frame.table = .{ .bytes = bytes[i * size ..][0..size] };
        frame.table_owner = &window;
    }
    window.deinit();
    for (&gpu.frames) |*frame| {
        try std.testing.expectEqual(0, frame.table.bytes.len);
        try std.testing.expect(frame.table_owner == null);
    }
}

test "closing a window retires peer reads and its table but not a newer standalone transfer" {
    var gpu: Gpu = undefined;
    gpu.device.completed = 4;
    gpu.device.submitted = 5;
    gpu.retiring = .{};
    var closing: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    closing.chain.last_submit = 4;
    var idle: Window = .{ .gpu = &gpu, .native = undefined, .surface = .null };
    var slab: @TypeOf(idle.geometry.retired.?.*) = .{
        .next = null,
        .buffer = .{},
        .stride = 128,
        .free = 0,
        .mask = 0b11,
        .pending = 0b01,
        .groups = &.{},
    };
    idle.geometry.retired = &slab;
    idle.geometry.retire_after = 4;
    gpu.retiring.append(&idle.retirement);

    const size = 2 * 1024 * 1024;
    const bytes = try std.testing.allocator.alloc(u8, 2 * size);
    defer std.testing.allocator.free(bytes);
    gpu.frames[0] = .{ .pool = .null, .cmd = undefined, .available = .null };
    const slot = &gpu.frames[1];
    slot.* = .{
        .pool = .null,
        .cmd = undefined,
        .available = .null,
        .recorded = true,
        .serial = 5,
        .stage = .{ .last_upload = 5, .buffer = .{ .bytes = bytes[size..] } },
        .table = .{ .bytes = bytes[0..size] },
        .table_owner = &closing,
    };
    closing.deinit();
    try std.testing.expectEqual(0b01, slab.free);
    try std.testing.expect(gpu.retiring.first == null);
    try std.testing.expectEqual(0, slot.table.bytes.len);
    try std.testing.expect(slot.table_owner == null);
    try std.testing.expectEqual(size, slot.stage.buffer.bytes.len);
    try std.testing.expectEqual(4, gpu.device.completed);
}

test "a pending upload can still borrow a burst mapping after its command slot ages out" {
    var gpu: Gpu = undefined;
    gpu.device.completed = 3;
    gpu.device.submitted = 3;
    gpu.retiring = .{};
    const bytes = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    for (&gpu.frames) |*frame| frame.* = .{ .pool = .null, .cmd = undefined, .available = .null, .recorded = true };
    const spare = &gpu.frames[0];
    spare.serial = 1;
    spare.stage = .{ .last_upload = 1, .buffer = .{ .bytes = bytes } };
    gpu.frames[1].serial = 3;
    try std.testing.expect(try gpu.recycle(true) == &gpu.frames[1]);
    try std.testing.expectEqual(bytes.len, spare.stage.buffer.bytes.len);
}

test "direct presentations release a completed oversized upload without rotating the frame" {
    var gpu: Gpu = undefined;
    gpu.device.completed = 3;
    gpu.device.submitted = 4;
    const bytes = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    gpu.frames[0].recorded = false;
    const last = &gpu.frames[1];
    last.recorded = true;
    last.serial = 4;
    last.stage = .{ .buffer = .{ .bytes = bytes } };
    gpu.collectUploads(false);
    try std.testing.expectEqual(bytes.len, last.stage.buffer.bytes.len);
    gpu.device.completed = 4;
    gpu.collectUploads(false);
    try std.testing.expectEqual(0, last.stage.buffer.bytes.len);
}

test {
    _ = Device;
    _ = Damage;
    _ = Geometry;
    _ = Atlas;
    _ = Swapchain;
    _ = @import("gpu/cache.zig");
}
