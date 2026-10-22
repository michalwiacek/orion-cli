const std = @import("std");
const rt = @import("../rt.zig");

pub const Response = struct {
    status: u16,
    body: []u8,
};

pub fn request(
    allocator: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    body: ?[]const u8,
    content_type: ?[]const u8,
) !Response {
    return requestWithHeaders(allocator, method, url, body, content_type, &.{});
}

pub fn requestWithHeaders(
    allocator: std.mem.Allocator,
    method: std.http.Method,
    url: []const u8,
    body: ?[]const u8,
    content_type: ?[]const u8,
    extra: []const std.http.Header,
) !Response {
    if (body != null and !method.requestHasBody()) return error.MethodDoesNotSupportBody;

    var client: std.http.Client = .{ .allocator = allocator, .io = rt.io() };
    defer client.deinit();

    const uri = try std.Uri.parse(url);

    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    try headers.append(allocator, .{ .name = "accept-encoding", .value = "identity" });
    if (content_type) |ct| try headers.append(allocator, .{ .name = "content-type", .value = ct });
    for (extra) |h| {
        // Caller-supplied headers override the defaults above.
        var replaced = false;
        for (headers.items) |*existing| {
            if (std.ascii.eqlIgnoreCase(existing.name, h.name)) {
                existing.value = h.value;
                replaced = true;
                break;
            }
        }
        if (!replaced) try headers.append(allocator, h);
    }

    var req = try client.request(method, uri, .{
        .extra_headers = headers.items,
    });
    defer req.deinit();

    if (body) |request_body| {
        const mutable_body = try allocator.dupe(u8, request_body);
        defer allocator.free(mutable_body);
        try req.sendBodyComplete(mutable_body);
    } else {
        if (method.requestHasBody()) {
            const empty = try allocator.alloc(u8, 0);
            defer allocator.free(empty);
            try req.sendBodyComplete(empty);
        } else {
            try req.sendBodiless();
        }
    }

    var response = try req.receiveHead(&.{});

    var reader_buf: [1024]u8 = undefined;
    var body_reader = response.reader(&reader_buf);

    const response_body = try body_reader.allocRemaining(allocator, .unlimited);

    return .{
        .status = @backingInt(response.head.status),
        .body = response_body,
    };
}

pub fn get(allocator: std.mem.Allocator, url: []const u8) !Response {
    return request(allocator, .GET, url, null, null);
}
