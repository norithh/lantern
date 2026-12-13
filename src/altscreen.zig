//! strips alternate-screen switches out of passthrough output.
//!
//! the client's view already lives in the user terminal's alternate screen, and
//! terminals can't nest them. a raw 1049l from a window would drop the client
//! onto the user's shell. so, like screen and tmux, the daemon tracks screen
//! state in the emulator, removes the toggles (47, 1047, 1049) from the byte
//! stream, and repaints the client from terminal state when the active screen
//! changes.

const std = @import("std");

/// modes that switch between primary and alternate screen
fn isAltScreenMode(param: u16) bool {
    return param == 47 or param == 1047 or param == 1049;
}

/// incremental scanner that copies input to a writer and removes any CSI
/// private mode set/reset (ESC [ ? Pm h|l) whose params include an
/// alt-screen mode. everything else passes through. candidates split across
/// feeds are carried to the next call.
pub const Filter = struct {
    /// when true, everything after a removed toggle is swallowed until reset.
    /// the caller should follow up with a full repaint covering the dropped bytes
    /// and reset the filter then.
    discard_after_switch: bool = false,

    state: State = .ground,
    discarding: bool = false,
    /// candidate bytes held across feeds. toggles are short, anything that
    /// outgrows this is flushed as-is and ignored.
    buf: [24]u8 = undefined,
    len: usize = 0,

    const State = enum { ground, esc, csi, params };

    pub const Result = struct {
        /// a toggle was removed, so the active screen may have changed and the
        /// client needs a repaint
        switched: bool = false,
        /// index of the first byte swallowed while discard_after_switch is active.
        /// those bytes never reach the client's terminal, so any side effects they
        /// carry (query replies) are on the caller.
        discard_start: ?usize = null,
    };

    /// scan input, writing passthrough bytes to writer. reports removed toggles
    /// and where any discarded tail starts.
    pub fn feed(
        self: *Filter,
        input: []const u8,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!Result {
        var result: Result = .{
            // still discarding from an earlier feed, swallow the whole input
            .discard_start = if (self.discarding) 0 else null,
        };
        var run_start: usize = 0;
        var i: usize = 0;
        while (i < input.len) : (i += 1) {
            const byte = input[i];
            switch (self.state) {
                .ground => {
                    if (byte == 0x1b) {
                        try self.emit(writer, input[run_start..i]);
                        self.hold(byte);
                        self.state = .esc;
                    }
                },
                .esc => switch (byte) {
                    '[' => {
                        self.hold(byte);
                        self.state = .csi;
                    },
                    0x1b => {
                        // new escape, flush the previous lone ESC
                        try self.flush(writer);
                        self.hold(byte);
                        run_start = i + 1;
                    },
                    else => {
                        try self.flush(writer);
                        self.state = .ground;
                        run_start = i;
                    },
                },
                .csi => switch (byte) {
                    '?' => {
                        self.hold(byte);
                        self.state = .params;
                    },
                    0x1b => {
                        try self.flush(writer);
                        self.hold(byte);
                        self.state = .esc;
                        run_start = i + 1;
                    },
                    else => {
                        try self.flush(writer);
                        self.state = .ground;
                        run_start = i;
                    },
                },
                .params => switch (byte) {
                    '0'...'9', ';' => {
                        if (self.len == self.buf.len) {
                            // too long to be an alt-screen toggle
                            try self.flush(writer);
                            self.state = .ground;
                            run_start = i;
                        } else {
                            self.hold(byte);
                        }
                    },
                    'h', 'l' => {
                        self.state = .ground;
                        if (self.paramsSwitchScreen()) {
                            // drop the toggle. mixed param lists go too, the repaint re-emits the
                            // other modes from terminal state.
                            self.len = 0;
                            result.switched = true;
                            if (self.discard_after_switch) {
                                self.discarding = true;
                                if (result.discard_start == null) {
                                    result.discard_start = i + 1;
                                }
                            }
                        } else {
                            try self.flush(writer);
                            try self.emit(writer, &.{byte});
                        }
                        run_start = i + 1;
                    },
                    0x1b => {
                        try self.flush(writer);
                        self.hold(byte);
                        self.state = .esc;
                        run_start = i + 1;
                    },
                    else => {
                        // intermediate or unexpected final byte (e.g. DECRQM's $), not a toggle
                        try self.flush(writer);
                        self.state = .ground;
                        run_start = i;
                    },
                },
            }
        }
        if (self.state == .ground) {
            try self.emit(writer, input[run_start..]);
        }
        return result;
    }

    /// forget held bytes and scan state and resume emitting. used when a
    /// repaint replaces the passthrough stream.
    pub fn reset(self: *Filter) void {
        self.state = .ground;
        self.len = 0;
        self.discarding = false;
    }

    fn hold(self: *Filter, byte: u8) void {
        self.buf[self.len] = byte;
        self.len += 1;
    }

    fn emit(self: *Filter, writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.discarding or bytes.len == 0) return;
        try writer.writeAll(bytes);
    }

    fn flush(self: *Filter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.emit(writer, self.buf[0..self.len]);
        self.len = 0;
    }

    /// whether the held ESC [ ? params contain an alt-screen mode
    fn paramsSwitchScreen(self: *const Filter) bool {
        var it = std.mem.splitScalar(u8, self.buf[3..self.len], ';');
        while (it.next()) |param| {
            const value = std.fmt.parseInt(u16, param, 10) catch continue;
            if (isAltScreenMode(value)) return true;
        }
        return false;
    }
};

fn testFeed(filter: *Filter, input: []const u8, expected: []const u8, result: Filter.Result) !void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const got = try filter.feed(input, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
    try std.testing.expectEqual(result.switched, got.switched);
    try std.testing.expectEqual(result.discard_start, got.discard_start);
}

test "plain text and ordinary sequences pass through" {
    var f: Filter = .{};
    try testFeed(&f, "hello \x1b[2J\x1b[1;5H\x1b[31mworld", "hello \x1b[2J\x1b[1;5H\x1b[31mworld", .{});
}

test "non-screen private modes pass through" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b[?25l\x1b[?2004h\x1b[?1000h", "\x1b[?25l\x1b[?2004h\x1b[?1000h", .{});
}

test "alt screen toggles are removed" {
    var f: Filter = .{};
    try testFeed(&f, "a\x1b[?1049hb", "ab", .{ .switched = true });
    try testFeed(&f, "c\x1b[?1049ld", "cd", .{ .switched = true });
    try testFeed(&f, "\x1b[?47h\x1b[?1047l", "", .{ .switched = true });
}

test "mixed parameter list containing alt mode is removed" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b[?25;1049h", "", .{ .switched = true });
}

test "sequence split across feeds" {
    var f: Filter = .{};
    try testFeed(&f, "x\x1b[?10", "x", .{});
    try testFeed(&f, "49h y", " y", .{ .switched = true });
    try testFeed(&f, "\x1b", "", .{});
    try testFeed(&f, "[?25h", "\x1b[?25h", .{});
}

test "discard after switch suppresses the rest of the feed" {
    var f: Filter = .{ .discard_after_switch = true };
    // "before" is 6 bytes and the toggle is 8 more, discarding starts right
    // after the toggle's final byte
    try testFeed(&f, "before\x1b[?1049hafter\x1b[2J", "before", .{
        .switched = true,
        .discard_start = 14,
    });
    // still discarding, the whole next feed is swallowed
    try testFeed(&f, "more", "", .{ .discard_start = 0 });
    // the feed after a reset emits normally again
    f.reset();
    try testFeed(&f, "next", "next", .{});
}

test "discard start tracks a toggle split across feeds" {
    var f: Filter = .{ .discard_after_switch = true };
    try testFeed(&f, "ab\x1b[?10", "ab", .{});
    // toggle completes at the 'h' (index 2), "XY" is discarded
    try testFeed(&f, "49hXY", "", .{ .switched = true, .discard_start = 3 });
}

test "plain mode never reports a discard start" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b[?1049hrest", "rest", .{ .switched = true });
}

test "overlong parameter list is flushed verbatim" {
    var f: Filter = .{};
    const long = "\x1b[?1;2;3;4;5;6;7;8;9;10;11;12h";
    try testFeed(&f, long, long, .{});
}

test "DECRQM style sequences pass through" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b[?1049$p", "\x1b[?1049$p", .{});
}
