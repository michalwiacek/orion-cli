//! Process runtime handles (Io, environment) captured once in `main`.
//!
//! Zig 0.16+ routes all I/O through `std.Io`. Commands keep their
//! `run(allocator, args)` shape and reach the runtime through here; tests get
//! `std.testing.io` / `std.testing.environ` automatically.
const std = @import("std");
const builtin = @import("builtin");

pub const File = std.Io.File;
pub const Dir = std.Io.Dir;

var io_value: std.Io = undefined;
var environ_value: std.process.Environ = undefined;

pub fn init(process_init: std.process.Init) void {
    io_value = process_init.io;
    environ_value = process_init.minimal.environ;
}

pub fn io() std.Io {
    return if (builtin.is_test) std.testing.io else io_value;
}

fn environ() std.process.Environ {
    return if (builtin.is_test) std.testing.environ else environ_value;
}

pub fn getEnvVarOwned(allocator: std.mem.Allocator, key: []const u8) ![]u8 {
    return environ().getAlloc(allocator, key) catch |err| switch (err) {
        error.EnvironmentVariableMissing => error.EnvironmentVariableNotFound,
        else => err,
    };
}

pub fn getCwdAlloc(allocator: std.mem.Allocator) ![]u8 {
    const z = try std.process.currentPathAlloc(io(), allocator);
    defer allocator.free(z);
    return allocator.dupe(u8, z);
}

pub fn setCwd(path: []const u8) !void {
    return std.process.setCurrentPath(io(), path);
}

pub fn openFileAbsolute(path: []const u8, options: Dir.OpenFileOptions) !File {
    return Dir.openFileAbsolute(io(), path, options);
}

pub fn createFileAbsolute(path: []const u8, options: Dir.CreateFileOptions) !File {
    return Dir.createFileAbsolute(io(), path, options);
}

pub fn openDirAbsolute(path: []const u8, options: Dir.OpenOptions) !Dir {
    return Dir.openDirAbsolute(io(), path, options);
}

pub fn makeDirAbsolute(path: []const u8) !void {
    return Dir.createDirAbsolute(io(), path, .default_dir);
}

pub fn makePath(path: []const u8) !void {
    return Dir.cwd().createDirPath(io(), path);
}

pub fn deleteFileAbsolute(path: []const u8) !void {
    return Dir.deleteFileAbsolute(io(), path);
}

pub fn readToEndAlloc(file: File, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io(), &buf);
    return reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.ReadFailed => reader.err orelse error.ReadFailed,
        else => err,
    };
}

pub fn writeAll(file: File, bytes: []const u8) !void {
    return file.writeStreamingAll(io(), bytes);
}

/// Writes at the current end of file (append-style logs).
pub fn appendAll(file: File, bytes: []const u8) !void {
    return file.writePositionalAll(io(), bytes, try file.length(io()));
}

/// Closes a File or Dir.
pub fn close(handle: anytype) void {
    handle.close(io());
}

pub fn cwd() Dir {
    return Dir.cwd();
}

pub fn openFileCwd(path: []const u8, options: Dir.OpenFileOptions) !File {
    return Dir.cwd().openFile(io(), path, options);
}

/// Absolute path for `path` relative to cwd (no sentinel, plain `allocator.free`).
pub fn realpathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try Dir.cwd().realPathFileAlloc(io(), path, allocator);
    defer allocator.free(z);
    return allocator.dupe(u8, z);
}

/// Absolute path of `sub_path` inside `dir` (no sentinel, plain `allocator.free`).
pub fn dirRealpathAlloc(dir: Dir, allocator: std.mem.Allocator, sub_path: []const u8) ![]u8 {
    const z = try dir.realPathFileAlloc(io(), sub_path, allocator);
    defer allocator.free(z);
    return allocator.dupe(u8, z);
}

pub fn stdout() File {
    return File.stdout();
}

/// Unix seconds.
pub fn timestamp() i64 {
    return std.Io.Clock.real.now(io()).toSeconds();
}

pub fn milliTimestamp() i64 {
    return std.Io.Clock.real.now(io()).toMilliseconds();
}
