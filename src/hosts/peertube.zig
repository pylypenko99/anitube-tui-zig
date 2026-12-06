//! PeerTube, будь-який інстанс: REST `/api/v1/videos/<id>` дає HLS-майстер, з якого
//! береться найкращий варіант (і окрема аудіодоріжка, якщо інстанс її відділив).

const std = @import("std");
const util = @import("../util.zig");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const hosts = @import("../hosts.zig");
const types = @import("../types.zig");
const jsonx = @import("../jsonx.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

/// `/videos/embed/<id>` або `/videos/watch/<id>` → (інстанс, id).
const video = hosts.peerTubeVideo;

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const part = video(embed) orelse return d.set("незрозуміла адреса відео", .{});
    const api_url = try util.fmt(alloc, "{s}/api/v1/videos/{s}", .{ part.origin, part.id });
    var api_response = try client.get(d, api_url, &.{});
    defer api_response.deinit(client.gpa);
    if (api_response.status < 200 or api_response.status >= 300) {
        return hosts.unexpectedStatus(d, api_response.status);
    }
    var parsed = jsonx.parse(alloc, api_response.body) catch |err|
        return d.set("незрозуміла відповідь інстансу: {s}", .{@errorName(err)});
    defer parsed.deinit();

    const master = masterPlaylist(parsed.value) orelse {
        // Без HLS беремо найбільший звичайний файл.
        const url = (try bestFile(alloc, parsed.value)) orelse
            return d.set("інстанс не віддав файлів відео", .{});
        return .{ .url = url };
    };
    // Майстер не віддаємо mpv напряму: ffmpeg відкриє всі варіанти одразу.
    var master_response = client.get(d, master, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Failed => return d.prefix("інстанс не віддав плейлист: ", .{}),
    };
    defer master_response.deinit(client.gpa);
    if (master_response.status < 200 or master_response.status >= 300) {
        return hosts.unexpectedStatus(d, master_response.status);
    }
    const stream = (try variant(alloc, master_response.body, master)) orelse
        return d.set("у відео немає варіантів", .{});
    // `stream.headers.clear()` в оригіналі: mpv не отримує жодних заголовків.
    return stream;
}

/// Перша адреса HLS-майстра серед `streamingPlaylists`.
fn masterPlaylist(api: jsonx.Value) ?[]const u8 {
    for (jsonx.array(jsonx.get(api, "streamingPlaylists"))) |playlist| {
        if (jsonx.str(jsonx.get(playlist, "playlistUrl"))) |url| return url;
    }
    return null;
}

/// Найбільший за роздільністю варіант майстра; якщо він посилається на окрему
/// аудіогрупу, її доріжка додається як друга для mpv.
pub fn variant(alloc: Allocator, master: []const u8, master_url: []const u8) Allocator.Error!?types.Stream {
    const Track = struct { id: []const u8, url: []const u8 };
    var audio: std.ArrayList(Track) = .empty;
    defer audio.deinit(alloc);

    // Перший прохід: усі аудіогрупи майстра.
    var audio_lines = std.mem.splitScalar(u8, master, '\n');
    while (audio_lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (!util.startsWith(line, "#EXT-X-MEDIA:TYPE=AUDIO")) continue;
        const group = attribute(line, "GROUP-ID") orelse continue;
        const uri = attribute(line, "URI") orelse continue;
        try audio.append(alloc, .{ .id = group, .url = try absolute(alloc, master_url, uri) });
    }

    // Другий прохід: найкращий відеоваріант.
    var split_lines = std.mem.splitScalar(u8, master, '\n');
    var best: ?struct { pixels: u64, url: []const u8, audio: ?[]const u8 } = null;
    var pending: ?struct { pixels: u64, group: ?[]const u8 } = null;
    while (true) {
        const line = std.mem.trimEnd(u8, split_lines.next() orelse break, "\r");
        if (util.startsWith(line, "#EXT-X-STREAM-INF")) {
            var pixels: u64 = 0;
            if (attribute(line, "RESOLUTION")) |res| pixels: {
                const wh = util.splitOnce(res, "x") orelse break :pixels;
                const width = util.parseUnsigned(u64, wh.head) orelse break :pixels;
                const height = util.parseUnsigned(u64, wh.tail) orelse break :pixels;
                // Насичене множення: ворожий плейлист не переповнить добуток.
                pixels = width *| height;
            }
            pending = .{ .pixels = pixels, .group = attribute(line, "AUDIO") };
        } else if (util.trim(line).len > 0 and line[0] != '#') {
            const info = pending orelse continue;
            pending = null;
            const better = best == null or info.pixels >= best.?.pixels;
            if (better) {
                var audio_url: ?[]const u8 = null;
                if (info.group) |group| {
                    for (audio.items) |track| {
                        if (util.eql(track.id, group)) audio_url = track.url;
                    }
                }
                best = .{
                    .pixels = info.pixels,
                    .url = try absolute(alloc, master_url, util.trim(line)),
                    .audio = audio_url,
                };
            }
        }
    }
    const winner = best orelse return null;
    var stream: types.Stream = .{ .url = winner.url };
    if (winner.audio) |url| {
        const urls = try alloc.alloc([]const u8, 1);
        urls[0] = url;
        stream.audio = urls;
    }
    return stream;
}

/// Найбільший звичайний файл відео, коли інстанс не має HLS.
pub fn bestFile(alloc: Allocator, api: jsonx.Value) Allocator.Error!?[]const u8 {
    var best_pixels: u64 = 0;
    var best_url: ?[]const u8 = null;
    for (jsonx.array(jsonx.get(api, "files"))) |file| {
        const url = jsonx.str(jsonx.get(file, "fileUrl")) orelse continue;
        const pixels = jsonx.uint(jsonx.get(jsonx.get(file, "resolution"), "id")) orelse 0;
        // `max_by_key` у Rust бере останній з однаково найбільших.
        if (best_url == null or pixels >= best_pixels) {
            best_pixels = pixels;
            best_url = url;
        }
    }
    return if (best_url) |url| try alloc.dupe(u8, url) else null;
}

/// Значення атрибута `KEY=…` або `KEY="…"` з рядка плейлиста.
pub fn attribute(line: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + key.len + 1 <= line.len) : (i += 1) {
        if (!std.mem.eql(u8, line[i .. i + key.len], key) or line[i + key.len] != '=') continue;
        const rest = line[i + key.len + 1 ..];
        const quoted = rest.len > 0 and rest[0] == '"';
        const body = if (quoted) rest[1..] else rest;
        const end = if (quoted)
            std.mem.indexOfScalar(u8, body, '"') orelse return null
        else
            std.mem.indexOfScalar(u8, body, ',') orelse body.len;
        return body[0..end];
    }
    return null;
}

/// Абсолютна адреса відносно адреси майстра.
pub fn absolute(alloc: Allocator, base: []const u8, uri: []const u8) Allocator.Error![]const u8 {
    if (util.startsWith(uri, "https://") or util.startsWith(uri, "http://")) {
        return alloc.dupe(u8, uri);
    }
    if (util.startsWith(uri, "/")) {
        if (util.splitOnce(base, "://")) |parsed_base| {
            if (util.indexOf(parsed_base.tail, "/")) |path_start| {
                return util.fmt(alloc, "{s}://{s}{s}", .{
                    parsed_base.head,
                    parsed_base.tail[0..path_start],
                    uri,
                });
            }
        }
    }
    const slash = util.lastIndexOf(base, "/");
    const dir = if (slash) |i| base[0 .. i + 1] else "";
    return util.fmt(alloc, "{s}{s}", .{ dir, uri });
}

const fixtures = @import("fixtures");

test "embed urls give instance and id" {
    const embed = video("https://peertube.in.ua/videos/embed/eaRtWbc1AjSYv6u77fQN88").?;
    try std.testing.expectEqualStrings("https://peertube.in.ua", embed.origin);
    try std.testing.expectEqualStrings("eaRtWbc1AjSYv6u77fQN88", embed.id);
    const watch = video("https://videos.shmalls.pw/videos/watch/qQ1D7XRUZFB8pHP4siuK4w?start=10").?;
    try std.testing.expectEqualStrings("https://videos.shmalls.pw", watch.origin);
    try std.testing.expectEqualStrings("qQ1D7XRUZFB8pHP4siuK4w", watch.id);
    try std.testing.expect(video("https://peertube.in.ua/videos/embed/") == null);
    try std.testing.expect(video("https://ashdi.vip/vod/294356") == null);
}

test "muxed master gives best variant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stream = (try variant(arena.allocator(), fixtures.peertube_master, "https://videos.shmalls.pw/static/streaming-playlists/hls/x/master.m3u8")).?;
    try std.testing.expectEqualStrings(
        "https://videos.shmalls.pw/static/streaming-playlists/hls/x/834a0d33-1210-4def-ab9f-47003d6e121d-1080.m3u8",
        stream.url,
    );
    try std.testing.expectEqual(@as(usize, 0), stream.audio.len);
}

test "split audio master gives variant and audio track" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const stream = (try variant(arena.allocator(), fixtures.peertube_master_audio, "https://media.peertube.in.ua/streaming-playlists/hls/x/master.m3u8")).?;
    try std.testing.expect(util.endsWith(stream.url, "db324504-0156-4d56-abc1-c84ec6fa7170-1040.m3u8"));
    try std.testing.expectEqual(@as(usize, 1), stream.audio.len);
    try std.testing.expectEqualStrings(
        "https://media.peertube.in.ua/streaming-playlists/hls/x/486a01eb-2eec-4fbc-91c0-3c3fcfc40c41-0.m3u8",
        stream.audio[0],
    );
}

test "attributes are read from playlist lines" {
    const line = "#EXT-X-STREAM-INF:BANDWIDTH=1,RESOLUTION=1920x1080,CODECS=\"avc1\",AUDIO=\"audio\"";
    try std.testing.expectEqualStrings("1920x1080", attribute(line, "RESOLUTION").?);
    try std.testing.expectEqualStrings("audio", attribute(line, "AUDIO").?);
    try std.testing.expectEqualStrings("1", attribute(line, "BANDWIDTH").?);
    try std.testing.expect(attribute(line, "URI") == null);
}

test "blank master lines do not consume the variant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const master =
        "#EXTM3U\n#EXT-X-STREAM-INF:RESOLUTION=640x360\n   \nhttps://pt.example/360.m3u8\n";
    const stream = (try variant(arena.allocator(), master, "https://pt.example/master.m3u8")).?;
    try std.testing.expectEqualStrings("https://pt.example/360.m3u8", stream.url);
}

test "without hls the largest file is used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const api =
        \\{"streamingPlaylists": [], "files": [
        \\  {"resolution": {"id": 480}, "fileUrl": "https://pt.example/480.mp4"},
        \\  {"resolution": {"id": 1080}, "fileUrl": "https://pt.example/1080.mp4"},
        \\  {"resolution": {"id": 720}, "fileUrl": "https://pt.example/720.mp4"}
        \\]}
    ;
    var parsed = try jsonx.parse(arena.allocator(), api);
    defer parsed.deinit();
    const url = (try bestFile(arena.allocator(), parsed.value)).?;
    try std.testing.expectEqualStrings("https://pt.example/1080.mp4", url);
}
