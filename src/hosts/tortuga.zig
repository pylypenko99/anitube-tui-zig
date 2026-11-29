//! TRG (tortuga.tw): параметри плеєра `new TortugaCore({file: "…"})` закодовано простим XOR,
//! ключ якого лежить у першому байті значення.

const std = @import("std");
const diag = @import("../diag.zig");
const hosts = @import("../hosts.zig");
const http = @import("../http.zig");
const parseMod = @import("../parse.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;
const mem = std.mem;

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const html = try hosts.page(d, client, alloc, embed, parseMod.BASE ++ "/");
    return parse(d, alloc, html);
}

pub fn parse(d: *diag.Diag, alloc: Allocator, html: []const u8) Error!types.Stream {
    const CORE = "new TortugaCore(";
    if (util.contains(html, "File not found")) {
        return d.set("відео видалено з хостингу", .{});
    }
    const start = util.indexOf(html, CORE) orelse return d.set("змінилася сторінка плеєра", .{});
    const options = try stringFields(alloc, html[start + CORE.len ..]);
    const file = blk: {
        const decoded = (try field(alloc, options, "file")) orelse break :blk null;
        if (util.startsWith(decoded, "https://") or util.startsWith(decoded, "http://")) {
            break :blk decoded;
        }
        break :blk null;
    };
    const url = file orelse return d.set("не вдалося розшифрувати посилання на відео", .{});
    var stream = types.Stream{ .url = url };
    if (try field(alloc, options, "subtitle")) |subtitles| {
        var urls: std.ArrayList([]const u8) = .empty;
        for (try hosts.playerjsList(alloc, subtitles)) |item| try urls.append(alloc, item.url);
        stream.subtitles = try urls.toOwnedSlice(alloc);
    }
    return stream;
}

const Pair = struct { key: []const u8, value: []const u8 };

/// Перше рядкове поле з такою назвою, розшифроване; немає або не розшифрувалось — `null`.
fn field(alloc: Allocator, options: []const Pair, name: []const u8) Allocator.Error!?[]u8 {
    for (options) |option| {
        if (!util.eql(option.key, name)) continue;
        return decode(alloc, option.value);
    }
    return null;
}

/// Рядкові поля об'єкта `{key:"value", other:'value', n:1}` по порядку.
fn stringFields(alloc: Allocator, src: []const u8) Allocator.Error![]Pair {
    var fields: std.ArrayList(Pair) = .empty;
    const trimmed = util.trimStart(src);
    if (!util.startsWith(trimmed, "{")) return fields.toOwnedSlice(alloc);
    var rest = trimmed[1..];
    while (true) {
        rest = mem.trimStart(u8, rest, " \t\r\n\x0b\x0c,");
        var key_len = rest.len;
        for (rest, 0..) |c, i| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) {
                key_len = i;
                break;
            }
        }
        if (key_len == 0) return fields.toOwnedSlice(alloc);
        const key = rest[0..key_len];
        const colon = mem.trimStart(u8, rest[key_len..], " \t\r\n\x0b\x0c");
        if (!util.startsWith(colon, ":")) return fields.toOwnedSlice(alloc);
        const value = mem.trimStart(u8, colon[1..], " \t\r\n\x0b\x0c");
        if (value.len > 0 and (value[0] == '"' or value[0] == '\'')) {
            const quote = value[0];
            const end = mem.indexOfScalar(u8, value[1..], quote) orelse return fields.toOwnedSlice(alloc);
            try fields.append(alloc, .{ .key = key, .value = value[1 .. 1 + end] });
            rest = value[end + 2 ..];
            continue;
        }
        // Числа, true/false тощо — до коми або кінця об'єкта.
        const end = mem.indexOfAny(u8, value, ",}") orelse return fields.toOwnedSlice(alloc);
        if (value[end] != ',') return fields.toOwnedSlice(alloc);
        rest = value[end..];
    }
}

/// `base64(ключ ‖ дані)`: `текст[i] = дані[i] ⊕ (ключ + 13 + 7·i) mod 256`;
/// доповнення `=` може бути, а може й не бути, тому його знімаємо.
fn decode(alloc: Allocator, value: []const u8) Allocator.Error!?[]u8 {
    var raw = value;
    while (raw.len > 0 and raw[raw.len - 1] == '=') raw = raw[0 .. raw.len - 1];
    const decoder = std.base64.standard_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(raw) catch return null;
    const buf = try alloc.alloc(u8, size);
    decoder.decode(buf, raw) catch {
        alloc.free(buf);
        return null;
    };
    if (buf.len == 0) {
        alloc.free(buf);
        return null;
    }
    const seed = buf[0];
    for (buf[1..], 0..) |*byte, i| {
        byte.* ^= @as(u8, @truncate(@as(usize, seed) + 13 + 7 * i));
    }
    // Перший байт — ключ, до тексту він не належить.
    std.mem.copyForwards(u8, buf[0 .. buf.len - 1], buf[1..]);
    const text = buf[0 .. buf.len - 1];
    if (!std.unicode.utf8ValidateSlice(text)) {
        alloc.free(buf);
        return null;
    }
    return text;
}

const fixtures = @import("fixtures");

test "embed gives hls url" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(std.testing.allocator);
    defer d.deinit();
    const stream = try parse(&d, arena.allocator(), fixtures.tortuga);
    try std.testing.expectEqualStrings(
        "https://calypso.tortuga.tw/t/Rujg6xejg4VogXs4FcNjaEMdWTPJRlSlIYxXnV1zDLeDA1mwoAZUuPX6ibNycowZ0blsNzVVcPDngDxWV4A9jT2T0TGnA9rXz38/CnOIHsGV4jXjzY6zJIE0vZY-bIAIuBa08S3Ck1Dy4s2_Q29swo_QqUysM4fts7Ow7xzjq-A9z__FXz3lyd7PjzSHcZA/index.m3u8",
        stream.url,
    );
    try std.testing.expectEqual(@as(usize, 0), stream.subtitles.len);
}

test "subtitles come with the stream" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(std.testing.allocator);
    defer d.deinit();
    const stream = try parse(&d, arena.allocator(), fixtures.tortuga_subtitles);
    try std.testing.expect(util.endsWith(stream.url, "/index.m3u8"));
    try std.testing.expectEqual(@as(usize, 1), stream.subtitles.len);
    try std.testing.expectEqualStrings(
        "https://tortuga.tw/player/subtitle/103821_ua.vtt",
        stream.subtitles[0],
    );
}

test "removed video is reported" {
    var d = diag.Diag.init(std.testing.allocator);
    defer d.deinit();
    const result = parse(&d, std.testing.allocator, "<center style=\"color:#31c469\">File not found</center>");
    try std.testing.expectError(error.Failed, result);
    try std.testing.expectEqualStrings("відео видалено з хостингу", d.message());
}

test "object fields are read in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fields = try stringFields(
        arena.allocator(),
        "{ id:\"v1\", n: 3, ok:true, skin:'dark', file:\"a,b}\" }) rest",
    );
    try std.testing.expectEqual(@as(usize, 3), fields.len);
    try std.testing.expectEqualStrings("id", fields[0].key);
    try std.testing.expectEqualStrings("v1", fields[0].value);
    try std.testing.expectEqualStrings("skin", fields[1].key);
    try std.testing.expectEqualStrings("dark", fields[1].value);
    try std.testing.expectEqualStrings("file", fields[2].key);
    try std.testing.expectEqualStrings("a,b}", fields[2].value);
}
