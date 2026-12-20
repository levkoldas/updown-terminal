//! One immutable generation per process. Only strings and bindings outlive
//! parsing. File buffers, including comments, are released as files return.
const std = @import("std");
const c = @import("c");
const Pty = @import("pty.zig");
const Config = @This();
const alloc = std.heap.c_allocator;
const path = std.fs.path;
pub const Watch = @import("config_watch.zig");
pub const Bindings = @import("bindings.zig");

pub const Settings = struct {
    font_family: [:0]const u8 = "monospace",
    font_size: u16 = 12,
    font_ligatures: bool = true,
    background: u24 = 0xf8fafc,
    foreground: u24 = 0x202937,
    cursor_color: u24 = 0x154ea5,
    selection_background: u24 = 0x94bcec,
    window_padding_x: u16 = 8,
    window_padding_y: u16 = 6,
    background_opacity: f32 = 1,
    scrollback_limit: usize = 32 * 1024 * 1024,
    follow_output: bool = true,
    show_command_duration: bool = true,
    show_command_separators: Separators = .compact,
    shell: ?[:0]const u8 = null,
    keybind: Bindings = .{},

    pub const Separators = enum {
        compact,
        full,
        none,

        fn spellingFor(self: Separators) []const u8 {
            return switch (self) {
                .compact => "compact",
                .full => "true",
                .none => "false",
            };
        }
    };
};

const Key = std.meta.FieldEnum(Settings);
const fields = @typeInfo(Settings).@"struct".field_names;
const keys = blk: {
    @setEvalBranchQuota(10_000);
    var pairs: [fields.len]struct { []const u8, Key } = undefined;
    for (fields, &pairs) |field, *pair| pair.* = .{ spelling(field), @field(Key, field) };
    break :blk std.StaticStringMap(Key).initComptime(pairs);
};

pub fn spelling(comptime field: []const u8) []const u8 {
    return comptime blk: {
        var bytes = field[0..field.len].*;
        std.mem.replaceScalar(u8, &bytes, '_', '-');
        const name = bytes;
        break :blk &name;
    };
}

fn description(key: Key) []const u8 {
    return switch (key) {
        .font_family => "Fontconfig family name; quote leading or trailing spaces.",
        .font_size => "Font size in logical pixels (6-96).",
        .font_ligatures => "Enable optional font ligatures (true/false).",
        .background => "Default canvas color (#RRGGBB or RRGGBB).",
        .foreground => "Default text color (#RRGGBB or RRGGBB).",
        .cursor_color => "Cursor color before contrast adjustment (#RRGGBB or RRGGBB).",
        .selection_background => "Selection fill before contrast adjustment (#RRGGBB or RRGGBB).",
        .window_padding_x => "Horizontal padding in logical pixels, excluding the command gutter (0-256).",
        .window_padding_y => "Vertical padding in logical pixels (0-256).",
        .background_opacity => "Canvas opacity (0-1). Transparency requires a compatible Vulkan surface.",
        .scrollback_limit => "Scrollback budget in bytes or with a size suffix, e.g. 64MiB (0-4GiB).",
        .follow_output => "Follow the live command's output (true/false).",
        .show_command_duration => "Show elapsed time beside commands (true/false).",
        .show_command_separators => "Command separators: compact draws a thin line, true reserves a row, false hides it.",
        .shell => "New windows: zsh, fish or an absolute path to either. Empty follows SHELL, then zsh.",
        .keybind => "Repeat chord=action; use unbind to remove a chord. Empty resets all bindings.",
    };
}

pub const usage =
    \\Usage: updown [--config-file=PATH] [--KEY=VALUE ...]
    \\  --help           Show options, setting descriptions and defaults.
    \\  --show-defaults  Print an editable configuration without reading files.
    \\  --check-config   Validate files and overrides without starting Wayland or a shell.
    \\  --config-file=PATH replaces $XDG_CONFIG_HOME/updown/config (~/.config/updown/config).
    \\  Every key below also accepts --key=value. CLI overrides apply last, on every reload.
    \\
    \\
;

pub fn reference(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\# Updown configuration. All settings are optional. Save to reload automatically.
        \\# Use one key = value per line. Only whole lines starting with # are comments.
        \\# Double quotes are optional; escape quotes and backslashes inside quotes with \.
        \\# Empty assignments restore defaults. Later assignments win.
        \\# Includes apply in place, relative to their parent file. Prefix ? for optional files.
        \\# include = themes/dark.conf
        \\# include = ?local.conf
        \\
    );
    const defaults: Settings = .{};
    inline for (fields) |field| {
        const key = @field(Key, field);
        try out.print("\n# {s}\n", .{description(key)});
        if (key == .keybind) {
            try out.writeAll("# Chords: optional ctrl, shift, alt, super joined with + and an XKB key name.\n# Actions:");
            inline for (@typeInfo(Bindings.Action).@"enum".field_names) |name| try out.print(" {s}", .{spelling(name)});
            try out.writeAll("\n");
            for (Bindings.defaults) |binding| try out.print("keybind = {s}\n", .{binding});
        } else {
            try out.print("{s} = ", .{spelling(field)});
            const value = @field(defaults, field);
            switch (@TypeOf(value)) {
                u24 => try out.print("#{x:0>6}", .{value}),
                u16, f32 => try out.print("{d}", .{value}),
                bool => try out.print("{}", .{value}),
                Settings.Separators => try out.writeAll(value.spellingFor()),
                usize => try out.print("{d}MiB", .{@divExact(value, 1024 * 1024)}),
                [:0]const u8 => try out.writeAll(value),
                ?[:0]const u8 => if (value) |text| try out.writeAll(text),
                else => @compileError("missing default formatter: " ++ field),
            }
            try out.writeAll("\n");
        }
    }
}

pub const Command = struct {
    mode: enum { run, help, defaults, check } = .run,
    file: ?[:0]const u8 = null,
    args: std.process.Args.Vector = &.{},

    pub fn parse(args: std.process.Args.Vector) !Command {
        var command: Command = .{ .args = args };
        for (args) |raw| {
            const arg = std.mem.span(raw);
            if (std.mem.eql(u8, arg, "--help")) {
                command.mode = .help;
            } else if (std.mem.eql(u8, arg, "--show-defaults")) {
                command.mode = .defaults;
            } else if (std.mem.eql(u8, arg, "--check-config")) {
                command.mode = .check;
            } else if (std.mem.startsWith(u8, arg, "--config-file=")) {
                if (command.file != null) return error.DuplicateConfigFile;
                const file = arg["--config-file=".len..];
                if (file.len == 0) return error.EmptyConfigFile;
                command.file = file;
            } else if (!std.mem.startsWith(u8, arg, "--") or std.mem.findScalar(u8, arg, '=') == null) {
                std.log.err("invalid option '{s}'; expected --key=value (see --help)", .{arg});
                return error.InvalidOption;
            }
        }
        return command;
    }
};

arena: std.heap.ArenaAllocator = .init(alloc),
settings: Settings = .{},
diagnostic: []const u8 = "",

pub fn deinit(self: *Config) void {
    self.arena.deinit();
}

fn absoluteEnv(name: [:0]const u8) ?[:0]const u8 {
    const value = c.getenv(name.ptr);
    return if (value != null and value[0] == '/') std.mem.span(value) else null;
}

fn defaultPath(a: std.mem.Allocator, xdg: ?[]const u8, home: ?[]const u8) !?[:0]const u8 {
    if (xdg) |root| return try path.joinZ(a, &.{ root, "updown/config" });
    if (home) |root| return try path.joinZ(a, &.{ root, ".config/updown/config" });
    return null;
}

pub const LoadError = error{ InvalidConfig, OutOfMemory };

pub fn load(self: *Config, command: Command, watch: ?*Watch) LoadError!void {
    const a = self.arena.allocator();
    var parser: Parser = .{ .config = self, .a = a, .watch = watch, .home = absoluteEnv("HOME") };
    if (command.file) |file| {
        try parser.file(file, false);
    } else if (try defaultPath(a, absoluteEnv("XDG_CONFIG_HOME"), parser.home)) |file| {
        try parser.file(file, true);
    }
    for (command.args, 1..) |raw, index| {
        const arg = std.mem.span(raw);
        if (std.mem.startsWith(u8, arg, "--config-file=") or std.mem.findScalar(u8, arg, '=') == null) continue;
        parser.source = "command line";
        parser.line = index;
        try parser.assignment(arg[2..]);
    }
}

const Parser = struct {
    const Identity = struct { dev: c.dev_t, ino: c.ino_t };
    const space = " \t\r";
    config: *Config,
    a: std.mem.Allocator,
    watch: ?*Watch = null,
    home: ?[]const u8 = null,
    source: []const u8 = "command line",
    line: usize = 0,
    stack: [32]Identity = undefined,
    depth: usize = 0,
    remaining: usize = 1024 * 1024,
    files: usize = 0,

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) LoadError {
        self.config.diagnostic = self.a.print("{s}:{d}: " ++ fmt, .{ self.source, self.line } ++ args) catch return error.OutOfMemory;
        return error.InvalidConfig;
    }

    fn file(self: *Parser, name: [:0]const u8, optional: bool) LoadError!void {
        if (name.len == 0) return self.fail("expected an include path", .{});
        if (self.depth == self.stack.len or self.files >= 128) return self.fail("include limit exceeded at '{s}'", .{name});
        self.files += 1;
        if (self.watch) |watch| watch.add(name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("cannot watch '{s}': {t}", .{ name, err }),
        };
        const fd = c.open(name.ptr, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC | c.O_NOCTTY);
        if (fd < 0) {
            const err = c.__errno_location().*;
            if (optional and err == c.ENOENT) return;
            return self.fail("cannot open '{s}': {s}", .{ name, c.strerror(err) });
        }
        defer _ = c.close(fd);
        var st: c.struct_stat = undefined;
        if (c.fstat(fd, &st) != 0 or st.st_mode & c.S_IFMT != c.S_IFREG)
            return self.fail("expected a regular file: '{s}'", .{name});
        const id: Identity = .{ .dev = st.st_dev, .ino = st.st_ino };
        for (self.stack[0..self.depth]) |seen| if (std.meta.eql(id, seen)) return self.fail("include cycle at '{s}'", .{name});
        const size = std.math.cast(usize, st.st_size) orelse return self.fail("invalid file size for '{s}'", .{name});
        if (size > self.remaining) return self.fail("configuration exceeds 1 MiB at '{s}'", .{name});
        self.remaining -= size;
        const buf = try alloc.alloc(u8, size + 1);
        defer alloc.free(buf);
        var n: usize = 0;
        while (n < buf.len) {
            const count = c.read(fd, buf[n..].ptr, buf.len - n);
            if (count < 0) {
                if (c.__errno_location().* == c.EINTR) continue;
                return self.fail("cannot read '{s}'", .{name});
            }
            if (count == 0) break;
            n += @intCast(count);
        }
        if (n != size) return self.fail("'{s}' changed while reading", .{name});
        const parent = self.source;
        const number = self.line;
        self.source = name;
        self.stack[self.depth] = id;
        self.depth += 1;
        defer {
            self.source = parent;
            self.line = number;
            self.depth -= 1;
        }
        try self.parse(buf[0..size]);
    }

    fn parse(self: *Parser, bytes: []const u8) LoadError!void {
        self.line = 0;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            self.line += 1;
            const line = std.mem.trim(u8, raw, space);
            if (line.len == 0 or line[0] == '#') continue;
            try self.assignment(line);
        }
    }

    fn assignment(self: *Parser, line: []const u8) LoadError!void {
        if (std.mem.findAny(u8, line, "\x00\n\r") != null or !std.unicode.utf8ValidateSlice(line))
            return self.fail("expected a single UTF-8 assignment without NUL", .{});
        const equal = std.mem.findScalar(u8, line, '=') orelse return self.fail("expected key = value", .{});
        const name = std.mem.trim(u8, line[0..equal], space);
        const raw = std.mem.trim(u8, line[equal + 1 ..], space);
        const text = try self.unquote(raw);
        if (std.mem.eql(u8, name, "include")) {
            const optional = std.mem.startsWith(u8, text, "?");
            const target = text[@intFromBool(optional)..];
            if (target.len == 0) return self.fail("empty include path", .{});
            const resolved = if (std.mem.startsWith(u8, target, "~/"))
                try path.joinZ(self.a, &.{ self.home orelse return self.fail("include needs an absolute HOME", .{}), target[2..] })
            else if (self.depth == 0 or path.isAbsolute(target))
                try self.a.dupeSentinel(u8, target, 0)
            else
                try path.joinZ(self.a, &.{ path.dirname(self.source) orelse ".", target });
            return self.file(resolved, optional);
        }
        const key = keys.get(name) orelse return self.fail("unknown setting '{s}'", .{name});
        switch (key) {
            inline else => |tag| {
                const field = @tagName(tag);
                const dest = &@field(self.config.settings, field);
                if (raw.len == 0) {
                    dest.* = @field(Settings{}, field);
                    return;
                }
                self.set(tag, dest, text) catch |err| switch (@as(anyerror, err)) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return self.fail("{s}: {t}. {s}", .{ name, err, description(tag) }),
                };
            },
        }
    }

    fn unquote(self: *Parser, raw: []const u8) LoadError![]const u8 {
        if (raw.len == 0 or raw[0] != '"') return raw;
        if (raw.len < 2 or raw[raw.len - 1] != '"') return self.fail("unterminated quoted value", .{});
        const value = raw[1 .. raw.len - 1];
        const first = std.mem.findAny(u8, value, "\\\"") orelse return value;
        const out = try self.a.alloc(u8, value.len);
        @memcpy(out[0..first], value[0..first]);
        var i = first;
        var n = first;
        while (i < value.len) : (i += 1) {
            if (value[i] == '"') return self.fail("unexpected quote inside value", .{});
            if (value[i] == '\\') {
                i += 1;
                if (i == value.len or (value[i] != '\\' and value[i] != '"')) return self.fail("invalid quoted escape", .{});
            }
            out[n] = value[i];
            n += 1;
        }
        return out[0..n];
    }

    fn set(self: *Parser, comptime tag: Key, dest: *@FieldType(Settings, @tagName(tag)), value: []const u8) !void {
        if (value.len == 0) return error.EmptyValue;
        switch (tag) {
            .font_family => dest.* = try self.a.dupeSentinel(u8, value, 0),
            .shell => {
                const name = path.basename(value);
                if ((!path.isAbsolute(value) and name.len != value.len) or
                    (!std.mem.eql(u8, name, "fish") and !std.mem.eql(u8, name, "zsh"))) return error.UnsupportedShell;
                const program = try self.a.dupeSentinel(u8, value, 0);
                try Pty.validateShell(program);
                dest.* = program;
            },
            .keybind => try dest.put(self.a, value),
            .background, .foreground, .cursor_color, .selection_background => {
                const hex = value[@intFromBool(value[0] == '#')..];
                if (hex.len != 6) return error.InvalidColor;
                for (hex) |ch| if (!std.ascii.isHex(ch)) return error.InvalidColor;
                dest.* = try std.fmt.parseUnsigned(u24, hex, 16);
            },
            .window_padding_x, .window_padding_y, .font_size => {
                for (value) |ch| if (!std.ascii.isDigit(ch)) return error.ExpectedInteger;
                const n = try std.fmt.parseUnsigned(u16, value, 10);
                if (if (tag == .font_size) n < 6 or n > 96 else n > 256) return error.OutOfRange;
                dest.* = n;
            },
            .background_opacity => {
                for (value) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return error.ExpectedDecimal;
                const opacity = try std.fmt.parseFloat(f64, value);
                if (!(opacity >= 0 and opacity <= 1)) return error.OutOfRange;
                dest.* = @floatCast(opacity);
            },
            .scrollback_limit => {
                if (!std.ascii.isDigit(value[0])) return error.ExpectedSize;
                const size = try std.fmt.parseIntSizeSuffix(value, 10);
                if (size > 4 * 1024 * 1024 * 1024) return error.OutOfRange;
                dest.* = size;
            },
            .show_command_separators => {
                inline for (std.meta.tags(Settings.Separators)) |mode| {
                    if (std.mem.eql(u8, value, mode.spellingFor())) {
                        dest.* = mode;
                        return;
                    }
                }
                return error.InvalidSeparatorMode;
            },
            .font_ligatures, .follow_output, .show_command_duration => {
                dest.* = if (std.mem.eql(u8, value, "true")) true else if (std.mem.eql(u8, value, "false")) false else return error.ExpectedBoolean;
            },
        }
    }
};

test "generated defaults can be loaded as an editable configuration" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try reference(&output.writer);
    var candidate: Config = .{};
    defer candidate.deinit();
    var parser: Parser = .{ .config = &candidate, .a = candidate.arena.allocator() };
    try parser.parse(output.written());
    const defaults: Settings = .{};
    inline for (fields) |name| {
        const field = @field(candidate.settings, name);
        switch (@TypeOf(field)) {
            Bindings => try std.testing.expectEqual(Bindings.defaults.len, field.overrides.count()),
            [:0]const u8 => try std.testing.expectEqualStrings(@field(defaults, name), field),
            else => try std.testing.expectEqual(@field(defaults, name), field),
        }
    }
}

test "relative includes execute inline, own strings, and CLI overrides are reapplied after edits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const arg = try a.printSentinel("--config-file={s}/config", .{root}, 0);
    defer a.free(arg);
    const cmd = try Command.parse(&.{ "--background=#ff0100", arg, "--keybind=alt+x=copy", "--check-config" });
    try tmp.dir.createDir(io, "themes", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = " # header\r\ninclude = themes/a\ninclude = ?absent\nfont-size=18\nkeybind = alt+x=paste" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/a", .data =
        \\font-size=9
        \\font-family="A \"B\""
        \\include=b
    });
    for ([_][]const u8{ "ef3040", "986498" }) |rgb| {
        const content = try a.print("foreground={s}\nbackground=#000001\nscrollback-limit=64KiB\n", .{rgb});
        defer a.free(content);
        try tmp.dir.writeFile(io, .{ .sub_path = "themes/b", .data = content });
        var cfg: Config = .{};
        defer cfg.deinit();
        try cfg.load(cmd, null);
        const s = cfg.settings;
        try std.testing.expectEqualStrings("A \"B\"", s.font_family);
        try std.testing.expectEqual(18, s.font_size);
        try std.testing.expectEqual(0xff0100, s.background);
        try std.testing.expectEqual(try std.fmt.parseUnsigned(u24, rgb, 16), s.foreground);
        try std.testing.expectEqual(65536, s.scrollback_limit);
        try std.testing.expectEqual(Bindings.Action.copy, s.keybind.lookup(.{ .sym = 'x', .base = 'x', .code = c.KEY_X, .text = "x", .action = .press, .mods = .{ .alt = true }, .consumed = .{} }));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/b", .data = "# theme\ninclude=../config" });
    var bad: Config = .{};
    defer bad.deinit();
    try std.testing.expectError(error.InvalidConfig, bad.load(cmd, null));
    try std.testing.expect(std.mem.find(u8, bad.diagnostic, "themes/b:2: include cycle") != null);
}

test "empty assignments restore defaults and edge values parse strictly" {
    var cfg: Config = .{};
    defer cfg.deinit();
    var parser: Parser = .{ .config = &cfg, .a = cfg.arena.allocator() };
    try parser.parse("font-family=custom\nfont-family=\nkeybind=ctrl+shift+c=unbind\nkeybind=\nwindow-padding-y=0\nwindow-padding-x=256\nfont-size=96\nscrollback-limit=4GiB\nbackground-opacity=0.37\nshow-command-separators=true");
    try std.testing.expectEqualStrings("monospace", cfg.settings.font_family);
    try std.testing.expectEqual(0, cfg.settings.keybind.overrides.count());
    try std.testing.expectEqual(256, cfg.settings.window_padding_x);
    try std.testing.expectEqual(0, cfg.settings.window_padding_y);
    try std.testing.expectEqual(96, cfg.settings.font_size);
    try std.testing.expectEqual(4294967296, cfg.settings.scrollback_limit);
    try std.testing.expectEqual(@as(f32, 0.37), cfg.settings.background_opacity);
    try std.testing.expectEqual(Settings.Separators.full, cfg.settings.show_command_separators);
    try parser.parse("show-command-separators=false");
    try std.testing.expectEqual(Settings.Separators.none, cfg.settings.show_command_separators);
    try parser.parse("font-size=6\nbackground-opacity=0\nscrollback-limit=0");
    try std.testing.expectEqual(0, cfg.settings.scrollback_limit);
    try std.testing.expectEqual(6, cfg.settings.font_size);
    try std.testing.expectEqual(0, cfg.settings.background_opacity);
}

test "diagnose malformed options with the original filename and line" {
    for ([_][]const u8{
        "font-size 16",         "bogus=true",                     "font_size=14",            "font-size=97",      "font-size=5",        "font-size=1_5",            "font-family=\"\"",            "font-family=\"open",
        "font-family=\"\\q\"",  "font-family=bad\x00name",        "font-family=\xff",        "follow-output=yes", "background=ab_abcd", "background=123",           "background=#FFFFFF # inline", "window-padding-y=-1",
        "window-padding-x=257", "scrollback-limit=5GiB",          "scrollback-limit=12MiBB", "shell=bash",        "shell=./zsh",        "keybind=ctrl+ctrl+x=copy", "background-opacity=NaN",      "background-opacity=1.00001",
        "include=?",            "show-command-separators=always",
    }) |bad| {
        var cfg: Config = .{};
        defer cfg.deinit();
        var parser: Parser = .{ .config = &cfg, .a = cfg.arena.allocator(), .source = "test.conf", .line = 42 };
        try std.testing.expectError(error.InvalidConfig, parser.assignment(bad));
        try std.testing.expect(std.mem.startsWith(u8, cfg.diagnostic, "test.conf:42: "));
    }
}

test "XDG and HOME paths never require creating a configuration file" {
    var cfg: Config = .{};
    defer cfg.deinit();
    const a = cfg.arena.allocator();
    try std.testing.expectEqualStrings("/xdg/updown/config", (try defaultPath(a, "/xdg", "/home/user")).?);
    try std.testing.expectEqualStrings("/home/user/.config/updown/config", (try defaultPath(a, null, "/home/user")).?);
    try std.testing.expect(try defaultPath(a, null, null) == null);
    try std.testing.expectError(error.DuplicateConfigFile, Command.parse(&.{ "--config-file=a", "--config-file=b" }));
    try std.testing.expectError(error.EmptyConfigFile, Command.parse(&.{"--config-file="}));
}
