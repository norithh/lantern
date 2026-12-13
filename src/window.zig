//! a window: one pty-attached child process plus its libghostty terminal
//! state. all child output is parsed through ghostty-vt so the full screen
//! (scrollback, styles, modes, cursor) can be rebuilt any time for attach and
//! window switching.

const std = @import("std");
const posix = @import("sys.zig");
const vt = @import("ghostty-vt");
const altscreen = @import("altscreen.zig");
const oscquery = @import("oscquery.zig");
const ptypkg = @import("pty.zig");
const protocol = @import("protocol.zig");
const kittyfmt = @import("kitty.zig");

const log = std.log.scoped(.window);

pub const Window = struct {
    alloc: std.mem.Allocator,

    /// pty master, -1 once the child is gone
    pty_fd: posix.fd_t,
    child_pid: posix.pid_t,
    dead: bool = false,

    /// default title when the app hasn't set one with an OSC title: the basename
    /// of the dir the child started in, so a tab is named after its folder
    default_title: []const u8,

    /// input for the child that the non-blocking pty master hasn't accepted yet.
    /// the single event loop can't block on a program that isn't reading stdin, so
    /// the unsent tail waits here and is drained on POLLOUT (flushInput).
    in_queue: std.ArrayList(u8) = .empty,

    /// true while this window is the active one of an attached client. decides
    /// whether query responses (DSR, DA, ...) come from the daemon or are left to
    /// the client's real terminal.
    passthrough: bool = false,

    /// true while feeding bytes whose passthrough copy was discarded (see
    /// feedDiscarded), forces daemon-side query responses even when passing
    /// through
    feeding_discarded: bool = false,

    /// background color of the real terminal, reported by an attached client.
    /// lets the daemon answer OSC 11 queries and the color-scheme DSR from inside
    /// the session, where apps can't reach the real terminal. null until a client
    /// reports it.
    term_bg: ?protocol.RgbPayload = null,
    /// an OSC 11 query arrived before any client reported a background. answered
    /// as soon as one does, so a session that asks for the theme the moment it
    /// starts still gets an answer once the attaching client probes its terminal.
    bg_query_pending: bool = false,
    /// strips OSC 11 queries from the child's output so the daemon answers each
    /// exactly once (see oscquery.zig)
    color_filter: oscquery.Filter = .{},

    /// strips alt-screen toggles from passthrough output, the daemon repaints
    /// from terminal state on screen switches instead
    alt_filter: altscreen.Filter = .{ .discard_after_switch = true },

    term: vt.Terminal,
    stream: Stream,

    pub const Stream = vt.TerminalStream;

    /// cap on queued-but-unwritten child input. anything past it is dropped
    /// instead of buffered forever behind a stuck program.
    pub const max_input_queue: usize = 4 * 1024 * 1024;

    /// Window is heap-allocated and pinned: the stream handler keeps a pointer
    /// to term and effects callbacks get the Window back via @fieldParentPtr
    pub fn create(
        io: std.Io,
        alloc: std.mem.Allocator,
        argv: []const []const u8,
        env: *std.process.Environ.Map,
        rows: u16,
        cols: u16,
        cwd: ?[]const u8,
    ) !*Window {
        const self = try alloc.create(Window);
        errdefer alloc.destroy(self);

        const spawned = try ptypkg.spawnInPty(alloc, .{
            .argv = argv,
            .env = env,
            .size = ptypkg.makeWinsize(rows, cols),
            .cwd = cwd,
        });
        errdefer posix.close(spawned.master);
        ptypkg.setNonBlocking(spawned.master);

        self.* = .{
            .alloc = alloc,
            .pty_fd = spawned.master,
            .child_pid = spawned.pid,
            .default_title = try defaultTitle(alloc, argv[0], cwd),
            .term = undefined,
            .stream = undefined,
        };
        errdefer alloc.free(self.default_title);

        self.term = try vt.Terminal.init(io, alloc, .{
            .cols = cols,
            .rows = rows,
            .max_scrollback_bytes = scrollbackBytes(),
        });
        errdefer self.term.deinit(alloc);
        self.setPixelSize(rows, cols);

        var handler: Stream.Handler = .init(&self.term);
        handler.effects = .readonly;
        handler.effects.write_pty = effectWritePty;
        handler.effects.color_scheme = effectColorScheme;
        handler.effects.device_attributes = effectDeviceAttributes;
        handler.effects.size = effectSize;
        handler.effects.xtversion = effectXtversion;
        self.stream = .init(.{ .handler = handler, .allocator = alloc });

        return self;
    }

    /// default title for a new window: basename of the dir its child starts in,
    /// so a new tab is named after the folder you're working in. null cwd means
    /// the child inherits the daemon's dir. falls back to the command's name if
    /// no dir name can be found.
    fn defaultTitle(alloc: std.mem.Allocator, argv0: []const u8, cwd: ?[]const u8) ![]u8 {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        var dir: ?[]const u8 = cwd;
        if (dir == null) dir = posix.getCwd(&cwd_buf) catch null;
        if (dir) |d| {
            const base = std.fs.path.basename(d);
            if (base.len > 0) return alloc.dupe(u8, base);
        }
        return alloc.dupe(u8, std.fs.path.basename(argv0));
    }

    pub fn destroy(self: *Window) void {
        self.stream.deinit();
        self.term.deinit(self.alloc);
        self.in_queue.deinit(self.alloc);
        self.alloc.free(self.default_title);
        if (self.pty_fd >= 0) posix.close(self.pty_fd);
        self.alloc.destroy(self);
    }

    fn fromHandler(handler: *Stream.Handler) *Window {
        const stream: *Stream = @alignCast(@fieldParentPtr("handler", handler));
        return @alignCast(@fieldParentPtr("stream", stream));
    }

    /// query responses generated by the terminal (DSR, DECRQM, ...). when a view
    /// is showing this window and it's passed through, the view's own terminal
    /// sees the query and answers it, so the daemon stays quiet to avoid double
    /// replies. bytes the passthrough discarded never reach that terminal, so
    /// queries among them are answered here after all.
    fn effectWritePty(handler: *Stream.Handler, data: []const u8) void {
        const self = fromHandler(handler);
        if (self.passthrough and !self.feeding_discarded) return;
        if (self.pty_fd < 0) return;
        self.writeInput(data) catch |err| {
            log.warn("window: failed writing query response: {}", .{err});
        };
    }

    // the device attributes response type isn't re-exported by the ghostty-vt
    // root, so derive it from the effects callback signature
    const DeviceAttributes = EffectReturn("device_attributes");

    // the color scheme effect returns an optional ColorScheme, get the enum the
    // same way as the device attributes type above
    const ColorScheme = @typeInfo(EffectReturn("color_scheme")).optional.child;

    pub fn EffectReturn(comptime field_name: []const u8) type {
        const Effects = Stream.Handler.Effects;
        const field = std.meta.fieldInfo(
            Effects,
            @field(std.meta.FieldEnum(Effects), field_name),
        );
        const Fn = @typeInfo(field.type).optional.child;
        return @typeInfo(@typeInfo(Fn).pointer.child).@"fn".return_type.?;
    }

    fn effectDeviceAttributes(handler: *Stream.Handler) DeviceAttributes {
        _ = handler;
        return .{};
    }

    /// answer the color-scheme DSR (CSI ? 996 n) from the reported background's
    /// luminance. null (no reply) until a client reports one, same as ghostty-vt
    /// does for an unknown scheme.
    fn effectColorScheme(handler: *Stream.Handler) ?ColorScheme {
        const self = fromHandler(handler);
        const bg = self.term_bg orelse return null;
        return if (bg.isDark()) .dark else .light;
    }

    fn effectSize(handler: *Stream.Handler) ?vt.size_report.Size {
        const self = fromHandler(handler);
        return .{
            .rows = self.term.rows,
            .columns = self.term.cols,
            .cell_width = 8,
            .cell_height = 16,
        };
    }

    fn effectXtversion(handler: *Stream.Handler) []const u8 {
        _ = handler;
        return "lantern " ++ @import("main.zig").version;
    }

    /// feed child output into the terminal emulator
    pub fn feed(self: *Window, bytes: []const u8) void {
        self.stream.nextSlice(bytes);
    }

    /// feed child output that was dropped from the passthrough stream (everything
    /// after an alt-screen switch until the repaint). the client's real terminal
    /// never sees these bytes, so the daemon has to answer queries in them or the
    /// app blocks waiting on a reply nobody sends.
    pub fn feedDiscarded(self: *Window, bytes: []const u8) void {
        self.feeding_discarded = true;
        defer self.feeding_discarded = false;
        self.stream.nextSlice(bytes);
    }

    /// send bytes to the child. never blocks: what the pty won't take now is
    /// queued (up to max_input_queue) and written by flushInput once the master is
    /// writable again. input that would overflow the queue is dropped.
    pub fn writeInput(self: *Window, bytes: []const u8) !void {
        if (self.pty_fd < 0) return error.WindowDead;
        var rest = bytes;
        // keep ordering, only write directly when nothing is queued
        if (self.in_queue.items.len == 0) rest = try self.writeSome(rest);
        if (rest.len == 0) return;
        if (self.in_queue.items.len + rest.len > max_input_queue) {
            log.warn("window: input queue full, dropping {d} bytes", .{rest.len});
            return;
        }
        try self.in_queue.appendSlice(self.alloc, rest);
    }

    /// whether input is waiting for the pty to become writable
    pub fn wantsWrite(self: *const Window) bool {
        return self.in_queue.items.len > 0;
    }

    /// write queued input as far as the pty takes it
    pub fn flushInput(self: *Window) !void {
        if (self.in_queue.items.len == 0 or self.pty_fd < 0) return;
        const total = self.in_queue.items.len;
        const rest = try self.writeSome(self.in_queue.items);
        const remaining = rest.len;
        if (remaining == 0) {
            self.in_queue.clearAndFree(self.alloc);
            return;
        }
        const off = total - remaining;
        if (off > 0) {
            std.mem.copyForwards(u8, self.in_queue.items[0..remaining], self.in_queue.items[off..]);
            self.in_queue.shrinkRetainingCapacity(remaining);
        }
    }

    /// write until done or the pty would block, returns the unwritten tail
    fn writeSome(self: *Window, bytes: []const u8) ![]const u8 {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = posix.write(self.pty_fd, bytes[off..]) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return err,
            };
            if (n == 0) break;
            off += n;
        }
        return bytes[off..];
    }

    /// copy input to writer with OSC 11 queries removed, answering each. the
    /// answer is the background a client reported, or if none is known yet the
    /// query is recorded and answered later by setBackground. removing it keeps
    /// it from also reaching an attached client's real terminal, which would
    /// answer a second time.
    pub fn filterColorQueries(
        self: *Window,
        input: []const u8,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        const result = try self.color_filter.feed(input, writer);
        for (0..result.background_queries) |_| self.answerBackgroundQuery();
    }

    fn answerBackgroundQuery(self: *Window) void {
        const bg = self.term_bg orelse {
            self.bg_query_pending = true;
            return;
        };
        self.writeBackgroundReply(bg);
    }

    /// record the real terminal's background and answer any query that came in
    /// before it was known
    pub fn setBackground(self: *Window, bg: protocol.RgbPayload) void {
        self.term_bg = bg;
        if (self.bg_query_pending) {
            self.bg_query_pending = false;
            self.writeBackgroundReply(bg);
        }
    }

    fn writeBackgroundReply(self: *Window, bg: protocol.RgbPayload) void {
        if (self.pty_fd < 0) return;
        var buf: [40]u8 = undefined;
        const reply = std.fmt.bufPrint(
            &buf,
            "\x1b]11;rgb:{x:0>4}/{x:0>4}/{x:0>4}\x07",
            .{ bg.r, bg.g, bg.b },
        ) catch return;
        self.writeInput(reply) catch |err| {
            log.warn("window: failed writing OSC 11 reply: {}", .{err});
        };
    }

    /// kitty graphics sizes images in cells from the terminal's pixel size, and
    /// without one an image with no explicit size can't be laid out. use the same
    /// nominal metrics as the ui's view terminals.
    pub fn setPixelSize(self: *Window, rows: u16, cols: u16) void {
        self.term.width_px = @as(u32, cols) * kittyfmt.cell_px_w;
        self.term.height_px = @as(u32, rows) * kittyfmt.cell_px_h;
    }

    pub fn resize(self: *Window, rows: u16, cols: u16) !void {
        try self.term.resize(self.alloc, .{ .cols = cols, .rows = rows });
        self.setPixelSize(rows, cols);
        if (self.pty_fd >= 0) {
            try ptypkg.Pty.setSize(self.pty_fd, ptypkg.makeWinsize(rows, cols));
        }
    }

    pub fn title(self: *Window) []const u8 {
        if (self.term.getTitle()) |t| {
            if (t.len > 0) return t;
        }
        return self.default_title;
    }

    /// whether the active screen has any kitty keyboard flags on. while
    /// attached, the user's terminal mirrors this, so the C-w prefix arrives
    /// CSI-u encoded.
    pub fn kittyKeysActive(self: *Window) bool {
        return self.term.screens.active.kitty_keyboard.current().int() != 0;
    }

    /// whether the app has xterm modifyOtherKeys mode 2 set. while attached the
    /// user's terminal mirrors this (the repaint's keyboard extra replays
    /// CSI > 4 ; 2 m), so on xterm-faithful terminals C-w may arrive as
    /// CSI 27;5;119~.
    pub fn modifyKeysActive(self: *Window) bool {
        return self.term.flags.modify_other_keys_2;
    }

    /// whether the app is on the alternate screen. the passthrough strips
    /// screen toggles so clients can't tell from the byte stream.
    pub fn onAltScreen(self: *Window) bool {
        return self.term.screens.active_key == .alternate;
    }

    /// VT bytes that reproduce this window's visible screen on a freshly
    /// sanitized terminal: contents, styles, cursor and modes
    pub fn repaint(self: *Window, alloc: std.mem.Allocator) ![]u8 {
        var raw: std.Io.Writer.Allocating = .init(alloc);
        defer raw.deinit();

        var formatter: vt.formatter.TerminalFormatter = .init(&self.term, .{ .emit = .vt });
        // repaint the visible screen only. every canvas drops scrolled-off rows
        // (attached clients render in the user terminal's alt screen, ui views keep
        // no scrollback) and the formatter always trims trailing blank rows from its
        // dump. including history scrolls the canvas, so when the screen ends in
        // blank rows the content lands shifted up by the trimmed count, the cursor
        // restore below hits the wrong row, and every relative redraw the app does
        // after that corrupts the client's view.
        formatter.content = .{ .selection = self.screenSelection() };
        formatter.extra = .{
            // keep the client's own palette, emit colors as palette references instead
            // of redefining them
            .palette = false,
            .modes = true,
            .scrolling_region = true,
            .tabstops = true,
            .pwd = false,
            .keyboard = true,
            .screen = .all,
        };
        try raw.writer.print("{f}", .{formatter});

        // the formatter re-emits alt-screen modes when the window is on the alt
        // screen, but the client canvas always shows the active screen, so screen
        // toggles must never reach it
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll(sanitize_sequence);
        // the formatter doesn't emit the title, so without this the client's title
        // would go stale across reattach and window switches
        try writeTitle(self.title(), &out.writer);
        // re-register the real terminal's drop target from the current tab so a view
        // that attaches or switches tabs targets the right session (see
        // writeDndRegistration)
        try self.writeDndRegistration(&out.writer);
        var filter: altscreen.Filter = .{};
        _ = try filter.feed(raw.writer.buffered(), &out.writer);

        // the erase-display above deletes the client's images and the formatter
        // doesn't serialize them, replay them from our state
        {
            var gfx: std.ArrayList(u8) = .empty;
            defer gfx.deinit(alloc);
            try kittyfmt.appendReplay(alloc, &self.term, &gfx);
            try out.writer.writeAll(gfx.items);
        }

        // tabstop and scrolling-region rehydration comes after the screen extras and
        // moves the cursor, so position it last
        try self.writeCursorPos(&out.writer);

        return alloc.dupe(u8, out.writer.buffered());
    }

    /// VT bytes that reproduce this window's scrollback HISTORY (the rows above
    /// the visible screen) as a styled, scrolling stream. a fresh ui-view
    /// terminal that feeds historyReplay() then repaint() ends up with the same
    /// scrollback, so wheel-up pages real history and not an empty buffer. null
    /// if there's no history.
    ///
    /// only ui views ask for this. bytes passed straight through go to the user's
    /// real terminal, where replaying history would dump the whole buffer on their
    /// screen.
    pub fn historyReplay(self: *Window, alloc: std.mem.Allocator) !?[]u8 {
        const pages = &self.term.screens.active.pages;
        const br = pages.getBottomRight(.history) orelse return null; // no history
        const tl = pages.getTopLeft(.history);
        const sel = vt.Selection.init(tl, br, false);

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        // content only (per-cell SGR is part of content emission). no cursor, modes
        // or other state, the repaint that follows sets all that.
        var formatter: vt.formatter.TerminalFormatter = .init(&self.term, .{ .emit = .vt });
        formatter.content = .{ .selection = sel };
        formatter.extra = .none;
        try out.writer.print("{f}", .{formatter});

        // the history selection reproduces as a stream that fills the canvas's
        // visible screen with its last rows, and the repaint that follows opens with
        // ED (erase display), which would drop those still-visible rows. so reset SGR
        // and scroll a full screen so every history row lands in scrollback before
        // the erase. the blank rows left behind are in the visible area, so ED throws
        // them away instead of committing them to scrollback.
        try out.writer.writeAll("\x1b[0m");
        for (0..self.term.rows) |_| try out.writer.writeAll("\r\n");

        const bytes = try alloc.dupe(u8, out.writer.buffered());
        return bytes;
    }

    /// selection covering the visible screen of the active terminal screen, so a
    /// repaint leaves out scrollback history. null (the formatter's
    /// dump-everything default) only if the pins can't resolve, which a sized
    /// terminal never does.
    fn screenSelection(self: *Window) ?vt.Selection {
        const pages = &self.term.screens.active.pages;
        const tl = pages.pin(.{ .active = .{ .x = 0, .y = 0 } }) orelse return null;
        const br = pages.pin(.{ .active = .{
            .x = self.term.cols - 1,
            .y = self.term.rows - 1,
        } }) orelse return null;
        return vt.Selection.init(tl, br, false);
    }

    fn writeCursorPos(self: *Window, writer: *std.Io.Writer) !void {
        const cursor = &self.term.screens.active.cursor;
        var row: usize = cursor.y;
        var col: usize = cursor.x;
        // CUP is relative to the scrolling region in origin mode
        if (self.term.modes.get(.origin)) {
            row -|= self.term.scrolling_region.top;
            col -|= self.term.scrolling_region.left;
        }
        try writer.print("\x1b[{d};{d}H", .{ row + 1, col + 1 });
    }

    /// OSC 72 bytes that re-advertise this window to a freshly attached or newly
    /// focused view's real terminal as its drop target, or clear a stale one when
    /// the app isn't accepting drops. live registration is relayed by the view
    /// itself, this covers state it never saw because it was set before attach or
    /// while the tab was in the background.
    fn writeDndRegistration(self: *Window, writer: *std.Io.Writer) !void {
        const dnd = self.term.kitty_dnd orelse {
            try writer.writeAll("\x1b]72;t=A\x1b\\");
            return;
        };
        try writer.writeAll("\x1b]72;t=a");
        if (dnd.drop.client_id != 0) {
            try writer.print(":i={d}", .{dnd.drop.client_id});
        }
        try writer.writeByte(';');
        try writer.writeAll(dnd.drop.registered_mimes.items);
        try writer.writeAll("\x1b\\");
    }
};

/// default scrollback per terminal, in bytes of libghostty page memory
const default_scrollback: usize = 512 * 1024;
/// upper bound for LANTERN_SCROLLBACK. scrollback is replayed to a client on
/// attach and the daemon drops a client whose queue passes 8 MiB, so history
/// has to stay well below that.
const max_scrollback: usize = 4 * 1024 * 1024;

/// scrollback size for new terminals: $LANTERN_SCROLLBACK (bytes) if it's a
/// valid number, clamped to max_scrollback, else the default
pub fn scrollbackBytes() usize {
    const text = posix.getenv("LANTERN_SCROLLBACK") orelse return default_scrollback;
    const n = std.fmt.parseInt(usize, text, 10) catch return default_scrollback;
    return std.math.clamp(n, 0, max_scrollback);
}

/// OSC 2: set the client terminal's window title. control bytes are dropped
/// so the title can't end or corrupt the sequence.
fn writeTitle(title: []const u8, writer: *std.Io.Writer) !void {
    try writer.writeAll("\x1b]2;");
    for (title) |byte| {
        if (byte < 0x20 or byte == 0x7f) continue;
        try writer.writeByte(byte);
    }
    try writer.writeByte(0x07);
}

/// resets every piece of terminal state a window's repaint or passthrough may
/// have changed, without touching the screen choice or the saved cursor.
/// DECSTR is avoided on purpose: it clears the cursor position that 1049h
/// saved, which the client needs for the final 1049l restore on detach.
pub const reset_state_sequence =
    "\x0f\x1b(B" ++ // locking shift and G0 charset to ASCII
    "\x1b[0m" ++ // SGR reset
    "\x1b[0 q" ++ // default cursor style
    "\x1b[?1l\x1b[?5l\x1b[?6l\x1b[?7h" ++ // cursor keys, reverse video, origin, autowrap
    "\x1b[4l" ++ // insert mode off
    "\x1b[r\x1b[?69l" ++ // scrolling margins reset
    "\x1b[?25h" ++ // cursor visible
    "\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l" ++ // mouse off
    "\x1b[?2004l" ++ // bracketed paste off
    "\x1b[?1004l" ++ // focus reporting off
    "\x1b[>4;0m" ++ // modifyOtherKeys off
    "\x1b[=0;1u"; // kitty keyboard flags cleared

/// repaint preamble: reset state, then clear the client canvas. the canvas is
/// the client terminal's own alt screen, so no screen toggles belong here.
pub const sanitize_sequence = reset_state_sequence ++ "\x1b[H\x1b[2J";

test "defaultTitle names a tab for the last path component only" {
    const alloc = std.testing.allocator;

    // never the whole path, just the final folder name
    const cases = [_]struct { cwd: []const u8, want: []const u8 }{
        .{ .cwd = "/home/dev", .want = "dev" },
        .{ .cwd = "/home/jet/dev/lantern", .want = "lantern" },
        .{ .cwd = "/home/dev/", .want = "dev" },
        .{ .cwd = "/home/dev/my-project", .want = "my-project" },
    };
    for (cases) |case| {
        const title = try Window.defaultTitle(alloc, "/bin/sh", case.cwd);
        defer alloc.free(title);
        try std.testing.expectEqualStrings(case.want, title);
    }
}

test "window state machine without a child" {
    // exercise the terminal and stream wiring directly (no pty), built the same
    // way Window.create does
    const alloc = std.testing.allocator;

    var term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    stream.nextSlice("hello \x1b[1;31mred\x1b[0m\r\nline2");

    const plain = try term.plainString(alloc);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "hello red") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain, "line2") != null);

    // styled repaint contains the bold+red SGR introducer and the content
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var formatter: vt.formatter.TerminalFormatter = .init(&term, .{ .emit = .vt });
    formatter.extra = .{
        .palette = false,
        .modes = true,
        .scrolling_region = true,
        .tabstops = false,
        .pwd = false,
        .keyboard = true,
        .screen = .all,
    };
    try out.writer.print("{f}", .{formatter});
    const repainted = out.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, repainted, "red") != null);
    try std.testing.expect(std.mem.indexOf(u8, repainted, "\x1b[") != null);
}

test "repaint reproduces the screen once output has scrolled" {
    // the shape every frame-based TUI leaves behind (Claude Code's idle prompt
    // is the case that found it): output has scrolled into history, then the app
    // redraws a short frame at the top and erases the rest, leaving trailing blank
    // rows below the cursor. the repaint has to land every row and the cursor
    // exactly where the emulator has them, or every later relative redraw by the
    // app corrupts the client's view.
    const alloc = std.testing.allocator;

    var win: Window = .{
        .alloc = alloc,
        .pty_fd = -1,
        .child_pid = -1,
        .default_title = "test",
        .term = try vt.Terminal.init(std.testing.io, alloc, .{
            .cols = 20,
            .rows = 5,
            .max_scrollback_bytes = 512 * 1024,
        }),
        .stream = undefined,
    };
    defer win.term.deinit(alloc);
    var stream = win.term.vtStream();
    defer stream.deinit();

    // eight lines scroll three into history, then a two-row frame is drawn and
    // everything below erased: screen is L4, "lantern>" and three blank rows,
    // cursor after the "lantern>"
    stream.nextSlice("L1\r\nL2\r\nL3\r\nL4\r\nL5\r\nL6\r\nL7\r\nL8");
    stream.nextSlice("\x1b[2;1Hlantern>\x1b[0J");

    const bytes = try win.repaint(alloc);
    defer alloc.free(bytes);

    // replay on a fresh terminal of the same size, standing in for an attached
    // client's alt-screen canvas or a ui view
    var canvas = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer canvas.deinit(alloc);
    var canvas_stream = canvas.vtStream();
    defer canvas_stream.deinit();
    canvas_stream.nextSlice(bytes);

    const want = try win.term.plainString(alloc);
    defer alloc.free(want);
    const got = try canvas.plainString(alloc);
    defer alloc.free(got);
    try std.testing.expectEqualStrings(want, got);

    const want_cursor = win.term.screens.active.cursor;
    const got_cursor = canvas.screens.active.cursor;
    try std.testing.expectEqual(want_cursor.y, got_cursor.y);
    try std.testing.expectEqual(want_cursor.x, got_cursor.x);
}

test "repaint re-advertises the drop target and clears it when unregistered" {
    const alloc = std.testing.allocator;

    var win: Window = .{
        .alloc = alloc,
        .pty_fd = -1,
        .child_pid = -1,
        .default_title = "test",
        .term = try vt.Terminal.init(std.testing.io, alloc, .{
            .cols = 20,
            .rows = 5,
            .max_scrollback_bytes = 512 * 1024,
        }),
        .stream = undefined,
    };
    defer win.term.deinit(alloc);
    var stream = win.term.vtStream();
    defer stream.deinit();

    // nothing registered: the repaint tells the host to stop targeting this tab,
    // which clears a registration left by the tab we came from
    {
        const bytes = try win.repaint(alloc);
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b]72;t=A\x1b\\") != null);
    }

    // the app registers with a MIME list and a multiplexer id
    stream.nextSlice("\x1b]72;t=a:i=3;text/plain text/uri-list\x1b\\");
    try std.testing.expect(win.term.kitty_dnd != null);
    {
        const bytes = try win.repaint(alloc);
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.indexOf(
            u8,
            bytes,
            "\x1b]72;t=a:i=3;text/plain text/uri-list\x1b\\",
        ) != null);
    }

    // unregistering clears it again
    stream.nextSlice("\x1b]72;t=A\x1b\\");
    try std.testing.expect(win.term.kitty_dnd == null);
    {
        const bytes = try win.repaint(alloc);
        defer alloc.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b]72;t=A\x1b\\") != null);
    }
}

test "historyReplay reconstructs scrollback for a ui view canvas" {
    // a switched-to ui view starts with an empty terminal. feeding
    // historyReplay() then repaint() has to leave it with the same scrollback the
    // daemon window has, so wheel-up pages real history.
    const alloc = std.testing.allocator;

    var win: Window = .{
        .alloc = alloc,
        .pty_fd = -1,
        .child_pid = -1,
        .default_title = "test",
        .term = try vt.Terminal.init(std.testing.io, alloc, .{
            .cols = 20,
            .rows = 5,
            .max_scrollback_bytes = 512 * 1024,
        }),
        .stream = undefined,
    };
    defer win.term.deinit(alloc);
    var stream = win.term.vtStream();
    defer stream.deinit();

    // ten lines on a five-row screen: five scroll into history, five stay
    // visible. the first row has color, to show styling survives the round trip.
    stream.nextSlice("\x1b[31mL1\x1b[0m\r\nL2\r\nL3\r\nL4\r\nL5\r\nL6\r\nL7\r\nL8\r\nL9\r\nL10");

    const history = (try win.historyReplay(alloc)) orelse return error.TestUnexpectedResult;
    defer alloc.free(history);
    // the colored history row keeps its SGR
    try std.testing.expect(std.mem.indexOf(u8, history, "\x1b[") != null);

    const repaint = try win.repaint(alloc);
    defer alloc.free(repaint);

    // a fresh canvas, standing in for a ui view's terminal
    var canvas = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5, .max_scrollback_bytes = 512 * 1024 });
    defer canvas.deinit(alloc);
    var canvas_stream = canvas.vtStream();
    defer canvas_stream.deinit();
    canvas_stream.nextSlice(history);
    canvas_stream.nextSlice(repaint);

    // full dump (history + visible) matches: same scrollback as the window, no
    // blank gap
    const want_full = try win.term.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(want_full);
    const got_full = try canvas.screens.active.dumpStringAlloc(alloc, .{ .screen = .{} });
    defer alloc.free(got_full);
    try std.testing.expectEqualStrings(want_full, got_full);

    // the viewport is still at the live bottom
    const want_screen = try win.term.plainString(alloc);
    defer alloc.free(want_screen);
    const got_screen = try canvas.plainString(alloc);
    defer alloc.free(got_screen);
    try std.testing.expectEqualStrings(want_screen, got_screen);
}

test "historyReplay returns null without scrollback" {
    const alloc = std.testing.allocator;
    var win: Window = .{
        .alloc = alloc,
        .pty_fd = -1,
        .child_pid = -1,
        .default_title = "test",
        .term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5, .max_scrollback_bytes = 512 * 1024 }),
        .stream = undefined,
    };
    defer win.term.deinit(alloc);
    var stream = win.term.vtStream();
    defer stream.deinit();
    // two lines, nothing scrolled off, so no history
    stream.nextSlice("hello\r\nworld");
    try std.testing.expect((try win.historyReplay(alloc)) == null);
}

test "title set via OSC is tracked and emitted sanitized" {
    const alloc = std.testing.allocator;

    var term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5 });
    defer term.deinit(alloc);
    var stream = term.vtStream();
    defer stream.deinit();

    stream.nextSlice("\x1b]2;my title\x07");
    try std.testing.expectEqualStrings("my title", term.getTitle().?);

    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writeTitle(term.getTitle().?, &writer);
    try std.testing.expectEqualStrings("\x1b]2;my title\x07", writer.buffered());

    // control bytes in a title can't break out of the sequence
    writer = std.Io.Writer.fixed(&buf);
    try writeTitle("a\x1b\x07b\x7f!", &writer);
    try std.testing.expectEqualStrings("\x1b]2;ab!\x07", writer.buffered());
}

/// childless window whose pty master is the write end of a pipe, so a test
/// can read back whatever the window writes to the child
fn testWindowWithPipe(alloc: std.mem.Allocator, read_fd: *posix.fd_t) !Window {
    const fds = try posix.pipe();
    read_fd.* = fds[0];
    return .{
        .alloc = alloc,
        .pty_fd = fds[1],
        .child_pid = -1,
        .default_title = "test",
        .term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5 }),
        .stream = undefined,
    };
}

test "OSC 11 background query is answered from the reported background" {
    const alloc = std.testing.allocator;
    var read_fd: posix.fd_t = undefined;
    var win = try testWindowWithPipe(alloc, &read_fd);
    defer posix.close(read_fd);
    defer posix.close(win.pty_fd);
    defer win.term.deinit(alloc);

    // a query before any background is known is deferred, not dropped
    var sink: [16]u8 = undefined;
    var w = std.Io.Writer.fixed(&sink);
    try win.filterColorQueries("\x1b]11;?\x07", &w);
    try std.testing.expectEqualStrings("", w.buffered()); // query stripped
    try std.testing.expect(win.bg_query_pending);

    // learning the background answers the pending query
    win.setBackground(.{ .r = 0xffff, .g = 0xffff, .b = 0xffff });
    try std.testing.expect(!win.bg_query_pending);
    var buf: [64]u8 = undefined;
    const n = try posix.read(read_fd, &buf);
    try std.testing.expectEqualStrings("\x1b]11;rgb:ffff/ffff/ffff\x07", buf[0..n]);

    // a later query is answered right away now that the color is known
    w = std.Io.Writer.fixed(&sink);
    try win.filterColorQueries("\x1b]11;?\x07", &w);
    const n2 = try posix.read(read_fd, &buf);
    try std.testing.expectEqualStrings("\x1b]11;rgb:ffff/ffff/ffff\x07", buf[0..n2]);
}

test "color-scheme DSR answered from background luminance" {
    const alloc = std.testing.allocator;
    var read_fd: posix.fd_t = undefined;
    var win = try testWindowWithPipe(alloc, &read_fd);
    defer posix.close(read_fd);
    defer posix.close(win.pty_fd);
    defer win.term.deinit(alloc);

    // wire the real handler so CSI ? 996 n goes through effectColorScheme
    var handler: Window.Stream.Handler = .init(&win.term);
    handler.effects = .readonly;
    handler.effects.write_pty = Window.effectWritePty;
    handler.effects.color_scheme = Window.effectColorScheme;
    win.stream = .init(.{ .handler = handler, .allocator = alloc });
    defer win.stream.deinit();

    // a light background reports color scheme 2 (light)
    win.setBackground(.{ .r = 0xffff, .g = 0xffff, .b = 0xffff });
    win.feed("\x1b[?996n");
    var buf: [32]u8 = undefined;
    const n = try posix.read(read_fd, &buf);
    try std.testing.expectEqualStrings("\x1b[?997;2n", buf[0..n]);

    // a dark background reports color scheme 1 (dark)
    win.setBackground(.{ .r = 0x1e1e, .g = 0x1e1e, .b = 0x2222 });
    win.feed("\x1b[?996n");
    const n2 = try posix.read(read_fd, &buf);
    try std.testing.expectEqualStrings("\x1b[?997;1n", buf[0..n2]);
}

test "writeInput queues what a full PTY refuses and flushInput drains it in order" {
    const alloc = std.testing.allocator;
    // a non-blocking pipe stands in for the pty master: a full pipe refuses
    // writes (WouldBlock) like a pty whose program isn't reading. a blocking
    // write here would hang the test, which is the regression (it froze the
    // whole daemon).
    const fds = try posix.pipe2(.{ .NONBLOCK = true });
    defer posix.close(fds[0]);
    defer posix.close(fds[1]);

    var win: Window = .{
        .alloc = alloc,
        .pty_fd = fds[1],
        .child_pid = -1,
        .default_title = "test",
        .term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = 20, .rows = 5 }),
        .stream = undefined,
    };
    defer win.term.deinit(alloc);
    defer win.in_queue.deinit(alloc);

    const chunk_rep: [64][16]u8 = @splat("0123456789abcdef".*);
    const chunk = std.mem.sliceAsBytes(&chunk_rep); // 1 KiB
    const chunks = 512; // 512 KiB: far more than a pipe holds
    for (0..chunks) |_| try win.writeInput(chunk);
    try std.testing.expect(win.wantsWrite());

    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    var buf: [4096]u8 = undefined;
    var guard: usize = 0;
    while (got.items.len < chunk.len * chunks) {
        try win.flushInput();
        const n = posix.read(fds[0], &buf) catch |err| switch (err) {
            error.WouldBlock => {
                guard += 1;
                try std.testing.expect(guard < 1_000_000);
                continue;
            },
            else => return err,
        };
        try got.appendSlice(alloc, buf[0..n]);
    }
    try std.testing.expect(!win.wantsWrite());
    for (got.items, 0..) |b, k| try std.testing.expectEqual(chunk[k % chunk.len], b);
}
