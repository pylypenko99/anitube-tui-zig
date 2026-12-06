//! HTTP-запити до anitube.in.ua; плеєри серій — у модулі `hosts`.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const diag = @import("diag.zig");
const html = @import("html.zig");
const http = @import("http.zig");
const parse = @import("parse.zig");
const types = @import("types.zig");
const hosts = @import("hosts.zig");
const auth = @import("auth.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = diag.Error;

/// Firefox: деякі хостинги віддають відео лише браузерам.
pub const USER_AGENT = types.USER_AGENT;
pub const BASE = types.BASE;
pub const DOMAIN = types.DOMAIN;

/// Що показує список.
pub const Source = union(enum) {
    latest,
    genre: types.Link,
    year: types.Link,
    search: []const u8,

    pub fn title(self: Source, alloc: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            .latest => alloc.dupe(u8, "Новинки"),
            .genre => |g| util.fmt(alloc, "Жанр: {s}", .{g.name}),
            .year => |y| util.fmt(alloc, "Рік: {s}", .{y.name}),
            .search => |q| util.fmt(alloc, "Пошук: {s}", .{q}),
        };
    }

    pub fn firstPage(self: Source, alloc: Allocator) Allocator.Error!PageRef {
        return switch (self) {
            .latest => .{ .url = try util.fmt(alloc, "{s}/anime/", .{BASE}) },
            .genre => |g| .{ .url = g.url },
            .year => |y| .{ .url = y.url },
            .search => |q| .{ .search = .{ .query = q, .start = 1 } },
        };
    }

    pub fn page(self: Source, next: types.NextPage) Allocator.Error!?PageRef {
        return switch (next) {
            .url => |url| .{ .url = url },
            .search => |start| switch (self) {
                .search => |q| .{ .search = .{ .query = q, .start = start } },
                else => null,
            },
        };
    }

    /// Чи списки різні (для `Esc` у каталозі).
    pub fn isLatest(self: Source) bool {
        return self == .latest;
    }
};

/// Конкретна сторінка списку.
pub const PageRef = union(enum) {
    url: []const u8,
    search: struct { query: []const u8, start: u32 },
};

/// Сторінка аніме: опис і варіанти серій.
pub const AnimePage = struct {
    details: types.Details,
    groups: []const types.Group,
};

/// Сайт із сесією: спільний між потоками (`retain`/`release`).
pub const Site = struct {
    refcount: std.atomic.Value(u32) = .init(1),
    gpa: Allocator,
    io: Io,
    client: http.Client,
    /// Копія сесії: рядки живуть в арені сайту.
    session_arena: std.heap.ArenaAllocator,
    session_value: ?auth.Session = null,
    /// Захищає пару арена+сесія від одночасного читання й заміни.
    session_mutex: Io.Mutex = .init,

    pub fn create(gpa: Allocator, io: Io, initial_session: ?auth.Session) Allocator.Error!*Site {
        const self = try gpa.create(Site);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .client = try http.Client.init(gpa, io, USER_AGENT, .fromSeconds(60)),
            .session_arena = std.heap.ArenaAllocator.init(gpa),
        };
        if (initial_session) |s| self.replaceSession(s);
        return self;
    }

    pub fn retain(self: *Site) void {
        _ = self.refcount.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Site) void {
        if (self.refcount.fetchSub(1, .acq_rel) == 1) {
            self.client.deinit();
            self.session_arena.deinit();
            self.gpa.destroy(self);
        }
    }

    /// Сесія браузера, якщо користувач увійшов.
    pub fn session(self: *Site) ?*const auth.Session {
        return if (self.session_value) |*s| s else null;
    }

    /// Замінює сесію на нову; рядки копіюються в арену сайту.
    pub fn replaceSession(self: *Site, value: auth.Session) void {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        self.session_value = null;
        _ = self.session_arena.reset(.free_all);
        var fresh = auth.Session{};
        fresh.name = self.session_arena.allocator().dupe(u8, value.name) catch "";
        if (value.profile) |p| {
            fresh.profile = self.session_arena.allocator().dupe(u8, p) catch null;
        }
        fresh.user_agent = self.session_arena.allocator().dupe(u8, value.user_agent) catch "";
        var cookies: std.ArrayList(types.Cookie) = .empty;
        for (value.cookies) |c| {
            const name = self.session_arena.allocator().dupe(u8, c.name) catch continue;
            const cookie_value = self.session_arena.allocator().dupe(u8, c.value) catch {
                self.session_arena.allocator().free(name);
                continue;
            };
            cookies.append(self.session_arena.allocator(), .{ .name = name, .value = cookie_value }) catch {
                self.session_arena.allocator().free(name);
                self.session_arena.allocator().free(cookie_value);
            };
        }
        fresh.cookies = cookies.items;
        fresh.shared = value.shared;
        self.session_value = fresh;
    }

    /// Забуває сесію (для «Вийти»).
    pub fn clearSession(self: *Site) void {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        self.session_value = null;
        _ = self.session_arena.reset(.free_all);
    }

    fn sessionData(self: *Site, alloc: Allocator) Allocator.Error!struct { cookie: ?http.Header, user_agent: ?[]const u8 } {
        self.session_mutex.lockUncancelable(self.io);
        defer self.session_mutex.unlock(self.io);
        const s = self.session_value orelse return .{ .cookie = null, .user_agent = null };
        const cookie: http.Header = .{ .name = "cookie", .value = try auth.Session.header(alloc, s.cookies) };
        const ua: ?[]const u8 = if (s.user_agent.len > 0) try alloc.dupe(u8, s.user_agent) else null;
        return .{ .cookie = cookie, .user_agent = ua };
    }

    /// Cookies сесії йдуть лише на сам сайт і лише через https: адреса з картки
    /// чи з історії може вести деінде.
    fn ownUrl(url: []const u8) bool {
        const u = util.parseUrl(url) orelse return false;
        return std.ascii.eqlIgnoreCase(u.scheme, "https") and util.domainIs(u.host, types.DOMAIN);
    }

    /// Список аніме зі сторінки сайту.
    pub fn listing(self: *Site, d: *diag.Diag, alloc: Allocator, page: PageRef) Error!types.ListingPage {
        const request: []const u8 = switch (page) {
            .url => |url| url,
            .search => |s| blk: {
                const encoded = try util.urlEncode(alloc, s.query);
                break :blk try util.fmt(
                    alloc,
                    BASE ++ "/index.php?do=search&subaction=search&story={s}&search_start={d}",
                    .{ encoded, s.start },
                );
            },
        };
        const sess = try self.sessionData(alloc);
        var headers: std.ArrayList(http.Header) = .empty;
        defer headers.deinit(alloc);
        if (sess.cookie) |cookie| {
            if (ownUrl(request)) try headers.append(alloc, cookie);
        }
        var response = try self.client.getWithAgent(d, request, headers.items, sess.user_agent);
        defer response.deinit(self.gpa);
        if (response.status < 200 or response.status >= 300) {
            return hosts.unexpectedStatus(d, response.status);
        }
        var doc = try html.Document.parse(alloc, response.body);
        return parse.parseListing(alloc, &doc);
    }

    /// Сторінка аніме та дерево серій (озвучка/субтитри → студія → плеєр).
    pub fn anime(self: *Site, d: *diag.Diag, alloc: Allocator, url: []const u8) Error!AnimePage {
        const sess = try self.sessionData(alloc);
        var headers: std.ArrayList(http.Header) = .empty;
        defer headers.deinit(alloc);
        if (sess.cookie) |cookie| {
            if (ownUrl(url)) try headers.append(alloc, cookie);
        }
        var response = try self.client.getWithAgent(d, url, headers.items, sess.user_agent);
        defer response.deinit(self.gpa);
        if (response.status < 200 or response.status >= 300) {
            return hosts.unexpectedStatus(d, response.status);
        }
        var doc = try html.Document.parse(alloc, response.body);
        const details = try parse.parseDetails(alloc, &doc);
        const news_id = details.news_id orelse return .{ .details = details, .groups = &.{} };
        const user_hash = details.user_hash orelse
            return d.set("на сторінці немає ключа dle_login_hash", .{});
        // Без X-Requested-With і Referer сайт відповідає 403.
        try headers.append(alloc, .{ .name = "x-requested-with", .value = "XMLHttpRequest" });
        try headers.append(alloc, .{ .name = "referer", .value = url });
        const form = try util.fmt(
            alloc,
            "news_id={s}&xfield=playlist&user_hash={s}",
            .{ news_id, user_hash },
        );
        var body = try self.client.postWithAgent(
            d,
            BASE ++ "/engine/ajax/playlists.php",
            headers.items,
            "application/x-www-form-urlencoded",
            form,
            sess.user_agent,
        );
        defer body.deinit(self.gpa);
        if (body.status < 200 or body.status >= 300) {
            return hosts.unexpectedStatus(d, body.status);
        }
        const groups = try parse.parsePlaylistResponse(d, alloc, body.body);
        // UFDUB ховає цілий сезон в одному вбудовуванні — розкриваємо його на серії.
        for (groups) |*group| {
            if (group.episodes.len != 1) continue;
            if (hosts.hostOf(group.episodes[0].url)) |host| {
                if (host != .ufdub) continue;
                if (hosts.ufdubEpisodes(d, &self.client, group.episodes[0].url, alloc)) |list| {
                    if (list.len > 0) group.episodes = list;
                } else |_| {}
            }
        }
        return .{ .details = details, .groups = groups };
    }

    /// Пряме посилання на серію з її вбудованого плеєра.
    pub fn stream(self: *Site, d: *diag.Diag, alloc: Allocator, embed: []const u8) Error!types.Stream {
        return hosts.resolve(d, &self.client, embed, alloc);
    }
};

test "source titles and pages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const genre: types.Link = .{ .name = "Фентезі", .url = "https://anitube.in.ua/anime/fantasy/" };
    const latest: Source = .latest;
    try std.testing.expectEqualStrings("Новинки", try latest.title(a));
    try std.testing.expect(latest.isLatest());
    try std.testing.expectEqualStrings(
        "https://anitube.in.ua/anime/",
        (try latest.firstPage(a)).url,
    );
    const genre_source: Source = .{ .genre = genre };
    try std.testing.expectEqualStrings("Жанр: Фентезі", try genre_source.title(a));
    try std.testing.expectEqualStrings(
        "https://anitube.in.ua/anime/fantasy/",
        (try genre_source.firstPage(a)).url,
    );
    const next: types.NextPage = .{ .url = "https://anitube.in.ua/anime/page/3/" };
    try std.testing.expectEqualStrings(
        "https://anitube.in.ua/anime/page/3/",
        (try genre_source.page(next)).?.url,
    );
    const search: Source = .{ .search = "наруто" };
    try std.testing.expectEqualStrings("Пошук: наруто", try search.title(a));
    const page_ref = (try search.page(.{ .search = 2 })).?;
    try std.testing.expectEqual(@as(u32, 2), page_ref.search.start);
    // Пагінація за адресами підходить усякому списку.
    try std.testing.expect((try latest.page(.{ .search = 5 })) == null);
}
