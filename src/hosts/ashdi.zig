//! ASHDI (ashdi.vip): сторінка плеєра містить пряме HLS-посилання.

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
    const html = try hosts.page(d, client, alloc, embed, parse.BASE ++ "/");
    return (try parseHtml(alloc, html)) orelse d.set("плеєр не віддав посилання на відео", .{});
}

/// `new Playerjs({file: '…/index.m3u8'})`.
pub fn parseHtml(alloc: Allocator, html: []const u8) Allocator.Error!?types.Stream {
    _ = alloc;
    const config = if (util.indexOf(html, "new Playerjs(")) |i| html[i..] else html;
    const file = parse.jsString(config, "file") orelse return null;
    const trimmed = util.trim(file);
    if (!util.isHttp(trimmed)) return null;
    return types.Stream{ .url = trimmed };
}

const fixtures = @import("fixtures");

test "embed gives hls url" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stream = try parseHtml(arena.allocator(), fixtures.ashdi);
    try std.testing.expectEqualStrings(
        "https://ashdi.vip/video09/1/new/bagryana_maska/s01/s01ep01_294356/hls/DK6Xi3WMjuRZmhH+Bow=/index.m3u8",
        stream.?.url,
    );
}
