//! The device and wrapper tables are pinned in the render thread's Gpu.
const std = @import("std");
const c = @import("c");
const vk = @import("vk");
const dispatch = @import("dispatch.zig");
const compositor = @import("compositor.zig");
const Device = @This();
const alloc = std.heap.c_allocator;
const ix = vk.instance_extensions;
const dx = vk.device_extensions;
const api_version = vk.API_VERSION_1_4.toU32();
const forever = std.math.maxInt(u64);
extern fn vkGetInstanceProcAddr(instance: ?vk.Instance, name: [*:0]const u8) vk.PfnVoidFunction;

instance_table: dispatch.Instance.Wrapper,
device_table: dispatch.Device.Wrapper,
instance: dispatch.Instance,
dev: dispatch.Device,
physical: vk.PhysicalDevice,
properties: vk.PhysicalDeviceProperties,
max_buffer_size: vk.DeviceSize,
memory: vk.PhysicalDeviceMemoryProperties,
allocations: u32,
display: *c.struct_wl_display,
family: u32,
queue: vk.Queue,
timeline: vk.Semaphore,
// A continuous resize typically uses just one image of each generation.
// Share one retired pair across windows, independent of surface lifetimes.
spare_present: ?struct { finished: vk.Semaphore, fence: vk.Fence },
submitted: u64,
completed: u64,
features: Features,

const Features = struct {
    incremental: bool,
    budget: bool,
};

const Candidate = struct {
    score: u8,
    drm: bool,
    physical: vk.PhysicalDevice,
    family: u32,
    features: Features,
};

const Extensions = struct {
    names: [8][*:0]const u8 = undefined,
    len: u32 = 0,

    fn add(self: *Extensions, extension: anytype) void {
        self.names[self.len] = extension.name;
        self.len += 1;
    }
};

const Supported = struct {
    khr_swapchain: bool = false,
    khr_swapchain_maintenance_1: bool = false,
    khr_incremental_present: bool = false,
    ext_memory_budget: bool = false,
    ext_physical_device_drm: bool = false,

    fn query(instance: dispatch.Instance, physical: vk.PhysicalDevice) !Supported {
        const list = try instance.enumerateDeviceExtensionPropertiesAlloc(physical, null, alloc);
        defer alloc.free(list);
        var found: Supported = .{};
        for (list) |*item| {
            const name = std.mem.sliceTo(&item.extension_name, 0);
            inline for (@typeInfo(Supported).@"struct".field_names) |field| {
                if (std.mem.eql(u8, name, @field(dx, field).name)) @field(found, field) = true;
            }
        }
        return found;
    }
};

pub fn init(self: *Device, display: *c.struct_wl_display, window: *c.struct_wl_surface) !void {
    self.display = display;
    const base = dispatch.Base.load(vkGetInstanceProcAddr);
    if (base.dispatch.vkEnumerateInstanceVersion == null or try base.enumerateInstanceVersion() < api_version) return error.Vulkan14Required;
    var extensions: Extensions = .{};
    extensions.add(ix.khr_surface);
    extensions.add(ix.khr_wayland_surface);
    extensions.add(ix.khr_get_surface_capabilities_2);
    extensions.add(ix.khr_surface_maintenance_1);
    const instance = try base.createInstance(&.{
        .p_application_info = &.{
            .p_application_name = "Updown",
            .application_version = 1,
            .engine_version = 1,
            .api_version = api_version,
        },
        .enabled_extension_count = extensions.len,
        .pp_enabled_extension_names = &extensions.names,
    }, null);
    self.instance_table = dispatch.Instance.Wrapper.load(instance, vkGetInstanceProcAddr);
    self.instance = dispatch.Instance.init(instance, &self.instance_table);
    errdefer self.instance.destroyInstance(null);
    const surface = try self.createSurface(window);
    defer self.instance.destroySurfaceKHR(surface, null);

    const devices = try self.instance.enumeratePhysicalDevicesAlloc(alloc);
    defer alloc.free(devices);
    // Two Wayland round trips are only useful if a lower-ranked viable
    // adapter can win by matching the compositor (not e.g. a CPU ICD).
    var preferred: ?compositor.Targets = null;
    defer if (preferred) |*targets| targets.deinit();
    var best: ?Candidate = null;
    const unmatched = std.math.maxInt(usize);
    var best_rank: usize = unmatched;
    for (devices) |physical| {
        const candidate = try self.inspect(physical, surface, if (best) |*pick| pick.score else null) orelse continue;
        if (best == null) {
            best = candidate;
            continue;
        }
        const faster = candidate.score > best.?.score;
        if (preferred == null and (if (faster) best.?.drm else candidate.drm)) {
            preferred = try compositor.preferred(display, window);
            if (best.?.drm) best_rank = preferred.?.rank(self.instance, best.?.physical);
        }
        const rank = if (candidate.drm and preferred != null) preferred.?.rank(self.instance, physical) else unmatched;
        if (rank < best_rank or (rank == best_rank and faster)) {
            best = candidate;
            best_rank = rank;
        }
    }
    const pick = best orelse return error.NoVulkan14WaylandDevice;
    self.physical = pick.physical;
    // Only the selected adapter is known to support the Vulkan 1.3
    // maintenance properties. Don't carry a properties block per candidate.
    var allocation: vk.PhysicalDeviceMaintenance3Properties = .{ .max_per_set_descriptors = undefined, .max_memory_allocation_size = undefined };
    var limits: vk.PhysicalDeviceMaintenance4Properties = .{ .p_next = &allocation, .max_buffer_size = undefined };
    var props: vk.PhysicalDeviceProperties2 = .{ .p_next = &limits, .properties = undefined };
    self.instance.getPhysicalDeviceProperties2(self.physical, &props);
    self.properties = props.properties;
    // Every mapped buffer uses one allocation. Do not round an otherwise
    // admissible scratch request beyond the independent allocation limit.
    self.max_buffer_size = @min(limits.max_buffer_size, allocation.max_memory_allocation_size);
    self.family = pick.family;
    self.features = pick.features;
    self.memory = self.instance.getPhysicalDeviceMemoryProperties(self.physical);
    self.allocations = 0;
    try self.open();
    errdefer self.dev.destroyDevice(null);
    self.timeline = try self.dev.createSemaphore(&.{
        .p_next = &vk.SemaphoreTypeCreateInfo{ .semaphore_type = .timeline, .initial_value = 0 },
    }, null);
    self.spare_present = null;
    self.completed = 0;
    self.submitted = 0;
    std.log.debug("Vulkan 1.4: {s}, {any}", .{ std.mem.sliceTo(&self.properties.device_name, 0), self.features });
}

pub fn deinit(self: *Device) void {
    std.debug.assert(self.allocations == 0);
    if (self.spare_present) |pair| {
        self.dev.destroyFence(pair.fence, null);
        self.dev.destroySemaphore(pair.finished, null);
    }
    self.dev.destroySemaphore(self.timeline, null);
    self.dev.destroyDevice(null);
    self.instance.destroyInstance(null);
}

pub fn createSurface(self: *const Device, surface: *c.struct_wl_surface) !vk.SurfaceKHR {
    return self.instance.createWaylandSurfaceKHR(&.{ .display = @ptrCast(self.display), .surface = @ptrCast(surface) }, null);
}

// Keep terminal colors in their native, display-encoded space during blending.
pub const formats = [_]vk.Format{ .b8g8r8a8_unorm, .r8g8b8a8_unorm };
pub fn formatIndex(self: *const Device, physical: vk.PhysicalDevice, surface: vk.SurfaceKHR) !?usize {
    var local: [16]vk.SurfaceFormatKHR = undefined;
    var count: u32 = local.len;
    const result = try self.instance.getPhysicalDeviceSurfaceFormatsKHR(physical, surface, &count, &local);
    // VK_INCOMPLETE still returns valid pairs. No unseen entry can outrank
    // the preferred pair, but an RGBA fallback alone isn't conclusive.
    const found = preferredFormat(local[0..count]);
    if (result != .incomplete or found == 0) return found;
    const supported = try self.instance.getPhysicalDeviceSurfaceFormatsAllocKHR(physical, surface, alloc);
    defer alloc.free(supported);
    return preferredFormat(supported);
}

fn preferredFormat(supported: []const vk.SurfaceFormatKHR) ?usize {
    for (formats, 0..) |format, i| {
        for (supported) |entry| {
            if (entry.color_space == .srgb_nonlinear_khr and entry.format == format) return i;
        }
    }
    return null;
}

test "a wide-gamut BGRA entry cannot displace an sRGB fallback before a later preferred pair" {
    const available = [_]vk.SurfaceFormatKHR{
        .{ .format = .b8g8r8a8_unorm, .color_space = .display_p3_nonlinear_ext },
        .{ .format = .r8g8b8a8_unorm, .color_space = .srgb_nonlinear_khr },
        .{ .format = .b8g8r8a8_unorm, .color_space = .srgb_nonlinear_khr },
    };
    try std.testing.expect(preferredFormat(available[0..1]) == null);
    try std.testing.expectEqual(1, preferredFormat(available[0..2]).?);
    try std.testing.expectEqual(0, preferredFormat(&available).?);
}

fn inspect(self: *const Device, physical: vk.PhysicalDevice, surface: vk.SurfaceKHR, best_score: ?u8) !?Candidate {
    const props = self.instance.getPhysicalDeviceProperties(physical);
    if (props.api_version < api_version) return null;
    const extensions = try Supported.query(self.instance, physical);
    if (!extensions.khr_swapchain or !extensions.khr_swapchain_maintenance_1) return null;
    const score: u8 = switch (props.device_type) {
        .integrated_gpu => 4,
        .discrete_gpu => 3,
        .virtual_gpu => 2,
        .cpu => 0,
        else => 1,
    };
    // Without a DRM node, a lower-ranked ICD cannot win on compositor
    // affinity. Avoid probing its Wayland surface, formats and features.
    if (best_score) |best| {
        if (!extensions.ext_physical_device_drm and score <= best) return null;
    }
    const families = try self.instance.getPhysicalDeviceQueueFamilyPropertiesAlloc(physical, alloc);
    defer alloc.free(families);
    const family: u32 = for (families, 0..) |entry, i| {
        if (!entry.queue_flags.graphics) continue;
        const index: u32 = @intCast(i);
        if (try self.instance.getPhysicalDeviceSurfaceSupportKHR(physical, index, surface) == .true) break index;
    } else return null;
    if (try self.formatIndex(physical, surface) == null) return null;
    const support = Features{
        .incremental = extensions.khr_incremental_present,
        .budget = extensions.ext_memory_budget,
    };
    var maintenance: vk.PhysicalDeviceSwapchainMaintenance1FeaturesKHR = .{};
    var v14: vk.PhysicalDeviceVulkan14Features = .{ .p_next = &maintenance };
    var v13: vk.PhysicalDeviceVulkan13Features = .{ .p_next = &v14 };
    var v12: vk.PhysicalDeviceVulkan12Features = .{ .p_next = &v13 };
    var features: vk.PhysicalDeviceFeatures2 = .{ .p_next = &v12, .features = undefined };
    self.instance.getPhysicalDeviceFeatures2(physical, &features);
    if (v12.buffer_device_address != .true or v12.timeline_semaphore != .true or
        v13.synchronization_2 != .true or v13.dynamic_rendering != .true or
        v14.push_descriptor != .true or v14.maintenance_5 != .true) return null;
    if (maintenance.swapchain_maintenance_1 != .true) return null;
    return .{ .score = score, .drm = extensions.ext_physical_device_drm, .physical = physical, .family = family, .features = support };
}

fn open(self: *Device) !void {
    var extensions: Extensions = .{};
    extensions.add(dx.khr_swapchain);
    if (self.features.incremental) extensions.add(dx.khr_incremental_present);
    if (self.features.budget) extensions.add(dx.ext_memory_budget);
    extensions.add(dx.khr_swapchain_maintenance_1);
    var maintenance: vk.PhysicalDeviceSwapchainMaintenance1FeaturesKHR = .{ .swapchain_maintenance_1 = .true };
    var v14: vk.PhysicalDeviceVulkan14Features = .{ .p_next = &maintenance, .push_descriptor = .true, .maintenance_5 = .true };
    var v13: vk.PhysicalDeviceVulkan13Features = .{ .p_next = &v14, .dynamic_rendering = .true, .synchronization_2 = .true };
    const v12: vk.PhysicalDeviceVulkan12Features = .{ .p_next = &v13, .buffer_device_address = .true, .timeline_semaphore = .true };
    const handle = try self.instance.createDevice(self.physical, &.{
        .p_next = &v12,
        .queue_create_info_count = 1,
        .p_queue_create_infos = &.{.{ .queue_family_index = self.family, .queue_count = 1, .p_queue_priorities = &.{1} }},
        .enabled_extension_count = extensions.len,
        .pp_enabled_extension_names = &extensions.names,
    }, null);
    self.device_table = dispatch.Device.Wrapper.load(handle, self.instance_table.dispatch.vkGetDeviceProcAddr.?);
    self.dev = dispatch.Device.init(handle, &self.device_table);
    self.queue = self.dev.getDeviceQueue(self.family, 0);
}

pub fn wait(self: *Device, value: u64) !void {
    if (value <= self.completed) return;
    const result = try self.dev.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = @ptrCast(&self.timeline),
        .p_values = @ptrCast(&value),
    }, forever);
    if (result != .success) return error.GpuTimeout;
    self.completed = value;
}

const Usage = enum {
    atlas,
    geometry,
    segments,
    staging,

    fn addressed(self: Usage) bool {
        return self == .geometry or self == .segments;
    }
};

/// Budget is a pressure signal, not a hard allocation limit. Keep geometry
/// host-readable for incremental repairs and reserve write-combined BAR
/// memory for the segment table rather than transient texture transfers.
pub fn allocate(self: *Device, req: vk.MemoryRequirements, usage: Usage) !struct { memory: vk.DeviceMemory, host_cached: bool } {
    // The device limit applies across windows, including old atlas images
    // and slabs still held by the queue. Exceeding it is invalid Vulkan,
    // not an allocation failure the driver is required to report.
    if (self.allocations >= self.properties.limits.max_memory_allocation_count) return error.TooManyMemoryAllocations;
    var budget: vk.PhysicalDeviceMemoryBudgetPropertiesEXT = .{ .heap_budget = undefined, .heap_usage = undefined };
    const compare_heaps = self.features.budget and hasHeapChoice(&self.memory, req, usage);
    if (compare_heaps) {
        var props: vk.PhysicalDeviceMemoryProperties2 = .{ .p_next = &budget, .memory_properties = undefined };
        self.instance.getPhysicalDeviceMemoryProperties2(self.physical, &props);
    }
    const flags = vk.MemoryAllocateFlagsInfo{ .flags = .{ .device_address = true }, .device_mask = 0 };
    var exhausted: u32 = 0;
    while (memoryType(&self.memory, req, usage, if (compare_heaps) &budget else null, exhausted)) |index| {
        const memory = self.dev.allocateMemory(&.{
            .p_next = if (usage.addressed()) &flags else null,
            .allocation_size = req.size,
            .memory_type_index = index,
        }, null) catch |err| switch (err) {
            // Budget snapshots race other allocations. If a BAR or VRAM heap
            // filled up, only consider compatible types on *other* heaps.
            error.OutOfDeviceMemory => {
                exhausted |= @as(u32, 1) << @intCast(self.memory.memory_types[index].heap_index);
                continue;
            },
            else => return err,
        };
        self.allocations += 1;
        return .{ .memory = memory, .host_cached = self.memory.memory_types[index].property_flags.host_cached };
    }
    return if (exhausted != 0) error.OutOfDeviceMemory else error.NoSuitableMemoryType;
}

pub fn free(self: *Device, memory: vk.DeviceMemory) void {
    self.dev.freeMemory(memory, null);
    self.allocations -= 1;
}

fn eligibleHeap(memory: *const vk.PhysicalDeviceMemoryProperties, size: vk.DeviceSize, usage: Usage, index: usize) ?u32 {
    const t = memory.memory_types[index];
    const flags = t.property_flags;
    if (flags.protected or flags.lazily_allocated or flags.device_coherent_amd) return null;
    if (usage != .atlas and (!flags.host_visible or !flags.host_coherent)) return null;
    const heap = memory.memory_heaps[t.heap_index];
    if (heap.flags.tile_memory_qcom or size > heap.size) return null;
    return t.heap_index;
}

// Budgets are per heap, not per type. In particular, all coherent mappings
// can share one system heap even when the adapter also exposes VRAM.
fn hasHeapChoice(memory: *const vk.PhysicalDeviceMemoryProperties, req: vk.MemoryRequirements, usage: Usage) bool {
    if (memory.memory_heap_count == 1 or @popCount(req.memory_type_bits) <= 1) return false;
    var types = req.memory_type_bits;
    var first: ?u32 = null;
    while (types != 0) : (types &= types - 1) {
        const heap = eligibleHeap(memory, req.size, usage, @ctz(types)) orelse continue;
        if (first != null and first != heap) return true;
        first = heap;
    }
    return false;
}

fn memoryType(memory: *const vk.PhysicalDeviceMemoryProperties, req: vk.MemoryRequirements, usage: Usage, budget: ?*const vk.PhysicalDeviceMemoryBudgetPropertiesEXT, exhausted: u32) ?u32 {
    var best: ?u32 = null;
    var score: u8 = 0;
    var types = req.memory_type_bits;
    while (types != 0) : (types &= types - 1) {
        const i = @ctz(types);
        const heap = eligibleHeap(memory, req.size, usage, i) orelse continue;
        if (exhausted & (@as(u32, 1) << @intCast(heap)) != 0) continue;
        const flags = memory.memory_types[i].property_flags;
        const enough = if (budget) |b| b.heap_budget[heap] -| b.heap_usage[heap] >= req.size else true;
        const local = flags.device_local == (usage != .staging);
        // An uncached BAR disables geometry diffs entirely. Prefer coherent
        // cached memory even across heaps; use locality to break ties. The
        // write-only tables and uploads retain the opposite priority.
        const primary = if (usage == .geometry) flags.host_cached else local;
        const secondary = switch (usage) {
            .geometry => local,
            .segments, .staging => !flags.host_cached,
            .atlas => !flags.host_visible,
        };
        const rating: u8 = @as(u8, @intFromBool(enough)) * 4 + @as(u8, @intFromBool(primary)) * 2 + @as(u8, @intFromBool(secondary));
        if (best == null or rating > score) {
            score = rating;
            best = @intCast(i);
        }
    }
    return best;
}

test {
    _ = compositor;
}

test "geometry leaves a saturated local heap without choosing noncoherent mappings" {
    var memory: vk.PhysicalDeviceMemoryProperties = undefined;
    memory.memory_heap_count = 2;
    memory.memory_type_count = 3;
    memory.memory_heaps[0] = .{ .size = 4096, .flags = .{ .device_local = true } };
    memory.memory_heaps[1] = .{ .size = 8192, .flags = .{} };
    memory.memory_types[0] = .{ .heap_index = 0, .property_flags = .{ .device_local = true, .host_visible = true, .host_coherent = true } };
    memory.memory_types[1] = .{ .heap_index = 1, .property_flags = .{ .host_visible = true } };
    memory.memory_types[2] = .{ .heap_index = 1, .property_flags = .{ .host_visible = true, .host_coherent = true } };
    var req: vk.MemoryRequirements = .{ .size = 1024, .alignment = 16, .memory_type_bits = 7 };
    try std.testing.expectEqual(0, memoryType(&memory, req, .geometry, null, 0).?);
    try std.testing.expectEqual(2, memoryType(&memory, req, .staging, null, 0).?);
    try std.testing.expectEqual(2, memoryType(&memory, req, .geometry, null, 1).?);
    memory.memory_heaps[0].flags.tile_memory_qcom = true;
    try std.testing.expectEqual(2, memoryType(&memory, req, .geometry, null, 0).?);
    memory.memory_heaps[0].flags.tile_memory_qcom = false;
    var budget: vk.PhysicalDeviceMemoryBudgetPropertiesEXT = .{ .heap_usage = @splat(0), .heap_budget = @splat(4096) };
    budget.heap_usage[0] = 4097;
    try std.testing.expectEqual(2, memoryType(&memory, req, .geometry, &budget, 0).?);
    req.memory_type_bits = 3;
    try std.testing.expectEqual(0, memoryType(&memory, req, .geometry, &budget, 0).?);
    try std.testing.expect(memoryType(&memory, req, .geometry, &budget, 1) == null);
    req.size = 4097;
    try std.testing.expect(memoryType(&memory, req, .geometry, null, 0) == null);
}

test "only usable alternative heaps can change allocation ranking under pressure" {
    var memory: vk.PhysicalDeviceMemoryProperties = undefined;
    memory.memory_heap_count = 2;
    memory.memory_type_count = 3;
    memory.memory_heaps[0] = .{ .size = 8192, .flags = .{} };
    memory.memory_heaps[1] = .{ .size = 4096, .flags = .{ .device_local = true } };
    memory.memory_types[0] = .{ .heap_index = 0, .property_flags = .{ .host_visible = true, .host_coherent = true } };
    memory.memory_types[1] = memory.memory_types[0];
    memory.memory_types[1].property_flags.host_cached = true;
    memory.memory_types[2] = .{ .heap_index = 1, .property_flags = .{ .device_local = true } };
    var req: vk.MemoryRequirements = .{ .size = 4096, .alignment = 16, .memory_type_bits = 7 };
    try std.testing.expect(!hasHeapChoice(&memory, req, .geometry));
    try std.testing.expectEqual(1, memoryType(&memory, req, .geometry, null, 0).?);
    try std.testing.expect(hasHeapChoice(&memory, req, .atlas));
    try std.testing.expectEqual(2, memoryType(&memory, req, .atlas, null, 0).?);
    var pressure: vk.PhysicalDeviceMemoryBudgetPropertiesEXT = .{ .heap_usage = @splat(0), .heap_budget = @splat(4095) };
    pressure.heap_budget[0] = 8192;
    try std.testing.expectEqual(0, memoryType(&memory, req, .atlas, &pressure, 0).?);
    req.size += 1;
    try std.testing.expect(!hasHeapChoice(&memory, req, .atlas));
}

test "cached coherent geometry enables sparse repairs alongside a write-only local BAR" {
    var memory: vk.PhysicalDeviceMemoryProperties = undefined;
    memory.memory_heap_count = 2;
    memory.memory_type_count = 2;
    memory.memory_heaps[0] = .{ .size = 8192, .flags = .{ .device_local = true } };
    memory.memory_heaps[1] = .{ .size = 8192, .flags = .{} };
    memory.memory_types[0] = .{ .heap_index = 0, .property_flags = .{ .device_local = true, .host_visible = true, .host_coherent = true } };
    memory.memory_types[1] = .{ .heap_index = 1, .property_flags = .{ .host_cached = true, .host_visible = true, .host_coherent = true } };
    const req: vk.MemoryRequirements = .{ .size = 1024, .alignment = 16, .memory_type_bits = 3 };
    try std.testing.expectEqual(1, memoryType(&memory, req, .geometry, null, 0).?);
    try std.testing.expectEqual(0, memoryType(&memory, req, .segments, null, 0).?);
    var budget: vk.PhysicalDeviceMemoryBudgetPropertiesEXT = .{ .heap_usage = @splat(0), .heap_budget = @splat(4096) };
    budget.heap_usage[1] = 4096;
    try std.testing.expectEqual(0, memoryType(&memory, req, .geometry, &budget, 0).?);
}

test "a full device rejects additional allocations before entering Vulkan" {
    var device: Device = undefined;
    device.properties.limits.max_memory_allocation_count = 4096;
    device.allocations = 4096;
    const req: vk.MemoryRequirements = .{ .size = 1024, .alignment = 16, .memory_type_bits = 1 };
    try std.testing.expectError(error.TooManyMemoryAllocations, device.allocate(req, .geometry));
}

test "retained reads and write-only scratch choose different coherent mappings on a unified heap" {
    var memory: vk.PhysicalDeviceMemoryProperties = undefined;
    memory.memory_heap_count = 1;
    memory.memory_type_count = 2;
    memory.memory_heaps[0] = .{ .size = 4096, .flags = .{ .device_local = true } };
    memory.memory_types[0] = .{ .heap_index = 0, .property_flags = .{ .device_local = true, .host_visible = true, .host_coherent = true, .host_cached = true } };
    memory.memory_types[1] = memory.memory_types[0];
    memory.memory_types[1].property_flags.host_cached = false;
    const req: vk.MemoryRequirements = .{ .size = 1024, .alignment = 16, .memory_type_bits = 3 };
    try std.testing.expectEqual(0, memoryType(&memory, req, .geometry, null, 0).?);
    try std.testing.expectEqual(1, memoryType(&memory, req, .segments, null, 0).?);
    try std.testing.expectEqual(1, memoryType(&memory, req, .staging, null, 0).?);
}

test "device limits apply to geometry and scratch growth without discarding a usable mapping" {
    var device: Device = undefined;
    const limit = 1 << 30;
    device.max_buffer_size = limit;
    try std.testing.expectError(error.BufferTooLarge, Buffer.create(&device, limit + 16, .geometry));
    var storage: [16]u8 = undefined;
    var table: Buffer = .{ .bytes = &storage };
    try std.testing.expectError(error.BufferTooLarge, table.ensure(&device, limit + 16, .segments));
    try std.testing.expectEqual(storage.len, table.bytes.len);
    try std.testing.expectEqual(limit - 32, try Buffer.scratchSize(limit - 32, .segments, limit));
    try std.testing.expectEqual(limit - 32, try Buffer.scratchSize(limit - 32, .staging, limit - 16));
}

test "scratch rounding cannot wrap an addressable request past the end of host memory" {
    const top = std.math.maxInt(usize);
    const request = top - 31;
    try std.testing.expectEqual(request, try Buffer.scratchSize(request, .staging, top));
    try std.testing.expectEqual(request, try Buffer.scratchSize(request, .segments, top));
    try std.testing.expectError(error.BufferTooLarge, Buffer.scratchSize(request, .staging, request - 1));
}

pub const Buffer = struct {
    handle: vk.Buffer = .null,
    memory: vk.DeviceMemory = .null,
    bytes: []u8 = &.{},
    address: vk.DeviceAddress = 0,
    host_cached: bool = false,

    // The vertex shader loads uvec4 quads with Aligned 16. A bare device
    // address is only guaranteed the buffer's memory requirement alignment.
    const shader_alignment = 16;

    pub fn create(device: *Device, size: usize, usage: Usage) !Buffer {
        if (size > device.max_buffer_size) return error.BufferTooLarge;
        const dev = device.dev;
        var info: vk.BufferCreateInfo = .{
            .size = size,
            .usage = if (usage.addressed()) .{ .shader_device_address = true } else .{ .transfer_src = true },
            .sharing_mode = .exclusive,
        };
        var handle = try dev.createBuffer(&info, null);
        var req = dev.getBufferMemoryRequirements(handle);
        if (usage.addressed() and req.alignment < shader_alignment and info.size < device.max_buffer_size) {
            // Alignment is invariant for a given usage and flags. Even the
            // extra headroom must fit maxBufferSize (VUID-size-06409).
            dev.destroyBuffer(handle, null);
            info.size += @min(shader_alignment - req.alignment, device.max_buffer_size - info.size);
            handle = try dev.createBuffer(&info, null);
            req = dev.getBufferMemoryRequirements(handle);
        }
        errdefer dev.destroyBuffer(handle, null);
        const allocation = try device.allocate(req, usage);
        const memory = allocation.memory;
        errdefer device.free(memory);
        try dev.bindBufferMemory(handle, memory, 0);
        const base = if (usage.addressed()) dev.getBufferDeviceAddress(&.{ .buffer = handle }) else 0;
        const address = std.mem.alignForward(vk.DeviceAddress, base, shader_alignment);
        const offset: usize = @intCast(address - base);
        if (offset > info.size - size) return error.BufferTooLarge;
        const ptr: [*]u8 = @ptrCast((try dev.mapMemory(memory, 0, vk.WHOLE_SIZE, .{})).?);
        return .{
            .handle = handle,
            .memory = memory,
            .bytes = ptr[offset..][0..size],
            .host_cached = allocation.host_cached,
            .address = address,
        };
    }

    const large = 1024 * 1024;

    fn scratchSize(size: usize, usage: Usage, limit: vk.DeviceSize) !usize {
        if (size > limit) return error.BufferTooLarge;
        // The host address range can be the tighter bound (notably on
        // 32-bit hosts). Only the growth increment is optional.
        const grown = if (usage == .staging and size > large) blk: {
            if (size > std.math.maxInt(usize) - (large - 1)) return size;
            break :blk std.mem.alignForward(usize, size, large);
        } else std.math.ceilPowerOfTwo(usize, @max(4096, size)) catch return size;
        // Don't reject a legal table just because its growth increment or
        // worst-case device address padding would cross the device limit.
        const padding: vk.DeviceSize = if (usage.addressed()) shader_alignment - 1 else 0;
        return if (grown > limit -| padding) size else grown;
    }

    // Only recycled frame scratch is resized. Its old contents are dead, so
    // release them before asking a pressure-constrained heap for more space.
    pub fn ensure(self: *Buffer, device: *Device, size: usize, usage: Usage) !void {
        if (size <= self.bytes.len) return;
        const bytes = try scratchSize(size, usage, device.max_buffer_size);
        self.deinit(device);
        self.* = .{};
        self.* = try create(device, bytes, usage);
    }

    pub fn trim(self: *Buffer, device: *Device, demand: usize) void {
        if (self.bytes.len <= large or demand >= self.bytes.len / 4) return;
        self.deinit(device);
        self.* = .{};
    }

    pub fn deinit(self: Buffer, device: *Device) void {
        if (self.handle == .null) return;
        device.dev.unmapMemory(self.memory);
        device.dev.destroyBuffer(self.handle, null);
        device.free(self.memory);
    }
};
