const std = @import("std");
const rt = @import("../rt.zig");
const http = @import("../http/client.zig");

pub const ClientAuth = enum {
    /// client_id / client_secret in the form body (Cognito sample, most providers).
    body,
    /// HTTP Basic client authentication (RFC 6749 section 2.3.1).
    basic,
};

pub const ClientCredentials = struct {
    token_url: []const u8,
    client_id: []const u8,
    client_secret: []const u8,
    scope: ?[]const u8 = null,
    audience: ?[]const u8 = null,
    client_auth: ClientAuth = .body,
};

pub const Token = struct {
    access_token: []u8,
    /// Unix seconds.
    expires_at: i64,

    pub fn deinit(self: *Token, allocator: std.mem.Allocator) void {
        allocator.free(self.access_token);
        self.* = undefined;
    }
};

const default_expires_in: i64 = 3600;

pub fn fetchClientCredentials(allocator: std.mem.Allocator, creds: ClientCredentials) !Token {
    const form = try buildForm(allocator, creds);
    defer allocator.free(form);

    var basic_value: ?[]u8 = null;
    defer if (basic_value) |v| allocator.free(v);

    var extra: [2]std.http.Header = undefined;
    var extra_len: usize = 0;
    extra[extra_len] = .{ .name = "accept", .value = "application/json" };
    extra_len += 1;
    if (creds.client_auth == .basic) {
        basic_value = try basicAuthValue(allocator, creds.client_id, creds.client_secret);
        extra[extra_len] = .{ .name = "authorization", .value = basic_value.? };
        extra_len += 1;
    }

    const res = try http.requestWithHeaders(
        allocator,
        .POST,
        creds.token_url,
        form,
        "application/x-www-form-urlencoded",
        extra[0..extra_len],
    );
    defer allocator.free(res.body);

    if (res.status < 200 or res.status >= 300) {
        // Token endpoints answer with {"error": "..."}; never contains our secret.
        std.debug.print("Token request failed ({d}): {s}\n", .{ res.status, res.body });
        return error.TokenRequestFailed;
    }

    return parseTokenResponse(allocator, res.body, rt.timestamp());
}

pub fn parseTokenResponse(allocator: std.mem.Allocator, body: []const u8, now: i64) !Token {
    const Raw = struct {
        access_token: []const u8,
        expires_in: ?i64 = null,
    };
    const parsed = std.json.parseFromSlice(Raw, allocator, body, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidTokenResponse;
    defer parsed.deinit();

    if (parsed.value.access_token.len == 0) return error.InvalidTokenResponse;
    return .{
        .access_token = try allocator.dupe(u8, parsed.value.access_token),
        .expires_at = now + (parsed.value.expires_in orelse default_expires_in),
    };
}

pub fn buildForm(allocator: std.mem.Allocator, creds: ClientCredentials) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try appendField(allocator, &out, "grant_type", "client_credentials");
    if (creds.client_auth == .body) {
        try appendField(allocator, &out, "client_id", creds.client_id);
        try appendField(allocator, &out, "client_secret", creds.client_secret);
    }
    if (creds.scope) |v| try appendField(allocator, &out, "scope", v);
    if (creds.audience) |v| try appendField(allocator, &out, "audience", v);

    return out.toOwnedSlice(allocator);
}

fn appendField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    if (out.items.len > 0) try out.append(allocator, '&');
    try appendFormEncoded(allocator, out, key);
    try out.append(allocator, '=');
    try appendFormEncoded(allocator, out, value);
}

fn appendFormEncoded(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(allocator, c);
        } else {
            try out.appendSlice(allocator, &.{ '%', hex[c >> 4], hex[c & 0xF] });
        }
    }
}

fn basicAuthValue(allocator: std.mem.Allocator, user: []const u8, pass: []const u8) ![]u8 {
    const raw = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ user, pass });
    defer allocator.free(raw);
    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, "Basic ".len + enc.calcSize(raw.len));
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = enc.encode(out["Basic ".len..], raw);
    return out;
}
