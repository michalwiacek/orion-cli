const std = @import("std");
const rt = @import("../rt.zig");
const oauth2 = @import("oauth2.zig");

/// Token cache lives outside the project tree ($XDG_CACHE_HOME/orion/tokens or ~/.cache/orion/tokens),
/// one 0600 file per (token_url, client_id, scope, audience) so config renames never serve a stale token.
pub fn cacheKey(buf: *[16]u8, creds: oauth2.ClientCredentials) []const u8 {
    var h = std.hash.Wyhash.init(0);
    h.update(creds.token_url);
    h.update("\x00");
    h.update(creds.client_id);
    h.update("\x00");
    h.update(creds.scope orelse "");
    h.update("\x00");
    h.update(creds.audience orelse "");
    return std.fmt.bufPrint(buf, "{x:0>16}", .{h.final()}) catch unreachable;
}

/// Tests point this at a temp dir instead of the user's cache.
pub var dir_override: ?[]const u8 = null;

pub fn tokensDir(allocator: std.mem.Allocator) ![]u8 {
    if (dir_override) |d| return allocator.dupe(u8, d);
    if (rt.getEnvVarOwned(allocator, "XDG_CACHE_HOME")) |xdg| {
        defer allocator.free(xdg);
        if (xdg.len > 0) return std.fs.path.join(allocator, &.{ xdg, "orion", "tokens" });
    } else |err| switch (err) {
        error.EnvironmentVariableNotFound => {},
        else => return err,
    }
    const home = try rt.getEnvVarOwned(allocator, "HOME");
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, ".cache", "orion", "tokens" });
}

pub fn pathFor(allocator: std.mem.Allocator, creds: oauth2.ClientCredentials) ![]u8 {
    const dir = try tokensDir(allocator);
    defer allocator.free(dir);
    var key_buf: [16]u8 = undefined;
    const key = cacheKey(&key_buf, creds);
    const file_name = try std.fmt.allocPrint(allocator, "{s}.json", .{key});
    defer allocator.free(file_name);
    return std.fs.path.join(allocator, &.{ dir, file_name });
}

pub fn load(allocator: std.mem.Allocator, path: []const u8) !?oauth2.Token {
    const file = rt.openFileAbsolute(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer rt.close(file);

    const bytes = try rt.readToEndAlloc(file, allocator, 64 * 1024);
    defer allocator.free(bytes);

    const Raw = struct { access_token: []const u8, expires_at: i64 };
    const parsed = std.json.parseFromSlice(Raw, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();

    return .{
        .access_token = try allocator.dupe(u8, parsed.value.access_token),
        .expires_at = parsed.value.expires_at,
    };
}

pub fn store(allocator: std.mem.Allocator, path: []const u8, token: oauth2.Token) !void {
    const dir_path = std.fs.path.dirname(path) orelse return error.InvalidPath;
    try rt.makePath(dir_path);
    // .iterate avoids an O_PATH handle, on which fchmod is not allowed.
    const dir = try rt.openDirAbsolute(dir_path, .{ .iterate = true });
    defer rt.close(dir);
    dir.setPermissions(rt.io(), @fromBackingInt(@intCast(0o700))) catch {};

    const json_text = try std.fmt.allocPrint(allocator, "{f}\n", .{std.json.fmt(.{
        .access_token = token.access_token,
        .expires_at = token.expires_at,
    }, .{})});
    defer allocator.free(json_text);

    const file = try rt.createFileAbsolute(path, .{ .truncate = true, .permissions = @fromBackingInt(@intCast(0o600)) });
    defer rt.close(file);
    // permissions only apply on create; tighten pre-existing files too.
    file.setPermissions(rt.io(), @fromBackingInt(@intCast(0o600))) catch {};
    try rt.writeAll(file, json_text);
}

pub fn remove(path: []const u8) !bool {
    rt.deleteFileAbsolute(path) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn isFresh(token: oauth2.Token, now: i64, skew_seconds: i64) bool {
    return token.expires_at - skew_seconds > now;
}
