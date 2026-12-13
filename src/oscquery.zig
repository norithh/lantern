//! strips OSC 11 background-color queries out of a window's output.
//!
//! apps detect light/dark by asking for the background with OSC 11
//! (ESC ] 11 ; ? BEL). inside a session the real terminal isn't reachable,
//! the ui's client-side terminal never answers, so the daemon answers from
//! the background a client reported (see window.zig).
//!
//! to keep that the only reply, the query must not also reach the real
//! terminal or the client would get a duplicate in its input. this filter
//! removes the query and reports each removal so the caller sends exactly one
//! reply. only OSC 11 is stripped, OSC 10/12 and everything else pass through.
//! candidates split across feeds are carried to the next call.

const std = @import("std");

/// the two encodings of an OSC 11 query: BEL-terminated (nvim and most apps)
/// and ST-terminated (ESC \)
const query_bel = "\x1b]11;?\x07";
const query_st = "\x1b]11;?\x1b\\";

const Match = enum { no, partial, complete };

/// classify bytes against one target: strict prefix is partial, exact match
/// is complete, anything else is no
fn matchTarget(target: []const u8, bytes: []const u8) Match {
    if (bytes.len > target.len) return .no;
    if (!std.mem.eql(u8, target[0..bytes.len], bytes)) return .no;
    return if (bytes.len == target.len) .complete else .partial;
}

/// classify against both encodings, strongest result wins
fn classify(bytes: []const u8) Match {
    const bel = matchTarget(query_bel, bytes);
    const st = matchTarget(query_st, bytes);
    if (bel == .complete or st == .complete) return .complete;
    if (bel == .partial or st == .partial) return .partial;
    return .no;
}

/// incremental scanner that copies input to a writer and removes OSC 11
/// background queries. held bytes persist across feeds so a split query is
/// still recognized.
pub const Filter = struct {
    /// held candidate bytes, always a strict prefix of a query. empty when not
    /// mid-candidate. longest is ESC ] 1 1 ; ? ESC (8 bytes, waiting on the ST
    /// backslash).
    buf: [16]u8 = undefined,
    len: usize = 0,

    pub const Result = struct {
        /// number of queries removed
        background_queries: usize = 0,
    };

    /// scan input, writing passthrough bytes to writer and removing OSC 11
    /// queries. returns how many were removed.
    pub fn feed(
        self: *Filter,
        input: []const u8,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!Result {
        var result: Result = .{};
        var run_start: usize = 0;
        var i: usize = 0;
        while (i < input.len) : (i += 1) {
            const byte = input[i];
            if (self.len == 0) {
                // ground state, only ESC can start a candidate
                if (byte == 0x1b) {
                    try writer.writeAll(input[run_start..i]);
                    self.hold(byte);
                }
                continue;
            }

            // mid-candidate, try to extend the held prefix by one byte
            self.buf[self.len] = byte;
            switch (classify(self.buf[0 .. self.len + 1])) {
                .partial => self.len += 1,
                .complete => {
                    // full query, drop it. the daemon answers.
                    self.len = 0;
                    result.background_queries += 1;
                    run_start = i + 1;
                },
                .no => {
                    // turned out to be normal output, emit it as-is then reconsider this byte
                    try writer.writeAll(self.buf[0..self.len]);
                    self.len = 0;
                    if (byte == 0x1b) {
                        self.hold(byte);
                        run_start = i + 1;
                    } else {
                        run_start = i;
                    }
                },
            }
        }
        if (self.len == 0) {
            try writer.writeAll(input[run_start..]);
        }
        return result;
    }

    fn hold(self: *Filter, byte: u8) void {
        self.buf[self.len] = byte;
        self.len += 1;
    }
};

fn testFeed(filter: *Filter, input: []const u8, expected: []const u8, queries: usize) !void {
    var buf: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const got = try filter.feed(input, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
    try std.testing.expectEqual(queries, got.background_queries);
}

test "plain text and ordinary sequences pass through" {
    var f: Filter = .{};
    try testFeed(&f, "hello \x1b[2J\x1b[1;5H\x1b[31mworld", "hello \x1b[2J\x1b[1;5H\x1b[31mworld", 0);
}

test "OSC 11 background query (BEL) is removed" {
    var f: Filter = .{};
    try testFeed(&f, "a\x1b]11;?\x07b", "ab", 1);
}

test "OSC 11 background query (ST) is removed" {
    var f: Filter = .{};
    try testFeed(&f, "a\x1b]11;?\x1b\\b", "ab", 1);
}

test "query right after an alt-screen switch is removed" {
    // what nvim/helix send: enter alt screen, clear, query
    var f: Filter = .{};
    try testFeed(
        &f,
        "\x1b[?1049h\x1b[H\x1b[2J\x1b]11;?\x07rest",
        "\x1b[?1049h\x1b[H\x1b[2Jrest",
        1,
    );
}

test "OSC 11 set (not a query) passes through" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b]11;rgb:1234/5678/9abc\x07", "\x1b]11;rgb:1234/5678/9abc\x07", 0);
}

test "OSC 10 and 12 queries pass through" {
    // only the background query is stripped, foreground and cursor are left
    // for the real terminal to answer like before
    var f: Filter = .{};
    try testFeed(&f, "\x1b]10;?\x07\x1b]12;?\x07", "\x1b]10;?\x07\x1b]12;?\x07", 0);
}

test "other OSC sequences pass through" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b]2;a title\x07text", "\x1b]2;a title\x07text", 0);
}

test "back-to-back queries are both removed" {
    var f: Filter = .{};
    try testFeed(&f, "\x1b]11;?\x07\x1b]11;?\x07x", "x", 2);
}

test "query split across feeds is still removed" {
    var f: Filter = .{};
    try testFeed(&f, "before\x1b]11", "before", 0);
    try testFeed(&f, ";?\x07after", "after", 1);
}

test "ST query split before the backslash is still removed" {
    var f: Filter = .{};
    try testFeed(&f, "x\x1b]11;?\x1b", "x", 0);
    try testFeed(&f, "\\y", "y", 1);
}

test "near-miss prefix is emitted verbatim" {
    var f: Filter = .{};
    // ESC ] 1 1 ; X isn't a query, nothing dropped
    try testFeed(&f, "\x1b]11;X\x07", "\x1b]11;X\x07", 0);
}

test "lone ESC then ordinary bytes pass through" {
    var f: Filter = .{};
    try testFeed(&f, "\x1bMtext", "\x1bMtext", 0);
}
