const std = @import("std");
const rt = @import("rt.zig");
const testing = std.testing;

const app_config = @import("config/config.zig");
const http = @import("http/client.zig");
const auth = @import("auth/provider.zig");
const headers = @import("auth/headers.zig");
const secret = @import("auth/secret.zig");
const oauth2 = @import("auth/oauth2.zig");
const token_cache = @import("auth/token_cache.zig");

test "secret refs resolve literal, env and cmd" {
    const a = testing.allocator;

    const lit = try secret.resolve(a, "plain-value");
    defer a.free(lit);
    try testing.expectEqualStrings("plain-value", lit);

    const home = try rt.getEnvVarOwned(a, "HOME");
    defer a.free(home);
    const env = try secret.resolve(a, "env:HOME");
    defer a.free(env);
    try testing.expectEqualStrings(home, env);

    const cmd = try secret.resolve(a, "cmd:printf '  s3cr3t \\n'");
    defer a.free(cmd);
    try testing.expectEqualStrings("s3cr3t", cmd);

    try testing.expectError(error.SecretEnvNotSet, secret.resolve(a, "env:ORION_SURELY_NOT_SET_42"));
    try testing.expectError(error.SecretCommandFailed, secret.resolve(a, "cmd:exit 3"));
    try testing.expectEqualStrings("literal", secret.describe("abc"));
    try testing.expectEqualStrings("env:X", secret.describe("env:X"));
}

test "header set replaces case-insensitively and masks sensitive values" {
    const a = testing.allocator;
    var set: headers.HeaderSet = .{};
    defer set.deinit(a);

    try set.set(a, "Authorization", "Bearer one", false);
    try set.set(a, "type", "buyer", false);
    try set.set(a, "authorization", "Bearer two", false);

    try testing.expectEqual(@as(usize, 2), set.items.items.len);
    try testing.expectEqualStrings("Bearer two", set.get("AUTHORIZATION").?);
    try testing.expect(set.items.items[0].sensitive);
    try testing.expect(!set.items.items[1].sensitive);

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Bearer ***", headers.maskedValue(&buf, "Bearer abc"));
    try testing.expectEqualStrings("***", headers.maskedValue(&buf, "abc"));

    try testing.expectError(error.InvalidHeaderValue, set.set(a, "x", "a\r\nb", false));
    try testing.expectError(error.InvalidHeader, headers.parseHeaderLine("no-colon"));
    const parsed = try headers.parseHeaderLine(" account_id :  187 ");
    try testing.expectEqualStrings("account_id", parsed.name);
    try testing.expectEqualStrings("187", parsed.value);
}

test "sameOrigin normalizes scheme, case, default ports and userinfo" {
    try testing.expect(auth.sameOrigin("https://uat.trader.adgear.com", "https://UAT.trader.adgear.com:443/api/graphql"));
    try testing.expect(auth.sameOrigin("http://localhost:3333/base", "http://user:pw@localhost:3333/x?y=1"));
    try testing.expect(!auth.sameOrigin("https://uat.trader.adgear.com", "https://evil.example.com/api"));
    try testing.expect(!auth.sameOrigin("https://a.com", "http://a.com"));
    try testing.expect(!auth.sameOrigin("http://localhost:3333", "http://localhost:3334"));
}

test "oauth2 form encoding and token response parsing" {
    const a = testing.allocator;
    const form = try oauth2.buildForm(a, .{
        .token_url = "x",
        .client_id = "id",
        .client_secret = "s&cr=t",
        .scope = "rtb-trader-service-uat/read",
    });
    defer a.free(form);
    try testing.expectEqualStrings(
        "grant_type=client_credentials&client_id=id&client_secret=s%26cr%3Dt&scope=rtb-trader-service-uat%2Fread",
        form,
    );

    const basic = try oauth2.buildForm(a, .{ .token_url = "x", .client_id = "id", .client_secret = "s", .client_auth = .basic });
    defer a.free(basic);
    try testing.expectEqualStrings("grant_type=client_credentials", basic);

    var t = try oauth2.parseTokenResponse(a, "{\"access_token\":\"abc\",\"expires_in\":3600,\"token_type\":\"Bearer\"}", 1000);
    defer t.deinit(a);
    try testing.expectEqualStrings("abc", t.access_token);
    try testing.expectEqual(@as(i64, 4600), t.expires_at);
    try testing.expectError(error.InvalidTokenResponse, oauth2.parseTokenResponse(a, "{\"error\":\"invalid_client\"}", 0));

    try testing.expect(token_cache.isFresh(t, 4000, 120));
    try testing.expect(!token_cache.isFresh(t, 4500, 120));
}

test "config round-trip keeps headers and auth on save" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try rt.dirRealpathAlloc(tmp.dir, a, ".");
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "config.json" });
    defer a.free(path);

    try tmp.dir.writeFile(rt.io(), .{ .sub_path = "config.json", .data =
        \\{
        \\  "current_profile": "dsp",
        \\  "profiles": {
        \\    "dsp": {
        \\      "base_url": "https://uat.trader.adgear.com",
        \\      "headers": {"type": "buyer", "account_id": 187},
        \\      "auth": {"type": "bearer", "token": "env:DSP_TOKEN"}
        \\    }
        \\  }
        \\}
    });

    var cfg = try app_config.loadConfigFile(a, path);
    defer cfg.deinit(a);
    try app_config.saveConfigFile(a, path, cfg);

    var again = try app_config.loadConfigFile(a, path);
    defer again.deinit(a);
    const entry = app_config.findProfileByName(again.profiles, "dsp").?;
    try testing.expect(std.mem.indexOf(u8, entry.profile.headers_json.?, "\"account_id\":187") != null);
    try testing.expect(std.mem.indexOf(u8, entry.profile.auth_json.?, "env:DSP_TOKEN") != null);

    try again.applyProfileOverride(a, "dsp");
    try testing.expectEqualStrings("https://uat.trader.adgear.com", again.base_url.?);
    try testing.expectError(error.ProfileNotFound, again.applyProfileOverride(a, "nope"));
}

test "describe and shell modes never resolve secrets" {
    const a = testing.allocator;
    var cfg: app_config.Config = .{
        .base_url = try a.dupe(u8, "https://api.example.com"),
        .headers_json = try a.dupe(u8, "{\"type\":\"admin\",\"x-account\":\"env:ACCT\"}"),
        .auth_json = try a.dupe(u8, "{\"type\":\"bearer\",\"token\":\"cmd:exit 1\"}"),
    };
    defer cfg.deinit(a);

    var described = try auth.buildRequestHeaders(a, cfg, "https://api.example.com/x", &.{"X-Extra: 1"}, .{ .mode = .describe });
    defer described.deinit(a);
    try testing.expectEqualStrings("admin", described.get("type").?);
    try testing.expectEqualStrings("<from env:ACCT>", described.get("x-account").?);
    try testing.expectEqualStrings("Bearer <cmd:exit 1>", described.get("Authorization").?);
    try testing.expectEqualStrings("1", described.get("x-extra").?);

    var shell = try auth.buildRequestHeaders(a, cfg, "https://api.example.com/x", &.{}, .{ .mode = .shell });
    defer shell.deinit(a);
    try testing.expectEqualStrings("${ACCT}", shell.get("x-account").?);
    try testing.expectEqualStrings("Bearer $(exit 1)", shell.get("Authorization").?);

    // Different origin: profile headers and auth are dropped, CLI headers stay.
    var foreign = try auth.buildRequestHeaders(a, cfg, "https://other.example.com/x", &.{"X-Extra: 1"}, .{ .mode = .live });
    defer foreign.deinit(a);
    try testing.expectEqual(@as(usize, 1), foreign.items.items.len);
    try testing.expect(foreign.get("Authorization") == null);
}

const MockState = struct {
    server: std.Io.net.Server,
    token_requests: std.atomic.Value(u32) = .init(0),
    api_requests: std.atomic.Value(u32) = .init(0),
    last_form: [512]u8 = undefined,
    last_form_len: usize = 0,
    saw_type_header: bool = false,
    stop: std.atomic.Value(bool) = .init(false),
};

fn serveOne(state: *MockState) !void {
    const io = rt.io();
    const stream = try state.server.accept(io);
    defer stream.close(io);

    var recv_buf: [8192]u8 = undefined;
    var send_buf: [8192]u8 = undefined;
    var reader = stream.reader(io, &recv_buf);
    var writer = stream.writer(io, &send_buf);
    var server = std.http.Server.init(&reader.interface, &writer.interface);

    var req = try server.receiveHead();
    const target = req.head.target;

    var authz: ?[]const u8 = null;
    var it = req.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) authz = h.value;
        if (std.ascii.eqlIgnoreCase(h.name, "type") and std.mem.eql(u8, h.value, "buyer")) state.saw_type_header = true;
    }
    // Header slices are invalidated once the body reader starts; copy what we need.
    var authz_buf: [256]u8 = undefined;
    const authz_copy: ?[]const u8 = if (authz) |v| blk: {
        @memcpy(authz_buf[0..v.len], v);
        break :blk authz_buf[0..v.len];
    } else null;

    if (std.mem.eql(u8, target, "/oauth2/token")) {
        const n = state.token_requests.fetchAdd(1, .monotonic) + 1;
        var body_buf: [1024]u8 = undefined;
        const len: usize = @intCast(req.head.content_length orelse 0);
        const body_reader = req.readerExpectNone(&body_buf);
        try body_reader.readSliceAll(state.last_form[0..len]);
        state.last_form_len = len;

        var resp_buf: [128]u8 = undefined;
        const resp = try std.fmt.bufPrint(&resp_buf, "{{\"access_token\":\"tok-{d}\",\"expires_in\":3600}}", .{n});
        try req.respond(resp, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
        return;
    }

    _ = state.api_requests.fetchAdd(1, .monotonic);
    // Only the second token is accepted, which exercises refresh-after-401.
    const ok = authz_copy != null and std.mem.eql(u8, authz_copy.?, "Bearer tok-2");
    try req.respond(if (ok) "{\"ok\":true}" else "{\"error\":{\"code\":\"token_expired\"}}", .{
        .status = if (ok) .ok else .unauthorized,
        .keep_alive = false,
    });
}

fn serveLoop(state: *MockState) void {
    while (!state.stop.load(.monotonic)) {
        serveOne(state) catch {};
    }
}

test "oauth2 client_credentials: fetch, cache, force refresh, headers on the wire" {
    const a = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try rt.dirRealpathAlloc(tmp.dir, a, ".");
    defer a.free(cache_dir);
    token_cache.dir_override = cache_dir;
    defer token_cache.dir_override = null;

    const io = rt.io();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var state: MockState = .{ .server = try address.listen(io, .{ .reuse_address = true }) };
    defer state.server.deinit(io);
    const port = state.server.socket.address.getPort();
    const thread = try std.Thread.spawn(.{}, serveLoop, .{&state});

    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{port});
    defer a.free(base);
    const auth_json = try std.fmt.allocPrint(a,
        \\{{"type":"oauth2_client_credentials","token_url":"{s}/oauth2/token","client_id":"cid","client_secret":"cmd:printf sec","scope":"svc/read"}}
    , .{base});
    defer a.free(auth_json);

    var cfg: app_config.Config = .{
        .base_url = try a.dupe(u8, base),
        .headers_json = try a.dupe(u8, "{\"type\":\"buyer\"}"),
        .auth_json = try a.dupe(u8, auth_json),
    };
    defer cfg.deinit(a);
    const url = try std.fmt.allocPrint(a, "{s}/api/graphql", .{base});
    defer a.free(url);

    // 1st call fetches tok-1 (rejected), 2nd uses the cache, forced refresh gets tok-2 (accepted).
    const first = try sendOnce(a, cfg, url, false);
    try testing.expectEqual(@as(u16, 401), first);
    try testing.expectEqual(@as(u32, 1), state.token_requests.load(.monotonic));
    try testing.expectEqualStrings(
        "grant_type=client_credentials&client_id=cid&client_secret=sec&scope=svc%2Fread",
        state.last_form[0..state.last_form_len],
    );

    const cached = try sendOnce(a, cfg, url, false);
    try testing.expectEqual(@as(u16, 401), cached);
    try testing.expectEqual(@as(u32, 1), state.token_requests.load(.monotonic));

    try testing.expect(auth.isRefreshable(a, cfg));
    const refreshed = try sendOnce(a, cfg, url, true);
    try testing.expectEqual(@as(u16, 200), refreshed);
    try testing.expectEqual(@as(u32, 2), state.token_requests.load(.monotonic));
    try testing.expect(state.saw_type_header);

    // Cached file is private to the user.
    var spec = try auth.parseSpec(a, auth_json);
    defer spec.deinit();
    var client = try auth.resolveClient(a, spec.value);
    defer client.deinit(a);
    const path = try auth.cachePath(a, client);
    defer a.free(path);
    const st = try rt.cwd().statFile(io, path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), @backingInt(st.permissions) & 0o777);

    state.stop.store(true, .monotonic);
    // Unblock accept() with a throwaway connection.
    if (state.server.socket.address.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
    thread.join();
}

fn sendOnce(a: std.mem.Allocator, cfg: app_config.Config, url: []const u8, force: bool) !u16 {
    var set = try auth.buildRequestHeaders(a, cfg, url, &.{}, .{ .force_refresh = force });
    defer set.deinit(a);
    const extra = try set.toHttpHeaders(a);
    defer a.free(extra);
    const res = try http.requestWithHeaders(a, .GET, url, null, null, extra);
    a.free(res.body);
    return res.status;
}
