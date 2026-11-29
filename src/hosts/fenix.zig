//! FENIX (fenixplay.xyz): сторінка плеєра віддає токени, а API — HLS-плейлисти серії,
//! окремий для кожної озвучки.

const std = @import("std");
const diag = @import("../diag.zig");
const hosts = @import("../hosts.zig");
const http = @import("../http.zig");
const jsonx = @import("../jsonx.zig");
const parse = @import("../parse.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Error = diag.Error;

const SITE = "https://fenixplay.xyz";

/// Що зашито в адресу `/vod/<base64url JSON>.<підпис>`: серія, видання й озвучка.
const Claims = struct {
    episode: u64,
    edition: []const u8,
    label: ?[]const u8,
};

fn claims(alloc: Allocator, embed: []const u8) Allocator.Error!?Claims {
    const vod = util.splitOnce(embed, "/vod/") orelse return null;
    const payload = util.splitAny(vod.tail, ".?#").head;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(payload) catch return null;
    const bytes = try alloc.alloc(u8, size);
    defer alloc.free(bytes);
    decoder.decode(bytes, payload) catch return null;
    const json = jsonx.parse(alloc, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer json.deinit();
    const episode = jsonx.uint(jsonx.get(json.value, "e")) orelse return null;
    const edition = jsonx.str(jsonx.get(json.value, "v")) orelse "tv";
    const label = jsonx.str(jsonx.get(json.value, "l"));
    return .{
        .episode = episode,
        .edition = try util.lower(alloc, edition),
        .label = if (label) |l| try util.dupe(alloc, l) else null,
    };
}

/// Токени зі сторінки плеєра: доступ до медіа і до API серій.
const Access = struct {
    media_origin: []const u8,
    media_token: []const u8,
    slug: []const u8,
    playback_token: []const u8,
};

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const c = (try claims(alloc, embed)) orelse return d.set("незрозуміла адреса серії", .{});
    const embed_headers = [_]http.Header{.{ .name = "Referer", .value = parse.BASE ++ "/" }};
    var response = try client.get(d, embed, &embed_headers);
    defer response.deinit(client.gpa);
    switch (response.status) {
        200...299 => {},
        else => return hosts.unexpectedStatus(d, response.status),
    }
    const access = (try accessOf(alloc, response.body)) orelse return d.set("змінилася сторінка плеєра", .{});
    // Токен API прив'язаний до User-Agent, тож запит іде тим самим агентом.
    const url = try util.fmt(alloc, "{s}/api/playback/{s}/episodes/{s}/{d}", .{ SITE, access.slug, c.edition, c.episode });
    const api_headers = [_]http.Header{.{ .name = "X-Fenix-Playback", .value = access.playback_token }};
    var api_response = try client.get(d, url, &api_headers);
    defer api_response.deinit(client.gpa);
    switch (api_response.status) {
        200 => {},
        403 => return d.set("плеєр не дав доступу до серії, спробуйте ще раз", .{}),
        429 => return d.set("плеєр обмежив кількість серій, зачекайте кілька хвилин", .{}),
        else => return hosts.unexpectedStatus(d, api_response.status),
    }
    const episode = jsonx.parse(alloc, api_response.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return d.set("незрозуміла відповідь плеєра: {s}", .{@errorName(err)}),
    };
    defer episode.deinit();
    return (try stream(alloc, jsonx.get(episode.value, "episode"), c.label, access)) orelse d.set("у серії немає відео", .{});
}

/// `window.FENIX_MEDIA_ACCESS = {origin, token}` і `window.FENIX_PLAYLIST = {slug, playback}`.
fn accessOf(alloc: Allocator, html: []const u8) Allocator.Error!?Access {
    const media = (try inlineJson(alloc, html, "window.FENIX_MEDIA_ACCESS")) orelse return null;
    defer media.deinit();
    const playlist = (try inlineJson(alloc, html, "window.FENIX_PLAYLIST")) orelse return null;
    defer playlist.deinit();
    const playback = jsonx.get(playlist.value, "playback");
    if ((jsonx.uint(jsonx.get(playback, "version")) orelse 0) != 1) return null;
    return .{
        .media_origin = try util.dupe(alloc, mem.trimEnd(u8, jsonx.str(jsonx.get(media.value, "origin")) orelse return null, "/")),
        .media_token = try util.dupe(alloc, jsonx.str(jsonx.get(media.value, "token")) orelse return null),
        .slug = try util.dupe(alloc, jsonx.str(jsonx.get(playlist.value, "slug")) orelse return null),
        .playback_token = try util.dupe(alloc, jsonx.str(jsonx.get(playback, "token")) orelse return null),
    };
}

/// JSON-значення присвоєння `<name> = {…};` у скрипті сторінки.
fn inlineJson(alloc: Allocator, html: []const u8, name: []const u8) Allocator.Error!?jsonx.Parsed {
    var search = html;
    while (util.indexOf(search, name)) |pos| {
        search = search[pos + name.len ..];
        const after = util.trimStart(search);
        if (!util.startsWith(after, "=")) continue;
        const value = after[1..];
        const end = util.indexOf(value, "};") orelse continue;
        return jsonx.parse(alloc, value[0 .. end + 1]) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
    return null;
}

/// Доріжка потрібної озвучки (або як у плеєрі: українська озвучка, будь-яка українська,
/// будь-яка озвучка, перша) і субтитри до неї.
fn stream(alloc: Allocator, episode: jsonx.Value, label: ?[]const u8, access: Access) Allocator.Error!?types.Stream {
    const tracks = jsonx.array(jsonx.get(episode, "tracks"));
    var track: ?jsonx.Value = null;
    if (label) |l| {
        for (tracks) |t| {
            const name = jsonx.str(jsonx.get(t, "label")) orelse continue;
            if (util.eql(name, l)) {
                track = t;
                break;
            }
        }
    }
    if (track == null) track = find(tracks, isUkrainianAndDub);
    if (track == null) track = find(tracks, isUkrainian);
    if (track == null) track = find(tracks, isDub);
    if (track == null and tracks.len > 0) track = tracks[0];

    const url = blk: {
        if (track) |t| {
            if (jsonx.str(jsonx.get(t, "hls_url"))) |u| break :blk u;
        }
        break :blk jsonx.str(jsonx.get(episode, "hls_master_url")) orelse return null;
    };
    var s = types.Stream{ .url = try authorize(alloc, url, access) };
    if (subtitle(episode, track)) |sub| {
        if (jsonx.str(jsonx.get(sub, "url"))) |sub_url| {
            const urls = try alloc.alloc([]const u8, 1);
            urls[0] = try authorize(alloc, sub_url, access);
            s.subtitles = urls;
            s.subtitle_delay_ms = jsonx.int(jsonx.get(sub, "offset_ms")) orelse 0;
        }
    }
    return s;
}

fn find(tracks: []const jsonx.Value, predicate: fn (jsonx.Value) bool) ?jsonx.Value {
    for (tracks) |t| if (predicate(t)) return t;
    return null;
}

fn isUkrainian(t: jsonx.Value) bool {
    const language = jsonx.str(jsonx.get(t, "language")) orelse return false;
    return util.eql(language, "uk") or util.eql(language, "ukr") or util.eql(language, "ua");
}

fn isDub(t: jsonx.Value) bool {
    const kind = jsonx.str(jsonx.get(t, "track_type")) orelse return false;
    return util.contains(kind, "dub");
}

fn isUkrainianAndDub(t: jsonx.Value) bool {
    return isUkrainian(t) and isDub(t);
}

/// До оригінальної доріжки — повні субтитри (українські, якщо є), до озвучки — лише
/// українські написи тієї ж студії.
fn subtitle(episode: jsonx.Value, track: ?jsonx.Value) ?jsonx.Value {
    const subtitles = jsonx.array(jsonx.get(episode, "subtitles"));
    var dubbed = false;
    if (track) |t| {
        const language = jsonx.str(jsonx.get(t, "language"));
        dubbed = language != null and util.eql(language.?, "uk");
    }
    if (dubbed) {
        var studio: ?[]const u8 = null;
        if (track) |t| studio = jsonx.str(jsonx.get(t, "label"));
        for (subtitles) |s| {
            if (!isUkrainianSigns(s) or !isKind(s, "signs")) continue;
            const voice = jsonx.str(jsonx.get(s, "voice_studio_name"));
            const matches = if (studio) |name|
                (voice != null and util.eql(voice.?, name))
            else
                voice == null;
            if (matches) return s;
        }
        return null;
    }
    var default: ?jsonx.Value = null;
    var ukrainian: ?jsonx.Value = null;
    var first: ?jsonx.Value = null;
    for (subtitles) |s| {
        if (!isKind(s, "full")) continue;
        if (first == null) first = s;
        if (ukrainian == null and isUkrainianSigns(s)) ukrainian = s;
        if (default == null and isUkrainianSigns(s) and jsonx.boolean(jsonx.get(s, "is_default")) == true) default = s;
    }
    return default orelse ukrainian orelse first;
}

fn isUkrainianSigns(s: jsonx.Value) bool {
    const language = jsonx.str(jsonx.get(s, "language")) orelse return false;
    return util.eql(language, "uk");
}

fn isKind(s: jsonx.Value, kind: []const u8) bool {
    const value = jsonx.str(jsonx.get(s, "kind")) orelse return false;
    return util.eql(value, kind);
}

/// Як `authorizedMediaUrl()` у плеєрі: `token=` лише для адрес на сервері медіа.
fn authorize(alloc: Allocator, url: []const u8, access: Access) Allocator.Error![]const u8 {
    if (!util.startsWith(url, access.media_origin)) return util.dupe(alloc, url);
    const rest = url[access.media_origin.len..];
    if (!util.startsWith(rest, "/")) return util.dupe(alloc, url);
    const separator: []const u8 = if (util.contains(url, "?")) "&" else "?";
    return util.concat(alloc, &.{ url, separator, "token=", access.media_token });
}

const fixtures = @import("fixtures");

fn episodeOf(alloc: Allocator) !jsonx.Value {
    const detail = try jsonx.parse(alloc, fixtures.fenix_episode);
    return jsonx.get(detail.value, "episode");
}

fn testAccess() Access {
    return .{
        .media_origin = "https://media.fenixplay.xyz",
        .media_token = "JWT",
        .slug = "ranma-1-2-sezon-3",
        .playback_token = "PB",
    };
}

test "embed url carries episode and dub" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = (try claims(a, "https://fenixplay.xyz/vod/eyJ0Ijoidm9kIiwicyI6ImJhaHJ5YW5hLW1hc2thIiwiZSI6MSwidiI6InR2IiwibCI6Ilx1MDQxZVx1MDQ0MFx1MDQzOFx1MDQzM1x1MDQ1Nlx1MDQzZFx1MDQzMFx1MDQzYiJ9.YEBJE2R8KV0UqsHmg-6MdFkMapFICszzwgbBcDTFVHQ")).?;
    try std.testing.expectEqual(@as(u64, 1), c.episode);
    try std.testing.expectEqualStrings("tv", c.edition);
    try std.testing.expectEqualStrings("Оригінал", c.label.?);
    try std.testing.expect((try claims(a, "https://fenixplay.xyz/vod/not-base64.sig")) == null);
}

test "page gives tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const access = (try accessOf(arena.allocator(), fixtures.fenix)).?;
    try std.testing.expectEqualStrings("https://media.fenixplay.xyz", access.media_origin);
    try std.testing.expectEqualStrings("krislo-tank", access.slug);
    try std.testing.expect(util.startsWith(access.media_token, "eyJ"));
    try std.testing.expect(util.startsWith(access.playback_token, "eyJ"));
}

test "requested dub gets its master and token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = (try stream(a, try episodeOf(a), "FanVoxUa", testAccess())).?;
    try std.testing.expect(util.contains(s.url, "/ep001/audio/8cc303e4b7eb40fa8f84469111ae4117_stream_1/"));
    try std.testing.expect(util.endsWith(s.url, "&token=JWT"));
    // Написів від FanVoxUa немає, а повні субтитри до озвучки не потрібні.
    try std.testing.expectEqual(@as(usize, 0), s.subtitles.len);
}

test "dub gets its studio signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = (try stream(a, try episodeOf(a), "Clan Kaizoku", testAccess())).?;
    try std.testing.expectEqual(@as(usize, 1), s.subtitles.len);
    try std.testing.expect(util.contains(s.subtitles[0], "/01_uk.vtt?"));
    try std.testing.expect(util.endsWith(s.subtitles[0], "&token=JWT"));
    try std.testing.expectEqual(@as(i64, 66), s.subtitle_delay_ms);
}

test "original audio gets default ukrainian subtitles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = (try stream(a, try episodeOf(a), "Оригінал", testAccess())).?;
    try std.testing.expect(util.contains(s.url, "/ep001/releases/"));
    try std.testing.expectEqual(@as(usize, 1), s.subtitles.len);
    try std.testing.expect(util.contains(
        s.subtitles[0],
        "import_33348ca1-be03-45ad-95cf-4b35aece893b/subtitles/00_uk.vtt",
    ));
    try std.testing.expectEqual(@as(i64, 66), s.subtitle_delay_ms);
}

test "missing dub falls back to ukrainian dub" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = (try stream(a, try episodeOf(a), "Немає такої", testAccess())).?;
    try std.testing.expect(util.contains(s.url, "/ep001/audio/6a03de0e14dc4529889e47e7669505cc_stream_1/"));
}

test "token is added only on media origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "https://media.fenixplay.xyz/a/master.m3u8?token=JWT",
        try authorize(a, "https://media.fenixplay.xyz/a/master.m3u8", testAccess()),
    );
    try std.testing.expectEqualStrings(
        "https://media.fenixplay.xyz.evil/a.m3u8",
        try authorize(a, "https://media.fenixplay.xyz.evil/a.m3u8", testAccess()),
    );
    try std.testing.expectEqualStrings(
        "https://fenixmedia-backup.b-cdn.net/a.m3u8?v=1",
        try authorize(a, "https://fenixmedia-backup.b-cdn.net/a.m3u8?v=1", testAccess()),
    );
}
