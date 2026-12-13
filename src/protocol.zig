//! length-prefixed framing for the client/daemon unix socket.
//!
//! wire format, little endian:
//!
//!   | type: u8 | payload_len: u32 | payload: [payload_len]u8 |
//!
//! payloads are opaque bytes. structured ones (sizes, command argv) are
//! encoded by the helpers below.

const std = @import("std");
const posix = @import("sys.zig");

/// max payload size. anything larger is a protocol error, which also bounds
/// memory used by a bad or corrupt peer.
pub const max_payload = 1 << 20;

pub const header_len = 5;

pub const MsgType = enum(u8) {
    // client to daemon
    attach = 1,
    input = 2,
    resize = 3,
    detach_req = 4,
    /// marks this connection as a ui view. sent right before attach so the
    /// daemon replays scrollback on attach. an older daemon ignores the unknown
    /// type and attaches with no history, so a new ui still works against a
    /// running old daemon.
    ui = 6,
    /// tab management. the session owns a list of tabs and every client is a ui
    /// view of the active tab.
    ///
    /// tab_new has no payload, the daemon starts the session shell in the active
    /// tab's working directory.
    tab_new = 8,
    /// tab_close and tab_select carry a little-endian u32 tab id
    tab_close = 9,
    tab_select = 10,
    /// end the whole session: terminate every tab and shut the daemon down. the
    /// ui sends this for the kill binding, detaching leaves tabs running.
    quit = 12,
    /// background color of the client's real terminal, as an RgbPayload. the
    /// client probes once at startup and reports it so the daemon can answer OSC
    /// 11 queries (and the color-scheme DSR) from inside the session, where apps
    /// can't reach the real terminal anymore. an older daemon ignores it, so
    /// theme detection just stays as before.
    bg_color = 7,
    /// repaint this view's active tab from the daemon's terminal state. replaces
    /// sending the prefix bytes C-w l as input, which made the daemon parse the
    /// view's input stream. an older daemon ignores it (redraw does nothing).
    redraw_req = 13,
    /// the client's environment, for tabs created from now on. payload is
    /// NUL-separated entries: NAME=value for a variable the client has, bare NAME
    /// for one it doesn't (so a stale value the daemon inherited, like
    /// SSH_AUTH_SOCK, gets removed). only a fixed allowlist of variables is sent.
    env = 14,
    /// real terminal's cell size in pixels, as a CellSizePayload. the daemon
    /// reports it to apps (XTWINOPS, kitty) and uses it to lay out images, so an
    /// image sized in cells lands at the right pixel size. an older daemon
    /// ignores it and keeps its default 8x16 cells.
    cell_size = 15,

    // daemon to client
    output = 64,
    detached = 65,
    exit = 66,
    err = 68,
    /// which screen the app is on ("alt" or "primary"), sent with every
    /// repaint. the passthrough strips screen toggles so clients can't tell on
    /// their own, the ui uses it to decide what the wheel does over the viewport.
    screen = 69,
    /// full tab list, sent on attach and whenever tabs change: <active_id>\n then
    /// one <id>\t<title>\n line per tab. titles are sanitized so they can't hold
    /// tabs or newlines.
    tabs = 70,
    /// daemon switched the active tab to this little-endian u32 id. sent before
    /// the new tab's history and repaint, the client resets its local terminal so
    /// the two states don't mix.
    tab_switched = 71,
    _,
};

pub const Msg = struct {
    type: MsgType,
    payload: []const u8,
};

/// 2x u16 little endian: rows, cols. used by attach and resize.
pub const SizePayload = struct {
    rows: u16,
    cols: u16,

    pub fn encode(self: SizePayload) [4]u8 {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], self.rows, .little);
        std.mem.writeInt(u16, buf[2..4], self.cols, .little);
        return buf;
    }

    pub fn decode(payload: []const u8) error{InvalidPayload}!SizePayload {
        if (payload.len != 4) return error.InvalidPayload;
        return .{
            .rows = std.mem.readInt(u16, payload[0..2], .little),
            .cols = std.mem.readInt(u16, payload[2..4], .little),
        };
    }
};

/// 4-byte little-endian tab id, for tab_close, tab_select and tab_switched
pub const IdPayload = struct {
    id: u32,

    pub fn encode(self: IdPayload) [4]u8 {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, self.id, .little);
        return buf;
    }

    pub fn decode(payload: []const u8) error{InvalidPayload}!IdPayload {
        if (payload.len != 4) return error.InvalidPayload;
        return .{ .id = std.mem.readInt(u32, payload[0..4], .little) };
    }
};

/// a terminal color as three 16-bit channels, matching the precision of an
/// OSC 10/11/12 reply (rgb:RRRR/GGGG/BBBB)
pub const CellSizePayload = struct {
    w: u16,
    h: u16,

    pub fn encode(self: CellSizePayload) [4]u8 {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], self.w, .little);
        std.mem.writeInt(u16, buf[2..4], self.h, .little);
        return buf;
    }

    pub fn decode(payload: []const u8) error{InvalidPayload}!CellSizePayload {
        if (payload.len != 4) return error.InvalidPayload;
        return .{
            .w = std.mem.readInt(u16, payload[0..2], .little),
            .h = std.mem.readInt(u16, payload[2..4], .little),
        };
    }
};

pub const RgbPayload = struct {
    r: u16,
    g: u16,
    b: u16,

    pub fn encode(self: RgbPayload) [6]u8 {
        var buf: [6]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], self.r, .little);
        std.mem.writeInt(u16, buf[2..4], self.g, .little);
        std.mem.writeInt(u16, buf[4..6], self.b, .little);
        return buf;
    }

    pub fn decode(payload: []const u8) error{InvalidPayload}!RgbPayload {
        if (payload.len != 6) return error.InvalidPayload;
        return .{
            .r = std.mem.readInt(u16, payload[0..2], .little),
            .g = std.mem.readInt(u16, payload[2..4], .little),
            .b = std.mem.readInt(u16, payload[4..6], .little),
        };
    }

    /// perceived luminance 0..255 (Rec. 601 weights) from the high byte of each
    /// channel. used to call the background light or dark for the color-scheme
    /// DSR.
    pub fn luminance(self: RgbPayload) u8 {
        const r: u32 = self.r >> 8;
        const g: u32 = self.g >> 8;
        const b: u32 = self.b >> 8;
        return @intCast((r * 299 + g * 587 + b * 114) / 1000);
    }

    pub fn isDark(self: RgbPayload) bool {
        return self.luminance() < 128;
    }
};

/// write a full frame to a fd, handles short writes
pub fn writeMsg(fd: posix.fd_t, msg_type: MsgType, payload: []const u8) !void {
    std.debug.assert(payload.len <= max_payload);
    var header: [header_len]u8 = undefined;
    header[0] = @intFromEnum(msg_type);
    std.mem.writeInt(u32, header[1..5], @intCast(payload.len), .little);
    try writeAll(fd, &header);
    try writeAll(fd, payload);
}

/// append a full frame (header + payload) to a growable buffer, for callers
/// that queue output and flush later (e.g. a non-blocking socket with
/// backpressure)
pub fn appendMsg(
    alloc: std.mem.Allocator,
    list: *std.ArrayList(u8),
    msg_type: MsgType,
    payload: []const u8,
) !void {
    std.debug.assert(payload.len <= max_payload);
    var header: [header_len]u8 = undefined;
    header[0] = @intFromEnum(msg_type);
    std.mem.writeInt(u32, header[1..5], @intCast(payload.len), .little);
    try list.appendSlice(alloc, &header);
    try list.appendSlice(alloc, payload);
}

pub fn writeAll(fd: posix.fd_t, bytes: []const u8) !void {
    var i: usize = 0;
    while (i < bytes.len) i += try posix.write(fd, bytes[i..]);
}

/// incremental frame decoder. feed bytes as they arrive from the socket and
/// pop complete messages with next(). returned payloads are valid until the
/// next call to feed() or next().
pub const Decoder = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    consumed: usize = 0,

    pub fn init(alloc: std.mem.Allocator) Decoder {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Decoder) void {
        self.buf.deinit(self.alloc);
    }

    pub fn feed(self: *Decoder, bytes: []const u8) !void {
        self.compact();
        try self.buf.appendSlice(self.alloc, bytes);
    }

    /// next complete message, or null if more bytes are needed
    pub fn next(self: *Decoder) error{PayloadTooLarge}!?Msg {
        self.compact();
        const items = self.buf.items;
        if (items.len < header_len) return null;

        const len = std.mem.readInt(u32, items[1..5], .little);
        if (len > max_payload) return error.PayloadTooLarge;
        const total = header_len + @as(usize, len);
        if (items.len < total) return null;

        self.consumed = total;
        return .{
            .type = @enumFromInt(items[0]),
            .payload = items[header_len..total],
        };
    }

    fn compact(self: *Decoder) void {
        if (self.consumed == 0) return;
        self.buf.replaceRangeAssumeCapacity(0, self.consumed, &.{});
        self.consumed = 0;
    }
};

test "size payload roundtrip" {
    const size: SizePayload = .{ .rows = 51, .cols = 213 };
    const enc = size.encode();
    const dec = try SizePayload.decode(&enc);
    try std.testing.expectEqual(size, dec);
    try std.testing.expectError(error.InvalidPayload, SizePayload.decode("abc"));
}

test "rgb payload roundtrip and luminance" {
    const white: RgbPayload = .{ .r = 0xffff, .g = 0xffff, .b = 0xffff };
    const enc = white.encode();
    try std.testing.expectEqual(white, try RgbPayload.decode(&enc));
    try std.testing.expectError(error.InvalidPayload, RgbPayload.decode("abc"));

    // white is light, black is dark
    try std.testing.expect(!white.isDark());
    try std.testing.expect((RgbPayload{ .r = 0, .g = 0, .b = 0 }).isDark());
    // a typical dark editor background
    try std.testing.expect((RgbPayload{ .r = 0x2828, .g = 0x2c2c, .b = 0x3434 }).isDark());
}

test "decoder handles fragmented and coalesced frames" {
    const alloc = std.testing.allocator;
    var dec: Decoder = .init(alloc);
    defer dec.deinit();

    // two frames back to back
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(alloc);
    const payload1 = "hello";
    const payload2 = "";
    try frame.append(alloc, @intFromEnum(MsgType.output));
    try frame.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u32, payload1.len)));
    try frame.appendSlice(alloc, payload1);
    try frame.append(alloc, @intFromEnum(MsgType.detach_req));
    try frame.appendSlice(alloc, &std.mem.toBytes(std.mem.nativeToLittle(u32, payload2.len)));

    // feed one byte at a time, messages show up exactly when complete
    var seen: usize = 0;
    for (frame.items) |byte| {
        try dec.feed(&.{byte});
        while (try dec.next()) |msg| {
            switch (seen) {
                0 => {
                    try std.testing.expectEqual(MsgType.output, msg.type);
                    try std.testing.expectEqualStrings(payload1, msg.payload);
                },
                1 => {
                    try std.testing.expectEqual(MsgType.detach_req, msg.type);
                    try std.testing.expectEqual(@as(usize, 0), msg.payload.len);
                },
                else => return error.TestUnexpectedResult,
            }
            seen += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), seen);
}

test "decoder rejects oversized payloads" {
    const alloc = std.testing.allocator;
    var dec: Decoder = .init(alloc);
    defer dec.deinit();

    var header: [header_len]u8 = undefined;
    header[0] = @intFromEnum(MsgType.input);
    std.mem.writeInt(u32, header[1..5], max_payload + 1, .little);
    try dec.feed(&header);
    try std.testing.expectError(error.PayloadTooLarge, dec.next());
}

test "CellSizePayload round trips" {
    const p: CellSizePayload = .{ .w = 10, .h = 24 };
    const back = try CellSizePayload.decode(&p.encode());
    try std.testing.expectEqual(@as(u16, 10), back.w);
    try std.testing.expectEqual(@as(u16, 24), back.h);
    try std.testing.expectError(error.InvalidPayload, CellSizePayload.decode("abc"));
}
