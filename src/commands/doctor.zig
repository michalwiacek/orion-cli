const std = @import("std");
const app_config = @import("../config/config.zig");
const loader = @import("../openapi/loader.zig");
const auth = @import("../auth/provider.zig");
const secret = @import("../auth/secret.zig");

const OutputMode = enum {
    text,
    json,
};

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) !void {
    var output: OutputMode = .text;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--output")) {
            if (i + 1 >= args.len) return error.MissingOutputMode;
            i += 1;
            if (std.mem.eql(u8, args[i], "json")) output = .json else if (std.mem.eql(u8, args[i], "text")) output = .text else return error.InvalidOutputMode;
            continue;
        }
        return error.UnknownFlag;
    }

    var loaded = try app_config.loadMerged(allocator);
    defer loaded.deinit(allocator);

    const spec_path = loader.resolveSpecPath(allocator) catch null;
    defer if (spec_path) |p| allocator.free(p);

    var operations_count: usize = 0;
    var spec_load_ok = false;
    if (spec_path) |p| {
        var ops = loader.loadOperationsFromFile(allocator, p) catch null;
        if (ops) |*list| {
            defer list.deinit(allocator);
            operations_count = list.items.len;
            spec_load_ok = true;
        }
    }

    const has_base_url = loaded.config.base_url != null;
    const has_project_config = loaded.project_path != null;

    var auth_type: []const u8 = "none";
    var auth_spec: ?auth.ParsedSpec = null;
    defer if (auth_spec) |*p| p.deinit();
    if (loaded.config.auth_json) |raw| {
        if (auth.parseSpec(allocator, raw)) |parsed| {
            auth_spec = parsed;
            auth_type = parsed.value.type;
        } else |_| {
            auth_type = "invalid";
        }
    }

    // Project config tends to get committed: literal secrets there are a leak waiting to happen.
    var literal_secrets: usize = 0;
    if (loaded.project_path) |p| literal_secrets = countLiteralSecrets(allocator, p) catch 0;

    if (output == .json) {
        const Json = struct {
            global_config_path: []const u8,
            global_config_found: bool,
            project_config_found: bool,
            base_url_set: bool,
            spec_path: ?[]const u8,
            spec_load_ok: bool,
            operations_count: usize,
            auth_type: []const u8,
            project_literal_secrets: usize,
        };

        std.debug.print("{f}\n", .{std.json.fmt(Json{
            .global_config_path = loaded.global_path,
            .global_config_found = loaded.global_exists,
            .project_config_found = has_project_config,
            .base_url_set = has_base_url,
            .spec_path = spec_path,
            .spec_load_ok = spec_load_ok,
            .operations_count = operations_count,
            .auth_type = auth_type,
            .project_literal_secrets = literal_secrets,
        }, .{})});
        return;
    }

    std.debug.print("Doctor\n", .{});
    std.debug.print("  global config: {s} ({s})\n", .{ loaded.global_path, if (loaded.global_exists) "found" else "missing" });
    std.debug.print("  project config: {s}\n", .{if (has_project_config) "found" else "missing"});
    std.debug.print("  base_url: {s}\n", .{if (has_base_url) "set" else "unset"});
    std.debug.print("  spec path: {s}\n", .{if (spec_path) |p| p else "unresolved"});
    std.debug.print("  spec parse: {s}\n", .{if (spec_load_ok) "ok" else "failed"});
    std.debug.print("  operations: {d}\n", .{operations_count});
    std.debug.print("  auth: {s}\n", .{auth_type});
    if (literal_secrets > 0) {
        std.debug.print(
            "  [warn] {d} literal secret(s) in project config {s}; use env:VAR or cmd:... instead\n",
            .{ literal_secrets, loaded.project_path.? },
        );
    }
}

fn countLiteralSecrets(allocator: std.mem.Allocator, project_path: []const u8) !usize {
    var cfg = try app_config.loadConfigFile(allocator, project_path);
    defer cfg.deinit(allocator);

    var count: usize = 0;
    count += try literalSecretsIn(allocator, cfg.auth_json);
    for (cfg.profiles) |entry| count += try literalSecretsIn(allocator, entry.profile.auth_json);
    return count;
}

fn literalSecretsIn(allocator: std.mem.Allocator, auth_json: ?[]const u8) !usize {
    const raw = auth_json orelse return 0;
    var parsed = auth.parseSpec(allocator, raw) catch return 0;
    defer parsed.deinit();
    const spec = parsed.value;

    var count: usize = 0;
    for ([_]?[]const u8{ spec.token, spec.value, spec.client_secret }) |maybe| {
        const v = maybe orelse continue;
        if (secret.kindOf(v) == .literal) count += 1;
    }
    return count;
}
