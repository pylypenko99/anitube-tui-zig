//! UFDUB (video.ufdub.com): одне вбудовування — цілий сезон. Список серій лежить
//! у масиві `var a = […]` на сторінці плеєра; кожна адреса грає в mpv напряму.

const std = @import("std");
const diag = @import("../diag.zig");
const hosts = @import("../hosts.zig");
const http = @import("../http.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

/// Серії сезону зі сторінки `VP.php`: `[["Назва", "адреса"], …]`.
pub fn episodes(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error![]const types.Episode {
    var response = try client.get(d, embed, &.{});
    defer response.deinit(client.gpa);
    if (response.status < 200 or response.status >= 300) {
        return hosts.unexpectedStatus(d, response.status);
    }
    return (try parseHtml(alloc, response.body)) orelse d.set("змінилася сторінка плеєра", .{});
}

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    // Адреси VIDEOS.php віддають відео самі (302 на Dropbox) — їх не чіпаємо.
    if (util.contains(embed, "VIDEOS.php")) {
        return .{ .url = try alloc.dupe(u8, embed) };
    }
    const list = try episodes(d, client, embed, alloc);
    if (list.len == 0) return d.set("у цьому плеєрі немає серій", .{});
    return .{ .url = list[0].url };
}

/// `var a = [['Назва','mp4','адреса'], …]`; тип `mp4` лишається, решта (трейлери тощо) — ні.
pub fn parseHtml(alloc: Allocator, html: []const u8) Allocator.Error!?[]const types.Episode {
    const p = util.splitOnce(html, "var a") orelse return null;
    var rest = util.trimStart(p.tail);
    if (!util.startsWith(rest, "=")) return null;
    rest = util.trimStart(rest[1..]);
    if (!util.startsWith(rest, "[")) return null;
    rest = rest[1..]; // зовнішня дужка масиву
    var items: std.ArrayList(types.Episode) = .empty;
    while (util.startsWith(util.trimStart(rest), "[")) {
        const item = arrayItem(util.trimStart(rest)) orelse break;
        if (util.eql(item.kind, "mp4")) {
            try items.append(alloc, .{
                .title = try alloc.dupe(u8, item.title),
                .url = try alloc.dupe(u8, item.url),
            });
        }
        rest = item.tail;
        if (util.startsWith(util.trimStart(rest), ",")) {
            rest = util.trimStart(util.trimStart(rest)[1..]);
        }
    }
    return @as(?[]const types.Episode, try items.toOwnedSlice(alloc));
}

const Item = struct { title: []const u8, kind: []const u8, url: []const u8, tail: []const u8 };

/// `['a','b','c']` (четвертий елемент, аудіодоріжка, ігнорується) → значення і хвіст після `]`.
fn arrayItem(src: []const u8) ?Item {
    var rest = src[1..]; // перша '[' знята
    rest = util.trimStart(rest);
    var values: [4][]const u8 = undefined;
    var count: usize = 0;
    while (count < 4) : (count += 1) {
        if (rest.len == 0) return null;
        const quote = rest[0];
        if (quote != '\'' and quote != '"') return null;
        const body = rest[1..];
        const end = util.indexOf(body, &[_]u8{quote}) orelse return null;
        values[count] = body[0..end];
        rest = util.trimStart(body[end + 1 ..]);
        if (util.startsWith(rest, ",")) {
            rest = util.trimStart(rest[1..]);
            continue;
        }
        break;
    }
    if (!util.startsWith(rest, "]")) return null;
    // Три значення обов'язкові; короткий запис не має адреси.
    if (count < 2) return null;
    return .{
        .title = values[0],
        .kind = values[1],
        .url = values[2],
        .tail = rest[1..],
    };
}

const fixtures = @import("fixtures");

test "series page lists episodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try parseHtml(arena.allocator(), fixtures.ufdub);
    try std.testing.expectEqual(@as(usize, 14), list.?.len);
    try std.testing.expectEqualStrings("Серія 1", list.?[0].title);
    try std.testing.expectEqualStrings(
        "https://ufdub.com/video/VIDEOS.php?ID=2281&TAB=Основа&Seriya=Серія 1&POS=1",
        list.?[0].url,
    );
    try std.testing.expectEqualStrings("OVA 2", list.?[13].title);
}

test "short series entry is ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try parseHtml(arena.allocator(), "var a = [['Назва','mp4'],['Інша','mp4','https://x/1']];");
    try std.testing.expectEqual(@as(usize, 0), list.?.len);
}

test "episodes outlive html buffer" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const copy = try a.dupe(u8, fixtures.ufdub);
    const list = (try parseHtml(arena.allocator(), copy)).?;
    @memset(copy, 'x');
    a.free(copy);
    try std.testing.expectEqualStrings("Серія 1", list[0].title);
    try std.testing.expectEqualStrings(
        "https://ufdub.com/video/VIDEOS.php?ID=2281&TAB=Основа&Seriya=Серія 1&POS=1",
        list[0].url,
    );
}
