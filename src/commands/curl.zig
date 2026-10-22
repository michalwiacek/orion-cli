const std = @import("std");
const rt = @import("../rt.zig");
const app_config = @import("../config/config.zig");
const loader = @import("../openapi/loader.zig");
const auth = @import("../auth/provider.zig");
const auth_headers = @import("../auth/headers.zig");

const OutputMode = enum {
    text,
    json,
};

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len < 1) {
        std.debug.print(
            \\Usage:
            \\  orion curl <operation-id|url-or-path> [--param key=value] [--query key=value] [--body @file.json|json] [--method METHOD] [-k] [--curl-flag FLAG] [--pretty] [--output text|json]
            \\             [--profile NAME] [--header 'Name: value' ...] [--show-secrets] [-- ...]
            \\
            \\Examples:
            \\  orion curl get:/health
            \\  orion curl get:/api/v1/offers/{{id}} --param id=123
            \\  orion curl post:/api/v1/auth/register --body '{{"email":"a@b.com","password":"x"}}'
            \\  orion curl get:/health -k
            \\  orion curl get:/health --pretty
            \\  orion curl get:/health -- --http1.1 --connect-timeout 5
            \\  orion curl post:/api/graphql --profile dsp-uat --body @query.json
            \\
            \\Profile auth is rendered as shell expressions (${{VAR}}, $(cmd), $(orion auth value)),
            \\so secrets never end up in the printed command. --show-secrets inlines resolved values.
            \\
        , .{});
        return;
    }

    const target = args[0];
    var parsed = parseCallArgs(allocator, args[1..]) catch |err| {
        printCurlError(err);
        return;
    };
    defer parsed.deinit(allocator);

    const profile_name = try app_config.explicitProfileName(allocator, parsed.profile);
    defer if (profile_name) |v| allocator.free(v);

    var loaded_cfg = app_config.loadMergedWithProfile(allocator, profile_name) catch |err| {
        printCurlError(err);
        return;
    };
    defer loaded_cfg.deinit(allocator);

    const resolved_target = resolveTarget(allocator, target, loaded_cfg.config.base_url, parsed) catch |err| {
        if (err == error.OperationNotFound) {
            if (trySuggestOperationId(allocator, target)) |hint| {
                defer allocator.free(hint);
                std.debug.print("Did you mean: {s}\n", .{hint});
            }
        }
        printCurlError(err);
        return;
    };
    defer allocator.free(resolved_target.url);
    defer allocator.free(resolved_target.method_name);

    const body = resolveBody(allocator, parsed.body) catch |err| {
        printCurlError(err);
        return;
    };
    defer if (body.owned) |buf| allocator.free(buf);

    const method_upper = try toUpperOwned(allocator, resolved_target.method_name);
    defer allocator.free(method_upper);

    const quoted_url = try shellSingleQuote(allocator, resolved_target.url);
    defer allocator.free(quoted_url);

    var tokens: std.ArrayList([]u8) = .empty;
    defer {
        for (tokens.items) |t| allocator.free(t);
        tokens.deinit(allocator);
    }
    try tokens.append(allocator, try allocator.dupe(u8, "curl"));

    for (parsed.curl_flags) |flag| {
        try tokens.append(allocator, try allocator.dupe(u8, flag));
    }
    try tokens.append(allocator, try allocator.dupe(u8, "-X"));
    try tokens.append(allocator, try allocator.dupe(u8, method_upper));
    try tokens.append(allocator, try allocator.dupe(u8, quoted_url));

    var header_set = auth.buildRequestHeaders(allocator, loaded_cfg.config, resolved_target.url, parsed.headers, .{
        .mode = if (parsed.show_secrets) .live else .shell,
        .shell_profile = loaded_cfg.config.current_profile,
    }) catch |err| {
        printCurlError(err);
        return;
    };
    defer header_set.deinit(allocator);

    for (header_set.items.items) |h| {
        try tokens.append(allocator, try allocator.dupe(u8, "-H"));
        try tokens.append(allocator, try renderHeaderArg(allocator, h));
    }

    if (body.slice) |payload| {
        if (!resolved_target.method.requestHasBody()) {
            printCurlError(error.MethodDoesNotSupportBody);
            return;
        }
        const quoted_content_type = try shellSingleQuote(allocator, "Content-Type: application/json");
        defer allocator.free(quoted_content_type);
        const quoted_payload = try shellSingleQuote(allocator, payload);
        defer allocator.free(quoted_payload);

        try tokens.append(allocator, try allocator.dupe(u8, "-H"));
        try tokens.append(allocator, try allocator.dupe(u8, quoted_content_type));
        try tokens.append(allocator, try allocator.dupe(u8, "--data-raw"));
        try tokens.append(allocator, try allocator.dupe(u8, quoted_payload));
    }

    const rendered = if (parsed.pretty)
        try renderPretty(allocator, tokens.items)
    else
        try renderSingleLine(allocator, tokens.items);
    defer allocator.free(rendered);

    if (parsed.output == .json) {
        const payload = struct {
            command: []const u8,
        }{ .command = rendered };
        std.debug.print("{f}\n", .{std.json.fmt(payload, .{})});
    } else {
        std.debug.print("[ok] Generated ready-to-run curl command\n", .{});
        std.debug.print("{s}\n", .{rendered});
    }
}

fn renderHeaderArg(allocator: std.mem.Allocator, h: auth_headers.Header) ![]u8 {
    if (!h.expr) {
        const line = try std.fmt.allocPrint(allocator, "{s}: {s}", .{ h.name, h.value });
        defer allocator.free(line);
        return shellSingleQuote(allocator, line);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    try auth_headers.appendDoubleQuoteEscaped(allocator, &out, h.name);
    try out.appendSlice(allocator, ": ");
    try out.appendSlice(allocator, h.value);
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

fn trySuggestOperationId(allocator: std.mem.Allocator, wanted: []const u8) ?[]u8 {
    const spec_path = loader.resolveSpecPath(allocator) catch return null;
    defer allocator.free(spec_path);

    var operations = loader.loadOperationsFromFile(allocator, spec_path) catch return null;
    defer operations.deinit(allocator);

    var best_score: usize = 0;
    var best: ?[]u8 = null;
    errdefer if (best) |v| allocator.free(v);

    for (operations.items) |op| {
        var score: usize = 0;
        if (std.mem.indexOf(u8, op.id, wanted) != null) score += 20;
        if (std.mem.indexOf(u8, op.path, wanted) != null) score += 10;
        if (score > best_score) {
            if (best) |old| allocator.free(old);
            best_score = score;
            best = allocator.dupe(u8, op.id) catch null;
        }
    }

    if (best_score == 0) {
        if (best) |v| allocator.free(v);
        return null;
    }
    return best;
}

const CallArgs = struct {
    method_override: ?[]const u8 = null,
    body: ?[]const u8 = null,
    pretty: bool = false,
    output: OutputMode = .text,
    path_params: []KeyValue,
    query_params: []KeyValue,
    curl_flags: [][]u8,
    headers: [][]u8,
    profile: ?[]const u8 = null,
    show_secrets: bool = false,

    fn deinit(self: *CallArgs, allocator: std.mem.Allocator) void {
        for (self.headers) |h| allocator.free(h);
        allocator.free(self.headers);
        for (self.path_params) |kv| {
            allocator.free(kv.key);
            allocator.free(kv.value);
        }
        allocator.free(self.path_params);

        for (self.query_params) |kv| {
            allocator.free(kv.key);
            allocator.free(kv.value);
        }
        allocator.free(self.query_params);

        for (self.curl_flags) |f| allocator.free(f);
        allocator.free(self.curl_flags);
        self.* = undefined;
    }
};

const KeyValue = struct {
    key: []u8,
    value: []u8,
};

const ResolvedTarget = struct {
    method: std.http.Method,
    method_name: []u8,
    url: []u8,
};

const ResolvedBody = struct {
    slice: ?[]const u8,
    owned: ?[]u8,
};

fn parseCallArgs(allocator: std.mem.Allocator, args: []const []const u8) !CallArgs {
    var path_params: std.ArrayList(KeyValue) = .empty;
    defer path_params.deinit(allocator);

    var query_params: std.ArrayList(KeyValue) = .empty;
    defer query_params.deinit(allocator);

    var curl_flags: std.ArrayList([]u8) = .empty;
    defer curl_flags.deinit(allocator);

    var header_lines: std.ArrayList([]u8) = .empty;
    defer header_lines.deinit(allocator);
    var profile: ?[]const u8 = null;
    var show_secrets = false;

    var method_override: ?[]const u8 = null;
    var body: ?[]const u8 = null;
    var pretty = false;
    var output: OutputMode = .text;
    var passthrough_mode = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (passthrough_mode) {
            try curl_flags.append(allocator, try allocator.dupe(u8, arg));
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            passthrough_mode = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--param")) {
            if (i + 1 >= args.len) return error.MissingParamValue;
            i += 1;
            const kv = try parseKeyValueOwned(allocator, args[i]);
            try path_params.append(allocator, kv);
            continue;
        }
        if (std.mem.eql(u8, arg, "--query")) {
            if (i + 1 >= args.len) return error.MissingQueryValue;
            i += 1;
            const kv = try parseKeyValueOwned(allocator, args[i]);
            try query_params.append(allocator, kv);
            continue;
        }
        if (std.mem.eql(u8, arg, "--body")) {
            if (i + 1 >= args.len) return error.MissingBodyValue;
            i += 1;
            body = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--method")) {
            if (i + 1 >= args.len) return error.MissingMethodValue;
            i += 1;
            method_override = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--curl-flag")) {
            if (i + 1 >= args.len) return error.MissingCurlFlagValue;
            i += 1;
            try curl_flags.append(allocator, try allocator.dupe(u8, args[i]));
            continue;
        }
        if (std.mem.eql(u8, arg, "--header") or std.mem.eql(u8, arg, "-H")) {
            if (i + 1 >= args.len) return error.MissingHeaderValue;
            i += 1;
            _ = try auth_headers.parseHeaderLine(args[i]);
            try header_lines.append(allocator, try allocator.dupe(u8, args[i]));
            continue;
        }
        if (std.mem.eql(u8, arg, "--profile")) {
            if (i + 1 >= args.len) return error.MissingProfileName;
            i += 1;
            profile = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--show-secrets")) {
            show_secrets = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--pretty")) {
            pretty = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--output")) {
            if (i + 1 >= args.len) return error.MissingOutputMode;
            i += 1;
            if (std.mem.eql(u8, args[i], "json")) {
                output = .json;
            } else if (std.mem.eql(u8, args[i], "text")) {
                output = .text;
            } else {
                return error.InvalidOutputMode;
            }
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') {
            // Pass through native curl flags such as -k/--insecure.
            try curl_flags.append(allocator, try allocator.dupe(u8, arg));
            continue;
        }
        return error.UnknownFlag;
    }

    return .{
        .method_override = method_override,
        .body = body,
        .pretty = pretty,
        .output = output,
        .path_params = try path_params.toOwnedSlice(allocator),
        .query_params = try query_params.toOwnedSlice(allocator),
        .curl_flags = try curl_flags.toOwnedSlice(allocator),
        .headers = try header_lines.toOwnedSlice(allocator),
        .profile = profile,
        .show_secrets = show_secrets,
    };
}

fn resolveTarget(
    allocator: std.mem.Allocator,
    target: []const u8,
    base_url: ?[]const u8,
    parsed: CallArgs,
) !ResolvedTarget {
    if (isOperationId(target)) {
        return resolveOperationTarget(allocator, target, base_url, parsed);
    }

    const method_name = parsed.method_override orelse "GET";
    const method = try parseMethod(method_name);
    const url = try resolveUrl(allocator, target, base_url, parsed.query_params);
    return .{
        .method = method,
        .method_name = try allocator.dupe(u8, method_name),
        .url = url,
    };
}

fn resolveOperationTarget(
    allocator: std.mem.Allocator,
    operation_id: []const u8,
    base_url: ?[]const u8,
    parsed: CallArgs,
) !ResolvedTarget {
    const spec_path = try loader.resolveSpecPath(allocator);
    defer allocator.free(spec_path);

    var discovered_base_url: ?[]u8 = null;
    defer if (discovered_base_url) |url| allocator.free(url);

    const effective_base_url: ?[]const u8 = if (base_url) |configured|
        configured
    else blk: {
        discovered_base_url = try loader.loadDefaultServerUrlFromFile(allocator, spec_path);
        break :blk discovered_base_url;
    };

    var operations = try loader.loadOperationsFromFile(allocator, spec_path);
    defer operations.deinit(allocator);

    for (operations.items) |op| {
        if (!std.mem.eql(u8, op.id, operation_id)) continue;

        const path = try fillPathTemplate(allocator, op.path, parsed.path_params);
        defer allocator.free(path);

        const method = try parseMethod(op.method);
        const url = try resolveUrl(allocator, path, effective_base_url, parsed.query_params);

        return .{
            .method = method,
            .method_name = try allocator.dupe(u8, op.method),
            .url = url,
        };
    }

    return error.OperationNotFound;
}

fn resolveUrl(
    allocator: std.mem.Allocator,
    raw_target: []const u8,
    base_url: ?[]const u8,
    query_params: []const KeyValue,
) ![]u8 {
    const absolute = if (std.mem.startsWith(u8, raw_target, "http://") or
        std.mem.startsWith(u8, raw_target, "https://"))
        try allocator.dupe(u8, raw_target)
    else
        try joinWithBaseUrl(allocator, base_url, raw_target);
    defer allocator.free(absolute);

    if (query_params.len == 0) {
        return allocator.dupe(u8, absolute);
    }

    return appendQueryString(allocator, absolute, query_params);
}

fn joinWithBaseUrl(
    allocator: std.mem.Allocator,
    base_url: ?[]const u8,
    raw_target: []const u8,
) ![]u8 {
    const base = base_url orelse return error.MissingBaseUrl;

    const base_has_slash = std.mem.endsWith(u8, base, "/");
    const target_has_slash = std.mem.startsWith(u8, raw_target, "/");

    if (base_has_slash and target_has_slash) {
        return try std.mem.concat(allocator, u8, &.{ base[0 .. base.len - 1], raw_target });
    }
    if (!base_has_slash and !target_has_slash) {
        return try std.mem.concat(allocator, u8, &.{ base, "/", raw_target });
    }
    return try std.mem.concat(allocator, u8, &.{ base, raw_target });
}

fn appendQueryString(
    allocator: std.mem.Allocator,
    base: []const u8,
    query_params: []const KeyValue,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try out.appendSlice(allocator, base);
    try out.append(allocator, if (std.mem.indexOfScalar(u8, base, '?') == null) '?' else '&');

    for (query_params, 0..) |kv, idx| {
        if (idx != 0) try out.append(allocator, '&');
        try out.appendSlice(allocator, kv.key);
        try out.append(allocator, '=');
        try out.appendSlice(allocator, kv.value);
    }

    return out.toOwnedSlice(allocator);
}

fn fillPathTemplate(
    allocator: std.mem.Allocator,
    template: []const u8,
    params: []const KeyValue,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var i: usize = 0;
    while (i < template.len) {
        if (template[i] != '{') {
            try out.append(allocator, template[i]);
            i += 1;
            continue;
        }

        const end_rel = std.mem.indexOfScalarPos(u8, template, i, '}') orelse return error.InvalidPathTemplate;
        const key = template[i + 1 .. end_rel];
        const val = findParamValue(params, key) orelse return error.MissingPathParam;
        try out.appendSlice(allocator, val);
        i = end_rel + 1;
    }

    return out.toOwnedSlice(allocator);
}

fn findParamValue(params: []const KeyValue, key: []const u8) ?[]const u8 {
    for (params) |kv| {
        if (std.mem.eql(u8, kv.key, key)) return kv.value;
    }
    return null;
}

fn parseMethod(raw: []const u8) !std.http.Method {
    if (std.ascii.eqlIgnoreCase(raw, "GET")) return .GET;
    if (std.ascii.eqlIgnoreCase(raw, "POST")) return .POST;
    if (std.ascii.eqlIgnoreCase(raw, "PUT")) return .PUT;
    if (std.ascii.eqlIgnoreCase(raw, "PATCH")) return .PATCH;
    if (std.ascii.eqlIgnoreCase(raw, "DELETE")) return .DELETE;
    if (std.ascii.eqlIgnoreCase(raw, "HEAD")) return .HEAD;
    if (std.ascii.eqlIgnoreCase(raw, "OPTIONS")) return .OPTIONS;
    if (std.ascii.eqlIgnoreCase(raw, "TRACE")) return .TRACE;
    return error.UnsupportedMethod;
}

fn parseKeyValueOwned(allocator: std.mem.Allocator, raw: []const u8) !KeyValue {
    const sep = std.mem.indexOfScalar(u8, raw, '=') orelse return error.InvalidKeyValue;
    if (sep == 0 or sep == raw.len - 1) return error.InvalidKeyValue;
    return .{
        .key = try allocator.dupe(u8, raw[0..sep]),
        .value = try allocator.dupe(u8, raw[sep + 1 ..]),
    };
}

fn isOperationId(target: []const u8) bool {
    if (std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://")) {
        return false;
    }
    const sep = std.mem.indexOfScalar(u8, target, ':') orelse return false;
    if (sep == 0 or sep == target.len - 1) return false;
    const maybe_method = target[0..sep];
    const maybe_path = target[sep + 1 ..];
    if (maybe_path.len == 0 or maybe_path[0] != '/') return false;
    _ = parseMethod(maybe_method) catch return false;
    return true;
}

fn resolveBody(allocator: std.mem.Allocator, raw_body: ?[]const u8) !ResolvedBody {
    const raw = raw_body orelse return .{ .slice = null, .owned = null };

    if (raw.len > 1 and raw[0] == '@') {
        const path = raw[1..];
        const bytes = try readFile(allocator, path);
        return .{ .slice = bytes, .owned = bytes };
    }

    return .{ .slice = raw, .owned = null };
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const file = try rt.openFileCwd(path, .{});
    defer rt.close(file);
    return rt.readToEndAlloc(file, allocator, 8 * 1024 * 1024);
}

fn toUpperOwned(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, raw);
    for (out) |*c| c.* = std.ascii.toUpper(c.*);
    return out;
}

fn shellSingleQuote(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try out.append(allocator, '\'');
    for (raw) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn renderSingleLine(allocator: std.mem.Allocator, tokens: []const []u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (tokens, 0..) |t, idx| {
        if (idx != 0) try out.append(allocator, ' ');
        try out.appendSlice(allocator, t);
    }
    return out.toOwnedSlice(allocator);
}

fn renderPretty(allocator: std.mem.Allocator, tokens: []const []u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    if (tokens.len == 0) return allocator.dupe(u8, "");
    try out.appendSlice(allocator, tokens[0]);
    for (tokens[1..]) |t| {
        try out.appendSlice(allocator, " \\\n  ");
        try out.appendSlice(allocator, t);
    }
    return out.toOwnedSlice(allocator);
}

fn printCurlError(err: anyerror) void {
    switch (err) {
        error.MissingBaseUrl => std.debug.print(
            "Relative path or operation-id curl requires base_url (config or OpenAPI servers[0].url). Use `orion config`.\n",
            .{},
        ),
        error.OperationNotFound => std.debug.print("Operation not found in current OpenAPI spec.\n", .{}),
        error.FileNotFound => std.debug.print("OpenAPI spec file not found. Check `openapi_spec` in config.\n", .{}),
        error.AccessDenied => std.debug.print("Cannot read required file (permission denied).\n", .{}),
        error.InvalidOpenApiDocument => {
            std.debug.print("Invalid OpenAPI document. Check that the spec is valid JSON or YAML.\n", .{});
            if (loader.getLastOpenApiErrorDetail()) |detail| {
                std.debug.print("Details: {s}\n", .{detail});
            }
        },
        error.MissingPathParam => std.debug.print("Missing required path parameter. Pass it with --param key=value.\n", .{}),
        error.InvalidKeyValue => std.debug.print("Invalid key=value format. Example: --query limit=10\n", .{}),
        error.UnknownFlag => std.debug.print("Unknown curl flag. Supported: --param --query --body --method --curl-flag --pretty --output and native curl flags like -k (or use -- passthrough)\n", .{}),
        error.MissingOutputMode => std.debug.print("Missing output mode. Use --output text|json.\n", .{}),
        error.InvalidOutputMode => std.debug.print("Invalid output mode. Use --output text|json.\n", .{}),
        error.MethodDoesNotSupportBody => std.debug.print("HTTP method does not support request body.\n", .{}),
        else => if (auth.errorMessage(err)) |msg|
            std.debug.print("{s}\n", .{msg})
        else
            std.debug.print("Curl generation failed: {s}\n", .{@errorName(err)}),
    }
}
