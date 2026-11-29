//! Unimay (api.unimay.media): адреса серії однозначно задає HLS-плейлист `/v1/hls/<uuid>.m3u8`.

const std = @import("std");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

/// UUID серії з адреси `https://api.unimay.media/api/player/anitube/<uuid>`.
pub fn uuid(embed: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, embed, "/");
    const id = if (util.rsplitOnce(trimmed, "/")) |p| p.tail else trimmed;
    if (id.len == 0 or util.contains(id, "/")) return null;
    return id;
}

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const id = uuid(embed) orelse return d.set("незрозуміла адреса серії", .{});
    // Сторінка потрібна лише щоб дізнатися, чи існує серія: HLS-адреса будується сама.
    var response = try client.get(d, embed, &.{});
    defer response.deinit(client.gpa);
    if (response.status < 200 or response.status >= 300) {
        return @import("../hosts.zig").unexpectedStatus(d, response.status);
    }
    if (util.contains(response.body, "Файл не знайдено")) {
        return d.set("файл не знайдено", .{});
    }
    return .{ .url = try util.fmt(alloc, "https://api.unimay.media/v1/hls/{s}.m3u8", .{id}) };
}

pub fn parseHtml(html: []const u8) Error!void {
    if (util.contains(html, "Файл не знайдено")) return d_test_error();
}

fn d_test_error() Error {
    var d = diag.Diag.init(std.heap.page_allocator);
    defer d.deinit();
    return d.set("файл не знайдено", .{});
}

const fixtures = @import("fixtures");

test "embed url gives hls master" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // UUID у фікстурі; у resolve він приходить з адреси.
    try std.testing.expectError(error.Failed, parseHtml(fixtures.unimay_missing));
    const stream: types.Stream = .{ .url = try util.fmt(a, "https://api.unimay.media/v1/hls/{s}.m3u8", .{uuid("https://api.unimay.media/api/player/anitube/c0fba9d2-a810-478e-bac8-d744b85f1585").?}) };
    try std.testing.expectEqualStrings(
        "https://api.unimay.media/v1/hls/c0fba9d2-a810-478e-bac8-d744b85f1585.m3u8",
        stream.url,
    );
    try std.testing.expectEqual(@as(usize, 0), stream.headers.len);
}
