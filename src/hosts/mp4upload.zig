//! MP4 (mp4upload.com): сторінка плеєра містить пряме посилання на MP4, яке віддається лише
//! з `Referer` самого mp4upload.

const std = @import("std");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const parse = @import("../parse.zig");
const types = @import("../types.zig");
const hosts = @import("../hosts.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const page = try hosts.page(d, client, alloc, embed, parse.BASE ++ "/");
    return parseHtml(d, alloc, page);
}

/// `player.src({type: "video/mp4", src: "https://a4.mp4upload.com:183/d/…/video.mp4"})`.
pub fn parseHtml(d: *diag.Diag, alloc: Allocator, page: []const u8) Error!types.Stream {
    if (util.eql(util.trim(page), "File was deleted")) {
        return d.set("файл видалено з хостингу", .{});
    }
    var url: ?[]const u8 = null;
    if (util.indexOf(page, "player.src(")) |i| {
        const src = parse.jsString(page[i + "player.src(".len ..], "src");
        if (src) |s| {
            if (util.isHttp(s)) url = s;
        }
    }
    const found = url orelse return d.set("змінилася сторінка плеєра", .{});
    return .{
        .url = found,
        .headers = try alloc.dupe(http.Header, &.{.{ .name = "Referer", .value = "https://www.mp4upload.com/" }}),
    };
}

const fixtures = @import("fixtures");

test "embed gives mp4 with referer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(arena.allocator());
    defer d.deinit();
    const stream = try parseHtml(&d, arena.allocator(), fixtures.mp4upload);
    try std.testing.expectEqualStrings(
        "https://a4.mp4upload.com:183/d/xkx3cqnlz3b4quuog2sb4p2xcjbcillnxzq7ayx73yezs2xpa2ayayoaae2b64mqbu6f2u22/video.mp4",
        stream.url,
    );
    try std.testing.expectEqual(@as(usize, 1), stream.headers.len);
    try std.testing.expectEqualStrings("Referer", stream.headers[0].name);
    try std.testing.expectEqualStrings("https://www.mp4upload.com/", stream.headers[0].value);
}

test "deleted file is reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(arena.allocator());
    defer d.deinit();
    const result: Error!types.Stream = parseHtml(&d, arena.allocator(), "File was deleted");
    try std.testing.expectError(error.Failed, result);
    try std.testing.expectEqualStrings("файл видалено з хостингу", d.message());
}
