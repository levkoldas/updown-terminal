const std = @import("std");

const protocols = [_][]const u8{
    "stable/xdg-shell/xdg-shell",
    "stable/linux-dmabuf/linux-dmabuf-v1",
    "stable/viewporter/viewporter",
    "staging/fractional-scale/fractional-scale-v1",
    "unstable/text-input/text-input-unstable-v3",
    "unstable/xdg-decoration/xdg-decoration-unstable-v1",
    "stable/tablet/tablet-v2", // cursor-shape references zwp_tablet_tool_v2
    "staging/cursor-shape/cursor-shape-v1",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .linux) @panic("Updown requires Linux and Wayland");
    const optimize = b.standardOptimizeOption(.{});
    const native = b.addTranslateC(.{
        .root_source_file = b.path("src/native.h"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "wayland-client", "wayland-cursor", "xkbcommon", "fontconfig", "freetype2", "harfbuzz", "vulkan" }) |lib| native.linkSystemLibrary(lib, .{});
    // wl_pointer.warp and the xdg_toplevel constrained-edge states are
    // compile-time requirements, independent of the running compositor.
    _ = b.run(&.{ "pkg-config", "--print-errors", "--exists", "wayland-client >= 1.26" });
    const pkgdir = b.run(&.{ "pkg-config", "--print-errors", "--variable=pkgdatadir", "wayland-protocols >= 1.43" });
    const dir = b.graph.cwdRelativePath(std.mem.trimEnd(u8, pkgdir, "\r\n"));
    const platform = native.createModule();
    for (protocols) |name| {
        const xml = dir.path(b, b.fmt("{s}.xml", .{name}));
        const base = std.fs.path.basename(name);
        const header = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
        header.addFileArg(xml);
        native.addIncludePath(header.addOutputFileArg(b.fmt("{s}-client-protocol.h", .{base})).dirname());
        const code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
        code.addFileArg(xml);
        platform.addCSourceFile(.{ .file = code.addOutputFileArg(b.fmt("{s}-protocol.c", .{base})) });
    }
    const headers = b.dependency("vulkan_headers", .{});
    const vulkan = b.dependency("vulkan", .{ .registry = headers.path("registry/vk.xml") }).module("vulkan-zig");
    const bindings = b.step("bindings", "Export the generated native and Vulkan APIs for inspection");
    bindings.dependOn(&b.addInstallFile(native.getOutput(), "c.zig").step);
    bindings.dependOn(&b.addInstallFile(vulkan.root_source_file.?, "vk.zig").step);
    const ghostty = b.dependency("ghostty", .{ .target = target, .optimize = optimize });
    const vt = ghostty.module("ghostty-vt");
    const imports = [_]std.Build.Module.Import{
        .{ .name = "c", .module = platform },
        .{ .name = "vt", .module = vt },
        .{ .name = "uucode", .module = ghostty.module("uucode") },
        .{ .name = "vk", .module = vulkan },
    };
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .strip = if (optimize == .fast or optimize == .small) true else null,
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    });
    for ([_][]const u8{ "quad.vert", "quad.frag" }) |name| {
        const shader = b.addSystemCommand(&.{ "glslc", "--target-env=vulkan1.4", "-O" });
        shader.addFileArg(b.path(b.fmt("src/shaders/{s}", .{name})));
        shader.addArg("-o");
        const spv = b.fmt("{s}.spv", .{name});
        app.addAnonymousImport(spv, .{ .root_source_file = shader.addOutputFileArg(spv) });
    }
    const exe = b.addExecutable(.{ .name = "updown", .root_module = app });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Open a terminal on Wayland").dependOn(&run.step);
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = app }));
    b.step("test", "Test the terminal, layout and frontend").dependOn(&tests.step);
    for ([_][]const u8{ "terminal", "font", "pty", "wayland" }) |name| {
        const module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        });
        const unit = b.addRunArtifact(b.addTest(.{ .root_module = module }));
        b.step(b.fmt("test-{s}", .{name}), b.fmt("Test {s} in isolation", .{name})).dependOn(&unit.step);
    }
}
