const std = @import("std");
const rt = @import("../rt.zig");

/// Secret references used in profile config values:
///   env:NAME      value of environment variable NAME
///   cmd:COMMAND   trimmed stdout of `/bin/sh -c COMMAND` (vault, pass, op, ...)
///   anything else literal value
pub const Kind = enum { literal, env, cmd };

pub fn kindOf(raw: []const u8) Kind {
    if (std.mem.startsWith(u8, raw, "env:")) return .env;
    if (std.mem.startsWith(u8, raw, "cmd:")) return .cmd;
    return .literal;
}

pub fn resolve(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    switch (kindOf(raw)) {
        .literal => return allocator.dupe(u8, raw),
        .env => {
            const name = raw["env:".len..];
            return rt.getEnvVarOwned(allocator, name) catch |err| switch (err) {
                error.EnvironmentVariableNotFound => {
                    std.debug.print("Secret env var not set: {s}\n", .{name});
                    return error.SecretEnvNotSet;
                },
                else => return err,
            };
        },
        .cmd => {
            const command = raw["cmd:".len..];
            const result = try std.process.run(allocator, rt.io(), .{
                .argv = &.{ "/bin/sh", "-c", command },
                .stdout_limit = .limited(64 * 1024),
                .stderr_limit = .limited(64 * 1024),
            });
            defer allocator.free(result.stderr);
            defer allocator.free(result.stdout);

            if (!result.term.success()) {
                std.debug.print("Secret command failed: {s}\n", .{command});
                return error.SecretCommandFailed;
            }

            return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
        },
    }
}

/// Human-safe description of where a secret comes from, never the value itself.
pub fn describe(raw: []const u8) []const u8 {
    return switch (kindOf(raw)) {
        .literal => "literal",
        .env, .cmd => raw,
    };
}
