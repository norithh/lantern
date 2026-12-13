//! svg rasterization for kitty graphics.
//!
//! the kitty protocol has no svg format, a transmission carries raw RGB
//! (f=24), RGBA (f=32) or PNG (f=100). as an extension, svg sent with f=100
//! is accepted too: the PNG decode hook sniffs the payload and rasterizes
//! anything that looks like svg to straight-alpha RGBA.
//!
//! rasterizing is nanosvg (vendor/nanosvg.h, zlib license) at the document's
//! own size, 96 dpi. viewers wanting a sharper image can place it in a
//! smaller cell box (c=/r=), downscaling stays sharp and upscaling doesn't.

const std = @import("std");

// the bit of the nanosvg C api we use, declared by hand. it's tiny and
// NSVGimage's leading fields are a stable part of the public header, so
// translate-c isn't worth it.
const NSVGimage = extern struct {
    width: f32,
    height: f32,
    shapes: ?*anyopaque,
};
const NSVGrasterizer = opaque {};
extern fn nsvgParse(input: [*]u8, units: [*:0]const u8, dpi: f32) ?*NSVGimage;
extern fn nsvgDelete(image: *NSVGimage) void;
extern fn nsvgCreateRasterizer() ?*NSVGrasterizer;
extern fn nsvgDeleteRasterizer(r: *NSVGrasterizer) void;
extern fn nsvgRasterize(
    r: *NSVGrasterizer,
    image: *NSVGimage,
    tx: f32,
    ty: f32,
    scale: f32,
    dst: [*]u8,
    w: c_int,
    h: c_int,
    stride: c_int,
) void;

/// largest side of a rasterized image. bigger documents are scaled down,
/// keeping aspect ratio.
pub const max_side: u32 = 1024;

/// anything larger than this is refused
pub const max_input: usize = 8 * 1024 * 1024;

pub const Decoded = struct {
    width: u32,
    height: u32,
    /// straight-alpha RGBA, caller owns it
    data: []u8,
};

pub const Error = std.mem.Allocator.Error || error{InvalidData};

/// quick check: does data look like svg (after an optional BOM, whitespace,
/// xml prolog, doctype or comments)?
pub fn looksLikeSvg(data: []const u8) bool {
    var rest = data;
    if (std.mem.startsWith(u8, rest, "\xEF\xBB\xBF")) rest = rest[3..];
    rest = std.mem.trimStart(u8, rest, " \t\r\n");
    if (std.mem.startsWith(u8, rest, "\x89PNG")) return false;
    if (!(std.mem.startsWith(u8, rest, "<svg") or
        std.mem.startsWith(u8, rest, "<?xml") or
        std.mem.startsWith(u8, rest, "<!DOCTYPE") or
        std.mem.startsWith(u8, rest, "<!--")))
        return false;
    // prologs, doctypes and comments start other documents too, so also
    // require an <svg element near the front
    return std.mem.indexOf(u8, rest[0..@min(rest.len, 4096)], "<svg") != null;
}

/// rasterize an svg document to RGBA
pub fn decode(alloc: std.mem.Allocator, data: []const u8) Error!Decoded {
    if (data.len == 0 or data.len > max_input) return error.InvalidData;

    // nanosvg parses in place and needs a NUL terminator
    const copy = try alloc.allocSentinel(u8, data.len, 0);
    defer alloc.free(copy);
    @memcpy(copy, data);

    const image = nsvgParse(copy.ptr, "px", 96) orelse return error.InvalidData;
    defer nsvgDelete(image);

    const iw = image.width;
    const ih = image.height;
    if (!(iw > 0 and ih > 0) or !std.math.isFinite(iw) or !std.math.isFinite(ih)) {
        return error.InvalidData;
    }

    const longest = @max(iw, ih);
    const scale: f32 = if (longest > @as(f32, @floatFromInt(max_side)))
        @as(f32, @floatFromInt(max_side)) / longest
    else
        1.0;
    const w: u32 = @min(max_side, @max(1, @as(u32, @intFromFloat(@ceil(iw * scale)))));
    const h: u32 = @min(max_side, @max(1, @as(u32, @intFromFloat(@ceil(ih * scale)))));

    const len = std.math.mul(usize, @as(usize, w) * h, 4) catch return error.InvalidData;
    const out = try alloc.alloc(u8, len);
    errdefer alloc.free(out);
    @memset(out, 0);

    const rast = nsvgCreateRasterizer() orelse return error.OutOfMemory;
    defer nsvgDeleteRasterizer(rast);
    nsvgRasterize(rast, image, 0, 0, scale, out.ptr, @intCast(w), @intCast(h), @intCast(w * 4));

    return .{ .width = w, .height = h, .data = out };
}

test "looksLikeSvg" {
    try std.testing.expect(looksLikeSvg("<svg xmlns='http://www.w3.org/2000/svg'/>"));
    try std.testing.expect(looksLikeSvg("  \n<?xml version=\"1.0\"?>\n<svg width='1' height='1'/>"));
    try std.testing.expect(!looksLikeSvg("\x89PNG\r\n\x1a\n"));
    try std.testing.expect(!looksLikeSvg("<?xml version=\"1.0\"?><html/>"));
    try std.testing.expect(!looksLikeSvg(""));
}

test "decode rasterizes a solid rect at intrinsic size" {
    const doc = "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='4'>" ++
        "<rect width='8' height='4' fill='#ff0000'/></svg>";
    const img = try decode(std.testing.allocator, doc);
    defer std.testing.allocator.free(img.data);
    try std.testing.expectEqual(@as(u32, 8), img.width);
    try std.testing.expectEqual(@as(u32, 4), img.height);
    try std.testing.expectEqual(@as(usize, 8 * 4 * 4), img.data.len);
    // interior pixel is opaque red
    const i = (2 * 8 + 4) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, img.data[i .. i + 4]);
}

test "decode keeps transparency outside shapes" {
    const doc = "<svg xmlns='http://www.w3.org/2000/svg' width='10' height='10'>" ++
        "<rect x='5' width='5' height='10' fill='#0000ff'/></svg>";
    const img = try decode(std.testing.allocator, doc);
    defer std.testing.allocator.free(img.data);
    try std.testing.expectEqual(@as(u8, 0), img.data[(5 * 10 + 1) * 4 + 3]);
    try std.testing.expectEqual(@as(u8, 255), img.data[(5 * 10 + 8) * 4 + 3]);
}

test "decode rejects garbage" {
    try std.testing.expectError(error.InvalidData, decode(std.testing.allocator, ""));
    try std.testing.expectError(error.InvalidData, decode(std.testing.allocator, "<svg"));
}

// libghostty-vt integration

const vt = @import("ghostty-vt");

/// libghostty-vt's own PNG decoder, kept as the fallback for non-svg data
var default_decode_png: ?vt.sys.DecodePngFn = null;

fn decodeImage(alloc: std.mem.Allocator, data: []const u8) vt.sys.DecodeError!vt.sys.Image {
    if (looksLikeSvg(data)) {
        const img = try decode(alloc, data);
        return .{ .width = img.width, .height = img.height, .data = img.data };
    }
    const fallback = default_decode_png orelse return error.InvalidData;
    return fallback(alloc, data);
}

/// make libghostty-vt accept svg in f=100 transmissions next to PNG. call
/// once at startup, before any terminal exists and before the daemon forks:
/// the daemon's tab terminals and the UI's view terminals both parse
/// transmissions and have to agree.
pub fn install() void {
    if (default_decode_png != null) return;
    default_decode_png = vt.sys.decode_png;
    vt.sys.decode_png = &decodeImage;
}

test "install keeps PNG decoding and adds SVG" {
    const old = vt.sys.decode_png;
    defer {
        vt.sys.decode_png = old;
        default_decode_png = null;
    }
    default_decode_png = null;
    install();
    const doc = "<svg xmlns='http://www.w3.org/2000/svg' width='2' height='2'><rect width='2' height='2'/></svg>";
    const img = try vt.sys.decode_png.?(std.testing.allocator, doc);
    defer std.testing.allocator.free(img.data);
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectError(error.InvalidData, vt.sys.decode_png.?(std.testing.allocator, "not an image"));
}
