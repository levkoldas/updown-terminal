const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const alloc = std.heap.c_allocator;
const Environ = std.process.Environ;
const Vector = [*:null]const ?[*:0]const u8;
const Pty = @This();

fd: c_int,
pid: c.pid_t,
pidfd: c_int,
zsh: ?*Zsh,

fn currentEnv() Environ {
    return if (c.environ == null) .empty else .{
        .block = .{ .slice = std.mem.span(@as(Vector, @ptrCast(c.environ))) },
    };
}

/// Check availability before accepting a shell override. PATH lookup already
/// checks executability; explicit paths normally defer that check to execve.
pub fn validateShell(program: [:0]const u8) !void {
    if (std.mem.findScalar(u8, program, '/') != null) {
        if (!executable(program)) return error.ShellNotFound;
        return;
    }
    var buf: [linux.PATH_MAX]u8 = undefined;
    _ = try findProgram(program, currentEnv(), &buf);
}

pub fn spawn(cols: u16, rows: u16, shell_override: ?[:0]const u8) !Pty {
    return spawnConfigured(cols, rows, currentEnv(), shell_override);
}

fn spawnConfigured(cols: u16, rows: u16, env: Environ, shell_override: ?[:0]const u8) !Pty {
    const configured = shell_override orelse env.getPosix("SHELL") orelse "zsh";
    const name = std.fs.path.basename(configured);
    const fish = std.mem.eql(u8, name, "fish");
    const program = if (fish or std.mem.eql(u8, name, "zsh")) configured else "zsh";
    var buf: [linux.PATH_MAX]u8 = undefined;
    const path = try findProgram(program, env, &buf);
    // A PATH match may occupy the start of buf. Use the rest for envp and
    // its overrides; only unusually large environments need heap scratch.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var storage = std.heap.BufferFirstAllocator.init(if (path.ptr == buf[0..].ptr) buf[path.len + 1 ..] else &buf, arena.allocator());
    const scratch = storage.allocator();
    const shell = try absolute(scratch, path);

    // Fish 4.3+ emits the OSC 133 command status as well as prompt boundaries.
    const argv: [3:null]?[*:0]const u8 = .{ shell.ptr, "-i", if (fish) "--features=mark-prompt" else null };

    // Like Linux posix_spawn, give the child its own stack and fd table, but
    // don't copy page tables for the renderer, fonts and other windows. VFORK
    // suspends only this thread until exec or exit, so it can read failure
    // directly and no error-pipe writer can leak into a concurrent launch.
    var child: Child = undefined;
    var pty: Pty = session: {
        const master = try privateFd(c.posix_openpt(c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC | c.O_NONBLOCK));
        errdefer _ = c.close(master);
        const launch = try shellEnvironment(scratch, env, shell, fish, master);
        errdefer if (launch.zsh) |files| files.deinit();
        try setSize(master, cols, rows, 0, 0);
        child = .{ .argv = &argv, .envp = launch.envp, .master = master };

        var stack: [32 * 1024]u8 align(16) = undefined;
        var pidfd: c_int = undefined;
        var saved: linux.sigset_t = undefined;
        if (linux.sigprocmask(linux.SIG.SETMASK, &linux.sigfillset(), &saved) != 0) return error.SignalMaskFailed;
        const pid = linux.clone(Child.exec, @intFromPtr(&stack) + stack.len, linux.CLONE.VM | linux.CLONE.VFORK | linux.CLONE.PIDFD | @backingInt(linux.SIG.CHLD), @intFromPtr(&child), &pidfd, 0, null);
        if (linux.sigprocmask(linux.SIG.SETMASK, &saved, null) != 0) @panic("restoring signal mask after clone");
        if (linux.errno(pid) != .SUCCESS) return error.ForkPtyFailed;
        break :session .{ .fd = master, .pid = @intCast(pid), .pidfd = pidfd, .zsh = launch.zsh };
    };
    errdefer pty.release();
    const failure = child.failure.load(.acquire);
    if (failure != .SUCCESS) {
        // The failing child called exit, so there is no shell or foreground
        // job to hang up, even if its wait status isn't published yet.
        defer _ = c.close(pty.pidfd);
        defer _ = c.close(pty.fd);
        _ = pty.reap(0);
        if (child.operation == error.ShellExecFailed and !executable(shell)) return error.ShellNotFound;
        std.log.warn("starting {s}: {t}: {s}", .{ shell, child.operation, c.strerror(@backingInt(failure)) });
        return child.operation;
    }
    errdefer pty.shutdown();
    pty.pidfd = try aboveStdio(pty.pidfd);
    return pty;
}

// Keep the configured basename even for symlinks: shells use argv[0] to
// select their mode. Resolve relative PATH entries before startup can cd.
fn absolute(scratch: std.mem.Allocator, path: [:0]const u8) ![:0]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    var cwd: [linux.PATH_MAX]u8 = undefined;
    if (c.getcwd(&cwd, cwd.len) == null) return error.GetCwdFailed;
    return std.fs.path.joinZ(scratch, &.{ std.mem.sliceTo(&cwd, 0), path });
}

fn findProgram(program: [:0]const u8, env: Environ, buf: []u8) ![:0]const u8 {
    // An explicit SHELL has no alternative candidates. Let execve check it
    // directly rather than doing two redundant path walks on every launch.
    if (std.mem.findScalar(u8, program, '/') != null) return program;
    const path = env.getPosix("PATH") orelse "/bin:/usr/bin";
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const file = if (dir.len == 0) program else std.mem.printSentinel(buf, "{s}/{s}", .{ dir, program }, 0) catch continue;
        if (executable(file)) return file;
    }
    return error.ShellNotFound;
}

fn executable(file: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.access(file.ptr, c.X_OK) == 0 and c.stat(file.ptr, &st) == 0 and st.st_mode & c.S_IFMT == c.S_IFREG;
}

// Borrow unchanged strings. Only the pointer vector and the few values
// specific to this session need storage until the fork.
fn shellEnvironment(scratch: std.mem.Allocator, env: Environ, shell: [:0]const u8, fish: bool, master: c_int) !struct { envp: Vector, zsh: ?*Zsh } {
    const Key = enum {
        SHELL,
        TMPDIR,
        ZDOTDIR,
        UPDOWN_ZDOTDIR,
        GPG_TTY,
        TERM,
        COLORTERM,
        TERM_PROGRAM,
        TERM_PROGRAM_VERSION,
        // Inherited terminal integrations can install their own command
        // hooks (notably VTE's vte.sh for TERM=xterm*) and shell wrappers.
        VTE_VERSION,
        // iTerm2's zsh integration accepts LC_TERMINAL even with another
        // TERM_PROGRAM. SSH commonly forwards these alongside real locales.
        LC_TERMINAL,
        LC_TERMINAL_VERSION,
        ITERM_SESSION_ID,
        ITERM_PROFILE,
        TERM_SESSION_ID,
        // Windows Terminal injects both into WSL. Clients use WT_SESSION
        // to infer capabilities independently of TERM and TERM_PROGRAM.
        WT_SESSION,
        WT_PROFILE_ID,
        GHOSTTY_RESOURCES_DIR,
        GHOSTTY_BIN_DIR,
        GHOSTTY_SHELL_FEATURES,
        // Kitty's documented .zshrc snippet loads its OSC 133 hooks when
        // the installation path is set, even in a different terminal.
        KITTY_INSTALLATION_DIR,
        KITTY_SHELL_INTEGRATION,
        KITTY_SI_RUN_COMMAND_AT_STARTUP,
        KITTY_WINDOW_ID,
        KITTY_PID,
        KITTY_LISTEN_ON,
        KITTY_PUBLIC_KEY,
        // This PTY isn't a pane in the launcher's multiplexer. Clients
        // otherwise wrap escapes for tmux or target the original session.
        TMUX,
        TMUX_PANE,
        STY,
        // Fish disables keyboard protocols in a Midnight Commander subshell.
        MC_SID,
        __mc_kitty_keyboard,
        ZELLIJ,
        ZELLIJ_SESSION_NAME,
        ZELLIJ_SESSION_ID,
        ZELLIJ_PANE_ID,
        WEZTERM_PANE,
        WEZTERM_UNIX_SOCKET,
        ALACRITTY_WINDOW_ID,
        ALACRITTY_SOCKET,
        // With TERM=xterm-256color, TUIs also check these to distinguish
        // real xterm and Konsole. Their window handles belong to neither
        // the new shell nor its Wayland surface.
        WINDOWID,
        XTERM_VERSION,
        XTERM_SHELL,
        XTERM_FILTER,
        XTERM_LOCALE,
        KONSOLE_VERSION,
        KONSOLE_PROFILE_NAME,
        KONSOLE_DBUS_SERVICE,
        KONSOLE_DBUS_SESSION,
        KONSOLE_DBUS_ACTIVATION_COOKIE,
        SHELL_SESSION_ID,
        // Editor terminals have their own prompt/directory protocols.
        // Keep editor preferences and RPC addresses, not terminal identity.
        INSIDE_EMACS,
        VIM_TERMINAL,
        // A launcher's palette is no hint about this surface's background.
        COLORFGBG,
        LINES,
        COLUMNS,
        TERMCAP,
        // Desktop activation requests belong to the launcher.
        XDG_ACTIVATION_TOKEN,
        DESKTOP_STARTUP_ID,
        // The shell neither owns the launcher's service notifications nor
        // writes to its journal stream: stdio is now the PTY slave.
        NOTIFY_SOCKET,
        WATCHDOG_PID,
        WATCHDOG_USEC,
        JOURNAL_STREAM,
        // close_range removes all launcher fds, including socket activation.
        WAYLAND_SOCKET,
        ZIG_PROGRESS,
        LISTEN_PID,
        LISTEN_PIDFDID,
        LISTEN_FDS,
        LISTEN_FDNAMES,
    };
    const keys = std.StaticStringMap(Key).initEnum();
    const initials = comptime blk: {
        var table: [256]bool = @splat(false);
        for (keys.keys()) |name| table[name[0]] = true;
        break :blk table;
    };
    const extra = [_][*:0]const u8{ "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=updown-terminal" };
    const inherited = env.block.view().slice;
    // SHELL, wrapper ZDOTDIR and the sentinel. UPDOWN_ZDOTDIR replaces an
    // inherited slot. Collect TMPDIR here rather than rescanning environ.
    const out = try scratch.alloc(?[*:0]const u8, inherited.len + extra.len + 3);
    var shell_entry: ?[*:0]const u8 = null;
    var tmp: ?[:0]const u8 = null;
    var dot: ?[*:0]const u8 = null;
    var n: usize = 0;
    for (inherited) |entry| {
        if (initials[entry[0]]) {
            const name = std.mem.sliceTo(entry, '=');
            if (keys.get(name)) |key| switch (key) {
                .SHELL => {
                    // An absolute configured SHELL is already in its own entry.
                    if (entry[name.len] == '=' and entry + name.len + 1 == shell.ptr) shell_entry = entry;
                    continue;
                },
                .GPG_TTY => if (entry[name.len] == '=' and entry[name.len + 1] != 0) {
                    // A launcher may have exported its own tty for pinentry.
                    // Keep the export useful even when gpg's stdin is a pipe.
                    var number: c_uint = undefined;
                    if (linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&number)) != 0) return error.ConfigurePtyFailed;
                    out[n] = try scratch.printSentinel("GPG_TTY=/dev/pts/{d}", .{number}, 0);
                    n += 1;
                    continue;
                },
                .TMPDIR => if (!fish and tmp == null and entry[name.len] == '=') {
                    tmp = std.mem.sliceTo(entry + name.len + 1, 0);
                },
                .ZDOTDIR => if (!fish) {
                    if (dot == null and entry[name.len] == '=') dot = entry;
                    continue;
                },
                else => continue,
            };
        }
        out[n] = entry;
        n += 1;
    }
    out[n] = shell_entry orelse try scratch.printSentinel("SHELL={s}", .{shell}, 0);
    n += 1;
    for (extra) |entry| {
        out[n] = entry;
        n += 1;
    }
    if (dot) |entry| {
        out[n] = try scratch.printSentinel("UPDOWN_{s}", .{entry}, 0);
        n += 1;
    }
    const zsh = if (fish) null else try Zsh.init(scratch, tmp orelse "/tmp");
    if (zsh) |files| {
        out[n] = files.entry.ptr;
        n += 1;
    }
    out[n] = null;
    return .{ .envp = out[0..n :null].ptr, .zsh = zsh };
}

// Keep closed standard descriptors available to the launcher and out of
// the way of the child's dup2 calls.
fn privateFd(fd: c_int) !c_int {
    if (fd < 0) return error.OpenPtyFailed;
    errdefer _ = c.close(fd);
    return aboveStdio(fd);
}

fn aboveStdio(fd: c_int) !c_int {
    if (fd >= 3) return fd;
    const copy = c.fcntl(fd, c.F_DUPFD_CLOEXEC, @as(c_int, 3));
    if (copy < 0) return error.ConfigurePtyFailed;
    _ = c.close(fd);
    return copy;
}

// Raw syscalls only: the child shares memory and TLS with the suspended
// caller. Inherited handlers must stay blocked until reset, and ignored
// dispositions (including SIGPIPE) must not survive into the shell.
const Child = struct {
    master: c_int,
    argv: Vector,
    envp: Vector,
    operation: error{ OpenPtyFailed, ConfigurePtyFailed, ShellExecFailed } = error.ConfigurePtyFailed,
    failure: std.atomic.Value(linux.E) = .init(.SUCCESS),

    fn exec(arg: usize) callconv(.c) u8 {
        const self: *Child = @ptrFromInt(arg);
        self.check(linux.setsid());
        // Keep the slave locked through startup-file I/O and clone. Only
        // expose it once the child can open and claim it immediately, in
        // its own fd table where concurrent launches can't inherit it.
        self.operation = error.OpenPtyFailed;
        const unlocked: c_int = 0;
        self.check(linux.ioctl(self.master, linux.T.IOCSPTLCK, @intFromPtr(&unlocked)));
        const peer = linux.ioctl(self.master, linux.T.IOCGPTPEER, c.O_RDWR | c.O_NOCTTY);
        self.check(peer);
        const slave: c_int = @intCast(peer);
        self.operation = error.ConfigurePtyFailed;
        self.check(linux.ioctl(slave, c.TIOCSCTTY, 0));
        var attrs: linux.termios = undefined;
        self.check(linux.tcgetattr(slave, &attrs));
        attrs.iflag.IUTF8 = true;
        self.check(linux.tcsetattr(slave, .NOW, &attrs));
        // If the peer already occupies a vacant stdio slot it survives exec.
        for (0..3) |fd| {
            if (fd != slave) self.check(linux.dup2(slave, @intCast(fd)));
        }
        self.check(linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false }));
        const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
        for (1..linux.NSIG) |i| {
            const sig: linux.SIG = @fromBackingInt(@intCast(i));
            if (sig != .KILL and sig != .STOP) self.check(linux.sigaction(sig, &dfl, null));
        }
        self.check(linux.sigprocmask(linux.SIG.SETMASK, &dfl.mask, null));
        self.operation = error.ShellExecFailed;
        self.check(linux.execve(self.argv[0].?, self.argv, self.envp));
        unreachable;
    }

    fn check(self: *Child, result: usize) void {
        const failure = linux.errno(result);
        if (failure == .SUCCESS) return;
        self.failure.store(failure, .release);
        linux.exit(127);
    }
};

fn setSize(fd: c_int, cols: u16, rows: u16, cw: u16, ch: u16) !void {
    const size: c.struct_winsize = .{ .ws_col = cols, .ws_row = rows, .ws_xpixel = cols *| cw, .ws_ypixel = rows *| ch };
    while (c.ioctl(fd, c.TIOCSWINSZ, &size) < 0) {
        if (c.__errno_location().* != c.EINTR) return error.ResizePtyFailed;
    }
}

pub fn resize(self: *Pty, cols: u16, rows: u16, cw: u16, ch: u16) !void {
    try setSize(self.fd, cols, rows, cw, ch);
}

// The kernel updates the time remaining on EINTR (unlike libc ppoll).
fn waitReadable(fd: c_int, timeout: *linux.timespec) !void {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN }};
    while (true) {
        const n = linux.ppoll(&fds, 1, timeout, null);
        switch (linux.errno(n)) {
            .INTR => continue,
            .SUCCESS => if (n == 0) return error.Timeout else return,
            else => return error.PollFailed,
        }
    }
}

/// Close the master and reap the shell after all PTY I/O has stopped.
/// The session worker can do this without touching the owner's Zsh cache.
pub fn shutdown(self: Pty) void {
    defer _ = c.close(self.pidfd);
    // On master close Linux hangs up the session leader and pins the
    // foreground group (tty_old_pgrp) for SIGHUP when the leader exits.
    // Signalling a numeric tcgetpgrp result too can hit a recycled group.
    if (c.close(self.fd) < 0) c.perror("close PTY");
    if (self.reap(linux.W.NOHANG)) return;
    // The pidfd is acquired atomically with the child. Even with SIGCHLD
    // ignored, neither escalation nor reaping can target a recycled PID.
    var grace: linux.timespec = .{ .sec = 0, .nsec = 250_000_000 };
    waitReadable(self.pidfd, &grace) catch |err| {
        if (err != error.Timeout) std.log.err("waiting for shell: {t}", .{err});
        switch (linux.errno(linux.pidfd_send_signal(self.pidfd, .KILL, null, 0))) {
            .SUCCESS, .SRCH => {},
            else => |e| {
                std.log.err("killing shell: {t}", .{e});
                return;
            },
        }
    };
    _ = self.reap(0);
}

fn reap(self: Pty, flags: u32) bool {
    var info: linux.siginfo_t = undefined;
    while (true) switch (linux.errno(linux.waitid(.PIDFD, self.pidfd, &info, linux.W.EXITED | flags, null))) {
        .INTR => continue,
        // Linux clears si_signo when WNOHANG finds a live process.
        .SUCCESS => return info.signo == .CHLD,
        .CHILD => return true, // already reaped, e.g. SIGCHLD ignored
        else => |e| {
            std.log.err("reaping shell: {t}", .{e});
            return false;
        },
    };
}

/// Call on the spawning thread once shutdown has completed.
pub fn release(self: *Pty) void {
    if (self.zsh) |files| files.deinit();
    self.* = undefined;
}

pub fn deinit(self: *Pty) void {
    self.shutdown();
    self.release();
}

// Zsh has no post-config command line option. The wrappers are identical
// for all windows; only their inherited environment differs. The event loop
// acquires and releases the wrappers on the same thread. Keep the directory
// handle local to it: other launchers can have unshared descriptor tables.
const Zsh = struct {
    entry: [:0]u8,
    fd: c_int,
    dev: @FieldType(c.struct_stat, "st_dev"),
    ino: @FieldType(c.struct_stat, "st_ino"),
    users: usize = 1,
    wrappers: [names.len]?Wrapper = @splat(null),

    const Wrapper = struct { ino: @FieldType(c.struct_stat, "st_ino"), changed: c.struct_timespec };
    const names = .{ ".zshenv", ".zshrc" };
    const prefix = "ZDOTDIR=";
    const template = "/updown-XXXXXX";
    // Reference counts belong to each generation, not the cache slot: old
    // shells can still be sourcing their files after the slot is replaced.
    threadlocal var shared: ?*Zsh = null;

    fn dir(self: *const Zsh) [:0]const u8 {
        return self.entry[prefix.len..];
    }

    // A long-lived session can outlive a temporary directory cleanup or
    // a renamed TMPDIR. Never reuse or remove a replacement at the old path.
    fn stillNamed(self: *const Zsh, named: *c.struct_stat) bool {
        if (c.lstat(self.dir().ptr, named) < 0) {
            if (c.__errno_location().* != c.ENOENT) c.perror("stat zsh integration directory");
            return false;
        }
        return named.st_dev == self.dev and named.st_ino == self.ino;
    }

    // Check through the pinned directory. A file replaced under the same
    // name belongs to neither the cache nor its eventual cleanup.
    fn wrapperStat(self: *const Zsh, comptime i: usize, st: *c.struct_stat) bool {
        const original = self.wrappers[i] orelse return false;
        if (c.fstatat(self.fd, names[i], st, c.AT_SYMLINK_NOFOLLOW) < 0) {
            if (c.__errno_location().* != c.ENOENT) c.perror("stat zsh integration file");
            return false;
        }
        // Unlike the directory, wrapper inodes are not pinned. A replacement
        // can reuse the inode, and an in-place rewrite keeps it. Reject both
        // at cleanup as well as reuse, including same-size edits.
        return st.st_dev == self.dev and st.st_ino == original.ino and
            st.st_size == @embedFile(names[i][1..]).len and std.meta.eql(st.st_ctim, original.changed);
    }

    fn available(self: *const Zsh, root: []const u8) bool {
        if (!std.mem.eql(u8, self.entry[prefix.len .. self.entry.len - template.len], root)) return false;
        // Directory permissions can change without touching either wrapper.
        // Only hand a new shell a private, searchable startup directory.
        var st: c.struct_stat = undefined;
        if (!self.stillNamed(&st) or st.st_mode & 0o777 != 0o700) return false;
        inline for (names, 0..) |name, i| {
            if (!self.wrapperStat(i, &st) or st.st_mode & c.S_IRUSR == 0) return false;
            // Zsh prefers newer compiled code even when the source inode is
            // untouched. Never share a generation with a shadow startup file.
            if (c.fstatat(self.fd, name ++ ".zwc", &st, c.AT_SYMLINK_NOFOLLOW) == 0) return false;
            if (c.__errno_location().* != c.ENOENT) {
                c.perror("stat compiled zsh integration file");
                return false;
            }
        }
        return true;
    }

    fn init(scratch: std.mem.Allocator, tmp: [:0]const u8) !*Zsh {
        const path = if (tmp.len == 0) "/tmp" else try absolute(scratch, tmp);
        const root = std.mem.trimEnd(u8, path, "/");
        if (shared) |active| {
            if (active.available(root)) {
                active.users += 1;
                return active;
            }
        }
        var repair_read: bool = undefined;
        const files = create: {
            const fresh = try alloc.create(Zsh);
            errdefer alloc.destroy(fresh);
            // mkdtemp fills in the suffix of the envp entry itself. Every
            // session using these files borrows the same terminated string.
            const entry = try alloc.printSentinel(prefix ++ "{s}" ++ template, .{root}, 0);
            errdefer alloc.free(entry);
            const pathname = entry[prefix.len..].ptr;
            if (c.mkdtemp(pathname) == null) return error.ZshDirectoryFailed;
            errdefer if (c.rmdir(pathname) < 0) c.perror("remove zsh integration directory");
            const raw = c.open(pathname, c.O_PATH | c.O_DIRECTORY | c.O_NOFOLLOW | c.O_CLOEXEC);
            if (raw < 0) return error.ZshDirectoryFailed;
            const fd = try privateFd(raw);
            errdefer _ = c.close(fd);
            // The open handle pins this identity until the last session closes.
            var held: c.struct_stat = undefined;
            if (c.fstat(fd, &held) < 0) return error.ZshDirectoryFailed;
            // The launcher's umask can strip even owner access. Repair only
            // our private inodes, never change the process-wide umask.
            repair_read = held.st_mode & c.S_IRUSR == 0;
            if (held.st_mode & c.S_IRWXU != c.S_IRWXU and
                linux.fchmodat2(fd, "", 0o700, linux.AT.EMPTY_PATH) != 0) return error.ZshDirectoryFailed;
            fresh.* = .{ .entry = entry, .fd = fd, .dev = held.st_dev, .ino = held.st_ino };
            break :create fresh;
        };
        errdefer files.deinit();
        inline for (names, 0..) |name, i| {
            const raw = c.openat(files.fd, name, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c.mode_t, 0o600));
            if (raw < 0) return error.ZshIntegrationFailed;
            errdefer if (c.unlinkat(files.fd, name, 0) < 0 and c.__errno_location().* != c.ENOENT) c.perror("unlink zsh integration");
            const fd = try privateFd(raw);
            if (repair_read and linux.fchmod(fd, 0o600) != 0) {
                _ = c.close(fd);
                return error.ZshIntegrationFailed;
            }
            var data: []const u8 = @embedFile(name[1..]);
            while (data.len != 0) {
                const n = c.write(fd, data.ptr, data.len);
                if (n < 0 and c.__errno_location().* == c.EINTR) continue;
                if (n <= 0) {
                    _ = c.close(fd);
                    return error.ZshIntegrationFailed;
                }
                data = data[@intCast(n)..];
            }
            var st: c.struct_stat = undefined;
            const rc = c.fstat(fd, &st);
            if (c.close(fd) < 0 or rc < 0) return error.ZshIntegrationFailed;
            files.wrappers[i] = .{ .ino = st.st_ino, .changed = st.st_ctim };
        }
        shared = files;
        return files;
    }

    fn deinit(self: *Zsh) void {
        self.users -= 1;
        if (self.users != 0) return;
        if (shared == self) shared = null;
        var st: c.struct_stat = undefined;
        inline for (names, 0..) |name, i| {
            if (self.wrapperStat(i, &st) and c.unlinkat(self.fd, name, 0) < 0 and c.__errno_location().* != c.ENOENT) c.perror("unlink zsh integration");
        }
        // A replacement or other unrelated file keeps the directory alive.
        if (self.stillNamed(&st) and c.rmdir(self.dir().ptr) < 0) switch (c.__errno_location().*) {
            c.ENOENT, c.ENOTEMPTY => {},
            else => c.perror("remove zsh integration directory"),
        };
        _ = c.close(self.fd);
        alloc.free(self.entry);
        alloc.destroy(self);
    }
};

fn spawnWithEnv(cols: u16, rows: u16, env: Environ) !Pty {
    return spawnConfigured(cols, rows, env, null);
}

// Borrow only PATH. In particular, never let the runner's HOME, ZDOTDIR or
// XDG_CONFIG_HOME select startup files for an integration test.
fn testPath() ![*:0]const u8 {
    for (currentEnv().block.view().slice) |entry| {
        if (!std.mem.startsWith(u8, std.mem.span(entry), "PATH=")) continue;
        if (entry["PATH=".len] == 0) break;
        return entry;
    }
    return error.MissingTestPath;
}

fn spawnTestZsh(dir: std.Io.Dir) !Pty {
    const prefix = "HOME=";
    var home: [prefix.len + linux.PATH_MAX:0]u8 = undefined;
    @memcpy(home[0..prefix.len], prefix);
    const n = try dir.realPath(std.testing.io, home[prefix.len..]);
    home[prefix.len + n] = 0;
    return spawnWithEnv(80, 24, .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), &home } } });
}

test "shell validation rejects missing files, non-executables and searchable directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const zsh = try std.fs.path.joinZ(a, &.{ dir, "zsh" });
    const fish = try std.fs.path.joinZ(a, &.{ dir, "fish" });
    try std.testing.expectError(error.ShellNotFound, validateShell(zsh));
    try tmp.dir.writeFile(io, .{ .sub_path = "zsh", .data = "" });
    try std.testing.expectError(error.ShellNotFound, validateShell(zsh));
    try tmp.dir.createDir(io, "fish", .default_dir);
    try std.testing.expectError(error.ShellNotFound, validateShell(fish));
}

test "shell overrides replace inherited SHELL with the selected absolute path and retain shell integration" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home_var = try a.printSentinel("HOME={s}", .{home}, 0);
    const inherited_path = try testPath();
    const path = try a.printSentinel("PATH={s}:{s}", .{ home, std.mem.span(inherited_path + "PATH=".len) }, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "print -r -- \"zsh:<$SHELL>\"" });
    try tmp.dir.createDirPath(io, ".config/fish");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/fish/config.fish", .data = "echo \"fish:<$SHELL>\"" });

    for ([_][:0]const u8{ "zsh", "fish" }, [_][*:0]const u8{ "SHELL=fish", "SHELL=zsh" }) |name, inherited| {
        var buf: [linux.PATH_MAX]u8 = undefined;
        const target = try findProgram(name, currentEnv(), &buf);
        try tmp.dir.symLink(io, try absolute(a, target), name, .{});
        const file = try std.fs.path.joinZ(a, &.{ home, name });
        try validateShell(file);
        const expected = try a.printSentinel("{s}:<{s}>", .{ name, file }, 0);
        for ([_]bool{ false, true }) |absolute_path| {
            // An absolute override must win even when PATH finds another copy.
            const env: Environ = .{ .block = .{ .slice = &.{ inherited, home_var, if (absolute_path) inherited_path else path, "fish_features=no-query-term,no-mark-prompt" } } };
            var pty = try spawnConfigured(80, 24, env, if (absolute_path) file else name);
            defer pty.deinit();
            var output: TestShell = .{ .fd = pty.fd };
            try output.until(expected);
            try output.until("\x1b]133;A");
        }
    }
}

const TestShell = struct {
    fd: c_int,
    buf: [16384]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn until(self: *TestShell, needle: []const u8) !void {
        var timeout: linux.timespec = .{ .sec = 3, .nsec = 0 };
        errdefer std.debug.print("waiting for {s} in {s}\n", .{ needle, self.buf[self.start..self.end] });
        while (true) {
            if (std.mem.findPos(u8, self.buf[0..self.end], self.start, needle)) |pos| {
                self.start = pos + needle.len;
                return;
            }
            if (self.end == self.buf.len) return error.ExcessShellOutput;
            try waitReadable(self.fd, &timeout);
            const n = c.read(self.fd, self.buf[self.end..].ptr, self.buf.len - self.end);
            if (n < 0 and c.__errno_location().* == c.EINTR) continue;
            if (n <= 0) return error.UnexpectedShellExit;
            self.end += @intCast(n);
        }
    }

    fn send(self: *const TestShell, command: []const u8) !void {
        try std.testing.expectEqual(@as(isize, @intCast(command.len)), c.write(self.fd, command.ptr, command.len));
    }
};

test "zsh restores user startup files, isolates descriptors, marks failed commands and reaps on close" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    try tmp.dir.createDir(io, "dot files", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "dot files/.zshenv", .data =
        \\[[ $ZDOTDIR == "$HOME/dot files" && ! -v UPDOWN_ZDOTDIR ]] && print -r -- ENV_RESTORED
        \\ZDOTDIR=$HOME
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\[[ ! -e /proc/$$/fd/$EXTRA_FD && ! -v WAYLAND_SOCKET && ! -v ZIG_PROGRESS &&
        \\   ! -v XDG_ACTIVATION_TOKEN && ! -v DESKTOP_STARTUP_ID && ! -v TERMCAP && $WAYLAND_DISPLAY == wayland-9 &&
        \\   ! -v VTE_VERSION && ! -v GHOSTTY_BIN_DIR && ! -v GHOSTTY_SHELL_FEATURES &&
        \\   ! -v LC_TERMINAL && ! -v LC_TERMINAL_VERSION && ! -v ITERM_SESSION_ID && ! -v ITERM_PROFILE &&
        \\   ! -v TERM_SESSION_ID && ! -v WT_SESSION && ! -v WT_PROFILE_ID && $LC_NUMERIC == C && $WSLENV == EDITOR &&
        \\   ! -v KITTY_INSTALLATION_DIR && ! -v KITTY_SHELL_INTEGRATION && ! -v KITTY_SI_RUN_COMMAND_AT_STARTUP &&
        \\   ! -v KITTY_WINDOW_ID && ! -v KITTY_PID && ! -v KITTY_LISTEN_ON && ! -v KITTY_PUBLIC_KEY &&
        \\   ! -v TMUX && ! -v TMUX_PANE && ! -v STY && ! -v WEZTERM_PANE && ! -v WEZTERM_UNIX_SOCKET &&
        \\   ! -v ZELLIJ && ! -v ZELLIJ_SESSION_NAME && ! -v ZELLIJ_SESSION_ID && ! -v ZELLIJ_PANE_ID &&
        \\   $ZELLIJ_SOCKET_DIR == /tmp/zj && ! -v ALACRITTY_WINDOW_ID && ! -v ALACRITTY_SOCKET &&
        \\   ! -v WINDOWID && ! -v XTERM_VERSION && ! -v XTERM_SHELL && ! -v XTERM_FILTER && ! -v XTERM_LOCALE &&
        \\   ! -v KONSOLE_VERSION && ! -v KONSOLE_PROFILE_NAME && ! -v KONSOLE_DBUS_SESSION &&
        \\   ! -v KONSOLE_DBUS_SERVICE && ! -v KONSOLE_DBUS_ACTIVATION_COOKIE && ! -v SHELL_SESSION_ID &&
        \\   ! -v INSIDE_EMACS && ! -v VIM_TERMINAL && ! -v COLORFGBG &&
        \\   $EDITOR == vim && $VIM_SERVERNAME == work && $NO_COLOR == 1 &&
        \\   $TMUX_TMPDIR == /tmp/mux && $DISPLAY == :5 &&
        \\   ! -v NOTIFY_SOCKET && ! -v WATCHDOG_PID && ! -v WATCHDOG_USEC && ! -v JOURNAL_STREAM &&
        \\   ! -v LISTEN_PID && ! -v LISTEN_PIDFDID && ! -v LISTEN_FDS && ! -v LISTEN_FDNAMES ]] && print -r -- FD_CLOSED
        \\print -r -- "startup:$TERM:$COLORTERM:$TERM_PROGRAM:${TERM_PROGRAM_VERSION-unset}:${GHOSTTY_RESOURCES_DIR-unset}:$COLUMNS:$LINES"
        \\theme() { PS1='theme%'; }
        \\precmd_functions=(theme)
    });
    const extra = c.fcntl(tmp.dir.handle, c.F_DUPFD, @as(c_int, 64));
    try std.testing.expect(extra >= 64);
    defer _ = c.close(extra);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const env: Environ = .{ .block = .{ .slice = &.{
        "SHELL=sh",                                               try testPath(),                                   "TERM=old",                             "COLORTERM=old",                        "TERM_PROGRAM=old",                          "TERM_PROGRAM_VERSION=old",
        "GHOSTTY_RESOURCES_DIR=old",                              "UPDOWN_ZDOTDIR=stale",                           "COLUMNS=9",                            "LINES=7",                              try a.printSentinel("HOME={s}", .{home}, 0), try a.printSentinel("TMPDIR={s}", .{home}, 0),
        try a.printSentinel("ZDOTDIR={s}/dot files", .{home}, 0), try a.printSentinel("EXTRA_FD={d}", .{extra}, 0), "WAYLAND_SOCKET=4",                     "ZIG_PROGRESS=5",                       "LISTEN_PID=42",                             "LISTEN_PIDFDID=88",
        "LISTEN_FDS=1",                                           "LISTEN_FDNAMES=socket",                          "XDG_ACTIVATION_TOKEN=launcher",        "DESKTOP_STARTUP_ID=launcher",          "WAYLAND_DISPLAY=wayland-9",                 "TERMCAP=xterm-256color:co#9:li#7:",
        "NOTIFY_SOCKET=@service",                                 "WATCHDOG_PID=42",                                "WATCHDOG_USEC=5000000",                "JOURNAL_STREAM=8:23",                  "VTE_VERSION=8000",                          "GHOSTTY_BIN_DIR=/usr/bin",
        "GHOSTTY_SHELL_FEATURES=ssh-env,title",                   "KITTY_INSTALLATION_DIR=/usr/lib/kitty",          "KITTY_SHELL_INTEGRATION=enabled",      "KITTY_SI_RUN_COMMAND_AT_STARTUP=echo", "KITTY_WINDOW_ID=1",                         "KITTY_PID=42",
        "KITTY_LISTEN_ON=fd:7",                                   "KITTY_PUBLIC_KEY=launcher",                      "TMUX=/tmp/mux,42,1",                   "TMUX_PANE=%1",                         "STY=42.pts-1",                              "TMUX_TMPDIR=/tmp/mux",
        "WEZTERM_PANE=2",                                         "WEZTERM_UNIX_SOCKET=/tmp/wezterm",               "DISPLAY=:5",                           "WINDOWID=123",                         "XTERM_VERSION=XTerm(400)",                  "XTERM_SHELL=/bin/sh",
        "XTERM_FILTER=/usr/bin/luit",                             "XTERM_LOCALE=C",                                 "KONSOLE_VERSION=250800",               "KONSOLE_PROFILE_NAME=old",             "KONSOLE_DBUS_SERVICE=:1.23",                "KONSOLE_DBUS_SESSION=/Sessions/1",
        "KONSOLE_DBUS_ACTIVATION_COOKIE=launcher",                "SHELL_SESSION_ID=old",                           "ZELLIJ=0",                             "ZELLIJ_SESSION_NAME=launcher",         "ZELLIJ_SESSION_ID=42",                      "ZELLIJ_PANE_ID=2",
        "INSIDE_EMACS=30.2,term:1.0",                             "VIM_TERMINAL=901",                               "COLORFGBG=15;0",                       "EDITOR=vim",                           "VIM_SERVERNAME=work",                       "NO_COLOR=1",
        "ZELLIJ_SOCKET_DIR=/tmp/zj",                              "ALACRITTY_WINDOW_ID=42",                         "ALACRITTY_SOCKET=/tmp/alacritty.sock", "LC_TERMINAL=iTerm2",                   "LC_TERMINAL_VERSION=3.5",                   "ITERM_SESSION_ID=remote",
        "ITERM_PROFILE=Default",                                  "TERM_SESSION_ID=remote",                         "WT_SESSION=launcher",                  "WT_PROFILE_ID=launcher",               "LC_NUMERIC=C",                              "WSLENV=EDITOR",
    } } };
    var pty = try spawnWithEnv(93, 25, env);
    const pid = pty.pid;
    const dir = session: {
        defer pty.deinit();
        var output: TestShell = .{ .fd = pty.fd };
        try output.until("ENV_RESTORED");
        try output.until("FD_CLOSED");
        try output.until("startup:xterm-256color:truecolor:updown-terminal:unset:unset:93:25");
        try output.until("\x1b]133;A\x07theme%\x1b]133;B\x07");
        try std.testing.expectEqual(pid, c.tcgetpgrp(pty.fd));
        try std.testing.expectEqual(pid, c.tcgetsid(pty.fd));
        try std.testing.expect(c.fcntl(pty.fd, c.F_GETFL) & c.O_NONBLOCK != 0);
        try std.testing.expect(c.fcntl(pty.fd, c.F_GETFD) & c.FD_CLOEXEC != 0);
        try output.send("print -r -- $TERM_PROGRAM; false\r");
        try output.until("\x1b]133;C\x07");
        try output.until("updown-terminal");
        try output.until("\x1b]133;D;1\x07");
        try output.until("\x1b]133;A\x07theme%\x1b]133;B\x07");
        try pty.resize(5000, 40, 14, 20);
        var size: c.struct_winsize = undefined;
        try std.testing.expectEqual(0, c.ioctl(pty.fd, c.TIOCGWINSZ, &size));
        try std.testing.expectEqual(5000, size.ws_col);
        try std.testing.expectEqual(40, size.ws_row);
        try std.testing.expectEqual(65535, size.ws_xpixel);
        try std.testing.expectEqual(800, size.ws_ypixel);
        break :session try a.dupeSentinel(u8, pty.zsh.?.dir(), 0);
    };
    try std.testing.expect(c.waitpid(pid, null, c.WNOHANG) < 0 and c.__errno_location().* == c.ECHILD);
    try std.testing.expect(c.access(dir.ptr, c.F_OK) < 0 and c.__errno_location().* == c.ENOENT);
}

test "zsh parses its wrapper independently of startup aliases and keeps hook state out of commands" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const home_var = try alloc.printSentinel("HOME={s}", .{home}, 0);
    defer alloc.free(home_var);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\unsetopt globalrcs
        \\ZDOTDIR=$HOME
        \\setopt allexport nounset
        \\alias always='PS1=aliased'
        \\alias if='print bad'
        \\[[ -v DISABLE ]] && unsetopt aliases
        \\alias '[[=print bad'
        \\return 23
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\print -r -- "entry:$?:${(j:,:)pipestatus}"
        \\unalias '[['
        \\PS1=unalias
        \\[[ -o aliases ]] && always
    });
    for ([_]bool{ true, false }) |enabled| {
        const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, if (enabled) "ENABLE=1" else "DISABLE=1" } } };
        var pty = try spawnWithEnv(80, 24, env);
        defer pty.deinit();
        var output: TestShell = .{ .fd = pty.fd };
        try output.until("entry:23:23");
        try output.until(if (enabled) "\x1b]133;A\x07aliased\x1b]133;B\x07" else "\x1b]133;A\x07unalias\x1b]133;B\x07");
        try output.send("[[ -o allexport && $ZDOTDIR == $HOME ]] && sh -c 'test -z \"${_updown_state+set}${ZDOTDIR+set}\"'\r");
        try output.until("\x1b]133;C\x07");
        try output.until("\x1b]133;D;0\x07");
    }
}

test "zsh keeps an unexported prompt private and an unset PS1 distinct from PROMPT" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\PS1='private>'
        \\setopt allexport nounset
        \\preexec() {
        \\    if [[ -v part ]]; then sh -c 'printf "hook:%s\n" "${_updown_expanded-unset}"'; fi
        \\}
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    // Exercise both the first decoration and the cached format.
    for (0..2) |_| {
        try output.until("\x1b]133;A\x07private>\x1b]133;B\x07");
        try output.send("[[ -o allexport && ${(t)PS1} != *export* && $PS1 == private\\> ]]\r");
        try output.until("\x1b]133;D;0\x07");
    }
    // Consume the last cached prompt and the command's echo before
    // looking for the new prompt: both contain text matched below.
    try output.until("\x1b]133;A\x07private>\x1b]133;B\x07");
    try output.send("unset PS1; PROMPT='alternate>'\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("alternate>");
    try output.send("[[ ! -v PS1 && $PROMPT == alternate\\> ]]\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("alternate>");
    try output.send("PROMPT=$'%{\\e]133;A;cl=line\\a%}native>%{\\e]133;B\\a%}'\r");
    try output.until("\x1b]133;D;0\x07");
    const native = output.start;
    try output.until("\x1b]133;A;cl=line\x07native>\x1b]133;B\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[native..output.start], "\x1b]133;A\x07") == null);
    try output.send("PS1='restored>'\r");
    try output.until("\x1b]133;A\x07restored>\x1b]133;B\x07");
    try output.send("setopt promptsubst; part=live; PS1='$part>'\r");
    try output.until("\x1b]133;A\x07live>\x1b]133;B\x07");
    try output.send("sh -c 'test -z \"${_updown_expanded+set}\"'\r");
    try output.until("hook:unset\r\n");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
}

test "zsh preserves the raw prompt when PS1 expands with case or width attributes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "PS1='plain>'" });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07plain>\x1b]133;B\x07");
    // The expansion still matches the cache, but ZLE uses the new spelling.
    try output.send("typeset -l PS1='PLAIN>'\r");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("PLAIN>");
    try output.send("[[ $PS1 == 'plain>' && $PROMPT == 'PLAIN>' ]] && typeset +l PS1\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07PLAIN>\x1b]133;B\x07");
    try output.send("typeset -L3 PS1='longer>'\r");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("longer>");
    try output.send("[[ $PS1 == lon && $PROMPT == 'longer>' ]]\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
}

test "zsh loads the user rc with POSIX_BUILTINS enabled in the environment file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs; setopt posixbuiltins" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "[[ -o posixbuiltins ]] && PS1='posix>'" });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07posix>\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
}

test "zsh without a startup directory preserves status under nounset" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\unsetopt globalrcs
        \\setopt nounset
        \\unset HOME
        \\PS1='nohome:%?>'
        \\return 41
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07nohome:41>\x1b]133;B\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[0..output.start], "parameter not set") == null);
}

test "zsh enabling PRIVILEGED in its environment file retains ZDOTDIR and command status" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\unsetopt globalrcs
        \\ZDOTDIR=$HOME
        \\setopt privileged
        \\PS1='env:%?>'
        \\return 23
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "exit 19" });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07env:23>\x1b]133;B\x07");
    try output.send("[[ -o privileged && $ZDOTDIR == $HOME && ! -v _updown_user_dir ]]\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07env:0>\x1b]133;B\x07");
}

test "a readonly ZDOTDIR keeps native rc loading and command markers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dot files", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\unsetopt globalrcs
        \\readonly ZDOTDIR="$HOME/dot files"
        \\return 17
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "dot files/.zshrc", .data =
        \\print -r -- "entry:$?:${(j:,:)pipestatus}"
        \\setopt nounset
        \\PS2='more>'
        \\preexec() { print -r -- "named:$PS1"; }
        \\filter() {
        \\    if [[ $1 == *$'drop\nline'* ]]; then
        \\        print -r -- "filtered:$PS1"
        \\        return 1
        \\    fi
        \\}
        \\zshaddhistory_functions=(filter)
        \\[[ $ZDOTDIR == "$HOME/dot files" && ! -v _updown_dir ]] && PS1='readonly:%?>'
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("entry:17:17");
    try output.until("\x1b]133;A\x07readonly:0>\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07readonly:1>\x1b]133;B\x07");
    // These hooks arrived after the integration, in the native .zshrc.
    // Neither the history filter nor the named hook should see a wrapper.
    const start = output.start;
    try output.send("print -r -- 'drop\r");
    try output.until("more>");
    try output.send("line'; false\r");
    try output.until("filtered:readonly:%?>\r\nnamed:readonly:%?>\r\n");
    try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;") == null);
    try output.until("\x1b]133;C\x07drop\r\nline\r\n");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07readonly:1>\x1b]133;B\x07");
    try output.send("print -r -- history:$HISTCMD\r");
    try output.until("\x1b]133;C\x07history:2\r\n");
}

test "a second zsh finishing startup after the first closes still loads its own rc" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home_var = try a.printSentinel("HOME={s}", .{home}, 0);
    const temp = try a.printSentinel("TMPDIR={s}/", .{home}, 0);
    const dot = try a.printSentinel("ZDOTDIR={s}/second", .{home}, 0);
    try tmp.dir.createDir(io, "second", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "PS1='first>'" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second/.zshenv", .data =
        \\print -r -- WAITING_FOR_INPUT
        \\read -r gate
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "second/.zshrc", .data =
        \\[[ $gate == go && $ZDOTDIR == "$HOME/second" ]] && PS1='second>'
    });
    const first_env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, temp } } };
    const second_env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, temp, dot } } };
    const dir = session: {
        var second: Pty = undefined;
        var output: TestShell = undefined;
        {
            var first = try spawnWithEnv(80, 24, first_env);
            defer first.deinit();
            output = .{ .fd = first.fd };
            try output.until("\x1b]133;A\x07first>\x1b]133;B\x07");
            second = try spawnWithEnv(80, 24, second_env);
            errdefer second.deinit();
            try std.testing.expectEqualStrings(first.zsh.?.dir(), second.zsh.?.dir());
            output = .{ .fd = second.fd };
            try output.until("WAITING_FOR_INPUT");
        }
        defer second.deinit();
        try output.send("go\r");
        try output.until("\x1b]133;A\x07second>\x1b]133;B\x07");
        break :session try a.dupeSentinel(u8, second.zsh.?.dir(), 0);
    };
    try std.testing.expect(c.access(dir.ptr, c.F_OK) < 0 and c.__errno_location().* == c.ENOENT);
}

test "replacing an active zsh integration directory neither redirects startup nor removes the replacement" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home_var = try a.printSentinel("HOME={s}", .{home}, 0);
    const temp = try a.printSentinel("TMPDIR={s}", .{home}, 0);
    const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, temp } } };
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "PS1='restored>'" });
    const replacement = moved: {
        const files = try Zsh.init(a, home);
        defer files.deinit();
        const name = try a.dupe(u8, std.fs.path.basename(files.dir()));
        try tmp.dir.rename(name, tmp.dir, "moved", io);
        try tmp.dir.createDir(io, name, .default_dir);
        var pty = try spawnWithEnv(80, 24, env);
        defer pty.deinit();
        var output: TestShell = .{ .fd = pty.fd };
        try output.until("\x1b]133;A\x07restored>\x1b]133;B\x07");
        break :moved name;
    };
    try tmp.dir.access(io, replacement, .{});
}

test "a same-size replacement rc is not sourced or deleted with the old zsh generation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home_var = try a.printSentinel("HOME={s}", .{home}, 0);
    const temp = try a.printSentinel("TMPDIR={s}", .{home}, 0);
    const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, temp } } };
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "PS1='original>'" });
    const replacement = session: {
        const files = try Zsh.init(a, home);
        defer files.deinit();
        const rc = try std.fs.path.join(a, &.{ std.fs.path.basename(files.dir()), ".zshrc" });
        var other: [@embedFile("zshrc").len]u8 = @splat(' ');
        @memcpy(other[0..7], "exit 42");
        try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = &other });
        try tmp.dir.rename("other", tmp.dir, rc, io);
        var pty = try spawnWithEnv(80, 24, env);
        defer pty.deinit();
        var output: TestShell = .{ .fd = pty.fd };
        try output.until("\x1b]133;A\x07original>\x1b]133;B\x07");
        break :session rc;
    };
    try tmp.dir.access(io, replacement, .{});
}

test "compiled startup files cannot shadow a shared zsh wrapper" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home_var = try a.printSentinel("HOME={s}", .{home}, 0);
    const temp = try a.printSentinel("TMPDIR={s}", .{home}, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "PS1='clean>'" });
    const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, temp } } };
    const shadow = session: {
        var first = try spawnWithEnv(80, 24, env);
        defer first.deinit();
        var output: TestShell = .{ .fd = first.fd };
        try output.until("\x1b]133;A\x07clean>\x1b]133;B\x07");
        const file = try std.fs.path.joinZ(a, &.{ first.zsh.?.dir(), ".zshrc.zwc" });
        try output.send("cd \"$HOME\"/updown-* && zcompile .zshrc.zwc \"$HOME/.zshrc\"\r");
        try output.until("\x1b]133;D;0\x07");
        var second = try spawnWithEnv(80, 24, env);
        defer second.deinit();
        output = .{ .fd = second.fd };
        try output.until("\x1b]133;A\x07clean>\x1b]133;B\x07");
        break :session file;
    };
    try std.testing.expectEqual(0, c.access(shadow.ptr, c.F_OK));
}

test "a zsh directory that lost its privacy is retired even when both wrappers are intact" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(home);
    const old = try Zsh.init(alloc, home);
    defer old.deinit();
    try std.testing.expectEqual(0, linux.fchmodat2(old.fd, "", 0o755, linux.AT.EMPTY_PATH));
    const fresh = try Zsh.init(alloc, home);
    defer fresh.deinit();
    try std.testing.expect(!std.mem.eql(u8, old.dir(), fresh.dir()));
}

test "a truncated wrapper is replaced once and releases independently of its successor" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var changed: [:0]const u8 = undefined;
    const fresh = generation: {
        const old = try Zsh.init(a, home);
        defer old.deinit();
        const other = try Zsh.init(a, home);
        defer other.deinit();
        changed = try std.fs.path.joinZ(a, &.{ old.dir(), ".zshrc" });
        try std.testing.expectEqual(0, c.truncate(changed.ptr, 0));
        const replacement = try Zsh.init(a, home);
        errdefer replacement.deinit();
        const concurrent = try Zsh.init(a, home);
        defer concurrent.deinit();
        try std.testing.expect(!std.mem.eql(u8, old.dir(), replacement.dir()));
        try std.testing.expectEqualStrings(replacement.dir(), concurrent.dir());
        break :generation replacement;
    };
    defer fresh.deinit();
    try std.testing.expectEqual(0, c.access(changed.ptr, c.F_OK));
    const later = try Zsh.init(a, home);
    defer later.deinit();
    try std.testing.expectEqualStrings(fresh.dir(), later.dir());
}

test "zsh loads compiled-only startup files and marks prompts without the options parameter" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/.zshrc", .data =
        \\zmodload -F zsh/parameter -p:options || exit 20
        \\setopt nounset
        \\PS1='compiled%%>'
        \\zle-line-finish() {
        \\    # A widget can rerun the final prompt hook before changing PS1.
        \\    "$precmd_functions[-1]"
        \\    if [[ $PS1 == *compiled* ]]; then
        \\        PS1=${PS1/compiled/edited}
        \\    else
        \\        PS1=${PS1/edited/replayed}
        \\        "$precmd_functions[-1]"
        \\    fi
        \\}
        \\zle -N zle-line-finish
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\zcompile "$HOME/.zshrc.zwc" "$HOME/src/.zshrc" || exit 21
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07compiled%>\x1b]133;B\x07");
    try output.send("print -r -- \"clean:$PS1\"\r");
    try output.until("clean:edited%%>");
    try output.until("\x1b]133;A\x07edited%>\x1b]133;B\x07");
    try output.send("print -r -- \"clean:$PS1\"\r");
    try output.until("clean:replayed%%>");
    try output.until("\x1b]133;A\x07replayed%>\x1b]133;B\x07");
    try output.send("exit 13\r");
    try output.until("\x1b]133;D;13\x07");
}

test "zsh guards dynamic percent endings and tracks the first prompt of a late theme" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt promptsubst nounset
        \\suffix='10%'
        \\PS1='load:$suffix'
        \\late() { PS1='late:%?>'; }
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07load:10%\x1b]133;B\x07");
    try output.send("suffix='20%%'\r");
    try output.until("\x1b]133;A\x07load:20%\x1b]133;B\x07");
    try output.send("suffix='30%%%'\r");
    try output.until("\x1b]133;A\x07load:30%%\x1b]133;B\x07");
    try output.send("suffix='40%-2'\r");
    try output.until("\x1b]133;A\x07load:40%-2\x1b]133;B\x07");
    try output.send("PS1='static:%2%%3'\r");
    try output.until("\x1b]133;A\x07static:%%3\x1b]133;B\x07");
    try output.send("PS1='static:%%3'; suffix='30%%%'\r");
    try output.until("\x1b]133;A\x07static:%3\x1b]133;B\x07");
    try output.send("PS1=$'unit:\\x1f\\x1e%(?.ok.bad):$suffix'; false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07unit:\x1f\x1ebad:30%%\x1b]133;B\x07");
    try output.send("precmd_functions+=(late); false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("late:1>");
    try output.send("true\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07late:0>\x1b]133;B\x07");
    // A late plugin can also add the first preexec hook. It must see the
    // original partial-line mark both during and after the handoff.
    try output.send("before() { print -r -- before:${PROMPT_EOL_MARK-unset}; }; preexec_functions+=(before)\r");
    try output.until("\x1b]133;A\x07late:0>\x1b]133;B\x07");
    try output.send("printf first; false\r");
    try output.until("\x1b]133;C\x07before:unset\r\nfirst\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07late:1>\x1b]133;B\x07");
    try output.send("printf tail; false\r");
    try output.until("\x1b]133;C\x07before:unset\r\ntail\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07late:1>\x1b]133;B\x07");
    // A plugin moving the first callback to the end leaves our separate
    // partial-line callback too early. The tail must still precede padding.
    try output.send("preexec_functions=(\"${preexec_functions[@]:1}\" \"${preexec_functions[1]}\")\r");
    try output.until("\x1b]133;A\x07late:0>\x1b]133;B\x07");
    try output.send("printf rotated; false\r");
    try output.until("before:unset\r\n\x1b]133;C\x07rotated\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07late:1>\x1b]133;B\x07");
    // A theme may retain its prompt hooks but drop the preexec array.
    // The cached format must not leak OSC sequences into commands.
    try output.send("preexec_functions=()\r");
    try output.until("\x1b]133;D;0\x07");
    const plain = output.start;
    try output.until("late:0>");
    try output.send("print -r -- \"inside:$PS1\"\r");
    try output.until("inside:late:%?>\r\n");
    try std.testing.expect(std.mem.find(u8, output.buf[plain..output.start], "\x1b]133;") == null);
}

test "zsh does not reinsert markers after a theme replaces the hooks during precmd" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='initial:%?>'
        \\filter() { print -r -- "history:$PS1"; }
        \\zshaddhistory_functions=(filter)
        \\theme() { PS1='theme:%?>'; }
        \\replace() {
        \\    if [[ -v handoff ]]; then
        \\        preexec_functions=()
        \\        precmd_functions=(theme)
        \\        theme
        \\    fi
        \\}
        \\precmd_functions=(replace)
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07initial:0>\x1b]133;B\x07");
    try output.send("handoff=1; false\r");
    try output.until("history:initial:%?>\r\n");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
    const start = output.start;
    try output.until("theme:1>");
    try output.send("true\r");
    try output.until("history:theme:%?>\r\n");
    try output.until("theme:0>");
    try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;") == null);
}

test "replacing only precmd retires the partial-line marker before the next command" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='original>'
        \\PROMPT_EOL_MARK='end:%?'
        \\theme() { PS1='new:%?>'; }
        \\before() { print -r -- "hook:$PROMPT_EOL_MARK"; }
        \\preexec_functions=(before)
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07original>\x1b]133;B\x07");
    try output.send("precmd_functions=(theme); false\r");
    try output.until("\x1b]133;C\x07hook:end:%?\r\n\x1b]133;D;1\x07end:1");
    const start = output.start;
    try output.until("new:1>");
    for (0..2) |_| {
        try output.send("print -r -- \"body:$PROMPT_EOL_MARK\"\r");
        try output.until("hook:end:%?\r\nbody:end:%?\r\nend:0");
        try output.until("new:0>");
    }
    try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;") == null);
}

test "a theme retaining only the final precmd hook still closes each command before the next prompt" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='start>'
        \\theme() { PS1='theme:%?>'; }
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07start>\x1b]133;B\x07");
    for ([_][]const u8{
        "precmd_functions=(theme \"${precmd_functions[-1]}\"); false\r",
        "[[ ! -v PROMPT_EOL_MARK && $PS1 == 'theme:%?>' ]] && print -r -- clean; false\r",
    }, 0..) |command, i| {
        try output.send(command);
        try output.until("\x1b]133;C\x07");
        if (i != 0) try output.until("clean\r\n");
        const start = output.start;
        try output.until("\x1b]133;D;1\x07");
        try output.until("\x1b]133;A\x07theme:1>\x1b]133;B\x07");
        try std.testing.expectEqual(1, std.mem.count(u8, output.buf[start..output.start], "\x1b]133;D;"));
    }
}

test "zsh preserves widget substitutions and fences dynamic truncation with or without a trailing blank" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt promptsubst nounset
        \\part='first'
        \\other='%1<~<clip'
        \\PS1='label:$part '
        \\zle-line-finish() { PS1=${PS1/'label:$part'/'edit:$other'}; }
        \\zle -N zle-line-finish
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07label:first \x1b]133;B\x07");
    try output.send("print -r -- \"raw:$PS1\"; false\r");
    try output.until("raw:edit:$other \r\n");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07edit:~\x1b]133;B\x07");
    try output.send("PS1='label:$part'; other='20%'\r");
    try output.until("\x1b]133;A\x07label:first\x1b]133;B\x07");
    try output.send("print -r -- \"raw:$PS1\"; false\r");
    try output.until("raw:edit:$other\r\n");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07edit:20%\x1b]133;B\x07");
    try output.send("PS1='\"$part\":$other'\r");
    try output.until("\x1b]133;A\x07\"first\":20%\x1b]133;B\x07");
}

test "zsh expands dynamic separators once, ends truncation and restores ZLE edits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt promptsubst nounset
        \\count=0
        \\part=$'\x1f\x1e\x1d\x1c%(?.ok.bad):%1<~<text'
        \\PS1='orig!:$((++count)):$?:%?:$part'
        \\zle-line-finish() { PS1=${PS1/orig/edited}; }
        \\zle -N zle-line-finish
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07orig!:1:0:0:\x1f\x1e\x1d\x1cok:~\x1b]133;B\x07");
    try output.send("print -r -- \"raw:$PS1\"; false\r");
    try output.until("raw:edited!:$((++count)):$?:%?:$part\r\n");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07edited!:2:1:1:\x1f\x1e\x1d\x1cbad:~\x1b]133;B\x07");
    try output.send("part=$'\\x1fpercent:%2%%'\r");
    try output.until("\x1b]133;A\x07edited!:3:0:0:\x1fpercent:%%\x1b]133;B\x07");
    try output.send("unsetopt promptsubst\r");
    try output.until("\x1b]133;A\x07edited!:$((++count)):$?:0:$part\x1b]133;B\x07");
    try output.send("setopt promptsubst\r");
    try output.until("\x1b]133;A\x07edited!:4:0:0:\x1fpercent:%%\x1b]133;B\x07");
}

test "a vared widget replaying precmd does not finish its enclosing command" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\PS1='outer:%?>'
        \\WIDGET=user
        \\replay() {
        \\    local hook
        \\    for hook in "${precmd_functions[@]}"; do "$hook"; done
        \\}
        \\zle -N replay
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07outer:0>\x1b]133;B\x07");
    try output.send("vared -i replay -p 'nested>' -c answer; print -r -- \"$answer:$PS1\"; false\r");
    try output.until("\x1b]133;C\x07");
    const start = output.start;
    try output.until("nested>");
    try output.send("answer\r");
    try output.until("answer:outer:%?>");
    try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;") == null);
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07outer:1>\x1b]133;B\x07");
    try output.send("replay; print -r -- \"still:$PS1\"; false\r");
    try output.until("\x1b]133;C\x07");
    const replay = output.start;
    try output.until("still:outer:%?>");
    try std.testing.expect(std.mem.find(u8, output.buf[replay..output.start], "\x1b]133;") == null);
    try output.until("\x1b]133;D;1\x07");
}

test "zsh hook replays from preexec and commands cannot duplicate or finish a command" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='replay:%?>'
        \\refresh() {
        \\    local hook
        \\    for hook in "${precmd_functions[@]}"; do "$hook"; done
        \\    print -r -- "refresh:$PS1"
        \\}
        \\preexec_functions=(refresh)
        \\forward() {
        \\    local hook
        \\    for hook in "${preexec_functions[@]}"; do "$hook" inner inner inner; done
        \\}
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07replay:0>\x1b]133;B\x07");
    try output.send("forward; printf tail; false\r");
    try output.until("\x1b]133;C\x07");
    const start = output.start;
    try output.until("refresh:replay:%?>\r\nrefresh:replay:%?>\r\ntail\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07replay:1>\x1b]133;B\x07");
    const body = output.buf[start..output.start];
    try std.testing.expect(std.mem.find(u8, body, "\x1b]133;C") == null);
    try std.testing.expectEqual(1, std.mem.count(u8, body, "\x1b]133;D;"));
}

test "zsh excludes partial-line indicators from command output without losing status or suffix edits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='partial:%?>'
        \\alias freeze='readonly PROMPT_EOL_MARK'
        \\inspect() { print -r -- "before:${PROMPT_EOL_MARK-unset}"; }
        \\preexec_functions=(inspect)
        \\check_suffix() { print -r -- "suffix:${PROMPT_EOL_MARK-unset}"; }
        \\precmd_functions=(check_suffix)
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07partial:0>\x1b]133;B\x07");
    try output.send("print -r -- \"seen:${PROMPT_EOL_MARK-unset}\"; false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("seen:unset\r\n");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07partial:1>\x1b]133;B\x07");
    try output.send("printf tail; false\r");
    try output.until("before:unset\r\n");
    try output.until("tail\x1b]133;D;1\x07");
    const after = output.start;
    try output.until("suffix:unset");
    try output.until("\x1b]133;A\x07partial:1>\x1b]133;B\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[after..output.start], "\x1b]133;D;") == null);
    try output.send("PROMPT_EOL_MARK='end:%?'; false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("suffix:end:%?");
    try output.until("\x1b]133;B\x07");
    // A deferred plugin joins after the first prompt. Its preexec must
    // still see the real mark, even once partial-line handling resumes.
    try output.send("late() { print -r -- late:$PROMPT_EOL_MARK; }; preexec_functions+=(late)\r");
    try output.until("\x1b]133;B\x07");
    try output.send("printf first; false\r");
    try output.until("before:end:%?\r\nlate:end:%?\r\nfirst\x1b]133;D;1\x07end:1");
    try output.until("\x1b]133;B\x07");
    try output.send("printf custom\r");
    try output.until("before:end:%?\r\nlate:end:%?\r\n");
    try output.until("custom\x1b]133;D;0\x07end:0");
    try output.until("suffix:end:%?");
    try output.until("\x1b]133;B\x07");
    try output.send("unsetopt promptsp; false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("suffix:end:%?");
    try output.until("\x1b]133;A\x07partial:1>\x1b]133;B\x07");
    try output.send("setopt promptsp\r");
    try output.until("\x1b]133;B\x07");
    try output.send("freeze\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("suffix:end:%?");
    try output.until("\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("suffix:end:%?");
    try output.until("\x1b]133;A\x07partial:1>\x1b]133;B\x07");
}

test "zsh restores the prompt before named hooks without overriding history filters" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='named:%?>'
        \\preexec() { print -r -- "exec:$PS1"; }
        \\precmd() { print -r -- "cmd:$?:$PS1"; }
        \\filter() { [[ $1 != *omit* ]]; }
        \\zshaddhistory_functions=(filter)
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07named:0>\x1b]133;B\x07");
    try output.send(": omit; false\r");
    try output.until("exec:named:%?>\r\n");
    try output.until("\x1b]133;C\x07");
    // The user’s named precmd runs before our precmd_functions entry.
    try output.until("cmd:1:named:%?>\r\n");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07named:1>\x1b]133;B\x07");
    const blank = output.start;
    try output.send("\r");
    try output.until("cmd:1:named:%?>\r\n");
    try output.until("\x1b]133;A\x07named:1>\x1b]133;B\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[blank..output.start], "\x1b]133;C") == null);
    try output.send("print -r -- history:$HISTCMD\r");
    try output.until("\x1b]133;C\x07");
    try output.until("history:1\r\n");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07named:0>\x1b]133;B\x07");
    try output.send("late() { print -r -- late:$PS1; }; zshaddhistory_functions=(late \"${zshaddhistory_functions[@]}\")\r");
    try output.until("\x1b]133;A\x07named:0>\x1b]133;B\x07");
    const late = output.start;
    try output.send(": omit; false\r");
    try output.until("late:named:%?>\r\nexec:named:%?>\r\n");
    try std.testing.expect(std.mem.find(u8, output.buf[late..output.start], "\x1b]133;") == null);
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
}

test "zsh restores PS1 before deferred plugins prepended to either hook array" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt ksharrays nounset
        \\PS1='outer:%?>'
        \\inspect() { print -r -- "seen:$PS1"; }
    });
    for ([_]bool{ true, false }) |before_command| {
        var pty = try spawnTestZsh(tmp.dir);
        defer pty.deinit();
        var output: TestShell = .{ .fd = pty.fd };
        const prompt = "\x1b]133;A\x07outer:0>\x1b]133;B\x07";
        try output.until(prompt);
        try output.send(if (before_command)
            "preexec_functions=(inspect \"${preexec_functions[@]}\")\r"
        else
            "precmd_functions=(inspect \"${precmd_functions[@]}\")\r");
        try output.until(prompt);
        const start = output.start;
        try output.send(if (before_command) "false\r" else "\r");
        try output.until("seen:outer:%?>\r\n");
        try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;") == null);
        if (before_command) {
            try output.until("\x1b]133;C\x07");
            try output.until("\x1b]133;D;1\x07");
            try output.until("\x1b]133;A\x07outer:1>\x1b]133;B\x07");
        } else {
            try output.until(prompt);
            try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;C") == null);
        }
    }
}

test "zsh emits one status when a named or prepended precmd changes partial-line handling" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\PS1='option:%?>'
        \\precmd() {
        \\    if [[ -o promptsp ]]; then unsetopt promptsp; else setopt promptsp; fi
        \\}
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07option:0>\x1b]133;B\x07");
    for ([_][]const u8{
        "false\r",
        "unsetopt promptsp; false\r",
        "false\r",
        "functions -c precmd toggle; unfunction precmd; precmd_functions=(toggle \"${precmd_functions[@]}\"); false\r",
        "unsetopt promptsp; false\r",
        "false\r",
    }) |command| {
        try output.send(command);
        try output.until("\x1b]133;C\x07");
        try output.until("\x1b]133;D;1\x07");
        const start = output.start;
        try output.until("\x1b]133;A\x07option:1>\x1b]133;B\x07");
        try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;D;") == null);
    }
}

test "locked zsh arrays never authorize replacing a hidden or disabled user hook" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const home_var = try alloc.printSentinel("HOME={s}", .{home}, 0);
    defer alloc.free(home_var);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\typeset -ar precmd_functions=()
        \\PS1='user:%?>'
        \\precmd() { print -r -- "named:$?"; }
        \\if [[ -v DISABLE ]]; then
        \\    disable -f precmd
        \\else
        \\    zmodload -F zsh/parameter -p:functions || exit 20
        \\fi
    });
    for ([_]bool{ true, false }) |disabled| {
        const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, if (disabled) "DISABLE=1" else "HIDE=1" } } };
        var pty = try spawnWithEnv(80, 24, env);
        defer pty.deinit();
        var output: TestShell = .{ .fd = pty.fd };
        try output.until("user:0>");
        try output.send(if (disabled) "enable -f precmd; false\r" else "false\r");
        try output.until("named:1\r\n");
        try output.until("user:1>");
        try std.testing.expect(std.mem.find(u8, output.buf[0..output.start], "\x1b]133;") == null);
    }
}

test "a widget replaying precmd leaves a shell-supplied prompt intact" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\native=$'%{\e]133;A;cl=line\a%}native:%?>%{\e]133;B\a%}'
        \\PS1=$native
        \\zle-line-finish() {
        \\    if [[ $PS1 == *handoff* ]]; then
        \\        PS1=$native
        \\        if [[ $BUFFER == *direct* ]]; then
        \\            "$precmd_functions[-1]"
        \\            observed=$PS1
        \\            return
        \\        fi
        \\    fi
        \\    local hook
        \\    for hook in "${precmd_functions[@]}"; do "$hook"; done
        \\    observed=$PS1
        \\}
        \\zle -N zle-line-finish
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A;cl=line\x07native:0>\x1b]133;B\x07");
    try output.send("[[ $observed == \"$native\" && $PS1 == \"$native\" ]]\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A;cl=line\x07native:0>\x1b]133;B\x07");
    // A widget can replace our format entirely, retaining just the same
    // B marker, then replay either the entire chain or the final hook.
    for ([_][]const u8{ "all", "direct" }) |mode| {
        try output.send("PS1='handoff>'\r");
        try output.until("\x1b]133;A\x07handoff>\x1b]133;B\x07");
        try output.send(mode);
        try output.send("=1; [[ $observed == \"$native\" && $PS1 == \"$native\" ]]\r");
        try output.until("\x1b]133;D;0\x07");
        try output.until("\x1b]133;A;cl=line\x07native:0>\x1b]133;B\x07");
    }
    try output.send("native=$'%{\\e]133;P;k=i\\a%}primary:%?>%{\\e]133;I\\a%}'; PS1=$native; false\r");
    try output.until("\x1b]133;D;1\x07");
    const primary = output.start;
    try output.until("\x1b]133;P;k=i\x07primary:1>\x1b]133;I\x07");
    try output.send("[[ $observed == \"$native\" && $PS1 == \"$native\" ]]\r");
    try output.until("\x1b]133;D;0\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[primary..output.start], "\x1b]133;A") == null);
    try output.until("\x1b]133;P;k=i\x07primary:0>\x1b]133;I\x07");
    try output.send("PS1=$'%{\\e]133;P;k=s\\a%}secondary>%{\\e]133;B\\a%}'\r");
    try output.until("\x1b]133;A\x07\x1b]133;P;k=s\x07secondary>\x1b]133;B\x07\x1b]133;B\x07");
}

test "zsh keeps fresh and edited secondary markers separate from cached prompt wrappers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\PS1='plain>'
        \\secondary=$'%{\e]133;P;k=s\a%}inner%{\e]133;B\a%}tail>'
        \\zle-line-finish() { PS1=${PS1/inner/changed}; }
        \\zle -N zle-line-finish
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07plain>\x1b]133;B\x07");
    try output.send("PS1=$secondary\r");
    try output.until("\x1b]133;A\x07\x1b]133;P;k=s\x07inner\x1b]133;B\x07tail>\x1b]133;B\x07");
    try output.send("[[ $PS1 == \"${secondary/inner/changed}\" ]]\r");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07\x1b]133;P;k=s\x07changed\x1b]133;B\x07tail>\x1b]133;B\x07");
    // An invalid action cannot suppress the real prompt. When an option
    // repeats, the first value is the one the terminal actually uses.
    try output.send("PS1=$'%{\\e]133;AX\\a%}invalid>%{\\e]133;B\\a%}'\r");
    try output.until("\x1b]133;A\x07\x1b]133;AX\x07invalid>\x1b]133;B\x07\x1b]133;B\x07");
    try output.send("PS1=$'%{\\e]133;P;k=i;k=r\\a%}native>%{\\e]133;I\\a%}'\r");
    for (0..2) |i| {
        if (i != 0) try output.send("true\r");
        try output.until("\x1b]133;D;0\x07");
        const start = output.start;
        try output.until("\x1b]133;P;k=i;k=r\x07native>\x1b]133;I\x07");
        try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;A") == null);
    }
}

test "zsh respects locked hook arrays and shell-supplied prompt boundaries" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data = "unsetopt globalrcs" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt nounset
        \\typeset -ar preexec_functions=() precmd_functions=() zshexit_functions=()
        \\PS1='first>'
        \\native=$'%{\e]133;A;cl=line\a%}native:%?>%{\e]133;B\a%}'
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07first>\x1b]133;B\x07");
    try output.send("PS1=$native; false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
    const start = output.start;
    try output.until("\x1b]133;A;cl=line\x07native:1>\x1b]133;B\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;A\x07") == null);
    try output.send("[[ $PS1 == \"$native\" ]] && readonly PROMPT='held:%?>'\r");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("held:0>");
    const held = output.start;
    try output.send("exit 37\r");
    try output.until("\x1b]133;C\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[held..output.start], "\x1b]133;B") == null);
    try output.until("\x1b]133;D;37\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[0..output.start], "read-only variable") == null);
}

test "zsh preserves pipeline status and prompt ordering across theme changes and redirection" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\setopt promptsubst nounset shwordsplit
        \\bootstrap() {
        \\    PS1='first%%%'
        \\    precmd_functions=("${(@)precmd_functions:#bootstrap}" theme)
        \\}
        \\theme() {
        \\    state="status $?:${(j:,:)pipestatus}"
        \\    PS1='$state>'
        \\    print -r -- "precmd:$state"
        \\}
        \\before() { print -r -- "preexec:$PS1"; }
        \\precmd_functions=(bootstrap)
        \\preexec_functions=(before)
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07first%%\x1b]133;B\x07");
    try output.send("true | false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("preexec:first%%%");
    try output.until("\x1b]133;D;1\x07");
    try output.until("precmd:status 1:0,1");
    try output.until("\x1b]133;A\x07status 1:0,1>\x1b]133;B\x07");
    // A substitution can introduce truncation at expansion time. Its
    // replacement fills the full width, which also discards zero-width B.
    try output.send("theme() { PS1='clip:$part'; }; part='%1<~<text'\r");
    try output.until("preexec:$state>");
    try output.until("\x1b]133;A\x07clip:~\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("preexec:clip:$part");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07clip:~\x1b]133;B\x07");
    try output.send("exec >/dev/null\r");
    try output.until("\x1b]133;C\x07");
    try output.until("preexec:clip:$part");
    try output.until("\x1b]133;D;0\x07");
    try output.until("\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
}

test "zsh keeps glob characters in startup paths and expands cached prompts with live options and status" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "[dots]", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\ZDOTDIR="$HOME/[dots]"
        \\setopt globassign globsubst shwordsplit nounset
        \\unsetopt globalrcs
        \\return 23
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "[dots]/.zshrc", .data =
        \\print -r -- "rc-entry:$?:${(j:,:)pipestatus}"
        \\precmd() { print -r -- "theme-entry:$?:${(j:,:)pipestatus}"; }
        \\PS1='status:%?%%%'
        \\IFS=1
        \\return 19
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("rc-entry:23:23");
    try output.until("theme-entry:19:19");
    try output.until("\x1b]133;A\x07status:19%%\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07status:1%%\x1b]133;B\x07");
    const blank = output.start;
    try output.send("\r");
    try output.until("\x1b]133;A\x07status:1%%\x1b]133;B\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[blank..output.start], "\x1b]133;C") == null);
    try output.send("unsetopt promptpercent\r");
    try output.until("\x1b]133;A\x07status:%?%%%\x1b]133;B\x07");
    try output.send("setopt promptpercent\r");
    try output.until("\x1b]133;A\x07status:0%%\x1b]133;B\x07");
    const locked = output.start;
    try output.send("readonly PS1='locked:%?>'\r");
    try output.until("\x1b]133;A\x07");
    try output.until("locked:0>");
    try output.send("false\r");
    try output.until("\x1b]133;C\x07");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07");
    try output.until("locked:1>");
    try std.testing.expect(std.mem.find(u8, output.buf[locked..output.start], "read-only variable") == null);
    try output.send("exit 17\r");
    try output.until("\x1b]133;D;17\x07");
}

test "zsh keeps startup status without an rc and restores the outer prompt after a nested shell" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\unsetopt globalrcs
        \\if [[ -v NESTED ]]; then
        \\    [[ ! -v ZDOTDIR && ! -v UPDOWN_ZDOTDIR && ! -v _updown_status ]] && PS1='nested>'
        \\else
        \\    setopt nounset shwordsplit warnnestedvar
        \\    precmd() { print -r -- "env-entry:$?:${(j:,:)pipestatus}"; }
        \\    PS1='outer:%?>'
        \\    return 31
        \\fi
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("env-entry:31:31");
    try output.until("\x1b]133;A\x07outer:31>\x1b]133;B\x07");
    try output.send("NESTED=1 \"$SHELL\" -i\r");
    try output.until("\x1b]133;C\x07");
    const nested = output.start;
    try output.until("nested>");
    try output.send("exit 29\r");
    try output.until("\x1b]133;D;29\x07");
    try std.testing.expect(std.mem.find(u8, output.buf[nested..output.start], "\x1b]133;A") == null);
    try output.until("\x1b]133;A\x07outer:29>\x1b]133;B\x07");
    try output.send("false\r");
    try output.until("\x1b]133;D;1\x07");
    try output.until("\x1b]133;A\x07outer:1>\x1b]133;B\x07");
}

test "pidfd reports shell exit before the last slave closes without losing final output" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data =
        \\unsetopt promptpercent
        \\PS1='literal%%>'
        \\PS2='more>'
    });
    var pty = try spawnTestZsh(tmp.dir);
    defer pty.deinit();
    try std.testing.expect(c.fcntl(pty.pidfd, c.F_GETFD) & c.FD_CLOEXEC != 0);
    const slave = c.ioctl(pty.fd, linux.T.IOCGPTPEER, c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC);
    try std.testing.expect(slave >= 0);
    defer _ = c.close(slave);
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("\x1b]133;A\x07literal%%>\x1b]133;B\x07");
    try output.send("print -r -- 'tail\r");
    const start = output.start;
    try output.until("more>");
    try std.testing.expect(std.mem.find(u8, output.buf[start..output.start], "\x1b]133;") == null);
    try output.send("line'; exit 27\r");
    var timeout: linux.timespec = .{ .sec = 3, .nsec = 0 };
    try waitReadable(pty.pidfd, &timeout);
    try output.until("\x1b]133;C\x07");
    try output.until("tail\r\nline\r\n");
    try output.until("\x1b]133;D;27\x07");
    var byte: u8 = undefined;
    try std.testing.expect(c.read(pty.fd, &byte, 1) < 0 and c.__errno_location().* == c.EAGAIN);
}

test "fish loads user configuration and emits native OSC 133 command status" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const home_var = try alloc.printSentinel("HOME={s}", .{home}, 0);
    defer alloc.free(home_var);
    try tmp.dir.createDirPath(io, ".config/fish");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/fish/config.fish", .data =
        \\set -g fish_greeting
        \\if not set -q UPDOWN_ZDOTDIR; and test "$ZDOTDIR" = dots; and not status test-feature query-term
        \\    if not set -q MC_SID; and not set -q __mc_kitty_keyboard; and test "$GPG_TTY" = (tty)
        \\        echo FISH_ENVIRONMENT_RESTORED
        \\    end
        \\end
        \\function fish_prompt
        \\    printf 'custom-fish>'
        \\end
    });
    const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=fish", try testPath(), home_var, "fish_features=no-query-term,no-mark-prompt", "UPDOWN_ZDOTDIR=stale", "ZDOTDIR=dots", "MC_SID=42", "__mc_kitty_keyboard=1", "GPG_TTY=/dev/pts/old" } } };
    var pty = try spawnWithEnv(80, 24, env);
    defer pty.deinit();
    var output: TestShell = .{ .fd = pty.fd };
    try output.until("FISH_ENVIRONMENT_RESTORED");
    try output.until("\x1b]133;A");
    try output.until("custom-fish>");
    try output.until("\x1b]133;B");
    try output.send("echo $TERM_PROGRAM; false\r");
    try output.until("\x1b]133;C");
    try output.until("updown-terminal");
    try output.until("\x1b]133;D;1");
    try output.until("\x1b]133;A");
}

test "concurrent sessions isolate closed stdio, restore thread masks, unblock child signals and respect zsh NO_RCS" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home);
    const home_var = try alloc.printSentinel("HOME={s}", .{home}, 0);
    defer alloc.free(home_var);
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshenv", .data =
        \\[[ ! -v ZDOTDIR && ! -v UPDOWN_ZDOTDIR && -t 0 && -t 1 && -t 2 ]] && PS1='rcs-off:%?>'
        \\unsetopt rcs
        \\return 27
    });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zshrc", .data = "exit 23" });
    const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", try testPath(), home_var, "UPDOWN_ZDOTDIR=stale" } } };
    const Session = struct {
        fn run(inherited: Environ) !void {
            var saved: linux.sigset_t = undefined;
            var blocked = linux.sigemptyset();
            linux.sigaddset(&blocked, .PIPE);
            try std.testing.expectEqual(0, linux.sigprocmask(linux.SIG.BLOCK, &blocked, &saved));
            defer std.debug.assert(linux.sigprocmask(linux.SIG.SETMASK, &saved, null) == 0);
            var pty = try spawnWithEnv(80, 24, inherited);
            defer pty.deinit();
            try std.testing.expect(pty.fd >= 3 and pty.pidfd >= 3);
            var current: linux.sigset_t = undefined;
            try std.testing.expectEqual(0, linux.sigprocmask(linux.SIG.SETMASK, null, &current));
            var expected = saved;
            linux.sigaddset(&expected, .PIPE);
            try std.testing.expectEqual(expected, current);
            var output: TestShell = .{ .fd = pty.fd };
            try output.until("\x1b]133;A\x07rcs-off:27>\x1b]133;B\x07");
            var attrs: c.struct_termios = undefined;
            try std.testing.expectEqual(0, c.tcgetattr(pty.fd, &attrs));
            try std.testing.expect(attrs.c_iflag & c.IUTF8 != 0);
            try output.send("sh -c 'kill -PIPE $$; exit 42'\r");
            try output.until("\x1b]133;D;141\x07");
        }

        fn worker(inherited: Environ, result: *(anyerror!void)) void {
            // This thread models a desktop launcher with no stdio without
            // closing descriptors shared with the other session or runner.
            if (linux.close_range(0, 2, .{ .UNSHARE = true, .CLOEXEC = false }) != 0) {
                result.* = error.IsolateDescriptorsFailed;
                return;
            }
            // A restrictive umask must not prevent Zsh from reading either
            // startup wrapper. Keep this change private to the worker.
            if (linux.unshare(linux.CLONE.FS) != 0) {
                result.* = error.IsolateUmaskFailed;
                return;
            }
            _ = c.umask(0o777);
            result.* = run(inherited);
        }
    };
    var background: anyerror!void = undefined;
    const thread = try std.Thread.spawn(.{}, Session.worker, .{ env, &background });
    const foreground = Session.run(env);
    thread.join();
    try foreground;
    try background;
}

test "startup distinguishes missing shell from failed exec and removes temporary zsh files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const path = try alloc.printSentinel("PATH={s}", .{dir}, 0);
    defer alloc.free(path);
    const temp = try alloc.printSentinel("TMPDIR={s}", .{dir}, 0);
    defer alloc.free(temp);
    const env: Environ = .{ .block = .{ .slice = &.{ "SHELL=zsh", path, temp } } };
    const shell = try alloc.printSentinel("SHELL={s}/zsh", .{dir}, 0);
    defer alloc.free(shell);
    const explicit: Environ = .{ .block = .{ .slice = &.{ shell, temp } } };
    try std.testing.expectError(error.ShellNotFound, spawnWithEnv(80, 24, env));
    try std.testing.expectError(error.ShellNotFound, spawnWithEnv(80, 24, explicit));
    try tmp.dir.writeFile(io, .{ .sub_path = "zsh", .flags = .{ .permissions = .executable_file }, .data = "invalid executable format" });
    try std.testing.expectError(error.ShellExecFailed, spawnWithEnv(80, 24, env));
    try std.testing.expectError(error.ShellExecFailed, spawnWithEnv(80, 24, explicit));
    var entries = tmp.dir.iterate();
    while (try entries.next(io)) |entry| try std.testing.expectEqualStrings("zsh", entry.name);
}
