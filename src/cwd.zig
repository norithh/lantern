//! find a process's current directory from the OS, so a new tab opens where
//! the active one is.
//!
//! this reads the live cwd of the session's child instead of trusting OSC 7,
//! which lantern doesn't inject and which can point at a remote dir over ssh.

const std = @import("std");
const builtin = @import("builtin");
const posix = @import("sys.zig");

/// absolute cwd of pid written into buf. null if it can't be found (process
/// gone, path too long, unsupported platform).
pub fn ofPid(buf: []u8, pid: posix.pid_t) ?[]const u8 {
    // reference the macOS layout on every target so its comptime size checks
    // always run. only touches a type, so nothing macOS leaks into the link.
    comptime {
        _ = darwin.proc_vnodepathinfo;
    }
    return switch (builtin.os.tag) {
        .linux => linuxCwd(buf, pid),
        .macos, .ios, .tvos, .watchos, .visionos => darwinCwd(buf, pid),
        else => null,
    };
}

/// /proc/<pid>/cwd is a symlink to the directory
fn linuxCwd(buf: []u8, pid: posix.pid_t) ?[]const u8 {
    var link_buf: [32]u8 = undefined;
    const link = std.fmt.bufPrint(&link_buf, "/proc/{d}/cwd", .{pid}) catch return null;
    const path = posix.readlink(link, buf) catch return null;
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return null;
    return path;
}

/// no /proc on macOS, use proc_pidinfo with PROC_PIDVNODEPATHINFO
fn darwinCwd(buf: []u8, pid: posix.pid_t) ?[]const u8 {
    var info: darwin.proc_vnodepathinfo = undefined;
    const size: c_int = @sizeOf(darwin.proc_vnodepathinfo);
    // only filled when the size matches the struct exactly, a short read is a failure
    if (darwin.proc_pidinfo(pid, darwin.PROC_PIDVNODEPATHINFO, 0, &info, size) != size) {
        return null;
    }
    const path = std.mem.sliceTo(&info.pvi_cdir.vip_path, 0);
    if (path.len == 0 or path.len > buf.len or !std.fs.path.isAbsolute(path)) return null;
    @memcpy(buf[0..path.len], path);
    return buf[0..path.len];
}

/// mirror of the <sys/proc_info.h> layout. we only read pvi_cdir.vip_path,
/// but the kernel rejects any size other than struct proc_vnodepathinfo, so
/// the whole thing is spelled out and its size checked at comptime.
const darwin = struct {
    const PROC_PIDVNODEPATHINFO: c_int = 9;
    const MAXPATHLEN = 1024;

    const vinfo_stat = extern struct {
        vst_dev: u32,
        vst_mode: u16,
        vst_nlink: u16,
        vst_ino: u64,
        vst_uid: u32,
        vst_gid: u32,
        vst_atime: i64,
        vst_atimensec: i64,
        vst_mtime: i64,
        vst_mtimensec: i64,
        vst_ctime: i64,
        vst_ctimensec: i64,
        vst_birthtime: i64,
        vst_birthtimensec: i64,
        vst_size: i64,
        vst_blocks: i64,
        vst_blksize: i32,
        vst_flags: u32,
        vst_gen: u32,
        vst_rdev: u32,
        vst_qspare: [2]i64,
    };
    const fsid_t = extern struct { val: [2]i32 };
    const vnode_info = extern struct {
        vi_stat: vinfo_stat,
        vi_type: i32,
        vi_pad: i32,
        vi_fsid: fsid_t,
    };
    const vnode_info_path = extern struct {
        vip_vi: vnode_info,
        vip_path: [MAXPATHLEN]u8,
    };
    const proc_vnodepathinfo = extern struct {
        pvi_cdir: vnode_info_path,
        pvi_rdir: vnode_info_path,
    };

    comptime {
        // matches macOS <sys/proc_info.h>. any other size is rejected by the
        // syscall, so drift should break the build.
        std.debug.assert(@sizeOf(proc_vnodepathinfo) == 2352);
        std.debug.assert(@offsetOf(proc_vnodepathinfo, "pvi_cdir") +
            @offsetOf(vnode_info_path, "vip_path") == 152);
    }

    extern "c" fn proc_pidinfo(
        pid: c_int,
        flavor: c_int,
        arg: u64,
        buffer: ?*anyopaque,
        buffersize: c_int,
    ) c_int;
};

test "ofPid reports a child's working directory" {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpRealPath(alloc, tmp.dir);
    defer alloc.free(dir);

    // child that just sits in `dir` so we can read its cwd
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "sleep", "30" },
        .cwd = .{ .path = dir },
    });
    defer child.kill(std.testing.io);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // spawn returns before the child has chdir'd and exec'd, so poll until the
    // cwd settles on dir (or give up)
    var matched = false;
    var tries: usize = 0;
    while (tries < 300) : (tries += 1) {
        if (child.id) |pid| {
            if (ofPid(&buf, pid)) |p| {
                if (std.mem.eql(u8, p, dir)) {
                    matched = true;
                    break;
                }
            }
        }
        posix.sleep(10 * std.time.ns_per_ms);
    }
    try std.testing.expect(matched);
}

/// absolute path for a test temp dir (0.17 has no realpathAlloc)
fn tmpRealPath(alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try dir.realPath(std.testing.io, &buf);
    return alloc.dupe(u8, buf[0..n]);
}
