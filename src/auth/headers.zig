const std = @import("std");

pub const Header = struct {
    name: []u8,
    value: []u8,
    sensitive: bool,
    /// Value is a shell expression (`${VAR}`, `$(cmd)`), already escaped for double quotes.
    expr: bool = false,
};

/// Ordered header list with case-insensitive replace semantics (later set wins).
pub const HeaderSet = struct {
    items: std.ArrayList(Header) = .empty,

    pub fn deinit(self: *HeaderSet, allocator: std.mem.Allocator) void {
        for (self.items.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        self.items.deinit(allocator);
        self.* = .{};
    }

    pub fn set(self: *HeaderSet, allocator: std.mem.Allocator, name: []const u8, value: []const u8, sensitive: bool) !void {
        return self.setFull(allocator, name, value, sensitive, false);
    }

    pub fn setFull(self: *HeaderSet, allocator: std.mem.Allocator, name: []const u8, value: []const u8, sensitive: bool, expr: bool) !void {
        if (name.len == 0 or std.mem.indexOfAny(u8, name, ":\r\n") != null) return error.InvalidHeaderName;
        if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidHeaderValue;

        const value_copy = try allocator.dupe(u8, value);
        errdefer allocator.free(value_copy);
        const is_sensitive = sensitive or looksSensitive(name);

        for (self.items.items) |*h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) {
                allocator.free(h.value);
                h.value = value_copy;
                h.sensitive = is_sensitive;
                h.expr = expr;
                return;
            }
        }
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        try self.items.append(allocator, .{ .name = name_copy, .value = value_copy, .sensitive = is_sensitive, .expr = expr });
    }

    pub fn get(self: HeaderSet, name: []const u8) ?[]const u8 {
        for (self.items.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    /// View usable as `extra_headers` for std.http.Client. Caller frees the slice only.
    pub fn toHttpHeaders(self: HeaderSet, allocator: std.mem.Allocator) ![]std.http.Header {
        const out = try allocator.alloc(std.http.Header, self.items.items.len);
        for (self.items.items, 0..) |h, i| out[i] = .{ .name = h.name, .value = h.value };
        return out;
    }
};

/// Parses `Name: value` (as passed to --header / curl -H).
pub fn parseHeaderLine(line: []const u8) !struct { name: []const u8, value: []const u8 } {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
    const name = std.mem.trim(u8, line[0..colon], " \t");
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (name.len == 0) return error.InvalidHeader;
    return .{ .name = name, .value = value };
}

pub fn looksSensitive(name: []const u8) bool {
    const needles = [_][]const u8{ "authorization", "cookie", "token", "secret", "api-key", "apikey", "password" };
    var buf: [128]u8 = undefined;
    if (name.len > buf.len) return true;
    const lower = std.ascii.lowerString(&buf, name);
    for (needles) |n| {
        if (std.mem.indexOf(u8, lower, n) != null) return true;
    }
    return false;
}

/// Masked rendering for --explain / --dry-run output, e.g. `Bearer ***`.
pub fn maskedValue(buf: []u8, value: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, value, ' ')) |sp| {
        const scheme = value[0..sp];
        if (scheme.len + 4 <= buf.len) {
            @memcpy(buf[0..scheme.len], scheme);
            @memcpy(buf[scheme.len .. scheme.len + 4], " ***");
            return buf[0 .. scheme.len + 4];
        }
    }
    return "***";
}

pub fn printForHumans(set: HeaderSet) void {
    for (set.items.items) |h| {
        var buf: [64]u8 = undefined;
        const shown = if (h.sensitive) maskedValue(&buf, h.value) else h.value;
        std.debug.print("  {s}: {s}\n", .{ h.name, shown });
    }
}

/// Escapes text for use inside a double-quoted shell string.
pub fn appendDoubleQuoteEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"', '\\', '$', '`' => {
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
            else => try out.append(allocator, c),
        }
    }
}
