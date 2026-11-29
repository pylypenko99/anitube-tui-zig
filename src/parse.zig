//! Розбір сторінок anitube.in.ua (DLE CMS).

const std = @import("std");
const util = @import("util.zig");
const html = @import("html.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const jsonx = @import("jsonx.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

pub const BASE = types.BASE;
pub const DOMAIN = types.DOMAIN;

pub fn absolute(alloc: Allocator, href: []const u8) Allocator.Error![]const u8 {
    const h = util.trim(href);
    if (util.isHttp(h)) return alloc.dupe(u8, h);
    if (util.startsWith(h, "//")) return util.fmt(alloc, "https://{s}", .{h[2..]});
    if (util.startsWith(h, "/")) return util.fmt(alloc, "{s}{s}", .{ BASE, h });
    return util.fmt(alloc, "{s}/{s}", .{ BASE, h });
}

/// Список аніме: `/anime/`, `/anime/<жанр>/`, `/xfsearch/year/<рік>/` або результати пошуку.
pub fn parseListing(alloc: Allocator, doc: *html.Document) Allocator.Error!types.ListingPage {
    var cards: std.ArrayList(types.Card) = .empty;
    for (try doc.select(alloc,"article.story")) |story| {
        if (try parseCard(alloc, story)) |card| try cards.append(alloc, card);
    }
    return .{
        .cards = try cards.toOwnedSlice(alloc),
        .next = try nextPage(alloc, doc),
        .last_page = try lastPage(alloc, doc),
        .found = foundCount(doc.source),
        .notice = try siteNotice(alloc, doc),
        .genres = try genres(alloc, doc),
        .years = try years(alloc, doc),
        .logged_in = (try whoami(alloc, doc)).logged_in,
    };
}

fn parseCard(alloc: Allocator, story: *html.Node) Allocator.Error!?types.Card {
    const links = try html.selectWithin(alloc, story, "h2 a[href]");
    if (links.len == 0) return null;
    const link = links[0];
    const title = try link.textContent(alloc);
    if (title.len == 0) return null;
    return .{
        .url = try absolute(alloc, link.attr("href") orelse return null),
        .title = title,
        .age = try firstText(alloc, story, ".story_age"),
        .rating = rating(try firstText(alloc, story, ".lexington-box")),
        .added = try firstText(alloc, story, ".story_link"),
        .fields = try firstFields(alloc, story, ".story_infa"),
        .description = (try firstText(alloc, story, ".story_c_text")) orelse "",
    };
}

fn rating(value: ?[]const u8) ?[]const u8 {
    const r = value orelse return null;
    return if (util.contains(r, "/")) r else null;
}

/// Перший елемент селектора в межах `scope` із непорожнім текстом.
fn firstText(alloc: Allocator, scope: *html.Node, selector: []const u8) Allocator.Error!?[]const u8 {
    const found = try html.selectWithin(alloc, scope, selector);
    if (found.len == 0) return null;
    const t = try found[0].textContent(alloc);
    return if (t.len == 0) null else t;
}

fn firstFields(alloc: Allocator, scope: *html.Node, selector: []const u8) Allocator.Error![]const types.Field {
    const found = try html.selectWithin(alloc, scope, selector);
    if (found.len == 0) return &.{};
    return infoFields(alloc, found[0]);
}

fn nextPage(alloc: Allocator, doc: *html.Document) Allocator.Error!?types.NextPage {
    for (try doc.select(alloc,".navigation a")) |a| {
        if (!util.eql(try a.textContent(alloc), "Наступна")) continue;
        if (a.attr("href")) |href| {
            if (href.len > 0 and !util.eql(href, "#")) return .{ .url = try absolute(alloc, href) };
        }
        // Пошук гортається через JS: onclick="list_submit(2)".
        const onclick = a.attr("onclick") orelse return null;
        const p = util.splitOnce(onclick, "list_submit(") orelse return null;
        var digits: usize = 0;
        while (digits < p.tail.len and std.ascii.isDigit(p.tail[digits])) : (digits += 1) {}
        return .{ .search = util.parseUnsigned(u32, p.tail[0..digits]) orelse return null };
    }
    return null;
}

fn lastPage(alloc: Allocator, doc: *html.Document) Allocator.Error!?u32 {
    var max: ?u32 = null;
    for (try doc.select(alloc,".navigation .navi_pages > *")) |e| {
        const t = try e.textContent(alloc);
        if (util.parseUnsigned(u32, t)) |n| {
            if (max == null or n > max.?) max = n;
        }
    }
    return max;
}

fn foundCount(source: []const u8) ?u32 {
    const mark = "За Вашим запитом знайдено";
    const i = util.indexOf(source, mark) orelse return null;
    var rest = util.trimStart(source[i + mark.len ..]);
    var digits: usize = 0;
    while (digits < rest.len and std.ascii.isDigit(rest[digits])) : (digits += 1) {}
    return util.parseUnsigned(u32, rest[0..digits]);
}

fn siteNotice(alloc: Allocator, doc: *html.Document) Allocator.Error!?[]const u8 {
    const info = (try doc.selectFirst(alloc,".info_c")) orelse return null;
    const full = try info.textContent(alloc);
    var message = util.trim(full);
    if (util.startsWith(message, "Інформація")) message = util.trimStart(message["Інформація".len..]);
    return if (message.len == 0) null else @as(?[]const u8, try alloc.dupe(u8, message));
}

/// Жанри з меню «Аніме за жанром» у шапці сайту.
fn genres(alloc: Allocator, doc: *html.Document) Allocator.Error![]const types.Link {
    var out: std.ArrayList(types.Link) = .empty;
    for (try doc.select(alloc,".case a[href]")) |a| {
        const href = a.attr("href") orelse continue;
        const path = if (util.startsWith(href, BASE)) href[BASE.len..] else href;
        var slug = path;
        if (util.startsWith(slug, "/anime/")) slug = slug["/anime/".len..];
        if (util.endsWith(slug, "/")) slug = slug[0 .. slug.len - 1];
        if (slug.len == 0 or util.contains(slug, "/")) continue;
        const name = try a.textContent(alloc);
        if (name.len == 0) continue;
        const url = try absolute(alloc, path);
        var duplicate = false;
        for (out.items) |l| if (util.eql(l.url, url)) {
            duplicate = true;
        };
        if (!duplicate) try out.append(alloc, .{ .name = name, .url = url });
    }
    return out.toOwnedSlice(alloc);
}

/// Роки з меню «Аніме за роками» та зі сторінки (меню сайту відстає на рік-два).
fn years(alloc: Allocator, doc: *html.Document) Allocator.Error![]const types.Link {
    const mark = "/xfsearch/year/";
    var values: std.ArrayList(u32) = .empty;
    for (try doc.select(alloc,"a[href*='/xfsearch/year/']")) |a| {
        const href = a.attr("href") orelse continue;
        const i = util.indexOf(href, mark) orelse continue;
        const first = util.splitAny(href[i + mark.len ..], "/?#").head;
        if (util.parseUnsigned(u32, first)) |year| try values.append(alloc, year);
    }
    std.mem.sort(u32, values.items, {}, struct {
        fn lessThan(_: void, a: u32, b: u32) bool {
            return a > b;
        }
    }.lessThan);
    var out: std.ArrayList(types.Link) = .empty;
    var previous: ?u32 = null;
    for (values.items) |year| {
        if (previous == year) continue;
        previous = year;
        try out.append(alloc, .{
            .name = try util.fmt(alloc, "{d}", .{year}),
            .url = try util.fmt(alloc, "{s}{s}{d}/", .{ BASE, mark, year }),
        });
    }
    return out.toOwnedSlice(alloc);
}

/// Сторінка аніме: опис, поля та ключі для запиту списку серій.
pub fn parseDetails(alloc: Allocator, doc: *html.Document) Allocator.Error!types.Details {
    var title: []const u8 = "";
    var fields: []const types.Field = &.{};
    var description: []const u8 = "";
    if ((try doc.selectFirst(alloc,"article.story"))) |story| {
        const h2s = try html.selectWithin(alloc, story, "h2");
        if (h2s.len > 0) {
            const t = try h2s[0].ownText(alloc);
            if (t.len > 0) title = t;
        }
        for (try html.selectWithin(alloc, story, ".story_c_r")) |e| {
            const strongs = try html.selectWithin(alloc, e, "strong");
            if (strongs.len > 0) {
                fields = try infoFields(alloc, e);
                break;
            }
        }
        if (try firstText(alloc, story, ".story_c_text .my-text")) |t| {
            description = t;
        } else if (try firstText(alloc, story, ".story_c_text")) |t| {
            description = t;
        }
    }
    if (title.len == 0) {
        if (try doc.selectFirst(alloc,"meta[property='og:title']")) |meta| {
            if (meta.attr("content")) |content| title = try html.squash(alloc, content);
        }
    }
    const news_id: ?[]const u8 = if ((try doc.selectFirst(alloc,"#playlists-ajax"))) |block|
        (if (block.attr("data-news_id")) |v| try alloc.dupe(u8, v) else null)
    else
        null;
    const user_hash: ?[]const u8 = if (jsString(doc.source, "dle_login_hash")) |h| try alloc.dupe(u8, h) else null;
    return .{
        .title = title,
        .fields = fields,
        .description = description,
        .news_id = news_id,
        .user_hash = user_hash,
    };
}

/// Гість чи користувач — за `dle_group`; увійденому бере логін із посилання на профіль.
pub fn whoami(alloc: Allocator, doc: *const html.Document) Allocator.Error!types.Who {
    const group = jsNumber(doc.source, "dle_group");
    var who = types.Who{ .logged_in = group != null and group.? != 5 };
    if (who.logged_in) {
        if (try doc.selectFirst(alloc,"header a[href*='/user/']")) |link| {
            if (link.attr("href")) |href| {
                who.profile = try absolute(alloc, href);
                if (util.splitOnce(href, "/user/")) |p| {
                    const name = std.mem.trimEnd(u8, p.tail, "/");
                    if (name.len > 0) who.name = try util.percentDecode(alloc, name);
                }
            }
        }
    }
    return who;
}

/// Відповідь `/engine/ajax/playlists.php`: `{"success": true, "response": "<html>"}`.
pub fn parsePlaylistResponse(d: *diag.Diag, alloc: Allocator, body: []const u8) Error![]types.Group {
    const parsed = jsonx.parse(alloc, body) catch return d.set("незрозуміла відповідь сайту", .{});
    if (jsonx.boolean(jsonx.get(parsed.value, "success")) != true) {
        const message = jsonx.str(jsonx.get(parsed.value, "message")) orelse "сайт не віддав список серій";
        return d.set("{s}", .{message});
    }
    return parsePlaylistHtml(alloc, jsonx.str(jsonx.get(parsed.value, "response")) orelse "");
}

const Builder = struct {
    id: []const u8,
    path: []const []const u8,
    episodes: std.ArrayList(types.Episode) = .empty,
};

/// Дерево плеєра: `li[data-id="0_1_0"]` — назви рівнів, `li[data-file][data-id]` — серії.
pub fn parsePlaylistHtml(alloc: Allocator, html_text: []const u8) Allocator.Error![]types.Group {
    const doc = try html.Document.parse(alloc, html_text);
    var labels = std.StringHashMap([]const u8).init(alloc);
    for (try doc.select(alloc,".playlists-lists li[data-id]")) |li| {
        const id = li.attr("data-id") orelse continue;
        try labels.put(id, try li.textContent(alloc));
    }
    var groups: std.ArrayList(Builder) = .empty;
    outer: for (try doc.select(alloc,".playlists-videos li[data-file]")) |li| {
        const file = util.trim(li.attr("data-file") orelse continue);
        if (file.len == 0) continue;
        const id = li.attr("data-id") orelse continue;
        const episode = types.Episode{
            .title = try li.textContent(alloc),
            .url = try absolute(alloc, file),
        };
        for (groups.items) |*g| {
            if (util.eql(g.id, id)) {
                try g.episodes.append(alloc, episode);
                continue :outer;
            }
        }
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, id, '_');
        while (it.next()) |part| try parts.append(alloc, part);
        var path: std.ArrayList([]const u8) = .empty;
        var n: usize = 1;
        while (n <= parts.items.len) : (n += 1) {
            const prefix = try std.mem.join(alloc, "_", parts.items[0..n]);
            if (labels.get(prefix)) |label| try path.append(alloc, label);
        }
        var episodes: std.ArrayList(types.Episode) = .empty;
        try episodes.append(alloc, episode);
        try groups.append(alloc, .{
            .id = id,
            .path = try path.toOwnedSlice(alloc),
            .episodes = episodes,
        });
    }
    var out: std.ArrayList(types.Group) = .empty;
    for (groups.items) |*g| {
        try out.append(alloc, .{ .path = g.path, .episodes = try g.episodes.toOwnedSlice(alloc) });
    }
    return out.toOwnedSlice(alloc);
}

/// Черга «Назва: значення» між роздільниками.
const Pending = struct { name: []const u8, value: std.ArrayList(u8) };

/// Пари «Назва: значення» з блоків `<dt>`/`<strong>` … `<hr>`.
pub fn infoFields(alloc: Allocator, container: *html.Node) Allocator.Error![]const types.Field {
    var fields: std.ArrayList(types.Field) = .empty;
    var current: ?Pending = null;
    for (container.children.items) |node| {
        switch (node.kind) {
            .text => if (current != null) {
                try current.?.value.appendSlice(alloc, node.text);
            },
            .element => {
                const name = node.name;
                if (util.eql(name, "dt") or util.eql(name, "strong")) {
                    try flushField(alloc, &current, &fields);
                    const t = try node.textContent(alloc);
                    const label = util.trim(std.mem.trimEnd(u8, t, ":"));
                    current = .{ .name = label, .value = .empty };
                } else if (util.eql(name, "hr") or util.eql(name, "br") or util.eql(name, "div")) {
                    try flushField(alloc, &current, &fields);
                } else if (current != null) {
                    try current.?.value.appendSlice(alloc, try node.textContent(alloc));
                }
            },
            .root => {},
        }
    }
    try flushField(alloc, &current, &fields);
    return fields.toOwnedSlice(alloc);
}

fn flushField(
    alloc: Allocator,
    current: *?Pending,
    fields: *std.ArrayList(types.Field),
) Allocator.Error!void {
    const c = current.* orelse return;
    current.* = null;
    const value = try html.squash(alloc, c.value.items);
    if (c.name.len > 0 and value.len > 0) {
        try fields.append(alloc, .{ .name = c.name, .value = value });
    }
}

/// Значення JS-рядка `key = '…'` або `key: "…"` (без виділення пам'яті — живе в `src`).
pub fn jsString(src: []const u8, key: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (util.indexOf(src[from..], key)) |pos| {
        const start = from + pos;
        from = start + key.len;
        // Ключ має стояти сам: перед ним не ідентифікатор.
        if (start > 0) {
            const before = src[start - 1];
            const standalone = before < 0x80 and !(std.ascii.isAlphanumeric(before) or before == '_' or before == '.');
            if (!standalone) continue;
        }
        var rest = util.trimStart(src[from..]);
        if (util.startsWith(rest, "=") or util.startsWith(rest, ":")) {
            rest = util.trimStart(rest[1..]);
        } else continue;
        if (rest.len == 0) continue;
        const quote = rest[0];
        if (quote != '\'' and quote != '"') continue;
        const body = rest[1..];
        const end = util.indexOf(body, &[_]u8{quote}) orelse return null;
        return body[0..end];
    }
    return null;
}

/// Числова JS-змінна: `var dle_group = 5;`.
pub fn jsNumber(src: []const u8, key: []const u8) ?u8 {
    var from: usize = 0;
    while (util.indexOf(src[from..], key)) |pos| {
        const start = from + pos;
        from = start + key.len;
        if (start > 0) {
            const before = src[start - 1];
            const standalone = before < 0x80 and !(std.ascii.isAlphanumeric(before) or before == '_' or before == '.');
            if (!standalone) continue;
        }
        var rest = util.trimStart(src[from..]);
        if (util.startsWith(rest, "=")) {
            rest = util.trimStart(rest[1..]);
        } else continue;
        var digits: usize = 0;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) : (digits += 1) {}
        if (digits == 0) return null;
        return util.parseUnsigned(u8, rest[0..digits]);
    }
    return null;
}

const FixtureDoc = struct {
    arena: std.heap.ArenaAllocator,
    doc: html.Document,
};

fn parseFixture(gpa: Allocator, text: []const u8) Allocator.Error!FixtureDoc {
    // Розбір іде безпосередньо в арену; `Document` без власної арени — його можна
    // повертати зі стека, доки жива арена в цій структурі.
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const doc = try html.Document.parse(arena.allocator(), text);
    return .{ .arena = arena, .doc = doc };
}

const fixtures = @import("fixtures");

test "catalog cards and pagination" {
    var f = try parseFixture(std.testing.allocator, fixtures.catalog);
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const page = try parseListing(a, &f.doc);
    try std.testing.expectEqual(@as(usize, 11), page.cards.len);
    const card = page.cards[0];
    try std.testing.expectEqualStrings("Багряна маска", card.title);
    try std.testing.expectEqualStrings("https://anitube.in.ua/6153-bagryana-maska.html", card.url);
    try std.testing.expectEqualStrings("2026", card.field("Рік").?);
    try std.testing.expectEqualStrings("5 з ХХ (23 хв.)", card.field("Серій").?);
    try std.testing.expectEqualStrings("Бойовик, Сейнен, Фентезі", card.field("Категорія").?);
    try std.testing.expectEqualStrings("MrCrashFox, Iceblood", card.field("Переклад").?);
    try std.testing.expectEqualStrings("9.5/10 (13)", card.rating.?);
    try std.testing.expectEqualStrings("16+", card.age.?);
    try std.testing.expect(util.startsWith(card.added.?, "Додано 5 СУБ"));
    try std.testing.expect(util.startsWith(card.description, "Маска приносить лихо."));
    try std.testing.expectEqualStrings("https://anitube.in.ua/anime/page/3/", page.next.?.url);
    try std.testing.expectEqual(@as(?u32, 348), page.last_page);
    try std.testing.expect(page.found == null);
}

test "header menus" {
    var f = try parseFixture(std.testing.allocator, fixtures.catalog);
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const page = try parseListing(a, &f.doc);
    try std.testing.expectEqual(@as(usize, 41), page.genres.len);
    try std.testing.expectEqualStrings("Антиутопія", page.genres[0].name);
    try std.testing.expectEqualStrings("https://anitube.in.ua/anime/dystopia/", page.genres[0].url);
    try std.testing.expectEqualStrings("2026", page.years[0].name);
    try std.testing.expectEqualStrings("1979", page.years[page.years.len - 1].name);
    try std.testing.expectEqualStrings("https://anitube.in.ua/xfsearch/year/2026/", page.years[0].url);
}

test "search results page through list submit" {
    var f = try parseFixture(std.testing.allocator, fixtures.search);
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const page = try parseListing(a, &f.doc);
    try std.testing.expectEqual(@as(usize, 10), page.cards.len);
    try std.testing.expectEqualStrings("Наруто: Ураганні хроніки", page.cards[0].title);
    try std.testing.expectEqual(@as(?u32, 21), page.found);
    try std.testing.expectEqual(@as(u32, 2), page.next.?.search);
    try std.testing.expectEqual(@as(?u32, 3), page.last_page);
}

test "empty search has site notice" {
    var f = try parseFixture(std.testing.allocator, fixtures.search_empty);
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const page = try parseListing(a, &f.doc);
    try std.testing.expectEqual(@as(usize, 0), page.cards.len);
    try std.testing.expect(page.next == null);
    try std.testing.expect(util.startsWith(page.notice.?, "На жаль, пошук на сайті не дав жодних результатів"));
}

test "anime page details and keys" {
    var f = try parseFixture(std.testing.allocator, fixtures.anime);
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const details = try parseDetails(a, &f.doc);
    try std.testing.expectEqualStrings("Багряна маска", details.title);
    try std.testing.expectEqualStrings("6153", details.news_id.?);
    try std.testing.expectEqualStrings("9a0777513db08628daaa8ad9557c5acf7016f3ee", details.user_hash.?);
    try std.testing.expectEqualStrings("Бойовик, Сейнен, Фентезі", types.fieldValue(details.fields, "Жанр").?);
    try std.testing.expectEqualStrings("Tetsuaki Watanabe", types.fieldValue(details.fields, "Режисер").?);
    try std.testing.expectEqualStrings("5 з ХХ (23 хв.)", types.fieldValue(details.fields, "Серій").?);
    try std.testing.expect(util.startsWith(details.description, "Маска приносить лихо."));
}

test "guest pages report no user" {
    var f = try parseFixture(std.testing.allocator, fixtures.catalog);
    defer f.arena.deinit();
    const who = try whoami(f.arena.allocator(), &f.doc);
    try std.testing.expect(!who.logged_in);
    try std.testing.expect(who.name == null);
    // Посилання на /user/ у гостьовій сторінці — це його автор, а не увійдений.
    var guest = try parseFixture(std.testing.allocator, "var dle_group = 5; <header><a href='/user/Someone/'>хтось</a></header>");
    defer guest.arena.deinit();
    const g = try whoami(guest.arena.allocator(), &guest.doc);
    try std.testing.expect(!g.logged_in and g.name == null);
}

test "signed in page gives login and profile" {
    var f = try parseFixture(std.testing.allocator,
        \\<header><div class="header_login"><a href="/user/Lena+Zolotova/">Профіль</a></div></header>
        \\<script>var dle_group      = 4;</script>
    );
    defer f.arena.deinit();
    const who = try whoami(f.arena.allocator(), &f.doc);
    try std.testing.expect(who.logged_in);
    try std.testing.expectEqualStrings("Lena Zolotova", who.name.?);
    try std.testing.expectEqualStrings("https://anitube.in.ua/user/Lena+Zolotova/", who.profile.?);

    var ira = try parseFixture(std.testing.allocator,
        \\<header><a href="https://anitube.in.ua/user/%D0%86%D1%80%D0%B0/">Іра</a></header>
        \\var dle_group = 1;
    );
    defer ira.arena.deinit();
    try std.testing.expectEqualStrings("Іра", (try whoami(ira.arena.allocator(), &ira.doc)).name.?);

    // Логіна в шапці немає — усе одно увійдено.
    var plain = try parseFixture(std.testing.allocator, "var dle_group = 1;");
    defer plain.arena.deinit();
    const w = try whoami(plain.arena.allocator(), &plain.doc);
    try std.testing.expect(w.logged_in and w.name == null and w.profile == null);
}

test "playlist groups follow tree labels" {
    var f = try parseFixture(std.testing.allocator, fixtures.playlist);
    defer f.arena.deinit();
    var d = diag.Diag.init(f.arena.allocator());
    defer d.deinit();
    const groups = try parsePlaylistResponse(&d, f.arena.allocator(), fixtures.playlist);
    try std.testing.expectEqual(@as(usize, 11), groups.len);
    const first = groups[0];
    try std.testing.expectEqual(@as(usize, 3), first.path.len);
    try std.testing.expectEqualStrings("СУБТИТРИ", first.path[0]);
    try std.testing.expectEqualStrings("MrCrashFox", first.path[1]);
    try std.testing.expectEqualStrings("ПЛЕЄР ASHDI", first.path[2]);
    const label = try first.label(f.arena.allocator());
    try std.testing.expectEqualStrings("СУБТИТРИ · MrCrashFox · ASHDI", label);
    try std.testing.expectEqual(@as(usize, 5), first.episodes.len);
    try std.testing.expectEqualStrings("1 серія", first.episodes[0].title);
    try std.testing.expectEqualStrings("https://ashdi.vip/vod/294356", first.episodes[0].url);
    try std.testing.expect(first.playable());
    try std.testing.expectEqualStrings("MOON", groups[1].player());
    var counted: usize = 0;
    for (groups) |g| if (util.eql(g.path[0], "ОЗВУЧЕННЯ")) {
        counted += 1;
    };
    try std.testing.expectEqual(@as(usize, 6), counted);
}

test "playlist error message is reported" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var d = diag.Diag.init(arena.allocator());
    defer d.deinit();
    const result: Error![]const types.Group = parsePlaylistResponse(&d, arena.allocator(), "{\"success\":false,\"message\":\"Помилка 200\"}");
    try std.testing.expectError(error.Failed, result);
    try std.testing.expectEqualStrings("Помилка 200", d.message());
}

test "jsString skips non-string values and finds the later key" {
    try std.testing.expectEqualStrings(
        "https://example/video.mp4",
        jsString("var file = null; file: 'https://example/video.mp4';", "file").?,
    );
    try std.testing.expect(jsString("file = 42;", "file") == null);
}
