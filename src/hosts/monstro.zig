//! МОНСТР (monstro.online): сам плеєр більше не працює, але частина відео ще лежить на
//! хостингу secvideo1.online під тим самим номером.

const std = @import("std");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const types = @import("../types.zig");
const hosts = @import("../hosts.zig");
const parse = @import("../parse.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

/// Номер відео з `https://monstro.online/embed/<номер>/`.
pub fn videoId(embed: []const u8) ?[]const u8 {
    const p = util.splitOnce(embed, "/embed/") orelse return null;
    const id = util.splitAny(p.tail, "/?#").head;
    if (id.len == 0 or !util.allDigits(id)) return null;
    return id;
}

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const id = videoId(embed) orelse return d.set("незрозуміла адреса відео", .{});
    const url = try util.fmt(alloc, "https://www.secvideo1.online/embed/{s}/", .{id});
    var response = try client.get(d, url, &.{});
    defer response.deinit(client.gpa);
    switch (response.status) {
        404 => return d.set("відео видалено з хостингу", .{}),
        200...299 => {},
        else => return hosts.unexpectedStatus(d, response.status),
    }
    return (try parseHtml(alloc, response.body)) orelse d.set("змінилася сторінка плеєра", .{});
}

/// `new Playerjs({file: "[360p]…,[720p]…,[1080p]…"})` → найвища якість.
pub fn parseHtml(alloc: Allocator, html: []const u8) Allocator.Error!?types.Stream {
    const i = util.indexOf(html, "new Playerjs(") orelse return null;
    const config = html[i..];
    const file = parse.jsString(config, "file") orelse return null;
    const list = try hosts.playerjsList(alloc, file);
    const url = hosts.bestQuality(list) orelse return null;
    return types.Stream{ .url = try alloc.dupe(u8, url) };
}

const fixtures = @import("fixtures");

test "embed id is numeric" {
    try std.testing.expectEqualStrings("696010", videoId("https://monstro.online/embed/696010/").?);
    try std.testing.expect(videoId("https://monstro.online/embed/abc/") == null);
}

test "best quality is chosen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stream = try parseHtml(arena.allocator(), fixtures.secvideo);
    try std.testing.expectEqualStrings(
        "https://www.secvideo1.online/get_file/11/ae8a4366103d3587d93c9d2d746c321e4c7324111d/696000/696756/696756.mp4/",
        stream.?.url,
    );
}

test "stream url outlives html buffer" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const copy = try a.dupe(u8, fixtures.secvideo);
    const stream = (try parseHtml(arena.allocator(), copy)).?;
    @memset(copy, 'x');
    a.free(copy);
    try std.testing.expectEqualStrings(
        "https://www.secvideo1.online/get_file/11/ae8a4366103d3587d93c9d2d746c321e4c7324111d/696000/696756/696756.mp4/",
        stream.url,
    );
}
