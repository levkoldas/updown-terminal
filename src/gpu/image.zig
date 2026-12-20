const vk = @import("vk");
const dispatch = @import("dispatch.zig");

pub const Layers = struct {
    first: u32 = 0,
    count: u32 = 1,

    fn range(self: Layers) vk.ImageSubresourceRange {
        return .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = self.first, .layer_count = self.count };
    }
};

pub fn view(dev: dispatch.Device, image: vk.Image, format: vk.Format, array_layers: ?u32) !vk.ImageView {
    return dev.createImageView(&.{
        .image = image,
        .view_type = if (array_layers != null) .@"2d_array" else .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = (Layers{ .count = array_layers orelse 1 }).range(),
    }, null);
}

const State = enum {
    fresh,
    copy_from,
    copy_to,
    sampled,
    acquired_new,
    acquired,
    attachment,
    present,

    fn scope(self: State) struct { layout: vk.ImageLayout, stage: vk.PipelineStageFlags2 = .{}, access: vk.AccessFlags2 = .{} } {
        return switch (self) {
            .fresh => .{ .layout = .undefined },
            .copy_from => .{ .layout = .transfer_src_optimal, .stage = .{ .copy = true }, .access = .{ .transfer_read = true } },
            .copy_to => .{ .layout = .transfer_dst_optimal, .stage = .{ .copy = true }, .access = .{ .transfer_write = true } },
            .sampled => .{ .layout = .shader_read_only_optimal, .stage = .{ .fragment_shader = true }, .access = .{ .shader_sampled_read = true } },
            // Both acquire paths chain to the binary semaphore wait, even when
            // discarding all prior content for a full repaint.
            .acquired_new => .{ .layout = .undefined, .stage = .{ .color_attachment_output = true } },
            .acquired => .{ .layout = .present_src_khr, .stage = .{ .color_attachment_output = true } },
            .attachment => .{ .layout = .color_attachment_optimal, .stage = .{ .color_attachment_output = true }, .access = .{ .color_attachment_read = true, .color_attachment_write = true } },
            .present => .{ .layout = .present_src_khr },
        };
    }
};

// At the copy boundary each atlas may have both a source and a destination.
// At the render boundary the two sampled views join the acquired attachment.
pub const Barriers = struct {
    items: [4]vk.ImageMemoryBarrier2 = undefined,
    count: u32 = 0,

    pub fn add(self: *Barriers, image: vk.Image, layers: Layers, old: State, new: State) void {
        self.items[self.count] = barrier(image, layers, old, new);
        self.count += 1;
    }

    pub fn record(self: *const Barriers, dev: dispatch.Device, cmd: vk.CommandBuffer) void {
        dev.cmdPipelineBarrier2(cmd, &.{ .image_memory_barrier_count = self.count, .p_image_memory_barriers = &self.items });
    }
};

pub fn transition(dev: dispatch.Device, cmd: vk.CommandBuffer, image: vk.Image, layers: Layers, old: State, new: State) void {
    dev.cmdPipelineBarrier2(cmd, &.{ .image_memory_barrier_count = 1, .p_image_memory_barriers = &.{barrier(image, layers, old, new)} });
}

pub fn barrier(image: vk.Image, layers: Layers, old: State, new: State) vk.ImageMemoryBarrier2 {
    const src = old.scope();
    const dst = new.scope();
    return .{
        .src_stage_mask = src.stage,
        .src_access_mask = src.access,
        .dst_stage_mask = dst.stage,
        .dst_access_mask = dst.access,
        .old_layout = src.layout,
        .new_layout = dst.layout,
        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .image = image,
        .subresource_range = layers.range(),
    };
}
