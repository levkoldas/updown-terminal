//! Device-wide texture arrays. Growth copies the existing layers on the GPU;
//! old images are owned by the submitting frame until its timeline value passes.
const std = @import("std");
const vk = @import("vk");
const Device = @import("Device.zig");
const image = @import("image.zig");
const Atlas = @This();

pub const Upload = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    color: bool,
    layer: u16 = 0,
    pixels: []const u8,
};

// The CPU packs shelves from the top left. Grow each image axis separately
// from one 256² page; texelFetch addresses stay fixed when an axis grows.
const Size = struct {
    width: u32 = 0,
    height: u32 = 0,
    layers: u32 = 0,

    fn include(self: *Size, upload: Upload) void {
        self.width = @max(self.width, upload.x + upload.w);
        self.height = @max(self.height, upload.y + upload.h);
        self.layers = @max(self.layers, upload.layer + 1);
    }

    fn cover(self: Size, other: Size) Size {
        return .{ .width = @max(self.width, other.width), .height = @max(self.height, other.height), .layers = @max(self.layers, other.layers) };
    }

    fn growth(self: Size, needed: Size) ?Size {
        if (self.width >= needed.width and self.height >= needed.height and self.layers >= needed.layers) return null;
        return .{
            .width = std.math.ceilPowerOfTwoAssert(u32, @max(256, self.width, needed.width)),
            .height = std.math.ceilPowerOfTwoAssert(u32, @max(256, self.height, needed.height)),
            .layers = @max(self.layers, needed.layers),
        };
    }

    fn extent(self: Size) vk.Extent3D {
        return .{ .width = self.width, .height = self.height, .depth = 1 };
    }
};

// Scope the staging pass to this format's span. During growth the old
// atlas is copied at the origin; only updates touching that box need a
// transfer-to-transfer dependency before overwriting the copied texels.
const Plan = struct {
    needed: Size = .{},
    first_layer: u32 = std.math.maxInt(u32),
    first: usize = std.math.maxInt(usize),
    end: usize = 0,
    overwrites_copy: bool = false,
    // Only set on replacement, including the initial allocation. An in-place
    // bounds update also records rollback state, but is never a copy source.
    replaced: ?*const Texture = null,

    fn include(self: *Plan, index: usize, upload: Upload, used: Size) void {
        self.needed.include(upload);
        self.first_layer = @min(self.first_layer, upload.layer);
        self.first = @min(self.first, index);
        self.end = index + 1;
        if (upload.layer < used.layers and upload.x < used.width and upload.y < used.height) self.overwrites_copy = true;
    }

    fn transitions(self: *const Plan, texture: *const Texture, before: *image.Barriers, ready: *image.Barriers) void {
        // Growth preserves old layers too. In place, transition just the span
        // touched by this batch and leave the other sampled layers alone.
        const written: image.Layers = if (self.replaced != null)
            .{ .count = texture.size.layers }
        else
            .{ .first = self.first_layer, .count = self.needed.layers - self.first_layer };
        before.add(texture.handle, written, if (self.replaced != null) .fresh else .sampled, .copy_to);
        ready.add(texture.handle, written, .copy_to, .sampled);
        if (self.replaced) |old| {
            if (old.used.layers != 0) before.add(old.handle, .{ .count = old.used.layers }, .sampled, .copy_from);
        }
    }
};

const Texture = struct {
    handle: vk.Image = .null,
    memory: vk.DeviceMemory = .null,
    view: vk.ImageView = .null,
    size: Size = .{},
    // Allocations round up independently. Preserve the high-water texel
    // extent, not unused power-of-two padding, when a later batch grows.
    used: Size = .{},

    fn create(device: *Device, color: bool, size: Size) !Texture {
        const dev = device.dev;
        const format: vk.Format = if (color) .r8g8b8a8_unorm else .r8_unorm;
        const handle = try dev.createImage(&.{
            .image_type = .@"2d",
            .format = format,
            .extent = size.extent(),
            .mip_levels = 1,
            .array_layers = size.layers,
            .samples = .{ .@"1" = true },
            .tiling = .optimal,
            .usage = .{ .sampled = true, .transfer_dst = true, .transfer_src = true },
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null);
        errdefer dev.destroyImage(handle, null);
        const memory = (try device.allocate(dev.getImageMemoryRequirements(handle), .atlas)).memory;
        errdefer device.free(memory);
        try dev.bindImageMemory(handle, memory, 0);
        return .{ .handle = handle, .memory = memory, .view = try image.view(dev, handle, format, size.layers), .size = size };
    }

    fn deinit(self: Texture, device: *Device) void {
        if (self.handle == .null) return;
        const dev = device.dev;
        dev.destroyImageView(self.view, null);
        dev.destroyImage(self.handle, null);
        device.free(self.memory);
    }

    fn prepare(self: *Texture, device: *Device, color: bool, plan: *Plan, previous: *?Texture) !void {
        const used = self.used.cover(plan.needed);
        if (self.size.growth(plan.needed)) |size| {
            const replacement = try create(device, color, size);
            previous.* = self.*;
            plan.replaced = &previous.*.?;
            self.* = replacement;
        } else if (!std.meta.eql(used, self.used)) {
            previous.* = self.*;
        } else return;
        self.used = used;
    }

    fn preserve(self: *const Texture, device: *const Device, cmd: vk.CommandBuffer, plan: *const Plan) void {
        const retired = plan.replaced orelse return;
        const preserved = retired.used.layers;
        if (preserved == 0) return;
        const dev = device.dev;
        const subresource: vk.ImageSubresourceLayers = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = preserved };
        const zero: vk.Offset3D = .{ .x = 0, .y = 0, .z = 0 };
        dev.cmdCopyImage(cmd, retired.handle, .transfer_src_optimal, self.handle, .transfer_dst_optimal, &.{.{
            .src_subresource = subresource,
            .dst_subresource = subresource,
            .src_offset = zero,
            .dst_offset = zero,
            .extent = retired.used.extent(),
        }});
        if (plan.overwrites_copy) {
            const end = @min(plan.needed.layers, preserved);
            image.transition(dev, cmd, self.handle, .{ .first = plan.first_layer, .count = end - plan.first_layer }, .copy_to, .copy_to);
        }
    }
};

pub const Staging = struct {
    retired: [2]?Texture = @splat(null),
    buffer: Device.Buffer = .{},
    last_upload: u64 = 0,

    fn reserve(self: *Staging, device: *Device, spare: *Staging, bytes: usize) !void {
        self.buffer.trim(device, bytes);
        // A draw without new glyphs doesn't read its slot's upload buffer.
        // Borrow that mapping even if the draw itself hasn't retired. Never
        // move the displaced atlas images: their lifetime follows the submit.
        if (self.buffer.bytes.len < bytes and spare.last_upload <= device.completed and spare.buffer.bytes.len >= bytes) {
            spare.buffer.trim(device, bytes);
            if (spare.buffer.bytes.len != 0) {
                std.mem.swap(Device.Buffer, &self.buffer, &spare.buffer);
                std.mem.swap(u64, &self.last_upload, &spare.last_upload);
            }
        } else if (device.completed -| spare.last_upload > 1) {
            // Two later submissions have completed and this batch can't
            // reuse the spare. Release it before growing the active mapping.
            spare.buffer.trim(device, 0);
        }
        try self.buffer.ensure(device, bytes, .staging);
    }

    // A recorded copy has not necessarily reached the queue. Until submit,
    // keep the pre-recording state, including first allocations and changes
    // to populated bounds. Only displaced images need timeline retirement.
    pub fn resolve(self: *Staging, atlas: *Atlas, submitted: bool) void {
        for (&self.retired, &atlas.textures) |*entry, *current| {
            if (entry.* == null) continue;
            const previous = &entry.*.?;
            if (!submitted) std.mem.swap(Texture, previous, current);
            if (previous.handle == .null or previous.handle == current.handle) entry.* = null;
        }
    }

    pub fn recycle(self: *Staging, device: *Device) void {
        for (&self.retired) |*entry| {
            const texture = entry.* orelse continue;
            texture.deinit(device);
            entry.* = null;
        }
    }

    pub fn deinit(self: *Staging, device: *Device) void {
        self.recycle(device);
        self.buffer.deinit(device);
    }
};

textures: [2]Texture = @splat(.{}),

pub fn deinit(self: *Atlas, device: *Device) void {
    for (self.textures) |texture| texture.deinit(device);
}

fn dimension(color: bool) u32 {
    return if (color) 1024 else 2048;
}

fn pixelSize(color: bool) usize {
    return if (color) 4 else 1;
}

// A shelf of equal-height masks or emoji is one rectangular transfer.
// Stream scanlines into the mapping in order, never reading it back or
// uploading the padding under shorter neighbours in the same shelf.
const Copies = struct {
    // Each format has independent shelves. Compact the sources for one
    // shelf once, not once per scanline through an interleaved upload list.
    // Even one-pixel masks fit a complete 256-pixel page in this scratch.
    strips: [256]struct { pixels: [*]const u8, stride: usize } = undefined,
    remaining: []const Upload = &.{},
    offset: usize = 0,
    // The CPU packer keeps multiple height classes open. A short lookahead
    // joins adjacent glyphs on one shelf across inserts into another. Bits
    // are relative to remaining, including across command chunk boundaries.
    packed_ahead: u32 = 0,

    fn packedAt(self: *const Copies, i: usize) bool {
        return i < @bitSizeOf(u32) and self.packed_ahead & (@as(u32, 1) << @intCast(i)) != 0;
    }

    fn advance(self: *Copies, count: usize, color: bool) void {
        var n = count;
        while (n < self.remaining.len and (self.remaining[n].color != color or self.packedAt(n))) n += 1;
        self.remaining = self.remaining[n..];
        self.packed_ahead = if (n >= @bitSizeOf(u32)) 0 else self.packed_ahead >> @intCast(n);
    }

    // Consecutive complete shelves are already contiguous in staging.
    // Extend the transfer vertically only when every row has the same
    // stride, with no shelf padding, layer transition or horizontal gap.
    fn chunk(self: *Copies, color: bool, buffer: []u8, regions: []vk.BufferImageCopy) []const vk.BufferImageCopy {
        var count: usize = 0;
        while (count < regions.len) {
            const region = self.next(color, buffer) orelse break;
            if (count != 0) {
                const last = &regions[count - 1];
                if (last.image_offset.x == region.image_offset.x and last.image_extent.width == region.image_extent.width and
                    last.image_offset.y + @as(i32, @intCast(last.image_extent.height)) == region.image_offset.y and
                    last.image_subresource.base_array_layer == region.image_subresource.base_array_layer)
                {
                    last.image_extent.height += region.image_extent.height;
                    continue;
                }
            }
            regions[count] = region;
            count += 1;
        }
        return regions[0..count];
    }

    fn next(self: *Copies, color: bool, buffer: []u8) ?vk.BufferImageCopy {
        if (self.remaining.len != 0 and self.remaining[0].color != color) self.advance(1, color);
        if (self.remaining.len == 0) return null;
        const first = &self.remaining[0];
        const bpp = pixelSize(color);
        var count: usize = 1;
        var width = first.w;
        var consumed: usize = 1;
        while (consumed < self.remaining.len and count < self.strips.len) : (consumed += 1) {
            const glyph = &self.remaining[consumed];
            if (glyph.color != color or self.packedAt(consumed)) continue;
            if (glyph.x != first.x + width or glyph.y != first.y or glyph.h != first.h or glyph.layer != first.layer) break;
            self.strips[count] = .{ .pixels = glyph.pixels.ptr, .stride = bpp * glyph.w };
            width += glyph.w;
            count += 1;
        }
        self.advance(consumed, color);
        // Other pages can have the very same shelf y in this layer.
        // Only a different-height glyph at the next texel actually blocks
        // extension; a nonadjacent one can interrupt the strip too.
        if (self.remaining.len > 1 and first.x + width < dimension(color) and
            (self.remaining[0].x != first.x + width or self.remaining[0].y != first.y or self.remaining[0].layer != first.layer))
        {
            const lookahead = self.remaining[1..@min(self.remaining.len, @bitSizeOf(u32))];
            for (lookahead, 1..) |*glyph, i| {
                if (count == self.strips.len) break;
                if (glyph.x != first.x + width or glyph.y != first.y or glyph.layer != first.layer or glyph.color != color or self.packedAt(i)) continue;
                if (glyph.h != first.h) break;
                self.packed_ahead |= @as(u32, 1) << @intCast(i);
                self.strips[count] = .{ .pixels = glyph.pixels.ptr, .stride = bpp * glyph.w };
                width += glyph.w;
                count += 1;
            }
        }
        const start = self.offset;
        if (count == 1) {
            @memcpy(buffer[start..][0..first.pixels.len], first.pixels);
            self.offset += first.pixels.len;
        } else {
            self.strips[0] = .{ .pixels = first.pixels.ptr, .stride = bpp * first.w };
            for (0..first.h) |y| for (self.strips[0..count]) |strip| {
                @memcpy(buffer[self.offset..][0..strip.stride], strip.pixels[y * strip.stride ..][0..strip.stride]);
                self.offset += strip.stride;
            };
        }
        return .{
            .buffer_offset = start,
            .buffer_row_length = 0,
            .buffer_image_height = 0,
            .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = first.layer, .layer_count = 1 },
            .image_offset = .{ .x = first.x, .y = first.y, .z = 0 },
            .image_extent = .{ .width = width, .height = first.h, .depth = 1 },
        };
    }
};

fn validate(upload: Upload) !void {
    const size = dimension(upload.color);
    const max_layers: u16 = if (upload.color) 8 else 4;
    const bpp = pixelSize(upload.color);
    if (upload.layer >= max_layers or upload.w == 0 or upload.h == 0 or
        @as(u32, upload.x) + upload.w > size or @as(u32, upload.y) + upload.h > size or
        upload.pixels.len != bpp * upload.w * upload.h) return error.InvalidAtlasRegion;
}

/// Both elements of the sampled image array must name a valid view. Before
/// the first color glyph, bind the mono view twice rather than allocate RGBA.
pub fn views(self: *const Atlas) [2]vk.ImageView {
    const mono = self.textures[0].view;
    const color = self.textures[1].view;
    return .{ if (mono != .null) mono else color, if (color != .null) color else mono };
}

pub fn uploadRegions(self: *Atlas, device: *Device, cmd: vk.CommandBuffer, stage: *Staging, spare: *Staging, uploads: []const Upload, drawing: bool, ready: *image.Barriers) !void {
    if (uploads.len == 0) {
        if (!drawing or self.textures[0].handle != .null or self.textures[1].handle != .null) return;
        // A solid-only first draw needs a valid descriptor but has no
        // texels to transfer or preserve on the first real atlas growth.
        const mono = &self.textures[0];
        stage.retired[0] = mono.*;
        mono.* = try Texture.create(device, false, .{ .width = 1, .height = 1, .layers = 1 });
        ready.add(mono.handle, .{}, .fresh, .sampled);
        return;
    }
    var plans: [2]Plan = @splat(.{});
    var bytes: usize = 0;
    for (uploads, 0..) |upload, index| {
        try validate(upload);
        const i = @intFromBool(upload.color);
        plans[i].include(index, upload, self.textures[i].used);
        bytes += upload.pixels.len;
    }
    try stage.reserve(device, spare, bytes);
    // All sources and destinations are independent until the first copy.
    // Delay both read transitions until after the last transfer below.
    var before: image.Barriers = .{};
    for (&plans, &self.textures, &stage.retired, 0..) |*plan, *texture, *previous, i| {
        if (plan.end == 0) continue;
        try texture.prepare(device, i == 1, plan, previous);
        plan.transitions(texture, &before, ready);
    }
    before.record(device.dev, cmd);
    // Command recording consumes region descriptors immediately. Bound the
    // scratch independently of glyph count, including on a cold CJK screen.
    var regions: [256]vk.BufferImageCopy = undefined;
    var copies: Copies = .{};
    // The graphics queue only requires texel-block alignment. Pack RGBA
    // first so even a run of odd-sized R8 masks needs no padding.
    for ([_]usize{ 1, 0 }) |i| {
        const plan = &plans[i];
        if (plan.end == 0) continue;
        const texture = &self.textures[i];
        texture.preserve(device, cmd, plan);
        copies.remaining = uploads[plan.first..plan.end];
        while (copies.remaining.len != 0) {
            const chunk = copies.chunk(i == 1, stage.buffer.bytes, &regions);
            device.dev.cmdCopyBufferToImage(cmd, stage.buffer.handle, texture.handle, .transfer_dst_optimal, chunk);
        }
    }
}

test "mixed atlas updates preserve old layers without copying an in-place bounds extension" {
    var device: Device = undefined;
    var before: image.Barriers = .{};
    var ready: image.Barriers = .{};
    var mono = Texture{ .handle = @fromBackingInt(1), .size = .{ .width = 512, .height = 256, .layers = 4 }, .used = .{ .width = 250, .height = 50, .layers = 4 } };
    var update = Plan{ .first_layer = 2, .needed = .{ .width = 290, .height = 20, .layers = 3 } };
    var rollback: ?Texture = null;
    try mono.prepare(&device, false, &update, &rollback);
    update.transitions(&mono, &before, &ready);
    try std.testing.expectEqual(250, rollback.?.used.width);
    try std.testing.expectEqual(290, mono.used.width);
    try std.testing.expectEqual(vk.ImageLayout.shader_read_only_optimal, before.items[0].old_layout);
    try std.testing.expectEqual(2, before.items[0].subresource_range.base_array_layer);
    try std.testing.expectEqual(1, before.items[0].subresource_range.layer_count);
    try std.testing.expectEqual(before.items[0].subresource_range, ready.items[0].subresource_range);

    const old = Texture{ .handle = @fromBackingInt(2), .used = .{ .width = 512, .height = 256, .layers = 2 } };
    const color = Texture{ .handle = @fromBackingInt(3), .size = .{ .width = 512, .height = 256, .layers = 3 } };
    const growth = Plan{ .first_layer = 2, .needed = .{ .width = 8, .height = 8, .layers = 3 }, .replaced = &old };
    growth.transitions(&color, &before, &ready);
    try std.testing.expectEqual(3, before.count);
    try std.testing.expectEqual(vk.ImageLayout.undefined, before.items[1].old_layout);
    try std.testing.expectEqual(old.handle, before.items[2].image);
    try std.testing.expect(before.items[2].dst_access_mask.transfer_read);
    try std.testing.expectEqual(2, before.items[2].subresource_range.layer_count);
    try std.testing.expectEqual(2, ready.count);
    try std.testing.expectEqual(color.handle, ready.items[1].image);
    try std.testing.expectEqual(0, ready.items[1].subresource_range.base_array_layer);
    try std.testing.expectEqual(3, ready.items[1].subresource_range.layer_count);
    try std.testing.expect(ready.items[1].dst_access_mask.shader_sampled_read);
}

test "atlas scratch stays pinned through its transfer but not a subsequent draw-only frame" {
    var device: Device = undefined;
    device.completed = 4;
    device.submitted = 5;
    device.max_buffer_size = 0; // No new allocation can satisfy the request.
    var small: [8]u8 = undefined;
    var large: [32]u8 = undefined;
    var next: Staging = .{ .buffer = .{ .bytes = &small } };
    var other: Staging = .{ .buffer = .{ .bytes = &large }, .last_upload = 5 };
    try std.testing.expectError(error.BufferTooLarge, next.reserve(&device, &other, 16));
    try std.testing.expectEqual(@as([*]u8, &large), other.buffer.bytes.ptr);
    device.completed = 5;
    device.submitted = 6;
    try next.reserve(&device, &other, 16);
    try std.testing.expectEqual(@as([*]u8, &large), next.buffer.bytes.ptr);
    try std.testing.expectEqual(@as([*]u8, &small), other.buffer.bytes.ptr);
}

test "a large idle upload buffer is reused on demand or shed when a small mapping suffices" {
    var device: Device = undefined;
    device.completed = 3;
    device.max_buffer_size = 0;
    const bytes = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var small: [16]u8 = undefined;
    var current: Staging = .{ .buffer = .{ .bytes = &small }, .last_upload = 3 };
    var spare: Staging = .{ .buffer = .{ .bytes = bytes }, .last_upload = 1 };
    try current.reserve(&device, &spare, bytes.len);
    try std.testing.expectEqual(bytes.ptr, current.buffer.bytes.ptr);
    current.last_upload = 4;
    device.completed = 6;
    try spare.reserve(&device, &current, small.len);
    try std.testing.expectEqual(0, current.buffer.bytes.len);
    try std.testing.expectEqual(@as([*]u8, &small), spare.buffer.bytes.ptr);
}

test "a failed upload restores shared views and populated bounds without retiring live images" {
    const old = Texture{ .handle = @fromBackingInt(1), .view = @fromBackingInt(10), .used = .{ .width = 17, .height = 23, .layers = 1 } };
    const grown = Texture{ .handle = @fromBackingInt(2), .view = @fromBackingInt(20), .used = .{ .width = 307, .height = 23, .layers = 1 } };
    var atlas = Atlas{ .textures = .{ grown, old } };
    atlas.textures[1].handle = @fromBackingInt(3);
    atlas.textures[1].view = @fromBackingInt(30);
    const original = atlas.textures[1];
    var stage: Staging = .{ .retired = .{ old, original } };
    atlas.textures[1].used.width = 30;
    stage.resolve(&atlas, true);
    try std.testing.expectEqual(grown.view, atlas.views()[0]);
    try std.testing.expectEqual(30, atlas.textures[1].used.width);
    try std.testing.expectEqual(old.handle, stage.retired[0].?.handle);
    try std.testing.expect(stage.retired[1] == null);

    stage = .{ .retired = .{ old, original } };
    stage.resolve(&atlas, false);
    try std.testing.expectEqual(old.view, atlas.views()[0]);
    try std.testing.expectEqual(17, atlas.textures[1].used.width);
    try std.testing.expectEqual(grown.handle, stage.retired[0].?.handle);
    try std.testing.expect(stage.retired[1] == null);

    // With no preexisting texture, rollback must leave no usable view.
    atlas = .{ .textures = .{ grown, .{} } };
    stage = .{ .retired = .{ Texture{}, null } };
    stage.resolve(&atlas, false);
    try std.testing.expectEqual(vk.ImageView.null, atlas.views()[0]);
    try std.testing.expectEqual(grown.handle, stage.retired[0].?.handle);
}

test "adjacent glyphs transfer as scanlines without crossing atlas gaps, layers or formats" {
    const uploads = [_]Upload{
        .{ .x = 10, .y = 7, .w = 2, .h = 2, .color = false, .pixels = &.{ 1, 2, 4, 5 } },
        .{ .x = 12, .y = 7, .w = 1, .h = 2, .color = false, .pixels = &.{ 3, 6 } },
        .{ .x = 13, .y = 7, .w = 1, .h = 2, .color = true, .pixels = &.{ 10, 11, 12, 13, 18, 19, 20, 21 } },
        .{ .x = 14, .y = 7, .w = 1, .h = 2, .color = true, .pixels = &.{ 14, 15, 16, 17, 22, 23, 24, 25 } },
        .{ .x = 15, .y = 7, .w = 1, .h = 1, .color = false, .pixels = &.{7} },
        .{ .x = 16, .y = 7, .w = 1, .h = 2, .color = false, .pixels = &.{ 8, 9 } },
        .{ .x = 17, .y = 7, .w = 1, .h = 2, .layer = 1, .color = false, .pixels = &.{ 26, 27 } },
        .{ .x = 19, .y = 7, .w = 1, .h = 2, .layer = 1, .color = false, .pixels = &.{ 28, 29 } },
    };
    var pixels: [29]u8 = undefined;
    var copies: Copies = .{ .remaining = &uploads };
    const emoji = copies.next(true, &pixels).?;
    try std.testing.expectEqual(2, emoji.image_extent.width);
    try std.testing.expect(copies.next(true, &pixels) == null);
    copies.remaining = &uploads;
    const masks = copies.next(false, &pixels).?;
    try std.testing.expectEqual(16, masks.buffer_offset);
    try std.testing.expectEqual(3, masks.image_extent.width);
    try std.testing.expectEqual(1, copies.next(false, &pixels).?.image_extent.height);
    try std.testing.expectEqual(2, copies.next(false, &pixels).?.image_extent.height);
    try std.testing.expectEqual(1, copies.next(false, &pixels).?.image_subresource.base_array_layer);
    try std.testing.expectEqual(19, copies.next(false, &pixels).?.image_offset.x);
    try std.testing.expect(copies.next(false, &pixels) == null);
    try std.testing.expectEqualSlices(u8, &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 1, 2, 3, 4, 5, 6, 7, 8, 9, 26, 27, 28, 29 }, &pixels);
}

test "interleaved masks and emoji pack independent shelves across a transfer boundary" {
    const uploads = [_]Upload{
        .{ .x = 0, .y = 1, .w = 1, .h = 2, .color = false, .pixels = &.{ 1, 4 } },
        .{ .x = 0, .y = 1, .w = 1, .h = 2, .color = true, .pixels = &.{ 10, 11, 12, 13, 18, 19, 20, 21 } },
        .{ .x = 1, .y = 1, .w = 2, .h = 2, .color = false, .pixels = &.{ 2, 3, 5, 6 } },
        .{ .x = 1, .y = 1, .w = 1, .h = 2, .color = true, .pixels = &.{ 14, 15, 16, 17, 22, 23, 24, 25 } },
        .{ .x = 4, .y = 1, .w = 1, .h = 2, .color = false, .pixels = &.{ 7, 8 } },
    };
    var pixels: [24]u8 = undefined;
    var region: [1]vk.BufferImageCopy = undefined;
    var copies: Copies = .{ .remaining = uploads[1..4] };
    try std.testing.expectEqual(2, copies.chunk(true, &pixels, &region)[0].image_extent.width);
    copies.remaining = &uploads;
    const masks = copies.chunk(false, &pixels, &region)[0];
    try std.testing.expectEqual(16, masks.buffer_offset);
    try std.testing.expectEqual(3, masks.image_extent.width);
    const last = copies.chunk(false, &pixels, &region)[0];
    try std.testing.expectEqual(22, last.buffer_offset);
    try std.testing.expectEqual(4, last.image_offset.x);
    try std.testing.expectEqualSlices(u8, &.{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 1, 2, 3, 4, 5, 6, 7, 8 }, &pixels);
}

test "alternating height classes pack each shelf exactly once across command boundaries" {
    var sources: [40][2]u8 = undefined;
    var uploads: [40]Upload = undefined;
    for (&sources, &uploads, 0..) |*src, *upload, i| {
        const h: u16 = @intCast(1 + i % 2);
        src.* = .{ @intCast(i), @intCast(100 + i) };
        upload.* = .{ .x = @intCast(i / 2), .y = @intCast(4 * (i % 2)), .w = 1, .h = h, .color = false, .pixels = src[0..h] };
    }
    var copies: Copies = .{ .remaining = &uploads };
    var pixels: [60]u8 = undefined;
    var region: [1]vk.BufferImageCopy = undefined;
    var written: [2]usize = @splat(0);
    var transfers: usize = 0;
    while (copies.remaining.len != 0) {
        const r = copies.chunk(false, &pixels, &region)[0];
        const shelf: usize = @intCast(@divExact(r.image_offset.y, 4));
        try std.testing.expectEqual(written[shelf], @as(usize, @intCast(r.image_offset.x)));
        try std.testing.expectEqual(shelf + 1, r.image_extent.height);
        for (0..r.image_extent.height) |y| for (0..r.image_extent.width) |x| {
            const src = sources[(written[shelf] + x) * 2 + shelf][y];
            try std.testing.expectEqual(src, pixels[r.buffer_offset + y * r.image_extent.width + x]);
        };
        written[shelf] += r.image_extent.width;
        transfers += 1;
    }
    try std.testing.expectEqual([2]usize{ 20, 20 }, written);
    try std.testing.expectEqual(pixels.len, copies.offset);
    try std.testing.expect(transfers <= 4);
}

test "same-row pages interleaved with color keep separate contiguous mask transfers" {
    const uploads = [_]Upload{
        .{ .x = 0, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 1, 4 } },
        .{ .x = 256, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 7, 9 } },
        .{ .x = 1, .y = 0, .w = 1, .h = 1, .color = true, .pixels = &.{ 11, 12, 13, 14 } },
        .{ .x = 1, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 2, 5 } },
        .{ .x = 257, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 8, 10 } },
        .{ .x = 2, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 3, 6 } },
    };
    var copies: Copies = .{ .remaining = &uploads };
    var pixels: [14]u8 = undefined;
    var region: [1]vk.BufferImageCopy = undefined;
    _ = copies.chunk(true, &pixels, &region);
    copies.remaining = &uploads;
    try std.testing.expectEqual(3, copies.chunk(false, &pixels, &region)[0].image_extent.width);
    const right = copies.chunk(false, &pixels, &region)[0];
    try std.testing.expectEqual(256, right.image_offset.x);
    try std.testing.expectEqual(2, right.image_extent.width);
    try std.testing.expectEqual(10, right.buffer_offset);
    try std.testing.expectEqualSlices(u8, &.{ 11, 12, 13, 14, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, &pixels);
}

test "alternating layers at the same shelf coordinates retain independent scanlines" {
    const uploads = [_]Upload{
        .{ .x = 0, .y = 4, .w = 1, .h = 2, .color = false, .layer = 1, .pixels = &.{ 1, 3 } },
        .{ .x = 0, .y = 4, .w = 1, .h = 2, .color = false, .layer = 0, .pixels = &.{ 5, 7 } },
        .{ .x = 1, .y = 4, .w = 1, .h = 2, .color = false, .layer = 1, .pixels = &.{ 2, 4 } },
        .{ .x = 1, .y = 4, .w = 1, .h = 2, .color = false, .layer = 0, .pixels = &.{ 6, 8 } },
    };
    var copies: Copies = .{ .remaining = &uploads };
    var pixels: [8]u8 = undefined;
    var region: [1]vk.BufferImageCopy = undefined;
    for ([_]u32{ 1, 0 }, 0..) |layer, i| {
        const r = copies.chunk(false, &pixels, &region)[0];
        try std.testing.expectEqual(layer, r.image_subresource.base_array_layer);
        try std.testing.expectEqual(i * 4, r.buffer_offset);
        try std.testing.expectEqual(2, r.image_extent.width);
    }
    try std.testing.expectEqual(0, copies.remaining.len);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, &pixels);
}

test "packed shelves share a transfer only across contiguous rows of one layer" {
    const uploads = [_]Upload{
        .{ .x = 0, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 1, 3 } },
        .{ .x = 1, .y = 0, .w = 1, .h = 2, .color = false, .pixels = &.{ 2, 4 } },
        .{ .x = 0, .y = 0, .w = 1, .h = 1, .color = true, .pixels = &.{ 10, 11, 12, 13 } },
        .{ .x = 0, .y = 2, .w = 2, .h = 1, .color = false, .pixels = &.{ 5, 6 } },
        .{ .x = 0, .y = 4, .w = 2, .h = 1, .color = false, .pixels = &.{ 7, 8 } },
        .{ .x = 0, .y = 5, .w = 1, .h = 1, .color = false, .pixels = &.{9} },
        .{ .x = 0, .y = 6, .w = 1, .h = 1, .layer = 1, .color = false, .pixels = &.{14} },
    };
    var copies = Copies{ .remaining = &uploads };
    var pixels: [10]u8 = undefined;
    var regions: [2]vk.BufferImageCopy = undefined;
    const top = copies.chunk(false, &pixels, &regions);
    try std.testing.expectEqual(2, top.len);
    try std.testing.expectEqual(vk.Extent3D{ .width = 2, .height = 3, .depth = 1 }, top[0].image_extent);
    try std.testing.expectEqual(6, top[1].buffer_offset);
    try std.testing.expectEqual(4, top[1].image_offset.y);
    const rest = copies.chunk(false, &pixels, &regions);
    try std.testing.expectEqual(2, rest.len);
    try std.testing.expectEqual(8, rest[0].buffer_offset);
    try std.testing.expectEqual(9, rest[1].buffer_offset);
    try std.testing.expectEqual(1, rest[1].image_subresource.base_array_layer);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 14 }, &pixels);
}

test "atlas growth copies only populated bounds and orders existing-layer overwrites" {
    var used: Size = .{};
    var glyph = Upload{ .x = 1, .y = 2, .w = 3, .h = 1, .color = false, .pixels = &.{ 1, 2, 3 } };
    used.include(glyph);
    const allocation = (Size{}).growth(used).?;
    glyph.x = 250;
    glyph.y = 0;
    var filling: Plan = .{};
    filling.include(0, glyph, used);
    try std.testing.expect(allocation.growth(filling.needed) == null);
    used = used.cover(filling.needed);
    try std.testing.expectEqual(vk.Extent3D{ .width = 253, .height = 3, .depth = 1 }, used.extent());
    var growth: Plan = .{};
    glyph.x = 256;
    growth.include(2, glyph, used);
    glyph.x = 0;
    glyph.layer = 1;
    growth.include(3, glyph, used);
    try std.testing.expect(!growth.overwrites_copy);
    glyph.layer = 0;
    glyph.y = 2;
    growth.include(5, glyph, used);
    try std.testing.expect(growth.overwrites_copy);
    try std.testing.expectEqual(Size{ .width = 512, .height = 256, .layers = 2 }, allocation.growth(growth.needed).?);
    try std.testing.expectEqual(Size{ .width = 259, .height = 3, .layers = 2 }, used.cover(growth.needed));
}

test "atlas growth preserves axes and layers omitted by later upload batches" {
    var glyph: Upload = .{ .x = 254, .y = 18, .w = 2, .h = 1, .color = false, .pixels = &.{ 1, 2 } };
    var need: Size = .{};
    need.include(glyph);
    const first = (Size{}).growth(need).?;
    try std.testing.expectEqual(Size{ .width = 256, .height = 256, .layers = 1 }, first);
    try std.testing.expect(first.growth(need) == null);
    glyph.x += 1;
    need.include(glyph);
    const wider = first.growth(need).?;
    try std.testing.expectEqual(Size{ .width = 512, .height = 256, .layers = 1 }, wider);
    glyph.layer = 2;
    glyph.x = 0;
    need = .{};
    need.include(glyph);
    const taller = wider.growth(need).?;
    try std.testing.expectEqual(Size{ .width = 512, .height = 256, .layers = 3 }, taller);
    glyph.layer = 0;
    glyph.y = 2047;
    need = .{};
    need.include(glyph);
    const expanded = taller.growth(need).?;
    try std.testing.expectEqual(Size{ .width = 512, .height = 2048, .layers = 3 }, expanded);
    try std.testing.expect(expanded.growth(wider) == null);
}

test "edge of final color atlas layer requires complete texels" {
    var region = Upload{ .x = 1023, .y = 1023, .w = 1, .h = 1, .layer = 7, .color = true, .pixels = &.{ 1, 2, 3, 4 } };
    try validate(region);
    region.pixels = region.pixels[0..3];
    try std.testing.expectError(error.InvalidAtlasRegion, validate(region));
    region.pixels = &.{ 1, 2, 3, 4 };
    region.layer += 1;
    try std.testing.expectError(error.InvalidAtlasRegion, validate(region));
}
