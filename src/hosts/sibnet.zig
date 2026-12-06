//! SIB (video.sibnet.ru): сторінка плеєра містить посилання `/v/<хеш>/<номер>.mp4`, яке
//! віддається лише з `Referer` цієї сторінки. В Україні сайт заблоковано.

const std = @import("std");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const parse = @import("../parse.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const headers = [_]http.Header{.{ .name = "referer", .value = parse.BASE ++ "/" }};
    var response = client.get(d, embed, &headers) catch |err| switch (err) {
        error.Failed => {
            const message = d.message();
            const blocked = util.contains(message, "немає з'єднання") or
                util.contains(message, "тайм-аут") or
                util.contains(message, "немає з'єднання з сайтом");
            if (blocked) return d.set("сайт недоступний (з України sibnet заблоковано)", .{});
            return error.Failed;
        },
        else => return error.Failed,
    };
    defer response.deinit(client.gpa);
    // Сторінка у windows-1251, але потрібне посилання — ASCII.
    const path = parseHtml(response.body) orelse
        return d.set("відео видалено або змінилася сторінка плеєра", .{});
    return .{
        .url = try util.fmt(alloc, "https://video.sibnet.ru{s}", .{path}),
        .headers = try alloc.dupe(http.Header, &.{.{ .name = "Referer", .value = try alloc.dupe(u8, embed) }}),
    };
}

/// `player.src([{src: "/v/<хеш>/<номер>.mp4", type: "video/mp4"}])`.
pub fn parseHtml(html: []const u8) ?[]const u8 {
    const config = if (util.indexOf(html, "player.src(")) |i| html[i..] else return null;
    const src = parse.jsString(config, "src") orelse return null;
    if (util.startsWith(src, "/v/") and util.endsWith(src, ".mp4")) return src;
    return null;
}

const fixtures = @import("fixtures");

test "embed gives mp4 path" {
    // Фікстура unimay не має сенсу для sibnet; у Rust сибнетських фікстур немає,
    // тож перевіряємо розбір на рядку з плеєра.
    const html = "player.src([{src: \"/v/abc123/1234.mp4\", type: \"video/mp4\"}])";
    try std.testing.expectEqualStrings("/v/abc123/1234.mp4", parseHtml(html).?);
    try std.testing.expect(parseHtml("player.src([{src: \"/v/abc\", type: \"video/mp4\"}])") == null);
}
