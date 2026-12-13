//! client-side terminal plumbing shared with the ui: daemon socket
//! connection, startup OSC 11 background probe, raw-mode setup, and the
//! held-key drain that runs when the terminal is handed back.

const std = @import("std");
const posix = @import("sys.zig");

const protocol = @import("protocol.zig");
const keys = @import("keys.zig");

/// how long to wait for the terminal to answer the startup OSC 11 probe.
/// terminals that support it answer in a few ms and the probe returns as soon
/// as the reply arrives, so this only delays a terminal that never answers.
const probe_timeout_ms = 150;
const probe_timeout_ssh_ms = 1500;

pub fn connect(alloc: std.mem.Allocator, socket_path: []const u8) !posix.fd_t {
    _ = alloc;
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(fd);
    var addr: posix.sockaddr.un = .{ .family = posix.AF.UNIX, .path = undefined };
    if (socket_path.len >= addr.path.len) return error.NameTooLong;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..socket_path.len], socket_path);
    try posix.connect(fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.un));
    return fd;
}

/// ask the real terminal for its background color with OSC 11 and parse the
/// reply. null if it doesn't answer within probe_timeout_ms, or if a pending
/// signal (resize/quit) on signal_fd cuts the probe short so the caller can
/// handle it. bytes read while waiting that aren't the reply (e.g. a key
/// typed during startup) are left in scratch[0..leftover_len.*] for the caller
/// to forward as input. pass -1 for signal_fd to skip the signal check.
pub fn probeBackground(
    tty: posix.fd_t,
    signal_fd: posix.fd_t,
    scratch: []u8,
    leftover_len: *usize,
) ?protocol.RgbPayload {
    leftover_len.* = 0;
    // the query goes out on stdout and the reply comes in on the input fd. for
    // the ui these are the same tty.
    protocol.writeAll(posix.STDOUT_FILENO, "\x1b]11;?\x07") catch return null;

    const over_ssh = posix.getenv("SSH_CONNECTION") != null or posix.getenv("SSH_TTY") != null;
    const timeout_ms: i64 = if (over_ssh) probe_timeout_ssh_ms else probe_timeout_ms;
    const deadline = posix.milliTimestamp() + timeout_ms;
    var len: usize = 0;
    while (len < scratch.len) {
        const now = posix.milliTimestamp();
        if (now >= deadline) break;
        var fds = [_]posix.pollfd{
            .{ .fd = tty, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = signal_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, @intCast(deadline - now)) catch break;
        if (ready == 0) break;
        // a pending signal has to reach the caller's loop without delay, stop
        // probing and leave it queued
        if (fds[1].revents != 0) break;
        if (fds[0].revents == 0) continue;
        const n = posix.read(tty, scratch[len..]) catch break;
        if (n == 0) break;
        len += n;
        if (findOsc11Reply(scratch[0..len])) |span| {
            const color = parseOsc11Reply(scratch[span.start..span.end]);
            // drop the reply from the buffer, keep anything else (typed input) as
            // leftover for the caller to forward
            const removed = span.end - span.start;
            std.mem.copyForwards(u8, scratch[span.start..], scratch[span.end..len]);
            leftover_len.* = len - removed;
            return color;
        }
    }
    leftover_len.* = len;
    return null;
}

pub const CellPx = struct { w: u32, h: u32 };

const Span = struct { start: usize, end: usize };

/// ask the real terminal for its cell size in pixels (XTWINOPS 16 t). the
/// tty's own pixel fields are often empty over ssh, mosh or inside another
/// multiplexer, but the terminal still answers the query.
///
/// a primary device attributes request (CSI c) goes right after it. every
/// terminal answers that one, and answers come back in order, so seeing it
/// means the cell size reply either already arrived or never will. that way a
/// terminal without XTWINOPS costs one round trip, not a full timeout.
///
/// null if the size is unknown, or a pending signal on signal_fd cuts the probe
/// short. other bytes read while waiting (typed input) are left in
/// scratch[0..leftover_len.*] for the caller to forward.
pub fn probeCellSize(
    tty: posix.fd_t,
    signal_fd: posix.fd_t,
    scratch: []u8,
    leftover_len: *usize,
) ?CellPx {
    leftover_len.* = 0;
    protocol.writeAll(posix.STDOUT_FILENO, "\x1b[16t\x1b[c") catch return null;

    const over_ssh = posix.getenv("SSH_CONNECTION") != null or posix.getenv("SSH_TTY") != null;
    const timeout_ms: i64 = if (over_ssh) probe_timeout_ssh_ms else probe_timeout_ms;
    const deadline = posix.milliTimestamp() + timeout_ms;
    var len: usize = 0;
    while (len < scratch.len) {
        const now = posix.milliTimestamp();
        if (now >= deadline) break;
        var fds = [_]posix.pollfd{
            .{ .fd = tty, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = signal_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, @intCast(deadline - now)) catch break;
        if (ready == 0) break;
        if (fds[1].revents != 0) break;
        if (fds[0].revents == 0) continue;
        const n = posix.read(tty, scratch[len..]) catch break;
        if (n == 0) break;
        len += n;

        const da1 = findDa1Reply(scratch[0..len]) orelse continue;
        len = removeSpan(scratch, len, da1);
        var cell: ?CellPx = null;
        if (findWinopsReply(scratch[0..len], 6)) |reply| {
            len = removeSpan(scratch, len, .{ .start = reply.start, .end = reply.end });
            if (reply.w > 0 and reply.h > 0) cell = .{ .w = reply.w, .h = reply.h };
        }
        leftover_len.* = len;
        return cell;
    }
    leftover_len.* = len;
    return null;
}

/// what an XTVERSION reply says the real terminal is, already mapped to the
/// names apps expect in TERM_PROGRAM
pub const TermId = struct {
    program_buf: [24]u8 = undefined,
    program_len: usize = 0,
    version_buf: [48]u8 = undefined,
    version_len: usize = 0,

    pub fn program(self: *const TermId) []const u8 {
        return self.program_buf[0..self.program_len];
    }

    pub fn version(self: *const TermId) []const u8 {
        return self.version_buf[0..self.version_len];
    }
};

/// XTVERSION name -> the value that terminal puts in TERM_PROGRAM. a terminal
/// not listed (or one that doesn't set TERM_PROGRAM itself, like kitty) is left
/// alone, so nothing is invented for it.
const term_program_names = [_]struct { name: []const u8, program: []const u8 }{
    .{ .name = "ghostty", .program = "ghostty" },
    .{ .name = "WezTerm", .program = "WezTerm" },
    .{ .name = "iTerm2", .program = "iTerm.app" },
    .{ .name = "foot", .program = "foot" },
    .{ .name = "tmux", .program = "tmux" },
};

/// find a complete XTVERSION reply (ESC P > | text ESC \) and return the span of
/// the whole sequence
fn findXtversionReply(data: []const u8) ?Span {
    const marker = "\x1bP>|";
    const start = std.mem.indexOf(u8, data, marker) orelse return null;
    const st = std.mem.indexOfPos(u8, data, start + marker.len, "\x1b\\") orelse return null;
    return .{ .start = start, .end = st + 2 };
}

/// parse the text of an XTVERSION reply: "name version" (ghostty, WezTerm,
/// iTerm2) or "name(version)" (xterm, kitty, tmux). null if the terminal isn't
/// one we map.
pub fn parseXtversion(reply: []const u8) ?TermId {
    const prefix = "\x1bP>|";
    if (!std.mem.startsWith(u8, reply, prefix)) return null;
    var text = reply[prefix.len..];
    if (std.mem.endsWith(u8, text, "\x1b\\")) text = text[0 .. text.len - 2];
    text = std.mem.trim(u8, text, " ");

    const name_end = std.mem.indexOfAny(u8, text, " (") orelse text.len;
    const name = text[0..name_end];
    var rest = std.mem.trim(u8, text[name_end..], " ");
    if (rest.len > 0 and rest[0] == '(') {
        rest = rest[1..];
        if (std.mem.indexOfScalar(u8, rest, ')')) |close| rest = rest[0..close];
    }

    for (term_program_names) |entry| {
        if (!std.mem.eql(u8, name, entry.name)) continue;
        var id: TermId = .{};
        id.program_len = @min(entry.program.len, id.program_buf.len);
        @memcpy(id.program_buf[0..id.program_len], entry.program[0..id.program_len]);
        // keep only printable, shell-safe bytes of the version: it ends up in an
        // environment variable
        for (rest) |ch| {
            if (id.version_len == id.version_buf.len) break;
            if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_' or ch == '+') {
                id.version_buf[id.version_len] = ch;
                id.version_len += 1;
            }
        }
        return id;
    }
    return null;
}

/// ask the real terminal what it is with XTVERSION (CSI > 0 q), so TERM_PROGRAM
/// can be set in tabs when the environment doesn't carry it (over ssh the
/// variable stays on the local machine). like probeCellSize, a primary device
/// attributes request goes right after it: every terminal answers that, in
/// order, so a terminal without XTVERSION costs one round trip, not a timeout.
///
/// null if the terminal didn't answer or isn't one we map, or a pending signal
/// on signal_fd cuts the probe short. other bytes read while waiting (typed
/// input) are left in scratch[0..leftover_len.*] for the caller to forward.
pub fn probeTermProgram(
    tty: posix.fd_t,
    signal_fd: posix.fd_t,
    scratch: []u8,
    leftover_len: *usize,
) ?TermId {
    leftover_len.* = 0;
    protocol.writeAll(posix.STDOUT_FILENO, "\x1b[>0q\x1b[c") catch return null;

    const over_ssh = posix.getenv("SSH_CONNECTION") != null or posix.getenv("SSH_TTY") != null;
    const timeout_ms: i64 = if (over_ssh) probe_timeout_ssh_ms else probe_timeout_ms;
    const deadline = posix.milliTimestamp() + timeout_ms;
    var len: usize = 0;
    while (len < scratch.len) {
        const now = posix.milliTimestamp();
        if (now >= deadline) break;
        var fds = [_]posix.pollfd{
            .{ .fd = tty, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = signal_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, @intCast(deadline - now)) catch break;
        if (ready == 0) break;
        if (fds[1].revents != 0) break;
        if (fds[0].revents == 0) continue;
        const n = posix.read(tty, scratch[len..]) catch break;
        if (n == 0) break;
        len += n;

        const da1 = findDa1Reply(scratch[0..len]) orelse continue;
        len = removeSpan(scratch, len, da1);
        var id: ?TermId = null;
        if (findXtversionReply(scratch[0..len])) |reply| {
            id = parseXtversion(scratch[reply.start..reply.end]);
            len = removeSpan(scratch, len, reply);
        }
        leftover_len.* = len;
        return id;
    }
    leftover_len.* = len;
    return null;
}

/// drop span from buf[0..len] and return the new length
fn removeSpan(buf: []u8, len: usize, span: Span) usize {
    std.mem.copyForwards(u8, buf[span.start..], buf[span.end..len]);
    return len - (span.end - span.start);
}

/// find a complete primary device attributes reply (ESC [ ? params c)
fn findDa1Reply(data: []const u8) ?Span {
    const marker = "\x1b[?";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, data, from, marker)) |start| {
        from = start + marker.len;
        var i = from;
        while (i < data.len and ((data[i] >= '0' and data[i] <= '9') or data[i] == ';')) : (i += 1) {}
        if (i < data.len and data[i] == 'c') return .{ .start = start, .end = i + 1 };
    }
    return null;
}

const WinopsReply = struct { start: usize, end: usize, h: u32, w: u32 };

/// find a complete XTWINOPS size reply (ESC [ kind ; height ; width t)
fn findWinopsReply(data: []const u8, kind: u32) ?WinopsReply {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, data, from, "\x1b[")) |start| {
        from = start + 2;
        var i = from;
        var nums: [3]u32 = undefined;
        var n: usize = 0;
        parse: while (n < 3) : (n += 1) {
            const digits_start = i;
            var v: u32 = 0;
            while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
                v = v *| 10 +| (data[i] - '0');
            }
            if (i == digits_start) break :parse;
            nums[n] = v;
            if (n < 2) {
                if (i >= data.len or data[i] != ';') break :parse;
                i += 1;
            }
        }
        if (n < 3) continue;
        if (i >= data.len or data[i] != 't') continue;
        if (nums[0] != kind) continue;
        return .{ .start = start, .end = i + 1, .h = nums[1], .w = nums[2] };
    }
    return null;
}

const Osc11Span = struct { start: usize, end: usize };

/// find a complete OSC 11 reply (ESC ] 11 ; ... BEL|ST) in data and return
/// its span, terminator included
fn findOsc11Reply(data: []const u8) ?Osc11Span {
    const marker = "\x1b]11;";
    const start = std.mem.indexOf(u8, data, marker) orelse return null;
    const body = data[start + marker.len ..];
    if (std.mem.indexOfScalar(u8, body, 0x07)) |bel| {
        return .{ .start = start, .end = start + marker.len + bel + 1 };
    }
    if (std.mem.indexOf(u8, body, "\x1b\\")) |st| {
        return .{ .start = start, .end = start + marker.len + st + 2 };
    }
    return null;
}

/// parse an OSC 11 reply (ESC ] 11 ; rgb:R/G/B with BEL or ST) into 16-bit
/// RGB. each channel can be 1-4 hex digits and is scaled up. null for
/// anything unrecognized.
pub fn parseOsc11Reply(data: []const u8) ?protocol.RgbPayload {
    const marker = "\x1b]11;";
    const start = std.mem.indexOf(u8, data, marker) orelse return null;
    var body = data[start + marker.len ..];
    if (std.mem.indexOfScalar(u8, body, 0x07)) |bel| {
        body = body[0..bel];
    } else if (std.mem.indexOf(u8, body, "\x1b\\")) |st| {
        body = body[0..st];
    }
    const rgb_prefix = "rgb:";
    if (!std.mem.startsWith(u8, body, rgb_prefix)) return null;
    var it = std.mem.splitScalar(u8, body[rgb_prefix.len..], '/');
    const r = parseChannel(it.next() orelse return null) orelse return null;
    const g = parseChannel(it.next() orelse return null) orelse return null;
    const b = parseChannel(it.next() orelse return null) orelse return null;
    if (it.next() != null) return null;
    return .{ .r = r, .g = g, .b = b };
}

fn parseChannel(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 4) return null;
    const v = std.fmt.parseInt(u16, s, 16) catch return null;
    const wide: u32 = v;
    return switch (s.len) {
        1 => @intCast(wide * 0x1111), // 0xF  -> 0xFFFF
        2 => @intCast(wide * 0x101), // 0xFF -> 0xFFFF
        3 => @intCast((wide * 0xffff) / 0xfff), // 0xFFF -> 0xFFFF
        else => @intCast(wide), // already 16-bit
    };
}

/// set up a termios for raw byte-at-a-time input. shared with the ui client,
/// which manages its own terminal lifecycle.
pub fn rawMode(t: *posix.termios) void {
    t.iflag.IGNBRK = false;
    t.iflag.BRKINT = false;
    t.iflag.PARMRK = false;
    t.iflag.ISTRIP = false;
    t.iflag.INLCR = false;
    t.iflag.IGNCR = false;
    t.iflag.ICRNL = false;
    t.iflag.IXON = false;
    t.oflag.OPOST = false;
    t.lflag.ECHO = false;
    t.lflag.ECHONL = false;
    t.lflag.ICANON = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;
    t.cflag.CSIZE = .CS8;
    t.cflag.PARENB = false;
    t.cc[@intFromEnum(posix.V.MIN)] = 1;
    t.cc[@intFromEnum(posix.V.TIME)] = 0;
}

/// read and throw away terminal input until it goes quiet.
///
/// when a detach comes from a key the user is still holding, the terminal
/// keeps sending input after the daemon has already decided to detach: key
/// auto-repeats, kitty release reports, impatient re-presses, and over a
/// remote link anything in flight. the final TCSAFLUSH only discards what's
/// already in the tty queue, so without this wait the tail lands in the shell
/// that gets the terminal back: a stray `d` at the prompt, or a leaked C-d
/// that EOFs the login shell and ends the ssh session.
///
/// runs while the terminal is still raw so discarded bytes aren't echoed. two
/// timers bound the wait: guard_ms covers the silence between the triggering
/// press and the first auto-repeat (repeat delays reach ~660ms on common
/// setups, so EOF-dangerous detaches use the long guard), then each absorbed
/// chunk extends the wait by a short tail until input stays quiet, all capped
/// at drain_cap_ms. on terminals that report key releases (the kitty
/// protocol, which restoreTty turns on for the drain), the trigger key's
/// release ends the wait at once and the timers are just a fallback.
fn drainInput(tty: posix.fd_t, guard_ms: i64, trigger_cp: u32) void {
    const start = posix.milliTimestamp();
    const cap = start + drain_cap_ms;
    var deadline = start + guard_ms;
    var buf: [256]u8 = undefined;
    var scan: ReleaseScan = .{ .want_cp = trigger_cp };
    while (true) {
        const now = posix.milliTimestamp();
        const until = @min(deadline, cap);
        if (now >= until) return;
        var fds = [_]posix.pollfd{
            .{ .fd = tty, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, @intCast(until - now)) catch return;
        if (ready == 0) return;
        const n = posix.read(tty, &buf) catch return;
        if (n == 0) return;
        // the trigger key's kitty release means the user let go, no more repeats
        // can come, so stop draining now
        if (scan.feed(buf[0..n])) return;
        deadline = @max(deadline, posix.milliTimestamp() + drain_tail_ms);
    }
}

/// scans drained input for a kitty release event of the key that triggered
/// the detach. keeps CSI parse state between calls so a sequence split
/// across reads is still caught.
const ReleaseScan = struct {
    /// CSI parse state: 0 idle, 1 after ESC, 2 inside the CSI body
    state: u8 = 0,
    body: [40]u8 = undefined,
    body_len: usize = 0,
    /// effective codepoint whose release ends the drain, 0 matches any release
    want_cp: u32,

    fn feed(self: *ReleaseScan, bytes: []const u8) bool {
        for (bytes) |b| {
            switch (self.state) {
                1 => {
                    if (b == '[') {
                        self.state = 2;
                        self.body_len = 0;
                    } else self.state = if (b == 0x1b) 1 else 0;
                },
                2 => {
                    if (b == 'u') {
                        if (self.isRelease()) return true;
                        self.state = 0;
                    } else if ((b >= '0' and b <= '9') or b == ';' or b == ':') {
                        if (self.body_len < self.body.len) {
                            self.body[self.body_len] = b;
                            self.body_len += 1;
                        } else self.state = 0;
                    } else self.state = if (b == 0x1b) 1 else 0;
                },
                else => if (b == 0x1b) {
                    self.state = 1;
                },
            }
        }
        return false;
    }

    fn isRelease(self: *const ReleaseScan) bool {
        const key = keys.parseKitty(self.body[0..self.body_len]) orelse return false;
        if (key.event != 3) return false;
        return self.want_cp == 0 or keys.effectiveCp(key) == self.want_cp;
    }
};

/// guard for detaches where a held key isn't expected
const drain_guard_short_ms = 300;
/// guard for flows where the user may be holding C-d, the byte that EOFs a
/// cooked-mode shell: a C-w C-d detach, or a session that ends while attached
/// (often a C-d typed at the session's own shell)
const drain_guard_eof_ms = 800;
const drain_tail_ms = 100;
const drain_cap_ms = 1500;
/// kitty keyboard flags forced during the drain so a held key reports its
/// release: disambiguate (1) + event types (2) + report all keys (8). cleared
/// before the shell gets the terminal back.
const drain_kbd_enable = "\x1b[=11;1u";
const drain_kbd_disable = "\x1b[=0;1u";

/// restore a raw client terminal: screen restore, input drain, then the mode
/// switch. shared with the ui, whose quit has the same held key and kitty
/// release tail to absorb.
pub fn restoreTty(
    tty: posix.fd_t,
    saved: posix.termios,
    restore: []const u8,
    eof_guard: bool,
    trigger_cp: u32,
) void {
    // screen restore first: the user sees the detach right away, and a
    // kitty-mode terminal stops CSI-u reporting as soon as the reset reaches it,
    // so a held key repeats in legacy bytes the drain below absorbs. only then
    // hand the tty back, after a last non-blocking input discard catches
    // anything that slipped in since the last drained read.
    protocol.writeAll(1, restore) catch {};
    // turn kitty report-events back on so a held command key reports its
    // release and ends the drain the moment the user lets go, instead of waiting
    // out the timed guard. terminals without kitty ignore this and the guard
    // still applies.
    protocol.writeAll(1, drain_kbd_enable) catch {};
    drainInput(tty, if (eof_guard) drain_guard_eof_ms else drain_guard_short_ms, trigger_cp);
    // clear keyboard reporting before the shell gets the tty
    protocol.writeAll(1, drain_kbd_disable) catch {};
    // switch the mode back without TCSAFLUSH. on Darwin its output-drain half
    // blocks until the pty master consumes our writes, so a peer that briefly
    // stopped reading (a detach test between reads, a stalled remote link) wedges
    // the restore, and the input-flush half then throws away whatever was typed
    // meanwhile. drain leftover input non-blockingly and apply the saved mode
    // right away.
    flushPendingInput(tty);
    posix.tcsetattr(tty, .NOW, saved) catch {};
}

/// the input-flush half of TCSAFLUSH on its own: poll with zero timeout and
/// read until the queue is empty, while the tty is still raw so canonical
/// buffering can't hide a partial line. skipping the output-drain half is on
/// purpose (see restoreTty), it would block on Darwin until the pty master
/// consumes our output.
fn flushPendingInput(tty: posix.fd_t) void {
    var buf: [256]u8 = undefined;
    while (true) {
        var fds = [_]posix.pollfd{
            .{ .fd = tty, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, 0) catch return;
        if (ready == 0) return;
        const n = posix.read(tty, &buf) catch return;
        if (n == 0) return;
    }
}

test "ReleaseScan: the triggering key's release ends the drain" {
    var scan: ReleaseScan = .{ .want_cp = 'd' };
    // press and auto-repeat aren't a release
    try std.testing.expect(!scan.feed("\x1b[100;1:1u"));
    try std.testing.expect(!scan.feed("\x1b[100;1:2u"));
    // release of the 'd' key ends the drain
    try std.testing.expect(scan.feed("\x1b[100;1:3u"));
}

test "ReleaseScan: other keys' releases are ignored" {
    var scan: ReleaseScan = .{ .want_cp = 'd' };
    // a left-ctrl release from the C-w C-d chord isn't the trigger
    try std.testing.expect(!scan.feed("\x1b[57442;5:3u"));
    // C-d is the same physical 'd' key with ctrl held, so its release ends the
    // drain too (matched via the effective codepoint)
    try std.testing.expect(scan.feed("\x1b[100;5:3u"));
}

test "ReleaseScan: a sequence split across reads is still recognized" {
    var scan: ReleaseScan = .{ .want_cp = 'd' };
    try std.testing.expect(!scan.feed("\x1b[100;1"));
    try std.testing.expect(scan.feed(":3u"));
}

test "ReleaseScan: want_cp 0 matches any key release" {
    var scan: ReleaseScan = .{ .want_cp = 0 };
    try std.testing.expect(scan.feed("\x1b[119;1:3u"));
}

test "ReleaseScan: non-release CSI and plain bytes never trigger" {
    var scan: ReleaseScan = .{ .want_cp = 'd' };
    // auto-repeats, an arrow key and plain held bytes aren't a release of the
    // trigger key
    try std.testing.expect(!scan.feed("dddd"));
    try std.testing.expect(!scan.feed("\x1b[A\x1b[100;1:2u"));
}

test "parseOsc11Reply: BEL and ST terminators, various channel widths" {
    // 16-bit channels, BEL-terminated (ghostty's format)
    try std.testing.expectEqual(
        protocol.RgbPayload{ .r = 0x1234, .g = 0x5678, .b = 0x9abc },
        parseOsc11Reply("\x1b]11;rgb:1234/5678/9abc\x07").?,
    );
    // ST-terminated, 2-digit channels scaled to 16-bit
    try std.testing.expectEqual(
        protocol.RgbPayload{ .r = 0xffff, .g = 0x0000, .b = 0x8080 },
        parseOsc11Reply("\x1b]11;rgb:ff/00/80\x1b\\").?,
    );
    // a reply embedded among other bytes still parses
    try std.testing.expect(parseOsc11Reply("x\x1b]11;rgb:0000/0000/0000\x07y") != null);
    // a query isn't a reply, and junk is rejected
    try std.testing.expect(parseOsc11Reply("\x1b]11;?\x07") == null);
    try std.testing.expect(parseOsc11Reply("garbage") == null);
    try std.testing.expect(parseOsc11Reply("\x1b]11;rgb:00/00\x07") == null); // too few channels
}

test "findOsc11Reply: only a fully terminated reply is located" {
    // incomplete (no terminator yet), not found
    try std.testing.expect(findOsc11Reply("\x1b]11;rgb:1111/2222/3333") == null);
    // BEL-terminated reply, span includes the terminator (exclusive end)
    const span = findOsc11Reply("ab\x1b]11;rgb:1111/2222/3333\x07cd").?;
    try std.testing.expectEqual(@as(usize, 2), span.start);
    try std.testing.expectEqual(@as(usize, 26), span.end);
}

test "findWinopsReply: finds a cell size reply among other bytes" {
    const r = findWinopsReply("ab\x1b[6;20;9tcd", 6).?;
    try std.testing.expectEqual(@as(usize, 2), r.start);
    try std.testing.expectEqual(@as(usize, 11), r.end);
    try std.testing.expectEqual(@as(u32, 20), r.h);
    try std.testing.expectEqual(@as(u32, 9), r.w);
}

test "findWinopsReply: ignores other kinds and incomplete replies" {
    try std.testing.expect(findWinopsReply("\x1b[4;20;9t", 6) == null);
    try std.testing.expect(findWinopsReply("\x1b[6;20;9", 6) == null);
    try std.testing.expect(findWinopsReply("\x1b[6;20t", 6) == null);
    try std.testing.expect(findWinopsReply("\x1b[A\x1b[6;20;9t", 6) != null);
}

test "findDa1Reply: finds a device attributes reply" {
    const r = findDa1Reply("x\x1b[?62;4;22cy").?;
    try std.testing.expectEqual(@as(usize, 1), r.start);
    try std.testing.expectEqual(@as(usize, 12), r.end);
    try std.testing.expect(findDa1Reply("\x1b[?62;4") == null);
    try std.testing.expect(findDa1Reply("\x1b[6;20;9t") == null);
}

test "parseXtversion: maps known terminals to TERM_PROGRAM names" {
    const g = parseXtversion("\x1bP>|ghostty 1.2.0\x1b\\").?;
    try std.testing.expectEqualStrings("ghostty", g.program());
    try std.testing.expectEqualStrings("1.2.0", g.version());

    const w = parseXtversion("\x1bP>|WezTerm 20240203-110809-5046fc22\x1b\\").?;
    try std.testing.expectEqualStrings("WezTerm", w.program());
    try std.testing.expectEqualStrings("20240203-110809-5046fc22", w.version());

    const i = parseXtversion("\x1bP>|iTerm2 3.5.0\x1b\\").?;
    try std.testing.expectEqualStrings("iTerm.app", i.program());

    const t = parseXtversion("\x1bP>|tmux(3.4)\x1b\\").?;
    try std.testing.expectEqualStrings("tmux", t.program());
    try std.testing.expectEqualStrings("3.4", t.version());
}

test "parseXtversion: unknown, empty and malformed replies give null" {
    try std.testing.expect(parseXtversion("\x1bP>|xterm(388)\x1b\\") == null);
    try std.testing.expect(parseXtversion("\x1bP>|\x1b\\") == null);
    try std.testing.expect(parseXtversion("ghostty 1.0") == null);
}

test "findXtversionReply: needs the full sequence" {
    try std.testing.expect(findXtversionReply("\x1bP>|ghostty 1.2.0") == null);
    const r = findXtversionReply("ab\x1bP>|foot 1.0\x1b\\cd").?;
    try std.testing.expectEqual(@as(usize, 2), r.start);
    try std.testing.expectEqual(@as(usize, 2 + 4 + 8 + 2), r.end);
}
