//! relays OSC 72 (kitty drag and drop) from sessions to the real terminal.
//!
//! native drops belong to the real terminal, so a session's OSC 72 commands
//! (registering as a drop target, asking for dropped data) have to reach it.
//! the view's own libghostty terminal would answer them as if it were the
//! terminal, refusing data requests it has no data for. so the commands are
//! forwarded verbatim and kept out of that terminal. answers and drop events
//! come back as normal input, which the key parser forwards to the focused
//! session.
//!
//! this scanner watches the same passthrough bytes the view canvas consumes,
//! hands each complete OSC 72 sequence to a sink and passes everything else
//! through. sequences split across feeds are carried over.

const std = @import("std");

/// ESC ] 7 2 ; is the exact prefix of an OSC 72 sequence. the trailing ; keeps
/// neighbours like OSC 720 from matching.
const prefix = "\x1b]72;";

/// cap on one buffered sequence. a registration's MIME list is at most 1 MiB
/// upstream and a data request is tiny, so anything bigger is abandoned, not
/// buffered forever. the abandoned tail is plain bytes and rejoins the
/// passthrough.
const max_seq = 2 * 1024 * 1024;

/// incremental scanner over session output. never drops bytes: complete OSC
/// 72 sequences go to sink.sequence, everything else to sink.plain, in order.
pub const Filter = struct {
    /// in-progress candidate starting at ESC, empty in the ground state
    buf: std.ArrayList(u8) = .empty,
    /// previous body byte was an ESC that may start an ST terminator (ESC \)
    esc_pending: bool = false,

    pub fn deinit(self: *Filter, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    /// scan input. each complete OSC 72 sequence, terminator included, goes to
    /// sink.sequence(seq), the rest goes to sink.plain(bytes) unchanged. the sink
    /// must consume each slice right away, it aliases input or this buffer.
    pub fn feed(
        self: *Filter,
        alloc: std.mem.Allocator,
        input: []const u8,
        sink: anytype,
    ) std.mem.Allocator.Error!void {
        var i: usize = 0;
        while (i < input.len) {
            const byte = input[i];
            var advance = true;

            if (self.buf.items.len == 0) {
                // ground state, only ESC can start a candidate. skip the run of ordinary
                // bytes in one pass.
                if (byte != 0x1b) {
                    const rel = std.mem.indexOfScalar(u8, input[i..], 0x1b) orelse
                        input.len - i;
                    sink.plain(input[i..][0..rel]);
                    i += rel;
                    continue;
                }
                try self.buf.append(alloc, byte);
            } else if (self.buf.items.len < prefix.len) {
                // matching the fixed prefix a byte at a time
                if (byte == prefix[self.buf.items.len]) {
                    try self.buf.append(alloc, byte);
                } else {
                    // not OSC 72 after all. hand the candidate on as plain output and
                    // reconsider this byte from ground so a fresh ESC isn't lost.
                    sink.plain(self.buf.items);
                    self.reset();
                    advance = false;
                }
            } else if (self.esc_pending) {
                self.esc_pending = false;
                if (byte == '\\') {
                    // ST terminator (ESC \) completes the sequence
                    try self.buf.append(alloc, byte);
                    sink.sequence(self.buf.items);
                    self.reset();
                } else {
                    // the ESC was body content, not ST, so it's plain output
                    sink.plain(self.buf.items);
                    self.reset();
                    advance = false;
                }
            } else if (byte == 0x07) {
                // BEL terminator completes the sequence
                try self.buf.append(alloc, byte);
                sink.sequence(self.buf.items);
                self.reset();
            } else {
                // body. neither terminator can appear in a well formed command's fields,
                // so copy the run in one go instead of byte by byte.
                const rest = input[i..];
                const run = std.mem.indexOfAny(u8, rest, &[_]u8{ 0x07, 0x1b }) orelse
                    rest.len;
                if (run == 0) {
                    // it's an ESC (BEL was handled above), may open ST
                    try self.buf.append(alloc, byte);
                    self.esc_pending = true;
                } else if (self.buf.items.len + run > max_seq) {
                    // too big, abandon to the passthrough
                    sink.plain(self.buf.items);
                    self.reset();
                    sink.plain(rest[0..run]);
                    i += run;
                    continue;
                } else {
                    try self.buf.appendSlice(alloc, rest[0..run]);
                    i += run;
                    continue;
                }
            }

            if (advance) i += 1;
        }
    }

    fn reset(self: *Filter) void {
        self.buf.clearRetainingCapacity();
        self.esc_pending = false;
    }
};

const Collector = struct {
    alloc: std.mem.Allocator,
    plain: std.ArrayList(u8) = .empty,
    seqs: std.ArrayList([]u8) = .empty,

    fn sink(self: *Collector) Sink {
        return .{ .c = self };
    }

    const Sink = struct {
        c: *Collector,

        pub fn plain(self: Sink, bytes: []const u8) void {
            self.c.plain.appendSlice(self.c.alloc, bytes) catch {};
        }

        pub fn sequence(self: Sink, seq: []const u8) void {
            const dup = self.c.alloc.dupe(u8, seq) catch return;
            self.c.seqs.append(self.c.alloc, dup) catch self.c.alloc.free(dup);
        }
    };

    fn deinit(self: *Collector) void {
        self.plain.deinit(self.alloc);
        for (self.seqs.items) |s| self.alloc.free(s);
        self.seqs.deinit(self.alloc);
    }
};

fn expectScan(input: []const u8, want_plain: []const u8, want_seqs: []const []const u8) !void {
    const alloc = std.testing.allocator;
    var f: Filter = .{};
    defer f.deinit(alloc);
    var c: Collector = .{ .alloc = alloc };
    defer c.deinit();
    try f.feed(alloc, input, c.sink());
    try std.testing.expectEqualStrings(want_plain, c.plain.items);
    try std.testing.expectEqual(want_seqs.len, c.seqs.items.len);
    for (want_seqs, c.seqs.items) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

test "OSC 72 is forwarded with surrounding output passing through" {
    try expectScan(
        "before\x1b]72;t=a;text/plain\x07after",
        "beforeafter",
        &.{"\x1b]72;t=a;text/plain\x07"},
    );
}

test "an ST-terminated OSC 72 is forwarded" {
    try expectScan(
        "\x1b]72;t=a;text/plain text/uri-list\x1b\\",
        "",
        &.{"\x1b]72;t=a;text/plain text/uri-list\x1b\\"},
    );
}

test "an OSC 72 split across feeds is recognized" {
    const alloc = std.testing.allocator;
    var f: Filter = .{};
    defer f.deinit(alloc);
    var c: Collector = .{ .alloc = alloc };
    defer c.deinit();

    try f.feed(alloc, "x\x1b]72;t=", c.sink());
    try std.testing.expectEqual(@as(usize, 0), c.seqs.items.len);
    try std.testing.expectEqualStrings("x", c.plain.items);

    try f.feed(alloc, "r:x=1\x1b\\y", c.sink());
    try std.testing.expectEqual(@as(usize, 1), c.seqs.items.len);
    try std.testing.expectEqualStrings("\x1b]72;t=r:x=1\x1b\\", c.seqs.items[0]);
    try std.testing.expectEqualStrings("xy", c.plain.items);
}

test "an OSC 720 and other neighbours are not matched" {
    try expectScan("\x1b]720;t=a\x07", "\x1b]720;t=a\x07", &.{});
    try expectScan("\x1b]2;title\x07", "\x1b]2;title\x07", &.{});
    try expectScan("\x1b]11;rgb:1234/5678/9abc\x07", "\x1b]11;rgb:1234/5678/9abc\x07", &.{});
}

test "a near-miss prefix rejoins the output and a later command still matches" {
    // ESC ] 7 then ordinary text aborts the candidate. its bytes still have to
    // reach the terminal and the following real command should match.
    try expectScan(
        "\x1b]7x\x1b]72;t=A\x1b\\",
        "\x1b]7x",
        &.{"\x1b]72;t=A\x1b\\"},
    );
}

test "plain text and CSI sequences pass through untouched" {
    try expectScan("hello \x1b[2J\x1b[1;5Hworld", "hello \x1b[2J\x1b[1;5Hworld", &.{});
}

test "back-to-back commands are both forwarded" {
    try expectScan(
        "\x1b]72;t=a\x07\x1b]72;t=r:x=1\x1b\\",
        "",
        &.{ "\x1b]72;t=a\x07", "\x1b]72;t=r:x=1\x1b\\" },
    );
}

test "a lone ESC before ordinary output is not swallowed" {
    // the trailing ESC is held as a possible candidate, a second ESC in a row
    // aborts it back into the output
    try expectScan("\x1b\x1bX", "\x1b\x1bX", &.{});
}
