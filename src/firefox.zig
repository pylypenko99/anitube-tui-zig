//! Профіль Firefox користувача: звідси береться вже наявний вхід на сайт.
//!
//! Firefox тримає cookies у SQLite-базі профілю відкритим текстом. Поки браузер працює,
//! база замкнена, тож читається її копія — разом із WAL-журналом, де ще лише свіжі записи.

const std = @import("std");
const builtin = @import("builtin");
const diag = @import("diag.zig");
const sqlite = @import("sqlite.zig");
const types = @import("types.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const mem = std.mem;
const native_os = builtin.os.tag;

/// Тека профілю Firefox: `…/8r34mwlf.default-release`.
pub const Profile = struct {
    dir: []const u8,

    /// (час зміни, розмір) файла.
    pub const State = struct { mtime: i128, size: u64 };

    /// Слід cookies у профілі: змінюється, щойно браузер щось записав.
    pub const Stamp = struct { db: State, wal: ?State };

    /// Слід cookies цього профілю; без бази сліда немає.
    pub fn stamp(self: Profile, gpa: Allocator, io: std.Io) ?Stamp {
        const db_path = std.Io.Dir.path.join(gpa, &.{ self.dir, "cookies.sqlite" }) catch return null;
        defer gpa.free(db_path);
        const db = state(io, db_path) orelse return null;
        const wal_path = std.Io.Dir.path.join(gpa, &.{ self.dir, "cookies.sqlite-wal" }) catch return null;
        defer gpa.free(wal_path);
        return .{ .db = db, .wal = state(io, wal_path) };
    }

    /// Cookies домену `domain`, сортовані за ім'ям; пояснення невдачі — у `d`.
    pub fn cookies(
        self: Profile,
        d: *diag.Diag,
        gpa: Allocator,
        io: std.Io,
        domain: []const u8,
    ) diag.Error![]types.Cookie {
        var copy = try Copy.new(d, gpa, io, self.dir);
        defer copy.deinit(io);

        var db = sqlite.open(gpa, io, std.Io.Dir.cwd(), copy.db, copy.wal) catch |err|
            return d.set("не вдалося прочитати cookies Firefox: {s}", .{@errorName(err)});
        defer db.deinit();

        const rows = try db.rows(d, gpa, "moz_cookies", &.{ "name", "value", "host", "originAttributes" });
        defer {
            for (rows) |row| {
                for (row) |cell| if (cell) |bytes| gpa.free(bytes);
                gpa.free(row);
            }
            gpa.free(rows);
        }

        var found: std.ArrayList(types.Cookie) = .empty;
        errdefer {
            for (found.items) |cookie| {
                gpa.free(cookie.name);
                gpa.free(cookie.value);
            }
            found.deinit(gpa);
        }
        for (rows) |row| {
            const name = row[0] orelse continue;
            const value = row[1] orelse continue; // без значення cookie не потрібен
            const host = row[2] orelse continue;
            if (!mem.eql(u8, mem.trimStart(u8, host, "."), domain)) continue;
            // Лише звичайний контекст: у контейнерів і розділених сайтів — інші сесії.
            if (row[3]) |attributes| {
                if (attributes.len > 0) continue;
            }
            if (irrelevant(name)) continue;
            try found.append(gpa, .{
                .name = try gpa.dupe(u8, name),
                .value = try gpa.dupe(u8, value),
            });
        }
        mem.sort(types.Cookie, found.items, {}, lessCookie);
        return found.toOwnedSlice(gpa);
    }
};

/// Cookie-сміття аналітики, яке сесії не потрібне (колишнє `Session::irrelevant`).
pub fn irrelevant(name: []const u8) bool {
    return util.startsWith(name, "_ga") or util.eql(name, "_gid") or
        util.startsWith(name, "__cf") or util.startsWith(name, "cf_");
}

fn lessCookie(_: void, a: types.Cookie, b: types.Cookie) bool {
    return switch (mem.order(u8, a.name, b.name)) {
        .lt => true,
        .eq => mem.order(u8, a.value, b.value) == .lt,
        .gt => false,
    };
}

/// Профіль, яким користувалися найостанніше, — у нього найсвіжіша база cookies.
pub fn find(gpa: Allocator, io: std.Io) ?Profile {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const env = readEnv(a, io) catch return null;
    const root_list = roots(a, env) catch return null;
    var profiles: std.ArrayList(Profile) = .empty;
    for (root_list) |root| {
        const ini_path = std.Io.Dir.path.join(a, &.{ root, "profiles.ini" }) catch return null;
        const ini = readSmallFile(io, ini_path, a) catch continue;
        const dirs = paths(a, ini, root) catch continue;
        for (dirs) |dir| profiles.append(a, .{ .dir = dir }) catch return null;
    }
    // Тека профілю копіюється з gpa: арену з кандидатами після цього звільнено.
    const found = newest(gpa, io, profiles.items) orelse return null;
    const dir = gpa.dupe(u8, found.dir) catch return null;
    return .{ .dir = dir };
}

/// Змінні оточення, потрібні для пошуку профілів.
pub const Env = struct {
    home: ?[]const u8 = null,
    appdata: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
};

/// Найсвіжіший за базою cookies; профілі без бази не беруться.
pub fn newest(gpa: Allocator, io: std.Io, profiles: []const Profile) ?Profile {
    var best: ?Profile = null;
    var best_time: i128 = std.math.minInt(i128);
    for (profiles) |profile| {
        const db_path = std.Io.Dir.path.join(gpa, &.{ profile.dir, "cookies.sqlite" }) catch continue;
        defer gpa.free(db_path);
        const s = state(io, db_path) orelse continue;
        if (s.mtime >= best_time) {
            best_time = s.mtime;
            best = profile;
        }
    }
    return best;
}

/// (час зміни, розмір) файла; файла немає — сліда немає.
fn state(io: std.Io, path: []const u8) ?Profile.State {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .mtime = st.mtime.nanoseconds, .size = st.size };
}

/// Де Firefox тримає `profiles.ini`.
fn roots(alloc: Allocator, env: Env) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }
    if (native_os == .windows) {
        if (nonEmpty(env.appdata)) |appdata| {
            try list.append(alloc, try std.Io.Dir.path.join(alloc, &.{ appdata, "Mozilla\\Firefox" }));
        }
    } else if (nonEmpty(env.home)) |home| {
        // Звичайна збірка, flatpak, snap — і нові збірки, що тримають профілі за XDG.
        for ([_][]const u8{
            ".mozilla/firefox",
            ".var/app/org.mozilla.firefox/.mozilla/firefox",
            "snap/firefox/common/.mozilla/firefox",
            ".config/mozilla/firefox",
        }) |sub| try list.append(alloc, try std.Io.Dir.path.join(alloc, &.{ home, sub }));
        // XDG_CONFIG_HOME не витісняє стандартну теку, а додається до неї.
        if (nonEmpty(env.xdg_config_home)) |config| {
            try list.append(alloc, try std.Io.Dir.path.join(alloc, &.{ config, "mozilla/firefox" }));
        }
    }
    return list.toOwnedSlice(alloc);
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

/// Змінні оточення процесу: Linux читає `/proc/self/environ`, Windows — блок PEB.
fn readEnv(alloc: Allocator, io: std.Io) Allocator.Error!Env {
    switch (native_os) {
        .linux => {
            var file = std.Io.Dir.cwd().openFile(io, "/proc/self/environ", .{}) catch return .{};
            defer file.close(io);
            var reader = file.reader(io, &.{});
            const bytes = reader.interface.allocRemaining(alloc, .limited(1 << 20)) catch return .{};
            defer alloc.free(bytes);
            var env: Env = .{};
            var entries = mem.splitScalar(u8, bytes, 0);
            while (entries.next()) |entry| {
                const pair = util.splitOnce(entry, "=") orelse continue;
                if (mem.eql(u8, pair.head, "HOME")) env.home = try alloc.dupe(u8, pair.tail);
                if (mem.eql(u8, pair.head, "XDG_CONFIG_HOME")) env.xdg_config_home = try alloc.dupe(u8, pair.tail);
            }
            return env;
        },
        .windows => {
            var env: Env = .{};
            var entries = std.os.windows.peb().ProcessParameters.Environment;
            while (entries[0] != 0) {
                const wide = mem.sliceTo(entries, 0);
                entries += wide.len + 1;
                const entry = std.unicode.utf16LeToUtf8Alloc(alloc, wide) catch continue;
                defer alloc.free(entry);
                const pair = util.splitOnce(entry, "=") orelse continue;
                if (util.eqlIgnoreCase(pair.head, "APPDATA")) env.appdata = try alloc.dupe(u8, pair.tail);
            }
            return env;
        },
        else => return .{},
    }
}

/// Профілі з `profiles.ini`: секції `[ProfileN]`, у кожної `Path=` — відносно самого ini
/// (`IsRelative=1`) або абсолютний.
pub fn paths(alloc: Allocator, ini: []const u8, root: []const u8) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }
    var sections = mem.splitScalar(u8, ini, '[');
    while (sections.next()) |section| {
        const close = mem.indexOfScalar(u8, section, ']') orelse continue;
        if (!util.startsWith(util.trim(section[0..close]), "Profile")) continue;
        const body = section[close + 1 ..];
        const path = field(body, "Path") orelse continue;
        const absolute = util.eql(field(body, "IsRelative") orelse "1", "0");
        const joined = if (absolute)
            try alloc.dupe(u8, path)
        else
            try std.Io.Dir.path.join(alloc, &.{ root, path });
        try list.append(alloc, joined);
    }
    return list.toOwnedSlice(alloc);
}

/// Значення поля `key=` у тілі секції.
fn field(body: []const u8, key: []const u8) ?[]const u8 {
    var lines = mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        const pair = util.splitOnce(util.trim(line), "=") orelse continue;
        if (util.eql(util.trim(pair.head), key)) return util.trim(pair.tail);
    }
    return null;
}

/// Відкриває `url` у Firefox користувача: у запущеному це буде нова вкладка.
/// Процес не зупиняємо — це браузер користувача, а не тимчасове вікно.
pub fn openIn(d: *diag.Diag, gpa: Allocator, io: std.Io, program: []const u8, url: []const u8) diag.Error!void {
    _ = gpa;
    var child = std.process.spawn(io, .{
        .argv = &.{ program, url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        // Окрема група процесів: закриття термінала не вб'є браузер.
        .pgid = if (native_os == .windows) null else 0,
    }) catch |err| return d.set("не вдалося відкрити браузер: {s}", .{@errorName(err)});
    // Дочікуємо в фоні, щоб не лишити зомбі.
    const thread = std.Thread.spawn(.{}, reapChild, .{ child, io }) catch {
        _ = child.wait(io) catch {};
        return;
    };
    thread.detach();
}

fn reapChild(child: std.process.Child, io: std.Io) void {
    var owned = child;
    _ = owned.wait(io) catch {};
}

/// Лічильник копій: кожна має свою теку, тож одночасні читання не заважають одне одному.
var copies: std.atomic.Value(u64) = .init(0);

/// Тимчасова копія бази cookies, доступна лише власникові: її читає SQLite,
/// поки Firefox тримає оригінал замкненим.
const Copy = struct {
    gpa: Allocator,
    dir: []u8,
    db: []u8,
    wal: []u8,

    fn new(d: *diag.Diag, gpa: Allocator, io: std.Io, profile: []const u8) diag.Error!Copy {
        const name = std.fmt.allocPrint(gpa, "anitube-cookies-{d}-{d}", .{
            processId(),
            copies.fetchAdd(1, .monotonic),
        }) catch return error.OutOfMemory;
        defer gpa.free(name);
        const dir = std.Io.Dir.path.join(gpa, &.{ tempRoot(), name }) catch return error.OutOfMemory;
        errdefer gpa.free(dir);

        const cwd = std.Io.Dir.cwd();
        // Застаріла копія з тим самим іменем не заважає.
        cwd.deleteTree(io, dir) catch {};
        std.Io.Dir.createDirAbsolute(io, dir, privateDirPermissions()) catch |err|
            return d.set("не вдалося створити тимчасову теку: {s}", .{@errorName(err)});
        // Копія всієї бази cookies не має лишитися в /tmp, якщо далі щось зірветься.
        errdefer cwd.deleteTree(io, dir) catch {};

        const db = std.Io.Dir.path.join(gpa, &.{ dir, "cookies.sqlite" }) catch return error.OutOfMemory;
        errdefer gpa.free(db);
        const wal = std.Io.Dir.path.join(gpa, &.{ dir, "cookies.sqlite-wal" }) catch return error.OutOfMemory;
        errdefer gpa.free(wal);

        // Спершу WAL, потім база: чекпойнт між читаннями тоді не змішає стару базу
        // з кадрами нового покоління WAL.
        for ([_][]const u8{ "cookies.sqlite-wal", "cookies.sqlite" }) |file_name| {
            const from = std.Io.Dir.path.join(gpa, &.{ profile, file_name }) catch return error.OutOfMemory;
            defer gpa.free(from);
            // Немає файла — немає копії (wal буває не завжди).
            cwd.access(io, from, .{}) catch continue;
            const bytes = cwd.readFileAlloc(io, from, gpa, .limited(256 << 20)) catch |err|
                return d.set("не вдалося прочитати {s}: {s}", .{ file_name, @errorName(err) });
            defer gpa.free(bytes);
            const to = if (mem.eql(u8, file_name, "cookies.sqlite")) db else wal;
            cwd.writeFile(io, .{ .sub_path = to, .data = bytes }) catch |err|
                return d.set("не вдалося зберегти {s}: {s}", .{ file_name, @errorName(err) });
        }
        return .{ .gpa = gpa, .dir = dir, .db = db, .wal = wal };
    }

    fn deinit(self: *Copy, io: std.Io) void {
        std.Io.Dir.cwd().deleteTree(io, self.dir) catch {};
        self.gpa.free(self.dir);
        self.gpa.free(self.db);
        self.gpa.free(self.wal);
    }
};

/// Тимчасова тека: `/tmp` на Unix, системна — на Windows.
fn tempRoot() []const u8 {
    return switch (native_os) {
        .windows => "C:\\Windows\\Temp",
        else => "/tmp",
    };
}

fn processId() u32 {
    return switch (native_os) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.os.linux.getpid()),
    };
}

/// Тека, доступна лише власникові (у Unix — права 0700).
pub fn privateDirPermissions() std.Io.File.Permissions {
    return switch (native_os) {
        .windows => .default_dir,
        else => std.Io.File.Permissions.fromMode(0o700),
    };
}

fn readSmallFile(io: std.Io, path: []const u8, alloc: Allocator) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(alloc, .limited(1 << 20));
}

fn freeCookies(gpa: Allocator, cookies: []types.Cookie) void {
    for (cookies) |cookie| {
        gpa.free(cookie.name);
        gpa.free(cookie.value);
    }
    gpa.free(cookies);
}

fn freeRows(gpa: Allocator, rows: []const []const ?[]const u8) void {
    for (rows) |row| {
        for (row) |cell| if (cell) |bytes| gpa.free(bytes);
        gpa.free(row);
    }
    gpa.free(rows);
}

const testing = @import("std").testing;

fn testScratch(gpa: Allocator, io: std.Io, tag: []const u8) ![]u8 {
    const name = try std.fmt.allocPrint(gpa, "anitube-ff-{s}-{d}-{d}", .{
        tag,
        processId(),
        copies.fetchAdd(1, .monotonic),
    });
    defer gpa.free(name);
    const dir = try std.Io.Dir.path.join(gpa, &.{ tempRoot(), name });
    errdefer gpa.free(dir);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, dir) catch {};
    try std.Io.Dir.createDirAbsolute(io, dir, privateDirPermissions());
    return dir;
}

fn testPutFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

test "profiles.ini lists profile directories" {
    const a = testing.allocator;
    const ini =
        "[General]\nStartWithLastProfile=1\n\n" ++
        "[Profile0]\nName=default-release\nIsRelative=1\nPath=8r34mwlf.default-release\n\n" ++
        "[Install4F96]\nDefault=8r34mwlf.default-release\n\n" ++
        "[Profile1]\nName=old\nIsRelative=1\nPath=UySLA5Gy.Profile 1\n\n" ++
        "[Profile2]\nName=moved\nIsRelative=0\nPath=/opt/firefox-profile\n";
    const root = "/home/u/.mozilla/firefox";

    const dirs = try paths(a, ini, root);
    defer {
        for (dirs) |dir| a.free(dir);
        a.free(dirs);
    }
    try testing.expectEqual(@as(usize, 3), dirs.len);
    try testing.expectEqualStrings("/home/u/.mozilla/firefox/8r34mwlf.default-release", dirs[0]);
    try testing.expectEqualStrings("/home/u/.mozilla/firefox/UySLA5Gy.Profile 1", dirs[1]);
    try testing.expectEqualStrings("/opt/firefox-profile", dirs[2]);

    const none = try paths(a, "[General]\nVersion=2\n", root);
    defer {
        for (none) |dir| a.free(dir);
        a.free(none);
    }
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "the most recently used profile wins" {
    const io = testing.io;
    const a = testing.allocator;
    const fixtures = @import("fixtures");

    const old = try testScratch(a, io, "old");
    defer a.free(old);
    defer std.Io.Dir.cwd().deleteTree(io, old) catch {};
    const used = try testScratch(a, io, "used");
    defer a.free(used);
    defer std.Io.Dir.cwd().deleteTree(io, used) catch {};
    for ([_][]const u8{ old, used }) |dir| {
        const db_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite" });
        defer a.free(db_path);
        try testPutFile(io, db_path, fixtures.cookies);
    }
    // Базу старого профілю зроблено давним-давно (1e9 секунд після початку епохи).
    {
        const db_path = try std.Io.Dir.path.join(a, &.{ old, "cookies.sqlite" });
        defer a.free(db_path);
        var file = try std.Io.Dir.cwd().openFile(io, db_path, .{});
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{
            .nanoseconds = 1_000_000_000 * std.time.ns_per_s,
        } } });
    }

    const winner = newest(a, io, &.{ .{ .dir = old }, .{ .dir = used } });
    try testing.expect(winner != null);
    try testing.expectEqualStrings(used, winner.?.dir);

    const empty = try testScratch(a, io, "none");
    defer a.free(empty);
    defer std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    try testing.expect(newest(a, io, &.{.{ .dir = empty }}) == null);
}

test "stamp follows cookie writes" {
    const io = testing.io;
    const a = testing.allocator;
    const fixtures = @import("fixtures");
    var d = diag.Diag.init(a);
    defer d.deinit();

    const dir = try testScratch(a, io, "stamp");
    defer a.free(dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const db_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite" });
    defer a.free(db_path);
    const wal_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite-wal" });
    defer a.free(wal_path);
    try testPutFile(io, db_path, fixtures.cookies);
    try testPutFile(io, wal_path, fixtures.cookies_wal);

    const profile: Profile = .{ .dir = dir };
    const before = profile.stamp(a, io).?;

    // Браузер щось записав: wal-файл підріс — слід змінився.
    const grown = try a.alloc(u8, fixtures.cookies_wal.len + 1);
    defer a.free(grown);
    @memcpy(grown[0..fixtures.cookies_wal.len], fixtures.cookies_wal);
    grown[fixtures.cookies_wal.len] = 0;
    try testPutFile(io, wal_path, grown);
    const after_write = profile.stamp(a, io).?;
    try testing.expect(after_write.wal.?.size != before.wal.?.size);

    // Після чекпойнта записи в основному файлі, wal-файл зникає.
    try testPutFile(io, db_path, fixtures.cookies_check);
    try std.Io.Dir.cwd().deleteTree(io, wal_path);
    const after_checkpoint = profile.stamp(a, io).?;
    try testing.expect(after_checkpoint.wal == null);

    const cookies = try profile.cookies(&d, a, io, types.DOMAIN);
    defer freeCookies(a, cookies);
    try testing.expectEqual(@as(usize, 4), cookies.len);

    // Порожній профіль: бази немає — і сліда немає.
    const empty = try testScratch(a, io, "empty");
    defer a.free(empty);
    defer std.Io.Dir.cwd().deleteTree(io, empty) catch {};
    try testing.expect((Profile{ .dir = empty }).stamp(a, io) == null);
}

test "cookies are read while Firefox holds the database" {
    const io = testing.io;
    const a = testing.allocator;
    const fixtures = @import("fixtures");
    var d = diag.Diag.init(a);
    defer d.deinit();

    const dir = try testScratch(a, io, "wal");
    defer a.free(dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const db_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite" });
    defer a.free(db_path);
    const wal_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite-wal" });
    defer a.free(wal_path);

    // Записи ще лише в WAL-журналі: копіюємо обидва файли, поки з'єднання відкрите.
    try testPutFile(io, db_path, fixtures.cookies);
    try testPutFile(io, wal_path, fixtures.cookies_wal);
    const profile: Profile = .{ .dir = dir };

    const from_wal = try profile.cookies(&d, a, io, types.DOMAIN);
    defer freeCookies(a, from_wal);
    try testing.expectEqual(@as(usize, 4), from_wal.len);
    try testing.expectEqualStrings("dle_password", from_wal[0].name);
    try testing.expectEqualStrings("hash", from_wal[0].value);
    try testing.expectEqualStrings("dle_user_id", from_wal[1].name);
    try testing.expectEqualStrings("42", from_wal[1].value);
    try testing.expectEqualStrings("long", from_wal[2].name);
    try testing.expectEqual(@as(usize, 3000), from_wal[2].value.len);
    try testing.expectEqualStrings("theme", from_wal[3].name);
    try testing.expectEqualStrings("dark", from_wal[3].value);

    // Після закриття журнал влитий в основний файл — рядки ті самі.
    try testPutFile(io, db_path, fixtures.cookies_check);
    try std.Io.Dir.cwd().deleteTree(io, wal_path);
    const checkpointed = try profile.cookies(&d, a, io, types.DOMAIN);
    defer freeCookies(a, checkpointed);
    try testing.expectEqual(from_wal.len, checkpointed.len);
    for (from_wal, checkpointed) |wal_cookie, check_cookie| {
        try testing.expectEqualStrings(wal_cookie.name, check_cookie.name);
        try testing.expectEqualStrings(wal_cookie.value, check_cookie.value);
    }
}

test "irrelevant cookies" {
    for ([_][]const u8{ "_ga", "_gaXYZ", "__cf_bm", "cf_clearance", "_gid" }) |name| {
        try testing.expect(irrelevant(name));
    }
    for ([_][]const u8{ "dle_user_id", "dle_password", "PHPSESSID", "cfdomain", "gadget" }) |name| {
        try testing.expect(!irrelevant(name));
    }
}
