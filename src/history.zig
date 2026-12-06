//! Історія перегляду: які серії яких аніме досмотрено й де зупинилися.
//! Зберігається між запусками, тож аніме відкривається на серії, на якій зупинилися.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const jsonx = @import("jsonx.zig");
const hosts = @import("hosts.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = diag.Error;

/// Скільки аніме тримається в історії: найновіші.
pub const LIMIT: usize = 200;
/// Найбільша правдоподібна позиція чи тривалість серії, с (~115 діб).
const MAX_SECONDS: f64 = 1e7;

/// Де зупинилися в серії.
pub const Resume = struct {
    title: []const u8 = "",
    url: []const u8 = "",
    /// Місце в серії (секунди) та її тривалість; `null`, коли серію не починали або досмотріли.
    position: ?f64 = null,
    duration: ?f64 = null,

    /// Та сама серія: за назвою, а якщо назви різні — за адресою.
    fn same(self: Resume, episode: types.Episode) bool {
        return util.eql(self.title, episode.title) or util.eql(self.url, episode.url);
    }
};

/// Аніме в історії. Володіє своїми рядками (виділені з `gpa` історії).
pub const Entry = struct {
    /// Сторінка аніме — ключ історії.
    url: []const u8,
    title: []const u8 = "",
    /// Коли останній раз почали дивитися (секунди Unix); за цим історія впорядкована.
    updated: u64 = 0,
    /// Варіант серій (озвучка → студія → плеєр), у якому дивилися.
    group: []const []const u8 = &.{},
    /// Скільки серій було у варіанті, коли дивилися.
    total: usize = 0,
    /// Серія, на якій зупинилися.
    at: Resume = .{},
    /// Назви досмотрених серій. Назва, а не адреса: адреса плеєра може змінитися,
    /// а «3 серія» — та сама в кожному плеєрі аніме.
    watched: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Entry, gpa: Allocator) void {
        gpa.free(self.url);
        gpa.free(self.title);
        for (self.group) |g| gpa.free(g);
        gpa.free(self.group);
        gpa.free(self.at.title);
        gpa.free(self.at.url);
        for (self.watched.items) |w| gpa.free(w);
        self.watched.deinit(gpa);
        self.at = .{};
    }

    pub fn isWatched(self: *const Entry, episode: types.Episode) bool {
        for (self.watched.items) |w| if (util.eql(w, episode.title)) return true;
        return false;
    }

    /// Серію розпочато, але не досмотрено.
    pub fn inProgress(self: *const Entry, episode: types.Episode) bool {
        return self.at.same(episode) and self.at.position != null;
    }

    /// Звідки почати серію: з місця, де зупинилися.
    pub fn resumePosition(self: *const Entry, episode: types.Episode) ?f64 {
        if (self.at.same(episode)) return self.at.position;
        return null;
    }

    /// Де продовжити перегляд: (варіант, серія). Серія, яку досмотріли, поступається наступній.
    pub fn resumeIn(self: *const Entry, groups: []const types.Group) ?struct { group: usize, episode: usize } {
        var group: ?usize = null;
        for (groups, 0..) |g, i| {
            if (g.path.len == self.group.len) {
                var same = true;
                for (g.path, self.group) |p, q| if (!util.eql(p, q)) {
                    same = false;
                };
                if (same) {
                    group = i;
                    break;
                }
            }
        }
        const g = group orelse return null;
        const episodes = groups[g].episodes;
        var index: ?usize = null;
        for (episodes, 0..) |e, i| if (self.at.same(e)) {
            index = i;
            break;
        };
        const i = index orelse return null;
        const done = self.at.position == null and self.isWatched(episodes[i]);
        if (done) {
            return .{ .group = g, .episode = @min(i + 1, episodes.len - 1) };
        }
        return .{ .group = g, .episode = i };
    }

    /// «зупинилися на «3 серія» · 12:34 / 23:50 · переглянуто 2 з 12» — для сторінки аніме.
    pub fn summary(self: *const Entry, alloc: Allocator) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        const w = &out.writer;
        var wrote = false;
        if (self.at.position) |position| {
            try util.print(w, "зупинилися на «{s}» · ", .{self.at.title});
            try clockWrite(w, position);
            if (self.at.duration) |duration| {
                try util.print(w, " / ", .{});
                try clockWrite(w, duration);
            }
            wrote = true;
        }
        const watched = self.watched.items.len;
        if (watched > 0) {
            if (wrote) try util.print(w, " · ", .{});
            switch (self.total) {
                0 => try util.print(w, "переглянуто {d}", .{watched}),
                else => try util.print(w, "переглянуто {d} з {d}", .{ watched, self.total }),
            }
            wrote = true;
        }
        return out.toOwnedSlice();
    }

    /// «▶ 3 серія · 12:34» — де зупинилися; «✓ 2 з 12» — скільки досмотрено — для списків.
    pub fn progress(self: *const Entry, alloc: Allocator) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        const w = &out.writer;
        if (self.at.position) |position| {
            try util.print(w, "▶ {s} · ", .{self.at.title});
            try clockWrite(w, position);
            return out.toOwnedSlice();
        }
        const watched = self.watched.items.len;
        if (watched == 0) {
            try util.print(w, "▶ {s}", .{self.at.title});
        } else if (self.total == 0) {
            try util.print(w, "✓ {d}", .{watched});
        } else {
            try util.print(w, "✓ {d} з {d}", .{ watched, self.total });
        }
        return out.toOwnedSlice();
    }
};

/// Історія всіх аніме, найновіші першими. Володіє записами.
pub const History = struct {
    gpa: Allocator,
    io: Io = undefined,
    entries: std.ArrayList(Entry) = .empty,
    path: ?[]u8 = null,
    /// Є зміни, яких ще немає в файлі.
    dirty: bool = false,

    pub fn load(gpa: Allocator, io: Io) Allocator.Error!History {
        const path = (try historyPath(gpa)) orelse return .{ .gpa = gpa, .io = io };
        defer gpa.free(path);
        return openPath(gpa, io, path);
    }

    /// Історія з конкретного файла (для тестів).
    pub fn openPath(gpa: Allocator, io: Io, path: []const u8) Allocator.Error!History {
        var self = History{ .gpa = gpa, .io = io };
        errdefer self.deinit();
        self.path = try gpa.dupe(u8, path);
        if (readText(gpa, io, path)) |text| {
            defer gpa.free(text);
            self.entries = decode(gpa, text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Corrupt => blk: {
                    // Зіпсований файл не затираємо наступним збереженням — відкладаємо вбік.
                    const aside = try util.fmt(gpa, "{s}.bad", .{path});
                    defer gpa.free(aside);
                    const cwd = std.Io.Dir.cwd();
                    cwd.rename(path, cwd, aside, io) catch {};
                    break :blk .empty;
                },
            };
        } else |_| {}
        return self;
    }

    pub fn deinit(self: *History) void {
        for (self.entries.items) |*e| e.deinit(self.gpa);
        self.entries.deinit(self.gpa);
        if (self.path) |p| self.gpa.free(p);
        self.* = undefined;
    }

    pub fn get(self: *History, anime_url: []const u8) ?*Entry {
        for (self.entries.items) |*e| if (util.eql(e.url, anime_url)) return e;
        return null;
    }

    pub fn items(self: *const History) []const Entry {
        return self.entries.items;
    }

    /// Почали дивитися серію: аніме стає найновішим в історії, точка продовження — ця серія.
    /// Якщо це та сама серія, що й раніше, збережене місце в ній лишається.
    pub fn started(
        self: *History,
        anime_url: []const u8,
        title: []const u8,
        group_path: []const []const u8,
        episode: types.Episode,
        total: usize,
    ) Allocator.Error!void {
        var index: ?usize = null;
        for (self.entries.items, 0..) |*e, i| if (util.eql(e.url, anime_url)) {
            index = i;
            break;
        };
        const i = index orelse blk: {
            try self.entries.append(self.gpa, .{ .url = try self.gpa.dupe(u8, anime_url) });
            break :blk self.entries.items.len - 1;
        };
        if (i != 0) {
            const entry = self.entries.orderedRemove(i);
            try self.entries.insert(self.gpa, 0, entry);
        }
        if (self.entries.items.len > LIMIT) {
            var old = self.entries.pop().?;
            old.deinit(self.gpa);
        }
        const e = &self.entries.items[0];
        const new_title = try util.dupe(self.gpa, title);
        self.gpa.free(e.title);
        e.title = new_title;
        e.updated = unixTime(self.io);
        const new_group = try dupeStrings(self.gpa, group_path);
        for (e.group) |g| self.gpa.free(g);
        self.gpa.free(e.group);
        e.group = new_group;
        e.total = total;
        if (e.at.same(episode)) {
            // Та сама серія: назва з адресою оновлюються, а збережене місце лишається —
            // коли знову відкриють цю серію, відтворення почнеться з того самого місця.
            const new_resume_title = try util.dupe(self.gpa, episode.title);
            self.gpa.free(e.at.title);
            e.at.title = new_resume_title;
            const new_resume_url = try util.dupe(self.gpa, episode.url);
            self.gpa.free(e.at.url);
            e.at.url = new_resume_url;
        } else {
            self.gpa.free(e.at.title);
            self.gpa.free(e.at.url);
            e.at = .{
                .title = try util.dupe(self.gpa, episode.title),
                .url = try util.dupe(self.gpa, episode.url),
            };
        }
        self.dirty = true;
    }

    /// Оновлює місце в серії, на якій зупинилися.
    pub fn updatePosition(
        self: *History,
        anime_url: []const u8,
        episode: types.Episode,
        position: ?f64,
        duration: ?f64,
    ) void {
        const entry = self.get(anime_url) orelse return;
        if (!entry.at.same(episode)) return;
        const at = &entry.at;
        var changed = false;
        if (position) |p| {
            if (at.position == null or at.position.? != p) {
                at.position = p;
                changed = true;
            }
        }
        if (duration) |d| {
            if (at.duration == null or at.duration.? != d) {
                at.duration = d;
                changed = true;
            }
        }
        self.dirty = self.dirty or changed;
    }

    /// Серію досмотрено: позначається переглянутою, а збережене місце в ній забувається.
    pub fn finished(self: *History, anime_url: []const u8, title: []const u8) void {
        const entry = self.get(anime_url) orelse return;
        var duplicate = false;
        for (entry.watched.items) |w| if (util.eql(w, title)) {
            duplicate = true;
        };
        if (!duplicate) {
            const copy = util.dupe(self.gpa, title) catch return;
            entry.watched.append(self.gpa, copy) catch {
                self.gpa.free(copy);
                return;
            };
        }
        if (util.eql(entry.at.title, title)) {
            entry.at.position = null;
            entry.at.duration = null;
        }
        self.dirty = true;
    }

    /// Вилучає аніме з історії разом із позначками серій.
    pub fn remove(self: *History, index: usize) ?Entry {
        if (index >= self.entries.items.len) return null;
        const entry = self.entries.orderedRemove(index);
        self.dirty = true;
        return entry;
    }

    /// Записує історію на диск, якщо вона змінилася.
    pub fn save(self: *History, io: Io) Error!void {
        if (!self.dirty) return;
        const path = self.path orelse return error.Failed;
        var text: std.Io.Writer.Allocating = .init(self.gpa);
        defer text.deinit();
        try encode(self.gpa, &text.writer, self.entries.items);
        writeJsonFile(self.gpa, io, path, text.written()) catch return error.Failed;
        self.dirty = false;
    }
};

fn encode(gpa: Allocator, w: *std.Io.Writer, entries: []const Entry) Allocator.Error!void {
    try util.print(w, "{{\"anime\":[", .{});
    for (entries, 0..) |e, i| {
        if (i > 0) try util.print(w, ",", .{});
        try util.print(w, "{{\"url\":", .{});
        try writeJsonString(gpa, w, e.url);
        try util.print(w, ",\"title\":", .{});
        try writeJsonString(gpa, w, e.title);
        try util.print(w, ",\"updated\":{d},\"total\":{d},\"group\":[", .{ e.updated, e.total });
        for (e.group, 0..) |g, gi| {
            if (gi > 0) try util.print(w, ",", .{});
            try writeJsonString(gpa, w, g);
        }
        try util.print(w, "],\"resume\":{{\"title\":", .{});
        try writeJsonString(gpa, w, e.at.title);
        try util.print(w, ",\"url\":", .{});
        try writeJsonString(gpa, w, e.at.url);
        try util.print(w, ",\"position\":", .{});
        try writeOptionalNumber(w, e.at.position);
        try util.print(w, ",\"duration\":", .{});
        try writeOptionalNumber(w, e.at.duration);
        try util.print(w, "}},\"watched\":[", .{});
        for (e.watched.items, 0..) |title, wi| {
            if (wi > 0) try util.print(w, ",", .{});
            try writeJsonString(gpa, w, title);
        }
        try util.print(w, "]}}", .{});
    }
    try util.print(w, "]}}", .{});
}

fn writeOptionalNumber(w: *std.Io.Writer, value: ?f64) Allocator.Error!void {
    if (value) |v| {
        try util.print(w, "{d}", .{v});
    } else {
        try util.print(w, "null", .{});
    }
}

/// Записи з пошкодженими полями пропускаються: решта історії лишається.
/// Володіє записами; зайві (за межами LIMIT) звільняє сам.
fn decode(gpa: Allocator, text: []const u8) (Allocator.Error || error{Corrupt})!std.ArrayList(Entry) {
    const parsed = jsonx.parse(gpa, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Corrupt,
    };
    defer parsed.deinit();
    const value = parsed.value;
    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |*e| e.deinit(gpa);
        entries.deinit(gpa);
    }
    for (jsonx.array(jsonx.get(value, "anime"))) |item| {
        const url = jsonx.str(jsonx.get(item, "url")) orelse continue;
        if (url.len == 0) continue;
        const resume_value = jsonx.get(item, "resume");
        const resume_title = jsonx.str(jsonx.get(resume_value, "title")) orelse continue;
        const stored_title = jsonx.str(jsonx.get(item, "title")) orelse "";
        var entry: Entry = .{
            .url = try gpa.dupe(u8, url),
        };
        errdefer entry.deinit(gpa);
        entry.title = try gpa.dupe(u8, if (stored_title.len > 0) stored_title else url);
        entry.updated = jsonx.uint(jsonx.get(item, "updated")) orelse 0;
        entry.total = jsonx.uint(jsonx.get(item, "total")) orelse 0;
        entry.at.title = try gpa.dupe(u8, resume_title);
        entry.at.url = try gpa.dupe(u8, jsonx.str(jsonx.get(resume_value, "url")) orelse "");
        entry.at.position = finite(jsonx.float(jsonx.get(resume_value, "position")));
        entry.at.duration = finite(jsonx.float(jsonx.get(resume_value, "duration")));
        var group: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (group.items) |g| gpa.free(g);
            group.deinit(gpa);
        }
        for (jsonx.array(jsonx.get(item, "group"))) |g| {
            if (jsonx.str(g)) |s| try group.append(gpa, try gpa.dupe(u8, s));
        }
        entry.group = try group.toOwnedSlice(gpa);
        for (jsonx.array(jsonx.get(item, "watched"))) |w| {
            if (jsonx.str(w)) |title| try entry.watched.append(gpa, try gpa.dupe(u8, title));
        }
        try entries.append(gpa, entry);
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return a.updated > b.updated;
        }
    }.lessThan);
    // Записи, що не влізли в ліміт, звільняються.
    while (entries.items.len > LIMIT) {
        var old = entries.pop().?;
        old.deinit(gpa);
    }
    return entries;
}

fn finite(value: ?f64) ?f64 {
    const f = value orelse return null;
    // Більше за MAX_SECONDS — зіпсоване значення: перетворення на цілі секунди було б UB.
    if (!std.math.isFinite(f) or f < 0 or f > MAX_SECONDS) return null;
    return f;
}

fn readText(gpa: Allocator, io: Io, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(8 << 20));
}

fn writeJsonFile(gpa: Allocator, io: Io, path: []const u8, bytes: []const u8) !void {
    // Своє ім'я тимчасового файла: два запущені екземпляри не пишуть в один.
    var nonce: [4]u8 = undefined;
    Io.random(io, &nonce);
    const temporary = try util.fmt(gpa, "{s}.{x}.tmp", .{ path, std.mem.readInt(u32, &nonce, .little) });
    defer gpa.free(temporary);
    const dir = std.Io.Dir.cwd();
    // Тека могла ще не існувати (перший запуск).
    if (std.fs.path.dirname(temporary)) |parent| {
        dir.createDirPath(io, parent) catch {};
    }
    {
        var file = try dir.createFile(io, temporary, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        // На диск до перейменування: збій живлення не лишить порожньої історії.
        try file.sync(io);
    }
    try dir.rename(temporary, dir, path, io);
}

fn dupeStrings(gpa: Allocator, strings: []const []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |s| gpa.free(s);
        out.deinit(gpa);
    }
    for (strings) |s| try out.append(gpa, try gpa.dupe(u8, s));
    return out.toOwnedSlice(gpa);
}

/// `~/.config/anitube-tui/history.json` (у Windows — `%APPDATA%\anitube-tui\history.json`).
fn historyPath(gpa: Allocator) Allocator.Error!?[]u8 {
    const auth = @import("auth.zig");
    const dir = (try auth.configDir(gpa)) orelse return null;
    defer gpa.free(dir);
    const separator: []const u8 = if (builtin.os.tag == .windows) "\\" else "/";
    return @as(?[]u8, try util.fmt(gpa, "{s}{s}history.json", .{ dir, separator }));
}

fn unixTime(io: Io) u64 {
    const now = Io.Timestamp.now(io, .real);
    if (now.nanoseconds <= 0) return 0;
    return @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_s));
}

/// Так само пише час одразу в записувач — без тимчасових рядків.
fn clockWrite(w: *std.Io.Writer, seconds: f64) Allocator.Error!void {
    const total: u64 = if (seconds > 0) @intFromFloat(@round(seconds)) else 0;
    const hours = total / 3600;
    const minutes = total / 60 % 60;
    const secs = total % 60;
    if (hours == 0) {
        try util.print(w, "{d:0>2}:{d:0>2}", .{ minutes, secs });
    } else {
        try util.print(w, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs });
    }
}

/// `12.4` → «00:12», `754.0` → «12:34», `3723.0` → «1:02:03».
pub fn clock(alloc: Allocator, seconds: f64) Allocator.Error![]const u8 {
    const total: u64 = if (seconds > 0) @intFromFloat(@round(seconds)) else 0;
    const hours = total / 3600;
    const minutes = total / 60 % 60;
    const secs = total % 60;
    if (hours == 0) {
        return util.fmt(alloc, "{d:0>2}:{d:0>2}", .{ minutes, secs });
    }
    return util.fmt(alloc, "{d}:{d:0>2}:{d:0>2}", .{ hours, minutes, secs });
}

fn writeJsonString(gpa: Allocator, w: *std.Io.Writer, s: []const u8) Allocator.Error!void {
    const quoted = try jsonx.quote(gpa, s);
    defer gpa.free(quoted);
    try util.writeAll(w, quoted);
}

const fixtures = struct {};

test "history survives a file round trip" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const groups = [_]types.Group{
        .{ .path = &.{ "ОЗВУЧЕННЯ", "Glass Moon", "ПЛЕЄР ASHDI" }, .episodes = &.{
            .{ .title = "1 серія", .url = "https://ashdi.vip/vod/1" },
            .{ .title = "2 серія", .url = "https://ashdi.vip/vod/2" },
            .{ .title = "3 серія", .url = "https://ashdi.vip/vod/3" },
        } },
        .{ .path = &.{ "ОЗВУЧЕННЯ", "Glass Moon", "ПЛЕЄР MOON" }, .episodes = &.{
            .{ .title = "1 серія", .url = "https://moonanime.net/1" },
            .{ .title = "2 серія", .url = "https://moonanime.net/2" },
        } },
    };
    const path = try util.fmt(a, "/tmp/anitube-zig-history-{d}.json", .{std.Thread.getCurrentId()});
    defer a.free(path);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    var history = History{ .gpa = a, .io = std.testing.io, .path = try util.dupe(a, path) };
    defer history.deinit();
    try history.started(
        "https://anitube.in.ua/6153-bagryana-maska.html",
        "Багряна маска",
        groups[0].path,
        groups[0].episodes[0],
        3,
    );
    history.updatePosition("https://anitube.in.ua/6153-bagryana-maska.html", groups[0].episodes[0], 600, 1400);
    try history.started("https://anitube.in.ua/2.html", "Інше", groups[1].path, groups[1].episodes[0], 2);
    history.finished("https://anitube.in.ua/2.html", "1 серія");
    try history.save(std.testing.io);

    var loaded = try History.openPath(a, std.testing.io, path);
    defer loaded.deinit();
    try std.testing.expectEqual(history.entries.items.len, loaded.entries.items.len);
    const titles: [2][]const u8 = .{ loaded.entries.items[0].title, loaded.entries.items[1].title };
    try std.testing.expectEqualStrings("Інше", titles[0]);
    try std.testing.expectEqualStrings("Багряна маска", titles[1]);
    const entry = loaded.get("https://anitube.in.ua/6153-bagryana-maska.html").?;
    try std.testing.expectEqual(@as(?f64, 600), entry.at.position);
    try std.testing.expectEqual(@as(usize, 3), entry.group.len);
    try std.testing.expect(loaded.get("https://anitube.in.ua/2.html").?.isWatched(groups[1].episodes[0]));

    // Та сама серія знову — місце в ній лишається; інша — точка продовження переноситься.
    try loaded.started("https://anitube.in.ua/6153-bagryana-maska.html", "Багряна маска", groups[0].path, groups[0].episodes[0], 3);
    try std.testing.expectEqual(@as(?f64, 600), loaded.get("https://anitube.in.ua/6153-bagryana-maska.html").?.at.position);
    try loaded.started("https://anitube.in.ua/6153-bagryana-maska.html", "Багряна маска", groups[0].path, groups[0].episodes[2], 3);
    const again = loaded.get("https://anitube.in.ua/6153-bagryana-maska.html").?;
    try std.testing.expectEqualStrings("3 серія", again.at.title);
    try std.testing.expect(again.at.position == null);
    try std.testing.expectEqualStrings("", try again.summary(a));

    var removed = loaded.remove(1);
    try std.testing.expectEqualStrings("Інше", removed.?.title);
    try std.testing.expectEqual(@as(usize, 1), loaded.entries.items.len);
    removed.?.deinit(a);
}

test "resume continues after the finished episode" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const groups = [_]types.Group{
        .{ .path = &.{ "ОЗВУЧЕННЯ", "Glass Moon", "ПЛЕЄР ASHDI" }, .episodes = &.{
            .{ .title = "1 серія", .url = "https://ashdi.vip/vod/1" },
            .{ .title = "2 серія", .url = "https://ashdi.vip/vod/2" },
            .{ .title = "3 серія", .url = "https://ashdi.vip/vod/3" },
        } },
        .{ .path = &.{ "ОЗВУЧЕННЯ", "Glass Moon", "ПЛЕЄР MOON" }, .episodes = &.{
            .{ .title = "1 серія", .url = "https://moonanime.net/1" },
            .{ .title = "2 серія", .url = "https://moonanime.net/2" },
        } },
    };
    const anime = "https://anitube.in.ua/a.html";
    var history = History{ .gpa = a, .io = std.testing.io };
    defer history.deinit();
    try history.started(anime, "А", groups[0].path, groups[0].episodes[1], 3);
    try std.testing.expectEqual(@as(usize, 1), history.get(anime).?.resumeIn(&groups).?.episode);
    try std.testing.expectEqualStrings("▶ 2 серія", try history.get(anime).?.progress(alloc));

    // Зупинилися посередині серії — відкриється вона сама, з того самого місця.
    history.updatePosition(anime, groups[0].episodes[1], 754.4, 1430);
    const entry = history.get(anime).?;
    try std.testing.expect(entry.inProgress(groups[0].episodes[1]));
    try std.testing.expectEqual(@as(?f64, 754.4), entry.resumePosition(groups[0].episodes[1]));
    try std.testing.expect(entry.resumePosition(groups[0].episodes[0]) == null);
    try std.testing.expectEqualStrings("▶ 2 серія · 12:34", try entry.progress(alloc));
    try std.testing.expectEqualStrings("зупинилися на «2 серія» · 12:34 / 23:50", try entry.summary(alloc));

    // Досмотрена — наступного разу відкриється наступна серія, а позначка лишається.
    history.finished(anime, "2 серія");
    const entry2 = history.get(anime).?;
    try std.testing.expectEqual(@as(usize, 2), entry2.resumeIn(&groups).?.episode);
    try std.testing.expect(!entry2.inProgress(groups[0].episodes[1]));
    try std.testing.expect(entry2.resumePosition(groups[0].episodes[1]) == null);
    try std.testing.expect(entry2.isWatched(groups[0].episodes[1]));
    try std.testing.expectEqualStrings("переглянуто 1 з 3", try entry2.summary(alloc));
    try std.testing.expectEqualStrings("✓ 1 з 3", try entry2.progress(alloc));

    // Остання серія досмотрена — далі серій немає, вибір лишається на ній.
    history.finished(anime, "3 серія");
    const entry3 = history.get(anime).?;
    try std.testing.expectEqual(@as(usize, 2), entry3.resumeIn(&groups).?.episode);
    try std.testing.expectEqualStrings("✓ 2 з 3", try entry3.progress(alloc));

    // Ті самі серії в іншому плеєрі: назви збігаються, тож позначки діють і там,
    // а варіанта, у якому дивилися, у списку вже немає.
    try std.testing.expect(entry3.isWatched(groups[1].episodes[1]));
    try std.testing.expect(entry3.resumeIn(groups[1..]) == null);
}

test "broken files keep the readable entries" {
    const a = std.testing.allocator;
    // Не JSON узагалі: openPath відкладе такий файл убік, а не затре наступним збереженням.
    try std.testing.expectError(error.Corrupt, decode(a, "not json"));

    var entries = try decode(a, "{\"anime\":[" ++
        "{\"url\":\"https://x/1\",\"title\":\"Старе\",\"updated\":5,\"group\":[\"G\"],\"total\":2," ++
        "\"resume\":{\"title\":\"1 серія\",\"url\":\"u\",\"position\":12.4,\"duration\":-1},\"watched\":[\"1 серія\"]}," ++
        "{\"url\":\"https://x/2\",\"title\":\"Новіше\",\"updated\":9,\"resume\":{\"url\":\"без назви\"}}," ++
        "{\"url\":\"https://x/3\",\"title\":\"Найновіше\",\"updated\":9,\"resume\":{\"title\":\"4 серія\",\"url\":\"v\"},\"watched\":\"не список\"}," ++
        "{\"title\":\"без адреси\"}]}");
    defer {
        for (entries.items) |*e| e.deinit(a);
        entries.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 2), entries.items.len);
    try std.testing.expectEqualStrings("Найновіше", entries.items[0].title);
    const old = &entries.items[1];
    try std.testing.expectEqual(@as(?f64, 12.4), old.at.position);
    try std.testing.expect(old.at.duration == null);
    const summary = try old.summary(a);
    defer a.free(summary);
    try std.testing.expectEqualStrings(
        "зупинилися на «1 серія» · 00:12 · переглянуто 1 з 2",
        summary,
    );
}
