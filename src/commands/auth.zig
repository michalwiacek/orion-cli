const std = @import("std");
const rt = @import("../rt.zig");
const app_config = @import("../config/config.zig");
const auth = @import("../auth/provider.zig");
const secret = @import("../auth/secret.zig");
const token_cache = @import("../auth/token_cache.zig");

const Sub = enum { status, token, value, header, login, logout };

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len == 0) {
        printUsage();
        return;
    }
    const sub = std.meta.stringToEnum(Sub, args[0]) orelse {
        printUsage();
        return;
    };

    var profile_flag: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--profile")) {
            if (i + 1 >= args.len) return fail(error.MissingProfileName);
            i += 1;
            profile_flag = args[i];
            continue;
        }
        return fail(error.UnknownFlag);
    }

    const profile_name = try app_config.explicitProfileName(allocator, profile_flag);
    defer if (profile_name) |v| allocator.free(v);

    var loaded = app_config.loadMergedWithProfile(allocator, profile_name) catch |err| return fail(err);
    defer loaded.deinit(allocator);
    const cfg = loaded.config;

    const auth_json = cfg.auth_json orelse {
        std.debug.print("No auth configured for profile: {s}\n", .{cfg.current_profile orelse "(none)"});
        if (sub != .status) std.process.exit(1);
        return;
    };
    var spec = auth.parseSpec(allocator, auth_json) catch |err| return fail(err);
    defer spec.deinit();

    runSub(allocator, sub, cfg, spec.value) catch |err| return fail(err);
}

fn runSub(allocator: std.mem.Allocator, sub: Sub, cfg: app_config.Config, spec: auth.Spec) !void {
    const kind = try spec.kind();
    switch (sub) {
        .status => try printStatus(allocator, cfg, spec, kind),
        .token => {
            const token = switch (kind) {
                .bearer => try secret.resolve(allocator, spec.token orelse return error.AuthMissingToken),
                .oauth2_client_credentials => blk: {
                    var t = try auth.obtainToken(allocator, spec, false);
                    defer t.deinit(allocator);
                    break :blk try allocator.dupe(u8, t.access_token);
                },
                else => return error.AuthHasNoToken,
            };
            defer allocator.free(token);
            try writeStdoutLine(token);
        },
        .value, .header => {
            const h = (try auth.authHeader(allocator, spec, .{})) orelse return error.AuthHasNoToken;
            defer allocator.free(h.name);
            defer allocator.free(h.value);
            if (sub == .value) {
                try writeStdoutLine(h.value);
            } else {
                const line = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ h.name, h.value });
                defer allocator.free(line);
                try writeStdoutLine(line);
            }
        },
        .login => {
            if (kind != .oauth2_client_credentials) return error.AuthNotRefreshable;
            var t = try auth.obtainToken(allocator, spec, true);
            defer t.deinit(allocator);
            std.debug.print("[ok] Token fetched, expires in {d}s\n", .{t.expires_at - rt.timestamp()});
        },
        .logout => {
            if (kind != .oauth2_client_credentials) return error.AuthNotRefreshable;
            var client = try auth.resolveClient(allocator, spec);
            defer client.deinit(allocator);
            const path = try auth.cachePath(allocator, client);
            defer allocator.free(path);
            const removed = try token_cache.remove(path);
            std.debug.print("{s}\n", .{if (removed) "[ok] Cached token removed" else "No cached token"});
        },
    }
}

fn printStatus(allocator: std.mem.Allocator, cfg: app_config.Config, spec: auth.Spec, kind: auth.AuthType) !void {
    std.debug.print("Profile: {s}\n", .{cfg.current_profile orelse "(none)"});
    std.debug.print("Base URL: {s}\n", .{cfg.base_url orelse "(none)"});
    std.debug.print("Auth type: {s}\n", .{@tagName(kind)});
    switch (kind) {
        .none => {},
        .bearer => std.debug.print("Token: <{s}>\n", .{secret.describe(spec.token orelse "")}),
        .header, .cookie => {
            std.debug.print("Name: {s}\n", .{spec.name orelse "(missing)"});
            std.debug.print("Value: <{s}>\n", .{secret.describe(spec.value orelse "")});
        },
        .oauth2_client_credentials => {
            std.debug.print("Token URL: {s}\n", .{spec.token_url orelse "(missing)"});
            std.debug.print("Client ID: <{s}>\n", .{secret.describe(spec.client_id orelse "")});
            std.debug.print("Client secret: <{s}>\n", .{secret.describe(spec.client_secret orelse "")});
            std.debug.print("Scope: {s}\n", .{spec.scope orelse "(none)"});
            std.debug.print("Client auth: {s}\n", .{@tagName(try auth.clientAuth(spec))});

            var client = try auth.resolveClient(allocator, spec);
            defer client.deinit(allocator);
            const path = try auth.cachePath(allocator, client);
            defer allocator.free(path);

            if (try token_cache.load(allocator, path)) |cached| {
                var t = cached;
                defer t.deinit(allocator);
                const left = t.expires_at - rt.timestamp();
                if (left > 0) {
                    std.debug.print("Cached token: valid for {d}s (refresh at {d}s)\n", .{ left, @max(left - spec.skew(), 0) });
                } else {
                    std.debug.print("Cached token: expired\n", .{});
                }
            } else {
                std.debug.print("Cached token: none\n", .{});
            }
        },
    }
}

fn writeStdoutLine(s: []const u8) !void {
    const out = rt.stdout();
    try rt.writeAll(out, s);
    try rt.writeAll(out, "\n");
}

fn fail(err: anyerror) void {
    const msg = switch (err) {
        error.AuthHasNoToken => "This auth type has no token/header to print.",
        error.AuthNotRefreshable => "Only oauth2_client_credentials auth has a token cache.",
        error.UnknownFlag => "Unknown flag. Use `orion auth` for usage.",
        else => auth.errorMessage(err) orelse @errorName(err),
    };
    std.debug.print("{s}\n", .{msg});
    std.process.exit(1);
}

fn printUsage() void {
    std.debug.print(
        \\Usage:
        \\  orion auth status [--profile NAME]   Show auth type, secret sources and token cache state
        \\  orion auth token  [--profile NAME]   Print raw token to stdout (bearer / oauth2)
        \\  orion auth value  [--profile NAME]   Print auth header value to stdout (e.g. "Bearer ...")
        \\  orion auth header [--profile NAME]   Print full auth header line to stdout
        \\  orion auth login  [--profile NAME]   Force-fetch a fresh oauth2 token
        \\  orion auth logout [--profile NAME]   Drop the cached oauth2 token
        \\
        \\Examples:
        \\  curl -H "$(orion auth header --profile dsp-uat)" https://uat.trader.adgear.com/api/graphql
        \\  TOKEN=$(orion auth token)
        \\
    , .{});
}
