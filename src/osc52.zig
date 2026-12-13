//! forwards OSC 52 clipboard writes from sessions to the real terminal.
//!
//! the ui never passes session output to the terminal raw. the active tab
//! feeds a client-side libghostty terminal and the ui repaints from its state
//! (see the header of ui.zig). libghostty-vt parses OSC 52 but has no
//! clipboard effect, so an app that copies text itself (an editor yank, a
//! pager selection, anything sending ESC ] 52 ; c ; <base64> BEL) would have
//! the write silently dropped.
//!
//! this scanner catches that case. it watches the same passthrough bytes as
//! the view canvas and, on a complete OSC 52 write, hands the verbatim
//! sequence to a sink that writes it to the real terminal, same as the ui's
//! own selection copy (copySelection in ui.zig). so clipboard writes work
//! over ssh and nested multiplexers like any other OSC 52.
//!
//! only writes are forwarded. a read request (ESC ] 52 ; c ; ? ST) asks the
//! terminal to send the clipboard back to the app, and a remote session must
//! not be able to read the local clipboard, so `?` payloads are recognized
//! and ignored. sequences split across feeds are carried to the next call.

const std = @import("std");

/// ESC ] 5 2 ; is the exact prefix of an OSC 52 sequence. the trailing ; keeps
/// neighbours like OSC 520 from matching.
const prefix = "\x1b]52;";

/// cap on one buffered clipboard write. the payload is base64 so this still
/// allows about 1.5 MiB of copied text. anything bigger is dropped instead of
/// buffered forever. its tail is base64 plus a BEL or ST, which can't look
/// like a new OSC 52 prefix, so going back to ground never false-matches.
const max_seq = 2 * 1024 * 1024;

/// incremental scanner over session output. emits nothing itself, it only
/// recognizes OSC 52 writes and forwards them. held bytes persist across
/// feeds so a split write is still found.
pub const Filter = struct {
    /// bytes of an in-progress candidate starting at ESC, empty in ground state
    buf: std.ArrayList(u8) = .empty,
    /// previous body byte was an ESC that may start an ST terminator (ESC \)
    esc_pending: bool = false,

    pub fn deinit(self: *Filter, alloc: std.mem.Allocator) void {
        self.buf.deinit(alloc);
    }

    /// scan input. on each complete OSC 52 write, call sink.clipboard(seq) with
    /// the verbatim bytes, terminator included. sink is any value or pointer with
    /// that method.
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
                // ground state, only ESC can start a candidate. skip to the next ESC in
                // one vectorized pass.
                if (byte != 0x1b) {
                    const rel = std.mem.indexOfScalar(u8, input[i..], 0x1b) orelse input.len - i;
                    i += rel;
                    continue;
                }
                try self.buf.append(alloc, byte);
            } else if (self.buf.items.len < prefix.len) {
                // matching the fixed prefix a byte at a time
                if (byte == prefix[self.buf.items.len]) {
                    try self.buf.append(alloc, byte);
                } else {
                    // not OSC 52 after all. drop the candidate and reconsider this byte from
                    // ground so a fresh ESC isn't lost.
                    self.reset();
                    advance = false;
                }
            } else if (self.esc_pending) {
                self.esc_pending = false;
                if (byte == '\\') {
                    // ST terminator (ESC \) completes the sequence
                    try self.buf.append(alloc, byte);
                    self.emit(sink);
                    self.reset();
                } else {
                    // the ESC didn't make an ST, so it's a malformed OSC. abandon it and
                    // reconsider this byte from ground.
                    self.reset();
                    advance = false;
                }
            } else if (byte == 0x07) {
                // BEL terminator completes the sequence
                try self.buf.append(alloc, byte);
                self.emit(sink);
                self.reset();
            } else {
                // body: base64 up to a BEL or ST. neither terminator appears in base64, so
                // copy the whole run at once.
                const rest = input[i..];
                const run = std.mem.indexOfAny(u8, rest, &[_]u8{ 0x07, 0x1b }) orelse rest.len;
                if (run == 0) {
                    // it's an ESC (BEL was handled above), may open ST
                    try self.buf.append(alloc, byte);
                    self.esc_pending = true;
                } else if (self.buf.items.len + run > max_seq) {
                    // too big, drop it. the skipped tail is base64 plus a terminator, never a
                    // new OSC 52 prefix (see max_seq).
                    self.reset();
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

    /// forward a finished candidate unless it's a read request
    fn emit(self: *Filter, sink: anytype) void {
        if (isWrite(self.buf.items)) sink.clipboard(self.buf.items);
    }
};

/// whether a complete sequence is a clipboard write (data to store) rather
/// than a read request. format is ESC ] 52 ; <Pc> ; <Pd> <terminator>, and a
/// read request's Pd is `?`.
fn isWrite(seq: []const u8) bool {
    if (seq.len < prefix.len) return false;
    // after the prefix: <Pc> ; <Pd> <terminator>
    const rest = seq[prefix.len..];
    const semi = std.mem.indexOfScalar(u8, rest, ';') orelse return false;
    var pd = rest[semi + 1 ..];
    // strip the terminator (BEL, or the two-byte ST ESC \)
    if (pd.len >= 1 and pd[pd.len - 1] == 0x07) {
        pd = pd[0 .. pd.len - 1];
    } else if (pd.len >= 2 and pd[pd.len - 2] == 0x1b and pd[pd.len - 1] == '\\') {
        pd = pd[0 .. pd.len - 2];
    }
    // a read request is a literal `?`. anything else (base64, or empty to
    // clear the clipboard) is a write.
    return !(pd.len > 0 and pd[0] == '?');
}

const Collector = struct {
    alloc: std.mem.Allocator,
    seqs: std.ArrayList([]u8) = .empty,

    fn clipboard(self: *Collector, seq: []const u8) void {
        const dup = self.alloc.dupe(u8, seq) catch return;
        self.seqs.append(self.alloc, dup) catch self.alloc.free(dup);
    }

    fn deinit(self: *Collector) void {
        for (self.seqs.items) |s| self.alloc.free(s);
        self.seqs.deinit(self.alloc);
    }
};

fn expectForwards(input: []const u8, expected: []const []const u8) !void {
    const alloc = std.testing.allocator;
    var f: Filter = .{};
    defer f.deinit(alloc);
    var c: Collector = .{ .alloc = alloc };
    defer c.deinit();
    try f.feed(alloc, input, &c);
    try std.testing.expectEqual(expected.len, c.seqs.items.len);
    for (expected, c.seqs.items) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

test "clipboard write with BEL terminator is forwarded verbatim" {
    try expectForwards(
        "before\x1b]52;c;SGVsbG8=\x07after",
        &.{"\x1b]52;c;SGVsbG8=\x07"},
    );
}

test "clipboard write with ST terminator is forwarded verbatim" {
    try expectForwards(
        "\x1b]52;c;SGVsbG8=\x1b\\",
        &.{"\x1b]52;c;SGVsbG8=\x1b\\"},
    );
}

test "a read request is not forwarded" {
    try expectForwards("\x1b]52;c;?\x07", &.{});
}

test "an empty payload (clear) is forwarded" {
    try expectForwards("\x1b]52;c;\x07", &.{"\x1b]52;c;\x07"});
}

test "an empty Pc field is forwarded" {
    try expectForwards("\x1b]52;;QQ==\x07", &.{"\x1b]52;;QQ==\x07"});
}

test "a write split across feeds is recognized" {
    const alloc = std.testing.allocator;
    var f: Filter = .{};
    defer f.deinit(alloc);
    var c: Collector = .{ .alloc = alloc };
    defer c.deinit();
    try f.feed(alloc, "x\x1b]52;c;SGVs", &c);
    try std.testing.expectEqual(@as(usize, 0), c.seqs.items.len);
    try f.feed(alloc, "bG8=\x07y", &c);
    try std.testing.expectEqual(@as(usize, 1), c.seqs.items.len);
    try std.testing.expectEqualStrings("\x1b]52;c;SGVsbG8=\x07", c.seqs.items[0]);
}

test "a read request split across feeds is still ignored" {
    const alloc = std.testing.allocator;
    var f: Filter = .{};
    defer f.deinit(alloc);
    var c: Collector = .{ .alloc = alloc };
    defer c.deinit();
    try f.feed(alloc, "\x1b]52;c;", &c);
    try f.feed(alloc, "?\x07", &c);
    try std.testing.expectEqual(@as(usize, 0), c.seqs.items.len);
}

test "back-to-back writes are both forwarded" {
    try expectForwards(
        "\x1b]52;c;QQ==\x07\x1b]52;p;Qg==\x1b\\",
        &.{ "\x1b]52;c;QQ==\x07", "\x1b]52;p;Qg==\x1b\\" },
    );
}

test "OSC 520 and other OSC sequences are not matched" {
    try expectForwards("\x1b]520;c;QQ==\x07", &.{});
    try expectForwards("\x1b]2;a title\x07", &.{});
    try expectForwards("\x1b]11;rgb:1234/5678/9abc\x07", &.{});
}

test "plain text and CSI sequences pass without a match" {
    try expectForwards("hello \x1b[2J\x1b[1;5H\x1b[31mworld", &.{});
}

test "a near-miss prefix then a real write still forwards the write" {
    // ESC ] 5 3 aborts the candidate, the real write after it still matches
    try expectForwards(
        "\x1b]53;c;QQ==\x07\x1b]52;c;Qg==\x07",
        &.{"\x1b]52;c;Qg==\x07"},
    );
}

test "a long under-cap payload is buffered and forwarded" {
    const alloc = std.testing.allocator;
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    try input.appendSlice(alloc, "\x1b]52;c;");
    const b64: [4096][4]u8 = @splat("QQ==".*);
    try input.appendSlice(alloc, std.mem.sliceAsBytes(&b64)); // ~16 KiB of base64
    try input.append(alloc, 0x07);

    var f: Filter = .{};
    defer f.deinit(alloc);
    var c: Collector = .{ .alloc = alloc };
    defer c.deinit();
    try f.feed(alloc, input.items, &c);
    try std.testing.expectEqual(@as(usize, 1), c.seqs.items.len);
    try std.testing.expectEqualStrings(input.items, c.seqs.items[0]);
}
