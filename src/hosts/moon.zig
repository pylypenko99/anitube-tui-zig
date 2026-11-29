//! MOON (moonanime.net): сторінка плеєра містить зашифрований скрипт, а в ньому — закодовані
//! XOR посилання на HLS і субтитри.

const std = @import("std");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const hosts = @import("../hosts.zig");
const jsonx = @import("../jsonx.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

/// Без `Accept` і `Accept-Language` Cloudflare перед сайтом і CDN відповідає 400/403.
const ACCEPT = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8";
const LANGUAGE = "uk";

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const headers = [_]http.Header{
        .{ .name = "Accept", .value = ACCEPT },
        .{ .name = "Accept-Language", .value = LANGUAGE },
    };
    var response = try client.get(d, embed, &headers);
    defer response.deinit(client.gpa);
    switch (response.status) {
        200 => {},
        404 => return d.set("відео видалено з хостингу", .{}),
        else => return hosts.unexpectedStatus(d, response.status),
    }
    var stream = try parse(d, alloc, response.body);
    // mpv без `User-Agent` і мови сайт віддає відео не всім.
    const extra = try alloc.alloc(http.Header, 2);
    extra[0] = .{ .name = "User-Agent", .value = types.USER_AGENT };
    extra[1] = .{ .name = "Accept-Language", .value = LANGUAGE };
    stream.headers = extra;
    return stream;
}

pub fn parse(d: *diag.Diag, alloc: Allocator, html: []const u8) Error!types.Stream {
    const script = (try loader(alloc, html)) orelse return d.set("змінилася сторінка плеєра", .{});
    const function = keyFunction(script) orelse return d.set("змінилася сторінка плеєра", .{});
    const video = (try jsVar(alloc, script, "rawVideo", function.name, function.key)) orelse return d.set("змінилася сторінка плеєра", .{});
    const url = hosts.bestQuality(try hosts.playerjsList(alloc, video)) orelse return d.set("відео недоступне", .{});
    var stream = types.Stream{ .url = url };
    if (try jsVar(alloc, script, "rawSubtitle", function.name, function.key)) |subtitles| {
        var urls: std.ArrayList([]const u8) = .empty;
        for (try hosts.playerjsList(alloc, subtitles)) |item| try urls.append(alloc, item.url);
        stream.subtitles = try urls.toOwnedSlice(alloc);
    }
    return stream;
}

/// Скрипт із завантажувача `atob("<base64>"); var _b = Uint8Array.from(…)`:
/// байт 0 — початковий стан, 1..33 — ключ, далі `x[i] = b[i] ⊕ k[i mod 32] ⊕ стан`,
/// де новий стан = `b[i] + k[i mod 32]`.
fn loader(alloc: Allocator, html: []const u8) Allocator.Error!?[]u8 {
    var rest = html;
    while (util.indexOf(rest, "atob(\"")) |pos| {
        const tail = rest[pos + "atob(\"".len ..];
        const end = util.indexOf(tail, "\"") orelse return null;
        const payload = tail[0..end];
        rest = tail[end..];
        // Скрипт плеєра стоїть одразу після завантажувача: дивимось перші 80 символів.
        if (!util.contains(rest[0..utf8Limit(rest, 80)], "Uint8Array.from")) continue;
        // Далі будь-яка невдача ріже весь пошук (як `?` у Rust-оригіналі).
        const bytes = (try decodeStandard(alloc, payload)) orelse return null;
        if (bytes.len < 1 + 32) {
            alloc.free(bytes);
            return null;
        }
        const seed = bytes[0];
        const key = bytes[1..33];
        const data = bytes[33..];
        const script = try alloc.alloc(u8, data.len);
        var state = seed;
        for (data, 0..) |byte, i| {
            const k = key[i % 32];
            script[i] = byte ^ k ^ state;
            state = byte +% k;
        }
        alloc.free(bytes);
        if (!std.unicode.utf8ValidateSlice(script)) {
            alloc.free(script);
            return null;
        }
        return script;
    }
    return null;
}

/// Довжина в байтах перших `count` символів UTF-8.
fn utf8Limit(s: []const u8, count: usize) usize {
    var i: usize = 0;
    var chars: usize = 0;
    while (i < s.len and chars < count) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        chars += 1;
    }
    return @min(i, s.len);
}

/// base64 зі стандартним алфавітом; невдача — `null`.
fn decodeStandard(alloc: Allocator, text: []const u8) Allocator.Error!?[]u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(text) catch return null;
    const buf = try alloc.alloc(u8, size);
    decoder.decode(buf, text) catch {
        alloc.free(buf);
        return null;
    };
    return buf;
}

const Function = struct { name: []const u8, key: []const u8 };

/// `function _0xd(e){var k="<ключ>";…}` → назва функції та ключ.
fn keyFunction(script: []const u8) ?Function {
    var search = script;
    while (util.indexOf(search, "function")) |pos| {
        search = search[pos + "function".len ..];
        const head = util.trimStart(search);
        var name_len = head.len;
        for (head, 0..) |c, i| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) {
                name_len = i;
                break;
            }
        }
        const name = head[0..name_len];
        if (bodyOf(head[name_len..])) |body| {
            if (name.len != 0) {
                const quoted = util.splitOnce(body, "\"") orelse return null;
                return .{ .name = name, .key = quoted.head };
            }
        }
    }
    return null;
}

/// Тіло функції відразу після назви: `(…){var k="…` — те, що стоїть після першої лапки.
fn bodyOf(rest: []const u8) ?[]const u8 {
    var s = util.trimStart(rest);
    if (!util.startsWith(s, "(")) return null;
    const params = util.splitOnce(s[1..], ")") orelse return null;
    s = after(params.tail, "{") orelse return null;
    s = after(s, "var ") orelse return null;
    s = after(s, "k") orelse return null;
    s = after(s, "=") orelse return null;
    return after(s, "\"");
}

/// `s` без пробілів на початку, що починається з `prefix`.
fn after(s: []const u8, prefix: []const u8) ?[]const u8 {
    const trimmed = util.trimStart(s);
    if (!util.startsWith(trimmed, prefix)) return null;
    return trimmed[prefix.len..];
}

/// `var <name> = <function>("<base64>")` (XOR із ключем) або `var <name> = "<рядок>"`.
fn jsVar(alloc: Allocator, script: []const u8, name: []const u8, function: []const u8, key: []const u8) Allocator.Error!?[]u8 {
    const declaration = try util.concat(alloc, &.{ "var ", name });
    var search = script;
    while (util.indexOf(search, declaration)) |pos| {
        search = search[pos + declaration.len ..];
        const eq = util.trimStart(search);
        if (!util.startsWith(eq, "=")) continue;
        const value = util.trimStart(eq[1..]);
        if (util.startsWith(value, function)) {
            const call = util.trimStart(value[function.len..]);
            if (!util.startsWith(call, "(\"")) return null;
            const encoded = util.splitAny(call["(\"".len..], "\"").head;
            return try xorDecode(alloc, encoded, key);
        }
        if (util.startsWith(value, "\"")) {
            const end = stringEnd(value) orelse return null;
            const parsed = jsonx.parse(alloc, value[0..end]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            const text = jsonx.str(parsed.value) orelse {
                parsed.deinit();
                return null;
            };
            const out = try util.dupe(alloc, text);
            parsed.deinit();
            return out;
        }
    }
    return null;
}

/// Кінець JS-рядка в лапках разом із закривальною лапкою (з урахуванням `\"`).
fn stringEnd(literal: []const u8) ?usize {
    var escaped = false;
    var i: usize = 1; // перший символ — відкривальна лапка
    while (i < literal.len) : (i += 1) {
        const c = literal[i];
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (c == '"') {
            return i + 1;
        }
    }
    return null;
}

/// base64 → XOR з ключем по колу → UTF-8 (як `decodeURIComponent(escape(r))` у плеєрі).
fn xorDecode(alloc: Allocator, encoded: []const u8, key: []const u8) Allocator.Error!?[]u8 {
    if (key.len == 0) return null;
    const bytes = (try decodeStandard(alloc, encoded)) orelse return null;
    for (bytes, 0..) |*byte, i| byte.* ^= key[i % key.len];
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    // Невалідні байти стають окремими символами U+0000..U+00FF, як у плеєрі.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (bytes) |byte| {
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(byte, &buf) catch unreachable;
        try out.appendSlice(alloc, buf[0..len]);
    }
    alloc.free(bytes);
    return try out.toOwnedSlice(alloc);
}

const fixtures = @import("fixtures");

test "embed gives hls url" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = diag.Diag.init(std.testing.allocator);
    defer d.deinit();
    const stream = try parse(&d, arena.allocator(), fixtures.moon);
    try std.testing.expectEqualStrings(
        "https://s.moonanime.net/content/stream/anime/36/oy5xmvaxl4ehp2/hls/video:rh_sub_psyren_s01e01_s1_e1_x_55520/hls:manifest.m3u8?expires=1794255987&b=0af37b1e6e&sig=d08f38c4ef2cc8a2",
        stream.url,
    );
    try std.testing.expectEqual(@as(usize, 0), stream.subtitles.len);
}

test "variables are decoded or read as strings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const script =
        \\function _0xd(e){var k="ab";return e}
        \\            var rawVideo = _0xd("OlNRWlESPAo=");
        \\            var rawSubtitle = "[Укр]https://x.test/a.vtt";
        \\            var empty = ""
    ;
    const function = keyFunction(script).?;
    try std.testing.expectEqualStrings("_0xd", function.name);
    try std.testing.expectEqualStrings("ab", function.key);
    try std.testing.expectEqualStrings(
        "[1080p]h",
        (try jsVar(a, script, "rawVideo", function.name, function.key)).?,
    );
    try std.testing.expectEqualStrings(
        "[Укр]https://x.test/a.vtt",
        (try jsVar(a, script, "rawSubtitle", function.name, function.key)).?,
    );
    try std.testing.expectEqualStrings(
        "",
        (try jsVar(a, script, "empty", function.name, function.key)).?,
    );
    try std.testing.expect((try jsVar(a, script, "missing", function.name, function.key)) == null);
}
