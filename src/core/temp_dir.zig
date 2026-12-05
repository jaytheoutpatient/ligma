//! Private per-process scratch directory for temporary thumbnail files.
//!
//! Writing predictable names directly under `/tmp` lets another local
//! process pre-create a symlink or file and influence what ffmpeg writes.
//! A randomly named 0700 directory keeps thumbnails private and avoids that
//! class of attack (including in the root administrator instance).

const std = @import("std");

pub const TempDir = struct {
    path: []u8,

    pub fn create(gpa: std.mem.Allocator, io: std.Io) !TempDir {
        const base = try baseDir(gpa);
        defer gpa.free(base);

        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            var random_bytes: [12]u8 = undefined;
            io.random(&random_bytes);
            var name_buffer: [64]u8 = undefined;
            const name = std.fmt.bufPrint(
                &name_buffer,
                "ligma-thumbs-{x}",
                .{random_bytes[0..]},
            ) catch unreachable;
            const path = try std.fs.path.join(gpa, &.{ base, name });

            std.Io.Dir.createDirAbsolute(
                io,
                path,
                std.Io.Dir.Permissions.fromMode(0o700),
            ) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    gpa.free(path);
                    continue;
                },
                else => {
                    gpa.free(path);
                    return err;
                },
            };
            return .{ .path = path };
        }
        return error.TempDirectoryUnavailable;
    }

    pub fn deinit(self: *TempDir, gpa: std.mem.Allocator, io: std.Io) void {
        std.Io.Dir.deleteTree(.cwd(), io, self.path) catch {};
        gpa.free(self.path);
        self.* = undefined;
    }
};

fn baseDir(gpa: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("XDG_RUNTIME_DIR")) |raw| {
        const value = std.mem.span(raw);
        if (value.len > 0 and value[0] == '/') return gpa.dupe(u8, value);
    }
    if (std.c.getenv("TMPDIR")) |raw| {
        const value = std.mem.span(raw);
        if (value.len > 0 and value[0] == '/') return gpa.dupe(u8, value);
    }
    return gpa.dupe(u8, "/tmp");
}

test "temporary directory is private and removable" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = try TempDir.create(gpa, io);
    defer tmp.deinit(gpa, io);

    const stat = try std.Io.Dir.cwd().statFile(io, tmp.path, .{ .follow_symlinks = false });
    try std.testing.expect(stat.kind == .directory);
    try std.testing.expect((stat.permissions.toMode() & 0o077) == 0);

    const child = try std.fs.path.join(gpa, &.{ tmp.path, "thumb.png" });
    defer gpa.free(child);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = child, .data = "x" });
}
