//! 4SHARED (4shared.com): вбудований плеєр показує повну копію відео `preview.mp4`.

const std = @import("std");
const diag = @import("../diag.zig");
const html = @import("../html.zig");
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

/// `<video><source src="https://dc….4shared.com/img/…/preview.mp4" type="video/mp4"></video>`.
pub fn parseHtml(d: *diag.Diag, alloc: Allocator, page: []const u8) Error!types.Stream {
    var doc = try html.Document.parse(alloc, page);
    if ((try doc.select(alloc, ".error4shared")).len > 0) {
        return d.set("файл видалено з хостингу", .{});
    }
    for (try doc.select(alloc, "video source[src]")) |source| {
        const src = source.attr("src") orelse continue;
        if (util.isHttp(src)) return types.Stream{ .url = src };
    }
    return d.set("змінилася сторінка плеєра", .{});
}

const fixtures = @import("fixtures");

test "embed gives preview mp4" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(arena.allocator());
    defer d.deinit();
    const stream = try parseHtml(&d, arena.allocator(), fixtures.fourshared);
    try std.testing.expect(util.startsWith(stream.url, "https://dc570.4shared.com/img/XS8nbwSMea/"));
    try std.testing.expect(util.endsWith(stream.url, "/preview.mp4"));
    try std.testing.expectEqual(@as(usize, 0), stream.headers.len);
}

test "missing file is reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(arena.allocator());
    defer d.deinit();
    const result: Error!types.Stream = parseHtml(&d, arena.allocator(), "<body><div class=\"error4shared\">This file is not available any more</div></body>");
    try std.testing.expectError(error.Failed, result);
    try std.testing.expectEqualStrings("файл видалено з хостингу", d.message());
}
