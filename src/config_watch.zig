//! A watch set describes one parse attempt, including missing includes.
//! Watch directories rather than open files: editors usually replace the inode.
const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const path = std.fs.path;
const IN = linux.IN;
const Watch = @This();

fd: c_int,
arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
filters: std.ArrayList(struct { wd: i32, name: []const u8 }) = .empty,

pub fn init() !Watch {
    const fd = linux.inotify_init1(IN.CLOEXEC | IN.NONBLOCK);
    if (linux.errno(fd) != .SUCCESS) return error.OpenConfigWatch;
    return .{ .fd = @intCast(fd) };
}

pub fn deinit(self: *Watch) void {
    _ = c.close(self.fd);
    self.arena.deinit();
}

// The config directory itself may not exist at first launch. Watch the
// first missing component; when it appears, the next parse moves down.
fn parent(self: *Watch, file: []const u8) !void {
    var child = file;
    var buf: [linux.PATH_MAX]u8 = undefined;
    while (true) {
        const dir = path.dirname(child) orelse ".";
        if (dir.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = 0;
        const mask = IN.ONLYDIR | IN.CLOSE_WRITE | IN.MOVE | IN.CREATE | IN.DELETE | IN.DELETE_SELF | IN.MOVE_SELF | IN.ATTRIB;
        const result = linux.inotify_add_watch(self.fd, buf[0..dir.len :0].ptr, mask);
        switch (linux.errno(result)) {
            .SUCCESS => {
                const wd: i32 = @intCast(result);
                const name = path.basename(child);
                for (self.filters.items) |filter| if (filter.wd == wd and std.mem.eql(u8, filter.name, name)) return;
                const a = self.arena.allocator();
                return self.filters.append(a, .{ .wd = wd, .name = try a.dupe(u8, name) });
            },
            .NOENT, .NOTDIR => {
                if (std.mem.eql(u8, child, dir)) return error.WatchConfigDirectory;
                child = dir;
            },
            else => return error.WatchConfigDirectory,
        }
    }
}

pub fn add(self: *Watch, file: [:0]const u8) !void {
    try self.parent(file);
    // Watch edits made to the target of a dotfiles symlink too. Missing
    // files and permission errors are diagnosed by the actual open.
    var buf: [linux.PATH_MAX]u8 = undefined;
    if (c.realpath(file.ptr, &buf) != null) {
        const resolved = std.mem.sliceTo(&buf, 0);
        if (!std.mem.eql(u8, file, resolved)) try self.parent(resolved);
    }
}

pub fn changed(self: *const Watch) !bool {
    var found = false;
    var buf: [8192]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const count = c.read(self.fd, &buf, buf.len);
        if (count < 0) switch (c.__errno_location().*) {
            c.EAGAIN => return found,
            c.EINTR => continue,
            else => return error.ReadConfigWatch,
        };
        if (count == 0) return error.ReadConfigWatch;
        var at: usize = 0;
        while (!found and at < count) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(&buf[at]));
            at += @sizeOf(linux.inotify_event) + event.len;
            // Overflow or a change to a watched directory itself requires
            // rebuilding the watch set, even without an individual name.
            const name = event.getName() orelse {
                found = true;
                break;
            };
            for (self.filters.items) |filter| {
                if (filter.wd == event.wd and std.mem.eql(u8, name, filter.name)) {
                    found = true;
                    break;
                }
            }
        }
    }
}

test "watch the first missing directory, ignore siblings and observe atomic replacement" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const file = try path.joinZ(a, &.{ root, "updown/config" });
    defer a.free(file);
    var initial = try init();
    defer initial.deinit();
    try initial.add(file);
    try tmp.dir.createDir(io, "other", .default_dir);
    try std.testing.expect(!try initial.changed());
    try tmp.dir.createDir(io, "updown", .default_dir);
    try std.testing.expect(try initial.changed());
    var watch = try init();
    defer watch.deinit();
    try watch.add(file);
    try tmp.dir.writeFile(io, .{ .sub_path = "updown/config", .data = "old" });
    try std.testing.expect(try watch.changed());
    try tmp.dir.writeFile(io, .{ .sub_path = "updown/save", .data = "new" });
    try std.testing.expect(!try watch.changed());
    try std.testing.expectEqual(0, c.renameat(tmp.dir.handle, "updown/save", tmp.dir.handle, "updown/config"));
    try std.testing.expect(try watch.changed());
    try std.testing.expect(!try watch.changed());
}
