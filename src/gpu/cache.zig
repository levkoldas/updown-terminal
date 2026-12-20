//! Pipeline cache data is opaque driver input. Never pass a partial file,
//! another driver's blob or an incompatible ABI back to the implementation.
const std = @import("std");
const c = @import("c");
const vk = @import("vk");
const Device = @import("Device.zig");
const alloc = std.heap.c_allocator;
const max_size = 16 * 1024 * 1024;
const Header = vk.PipelineCacheHeaderVersionOne;
const Prefix = extern struct { driver: u32, abi: u32, checksum: u64 };
const Path = [c.PATH_MAX]u8;
const Initial = struct { bytes: []u8, checksum: u64 };

pub const State = struct {
    handle: vk.PipelineCache,
    initial_checksum: ?u64 = null,
};

fn path(buffer: *Path, ensure_directory: bool) !?[:0]const u8 {
    const xdg = c.getenv("XDG_CACHE_HOME");
    const home = c.getenv("HOME");
    var fallback: Path = undefined;
    const dir: [:0]const u8 = if (xdg != null and xdg[0] == '/') std.mem.span(xdg) else if (home != null and home[0] == '/')
        try std.mem.printSentinel(&fallback, "{s}/.cache", .{std.mem.span(home)}, 0)
    else
        return null;
    if (ensure_directory and c.mkdir(dir.ptr, 0o700) != 0 and c.__errno_location().* != c.EEXIST) return error.CreateCacheDirectory;
    return try std.mem.printSentinel(buffer, "{s}/updown-vulkan.cache", .{dir}, 0);
}

fn readFully(fd: c_int, data: []u8) !void {
    var remaining = data;
    while (remaining.len != 0) {
        const n = c.read(fd, remaining.ptr, remaining.len);
        if (n < 0 and c.__errno_location().* == c.EINTR) continue;
        if (n <= 0) return error.ReadCache;
        remaining = remaining[@intCast(n)..];
    }
}

fn writeFully(fd: c_int, data: []const u8) !void {
    var remaining = data;
    while (remaining.len != 0) {
        const n = c.write(fd, remaining.ptr, remaining.len);
        if (n < 0 and c.__errno_location().* == c.EINTR) continue;
        if (n <= 0) return error.WriteCache;
        remaining = remaining[@intCast(n)..];
    }
}

fn read(device: *const Device) !?Initial {
    var buffer: Path = undefined;
    const name = try path(&buffer, false) orelse return null;
    const fd = c.open(name.ptr, c.O_RDONLY | c.O_NOFOLLOW | c.O_CLOEXEC | c.O_NONBLOCK);
    if (fd < 0) {
        if (c.__errno_location().* == c.ENOENT) return null;
        return error.OpenCache;
    }
    defer _ = c.close(fd);
    var stat: c.struct_stat = undefined;
    if (c.fstat(fd, &stat) != 0) return error.StatCache;
    if (stat.st_mode & c.S_IFMT != c.S_IFREG or stat.st_uid != c.geteuid() or stat.st_mode & 0o022 != 0 or
        stat.st_size < @sizeOf(Prefix) + @sizeOf(Header) or stat.st_size > @sizeOf(Prefix) + max_size) return null;
    return readBlob(device, fd, @as(usize, @intCast(stat.st_size)) - @sizeOf(Prefix));
}

fn readBlob(device: *const Device, fd: c_int, size: usize) !?Initial {
    // Adapters can share a driver version but not a pipeline cache. Check
    // both identities in the first read, before allocating or hashing the blob.
    var identity: extern struct { prefix: Prefix, header: Header } = undefined;
    try readFully(fd, std.mem.asBytes(&identity));
    const prefix = identity.prefix;
    const header = &identity.header;
    if (prefix.driver != device.properties.driver_version or prefix.abi != @sizeOf(usize) or
        header.header_size != @sizeOf(Header) or header.header_version != .one or
        header.vendor_id != device.properties.vendor_id or header.device_id != device.properties.device_id or
        !std.mem.eql(u8, &header.pipeline_cache_uuid, &device.properties.pipeline_cache_uuid)) return null;
    const data = try alloc.alloc(u8, size);
    errdefer alloc.free(data);
    @memcpy(data[0..@sizeOf(Header)], std.mem.asBytes(header));
    try readFully(fd, data[@sizeOf(Header)..]);
    if (std.hash.Wyhash.hash(0, data) != prefix.checksum) {
        alloc.free(data);
        return null;
    }
    return .{ .bytes = data, .checksum = prefix.checksum };
}

test "cache UUID rejects another adapter before reading its payload and preserves matching driver bytes" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    var device: Device = undefined;
    device.properties.driver_version = 7;
    device.properties.vendor_id = 1;
    device.properties.device_id = 2;
    device.properties.pipeline_cache_uuid = @splat(3);
    const header = Header{ .header_size = @sizeOf(Header), .header_version = .one, .vendor_id = 1, .device_id = 2, .pipeline_cache_uuid = @splat(4) };
    const bytes = std.mem.asBytes(&header).* ++ [_]u8{ 5, 6, 7 };
    const prefix = Prefix{ .driver = 7, .abi = @sizeOf(usize), .checksum = std.hash.Wyhash.hash(0, &bytes) };
    try writeFully(pipe[1], std.mem.asBytes(&prefix));
    try writeFully(pipe[1], std.mem.asBytes(&header));
    try std.testing.expect(try readBlob(&device, pipe[0], bytes.len) == null);
    device.properties.pipeline_cache_uuid = header.pipeline_cache_uuid;
    try writeFully(pipe[1], std.mem.asBytes(&prefix));
    try writeFully(pipe[1], &bytes);
    const initial = (try readBlob(&device, pipe[0], bytes.len)).?;
    defer alloc.free(initial.bytes);
    try std.testing.expectEqualSlices(u8, &bytes, initial.bytes);
    try writeFully(pipe[1], std.mem.asBytes(&prefix));
    try writeFully(pipe[1], bytes[0 .. bytes.len - 1]);
    try writeFully(pipe[1], &.{8});
    try std.testing.expect(try readBlob(&device, pipe[0], bytes.len) == null);
}

pub fn create(device: *const Device) !State {
    const initial = read(device) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.NoSpaceLeft, error.StatCache, error.OpenCache, error.ReadCache, error.CreateCacheDirectory => blk: {
            std.log.warn("Vulkan cache read: {s}", .{@errorName(err)});
            break :blk null;
        },
    };
    if (initial) |data| {
        defer alloc.free(data.bytes);
        if (device.dev.createPipelineCache(&.{ .initial_data_size = data.bytes.len, .p_initial_data = data.bytes.ptr }, null)) |handle| {
            return .{ .handle = handle, .initial_checksum = data.checksum };
        } else |err| switch (err) {
            error.Unknown => std.log.warn("Vulkan driver rejected pipeline cache", .{}),
            else => return err,
        }
    }
    return .{ .handle = try device.dev.createPipelineCache(&.{}, null) };
}

pub fn persist(device: *const Device, state: State) !void {
    const handle = state.handle;
    var size: usize = 0;
    _ = try device.dev.getPipelineCacheData(handle, &size, null);
    if (size <= @sizeOf(Header) or size > max_size) return;
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    if (try device.dev.getPipelineCacheData(handle, &size, bytes.ptr) != .success) return error.IncompleteCache;
    const prefix = Prefix{ .driver = device.properties.driver_version, .abi = @sizeOf(usize), .checksum = std.hash.Wyhash.hash(0, bytes[0..size]) };
    // A cache hit should not overwrite another instance's newer file.
    if (state.initial_checksum == prefix.checksum) return;
    var buffer: Path = undefined;
    const name = try path(&buffer, true) orelse return;
    var temp_buffer: Path = undefined;
    const temp = try std.mem.printSentinel(&temp_buffer, "{s}.XXXXXX", .{name}, 0);
    const fd = c.mkostemp(temp.ptr, c.O_CLOEXEC);
    if (fd < 0) return error.CreateCache;
    errdefer _ = c.unlink(temp.ptr);
    {
        errdefer _ = c.close(fd);
        try writeFully(fd, std.mem.asBytes(&prefix));
        try writeFully(fd, bytes[0..size]);
    }
    if (c.close(fd) != 0) return error.WriteCache;
    if (c.rename(temp.ptr, name.ptr) != 0) return error.RenameCache;
}
