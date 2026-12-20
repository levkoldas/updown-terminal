//! vulkan-zig loads every field in a dispatch table. Project just our commands
//! from the generated ABI; calling an unlisted command becomes a compile error.
const std = @import("std");
const vk = @import("vk");

fn subset(comptime Table: type, comptime names: []const []const u8) type {
    var types: [names.len]type = undefined;
    var attrs: [names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    for (names, &types, &attrs) |name, *T, *attr| {
        T.* = @FieldType(Table, name);
        const empty: T.* = null;
        attr.* = .{ .default_value_ptr = @ptrCast(&empty) };
    }
    return @Struct(.auto, null, names, &types, &attrs);
}

pub const Base = vk.BaseWrapperWithCustomDispatch(subset(vk.BaseDispatch, &.{ "vkEnumerateInstanceVersion", "vkCreateInstance" }));

pub const Instance = vk.InstanceProxyWithCustomDispatch(subset(vk.InstanceDispatch, &.{
    "vkDestroyInstance",                    "vkEnumeratePhysicalDevices",                 "vkEnumerateDeviceExtensionProperties",
    "vkGetPhysicalDeviceProperties",        "vkGetPhysicalDeviceProperties2",             "vkGetPhysicalDeviceFeatures2",
    "vkGetPhysicalDeviceMemoryProperties",  "vkGetPhysicalDeviceMemoryProperties2",       "vkGetPhysicalDeviceQueueFamilyProperties",
    "vkCreateWaylandSurfaceKHR",            "vkDestroySurfaceKHR",                        "vkGetPhysicalDeviceSurfaceSupportKHR",
    "vkGetPhysicalDeviceSurfaceFormatsKHR", "vkGetPhysicalDeviceSurfaceCapabilities2KHR", "vkCreateDevice",
    "vkGetDeviceProcAddr",
}));

pub const Device = vk.DeviceProxyWithCustomDispatch(subset(vk.DeviceDispatch, &.{
    "vkDestroyDevice",              "vkGetDeviceQueue",             "vkQueueSubmit2",             "vkQueuePresentKHR",
    "vkCreateSemaphore",            "vkDestroySemaphore",           "vkGetSemaphoreCounterValue", "vkWaitSemaphores",
    "vkCreateFence",                "vkDestroyFence",               "vkGetFenceStatus",           "vkResetFences",
    "vkWaitForFences",              "vkCreateSwapchainKHR",         "vkDestroySwapchainKHR",      "vkGetSwapchainImagesKHR",
    "vkAcquireNextImageKHR",        "vkAllocateMemory",             "vkFreeMemory",               "vkMapMemory",
    "vkUnmapMemory",                "vkCreateBuffer",               "vkDestroyBuffer",            "vkGetBufferMemoryRequirements",
    "vkBindBufferMemory",           "vkGetBufferDeviceAddress",     "vkCreateImage",              "vkDestroyImage",
    "vkGetImageMemoryRequirements", "vkBindImageMemory",            "vkCreateImageView",          "vkDestroyImageView",
    "vkCreateDescriptorSetLayout",  "vkDestroyDescriptorSetLayout", "vkCreatePipelineLayout",     "vkDestroyPipelineLayout",
    "vkCreateGraphicsPipelines",    "vkDestroyPipeline",            "vkCreatePipelineCache",      "vkDestroyPipelineCache",
    "vkGetPipelineCacheData",       "vkCreateCommandPool",          "vkDestroyCommandPool",       "vkResetCommandPool",
    "vkAllocateCommandBuffers",     "vkBeginCommandBuffer",         "vkEndCommandBuffer",         "vkCmdPipelineBarrier2",
    "vkCmdCopyImage",               "vkCmdCopyBufferToImage",       "vkCmdBeginRendering",        "vkCmdEndRendering",
    "vkCmdBindPipeline",            "vkCmdPushDescriptorSet",       "vkCmdClearAttachments",      "vkCmdPushConstants",
    "vkCmdSetViewport",             "vkCmdSetScissor",              "vkCmdDraw",
}));
