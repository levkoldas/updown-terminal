const std = @import("std");
const vk = @import("vk");
const dispatch = @import("dispatch.zig");
const Device = @import("Device.zig");
const cache = @import("cache.zig");
const Pipeline = @This();
const Push = extern struct { segments: vk.DeviceAddress, pixel_scale: [2]f32 };
const vertex align(4) = @embedFile("quad.vert.spv").*;
const fragment align(4) = @embedFile("quad.frag.spv").*;

layout: vk.PipelineLayout,
descriptors: vk.DescriptorSetLayout,
disk_cache: cache.State,
handles: [Device.formats.len]vk.Pipeline = @splat(.null),

pub fn init(device: *const Device) !Pipeline {
    const dev = device.dev;
    // texelFetch reads integer coordinates and never uses sampler state.
    const descriptors = try dev.createDescriptorSetLayout(&.{
        .flags = .{ .push_descriptor = true },
        .binding_count = 1,
        .p_bindings = &.{.{ .binding = 0, .descriptor_type = .sampled_image, .descriptor_count = 2, .stage_flags = .{ .fragment = true } }},
    }, null);
    errdefer dev.destroyDescriptorSetLayout(descriptors, null);
    const layout = try dev.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = @ptrCast(&descriptors),
        .push_constant_range_count = 1,
        .p_push_constant_ranges = &.{.{ .stage_flags = .{ .vertex = true }, .offset = 0, .size = @sizeOf(Push) }},
    }, null);
    errdefer dev.destroyPipelineLayout(layout, null);
    return .{ .layout = layout, .descriptors = descriptors, .disk_cache = try cache.create(device) };
}

pub fn deinit(self: *Pipeline, device: *const Device) void {
    const dev = device.dev;
    cache.persist(device, self.disk_cache) catch |err| std.log.warn("Vulkan cache save: {s}", .{@errorName(err)});
    for (self.handles) |pipeline| {
        if (pipeline != .null) dev.destroyPipeline(pipeline, null);
    }
    dev.destroyPipelineCache(self.disk_cache.handle, null);
    dev.destroyPipelineLayout(self.layout, null);
    dev.destroyDescriptorSetLayout(self.descriptors, null);
}

pub fn get(self: *Pipeline, dev: dispatch.Device, index: usize) !vk.Pipeline {
    if (self.handles[index] != .null) return self.handles[index];
    const vert: vk.ShaderModuleCreateInfo = .{ .code_size = vertex.len, .p_code = @ptrCast(&vertex) };
    const frag: vk.ShaderModuleCreateInfo = .{ .code_size = fragment.len, .p_code = @ptrCast(&fragment) };
    const rendering: vk.PipelineRenderingCreateInfo = .{
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachment_formats = @ptrCast(&Device.formats[index]),
        .depth_attachment_format = .undefined,
        .stencil_attachment_format = .undefined,
    };
    const info: vk.GraphicsPipelineCreateInfo = .{
        .p_next = &rendering,
        .stage_count = 2,
        .p_stages = &.{
            .{ .stage = .{ .vertex = true }, .p_next = &vert, .p_name = "main" },
            .{ .stage = .{ .fragment = true }, .p_next = &frag, .p_name = "main" },
        },
        .p_vertex_input_state = &.{},
        .p_input_assembly_state = &.{ .topology = .triangle_strip, .primitive_restart_enable = .false },
        .p_viewport_state = &.{ .viewport_count = 1, .scissor_count = 1 },
        .p_rasterization_state = &.{
            .depth_clamp_enable = .false,
            .rasterizer_discard_enable = .false,
            .polygon_mode = .fill,
            .front_face = .clockwise,
            .depth_bias_enable = .false,
            .depth_bias_constant_factor = 0,
            .depth_bias_clamp = 0,
            .depth_bias_slope_factor = 0,
            .line_width = 1,
        },
        .p_multisample_state = &.{
            .rasterization_samples = .{ .@"1" = true },
            .sample_shading_enable = .false,
            .min_sample_shading = 0,
            .alpha_to_coverage_enable = .false,
            .alpha_to_one_enable = .false,
        },
        .p_color_blend_state = &.{
            .logic_op_enable = .false,
            .logic_op = .copy,
            .attachment_count = 1,
            .p_attachments = &.{.{
                .blend_enable = .true,
                .src_color_blend_factor = .one,
                .dst_color_blend_factor = .one_minus_src_alpha,
                .color_blend_op = .add,
                .src_alpha_blend_factor = .one,
                .dst_alpha_blend_factor = .one_minus_src_alpha,
                .alpha_blend_op = .add,
                .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
            }},
            .blend_constants = @splat(0),
        },
        .p_dynamic_state = &.{ .dynamic_state_count = 2, .p_dynamic_states = &.{ .viewport, .scissor } },
        .layout = self.layout,
        .subpass = 0,
        .base_pipeline_index = -1,
    };
    const status = try dev.createGraphicsPipelines(self.disk_cache.handle, &.{info}, null, self.handles[index..][0..1]);
    if (status != .success) return error.PipelineNotCompiled;
    return self.handles[index];
}

pub fn bind(self: *const Pipeline, dev: dispatch.Device, cmd: vk.CommandBuffer, handle: vk.Pipeline, views: [2]vk.ImageView, segments: vk.DeviceAddress, extent: vk.Extent2D) void {
    dev.cmdBindPipeline(cmd, .graphics, handle);
    var images: [views.len]vk.DescriptorImageInfo = undefined;
    for (&images, views) |*image, view| image.* = .{ .sampler = .null, .image_view = view, .image_layout = .shader_read_only_optimal };
    dev.cmdPushDescriptorSet(cmd, .graphics, self.layout, 0, &.{.{
        .dst_set = .null,
        .dst_binding = 0,
        .dst_array_element = 0,
        .descriptor_count = images.len,
        .descriptor_type = .sampled_image,
        .p_image_info = &images,
    }});
    const w: f32 = @floatFromInt(extent.width);
    const h: f32 = @floatFromInt(extent.height);
    const params: Push = .{ .segments = segments, .pixel_scale = .{ 2.0 / w, 2.0 / h } };
    dev.cmdPushConstants(cmd, self.layout, .{ .vertex = true }, 0, @sizeOf(Push), &params);
    dev.cmdSetViewport(cmd, 0, &.{.{ .x = 0, .y = 0, .width = w, .height = h, .min_depth = 0, .max_depth = 1 }});
}
