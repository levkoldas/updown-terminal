const std = @import("std");
const vt = @import("vt");
const c = @import("c");
const Wayland = @import("wayland.zig");
const Session = @import("session.zig");
const Input = @import("input.zig");
const Selection = @import("selection.zig");
const Terminal = @import("terminal.zig");
const Render = @import("render.zig");
const Config = @import("config.zig");
const Font = @import("font.zig");
const alloc = std.heap.c_allocator;
const io = vt.TinyIo.init.io();

const Window = struct {
    const ScrollTarget = enum { history, mouse, arrows };
    // Wayland wheel units are 1/120; continuous axes use 24.8 fixed
    // point divided by ten. Their least common denominator is 7680.
    const scroll_units = 7680;

    app: *App,
    bindings: *const Config.Bindings = &.{},
    platform: Wayland.Window = undefined,
    session: Session = undefined,
    render: Render = .{},
    // Keyboard focus starts at wl_keyboard.enter, not at surface creation.
    overlay: Render.Overlay = .{ .focused = false },
    suspended: bool = false,
    extent: ?Render.Extent = null,
    font_dirty: bool = false,
    configure: bool = false,
    close: bool = false,
    // Rendering can retire a stale highlight before the next copy key.
    // Remember the user's selection independently of its visible range.
    // Only a completed local click can be the first half of a double
    // click. A reported press may leave an older highlight visible.
    selection: enum { none, dragging, clicked, held } = .none,
    mouse_grab: std.bit_set.Static(4) = .empty,
    mouse_epoch: u64 = 0,
    scroll_epoch: u64 = 0,
    scroll_target: ScrollTarget = .history,
    scroll_mods: vt.input.KeyMods = .{},
    scroll_delta: i64 = 0,

    next_retired: ?*Window = null,

    fn destroy(self: *Window) void {
        if (!self.close) self.closeInput();
        self.render.deinit();
        self.platform.deinit();
        self.overlay.preedit.deinit(alloc);
        self.retire();
    }

    fn retire(self: *Window) void {
        // A slow WSI teardown can outlive even the shell's grace period.
        // Its final notification may already have been drained before
        // this window became eligible for collection.
        if (self.session.handoff.load(.acquire) != .detached) self.session.detach();
        if (self.session.ended.load(.acquire)) return self.release();
        self.next_retired = self.app.retired;
        self.app.retired = self;
    }

    fn release(self: *Window) void {
        self.session.deinit();
        alloc.destroy(self);
    }

    // Surface destruction can wait for WSI. A clipboard producer should
    // not stay blocked or keep filling a paste after either end closes.
    fn closeInput(self: *Window) void {
        self.close = true;
        self.app.platform.transfers.cancel(&self.platform);
    }

    // Only a draw can still borrow the grid after closeInput. Neither
    // another window's present nor our own GPU teardown needs scrollback.
    fn finishInput(self: *Window, drawing: bool) !void {
        const state = self.session.handoff.load(.acquire);
        if (!self.close) {
            if (state != .closed) return;
            self.closeInput();
        }
        if (drawing or state == .detached) return;
        if (state == .closed) if (self.session.failure) |err| {
            if (self.app.windows.items.len == 1) return err;
            std.log.err("Closing failed PTY: {t}", .{err});
        };
        self.session.detach();
    }

    fn requestClose(self: *Window) void {
        self.session.requestStop();
        self.closeInput();
        self.app.deadline = 0;
    }

    fn failPty(self: *Window, err: anyerror) !void {
        if (self.app.windows.items.len <= 1) return err;
        std.log.warn("Closing window after PTY error: {t}", .{err});
        self.requestClose();
    }

    // Wayland can discard an ungrabbed hover before mapping coordinates.
    // Button motion always reaches the grab/selection owner instead.
    fn wantsHover(data: *anyopaque, shift: bool) bool {
        const self: *Window = @ptrCast(@alignCast(data));
        if (self.close or self.session.input_closed.load(.acquire)) return false;
        const interest = self.session.inputInterest();
        return interest.hover and (!shift or interest.wheel == .mouse_shift);
    }

    fn handle(data: *anyopaque, event: Wayland.Event) !void {
        const self: *Window = @ptrCast(@alignCast(data));
        // Wayland dispatch precedes notifications in the same epoll batch.
        // Even local shortcuts must stop at shell exit, not after its last
        // read acquires the grid. An explicit close can cancel that read.
        if (self.close or (event != .close and self.session.input_closed.load(.acquire))) return;
        // A direct write has the same failure scope as a queued write.
        // Passing it to Wayland.fail would disconnect every other window.
        self.handleOpen(event) catch |err| switch (err) {
            error.WritePty => try self.failPty(err),
            else => return err,
        };
    }

    fn handleOpen(self: *Window, event: Wayland.Event) !void {
        switch (event) {
            .close => return self.requestClose(),
            .configure, .frame => {
                if (event == .configure) {
                    const size = event.configure;
                    self.extent = .{ .width = size.width, .height = size.height, .scale = size.scale };
                    self.configure = true;
                    // Suspended surfaces may not draw again until resume.
                    // Publish that edge now, not from a future frame, and
                    // keep ordinary configures off the grid lock.
                    if (self.suspended != self.platform.state.suspended) {
                        self.suspended = self.platform.state.suspended;
                        // A pointer can scroll an unfocused window. It won't
                        // get a keyboard leave when its workspace is hidden.
                        if (self.suspended) self.scroll_delta = 0;
                        try self.session.setVisible(!self.suspended);
                    }
                }
                self.session.frame_gate.store(.ready, .release);
                // Suspended surfaces and synchronized state-only configures
                // don't warrant an immediate scan of every window. A pending
                // scan or a busy worker's completion already covers this gate.
                if (self.app.deadline != 0 and self.app.worker.state.load(.acquire) == Worker.idle) {
                    if (self.frameAt()) |at| self.app.deadline = @min(self.app.deadline orelse at, at);
                }
                return;
            },
            else => {},
        }
        const s = &self.session;
        switch (event) {
            .pointer => |p| {
                if (p.action == .wheel) {
                    // Disabled alternate scrolling, X10 and Shift over a
                    // mouse TUI consume no steps. Don't queue a touchpad
                    // stream behind VT parsing just to drop its fraction.
                    const wheel = s.inputInterest().wheel;
                    if (wheel == .disabled or (wheel == .mouse and p.mods.shift)) {
                        self.scroll_delta = 0;
                        return;
                    }
                } else if (p.action == .motion and self.selection != .dragging) {
                    const interest = s.inputInterest();
                    if (p.button != 0 and (!interest.drag or !self.mouse_grab.isSet(p.button))) return;
                    // Only the display thread writes mouse reports. A render
                    // worker can resize the grid and invalidate last_cell;
                    // PTY mode changes arrive through the interest snapshot.
                    const worker = &self.app.worker;
                    if (!interest.motion_stale and (worker.state.load(.acquire) != Worker.drawing or worker.target != self)) {
                        const g = self.overlay.grid;
                        if (s.input.sameMotion(gridPointer(p, g), g.cw, g.ch)) return;
                    }
                }
                return self.pointer(p);
            },
            // Local shortcut releases must still retire the originating
            // keyboard's held key even when the PTY needs no release.
            .key => |key| {
                const k = key.input;
                if (k.text.len == 0 or k.action == .release) {
                    const interest = s.inputInterest();
                    const held = key.shortcuts;
                    // Kitty leaves the three shell recovery keys unpaired
                    // unless the host also enabled report-all.
                    const silent_release = k.action == .release and (!interest.releases or (!interest.modifiers and switch (k.sym) {
                        c.XKB_KEY_Return, c.XKB_KEY_ISO_Enter, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab, c.XKB_KEY_KP_Tab, c.XKB_KEY_BackSpace => true,
                        else => false,
                    }));
                    if (silent_release or (!interest.modifiers and isModifier(k))) {
                        // A silent modifier can outlive the program that
                        // ignored it. Pair it just like any other silent key,
                        // without taking the grid lock for unrelated key-ups.
                        if (k.action == .press) try held.append(alloc, .{ .code = k.code });
                        if (k.action == .release) _ = heldShortcut(held, k);
                        return;
                    }
                }
                return self.keyboard(k, key.shortcuts);
            },
            .preedit => |state| {
                // Only this thread changes the composition. Compare outside
                // the grid lock; keep the prefix on append and backspace.
                const text = &self.overlay.preedit;
                const common = @min(text.items.len, state.text.len);
                const keep = if (std.mem.eql(u8, text.items[0..common], state.text[0..common])) common else 0;
                const changed = keep != text.items.len or keep != state.text.len;
                if (!changed and std.meta.eql(self.overlay.preedit_cursor, state.cursor)) return;
                s.lock();
                defer s.unlock();
                if (changed) {
                    text.shrinkRetainingCapacity(keep);
                    try text.appendSlice(alloc, state.text[keep..]);
                }
                self.overlay.preedit_cursor = state.cursor;
                self.overlay.preedit_version += 1;
                self.redraw();
                return;
            },
            else => {},
        }
        s.lock();
        defer s.unlock();
        switch (event) {
            .focus => |in| {
                // Keyboard focus can leave during an implicit pointer grab.
                // Only the pointer's real or synthetic release ends the drag.
                if (!in) self.scroll_delta = 0;
                if (self.overlay.focused != in) {
                    self.overlay.focused = in;
                    self.redraw();
                }
                _ = try s.send(.{ .focus = in });
            },
            .paste => |bytes| if (try s.paste(bytes)) self.edit(),
            .commit => |bytes| if (try s.send(.{ .commit = bytes })) self.edit(),
            else => unreachable,
        }
    }

    // Input and capture both hold the grid lock. An edit before capture is
    // included in that frame; one after capture requests the next. Don't
    // override synchronized output or notify the already-running main loop.
    fn redraw(self: *Window) void {
        const pending = &self.session.pending;
        if (pending.load(.monotonic) >= 0) return;
        pending.store(0, .release);
        // Claim the pass under the same lock as the PTY publisher. A
        // synchronized start/end before we schedule mustn't wake the
        // eventfd for work the main thread already owes. Blocked gates
        // still belong to the compositor or the current draw.
        if (self.session.frame_gate.load(.monotonic) != .armed) return;
        self.session.frame_gate.store(.ready, .release);
        if (self.app.deadline != 0 and self.app.worker.state.load(.acquire) != Worker.drawing) self.app.deadline = 0;
    }

    fn frameAt(self: *Window) ?i64 {
        if (self.session.input_closed.load(.acquire)) return null;
        switch (self.session.frame_gate.load(.seq_cst)) {
            .blocked => return null,
            .ready => {
                // Never withhold the initial buffer. Once mapped, keep only
                // the latest configure while suspended, even if an old frame
                // callback arrives. Resume always delivers a new configure.
                if (self.render.extent != null and self.suspended) {
                    self.session.frame_gate.store(.blocked, .release);
                    return null;
                }
                // A resize always commits. Do not arm (and possibly spend
                // a PTY wake) for work already due on this scheduling pass.
                if (self.configure and !std.meta.eql(self.extent, self.render.extent)) return 0;
                const due = self.session.pending.load(.acquire);
                if (due == 0 or (due < 0 and (self.configure or self.font_dirty))) return 0;
                // Arm before sampling pending again. Either we see the PTY's
                // publication or it sees the arm and notifies the event loop.
                self.session.frame_gate.store(.armed, .seq_cst);
            },
            .armed => {},
        }
        const pending = self.session.pending.load(.seq_cst);
        // An armed configure is state-only: it still owes a commit, but
        // must wait for synchronized output just like font damage.
        if (pending >= 0) return pending;
        return if (self.configure or self.font_dirty) 0 else self.render.tick_at;
    }

    fn clearSelection(self: *Window, reason: enum { reset, lost }) void {
        self.selection = if (reason == .lost) .held else .none;
        if (self.overlay.selection != null) {
            self.overlay.selection = null;
            self.redraw();
        }
    }

    fn edit(self: *Window) void {
        self.clearSelection(.reset);
        const t = &self.session.terminal;
        // The prompt phase belongs to the primary grid. A full-screen
        // program started from an editor widget can be active in this phase.
        if (t.phase == .editing and !t.alternate() and !t.mouseTracking()) {
            self.scroll_delta = 0;
            if (t.offset != 0 or t.followed_block != 0) {
                t.scroll(-std.math.maxInt(i32));
                self.redraw();
            }
        }
    }

    fn historyPage(t: *const Terminal) struct { stride: u16, first: u64 } {
        // Reserve the pinned edit, footer and one overlap row. Only the
        // scalar row identity survives refreshing the borrowed projection.
        var pinned: u16 = 1;
        while (pinned < t.lines.items.len and t.lines.items[pinned].role == .prompt) pinned += 1;
        return .{
            .stride = @max(1, t.rows -| pinned -| 2),
            .first = if (pinned < t.lines.items.len) t.lines.items[pinned].id else 0,
        };
    }

    // The list belongs to the originating keyboard. A repeat can select a
    // different XKB level, but it cannot acquire a new local binding.
    fn heldShortcut(shortcuts: *std.ArrayList(Wayland.Shortcut), k: Wayland.Key) ?Wayland.Shortcut {
        for (shortcuts.items, 0..) |held, i| {
            if (held.code == k.code) return if (k.action == .repeat) held else shortcuts.swapRemove(i);
        }
        return null;
    }

    fn keyboard(self: *Window, k: Wayland.Key, shortcuts: *std.ArrayList(Wayland.Shortcut)) !void {
        const repeating = if (heldShortcut(shortcuts, k)) |held| switch (k.action) {
            .release => return,
            .repeat => if (held.navigation) true else return,
            .press => false,
        } else false;
        if (k.action == .repeat and !repeating and self.session.inputInterest().repeat_disabled) return;
        // A PTY press cannot turn into a shortcut mid-hold. Likewise a
        // release paired with a local press belongs to that keyboard even
        // if a reload changed the action while the key was held.
        const action = if (k.action == .press or repeating) self.bindings.lookup(k) else null;
        if (repeating and action == null) return;
        switch (action orelse .unbind) {
            .copy, .paste, .new_window, .reload_config => {
                try shortcuts.append(alloc, .{ .code = k.code });
                switch (action.?) {
                    .new_window => {
                        self.app.open_requests += 1;
                        self.app.deadline = 0;
                    },
                    .reload_config => self.app.requestReload(0),
                    .paste => if (!self.session.input_closed.load(.acquire)) try self.platform.paste(),
                    .copy => if (try self.copyText()) |bytes| try self.offer(bytes),
                    else => unreachable,
                }
                return;
            },
            else => {},
        }
        self.session.lock();
        defer self.session.unlock();
        const t = &self.session.terminal;
        if (action != null and !t.alternate() and !t.mouseTracking()) {
            const delta: i32 = switch (action.?) {
                .page_up, .page_down => blk: {
                    // Page Down can overlap the old bottom row only if
                    // the start of the viewport survived. A queued command
                    // can replace it and change the pinned height together.
                    const up = action == .page_up;
                    const refresh = t.captured_offset == null and t.blocks.len != 0;
                    const prior = if (refresh and !up and t.more) historyPage(t) else null;
                    if (refresh) try self.refreshProjection();
                    const current = historyPage(t);
                    var count = k.count;
                    var distance: u64 = 0;
                    if (prior) |old| if (old.first == current.first and count != 0) {
                        distance = old.stride;
                        count -= 1;
                    };
                    distance += @as(u64, current.stride) * count;
                    const page: i32 = @intCast(@min(std.math.maxInt(i32), distance));
                    break :blk if (up) -page else page;
                },
                .home => -std.math.maxInt(i32),
                .end => std.math.maxInt(i32),
                .toggle_follow => 0,
                else => unreachable,
            };
            if (action == .toggle_follow) {
                t.toggleFollow();
                self.redraw();
            } else try self.scroll(delta);
            // Keyboard navigation starts a new reading position. An old
            // wheel fraction must not nudge it on the next gesture.
            self.scroll_delta = 0;
            if (!repeating) try shortcuts.append(alloc, .{ .code = k.code, .navigation = delta != 0 });
            return;
        }
        if (repeating) return;
        if (!try self.session.sendRepeated(.{ .key = k }, k.count)) {
            // A press rejected behind a paste must not later spend the
            // reserved key-up credit, nor start repeating once space opens.
            // The same applies to a silent key if Kitty starts mid-hold.
            if (k.action == .press) try shortcuts.append(alloc, .{ .code = k.code });
            return;
        }
        // Kitty report-all sends modifier presses too. Starting a copy
        // chord must not discard the selection or jump back to the prompt.
        if (k.action != .release and !isModifier(k)) self.edit();
    }

    fn isModifier(k: Wayland.Key) bool {
        if (k.text.len != 0) return false;
        if (k.sym == c.XKB_KEY_ISO_Level3_Shift or k.sym == c.XKB_KEY_ISO_Level5_Shift) return true;
        const key = Input.physical(k);
        return key.modifier() or key == .caps_lock or key == .num_lock;
    }

    fn copyText(self: *Window) !?[]u8 {
        self.session.lock();
        defer self.session.unlock();
        const t = &self.session.terminal;
        // If a frame or drag already dropped the selection, cancel this
        // copy exactly as if the replacement were first detected here.
        if (self.selection != .none and self.overlay.selection == null) {
            self.selection = .none;
            return null;
        }
        try t.frameForCopy();
        if (self.overlay.selection) |s| {
            if (try s.text(t)) |text| return text;
            self.clearSelection(.reset);
            return null;
        }
        for (t.lines.items) |*line| {
            if (line.role == .output) return t.copyOutput(line.*);
        }
        return null;
    }

    fn offer(self: *Window, bytes: []u8) !void {
        if (bytes.len == 0) return alloc.free(bytes);
        self.platform.copy(bytes) catch |err| {
            alloc.free(bytes);
            switch (err) {
                error.NoWaylandDataDevice, error.NoInputSerial => std.log.warn("Clipboard unavailable: {t}", .{err}),
                else => return err,
            }
        };
    }

    fn refreshProjection(self: *Window) !void {
        const t = &self.session.terminal;
        if (t.captured_offset == t.offset) return;
        try t.frameForCopy();
        if (self.overlay.selection) |s| {
            if (s.resolve(t.lines.items) == null) self.clearSelection(.lost);
        }
    }

    fn scroll(self: *Window, delta: i32) !void {
        if (delta == 0) return;
        const t = &self.session.terminal;
        // A queued scroll may overshoot the oldest row; shrinking a multiline
        // prompt can also bring that boundary closer between frames. Only a
        // position within the last valid projection is known to fit. Home
        // already consumes the entire offset.
        const clamp_first = delta < 0 and @abs(delta) < t.offset and t.offset > (t.captured_offset orelse 0);
        // A live command can move both a paused reader's pin and the follow
        // position. In particular, resuming follow doesn't calculate the new
        // offset until projection. A relative step must start there even if
        // the compositor hasn't released the next frame yet.
        const moved = t.captured_offset == null and (t.followed_block != 0 or
            (t.phase == .running and (t.reading != null or (t.follow and !t.paused))));
        if (clamp_first or (moved and @abs(delta) != std.math.maxInt(i32))) try self.refreshProjection();
        // Even a boundary gesture cancels follow. Between D and A the last
        // command can still move when the new prompt changes height.
        if (t.captured_offset == t.offset and (if (delta > 0) !t.more else t.offset == 0)) {
            if (t.followed_block == 0 and (t.phase != .running or !t.follow or t.paused)) return;
            // Don't bank an overshoot against rows that arrive after pause.
            t.pauseFollow();
            return self.redraw();
        }
        // The bounded history fits in a signed delta. Don't accumulate
        // multiple End/wheel events beyond what a single Home can undo
        // while the renderer is still waiting for its next frame.
        const room = std.math.maxInt(i32) -| t.offset;
        t.scroll(if (delta > 0) @min(delta, @as(i32, @intCast(room))) else delta);
        self.redraw();
    }

    fn pointer(self: *Window, raw: Wayland.Pointer) !void {
        // A local button-up changes only main-thread gesture state. Even if
        // a TUI started reporting meanwhile, it never received this press.
        if (raw.action == .release and !self.mouse_grab.isSet(raw.button)) {
            if (raw.button == 1 and self.selection == .dragging) self.selection = .clicked;
            return;
        }
        var copied: ?[]u8 = null;
        {
            self.session.lock();
            defer self.session.unlock();
            try self.pointerLocked(raw, &copied);
        }
        // As with keyboard copy, advertise the snapshot outside the VT lock
        // but before Wayland retires the serial for this button event.
        if (copied) |bytes| try self.offer(bytes);
    }

    fn gridPointer(raw: Wayland.Pointer, grid: Render.Grid) Wayland.Pointer {
        var p = raw;
        p.x -= @floatFromInt(grid.left);
        p.y -= @floatFromInt(grid.top);
        return p;
    }

    fn pointerLocked(self: *Window, raw: Wayland.Pointer, copied: *?[]u8) !void {
        const t = &self.session.terminal;
        const g = self.overlay.grid;
        const epoch = t.mouseEpoch();
        if (epoch != self.mouse_epoch) {
            self.mouse_epoch = epoch;
            self.mouse_grab = .empty;
            self.scroll_delta = 0;
        }
        // Motion without a local drag has no effect outside a mouse TUI.
        if (raw.action == .motion and self.selection != .dragging and !t.mouseTracking()) return;
        const p = gridPointer(raw, g);
        const grabbed = p.button != 0 and self.mouse_grab.isSet(p.button);
        // XTSHIFTESCAPE opts into Shift clicks. Changing it during a
        // grab must not transfer a local drag or strand a reported press.
        const capture = !p.mods.shift or t.term.flags.mouse_shift_capture == .true;
        const tracking = t.mouseTracking() and switch (p.action) {
            .press, .wheel => capture,
            .motion => if (p.button == 0) capture else grabbed,
            .release => grabbed,
        };
        if (p.action == .release) self.mouse_grab.unset(p.button);
        if (p.action == .wheel) {
            // Shift overrides mouse reporting for local selection, not for
            // scrolling the hidden history underneath a pointer-driven UI.
            if (t.mouseTracking()) {
                // Non-reportable wheel fractions must not contribute to
                // a later step inside the grid or under another chord.
                const screen = Input.mouseSize(t, g.cw, g.ch).screen;
                if (!tracking or t.term.flags.mouse_event == .x10 or !Input.inGrid(p, screen.width, screen.height)) {
                    self.scroll_delta = 0;
                    return;
                }
                if (self.scroll_mods.shift != p.mods.shift or self.scroll_mods.ctrl != p.mods.ctrl or self.scroll_mods.alt != p.mods.alt) self.scroll_delta = 0;
                self.scroll_mods = p.mods;
            }
            const target: ScrollTarget = if (tracking) .mouse else if (t.alternate()) .arrows else .history;
            // A queued command can start without another key event. Its
            // live tail must not be paused by a fraction from the last one.
            const scroll_epoch = switch (target) {
                .history => if (t.blocks.frontPtr()) |block| block.id else 0,
                .arrows => t.scrollEpoch(),
                .mouse => epoch,
            };
            if (p.scroll_start or self.scroll_target != target or self.scroll_epoch != scroll_epoch or
                (self.scroll_delta < 0) != (p.dy < 0)) self.scroll_delta = 0;
            self.scroll_target = target;
            self.scroll_epoch = scroll_epoch;
            if (target == .arrows and !t.term.modes.get(.mouse_alternate_scroll)) return;
            const amount = p.dy * (if (target == .history) @as(f64, 3) else 1);
            const bounded = std.math.clamp(amount, -2147483647.0, 2147483647.0);
            const delta = self.scroll_delta + @as(i64, @intFromFloat(@round(bounded * scroll_units)));
            const steps: i32 = @intCast(@divTrunc(delta, scroll_units));
            self.scroll_delta = @rem(delta, scroll_units);
            if (steps == 0) return;
            switch (target) {
                .history => try self.scroll(steps),
                .mouse => _ = try self.session.sendRepeated(.{ .mouse = .{ .pointer = p, .cw = g.cw, .ch = g.ch } }, @abs(steps)),
                .arrows => _ = try self.session.sendRepeated(.{ .arrow = if (steps < 0) .arrow_up else .arrow_down }, @abs(steps)),
            }
            return;
        }
        if (tracking) {
            if (p.action == .press and p.button == 1 and self.selection == .clicked) self.selection = .held;
            const sent = try self.session.send(.{ .mouse = .{ .pointer = p, .cw = g.cw, .ch = g.ch } });
            if (sent and p.action == .press) self.mouse_grab.set(p.button);
            return;
        }
        if (p.action == .release or p.button != 1) return;
        if (p.action == .motion) {
            if (self.selection != .dragging) return;
            if (self.overlay.selection == null) return self.clearSelection(.lost);
            try self.refreshProjection();
        } else {
            if (!Input.inGrid(p, @as(u32, t.cols) * g.cw, @as(u32, t.rows) * g.ch)) return self.clearSelection(.reset);
            try t.frameForCopy();
        }
        const lines = t.lines.items;
        const row: usize = @intFromFloat(@max(0, p.y) / @as(f64, @floatFromInt(g.ch)));
        const col: u16 = if (p.y < 0) 0 else if (row >= lines.len) t.cols - 1 else @intFromFloat(@min(@as(f64, @floatFromInt(t.cols - 1)), @max(0, p.x) / @as(f64, @floatFromInt(g.cw))));
        if (p.action == .press) {
            if (row >= lines.len or lines[row].role == .divider) return self.clearSelection(.reset);
            const line = &lines[row];
            // Wayland counts clicks by position and time, not by content.
            // A new output under the same pixels is a new gesture.
            if (p.clicks == 2 and self.selection == .clicked and line.role == .output) {
                if (self.overlay.selection) |s| {
                    if (s.anchor.id == line.id and s.resolve(lines) != null) {
                        self.clearSelection(.reset);
                        copied.* = try t.copyOutput(line.*);
                        return;
                    }
                }
            }
            // A click without a subsequent motion is still resolved on
            // every repaint. Seed both row hints at the known position.
            var selection = Selection.start(line.*, col);
            selection.anchor.hint = @intCast(row);
            selection.focus.hint = @intCast(row);
            self.overlay.selection = selection;
            self.selection = .dragging;
            self.redraw();
        } else if (self.overlay.selection) |*s| {
            const id = s.focus.id;
            const last = s.focus.col;
            s.extend(lines, @min(row, lines.len - 1), col);
            if (s.focus.id != id or s.focus.col != last) self.redraw();
        }
    }
};

// A capacity-one mailbox: queued work is a request to snapshot the latest
// grid, never a queue of stale frames. The main thread owns every Wayland
// callback and only reclaims windows after the worker hands ownership back.
const Worker = struct {
    const idle = 0;
    const drawing = 1;
    const complete = 2;
    const shutdown = 3;
    const starting = 4;
    state: std.atomic.Value(u32) = .init(starting),
    thread: std.Thread = undefined,
    target: *Window = undefined,
    // Null dispatches renderer teardown. Snapshot the job here; a close
    // received during a draw cannot change the worker's current operation.
    extent: ?Render.Extent = undefined,
    configure: bool = undefined,
    result: anyerror!void = undefined,

    // Fontconfig discovery and Vulkan device creation are independent.
    // Use the existing render thread, not another transient startup thread.
    fn start(self: *Worker, app: *App) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{ self, app });
        errdefer self.stop();
        const gpu = app.shared.gpu.init(app.platform.display, app.windows.items[0].platform.surface);
        while (self.state.load(.acquire) == starting) io.futexWaitUncancelable(u32, &self.state.raw, starting);
        if (gpu) |_| {
            errdefer app.shared.gpu.deinit();
            try self.result;
        } else |err| {
            if (self.result) |_| app.shared.font.deinit() else |failure| std.log.err("Font initialization: {t}", .{failure});
            return err;
        }
    }

    fn run(self: *Worker, app: *App) void {
        const settings = &app.config.settings;
        self.result = app.shared.font.initConfigured(settings.font_family, settings.font_ligatures);
        self.state.store(idle, .release);
        io.futexWake(u32, &self.state.raw, 1);
        while (true) {
            const state = self.state.load(.acquire);
            if (state == shutdown) return;
            if (state != drawing) {
                io.futexWaitUncancelable(u32, &self.state.raw, state);
                continue;
            }
            const win = self.target;
            if (self.extent) |extent| {
                self.result = win.render.draw(&app.shared, win.platform.surface, &win.session, &win.overlay, extent, self.configure);
            } else {
                win.render.deinit();
                // The main thread still owns the surface, including on an
                // error exit that joins us without collecting completion.
                win.render = .{};
                self.result = {};
            }
            if (self.state.swap(complete, .acq_rel) == shutdown) return;
            Session.signal(app.notify);
        }
    }

    fn dispatch(self: *Worker, w: *Window) void {
        self.target = w;
        self.extent = if (w.close) null else w.extent.?;
        self.configure = w.configure;
        self.state.store(drawing, .release);
        io.futexWake(u32, &self.state.raw, 1);
    }

    fn stop(self: *Worker) void {
        self.state.store(shutdown, .release);
        io.futexWake(u32, &self.state.raw, 1);
        self.thread.join();
    }
};

const App = struct {
    config: Config = .{},
    command: Config.Command = .{},
    watch: ?Config.Watch = null,
    reload_at: ?i64 = null,
    platform: Wayland = undefined,
    ep: c_int,
    notify: c_int,
    shared: Render.Shared = .{},
    windows: std.ArrayList(*Window) = .empty,
    worker: Worker = .{},
    font_ready: bool = false,
    open_requests: usize = 0,
    next: usize = 0,
    // Main-thread only. Zero requests a fresh scheduling pass, null waits
    // for a notification. Pointer motion, key repeats and clipboard pipe
    // traffic normally leave the earliest absolute deadline unchanged.
    deadline: ?i64 = 0,

    retired: ?*Window = null,

    fn collectRetired(self: *App, wait: bool) void {
        var link = &self.retired;
        while (link.*) |w| {
            if (!wait and !w.session.ended.load(.acquire)) {
                link = &w.next_retired;
                continue;
            }
            link.* = w.next_retired;
            w.release();
        }
    }

    fn requestReload(self: *App, at: i64) void {
        if (self.reload_at == 0) return;
        self.reload_at = at;
        self.deadline = @min(self.deadline orelse at, at);
    }

    fn checkOpacity(self: *App, w: *Window) !void {
        const supported = if (w.render.window) |*window|
            try window.supportsOpacity()
        else
            try self.shared.gpu.supportsOpacity(w.platform.surface);
        if (!supported) return error.UnsupportedBackgroundOpacity;
    }

    // This runs between jobs, never concurrently with snapshot, shaping,
    // or submission. Stage every fallible resource before changing a live
    // window. A Font owns its family even when only a binding is reloaded.
    fn applyConfig(self: *App, candidate: *Config) !void {
        const old = &self.config.settings;
        const new = &candidate.settings;
        const replace = !std.mem.eql(u8, old.font_family, new.font_family) or old.font_ligatures != new.font_ligatures;
        var fresh: Font = undefined;
        if (replace) try fresh.initConfigured(new.font_family, new.font_ligatures);
        errdefer if (replace) fresh.deinit();
        const font = if (replace) &fresh else &self.shared.font;
        for (self.windows.items) |w| {
            if (w.close) continue;
            if (new.background_opacity < 1 and old.background_opacity == 1) try self.checkOpacity(w);
            if (w.extent) |extent| try Render.validateSettings(font, extent, new);
        }
        if (replace) {
            try Session.watch(self.ep, fresh.fd, c.EPOLL_CTL_ADD, c.EPOLLIN | c.EPOLLET);
            self.shared.font.deinit();
            self.shared.font = fresh;
            self.shared.resetAtlas();
            self.font_ready = false;
        }
        for (self.windows.items) |w| {
            if (w.close) continue;
            w.session.lock();
            defer w.session.unlock();
            w.session.terminal.applySettings(old, new);
            w.render.applySettings(new);
            w.font_dirty = true;
            w.redraw();
        }
        // Window.bindings points into the stable App field, not the arena.
        std.mem.swap(Config, &self.config, candidate);
    }

    fn reload(self: *App) !void {
        var candidate: Config = .{};
        defer candidate.deinit();
        var next_watch = try Config.Watch.init();
        defer next_watch.deinit();
        const parsed = candidate.load(self.command, &next_watch);
        // Follow new includes even after a syntax error: fixing the included
        // file alone must retry the transaction. Closing the old inotify fd
        // removes its epoll registration after the new one is live.
        try Session.watch(self.ep, next_watch.fd, c.EPOLL_CTL_ADD, c.EPOLLIN);
        std.mem.swap(Config.Watch, &self.watch.?, &next_watch);
        parsed catch |err| switch (err) {
            error.InvalidConfig => {
                std.log.err("{s}; keeping previous configuration", .{candidate.diagnostic});
                return;
            },
            error.OutOfMemory => return err,
        };
        try self.applyConfig(&candidate);
    }

    fn open(self: *App) !void {
        const w = try alloc.create(Window);
        const settings = &self.config.settings;
        w.* = .{ .app = self, .bindings = &settings.keybind };
        w.render.applySettings(settings);
        w.session.init(self.notify, settings) catch |err| {
            alloc.destroy(w);
            return err;
        };
        errdefer w.retire();
        try w.platform.init(&self.platform, w, &Window.handle);
        w.platform.wants_hover = &Window.wantsHover;
        errdefer w.platform.deinit();
        if (settings.background_opacity < 1 and self.worker.state.load(.acquire) != Worker.starting) try self.checkOpacity(w);
        try self.windows.append(alloc, w);
    }

    // A dispatched worker always notifies on completion. Otherwise return
    // the earliest eligible deadline and sleep once, on the display epoll.
    fn schedule(self: *App) !?i64 {
        self.collectRetired(false);
        // A new session and its empty surface don't touch the renderer.
        // Start one per turn even while another window waits on WSI.
        if (self.open_requests != 0) {
            self.open_requests -= 1;
            self.open() catch |err| std.log.err("Cannot open window: {t}", .{err});
        }
        const next_open: ?i64 = if (self.open_requests != 0) 0 else null;
        switch (self.worker.state.load(.acquire)) {
            Worker.drawing => {
                // A shell can exit while *another* window waits on WSI.
                // Don't leave local shortcuts or clipboard readers active
                // just because its render resources can't be released yet.
                for (self.windows.items) |w| try w.finishInput(w == self.worker.target);
                return next_open;
            },
            Worker.complete => {
                const w = self.worker.target;
                self.worker.result catch |err| switch (err) {
                    // Resize and its in-band report run on this thread's
                    // behalf before touching the presentation queue.
                    error.ResizePtyFailed, error.WritePty => try w.failPty(err),
                    // These checks precede composition and GPU submission.
                    // A bad extent on one output must not kill other PTYs.
                    error.WindowTooWide, error.WindowTooTall, error.InvalidWaylandScale, error.UnsupportedWindowExtent => {
                        if (self.windows.items.len == 1) return err;
                        std.log.warn("Closing window with unsupported dimensions: {t}", .{err});
                        w.requestClose();
                    },
                    else => return err,
                };
                // A hidden cursor still positions IME candidates even when
                // moving it didn't change a single pixel.
                if (!w.close and !w.session.input_closed.load(.acquire)) {
                    if (w.render.caret) |p| w.platform.cursorRect(p.x, p.y, w.render.grid.cw, w.render.grid.ch);
                }
                if (w.render.skipped) {
                    // A synchronized update can start after dispatch. A skipped
                    // draw made no WSI commit, even for an acked configure.
                    w.configure = w.configure or self.worker.configure;
                    w.session.frame_gate.store(.ready, .release);
                }
                self.worker.state.store(Worker.idle, .release);
            },
            Worker.idle => {},
            else => unreachable,
        }
        var deadline = next_open;
        if (self.reload_at) |at| {
            if (at == 0 or at <= Terminal.now()) {
                self.reload_at = null;
                self.reload() catch |err| std.log.err("Cannot apply configuration: {t}; keeping previous settings", .{err});
            } else deadline = @min(deadline orelse at, at);
        }
        if (self.font_ready) try self.shared.font.drain();
        var now: ?i64 = null;
        var due: ?usize = null;
        var i: usize = 0;
        while (i < self.windows.items.len) {
            const w = self.windows.items[i];
            try w.finishInput(false);
            if (w.close and w.render.window == null) {
                self.windows.swapRemove(i).destroy();
                // Follow the next window when it moved into the empty slot.
                if (self.next == self.windows.items.len) self.next = if (i < self.next) i else 0;
                continue;
            }
            if (self.font_ready and w.render.needs_font) w.font_dirty = true;
            defer i += 1;
            // GPU teardown shares the draw rotation. A burst of exits
            // must not drain every chain before a live window can repaint.
            // Reap and schedule in one traversal. The first due window
            // before next is a fallback until we find one at or after it.
            // swapRemove above only changes slots we have yet to visit.
            if (due) |index| if (index >= self.next or i < self.next) continue;
            const at = if (w.close) 0 else w.frameAt() orelse continue;
            if (at > 0) {
                if (now == null) now = Terminal.now();
                if (at > now.?) {
                    deadline = @min(deadline orelse at, at);
                    continue;
                }
            }
            due = i;
        }
        self.font_ready = false;
        const index = due orelse return deadline;
        const w = self.windows.items[index];
        if (!w.close) {
            try w.platform.requestFrame(w.render.skipped);
            w.font_dirty = false;
            w.session.frame_gate.store(.blocked, .release);
        }
        self.next = if (index + 1 == self.windows.items.len) 0 else index + 1;
        self.worker.dispatch(w);
        w.configure = false;
        return next_open;
    }

    fn run(self: *App) !void {
        try self.platform.init(self.ep);
        // Closing the last window breaks out before the next display flush.
        // Disconnect (and close transfer pipes) before waiting for shells
        // which ignore SIGHUP. Only the app notification fd must stay open.
        defer self.collectRetired(true);
        defer self.platform.deinit();
        defer self.windows.deinit(alloc);
        try self.open();
        self.worker.start(self) catch |err| {
            self.windows.pop().?.destroy();
            return err;
        };
        defer self.shared.deinit();
        defer for (self.windows.items) |w| w.destroy();
        defer self.worker.stop();
        // On display or GPU failure unblock clipboard producers and stop
        // the pumps before joining a renderer that may be waiting on WSI.
        errdefer for (self.windows.items) |w| {
            if (!w.close) w.requestClose();
        };
        if (self.config.settings.background_opacity < 1) try self.checkOpacity(self.windows.items[0]);
        try Session.watch(self.ep, self.watch.?.fd, c.EPOLL_CTL_ADD, c.EPOLLIN);
        // The raster worker signals only its first undrained result. Drain
        // clears the entire eventfd under the same mutex, so each new batch
        // produces a fresh edge, including while a draw owns the font cache.
        try Session.watch(self.ep, self.shared.font.fd, c.EPOLL_CTL_ADD, c.EPOLLIN | c.EPOLLET);
        var events: [32]c.struct_epoll_event = undefined;
        while (true) {
            if (self.deadline) |at| {
                // Check on busy turns too: continuous input can prevent epoll
                // from ever reporting a timeout for a duration or DEC 2026.
                if (at == 0 or at <= Terminal.now()) {
                    self.deadline = try self.schedule();
                    if (self.windows.items.len == 0 and self.open_requests == 0) break;
                }
            }
            try self.platform.flush();
            if (!try self.platform.prepare()) continue;
            var timeout: c.struct_timespec = undefined;
            if (self.deadline) |at| {
                const us = if (at == 0) 0 else @max(0, at - Terminal.now());
                timeout = .{ .tv_sec = @intCast(us / 1_000_000), .tv_nsec = @intCast((us % 1_000_000) * 1000) };
            }
            const n = c.epoll_pwait2(self.ep, &events, events.len, if (self.deadline != null) &timeout else null, null);
            if (n < 0) {
                const err = c.__errno_location().*;
                try self.platform.finish(&.{});
                if (err == c.EINTR) continue;
                return error.WaitDisplay;
            }
            const batch = events[0..@intCast(n)];
            try self.platform.finish(batch);
            for (batch) |event| {
                const fd = event.data.fd;
                if (fd == self.notify) {
                    try Session.drain(fd);
                    self.deadline = 0;
                } else if (fd == self.watch.?.fd) {
                    if (try self.watch.?.changed()) self.requestReload(Terminal.now() + 50_000);
                } else if (fd == self.shared.font.fd) {
                    self.font_ready = true;
                    self.deadline = 0;
                } else try self.platform.dispatch(event.data.u64, event.events);
            }
        }
    }
};

pub fn main(init: std.process.Init.Minimal) !u8 {
    const ignore: c.struct_sigaction = .{ .__sigaction_handler = .{ .sa_handler = c.SIG_IGN } };
    if (c.sigaction(c.SIGPIPE, &ignore, null) != 0) return error.IgnorePipe;
    const args = init.args.vector;
    const command = Config.Command.parse(if (args.len == 0) args else args[1..]) catch |err| {
        if (err != error.InvalidOption) std.log.err("{t} (see --help)", .{err});
        return 2;
    };
    if (command.mode == .help or command.mode == .defaults) {
        var output = std.Io.Writer.Allocating.init(alloc);
        defer output.deinit();
        if (command.mode == .help) try output.writer.writeAll(Config.usage);
        try Config.reference(&output.writer);
        var bytes = output.written();
        while (bytes.len != 0) {
            const n = c.write(c.STDOUT_FILENO, bytes.ptr, bytes.len);
            if (n < 0 and c.__errno_location().* == c.EINTR) continue;
            if (n <= 0) return error.WriteConfigReference;
            bytes = bytes[@intCast(n)..];
        }
        return 0;
    }
    var app: App = .{ .ep = -1, .notify = -1, .command = command };
    defer app.config.deinit();
    if (command.mode == .run) app.watch = try Config.Watch.init();
    defer if (app.watch) |*watch| watch.deinit();
    app.config.load(command, if (app.watch) |*watch| watch else null) catch |err| switch (err) {
        error.InvalidConfig => {
            std.log.err("{s}", .{app.config.diagnostic});
            return 2;
        },
        error.OutOfMemory => return err,
    };
    if (command.mode == .check) return 0;
    const ep = try Session.epoll();
    defer _ = c.close(ep);
    const notify = try Session.eventFd();
    defer _ = c.close(notify);
    try Session.watch(ep, notify, c.EPOLL_CTL_ADD, c.EPOLLIN);
    app.ep = ep;
    app.notify = notify;
    try app.run();
    return 0;
}

test "closing during a draw interrupts the PTY immediately and defers reclamation" {
    const wake = try Session.eventFd();
    defer _ = c.close(wake);
    var app: App = .{ .ep = -1, .notify = -1, .deadline = null };
    app.worker.state.store(Worker.drawing, .release);
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined } };
    const clipboard = &app.platform.transfers;
    clipboard.* = .{};
    defer clipboard.deinit();
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[1]);
    clipboard.reads.appendAssumeCapacity(.{ .watch = .{ .fd = pipe[0] }, .window = &w.platform });
    try Window.handle(&w, .close);
    const linux = std.os.linux;
    var writers = [_]linux.pollfd{.{ .fd = pipe[1], .events = linux.POLL.OUT }};
    try std.testing.expectEqual(1, linux.poll(&writers, 1, 0));
    try std.testing.expect(writers[0].revents & linux.POLL.ERR != 0);
    try std.testing.expect(!try w.session.send(.{ .commit = "late" }));
    try std.testing.expectEqual(null, try app.schedule());
    // Once detached, pending shutdown must not stall another scheduling
    // pass or generate a second wake for the same close.
    w.retire();
    try std.testing.expectEqual(null, try app.schedule());
    try std.testing.expect(app.retired == &w);
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(wake, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "shell exit unblocks a clipboard producer while a different window is drawing" {
    var app: App = .{ .ep = -1, .notify = -1 };
    defer app.windows.deinit(alloc);
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    var other: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    try app.windows.appendSlice(alloc, &.{ &w, &other });
    app.worker.target = &other;
    app.worker.state.store(Worker.drawing, .release);
    const clipboard = &app.platform.transfers;
    clipboard.* = .{};
    defer clipboard.deinit();
    try clipboard.reads.ensureUnusedCapacity(alloc, 1);
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.ClipboardPipe;
    defer _ = c.close(pipe[1]);
    clipboard.reads.appendAssumeCapacity(.{ .watch = .{ .fd = pipe[0] }, .window = &w.platform });
    w.session.input_closed.store(true, .release);
    w.session.handoff.store(.closed, .release);
    try std.testing.expectEqual(null, try app.schedule());
    const linux = std.os.linux;
    var writers = [_]linux.pollfd{.{ .fd = pipe[1], .events = linux.POLL.OUT }};
    try std.testing.expectEqual(1, linux.poll(&writers, 1, 0));
    try std.testing.expect(writers[0].revents & linux.POLL.ERR != 0);
    try std.testing.expect(w.close and !other.close);
    try std.testing.expectEqual(2, app.windows.items.len);
}

test "a pending shell exit rejects local shortcuts before its final read but remains cancellable" {
    const wake = try Session.eventFd();
    defer _ = c.close(wake);
    var app: App = .{ .ep = -1, .notify = -1 };
    app.platform.transfers = .{};
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined } };
    w.session.frame_gate.store(.ready, .release);
    w.session.input_closed.store(true, .release);
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    const key: Wayland.Key = .{ .sym = 'N', .base = 'n', .code = c.KEY_N, .text = "N", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try Window.handle(&w, .{ .key = .{ .input = key, .shortcuts = &held } });
    try std.testing.expectEqual(0, app.open_requests);
    try std.testing.expectEqual(null, w.frameAt());
    try Window.handle(&w, .close);
    var wakes: u64 = undefined;
    try std.testing.expectEqual(0, c.eventfd_read(wake, &wakes));
    try std.testing.expectEqual(1, wakes);
}

test "shell exit stops local shortcuts while another window is presenting without a clipboard transfer" {
    var app: App = .{ .ep = -1, .notify = -1 };
    app.platform.transfers = .{};
    defer app.windows.deinit(alloc);
    var dead: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    var live: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    try app.windows.appendSlice(alloc, &.{ &dead, &live });
    app.worker.target = &live;
    app.worker.state.store(Worker.drawing, .release);
    dead.session.handoff.store(.closed, .release);
    _ = try app.schedule();
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    const key: Wayland.Key = .{ .sym = 'N', .base = 'n', .code = c.KEY_N, .text = "N", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    const shortcut: Wayland.Event = .{ .key = .{ .input = key, .shortcuts = &held } };
    try Window.handle(&dead, shortcut);
    try std.testing.expectEqual(0, app.open_requests);
    try Window.handle(&live, shortcut);
    try std.testing.expectEqual(1, app.open_requests);
}

test "a live frame gets its turn before a closing chain without retaining the closed grid" {
    var app: App = .{ .ep = -1, .notify = -1 };
    app.platform.transfers = .{};
    defer app.windows.deinit(alloc);
    var live: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    var dead: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    try app.windows.appendSlice(alloc, &.{ &live, &dead });
    // The previous capture skipped presentation, so the pending callback
    // is reusable without issuing a new Wayland request.
    live.extent = .{ .width = 640, .height = 480, .scale = 120 };
    live.platform.configured = true;
    live.platform.scale_dirty = false;
    live.platform.serial = null;
    live.render.skipped = true;
    live.session.frame_gate.store(.ready, .release);
    dead.render.window = .{ .gpu = undefined, .native = undefined, .surface = .null };
    dead.session.handoff.store(.closed, .release);
    app.worker.target = &dead;
    app.worker.state.store(Worker.drawing, .release);
    _ = try app.schedule();
    try std.testing.expect(dead.close);
    try std.testing.expectEqual(.closed, dead.session.handoff.load(.acquire));
    app.worker.result = {};
    app.worker.state.store(Worker.complete, .release);
    _ = try app.schedule();
    try std.testing.expect(app.worker.target == &live and app.worker.extent != null);
    try std.testing.expectEqual(.detached, dead.session.handoff.load(.acquire));
    app.worker.state.store(Worker.complete, .release);
    _ = try app.schedule();
    try std.testing.expect(app.worker.target == &dead and app.worker.extent == null);
}

test "a direct PTY write failure closes only the affected window" {
    var pipe: [2]c_int = undefined;
    if (c.pipe2(&pipe, c.O_CLOEXEC | c.O_NONBLOCK) < 0) return error.CreatePipe;
    defer _ = c.close(pipe[0]);
    defer _ = c.close(pipe[1]);
    const wake = try Session.eventFd();
    defer _ = c.close(wake);
    var app: App = .{ .ep = -1, .notify = -1, .deadline = null };
    app.platform.transfers = .{};
    defer app.windows.deinit(alloc);
    var bad: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = wake, .pty = undefined } };
    var good: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    try bad.session.terminal.init(40, 8);
    defer bad.session.terminal.deinit();
    try good.session.terminal.init(40, 8);
    defer good.session.terminal.deinit();
    bad.session.pty.fd = pipe[0];
    good.session.pty.fd = pipe[1];
    try app.windows.appendSlice(alloc, &.{ &bad, &good });
    try Window.handle(&bad, .{ .commit = "bad" });
    try std.testing.expect(bad.close and bad.session.stop.load(.acquire));
    try std.testing.expectEqual(0, app.deadline.?);
    try Window.handle(&good, .{ .commit = "good" });
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqual(4, c.read(pipe[0], &bytes, bytes.len));
    try std.testing.expectEqualStrings("good", bytes[0..4]);
}

test "input on either side of a capture respects the frame gate and synchronized deadlines" {
    var app: App = .{ .ep = -1, .notify = -1, .deadline = null };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    defer w.overlay.preedit.deinit(alloc);
    w.platform.state = .{};
    // The first edit arrives after dispatch but before the worker captures.
    try Window.handle(&w, .{ .preedit = .{ .text = "a" } });
    w.session.pending.store(-1, .release);
    try Window.handle(&w, .frame);
    try std.testing.expectEqual(null, w.frameAt());
    app.deadline = null;
    try Window.handle(&w, .{ .preedit = .{ .text = "ab" } });
    try std.testing.expectEqual(0, app.deadline.?);
    try std.testing.expectEqual(0, w.frameAt().?);
    w.session.pending.store(12345, .release);
    app.deadline = 12345;
    w.render.tick_at = 10;
    try Window.handle(&w, .{ .preedit = .{ .text = "abc" } });
    try std.testing.expectEqual(12345, app.deadline.?);
    try std.testing.expectEqual(12345, w.frameAt().?);
    try Window.handle(&w, .{ .configure = .{ .width = 640, .height = 480, .scale = 120 } });
    try std.testing.expectEqual(0, w.frameAt().?);
}

test "a local redraw while another window draws waits for completion and can be synchronized" {
    var app: App = .{ .ep = -1, .notify = -1, .deadline = null };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    defer w.overlay.preedit.deinit(alloc);
    app.worker.state.store(Worker.idle, .release);
    w.session.pending.store(-1, .release);
    try Window.handle(&w, .frame);
    app.worker.state.store(Worker.drawing, .release);
    try Window.handle(&w, .{ .preedit = .{ .text = "ab" } });
    try std.testing.expectEqual(null, app.deadline);
    try std.testing.expectEqual(.ready, w.session.frame_gate.load(.acquire));
    // A synchronized update can supersede the edit before completion.
    // The next pass has to arm again, not sleep through its release.
    w.session.pending.store(500, .release);
    try std.testing.expectEqual(500, w.frameAt().?);
    try std.testing.expectEqual(.armed, w.session.frame_gate.load(.acquire));
    w.session.pending.store(0, .release);
    try std.testing.expectEqual(0, w.frameAt().?);
}

test "a skipped state-only configure waits for synchronization and still requires a commit" {
    var app: App = .{ .ep = -1, .notify = -1 };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    try app.windows.append(alloc, &w);
    defer app.windows.deinit(alloc);
    w.extent = .{ .width = 640, .height = 480, .scale = 120 };
    w.render.extent = w.extent;
    w.platform.state = .{};
    w.render.skipped = true;
    const held = std.math.maxInt(i64);
    w.session.pending.store(held, .release);
    app.worker.configure = true;
    app.worker.target = &w;
    app.worker.result = {};
    app.worker.state.store(Worker.complete, .release);
    try std.testing.expectEqual(held, (try app.schedule()).?);
    w.session.pending.store(-1, .release);
    try std.testing.expectEqual(0, w.frameAt().?);
}

test "a configure wakes for actual resizes but not hidden or synchronized state changes" {
    var app: App = .{ .ep = -1, .notify = -1, .deadline = 500 };
    app.worker.state.store(Worker.idle, .release);
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[?2033h");
    w.platform.state = .{ .suspended = true };
    w.render.extent = .{ .width = 640, .height = 480, .scale = 120 };
    const state: Wayland.Event = .{ .configure = .{ .width = 640, .height = 480, .scale = 120 } };
    try Window.handle(&w, state);
    try std.testing.expectEqual(500, app.deadline.?);
    try std.testing.expectEqual(.blocked, w.session.frame_gate.load(.acquire));
    w.platform.state.suspended = false;
    w.session.pending.store(300, .release);
    try Window.handle(&w, state);
    try std.testing.expectEqual(300, app.deadline.?);
    try std.testing.expectEqual(.armed, w.session.frame_gate.load(.acquire));
    try Window.handle(&w, .{ .configure = .{ .width = 800, .height = 480, .scale = 120 } });
    try std.testing.expectEqual(0, app.deadline.?);
    try std.testing.expect(w.configure and w.extent.?.width == 800);
    try std.testing.expectEqualStrings("\x1b[?999;1n\x1b[?999;2n\x1b[?999;1n", t.replies.items);
}

test "a frame callback keeps earlier window deadlines and arms an earlier tick" {
    var app: App = .{ .ep = -1, .notify = -1, .deadline = 500 };
    app.worker.state.store(Worker.idle, .release);
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    w.session.pending.store(-1, .release);
    try Window.handle(&w, .frame);
    try std.testing.expectEqual(500, app.deadline.?);
    w.render.tick_at = 800;
    try Window.handle(&w, .frame);
    try std.testing.expectEqual(500, app.deadline.?);
    w.render.tick_at = 300;
    try Window.handle(&w, .frame);
    try std.testing.expectEqual(300, app.deadline.?);
}

test "suspension defers mapped configures and late frames without delaying another window" {
    var app: App = .{ .ep = -1, .notify = -1 };
    app.worker.state.store(Worker.idle, .release);
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    var other: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 8);
    defer t.deinit();
    w.platform.state = .{ .suspended = true };
    try Window.handle(&w, .{ .configure = .{ .width = 640, .height = 480, .scale = 120 } });
    try t.write("\x1b[?998n\x1b[?2033h");
    try std.testing.expectEqual(0, w.frameAt().?);
    w.render.extent = w.extent;
    w.configure = false;
    w.render.tick_at = 10;
    try Window.handle(&w, .{ .configure = .{ .width = 800, .height = 480, .scale = 120 } });
    try std.testing.expectEqual(null, w.frameAt());
    app.deadline = null;
    other.session.pending.store(-1, .release);
    other.render.tick_at = 300;
    try Window.handle(&other, .frame);
    try Window.handle(&w, .frame);
    try std.testing.expectEqual(300, app.deadline.?);
    try std.testing.expectEqual(null, w.frameAt());
    w.platform.state.suspended = false;
    try Window.handle(&w, .{ .configure = .{ .width = 800, .height = 480, .scale = 120 } });
    try std.testing.expectEqual(0, w.frameAt().?);
    try std.testing.expectEqual(800, w.extent.?.width);
    try std.testing.expectEqualStrings("\x1b[?999;2n\x1b[?999;2n\x1b[?999;1n", t.replies.items);
}

// These raw surface coordinates exercise specific cell and margin boundaries.
const pointer_grid: Render.Grid = .{ .left = 26, .top = 14, .cw = 10, .ch = 24 };

test "reversing a burst before the next frame scrolls from the oldest visible row" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 7, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 7\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n\x1b]133;D;0\x07" ++ prompt);
    try t.frame();
    var p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 29, .y = 20, .dy = 5, .mods = .{} };
    try w.pointer(p);
    p.dy = -1;
    try w.pointer(p);
    try t.frame();
    try std.testing.expectEqual(1, t.offset);
    try std.testing.expect(t.more);
}

test "a shorter prompt can move the oldest position even while scrolling toward the top" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 7, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 7\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n\x1b]133;D;0\x07" ++ prompt ++ "one\r\ntwo\r\nthree");
    try w.scroll(std.math.maxInt(i32));
    try t.frame();
    const oldest = t.offset;
    try w.scroll(-1);
    try t.frame();
    try t.write("\x1b[2A\x1b[J");
    try w.scroll(-1);
    try t.frame();
    try std.testing.expectEqual(oldest - 3, t.offset);
    try std.testing.expect(t.more);
}

test "editing at the newest row cancels a partial history gesture" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 7, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 7\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n\x1b]133;D;0\x07" ++ prompt ++ "\x1b[5n");
    try t.frame();
    const p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 29, .y = 20, .dy = 0.25, .mods = .{} };
    try w.pointer(p);
    try Window.handle(&w, .{ .commit = "x" });
    try w.pointer(p);
    try std.testing.expectEqual(0, t.offset);
    try w.pointer(p);
    try std.testing.expectEqual(1, t.offset);
}

test "a queued command does not inherit a partial wheel step that pauses its live tail" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 7, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const output = "\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6";
    try t.write(prompt ++ "first" ++ output);
    try t.frame();
    const wheel: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 29, .y = 20, .dy = -0.25, .mods = .{} };
    try w.pointer(wheel);
    try t.write("\r\n\x1b]133;D;0\x07" ++ prompt ++ "second" ++ output);
    try t.frame();
    const tail = t.offset;
    try w.pointer(wheel);
    try std.testing.expect(!t.paused);
    try t.write("\r\n7");
    try w.pointer(wheel);
    try t.frame();
    try std.testing.expect(t.paused);
    try std.testing.expectEqual(tail, t.offset);
}

test "a paused scroll advances from its prior output row even before a live update is rendered" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(24, 6, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "\r\n\x1b]133;C\x07";
    try t.write(prompt ++ "old" ++ run ++ "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix\r\n\x1b]133;D;0\x07" ++ prompt ++ "live" ++ run ++ "first");
    try w.scroll(std.math.maxInt(i32));
    try t.frame();
    try w.scroll(-1);
    try t.frame();
    const next = t.lines.items[2].id;
    try t.write("\r\nmore\r\nlast");
    try w.scroll(1);
    try t.frame();
    try std.testing.expectEqual(next, t.lines.items[1].id);
    try std.testing.expect(!t.more);
    w.session.pending.store(-1, .release);
    try w.scroll(3);
    try std.testing.expectEqual(-1, w.session.pending.load(.acquire));
}

test "relative scrolling and prompt edits resolve a completed stream before repaint" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(24, 6, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "run\r\n\x1b]133;C\x071";
    const burst = "\r\n2\r\n3\r\n4\r\n5\r\n6\r\n\x1b]133;D;0\x07" ++ prompt;
    try t.write(prompt ++ run);
    try t.frame();
    try t.write(burst);
    try w.scroll(-1);
    try t.frame();
    try std.testing.expectEqual(3, t.offset);
    try std.testing.expect(t.more);
    try t.write(run);
    try t.frame();
    try t.write(burst);
    w.edit();
    try t.frame();
    try std.testing.expectEqual(0, t.offset);
    try std.testing.expectEqual(.command, t.lines.items[2].role);
}

test "a boundary scroll after command completion cancels follow before a taller prompt" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    for ([_]i32{ -1, 1 }) |step| {
        try t.initConfigured(24, 6, &.{ .show_command_separators = .full });
        defer t.deinit();
        try t.write("\x1b]133;A\x07$ \x1b]133;B\x07run\r\n\x1b]133;C\x071\r\n2");
        try t.frame();
        try t.write("\r\n\x1b]133;D;0\x07");
        try t.frame();
        try std.testing.expectEqual(0, t.offset);
        try std.testing.expect(!t.more);
        try w.scroll(0);
        try std.testing.expect(t.followed_block != 0);
        try w.scroll(step);
        try t.write("\x1b]133;A\x07top\r\n> \x1b]133;B\x07");
        try t.frame();
        try std.testing.expectEqual(0, t.offset);
        try std.testing.expect(t.more);
    }
}

test "a relative step after resuming follow starts at the live tail before the next frame" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(24, 6, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07run\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6");
    try t.frame();
    const tail = t.offset;
    try w.scroll(-std.math.maxInt(i32));
    try t.frame();
    try t.write("\r\n7");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = 'F', .base = 'f', .code = c.KEY_F, .text = "F", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } }, &held);
    try w.scroll(-1);
    try t.frame();
    try std.testing.expectEqual(tail, t.offset);
    try std.testing.expect(t.paused);
}

test "a history jump starts a fresh wheel gesture even before the next frame" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 7, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 7\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n\x1b]133;D;0\x07" ++ prompt);
    try t.frame();
    const wheel: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 29, .y = 20, .dy = 0.25, .mods = .{} };
    try w.pointer(wheel);
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = c.XKB_KEY_Home, .base = c.XKB_KEY_Home, .code = c.KEY_A, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} }, &held);
    try w.pointer(wheel);
    try std.testing.expectEqual(0, t.offset);
    try w.pointer(wheel);
    try std.testing.expectEqual(1, t.offset);
}

test "only wheel fractions inside the same TUI chord produce a report" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1000h\x1b[?1006h");
    var p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 24, .y = 20, .dy = 0.75, .mods = .{} };
    try w.pointer(p);
    p.x = 28;
    try w.pointer(p);
    p.mods.ctrl = true;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    p.dy = 0.25;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<81;1;1M", t.replies.items);
}

test "the first keyboard enter repaints an unfocused surface without changing its visibility" {
    var app: App = .{ .ep = -1, .notify = -1, .deadline = null };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[?2033h\x1b[?1004h");
    w.session.pending.store(-1, .release);
    w.session.frame_gate.store(.armed, .release);
    try Window.handle(&w, .{ .focus = true });
    try std.testing.expectEqual(0, app.deadline.?);
    try Window.handle(&w, .{ .focus = false });
    try t.write("\x1b[?998n");
    try std.testing.expectEqualStrings("\x1b[?999;1n\x1b[I\x1b[O\x1b[?999;1n", t.replies.items);
}

test "explicit Shift capture reports clicks and wheel chords without transferring an active grab" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1003h\x1b[?1006h\x1b[>1s");
    var p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .x = 28, .y = 16, .mods = .{}, .clicks = 0, .dy = 0.75 };
    try w.pointer(p);
    p.mods.shift = true;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    p.dy = 0.25;
    try w.pointer(p);
    p.action = .motion;
    try w.pointer(p);
    p.action = .press;
    p.button = 1;
    try w.pointer(p);
    try t.write("\x1b[>0s");
    p.action = .release;
    try w.pointer(p);
    p.action = .press;
    try w.pointer(p);
    try t.write("\x1b[>1s");
    p.action = .motion;
    p.x += 10;
    try w.pointer(p);
    p.action = .release;
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection != null);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<69;1;1M\x1b[<39;1;1M\x1b[<4;1;1M\x1b[<4;1;1m", t.replies.items);
}

test "keyboard focus changes do not cut short a drag past either grid edge" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 3);
    defer t.deinit();
    try t.write("first\r\nsecond\r\nthird");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 38, .y = 40, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    try Window.handle(&w, .{ .focus = false });
    p.action = .motion;
    p.y = -1;
    try w.pointer(p);
    const up = (try w.copyText()).?;
    defer alloc.free(up);
    try std.testing.expectEqualStrings("first\nse", up);
    p.y = 90;
    try w.pointer(p);
    const down = (try w.copyText()).?;
    defer alloc.free(down);
    try std.testing.expectEqualStrings("econd\nthird", down);
}

test "a mouse application cannot supply the first click of a local double-click copy" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 9, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07run\r\n\x1b]133;C\x07first\x1b[5n");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 88, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    p.action = .release;
    try w.pointer(p);
    // A later, independent click at the same location goes to the TUI.
    try t.write("\x1b[?1000h");
    p.action = .press;
    try w.pointer(p);
    p.action = .release;
    try w.pointer(p);
    try t.write("\x1b[?1000l");
    const old = (try w.copyText()).?;
    defer alloc.free(old);
    try std.testing.expectEqualStrings("f", old);
    p.action = .press;
    p.clicks = 2;
    var copied: ?[]u8 = null;
    defer if (copied) |bytes| alloc.free(bytes);
    try w.pointerLocked(p, &copied);
    try std.testing.expect(copied == null);
    p.action = .release;
    try w.pointer(p);
    p.action = .press;
    p.clicks = 1;
    try w.pointer(p);
    p.action = .release;
    try w.pointer(p);
    p.action = .press;
    p.clicks = 2;
    try w.pointerLocked(p, &copied);
    try std.testing.expectEqualStrings("first", copied.?);
}

test "a changed output cannot take over a drag copy or a double click" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 9, &.{ .show_command_separators = .full });
    defer t.deinit();
    try t.write("\x1b]133;A\x07$ \x1b]133;B\x07run\r\n\x1b]133;C\x07first");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 88, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    try t.write("\rsecond");
    p.action = .motion;
    try w.pointer(p);
    try std.testing.expect(try w.copyText() == null);
    const output = (try w.copyText()).?;
    defer alloc.free(output);
    try std.testing.expectEqualStrings("second", output);
    p.action = .press;
    try w.pointer(p);
    p.action = .release;
    try w.pointer(p);
    try t.write("\rthird!");
    p.action = .press;
    p.clicks = 2;
    try w.pointer(p);
    const selected = (try w.copyText()).?;
    defer alloc.free(selected);
    try std.testing.expectEqualStrings("t", selected);
}

test "fractional history input cannot synthesize TUI reports and repeated wheel events stay ordered" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 29, .y = 20, .dy = 0.25, .mods = .{} };
    try w.pointer(p);
    try t.write("\x1b[?1049h\x1b[?1007h");
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    p.dy = 2.75;
    try w.pointer(p);
    try t.write("\x1b[?1000h\x1b[?1006h");
    p.dy = -5;
    try w.pointer(p);
    p.dy = 2147483647;
    try w.pointer(p);
    const prefix = "\x1b[0n\x1b[B\x1b[B\x1b[B";
    const report = "\x1b[<64;1;1M";
    try std.testing.expectEqual(prefix.len + 5 * report.len, t.replies.items.len);
    try std.testing.expectEqualStrings(prefix, t.replies.items[0..prefix.len]);
    for (0..5) |i| try std.testing.expectEqualStrings(report, t.replies.items[prefix.len + i * report.len ..][0..report.len]);
}

test "high-resolution wheel and continuous input deliver complete steps on their last frame" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1049h\x1b[?1007h");
    var p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 28, .y = 16, .dy = -20.0 / 120.0, .mods = .{} };
    for (0..5) |_| try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    try w.pointer(p);
    p.dy = 0.1;
    for (0..9) |_| try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[A", t.replies.items);
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[A\x1b[B", t.replies.items);
}

test "a new gesture drops the previous wheel fraction without dropping its own first frame" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1000h\x1b[?1006h");
    var p: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 28, .y = 16, .dy = 0.75, .mods = .{} };
    try w.pointer(p);
    p.scroll_start = true;
    p.dy = 0.25;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    p.scroll_start = false;
    p.dy = 0.75;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<65;1;1M", t.replies.items);
}

test "an unfocused window cannot complete an old wheel gesture after resume" {
    var app: App = .{ .ep = -1, .notify = -1 };
    var w: Window = .{ .app = &app, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1000h\x1b[?1006h");
    const wheel: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 28, .y = 16, .dy = -0.625, .mods = .{} };
    const configure: Wayland.Event = .{ .configure = .{ .width = 640, .height = 480, .scale = 120 } };
    try w.pointer(wheel);
    w.platform.state = .{ .suspended = true };
    try Window.handle(&w, configure);
    w.platform.state.suspended = false;
    try Window.handle(&w, configure);
    try w.pointer(wheel);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    try Window.handle(&w, configure);
    try w.pointer(wheel);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<64;1;1M", t.replies.items);
}

test "an alternate scroll reset between wheel frames discards the old fraction" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1049h\x1b[?1007h");
    const wheel: Wayland.Pointer = .{ .action = .wheel, .button = 0, .clicks = 0, .x = 28, .y = 16, .dy = -0.625, .mods = .{} };
    try w.pointer(wheel);
    try t.write("\x1b[?1007l\x1b[?1007h");
    try w.pointer(wheel);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    try w.pointer(wheel);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[A", t.replies.items);
}

test "mouse mode restart does not transfer fractional scroll or an old release" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1003h\x1b[?1006h");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 16, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    p.action = .wheel;
    p.dy = 0.75;
    try w.pointer(p);
    try t.write("\x1b[?1003l\x1b[?1003h");
    try w.pointer(p);
    p.action = .release;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<0;1;1M", t.replies.items);
}

test "a motion cannot rebind an in-place replacement to a pending drag" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[?1049hfirst\r\nsecond\r\nthird");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 16, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    p.action = .motion;
    p.y += @floatFromInt(w.overlay.grid.ch);
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection != null);
    try t.write("\x1b[2;1Hchanged");
    p.y += @floatFromInt(w.overlay.grid.ch);
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection == null and w.selection != .dragging);
}

test "a changed interior row cancels a drag before extending to more output" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[?1049hfirst\r\nsecond\r\nthird\r\nfourth");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 16, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    p.action = .motion;
    p.y += @floatFromInt(2 * w.overlay.grid.ch);
    try w.pointer(p);
    const text = (try w.overlay.selection.?.text(t)).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("first\nsecond\nt", text);
    try t.write("\x1b[2;1Hupdate");
    p.y += @floatFromInt(w.overlay.grid.ch);
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection == null and w.selection != .dragging);
}

test "copying a replaced row cancels the drag before the next motion" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[?1049hfirst\r\nsecond");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 16, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    try t.write("\x1b[Hreplaced");
    try std.testing.expect(try w.copyText() == null);
    try std.testing.expect(w.overlay.selection == null and w.selection != .dragging);
    p.action = .motion;
    p.y += @floatFromInt(w.overlay.grid.ch);
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection == null);
}

test "stationary drag focus cannot keep a replaced anchor alive" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[?1049hfirst\r\nsecond");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .x = 28, .y = 16, .mods = .{}, .clicks = 1, .dy = 0 };
    try w.pointer(p);
    p.action = .motion;
    p.y += @floatFromInt(w.overlay.grid.ch);
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection != null);
    try t.write("\x1b[Hchanged");
    try w.pointer(p);
    try std.testing.expect(w.overlay.selection == null and w.selection != .dragging);
}

test "typing into an alternate editor or mouse application leaves primary history in place" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 7, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 7\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n\x1b]133;D;0\x07" ++ prompt ++ "draft\x1b[5n");
    t.scroll(3);
    try t.frame();
    const position = t.lines.items[1].fingerprint;
    const key: Wayland.Key = .{ .sym = 'x', .base = 'x', .code = c.KEY_X, .text = "x", .action = .press, .mods = .{}, .consumed = .{} };
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    inline for (.{ "1049", "1002" }) |mode| {
        try t.write("\x1b[?" ++ mode ++ "h");
        try t.frame();
        try w.keyboard(key, &held);
        try t.write("\x1b[?" ++ mode ++ "l");
        try t.frame();
        try std.testing.expectEqual(3, t.offset);
        try std.testing.expectEqual(position, t.lines.items[1].fingerprint);
    }
    try w.keyboard(key, &held);
    try t.frame();
    try std.testing.expectEqual(0, t.offset);
    try std.testing.expectEqualStrings("\x1b[0nxxx", t.replies.items);
}

test "queued compose and IME text uses the active Kitty protocol without inserting control codes" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 8);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[>11u");
    try Window.handle(&w, .{ .commit = "é" });
    try t.write("\x1b[>31u");
    try Window.handle(&w, .{ .commit = "\t\x7f\u{9b}" });
    try Window.handle(&w, .{ .commit = "e\u{301}\n日\u{1f600}" });
    try t.write("\x1b[<u");
    try Window.handle(&w, .{ .commit = "字" });
    try std.testing.expectEqualStrings("\x1b[0né\x1b[0;;101:769:26085:128512u字", t.replies.items);
}

test "Kitty modifier reports preserve a selection until a real edit" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[?1049hselected\x1b[>11u\x1b[5n");
    try t.frameForCopy();
    w.overlay.selection = Selection.start(t.lines.items[0], 0);
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = c.XKB_KEY_Control_L, .base = c.XKB_KEY_Control_L, .code = c.KEY_LEFTCTRL, .text = "", .action = .press, .mods = .{}, .consumed = .{} }, &held);
    try std.testing.expect(std.mem.find(u8, t.replies.items, "57442") != null);
    try w.keyboard(.{ .sym = c.XKB_KEY_Caps_Lock, .base = c.XKB_KEY_Caps_Lock, .code = c.KEY_CAPSLOCK, .text = "", .action = .press, .mods = .{}, .consumed = .{} }, &held);
    try w.keyboard(.{ .sym = c.XKB_KEY_Num_Lock, .base = c.XKB_KEY_Num_Lock, .code = c.KEY_NUMLOCK, .text = "", .action = .press, .mods = .{}, .consumed = .{} }, &held);
    try std.testing.expect(w.overlay.selection != null);
    try w.keyboard(.{ .sym = 'x', .base = 'x', .code = c.KEY_X, .text = "x", .action = .press, .mods = .{}, .consumed = .{} }, &held);
    try std.testing.expect(w.overlay.selection == null);
}

test "page movement keeps one history row visible below a pinned multiline edit" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 8\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n\x1b]133;D;0\x07" ++ prompt ++ "draft\r\nsecond\r\nthird");
    try t.frame();
    const last = t.lines.items[6].id;
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = c.XKB_KEY_Page_Down, .base = c.XKB_KEY_Page_Down, .code = c.KEY_PAGEDOWN, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} }, &held);
    try t.frame();
    try std.testing.expectEqual(last, t.lines.items[3].id);
}

test "Shift keypad navigation stays local to history but retains its keypad identity in a TUI" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 6, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "run\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n\x1b]133;D;0\x07" ++ prompt ++ "\x1b[5n\x1b[>11u");
    try t.frame();
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_KP_Page_Down, .base = c.XKB_KEY_KP_Page_Down, .code = c.KEY_KP3, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} };
    try w.keyboard(key, &held);
    try t.frame();
    try std.testing.expectEqual(3, t.offset);
    try t.write("\x1b[?1049h\x1b[>11u");
    key.action = .release;
    try w.keyboard(key, &held);
    key.action = .press;
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[57422;2u\x1b[57422;2:3u", t.replies.items);
}

test "Page Down on return from a TUI measures the restored multiline prompt" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 8\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n\x1b]133;D;0\x07" ++ prompt ++ "draft\r\nsecond\r\nthird");
    try t.frame();
    const last = t.lines.items[6].fingerprint;
    try t.write("\x1b[?1049h");
    try t.frame();
    try t.write("\x1b[?1049l");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = c.XKB_KEY_Page_Down, .base = c.XKB_KEY_Page_Down, .code = c.KEY_PAGEDOWN, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} }, &held);
    try t.frame();
    try std.testing.expectEqual(3, t.offset);
    try std.testing.expectEqual(last, t.lines.items[3].fingerprint);
}

test "Page Down does not reuse the preceding command's stride before repaint" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    const run = "seq 8\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n\x1b]133;D;0\x07" ++ prompt;
    try t.write(prompt ++ run);
    try t.frame();
    try std.testing.expect(t.more);
    try t.write(run ++ "draft\r\nsecond\r\nthird");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = c.XKB_KEY_Page_Down, .base = c.XKB_KEY_Page_Down, .code = c.KEY_PAGEDOWN, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} }, &held);
    try t.frame();
    try std.testing.expectEqual(3, t.offset);
    try std.testing.expectEqual(.output, t.lines.items[3].role);
}

test "queued Page Down repeats overlap after a taller prompt even without a repaint" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 18\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\n10\r\n11\r\n12\r\n13\r\n14\r\n15\r\n16\r\n17\r\n18\r\n\x1b]133;D;0\x07" ++ prompt);
    try t.frame();
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_Page_Down, .base = c.XKB_KEY_Page_Down, .code = c.KEY_PAGEDOWN, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} };
    try t.write("draft\r\nsecond\r\nthird");
    try w.keyboard(key, &held);
    key.action = .repeat;
    key.count = 2;
    try w.keyboard(key, &held);
    try t.frame();
    // One old five-row stride, then two three-row strides.
    try std.testing.expectEqual(11, t.offset);
    try std.testing.expect(t.more);
}

test "paging up does not skip output when the prompt grows before repaint" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.initConfigured(40, 8, &.{ .show_command_separators = .full });
    defer t.deinit();
    const prompt = "\x1b]133;A\x07$ \x1b]133;B\x07";
    try t.write(prompt ++ "seq 12\r\n\x1b]133;C\x071\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\n10\r\n11\r\n12\r\n\x1b]133;D;0\x07" ++ prompt);
    t.scroll(6);
    try t.frame();
    const first = t.lines.items[1].id;
    try t.write("draft\r\nsecond\r\nthird");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(.{ .sym = c.XKB_KEY_Page_Up, .base = c.XKB_KEY_Page_Up, .code = c.KEY_PAGEUP, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} }, &held);
    try t.frame();
    try std.testing.expectEqual(first, t.lines.items[6].id);
}

test "a rejected multi-symbol press cannot spend a held key's release reserve" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const s = &w.session;
    try s.terminal.init(40, 9);
    defer s.terminal.deinit();
    try s.terminal.write("\x1b[5n");
    // Fill the bulk budget with a single repeat tile, not a 32 MiB string.
    try std.testing.expect(try s.sendRepeated(.{ .commit = "x" }, Wayland.max_paste - 4));
    defer s.splices.deinit(alloc);
    defer s.splices.frontPtr().?.bytes.deinit(alloc);
    try s.terminal.write("\x1b[>27u");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = "a", .action = .press, .mods = .{}, .consumed = .{} };
    try w.keyboard(key, &held);
    // The associated text expands past the press reserve, but its key-up
    // alone would fit. Only the earlier accepted press should get one.
    const level: [1100]u8 = @splat('x');
    var other: Wayland.Key = .{ .sym = c.XKB_KEY_NoSymbol, .base = 'c', .code = c.KEY_C, .text = &level, .action = .press, .mods = .{}, .consumed = .{} };
    try w.keyboard(other, &held);
    other.action = .release;
    try w.keyboard(other, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[97;;97u\x1b[97;1:3u", s.terminal.replies.items);
}

test "coalesced repeats preserve Kitty actions and do not leak local history keys" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[>11u");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = 'a', .base = 'a', .code = c.KEY_A, .text = "a", .action = .repeat, .count = 3, .mods = .{}, .consumed = .{} };
    try w.keyboard(key, &held);
    // The host can suppress its own repeats, not local history navigation.
    try t.write("\x1b[?8l");
    try w.keyboard(key, &held);
    key = .{ .sym = c.XKB_KEY_Page_Down, .base = c.XKB_KEY_Page_Down, .code = c.KEY_PAGEDOWN, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} };
    try w.keyboard(key, &held);
    key.action = .repeat;
    key.count = 4;
    try w.keyboard(key, &held);
    try std.testing.expectEqual(30, t.offset);
    key.sym = c.XKB_KEY_End;
    try w.keyboard(key, &held);
    try w.keyboard(key, &held);
    key.sym = c.XKB_KEY_Home;
    try w.keyboard(key, &held);
    try std.testing.expectEqual(0, t.offset);
    const unit = "\x1b[97;1:2u";
    try std.testing.expectEqualStrings("\x1b[0n" ++ unit ++ unit ++ unit, t.replies.items);
}

test "Ctrl Shift F reaches TUIs while distinct window shortcuts survive a batch" {
    var app: App = .{ .ep = -1, .notify = -1 };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[?1049h\x1b[>11u");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = 'F', .base = 'f', .code = c.KEY_F, .text = "F", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    key.sym = 'N';
    key.base = 'n';
    key.code = c.KEY_N;
    key.text = "N";
    for (0..2) |_| {
        key.action = .press;
        try w.keyboard(key, &held);
        key.action = .repeat;
        try w.keyboard(key, &held);
        key.action = .release;
        try w.keyboard(key, &held);
    }
    try std.testing.expectEqual(2, app.open_requests);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[102;6u\x1b[102;6:3u", t.replies.items);
}

test "non-Latin shortcuts consume their own release but Latin remaps still reach Kitty" {
    var app: App = .{ .ep = -1, .notify = -1 };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[>11u");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_Cyrillic_TE, .base = c.XKB_KEY_Cyrillic_te, .code = c.KEY_N, .text = "Т", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try w.keyboard(key, &held);
    key.action = .repeat;
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    key.sym = 'X';
    key.base = 'x';
    key.text = "X";
    key.action = .press;
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    try std.testing.expectEqual(1, app.open_requests);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[120;6u\x1b[120;6:3u", t.replies.items);
}

test "Control-selected text does not activate a window shortcut" {
    var app: App = .{ .ep = -1, .notify = -1 };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    const key: Wayland.Key = .{ .sym = 'N', .base = 'x', .code = c.KEY_X, .text = "N", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .ctrl = true, .shift = true } };
    try w.keyboard(key, &held);
    try std.testing.expectEqual(0, app.open_requests);
    try std.testing.expectEqualStrings("\x1b[0nN", t.replies.items);
}

test "a silent modifier does not start reporting when Kitty takes over mid-chord" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_Control_L, .base = c.XKB_KEY_Control_L, .code = c.KEY_LEFTCTRL, .text = "", .action = .press, .mods = .{ .ctrl = true }, .consumed = .{} };
    try Window.handle(&w, .{ .key = .{ .input = key, .shortcuts = &held } });
    try t.write("\x1b[>11u");
    key.action = .repeat;
    try w.keyboard(key, &held);
    key.action = .release;
    key.mods = .{};
    try w.keyboard(key, &held);
    key.action = .press;
    key.mods.ctrl = true;
    try w.keyboard(key, &held);
    key.action = .release;
    key.mods = .{};
    try w.keyboard(key, &held);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[57442;5u\x1b[57442;1:3u", t.replies.items);
}

test "a key pressed before Kitty could report it cannot start mid-hold" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_XF86AudioPlay, .base = c.XKB_KEY_XF86AudioPlay, .code = c.KEY_PLAY, .text = "", .action = .press, .mods = .{}, .consumed = .{} };
    try w.keyboard(key, &held);
    try t.write("\x1b[>11u");
    key.action = .repeat;
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    key.action = .press;
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[57428u\x1b[57428;1:3u", t.replies.items);
}

test "a level change cannot turn a consumed key's repeat into history navigation" {
    var app: App = .{ .ep = -1, .notify = -1 };
    var w: Window = .{ .app = &app, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var key: Wayland.Key = .{ .sym = 'N', .base = 'n', .code = c.KEY_N, .text = "N", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } };
    try Window.handle(&w, .{ .key = .{ .input = key, .shortcuts = &held } });
    key.action = .repeat;
    key.sym = c.XKB_KEY_Page_Down;
    key.text = "";
    key.mods.ctrl = false;
    try Window.handle(&w, .{ .key = .{ .input = key, .shortcuts = &held } });
    try std.testing.expectEqual(1, app.open_requests);
    try std.testing.expectEqual(0, t.offset);
    key.action = .release;
    key.sym = 'N';
    key.text = "N";
    try Window.handle(&w, .{ .key = .{ .input = key, .shortcuts = &held } });
    key.action = .repeat;
    try w.keyboard(key, &held);
    try std.testing.expectEqualStrings("\x1b[0nN", t.replies.items);
}

test "a different seat cannot release an extended history shortcut into the PTY" {
    var w: Window = .{ .app = undefined, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var a: std.ArrayList(Wayland.Shortcut) = .empty;
    defer a.deinit(alloc);
    var b: std.ArrayList(Wayland.Shortcut) = .empty;
    defer b.deinit(alloc);
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_Page_Down, .base = c.XKB_KEY_Page_Down, .code = c.KEY_CNT + 1, .text = "", .action = .press, .mods = .{ .shift = true }, .consumed = .{} };
    try w.keyboard(key, &a);
    key.mods.shift = false;
    try w.keyboard(key, &b);
    key.action = .release;
    try w.keyboard(key, &b);
    key.action = .repeat;
    try w.keyboard(key, &a);
    key.action = .release;
    try w.keyboard(key, &a);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[6~", t.replies.items);
}

test "modifier changes never leak consumed repeats, or strand a TUI mouse grab" {
    var w: Window = .{ .app = undefined, .overlay = .{ .grid = pointer_grid }, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n");
    var key: Wayland.Key = .{ .sym = c.XKB_KEY_Page_Down, .code = c.KEY_PAGEDOWN, .base = c.XKB_KEY_Page_Down, .action = .press, .mods = .{ .shift = true }, .consumed = .{}, .text = "" };
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    try w.keyboard(key, &held);
    key.mods.shift = false;
    key.action = .repeat;
    try w.keyboard(key, &held);
    key.action = .release;
    try w.keyboard(key, &held);
    try std.testing.expectEqualStrings("\x1b[0n", t.replies.items);
    try t.write("\x1b[?1002h\x1b[?1006h");
    var p: Wayland.Pointer = .{ .action = .press, .button = 1, .clicks = 1, .x = 29, .y = 20, .dy = 0, .mods = .{} };
    try w.pointer(p);
    p.mods.shift = true;
    p.action = .release;
    try w.pointer(p);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<0;1;1M\x1b[<4;1;1m", t.replies.items);
    p.action = .press;
    try w.pointer(p);
    p.mods.shift = false;
    p.action = .release;
    try w.pointer(p);
    try std.testing.expect(w.selection != .dragging);
    p.action = .wheel;
    p.mods.shift = true;
    p.dy = 3;
    const offset = t.offset;
    try w.pointer(p);
    try std.testing.expectEqual(offset, t.offset);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[<0;1;1M\x1b[<4;1;1m", t.replies.items);
}

test "a custom shortcut owns its release across reload and unbound defaults reach the PTY" {
    var app: App = .{ .ep = -1, .notify = -1 };
    defer app.config.deinit();
    const settings = &app.config.settings;
    try settings.keybind.put(app.config.arena.allocator(), "alt+r=reload-config");
    var w: Window = .{ .app = &app, .bindings = &settings.keybind, .session = .{ .app_fd = -1, .wake_fd = -1, .pty = undefined } };
    const t = &w.session.terminal;
    try t.init(40, 9);
    defer t.deinit();
    try t.write("\x1b[5n\x1b[>11u");
    var held: std.ArrayList(Wayland.Shortcut) = .empty;
    defer held.deinit(alloc);
    var k: Wayland.Key = .{ .sym = 'r', .base = 'r', .code = c.KEY_R, .text = "r", .action = .press, .mods = .{ .alt = true }, .consumed = .{} };
    try w.keyboard(k, &held);
    try std.testing.expectEqual(0, app.reload_at.?);
    settings.keybind = .{};
    k.action = .release;
    try w.keyboard(k, &held);
    try settings.keybind.put(app.config.arena.allocator(), "ctrl+shift+n=unbind");
    try w.keyboard(.{ .sym = 'N', .base = 'n', .code = c.KEY_N, .text = "N", .action = .press, .mods = .{ .ctrl = true, .shift = true }, .consumed = .{ .shift = true } }, &held);
    try std.testing.expectEqual(0, app.open_requests);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[110;6u", t.replies.items);
}

test {
    _ = Config;
    _ = Config.Watch;
    _ = Config.Bindings;
    _ = Session;
    _ = Render;
    _ = Selection;
    _ = Terminal;
    _ = Wayland;
    _ = @import("input.zig");
    _ = @import("font.zig");
    _ = @import("pty.zig");
    _ = @import("atlas.zig");
    _ = @import("shapes.zig");
    _ = @import("gpu.zig");
}
