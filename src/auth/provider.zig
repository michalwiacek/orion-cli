const std = @import("std");
const rt = @import("../rt.zig");
const app_config = @import("../config/config.zig");
const secret = @import("secret.zig");
const headers_mod = @import("headers.zig");
const oauth2 = @import("oauth2.zig");
const token_cache = @import("token_cache.zig");

pub const HeaderSet = headers_mod.HeaderSet;

/// Profile `auth` object. String values may be secret refs (env:/cmd:), see secret.zig.
///
///   {"type": "bearer", "token": "env:API_TOKEN"}
///   {"type": "header", "name": "X-Api-Key", "value": "env:API_KEY"}
///   {"type": "cookie", "name": "auth_token", "value": "env:SESSION"}
///   {"type": "oauth2_client_credentials", "token_url": "...", "client_id": "...",
///    "client_secret": "cmd:vault kv get ...", "scope": "...", "audience": "...",
///    "client_auth": "body|basic", "refresh_skew_seconds": 120}
pub const AuthType = enum { none, bearer, header, cookie, oauth2_client_credentials };

pub const Spec = struct {
    type: []const u8,
    token: ?[]const u8 = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    token_url: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    client_secret: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    client_auth: ?[]const u8 = null,
    refresh_skew_seconds: ?i64 = null,

    pub fn kind(self: Spec) !AuthType {
        return std.meta.stringToEnum(AuthType, self.type) orelse error.UnknownAuthType;
    }

    pub fn skew(self: Spec) i64 {
        return self.refresh_skew_seconds orelse 120;
    }
};

pub const ParsedSpec = std.json.Parsed(Spec);

pub fn parseSpec(allocator: std.mem.Allocator, auth_json: []const u8) !ParsedSpec {
    const parsed = std.json.parseFromSlice(Spec, allocator, auth_json, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidAuthConfig;
    errdefer parsed.deinit();
    _ = try parsed.value.kind();
    return parsed;
}

pub const Mode = enum {
    /// Resolve secrets, fetch tokens.
    live,
    /// No secret resolution or network; placeholders describing the source (for --dry-run / --explain).
    describe,
    /// Shell expressions that resolve secrets at run time (for `orion curl`): env:VAR -> ${VAR},
    /// cmd:X -> $(X), oauth2 -> $(orion auth value).
    shell,
};

pub const BuildOptions = struct {
    mode: Mode = .live,
    force_refresh: bool = false,
    /// Profile name to embed in `$(orion auth value --profile ...)` for shell mode.
    shell_profile: ?[]const u8 = null,
};

/// Headers for a request to `url`: profile headers < auth header < CLI `--header` values.
/// Profile headers and auth are only attached when `url` shares the origin of `base_url`,
/// so absolute-URL calls (or reruns) never leak credentials to another host.
pub fn buildRequestHeaders(
    allocator: std.mem.Allocator,
    cfg: app_config.Config,
    url: []const u8,
    cli_headers: []const []const u8,
    opts: BuildOptions,
) !HeaderSet {
    var set: HeaderSet = .{};
    errdefer set.deinit(allocator);

    const has_profile_auth = cfg.headers_json != null or cfg.auth_json != null;
    const attach = if (cfg.base_url) |base| sameOrigin(base, url) else true;

    if (has_profile_auth and !attach) {
        std.debug.print("[warn] URL origin differs from base_url; profile headers/auth not sent.\n", .{});
    }

    if (has_profile_auth and attach) {
        if (cfg.headers_json) |raw| try applyProfileHeaders(allocator, &set, raw, opts.mode);
        if (cfg.auth_json) |raw| {
            var spec = try parseSpec(allocator, raw);
            defer spec.deinit();
            try applyAuthHeader(allocator, &set, spec.value, opts);
        }
    }

    for (cli_headers) |line| {
        const h = try headers_mod.parseHeaderLine(line);
        try set.set(allocator, h.name, h.value, false);
    }

    return set;
}

/// Whether a 401 is worth one retry with a freshly fetched token.
pub fn isRefreshable(allocator: std.mem.Allocator, cfg: app_config.Config) bool {
    const raw = cfg.auth_json orelse return false;
    var spec = parseSpec(allocator, raw) catch return false;
    defer spec.deinit();
    return (spec.value.kind() catch return false) == .oauth2_client_credentials;
}

fn applyProfileHeaders(allocator: std.mem.Allocator, set: *HeaderSet, raw: []const u8, mode: Mode) !void {
    // headers_json is always an object (config.zig only keeps objects).
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return error.InvalidHeadersConfig;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.InvalidHeadersConfig,
    };

    var it = obj.iterator();
    while (it.next()) |entry| {
        var num_buf: [32]u8 = undefined;
        const raw_value: []const u8 = switch (entry.value_ptr.*) {
            .string => |str| str,
            .integer => |n| try std.fmt.bufPrint(&num_buf, "{d}", .{n}),
            else => return error.InvalidHeadersConfig,
        };

        switch (mode) {
            .live => {
                const resolved = try secret.resolve(allocator, raw_value);
                defer allocator.free(resolved);
                try set.set(allocator, entry.key_ptr.*, resolved, secret.kindOf(raw_value) != .literal);
            },
            .shell => {
                if (secret.kindOf(raw_value) == .literal) {
                    try set.set(allocator, entry.key_ptr.*, raw_value, false);
                } else {
                    const expr = try shellValue(allocator, "", raw_value);
                    defer allocator.free(expr);
                    try set.setFull(allocator, entry.key_ptr.*, expr, false, true);
                }
            },
            .describe => {
                if (secret.kindOf(raw_value) == .literal) {
                    try set.set(allocator, entry.key_ptr.*, raw_value, false);
                } else {
                    const placeholder = try std.fmt.allocPrint(allocator, "<from {s}>", .{raw_value});
                    defer allocator.free(placeholder);
                    try set.set(allocator, entry.key_ptr.*, placeholder, false);
                }
            },
        }
    }
}

fn applyAuthHeader(allocator: std.mem.Allocator, set: *HeaderSet, spec: Spec, opts: BuildOptions) !void {
    const h = (try authHeader(allocator, spec, opts)) orelse return;
    defer allocator.free(h.name);
    defer allocator.free(h.value);
    switch (opts.mode) {
        .live => try set.set(allocator, h.name, h.value, true),
        // Placeholders are safe to print as-is.
        .describe => try set.set(allocator, h.name, h.value, false),
        .shell => try set.setFull(allocator, h.name, h.value, false, h.expr),
    }
}

pub const OwnedHeader = struct { name: []u8, value: []u8, expr: bool = false };

/// The single header the auth provider contributes, or null for `none`.
pub fn authHeader(allocator: std.mem.Allocator, spec: Spec, opts: BuildOptions) !?OwnedHeader {
    switch (try spec.kind()) {
        .none => return null,
        .bearer => {
            const token = spec.token orelse return error.AuthMissingToken;
            return .{
                .name = try allocator.dupe(u8, "Authorization"),
                .value = try valueWithPrefix(allocator, "Bearer ", token, opts.mode),
                .expr = isExpr(token, opts.mode),
            };
        },
        .header => {
            const name = spec.name orelse return error.AuthMissingName;
            const value = spec.value orelse return error.AuthMissingValue;
            return .{
                .name = try allocator.dupe(u8, name),
                .value = try valueWithPrefix(allocator, "", value, opts.mode),
                .expr = isExpr(value, opts.mode),
            };
        },
        .cookie => {
            const name = spec.name orelse return error.AuthMissingName;
            const value = spec.value orelse return error.AuthMissingValue;
            const prefix = try std.fmt.allocPrint(allocator, "{s}=", .{name});
            defer allocator.free(prefix);
            return .{
                .name = try allocator.dupe(u8, "Cookie"),
                .value = try valueWithPrefix(allocator, prefix, value, opts.mode),
                .expr = isExpr(value, opts.mode),
            };
        },
        .oauth2_client_credentials => {
            const value = switch (opts.mode) {
                .describe => try allocator.dupe(u8, "Bearer <oauth2 client_credentials token>"),
                .shell => if (opts.shell_profile) |p| blk: {
                    var out: std.ArrayList(u8) = .empty;
                    errdefer out.deinit(allocator);
                    try out.appendSlice(allocator, "$(orion auth value --profile '");
                    // Inside $(...) a fresh quoting context starts; single quotes protect the name.
                    for (p) |c| {
                        if (c == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, c);
                    }
                    try out.appendSlice(allocator, "')");
                    break :blk try out.toOwnedSlice(allocator);
                } else try allocator.dupe(u8, "$(orion auth value)"),
                .live => blk: {
                    var token = try obtainToken(allocator, spec, opts.force_refresh);
                    defer token.deinit(allocator);
                    break :blk try std.fmt.allocPrint(allocator, "Bearer {s}", .{token.access_token});
                },
            };
            return .{ .name = try allocator.dupe(u8, "Authorization"), .value = value, .expr = opts.mode == .shell };
        },
    }
}

fn valueWithPrefix(allocator: std.mem.Allocator, prefix: []const u8, raw: []const u8, mode: Mode) ![]u8 {
    switch (mode) {
        .live => {
            const resolved = try secret.resolve(allocator, raw);
            defer allocator.free(resolved);
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, resolved });
        },
        .describe => return std.fmt.allocPrint(allocator, "{s}<{s}>", .{ prefix, secret.describe(raw) }),
        .shell => {
            if (secret.kindOf(raw) == .literal) return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, raw });
            return shellValue(allocator, prefix, raw);
        },
    }
}

fn isExpr(raw: []const u8, mode: Mode) bool {
    return mode == .shell and secret.kindOf(raw) != .literal;
}

/// Double-quote-safe shell expression: escaped literal prefix followed by ${VAR} or $(cmd).
fn shellValue(allocator: std.mem.Allocator, prefix: []const u8, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try headers_mod.appendDoubleQuoteEscaped(allocator, &out, prefix);
    switch (secret.kindOf(raw)) {
        .env => {
            try out.appendSlice(allocator, "${");
            try out.appendSlice(allocator, raw["env:".len..]);
            try out.append(allocator, '}');
        },
        .cmd => {
            try out.appendSlice(allocator, "$(");
            try out.appendSlice(allocator, raw["cmd:".len..]);
            try out.append(allocator, ')');
        },
        .literal => try headers_mod.appendDoubleQuoteEscaped(allocator, &out, raw),
    }
    return out.toOwnedSlice(allocator);
}

/// Resolved (non-secret) identity of an oauth2 client; client_secret is resolved lazily on cache miss.
pub const ResolvedClient = struct {
    token_url: []u8,
    client_id: []u8,
    scope: ?[]u8,
    audience: ?[]u8,

    pub fn deinit(self: *ResolvedClient, allocator: std.mem.Allocator) void {
        allocator.free(self.token_url);
        allocator.free(self.client_id);
        if (self.scope) |v| allocator.free(v);
        if (self.audience) |v| allocator.free(v);
        self.* = undefined;
    }

    pub fn credentials(self: ResolvedClient, client_secret: []const u8, client_auth: oauth2.ClientAuth) oauth2.ClientCredentials {
        return .{
            .token_url = self.token_url,
            .client_id = self.client_id,
            .client_secret = client_secret,
            .scope = self.scope,
            .audience = self.audience,
            .client_auth = client_auth,
        };
    }
};

pub fn resolveClient(allocator: std.mem.Allocator, spec: Spec) !ResolvedClient {
    const token_url = try secret.resolve(allocator, spec.token_url orelse return error.AuthMissingTokenUrl);
    errdefer allocator.free(token_url);
    const client_id = try secret.resolve(allocator, spec.client_id orelse return error.AuthMissingClientId);
    errdefer allocator.free(client_id);
    const scope = if (spec.scope) |v| try secret.resolve(allocator, v) else null;
    errdefer if (scope) |v| allocator.free(v);
    const audience = if (spec.audience) |v| try secret.resolve(allocator, v) else null;
    return .{ .token_url = token_url, .client_id = client_id, .scope = scope, .audience = audience };
}

pub fn clientAuth(spec: Spec) !oauth2.ClientAuth {
    const raw = spec.client_auth orelse return .body;
    return std.meta.stringToEnum(oauth2.ClientAuth, raw) orelse error.InvalidClientAuth;
}

pub fn cachePath(allocator: std.mem.Allocator, client: ResolvedClient) ![]u8 {
    return token_cache.pathFor(allocator, client.credentials("", .body));
}

pub fn obtainToken(allocator: std.mem.Allocator, spec: Spec, force_refresh: bool) !oauth2.Token {
    var client = try resolveClient(allocator, spec);
    defer client.deinit(allocator);
    const client_auth = try clientAuth(spec);

    const path = try cachePath(allocator, client);
    defer allocator.free(path);

    if (!force_refresh) {
        if (try token_cache.load(allocator, path)) |cached| {
            if (token_cache.isFresh(cached, rt.timestamp(), spec.skew())) return cached;
            var stale = cached;
            stale.deinit(allocator);
        }
    }

    const client_secret = try secret.resolve(allocator, spec.client_secret orelse return error.AuthMissingClientSecret);
    defer {
        std.crypto.secureZero(u8, client_secret);
        allocator.free(client_secret);
    }

    const token = try oauth2.fetchClientCredentials(allocator, client.credentials(client_secret, client_auth));
    token_cache.store(allocator, path, token) catch |err| {
        std.debug.print("[warn] Could not cache token: {s}\n", .{@errorName(err)});
    };
    return token;
}

/// scheme://host[:port] equality with default ports normalized; userinfo ignored.
pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    var buf_a: [512]u8 = undefined;
    var buf_b: [512]u8 = undefined;
    const oa = origin(&buf_a, a) orelse return false;
    const ob = origin(&buf_b, b) orelse return false;
    return std.mem.eql(u8, oa, ob);
}

fn origin(buf: []u8, url: []const u8) ?[]const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const scheme = url[0..sep];
    var rest = url[sep + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    rest = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at| rest = rest[at + 1 ..];

    var authority = rest;
    if (std.ascii.eqlIgnoreCase(scheme, "https") and std.mem.endsWith(u8, authority, ":443")) {
        authority = authority[0 .. authority.len - 4];
    } else if (std.ascii.eqlIgnoreCase(scheme, "http") and std.mem.endsWith(u8, authority, ":80")) {
        authority = authority[0 .. authority.len - 3];
    }

    const total = scheme.len + 3 + authority.len;
    if (total > buf.len) return null;
    _ = std.ascii.lowerString(buf[0..scheme.len], scheme);
    @memcpy(buf[scheme.len .. scheme.len + 3], "://");
    _ = std.ascii.lowerString(buf[scheme.len + 3 .. total], authority);
    return buf[0..total];
}

/// User-facing message for auth/config errors, shared by commands.
pub fn errorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ProfileNotFound => "Profile not found. Check `orion profile list`.",
        error.MissingProfileName => "Missing profile name. Use --profile <name>.",
        error.MissingHeaderValue, error.InvalidHeader => "Invalid header. Use --header 'Name: value'.",
        error.InvalidHeaderName, error.InvalidHeaderValue => "Header name/value contains forbidden characters.",
        error.InvalidAuthConfig => "Invalid `auth` object in config.",
        error.InvalidHeadersConfig => "Invalid `headers` object in config (values must be strings or integers).",
        error.UnknownAuthType => "Unknown auth type. Use none|bearer|header|cookie|oauth2_client_credentials.",
        error.InvalidClientAuth => "Invalid auth.client_auth. Use body|basic.",
        error.AuthMissingToken => "auth.token is required for bearer auth.",
        error.AuthMissingName => "auth.name is required for header/cookie auth.",
        error.AuthMissingValue => "auth.value is required for header/cookie auth.",
        error.AuthMissingTokenUrl => "auth.token_url is required for oauth2_client_credentials.",
        error.AuthMissingClientId => "auth.client_id is required for oauth2_client_credentials.",
        error.AuthMissingClientSecret => "auth.client_secret is required for oauth2_client_credentials.",
        error.SecretEnvNotSet => "A secret env var referenced in config is not set.",
        error.SecretCommandFailed => "A secret command (cmd:...) referenced in config failed.",
        error.TokenRequestFailed => "OAuth2 token request failed.",
        error.InvalidTokenResponse => "OAuth2 token endpoint returned an unexpected response.",
        else => null,
    };
}
