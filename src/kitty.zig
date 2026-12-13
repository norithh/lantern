//! kitty graphics serialization, shared by the two places that have to turn a
//! libghostty terminal's image state back into protocol bytes:
//!
//!  * the ui compositor (ui.zig), which re-emits the focused tab's images to
//!    the user's real terminal. the ui paints the session itself, so the
//!    images would never get there otherwise.
//!  * the daemon's repaint (window.zig), which has to re-send images to a view
//!    whenever it replays a tab's screen. a repaint starts with an
//!    erase-display, which deletes the view terminal's images, and the
//!    libghostty formatter doesn't serialize them. without this, a resize,
//!    alt-screen switch, tab switch or reattach made every image vanish.
//!
//! placement resolution mirrors the render path, not protocol storage: pin,
//! relative (H=/V=) and unicode-placeholder (U=1) placements all resolve to an
//! absolute cell and source rect, get z-sorted, and skip placements fully
//! covered by a later opaque one. video senders stack every frame until the
//! storage quota evicts them, so sending the whole stack would flicker and
//! waste bandwidth.
//!
//! everything here is quiet (q=2), otherwise the real terminal's replies would
//! be forwarded into the focused app and echoed as garbage text.

const std = @import("std");
const vt = @import("ghostty-vt");

/// fallback cell metrics until the real terminal's cell size is known (or if
/// it can't report one)
pub const default_cell_px_w: u32 = 8;
pub const default_cell_px_h: u32 = 16;

/// cell metrics reported to apps that ask for pixel sizes (XTWINOPS, kitty)
/// and used to lay out images. they have to match the real terminal's cells:
/// an app sizes an image in cells from the reported metrics and the real
/// terminal then draws those cells at its own size, so a mismatch stretches
/// the image. the ui sets them from the terminal's reported pixel size, the
/// daemon from the ui's cell_size message. both are single-threaded.
pub var cell_px_w: u32 = default_cell_px_w;
pub var cell_px_h: u32 = default_cell_px_h;

/// cell size from a terminal's reported text-area size in pixels. null if the
/// terminal doesn't report pixels (all zero, as many do over a plain pty) or
/// the result isn't plausible.
pub fn cellSizeFromPixels(cols: u16, rows: u16, xpixel: u16, ypixel: u16) ?struct { w: u32, h: u32 } {
    if (cols == 0 or rows == 0 or xpixel == 0 or ypixel == 0) return null;
    const w: u32 = @as(u32, xpixel) / cols;
    const h: u32 = @as(u32, ypixel) / rows;
    if (!validCellSize(w, h)) return null;
    return .{ .w = w, .h = h };
}

/// bounds that reject garbage from a peer or terminal
pub fn validCellSize(w: u32, h: u32) bool {
    return w >= 1 and w <= 256 and h >= 1 and h <= 512;
}

/// cell size from a "WxH" string such as "9x20" (LANTERN_CELL_SIZE). null if
/// it doesn't parse or isn't plausible.
pub fn parseCellSize(text: []const u8) ?struct { w: u32, h: u32 } {
    const x = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
    const w = std.fmt.parseInt(u32, text[0..x], 10) catch return null;
    const h = std.fmt.parseInt(u32, text[x + 1 ..], 10) catch return null;
    if (!validCellSize(w, h)) return null;
    return .{ .w = w, .h = h };
}

/// adopt new cell metrics process-wide. false for an invalid size.
pub fn setCellSize(w: u32, h: u32) bool {
    if (!validCellSize(w, h)) return false;
    cell_px_w = w;
    cell_px_h = h;
    return true;
}

pub const Image = vt.kitty.graphics.Image;
pub const Placement = vt.kitty.graphics.ImageStorage.Placement;
pub const PlacementKey = vt.kitty.graphics.ImageStorage.PlacementKey;

/// which rows a placement's row is measured against
pub const Anchor = enum {
    /// the (maybe scrolled) viewport, what the user is looking at
    viewport,
    /// the live screen ignoring scrollback, what a repaint replays
    active,
};

/// one placement resolved to an absolute position and source rect, ready to
/// serialize. rows are relative to the anchor (negative if it starts above it),
/// columns are absolute.
pub const Resolved = struct {
    image_id: u32,
    placement_id: u32,
    z: i32,
    row: i32,
    col: u32,
    /// destination grid size in cells
    cols: u32,
    rows: u32,
    /// destination size in pixels, for occlusion decisions
    dest_w: u32,
    dest_h: u32,
    x_offset: u32,
    y_offset: u32,
    source_x: u32,
    source_y: u32,
    source_width: u32,
    source_height: u32,
    /// value copy of the storage's image record. data is the current animation
    /// frame and points into terminal storage after collection.
    image: Image,
};

/// append an APC kitty-graphics command with no payload
pub fn appendControl(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    control: []const u8,
) !void {
    try out.appendSlice(alloc, "\x1b_G");
    try out.appendSlice(alloc, control);
    try out.appendSlice(alloc, ",q=2");
    try out.appendSlice(alloc, "\x1b\\");
}

/// resolve every placement on the terminal's active screen into absolute
/// geometry, z-sorted, with fully covered ones removed. only placements that
/// intersect the anchor's rows are returned. caller owns the slice.
pub fn collect(
    alloc: std.mem.Allocator,
    term: *vt.Terminal,
    anchor: Anchor,
) ![]Resolved {
    const storage = &term.screens.active.kitty_images;
    var items: std.ArrayList(Resolved) = .empty;
    errdefer items.deinit(alloc);

    const pages = &term.screens.active.pages;
    const top = switch (anchor) {
        .viewport => pages.getTopLeft(.viewport),
        .active => pages.getTopLeft(.active),
    };
    const top_pt = pages.pointFromPin(.screen, top) orelse return items.toOwnedSlice(alloc);

    var pending_relative: std.ArrayList(PendingRelative) = .empty;
    defer pending_relative.deinit(alloc);

    var it = storage.placements.iterator();
    while (it.next()) |entry| {
        var image = storage.imageById(entry.key_ptr.image_id) orelse continue;
        image.data = image.renderData();
        image.animation = null;
        if (image.data.bytes() == null) continue;

        const placement = entry.value_ptr.*;
        switch (placement.location) {
            .pin => |pin| {
                const pt = pages.pointFromPin(.screen, pin.*) orelse continue;
                try appendPinPlacement(
                    alloc,
                    term,
                    &items,
                    entry.key_ptr.*,
                    &placement,
                    &image,
                    @as(i32, @intCast(pt.screen.y)) - @as(i32, @intCast(top_pt.screen.y)),
                    pt.screen.x,
                );
            },
            .relative => |relative| {
                const chain = storage.resolveChain(relative) orelse continue;
                switch (chain.root.location) {
                    .pin => |pin| {
                        const pt = pages.pointFromPin(.screen, pin.*) orelse continue;
                        try appendPinPlacement(
                            alloc,
                            term,
                            &items,
                            entry.key_ptr.*,
                            &placement,
                            &image,
                            @as(i32, @intCast(pt.screen.y)) -
                                @as(i32, @intCast(top_pt.screen.y)) +
                                chain.vertical_offset,
                            @intCast(@max(
                                0,
                                @as(i64, pt.screen.x) + chain.horizontal_offset,
                            )),
                        );
                    },
                    .virtual => try pending_relative.append(alloc, .{
                        .key = entry.key_ptr.*,
                        .image = image,
                        .placement = placement,
                        .root_key = chain.root_key,
                        .horizontal_offset = chain.horizontal_offset,
                        .vertical_offset = chain.vertical_offset,
                    }),
                    .relative => unreachable,
                }
            },
            .virtual => {},
        }
    }

    try collectVirtual(alloc, term, top, &items, pending_relative.items);

    std.mem.sortUnstable(Resolved, items.items, {}, lessThan);
    items.items.len = cullOccluded(items.items);
    return items.toOwnedSlice(alloc);
}

const PendingRelative = struct {
    key: PlacementKey,
    image: Image,
    placement: Placement,
    root_key: PlacementKey,
    horizontal_offset: i32,
    vertical_offset: i32,
};

fn appendPinPlacement(
    alloc: std.mem.Allocator,
    term: *vt.Terminal,
    out: *std.ArrayList(Resolved),
    key: PlacementKey,
    placement: *const Placement,
    image: *const Image,
    row: i32,
    col: u32,
) !void {
    const geom = geometry(term, placement, image.*) orelse return;
    if (col >= @as(u32, term.cols)) return;
    if (row >= @as(i32, @intCast(term.rows))) return;
    if (row + @as(i32, @intCast(geom.rows)) <= 0) return;

    try out.append(alloc, .{
        .image_id = key.image_id,
        .placement_id = key.placement_id.id,
        .z = placement.z,
        .row = row,
        .col = col,
        .cols = geom.cols,
        .rows = geom.rows,
        .dest_w = geom.dest_w,
        .dest_h = geom.dest_h,
        .x_offset = placement.x_offset,
        .y_offset = placement.y_offset,
        .source_x = geom.source_x,
        .source_y = geom.source_y,
        .source_width = geom.source_width,
        .source_height = geom.source_height,
        .image = image.*,
    });
}

const Geometry = struct {
    cols: u32,
    rows: u32,
    dest_w: u32,
    dest_h: u32,
    source_x: u32,
    source_y: u32,
    source_width: u32,
    source_height: u32,
};

fn geometry(
    term: *vt.Terminal,
    placement: *const Placement,
    image: Image,
) ?Geometry {
    const grid = placement.gridSize(image, term);
    if (grid.cols == 0 or grid.rows == 0) return null;
    const pixel = placement.pixelSize(image, term);

    const source_x = @min(image.width, placement.source_x);
    const source_y = @min(image.height, placement.source_y);
    const source_width = if (placement.source_width > 0)
        @min(image.width - source_x, placement.source_width)
    else
        image.width - source_x;
    const source_height = if (placement.source_height > 0)
        @min(image.height - source_y, placement.source_height)
    else
        image.height - source_y;
    if (source_width == 0 or source_height == 0) return null;

    return .{
        .cols = grid.cols,
        .rows = grid.rows,
        .dest_w = pixel.width,
        .dest_h = pixel.height,
        .source_x = source_x,
        .source_y = source_y,
        .source_width = source_width,
        .source_height = source_height,
    };
}

/// scan the anchor's rows for unicode placeholder runs (U=1, U+10EEEE) and
/// resolve them to absolute geometry. runs are one row tall, and a run's
/// ORIGIN is the top-left of all cells targeting the same placement. relative
/// placements rooted at a virtual placement are positioned from that origin.
/// same scan the render pipeline does, rebuilt on the public pin/cell apis.
fn collectVirtual(
    alloc: std.mem.Allocator,
    term: *vt.Terminal,
    top: vt.Pin,
    out: *std.ArrayList(Resolved),
    pending: []const PendingRelative,
) !void {
    const storage = &term.screens.active.kitty_images;
    const bottom = term.screens.active.pages.getBottomRight(.viewport) orelse return;
    const limit = bottom.down(1) orelse bottom;

    var origins: std.AutoHashMapUnmanaged(PlacementKey, struct { x: u32, y: u32 }) = .empty;
    defer origins.deinit(alloc);

    var it = VirtualPlacementIterator.init(top, limit);
    while (it.next()) |virtual_placement| {
        const target = storage.placeholderTarget(
            virtual_placement.image_id,
            virtual_placement.placement_id,
        ) orelse continue;

        if (pending.len > 0) {
            if (term.screens.active.pages.pointFromPin(.viewport, virtual_placement.pin)) |pt| {
                const gop = try origins.getOrPut(alloc, target.key);
                if (gop.found_existing) {
                    gop.value_ptr.x = @min(gop.value_ptr.x, pt.viewport.x);
                    gop.value_ptr.y = @min(gop.value_ptr.y, pt.viewport.y);
                } else {
                    gop.value_ptr.* = .{ .x = pt.viewport.x, .y = pt.viewport.y };
                }
            }
        }

        var image = storage.imageById(virtual_placement.image_id) orelse continue;
        image.data = image.renderData();
        image.animation = null;
        if (image.data.bytes() == null) continue;

        const render = virtual_placement.renderPlacement(
            &target.placement,
            &image,
            cell_px_w,
            cell_px_h,
        ) catch continue;
        const pt = term.screens.active.pages.pointFromPin(.viewport, render.top_left) orelse continue;
        if (render.dest_width == 0 or render.dest_height == 0) continue;

        const cols = divCeilSum(render.dest_width, render.offset_x, cell_px_w);
        const rows = divCeilSum(render.dest_height, render.offset_y, cell_px_h);
        if (cols == 0 or rows == 0) continue;
        const row: i32 = @intCast(pt.viewport.y);
        if (row >= @as(i32, @intCast(term.rows))) continue;

        try out.append(alloc, .{
            .image_id = virtual_placement.image_id,
            .placement_id = virtual_placement.placement_id,
            .z = -1,
            .row = row,
            .col = pt.viewport.x,
            .cols = cols,
            .rows = rows,
            .dest_w = render.dest_width,
            .dest_h = render.dest_height,
            .x_offset = render.offset_x,
            .y_offset = render.offset_y,
            .source_x = render.source_x,
            .source_y = render.source_y,
            .source_width = render.source_width,
            .source_height = render.source_height,
            .image = image,
        });
    }

    for (pending) |rel| {
        const origin = origins.get(rel.root_key) orelse continue;
        const col = @max(0, @as(i64, origin.x) + rel.horizontal_offset);
        const row = @as(i64, origin.y) + rel.vertical_offset;
        if (row > std.math.maxInt(i32) or row < std.math.minInt(i32)) continue;
        try appendPinPlacement(
            alloc,
            term,
            out,
            rel.key,
            &rel.placement,
            &rel.image,
            @intCast(row),
            @intCast(col),
        );
    }
}

fn divCeilSum(a: u32, b: u32, divisor: u32) u32 {
    const sum = @as(u64, a) + @as(u64, b);
    const n = (sum + divisor - 1) / divisor;
    return std.math.cast(u32, n) orelse std.math.maxInt(u32);
}

/// the placeholder scan over the anchor's rows. a run stays in one row and
/// row.x moves to the next unprocessed cell so a finished run can resume after
/// a gap.
const VirtualPlacementIterator = struct {
    row_it: vt.PageList.RowIterator,
    row: ?vt.Pin,

    fn init(pin: vt.Pin, limit: ?vt.Pin) VirtualPlacementIterator {
        var row_it = pin.rowIterator(.right_down, limit);
        const row = row_it.next();
        return .{ .row_it = row_it, .row = row };
    }

    fn next(self: *VirtualPlacementIterator) ?vt.kitty.graphics.unicode.Placement {
        while (self.row) |*row| {
            // only rows flagged as virtual-placeholder rows have runs
            if (!row.rowAndCell().row.kitty_virtual_placeholder) {
                self.row = self.row_it.next();
                continue;
            }

            var run: ?vt.kitty.graphics.unicode.IncompletePlacement = null;
            var run_pin: vt.Pin = undefined;

            const cells = row.cells(.right);
            for (cells, row.x..) |*cell, x| {
                row.x = @intCast(x);

                if (cell.codepoint() != vt.kitty.graphics.unicode.placeholder) {
                    if (run) |prev| return completeRun(run_pin, prev);
                    continue;
                }

                const style = row.style(cell);
                const cps: []const u21 = row.grapheme(cell) orelse &.{};
                const curr = vt.kitty.graphics.unicode.IncompletePlacement.init(&style, cps);
                if (run) |*prev| {
                    if (!prev.append(&curr)) return completeRun(run_pin, prev.*);
                } else {
                    run = curr.start();
                    run_pin = row.*;
                }
            }

            self.row = self.row_it.next();
            if (run) |prev| return completeRun(run_pin, prev);
        }

        return null;
    }
};

fn completeRun(
    pin: vt.Pin,
    run: vt.kitty.graphics.unicode.IncompletePlacement,
) vt.kitty.graphics.unicode.Placement {
    return .{
        .pin = pin,
        .image_id = run.imageId(),
        .placement_id = run.placement_id orelse 0,
        .col = run.col orelse 0,
        .row = run.row orelse 0,
        .width = run.width,
        .height = 1,
    };
}

fn lessThan(_: void, lhs: Resolved, rhs: Resolved) bool {
    if (lhs.z != rhs.z) return lhs.z < rhs.z;
    if (lhs.image_id != rhs.image_id) return lhs.image_id < rhs.image_id;
    return lhs.placement_id < rhs.placement_id;
}

/// true if the image's pixels are fully opaque, so a later placement over it
/// hides it completely
fn isOpaque(image: Image) bool {
    return switch (image.format) {
        .rgb, .gray => true,
        .rgba, .gray_alpha, .png => false,
    };
}

fn destRect(r: Resolved) struct { x0: i64, y0: i64, x1: i64, y1: i64 } {
    const x0 = @as(i64, r.col) * cell_px_w + @as(i64, r.x_offset);
    const y0 = @as(i64, r.row) * cell_px_h + @as(i64, r.y_offset);
    return .{
        .x0 = x0,
        .y0 = y0,
        .x1 = x0 + @as(i64, r.dest_w),
        .y1 = y0 + @as(i64, r.dest_h),
    };
}

/// drop placements that a later-drawn opaque placement fully covers. slice
/// must be in draw order. compacts in place and returns the new length.
fn cullOccluded(items: []Resolved) usize {
    if (items.len < 2) return items.len;

    // video senders keep every earlier full-frame placement until the storage
    // quota evicts it. if the last item in draw order is opaque and covers all
    // the others, the sorted result is just that item. spot that in linear time
    // and skip the quadratic cull.
    if (keepOnlyFinalCover(items)) return 1;

    var kept: usize = 0;
    outer: for (items, 0..) |item, i| {
        const rect = destRect(item);
        for (items[i + 1 ..]) |later| {
            if (!isOpaque(later.image)) continue;
            const cover = destRect(later);
            if (cover.x0 <= rect.x0 and cover.y0 <= rect.y0 and
                cover.x1 >= rect.x1 and cover.y1 >= rect.y1)
            {
                continue :outer;
            }
        }
        items[kept] = item;
        kept += 1;
    }
    return kept;
}

fn keepOnlyFinalCover(items: []Resolved) bool {
    var final_index: usize = 0;
    var final_unique = true;
    for (items[1..], 1..) |item, i| {
        if (lessThan({}, items[final_index], item)) {
            final_index = i;
            final_unique = true;
        } else if (!lessThan({}, item, items[final_index])) {
            // equal sort keys can happen for separate virtual fragments and their
            // unstable-sort order is undefined, so decline
            final_unique = false;
        }
    }
    if (!final_unique) return false;

    const final = items[final_index];
    if (!isOpaque(final.image)) return false;

    const cover = destRect(final);
    for (items, 0..) |item, i| {
        if (i == final_index) continue;
        const rect = destRect(item);
        if (cover.x0 > rect.x0 or cover.y0 > rect.y0 or
            cover.x1 < rect.x1 or cover.y1 < rect.y1)
        {
            return false;
        }
    }

    items[0] = final;
    return true;
}

/// append the cursor move and placement command for one resolved graphic,
/// clipped to the visible rows. row_offset is how many screen rows sit above
/// row 0 of the anchor (the ui's tab bar). returns false and writes nothing if
/// the graphic is entirely outside the visible rows.
pub fn appendPlacement(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    r: *const Resolved,
    uid: u32,
    term_rows: u16,
    row_offset: u16,
) !bool {
    var src_y = r.source_y;
    var src_h = r.source_height;
    var rows = r.rows;
    var y_offset = r.y_offset;
    var row = r.row;

    if (row < 0) {
        // clip the rows that scrolled off the top. trimming the same fraction of the
        // source keeps the remaining pixels at their original scale as the
        // destination rows shrink with it.
        const clip: u32 = @intCast(-row);
        if (clip >= rows) return false;
        const trimmed: u32 = @intCast(
            (@as(u64, src_h) * clip) / rows,
        );
        src_y += trimmed;
        src_h -= trimmed;
        rows -= clip;
        y_offset = 0;
        row = 0;
    }
    if (row >= @as(i32, @intCast(term_rows))) return false;

    try out.print(alloc, "\x1b[{d};{d}H", .{
        @as(u32, @intCast(row)) + @as(u32, row_offset) + 1,
        r.col + 1,
    });
    try out.print(
        alloc,
        "\x1b_Ga=p,i={d},p={d},x={d},y={d},w={d},h={d},c={d},r={d},X={d},Y={d},z={d},C=1,q=2",
        .{
            r.image_id,
            uid,
            r.source_x,
            src_y,
            r.source_width,
            src_h,
            r.cols,
            rows,
            r.x_offset,
            y_offset,
            r.z,
        },
    );
    try out.appendSlice(alloc, "\x1b\\");
    return true;
}

// zlib stream writer from vendor/lzdeflate.c, for o=z transmissions
extern fn lantern_zlib_bound(n: usize) usize;
extern fn lantern_zlib_compress(src: [*]const u8, n: usize, dst: [*]u8, cap: usize) usize;

/// payloads smaller than this go out raw, compressing them saves nothing worth
/// the cycles
const min_compress_bytes: usize = 16 * 1024;

/// zlib-compress data with the vendored writer. null if it didn't shrink or
/// the stream didn't fit. caller frees the returned buffer with alloc; the
/// compressed bytes are its first len bytes.
const Packed = struct { buf: []u8, len: usize };

fn zlibPack(alloc: std.mem.Allocator, data: []const u8) !?Packed {
    const cap = lantern_zlib_bound(data.len);
    const buf = try alloc.alloc(u8, cap);
    const n = lantern_zlib_compress(data.ptr, data.len, buf.ptr, cap);
    if (n == 0 or n >= data.len) {
        alloc.free(buf);
        return null;
    }
    return .{ .buf = buf, .len = n };
}

/// append the commands that transmit an image's pixels, raw (store only, no
/// placement). returns false and writes nothing for an image that can't be
/// re-sent in a directly supported form.
pub fn appendTransmit(
    alloc: std.mem.Allocator,
    image: *const Image,
    out: *std.ArrayList(u8),
) !bool {
    return appendTransmitOpts(alloc, image, out, false);
}

/// appendTransmit with optional o=z compression. only worth it toward a real
/// terminal over a slow link (ssh), which is why the daemon's local replay
/// doesn't use it. a large payload that compresses is sent as a zlib stream,
/// anything else goes out raw.
pub fn appendTransmitOpts(
    alloc: std.mem.Allocator,
    image: *const Image,
    out: *std.ArrayList(u8),
    compress: bool,
) !bool {
    // the protocol only carries raw rgb/rgba directly. PNG was already decoded
    // by libghostty and gray formats are expanded, so everything goes out in a
    // supported form.
    const format = image.format;
    const bpp: usize = switch (format) {
        .rgb => 3,
        .rgba => 4,
        .gray => 1,
        .gray_alpha => 2,
        .png => return false,
    };
    const data = image.data.bytes() orelse return false;
    if (data.len != @as(usize, image.width) * image.height * bpp) return false;

    var expanded: std.ArrayList(u8) = .empty;
    defer expanded.deinit(alloc);
    const payload: []const u8 = switch (format) {
        .rgb, .rgba => data,
        .gray => blk: {
            try expanded.ensureTotalCapacity(alloc, data.len * 3);
            for (data) |g| {
                try expanded.appendSlice(alloc, &.{ g, g, g });
            }
            break :blk expanded.items;
        },
        .gray_alpha => blk: {
            try expanded.ensureTotalCapacity(alloc, data.len * 2);
            var i: usize = 0;
            while (i + 1 < data.len) : (i += 2) {
                const g = data[i];
                try expanded.appendSlice(alloc, &.{ g, g, g, data[i + 1] });
            }
            break :blk expanded.items;
        },
        .png => return false,
    };

    const f: u8 = if (format == .rgba or format == .gray_alpha) 32 else 24;

    // o=z: the whole payload is compressed, then the compressed stream is
    // chunked. the pixel dimensions in the header stay those of the image.
    var packed_data: ?Packed = null;
    defer if (packed_data) |pk| alloc.free(pk.buf);
    if (compress and payload.len >= min_compress_bytes) packed_data = try zlibPack(alloc, payload);
    const body: []const u8 = if (packed_data) |pk| pk.buf[0..pk.len] else payload;

    // chunk at a multiple of three raw bytes so each base64 group stands alone
    // (libghostty decodes each chunk by itself) and each APC stays under the
    // protocol's 4096-byte payload cap
    const raw_chunk = 3 * 1024;
    var b64: [4096]u8 = undefined;
    var off: usize = 0;
    var first = true;
    while (true) {
        const end = @min(off + raw_chunk, body.len);
        const more = end < body.len;
        const encoded = std.base64.standard.Encoder.encode(&b64, body[off..end]);

        try out.appendSlice(alloc, "\x1b_G");
        if (first) {
            try out.print(
                alloc,
                "a=t,f={d},s={d},v={d},i={d},q=2",
                .{ f, image.width, image.height, image.id },
            );
            if (packed_data != null) try out.appendSlice(alloc, ",o=z");
            try out.appendSlice(alloc, if (more) ",m=1;" else ",m=0;");
            first = false;
        } else {
            try out.appendSlice(alloc, if (more) "m=1;" else "m=0;");
        }
        try out.appendSlice(alloc, encoded);
        try out.appendSlice(alloc, "\x1b\\");

        off = end;
        if (!more) break;
    }
    return true;
}

/// cap on image bytes one repaint replays. the daemon grants a repaint its own
/// size as queue headroom (Conn.out_credit), so this only bounds memory and how
/// long a repaint takes to drain, not the slow-reader drop threshold. images past
/// the budget are skipped and come back the next time the app draws them.
pub const max_replay_bytes: usize = 32 * 1024 * 1024;

/// append commands that recreate every visible image and placement on the
/// terminal's active screen, for a view that just erased its display.
/// placements are positioned relative to the live screen. the commands move
/// the cursor, so the caller restores it afterwards.
pub fn appendReplay(
    alloc: std.mem.Allocator,
    term: *vt.Terminal,
    out: *std.ArrayList(u8),
) !void {
    const items = try collect(alloc, term, .active);
    defer alloc.free(items);
    if (items.len == 0) return;

    var tx: std.ArrayList(u8) = .empty;
    defer tx.deinit(alloc);
    var place: std.ArrayList(u8) = .empty;
    defer place.deinit(alloc);
    var sent: std.ArrayList(u32) = .empty;
    defer sent.deinit(alloc);

    var uid: u32 = 1;
    for (items) |*item| {
        const place_mark = place.items.len;
        if (!try appendPlacement(alloc, &place, item, uid, term.rows, 0)) continue;

        // send each image's pixels once, however many placements use it
        var already = false;
        for (sent.items) |id| {
            if (id == item.image_id) already = true;
        }
        if (!already) {
            const tx_mark = tx.items.len;
            const ok = try appendTransmit(alloc, &item.image, &tx);
            if (!ok or tx.items.len > max_replay_bytes) {
                tx.shrinkRetainingCapacity(tx_mark);
                place.shrinkRetainingCapacity(place_mark);
                continue;
            }
            try sent.append(alloc, item.image_id);
        }
        uid += 1;
    }

    try out.appendSlice(alloc, tx.items);
    try out.appendSlice(alloc, place.items);
}

fn testTerminal(alloc: std.mem.Allocator, cols: u16, rows: u16) !vt.Terminal {
    var term = try vt.Terminal.init(std.testing.io, alloc, .{ .cols = cols, .rows = rows });
    term.width_px = @as(u32, cols) * cell_px_w;
    term.height_px = @as(u32, rows) * cell_px_h;
    return term;
}

fn testImage(
    alloc: std.mem.Allocator,
    term: *vt.Terminal,
    id: u32,
    width: u32,
    height: u32,
    format: @FieldType(Image, "format"),
) !void {
    const screen = term.screens.active;
    const bpp: usize = switch (format) {
        .rgb => 3,
        .rgba => 4,
        .gray => 1,
        .gray_alpha => 2,
        .png => unreachable,
    };
    const pixels = try alloc.alloc(u8, width * height * bpp);
    @memset(pixels, 0x40);
    try screen.kitty_images.addImage(std.testing.io, alloc, screen, .{
        .id = id,
        .width = width,
        .height = height,
        .format = format,
        .data = .{ .complete = pixels },
    });
}

fn testPin(term: *vt.Terminal, x: u16, y: u16) !*vt.PageList.Pin {
    return term.screens.active.pages.trackPin(
        term.screens.active.pages.pin(.{ .active = .{ .x = x, .y = y } }).?,
    );
}

test "replay recreates images in a fresh terminal" {
    const alloc = std.testing.allocator;
    var src = try testTerminal(alloc, 20, 6);
    defer src.deinit(alloc);
    var s = src.vtStream();
    defer s.deinit();
    const pixels = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    var b64: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, &pixels);
    var seq: std.ArrayList(u8) = .empty;
    defer seq.deinit(alloc);
    try seq.appendSlice(alloc, "\x1b[3;4H");
    try seq.print(alloc, "\x1b_Ga=t,f=32,s=2,v=2,i=7,q=2;{s}\x1b\\", .{enc});
    try seq.appendSlice(alloc, "\x1b_Ga=p,i=7,c=3,r=2,C=1\x1b\\");
    s.nextSlice(seq.items);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try appendReplay(alloc, &src, &out);
    try std.testing.expect(out.items.len > 0);

    var dst = try testTerminal(alloc, 20, 6);
    defer dst.deinit(alloc);
    var ds = dst.vtStream();
    defer ds.deinit();
    ds.nextSlice(out.items);
    const st = &dst.screens.active.kitty_images;
    try std.testing.expect(st.imageById(7) != null);
    try std.testing.expectEqual(@as(usize, 1), st.placements.count());
}

test "collect keeps only the final opaque full-frame placement" {
    const alloc = std.testing.allocator;
    var term = try testTerminal(alloc, 10, 10);
    defer term.deinit(alloc);
    const storage = &term.screens.active.kitty_images;

    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        try testImage(alloc, &term, i + 1, 100, 100, .rgb);
        const pin = try testPin(&term, 0, 0);
        try storage.addPlacement(std.testing.io, alloc, term.screens.active, i + 1, 1, .{
            .location = .{ .pin = pin },
            .columns = 10,
            .rows = 10,
            .z = @intCast(i),
        });
    }

    const items = try collect(alloc, &term, .viewport);
    defer alloc.free(items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(u32, 3), items[0].image_id);
}

test "collect z-sorts overlapping placements" {
    const alloc = std.testing.allocator;
    var term = try testTerminal(alloc, 10, 10);
    defer term.deinit(alloc);
    const storage = &term.screens.active.kitty_images;

    try testImage(alloc, &term, 1, 10, 10, .rgb);
    var pin = try testPin(&term, 0, 0);
    try storage.addPlacement(std.testing.io, alloc, term.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
        .z = 5,
    });

    try testImage(alloc, &term, 2, 10, 10, .rgb);
    pin = try testPin(&term, 2, 0);
    try storage.addPlacement(std.testing.io, alloc, term.screens.active, 2, 1, .{
        .location = .{ .pin = pin },
        .columns = 2,
        .rows = 1,
        .z = 1,
    });

    const items = try collect(alloc, &term, .viewport);
    defer alloc.free(items);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(@as(u32, 2), items[0].image_id);
    try std.testing.expectEqual(@as(u32, 1), items[1].image_id);
}

test "collect resolves relative placements rooted at a pin" {
    const alloc = std.testing.allocator;
    var term = try testTerminal(alloc, 10, 10);
    defer term.deinit(alloc);
    const storage = &term.screens.active.kitty_images;

    try testImage(alloc, &term, 1, 1, 1, .rgb);
    const pin = try testPin(&term, 2, 1);
    try storage.addPlacement(std.testing.io, alloc, term.screens.active, 1, 1, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });
    try storage.addPlacement(std.testing.io, alloc, term.screens.active, 1, 2, .{
        .location = .{ .relative = .{
            .parent = .{
                .image_id = 1,
                .placement_id = .{ .tag = .external, .id = 1 },
            },
            .horizontal_offset = 3,
            .vertical_offset = 2,
        } },
        .columns = 1,
        .rows = 1,
        .z = 1,
    });

    const items = try collect(alloc, &term, .viewport);
    defer alloc.free(items);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(@as(i32, 1), items[0].row);
    try std.testing.expectEqual(@as(u32, 2), items[0].col);
    try std.testing.expectEqual(@as(i32, 3), items[1].row);
    try std.testing.expectEqual(@as(u32, 5), items[1].col);
}

test "collect resolves unicode placeholder placements" {
    const alloc = std.testing.allocator;
    var term = try testTerminal(alloc, 5, 5);
    defer term.deinit(alloc);
    term.modes.set(.grapheme_cluster, true);

    try testImage(alloc, &term, 1, 10, 10, .rgb);
    try term.screens.active.kitty_images.addPlacement(
        std.testing.io,
        alloc,
        term.screens.active,
        1,
        1,
        .{ .location = .virtual },
    );

    try term.setAttribute(.{ .@"256_fg" = 1 });
    try term.setAttribute(.{ .@"256_underline_color" = 1 });
    term.screens.active.cursorAbsolute(0, 0);
    try term.printString("\u{10EEEE}\u{10EEEE}");

    const items = try collect(alloc, &term, .viewport);
    defer alloc.free(items);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqual(@as(i32, 0), items[0].row);
    try std.testing.expectEqual(@as(u32, 0), items[0].col);
    try std.testing.expectEqual(@as(u32, 2), items[0].cols);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try std.testing.expect(try appendPlacement(alloc, &out, &items[0], 1, 5, 1));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2;1H") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "c=2") != null);
}
test "cellSizeFromPixels derives cell metrics" {
    const c = cellSizeFromPixels(100, 40, 1000, 960).?;
    try std.testing.expectEqual(@as(u32, 10), c.w);
    try std.testing.expectEqual(@as(u32, 24), c.h);
    try std.testing.expect(cellSizeFromPixels(100, 40, 0, 0) == null);
    try std.testing.expect(cellSizeFromPixels(0, 40, 1000, 960) == null);
}

test "setCellSize rejects invalid sizes" {
    defer _ = setCellSize(default_cell_px_w, default_cell_px_h);
    try std.testing.expect(!setCellSize(0, 16));
    try std.testing.expect(!setCellSize(8, 100000));
    try std.testing.expect(setCellSize(10, 24));
    try std.testing.expectEqual(@as(u32, 10), cell_px_w);
}

test "parseCellSize reads WxH and rejects junk" {
    const c = parseCellSize("9x20").?;
    try std.testing.expectEqual(@as(u32, 9), c.w);
    try std.testing.expectEqual(@as(u32, 20), c.h);
    try std.testing.expect(parseCellSize("9") == null);
    try std.testing.expect(parseCellSize("x20") == null);
    try std.testing.expect(parseCellSize("0x20") == null);
    try std.testing.expect(parseCellSize("9x20x1") == null);
}

test "compressed transmit shrinks the stream and round-trips through a terminal" {
    const alloc = std.testing.allocator;
    var src = try testTerminal(alloc, 20, 6);
    defer src.deinit(alloc);
    // 64x64 rgba is 16 KiB of one repeated byte, over the compression floor
    try testImage(alloc, &src, 5, 64, 64, .rgba);
    var image = src.screens.active.kitty_images.imageById(5).?;

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try std.testing.expect(try appendTransmitOpts(alloc, &image, &raw, false));
    try std.testing.expect(std.mem.indexOf(u8, raw.items, "o=z") == null);

    var packed_out: std.ArrayList(u8) = .empty;
    defer packed_out.deinit(alloc);
    try std.testing.expect(try appendTransmitOpts(alloc, &image, &packed_out, true));
    try std.testing.expect(std.mem.indexOf(u8, packed_out.items, ",o=z") != null);
    try std.testing.expect(packed_out.items.len * 4 < raw.items.len);

    // the terminal decompresses it back to the same pixels
    var dst = try testTerminal(alloc, 20, 6);
    defer dst.deinit(alloc);
    var ds = dst.vtStream();
    defer ds.deinit();
    ds.nextSlice(packed_out.items);
    const got = dst.screens.active.kitty_images.imageById(5).?;
    try std.testing.expectEqual(@as(u32, 64), got.width);
    const want = image.data.bytes().?;
    const have = got.data.bytes().?;
    try std.testing.expectEqualSlices(u8, want, have);
}

test "small payloads are never compressed" {
    const alloc = std.testing.allocator;
    var src = try testTerminal(alloc, 20, 6);
    defer src.deinit(alloc);
    try testImage(alloc, &src, 6, 10, 10, .rgb);
    var image = src.screens.active.kitty_images.imageById(6).?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try std.testing.expect(try appendTransmitOpts(alloc, &image, &out, true));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "o=z") == null);
}
