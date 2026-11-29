//! Відеохостинги з плеєра anitube: як зі сторінки вбудованого плеєра отримати пряме
//! посилання для mpv. Самі хостинги — у `hosts/`, тут загальні помічники.

const std = @import("std");
const util = @import("util.zig");
const diag = @import("diag.zig");
const http = @import("http.zig");
const parse = @import("parse.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

pub const Host = enum {
    ashdi,
    fenix,
    four_shared,
    gdrive,
    mega,
    monstro,
    moon,
    mp4upload,
    peer_tube,
    sibnet,
    tortuga,
    ufdub,
    unimay,

    pub fn name(self: Host) []const u8 {
        return switch (self) {
            .ashdi => "ASHDI",
            .fenix => "FENIX",
            .four_shared => "4SHARED",
            .gdrive => "GG",
            .mega => "MEGA",
            .monstro => "МОНСТР",
            .moon => "MOON",
            .mp4upload => "MP4",
            .peer_tube => "PeerTube",
            .sibnet => "SIB",
            .tortuga => "TRG",
            .ufdub => "UFDUB",
            .unimay => "Unimay",
        };
    }
};

/// Хостинг за адресою вбудованого плеєра; `null` — плеєр не підтримується.
pub fn hostOf(embed: []const u8) ?Host {
    const domain = util.hostOf(embed) orelse return null;
    const is = struct {
        fn is(d: []const u8, n: []const u8) bool {
            return util.domainIs(d, n);
        }
    }.is;
    if (is(domain, "ashdi.vip")) return .ashdi;
    if (is(domain, "moonanime.net")) return .moon;
    if (is(domain, "fenixplay.xyz")) return .fenix;
    if (is(domain, "tortuga.tw")) return .tortuga;
    if (is(domain, "monstro.online") or is(domain, "monstro.site")) return .monstro;
    if (is(domain, "mega.nz") or is(domain, "mega.co.nz")) return .mega;
    if (is(domain, "mp4upload.com")) return .mp4upload;
    if (is(domain, "4shared.com")) return .four_shared;
    if (is(domain, "video.sibnet.ru")) return .sibnet;
    if (is(domain, "drive.google.com")) return .gdrive;
    if (is(domain, "ufdub.com")) return .ufdub;
    if (is(domain, "unimay.media")) return .unimay;
    if (peerTubeVideo(embed) != null) return .peer_tube;
    return null;
}

/// Хостинги, яких більше не існує: чому з них не відтворити серію.
pub fn dead(embed: []const u8) ?[]const u8 {
    const domain = util.hostOf(embed) orelse return null;
    if (util.domainIs(domain, "protonvideo.to") or util.domainIs(domain, "sblona.com")) {
        return "домен припарковано, відео більше немає";
    }
    return null;
}

/// `/videos/embed/<id>` або `/videos/watch/<id>` → (інстанс, id).
pub fn peerTubeVideo(url: []const u8) ?struct { origin: []const u8, id: []const u8 } {
    const p = util.splitOnce(url, "://") orelse return null;
    const path_start = util.indexOf(p.tail, "/") orelse return null;
    const origin = url[0 .. p.head.len + 3 + path_start];
    const path = util.splitAny(p.tail[path_start..], "?#").head;
    const id = if (util.startsWith(path, "/videos/embed/")) path["/videos/embed/".len..] else if (util.startsWith(path, "/videos/watch/")) path["/videos/watch/".len..] else return null;
    const trimmed = std.mem.trimEnd(u8, id, "/");
    if (trimmed.len == 0 or util.contains(trimmed, "/")) return null;
    return .{ .origin = origin, .id = trimmed };
}

pub const Item = struct { label: []const u8, url: []const u8 };

/// Список Playerjs `[мітка]адреса,[мітка]адреса` або одна адреса без мітки.
pub fn playerjsList(alloc: Allocator, value: []const u8) Allocator.Error![]Item {
    var items: std.ArrayList(Item) = .empty;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        const item = util.trim(raw);
        var label: []const u8 = "";
        var url = item;
        if (util.startsWith(item, "[")) {
            const close = util.splitOnce(item[1..], "]") orelse continue;
            label = util.trim(close.head);
            url = close.tail;
        }
        url = util.trim(url);
        if (util.isHttp(url)) try items.append(alloc, .{ .label = label, .url = url });
    }
    return items.toOwnedSlice(alloc);
}

/// Адреса найвищої якості зі списку `[360p]…,[1080p]…`; без міток — перша.
pub fn bestQuality(list: []const Item) ?[]const u8 {
    var best: ?usize = null;
    var best_height: u32 = 0;
    for (list, 0..) |item, i| {
        const label = std.mem.trimEnd(u8, item.label, "pP");
        const height = util.parseUnsigned(u32, label) orelse 0;
        // `max_by_key` у Rust бере останній з найбільших; тут — перший з найбільших, тож рівні пропускаємо.
        if (best == null or height > best_height) {
            best = i;
            best_height = height;
        }
    }
    return if (best) |i| list[i].url else null;
}

const ashdi_host = @import("hosts/ashdi.zig");
const fenix_host = @import("hosts/fenix.zig");
const fourshared_host = @import("hosts/fourshared.zig");
const gdrive_host = @import("hosts/gdrive.zig");
const mega_host = @import("hosts/mega.zig");
const monstro_host = @import("hosts/monstro.zig");
const moon_host = @import("hosts/moon.zig");
const mp4upload_host = @import("hosts/mp4upload.zig");
const peertube_host = @import("hosts/peertube.zig");
const sibnet_host = @import("hosts/sibnet.zig");
const tortuga_host = @import("hosts/tortuga.zig");
const ufdub_host = @import("hosts/ufdub.zig");
const unimay_host = @import("hosts/unimay.zig");

/// Пряме посилання на серію за адресою її вбудованого плеєра.
pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const host = hostOf(embed) orelse
        return d.set("цей плеєр не підтримується — o: відкрити серію в браузері", .{});
    const result: Error!types.Stream = switch (host) {
        .ashdi => ashdi_host.resolve(d, client, embed, alloc),
        .fenix => fenix_host.resolve(d, client, embed, alloc),
        .four_shared => fourshared_host.resolve(d, client, embed, alloc),
        .gdrive => gdrive_host.resolve(d, client, embed, alloc),
        .mega => mega_host.resolve(d, client, embed, alloc),
        .monstro => monstro_host.resolve(d, client, embed, alloc),
        .moon => moon_host.resolve(d, client, embed, alloc),
        .mp4upload => mp4upload_host.resolve(d, client, embed, alloc),
        .peer_tube => peertube_host.resolve(d, client, embed, alloc),
        .sibnet => sibnet_host.resolve(d, client, embed, alloc),
        .tortuga => tortuga_host.resolve(d, client, embed, alloc),
        .ufdub => ufdub_host.resolve(d, client, embed, alloc),
        .unimay => unimay_host.resolve(d, client, embed, alloc),
    };
    return result catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Failed => d.prefix("{s}: ", .{host.name()}),
    };
}

/// Сезон UFDUB зі сторінки вбудовування: `[["Назва", "адреса"], …]`.
pub fn ufdubEpisodes(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error![]const types.Episode {
    return ufdub_host.episodes(d, client, embed, alloc);
}

/// Сторінка, яку браузер відкрив би у фреймі з `referer`; не-2xx — помилка.
pub fn page(d: *diag.Diag, client: *http.Client, alloc: Allocator, url: []const u8, referer: []const u8) Error![]const u8 {
    const headers = [_]http.Header{.{ .name = "referer", .value = referer }};
    var response = try client.get(d, url, &headers);
    defer response.deinit(client.gpa);
    if (response.status < 200 or response.status >= 300) {
        return unexpectedStatus(d, response.status);
    }
    return alloc.dupe(u8, response.body);
}

/// Статус, який хостинг не мав би повертати: пояснення як у `site.rs`.
pub fn unexpectedStatus(d: *diag.Diag, status: u16) Error {
    if (status == 429) {
        return d.set("сайт тимчасово обмежив запити (HTTP 429), зачекайте хвилину", .{});
    }
    return switch (status) {
        400...499 => d.set("сайт відхилив запит (HTTP {d})", .{status}),
        else => d.set("сайт недоступний (HTTP {d})", .{status}),
    };
}

test "host is matched by domain and subdomains" {
    try std.testing.expectEqual(@as(?Host, .ashdi), hostOf("https://ashdi.vip/vod/294356"));
    try std.testing.expectEqual(@as(?Host, .ashdi), hostOf("https://cdn.ashdi.vip/vod/1"));
    try std.testing.expectEqual(@as(?Host, null), hostOf("https://notashdi.vip/vod/1"));
    try std.testing.expectEqual(@as(?Host, null), hostOf("https://example.com/?u=https://ashdi.vip/"));
    try std.testing.expectEqual(@as(?Host, null), hostOf("ashdi.vip/vod/1"));
    try std.testing.expectEqual(@as(?Host, .peer_tube), hostOf("https://peertube.in.ua/videos/embed/eaRtWbc1AjSYv6u77fQN88"));
    try std.testing.expectEqualStrings("домен припарковано, відео більше немає", dead("https://sblona.com/x").?);
    try std.testing.expect(dead("https://ashdi.vip/vod/1") == null);
}

test "peertube urls give instance and id" {
    const v = peerTubeVideo("https://videos.shmalls.pw/videos/watch/qQ1D7XRUZFB8pHP4siuK4w?start=10").?;
    try std.testing.expectEqualStrings("https://videos.shmalls.pw", v.origin);
    try std.testing.expectEqualStrings("qQ1D7XRUZFB8pHP4siuK4w", v.id);
    try std.testing.expect(peerTubeVideo("https://peertube.in.ua/videos/embed/") == null);
    try std.testing.expect(peerTubeVideo("https://ashdi.vip/vod/294356") == null);
}

test "playerjs lists and best quality" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try playerjsList(a, "[360p] https://x/a , [1080p]https://x/c,[720p] https://x/b, https://x/d");
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("1080p", list[1].label);
    try std.testing.expectEqualStrings("https://x/d", list[3].url);
    try std.testing.expectEqualStrings("https://x/c", bestQuality(list).?);
    try std.testing.expectEqualStrings("https://x/a", bestQuality(list[0..1]).?);
    try std.testing.expect(bestQuality(&.{}) == null);
}
