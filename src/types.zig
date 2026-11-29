//! Спільні типи: серії, варіанти серій, картки каталогу, пряме посилання на відео.
//! Усе живе в арені запиту, який їх створив.

const std = @import("std");
const util = @import("util.zig");
const hosts = @import("hosts.zig");

pub const BASE = "https://anitube.in.ua";
/// Домен сайту: лише його запити отримують cookies сесії.
pub const DOMAIN = "anitube.in.ua";
/// Firefox: деякі хостинги віддають відео лише браузерам.
pub const USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0";

/// Ім'я та значення cookie.
pub const Cookie = struct { name: []const u8, value: []const u8 };
const Allocator = std.mem.Allocator;

pub const Header = @import("http.zig").Header;

pub const Episode = struct {
    title: []const u8,
    /// Сторінка вбудованого плеєра (ashdi.vip, fenixplay.xyz, …).
    url: []const u8,
};

pub const Field = struct { name: []const u8, value: []const u8 };

/// Значення поля за початком назви («Рік» знаходить «Рік виходу аніме»).
pub fn fieldValue(fields: []const Field, prefix: []const u8) ?[]const u8 {
    for (fields) |f| if (util.startsWith(f.name, prefix)) return f.value;
    return null;
}

/// Серії одного варіанта: категорія → студія → плеєр.
pub const Group = struct {
    path: []const []const u8 = &.{},
    episodes: []const Episode = &.{},

    /// «СУБТИТРИ · MrCrashFox · ASHDI»
    pub fn label(self: Group, alloc: Allocator) Allocator.Error![]u8 {
        if (self.path.len == 0) return alloc.dupe(u8, "Серії");
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(alloc);
        for (self.path) |part| try parts.append(alloc, stripPlayer(part));
        return std.mem.join(alloc, " · ", parts.items);
    }

    /// Плеєр останнього рівня без «ПЛЕЄР ».
    pub fn player(self: Group) []const u8 {
        if (self.path.len == 0) return "";
        return stripPlayer(self.path[self.path.len - 1]);
    }

    /// Чи вміє програма дістати з цього плеєра пряме посилання для mpv.
    pub fn playable(self: Group) bool {
        return self.episodes.len > 0 and hosts.hostOf(self.episodes[0].url) != null;
    }

    /// Чому плеєр не працює, якщо його хостингу більше не існує.
    pub fn dead(self: Group) ?[]const u8 {
        if (self.episodes.len == 0) return null;
        return hosts.dead(self.episodes[0].url);
    }
};

fn stripPlayer(label: []const u8) []const u8 {
    const prefix = "ПЛЕЄР ";
    if (util.startsWith(label, prefix)) return label[prefix.len..];
    return label;
}

/// Пряме посилання на відео: заголовки й доріжки, без яких хостинг його не віддає.
pub const Stream = struct {
    url: []const u8,
    headers: []const Header = &.{},
    /// Окремі аудіодоріжки (PeerTube із розділеним звуком).
    audio: []const []const u8 = &.{},
    subtitles: []const []const u8 = &.{},
    /// На скільки мілісекунд пізніше показувати субтитри.
    subtitle_delay_ms: i64 = 0,
};

/// Аніме у списку: каталог, жанр, рік або пошук.
pub const Card = struct {
    title: []const u8 = "",
    url: []const u8 = "",
    age: ?[]const u8 = null,
    rating: ?[]const u8 = null,
    /// «Додано 5 СУБ / 4 ОЗВ (…)»: що з'явилося останнім.
    added: ?[]const u8 = null,
    fields: []const Field = &.{},
    description: []const u8 = "",

    pub fn field(self: Card, prefix: []const u8) ?[]const u8 {
        return fieldValue(self.fields, prefix);
    }
};

/// Повна сторінка аніме.
pub const Details = struct {
    title: []const u8 = "",
    fields: []const Field = &.{},
    description: []const u8 = "",
    /// `data-news_id` блоку плеєра; немає, якщо на сторінці немає серій.
    news_id: ?[]const u8 = null,
    /// `dle_login_hash`, без нього сайт не віддає список серій.
    user_hash: ?[]const u8 = null,
};

/// Посилання з назвою: жанр або рік.
pub const Link = struct { name: []const u8, url: []const u8 };

/// Наступна сторінка списку.
pub const NextPage = union(enum) {
    url: []const u8,
    /// Номер сторінки результатів пошуку (`search_start`).
    search: u32,
};

pub const ListingPage = struct {
    cards: []const Card = &.{},
    next: ?NextPage = null,
    last_page: ?u32 = null,
    /// Скільки всього знайдено (лише для пошуку).
    found: ?u32 = null,
    /// Повідомлення сайту, напр. «пошук не дав жодних результатів».
    notice: ?[]const u8 = null,
    genres: []const Link = &.{},
    years: []const Link = &.{},
    /// Сторінку відкрито зі сесією браузера (у гостей `dle_group` = 5).
    logged_in: bool = false,
};

/// Хто відкрив сторінку сайту.
pub const Who = struct {
    logged_in: bool = false,
    /// Логін і сторінка профілю з шапки, якщо сайт їх показує.
    name: ?[]const u8 = null,
    profile: ?[]const u8 = null,
};

test "group labels" {
    const a = std.testing.allocator;
    const path = [_][]const u8{ "СУБТИТРИ", "MrCrashFox", "ПЛЕЄР ASHDI" };
    const g: Group = .{ .path = &path, .episodes = &.{.{ .title = "1 серія", .url = "https://ashdi.vip/vod/294356" }} };
    const label = try g.label(a);
    defer a.free(label);
    try std.testing.expectEqualStrings("СУБТИТРИ · MrCrashFox · ASHDI", label);
    try std.testing.expectEqualStrings("ASHDI", g.player());
    try std.testing.expect(g.playable());
    const empty: Group = .{};
    try std.testing.expect(!empty.playable());
}
