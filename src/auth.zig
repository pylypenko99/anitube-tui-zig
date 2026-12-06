//! Сесія anitube.in.ua: звідки вона береться (профіль Firefox або тимчасове вікно браузера),
//! як зберігається на диску й як завершується.

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const parse = @import("parse.zig");
const http = @import("http.zig");
const jsonx = @import("jsonx.zig");
const firefox = @import("firefox.zig");
const html = @import("html.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = diag.Error;

/// Сесія сайту, взята з браузера. Володіє своїми рядками (виділені з `gpa`).
pub const Session = struct {
    /// Логін; порожній, якщо сайт не показав його.
    name: []const u8 = "",
    /// Сторінка профілю на сайті.
    profile: ?[]const u8 = null,
    /// User-Agent браузера, в якому відбувся вхід: сайт бачить ту саму сесію.
    user_agent: []const u8 = "",
    cookies: []const types.Cookie = &.{},
    /// Сесія належить і браузерові користувача: «Вийти» лише забуває її,
    /// не завершуючи входу в самому браузері.
    shared: bool = false,

    pub fn deinit(self: *Session, gpa: Allocator) void {
        gpa.free(self.name);
        if (self.profile) |p| gpa.free(p);
        gpa.free(self.user_agent);
        for (self.cookies) |c| {
            gpa.free(c.name);
            gpa.free(c.value);
        }
        gpa.free(self.cookies);
        self.* = undefined;
    }

    /// Так сесію підписано в інтерфейсі.
    pub fn label(self: *const Session) []const u8 {
        if (self.name.len == 0) return "увійдено";
        return self.name;
    }

    /// Заголовок `Cookie` для запитів до сайту.
    pub fn header(alloc: Allocator, cookies: []const types.Cookie) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        errdefer out.deinit();
        for (cookies, 0..) |c, i| {
            if (i > 0) try util.print(&out.writer, "; ", .{});
            try util.print(&out.writer, "{s}={s}", .{ c.name, c.value });
        }
        return out.toOwnedSlice();
    }

    /// Cookies, які програмі не потрібні: аналітика та захист Cloudflare.
    /// Cloudflare пізнає браузера за відбитком з'єднання, тож чужий `cf_clearance` лише нашкодить.
    pub fn irrelevant(name: []const u8) bool {
        return util.startsWith(name, "_ga") or
            util.eql(name, "_gid") or
            util.startsWith(name, "__cf") or
            util.startsWith(name, "cf_");
    }

    /// Збережена сесія, якщо вона є і читається.
    pub fn load(gpa: Allocator, io: Io) Allocator.Error!?Session {
        const path = (try storedPath(gpa)) orelse return null;
        defer gpa.free(path);
        return read(gpa, io, path);
    }

    pub fn save(self: *const Session, gpa: Allocator, io: Io) Error!void {
        const path = (try storedPath(gpa)) orelse return error.Failed;
        defer gpa.free(path);
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        const w = &text.writer;
        try util.print(w, "{{\"name\":", .{});
        try writeJsonString(gpa, w, self.name);
        try util.print(w, ",\"profile\":", .{});
        if (self.profile) |p| {
            try writeJsonString(gpa, w, p);
        } else {
            try util.print(w, "null", .{});
        }
        try util.print(w, ",\"user_agent\":", .{});
        try writeJsonString(gpa, w, self.user_agent);
        try util.print(w, ",\"cookies\":[", .{});
        for (self.cookies, 0..) |c, i| {
            if (i > 0) try util.print(w, ",", .{});
            try util.print(w, "[", .{});
            try writeJsonString(gpa, w, c.name);
            try util.print(w, ",", .{});
            try writeJsonString(gpa, w, c.value);
            try util.print(w, "]", .{});
        }
        try util.print(w, "],\"shared\":{}}}", .{ self.shared });
        try writeJsonFile(gpa, io, path, text.written());
    }

    pub fn forget(gpa: Allocator, io: Io) void {
        const path = (storedPath(gpa) catch return) orelse return;
        defer gpa.free(path);
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
    }
};

fn writeJsonString(gpa: Allocator, w: *std.Io.Writer, s: []const u8) Allocator.Error!void {
    const quoted = try jsonx.quote(gpa, s);
    defer gpa.free(quoted);
    try util.writeAll(w, quoted);
}

fn writeJsonFile(gpa: Allocator, io: Io, path: []const u8, bytes: []const u8) Error!void {
    // Спершу в тимчасовий файл: обірваний запис не псує попередню сесію.
    const temporary = util.fmt(gpa, "{s}.tmp", .{path}) catch return error.OutOfMemory;
    defer gpa.free(temporary);
    const dir = std.Io.Dir.cwd();
    // Тека конфігурації могла ще не існувати (перший запуск).
    if (std.fs.path.dirname(temporary)) |parent| {
        dir.createDirPath(io, parent) catch {};
    }
    const permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows)
        .default_file
    else
        .fromMode(0o600);
    var file = dir.createFile(io, temporary, .{ .permissions = permissions }) catch return error.Failed;
    defer file.close(io);
    if (builtin.os.tag != .windows) {
        dir.setFilePermissions(io, temporary, .fromMode(0o600), .{}) catch {};
    }
    file.writeStreamingAll(io, bytes) catch return error.Failed;
    dir.rename(temporary, dir, path, io) catch return error.Failed;
}

/// `~/.config/anitube-tui/session.json` (у Windows — `%APPDATA%\anitube-tui\session.json`).
pub fn storedPath(gpa: Allocator) Allocator.Error!?[]u8 {
    const dir = (try configDir(gpa)) orelse return null;
    defer gpa.free(dir);
    return @as(?[]u8, try util.fmt(gpa, "{s}{s}session.json", .{ dir, separator() }));
}

/// `~/.config/anitube-tui` (у Windows — `%APPDATA%\anitube-tui`): сесія та історія перегляду.
pub fn configDir(gpa: Allocator) Allocator.Error!?[]u8 {
    const variable = if (builtin.os.tag == .windows) "APPDATA" else "XDG_CONFIG_HOME";
    if (try util.env(gpa, variable)) |value| {
        defer gpa.free(value);
        if (value.len > 0) return @as(?[]u8, try util.fmt(gpa, "{s}{s}anitube-tui", .{ value, separator() }));
    }
    if (builtin.os.tag != .windows) {
        if (try util.env(gpa, "HOME")) |home| {
            defer gpa.free(home);
            if (home.len > 0) return @as(?[]u8, try util.fmt(gpa, "{s}/.config/anitube-tui", .{home}));
        }
    }
    return null;
}

fn separator() []const u8 {
    return if (builtin.os.tag == .windows) "\\" else "/";
}

fn read(gpa: Allocator, io: Io, path: []const u8) Allocator.Error!?Session {
    const dir = std.Io.Dir.cwd();
    const text = dir.readFileAlloc(io, path, gpa, .limited(4 << 20)) catch return null;
    defer gpa.free(text);
    return decode(gpa, text);
}

/// Зіпсований файл або незнайомі поля — сесії немає.
pub fn decode(gpa: Allocator, text: []const u8) Allocator.Error!?Session {
    const parsed = jsonx.parse(gpa, text) catch return null;
    defer parsed.deinit();
    const value = parsed.value;
    const user_agent = jsonx.str(jsonx.get(value, "user_agent")) orelse return null;
    if (user_agent.len == 0) return null;
    var cookies: std.ArrayList(types.Cookie) = .empty;
    errdefer {
        for (cookies.items) |c| {
            gpa.free(c.name);
            gpa.free(c.value);
        }
        cookies.deinit(gpa);
    }
    for (jsonx.array(jsonx.get(value, "cookies"))) |pair| {
        const items = jsonx.array(pair);
        if (items.len != 2) continue;
        const name = jsonx.str(items[0]) orelse continue;
        const cookie_value = jsonx.str(items[1]) orelse continue;
        if (name.len == 0 or cookie_value.len == 0) continue;
        try cookies.append(gpa, .{
            .name = try gpa.dupe(u8, name),
            .value = try gpa.dupe(u8, cookie_value),
        });
    }
    if (cookies.items.len == 0) return null;
    const name = jsonx.str(jsonx.get(value, "name")) orelse "";
    const profile = jsonx.str(jsonx.get(value, "profile"));
    return .{
        .name = try gpa.dupe(u8, name),
        .profile = if (profile) |p| try gpa.dupe(u8, p) else null,
        .user_agent = try gpa.dupe(u8, user_agent),
        .cookies = try cookies.toOwnedSlice(gpa),
        .shared = jsonx.boolean(jsonx.get(value, "shared")) orelse false,
    };
}

/// Хто відкрив сторінку сайту: запит із cookies браузера.
pub fn identify(
    gpa: Allocator,
    io: Io,
    d: *diag.Diag,
    cookies: []const types.Cookie,
    user_agent: []const u8,
) Error!?Session {
    const header = try Session.header(gpa, cookies);
    defer gpa.free(header);
    var client = try http.Client.init(gpa, io, user_agent, .fromSeconds(15));
    defer client.deinit();
    const headers = [_]http.Header{.{ .name = "cookie", .value = header }};
    var response = try client.get(d, parse.BASE ++ "/", &headers);
    defer response.deinit(client.gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try html.Document.parse(a, response.body);
    const who = try parse.whoami(a, &doc);
    if (!who.logged_in) return null;
    return .{
        .name = try gpa.dupe(u8, who.name orelse ""),
        .profile = if (who.profile) |p| try gpa.dupe(u8, p) else null,
        .user_agent = try gpa.dupe(u8, user_agent),
        .cookies = try dupeCookies(gpa, cookies),
        .shared = false,
    };
}

fn dupeCookies(gpa: Allocator, cookies: []const types.Cookie) Allocator.Error![]types.Cookie {
    var out: std.ArrayList(types.Cookie) = .empty;
    errdefer {
        for (out.items) |c| {
            gpa.free(c.name);
            gpa.free(c.value);
        }
        out.deinit(gpa);
    }
    for (cookies) |c| {
        try out.append(gpa, .{
            .name = try gpa.dupe(u8, c.name),
            .value = try gpa.dupe(u8, c.value),
        });
    }
    return out.toOwnedSlice(gpa);
}

/// Вихід на сайті. Не критично, якщо не вийде: локально сесію вже забуто.
pub fn logout(session: *const Session, gpa: Allocator, io: Io) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var d = diag.Diag.init(a);
    defer d.deinit();
    const header = Session.header(a, session.cookies) catch return;
    // Клієнт — на gpa, не на арені: потік запиту, що завис довше тайм-ауту,
    // ще користується ним після виходу з функції.
    var client = http.Client.init(gpa, io, session.user_agent, .fromSeconds(15)) catch return;
    defer client.deinit();
    const headers = [_]http.Header{.{ .name = "cookie", .value = header }};
    var home = client.get(&d, parse.BASE ++ "/", &headers) catch return;
    defer home.deinit(client.gpa);
    const hash = parse.jsString(home.body, "dle_login_hash") orelse return;
    const url = util.fmt(a, parse.BASE ++ "/index.php?action=logout&hash={s}", .{hash}) catch return;
    var response = client.get(&d, url, &headers) catch return;
    response.deinit(client.gpa);
}

/// Звідки під час входу беруться cookies браузера. Джерело володіє власним станом
/// і прибирає його в `deinit`.
pub const CookieSource = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Готує джерело й повертає User-Agent, з яким ходитимуть запити до сайту.
        start: *const fn (ctx: *anyopaque, d: *diag.Diag) Error![]const u8,
        /// Cookies сайту, якщо вони могли змінитися з попереднього виклику; `null` — без змін.
        changed: *const fn (ctx: *anyopaque, d: *diag.Diag, alloc: Allocator) Error!?[]types.Cookie,
        /// Чому вхід уже неможливий: джерело зникло (наприклад, закрили тимчасове вікно).
        lost: *const fn (ctx: *anyopaque) ?[]const u8,
        /// Сайт не бачить входу: показати користувачеві сторінку входу.
        prompt: *const fn (ctx: *anyopaque, d: *diag.Diag) Error!void,
        /// Чи належить сесія ще й браузерові користувача.
        shared: *const fn (ctx: *anyopaque) bool,
        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub fn start(self: *CookieSource, d: *diag.Diag) Error![]const u8 {
        return self.vtable.start(self.ctx, d);
    }

    pub fn changed(self: *CookieSource, d: *diag.Diag, alloc: Allocator) Error!?[]types.Cookie {
        return self.vtable.changed(self.ctx, d, alloc);
    }

    pub fn lost(self: *CookieSource) ?[]const u8 {
        return self.vtable.lost(self.ctx);
    }

    pub fn prompt(self: *CookieSource, d: *diag.Diag) Error!void {
        return self.vtable.prompt(self.ctx, d);
    }

    pub fn shared(self: *CookieSource) bool {
        return self.vtable.shared(self.ctx);
    }
};

/// Як часто перевіряють, чи не з'явився вхід.
pub const POLL = std.Io.Duration.fromSeconds(1);
/// Cookies можуть і не змінитися після входу, тож сайт перепитуємо й так — що в 15 оглядів.
pub const RECHECK: u32 = 15;
/// Скільки поспіль невдалих зчитувань джерела тримаємося, перш ніж здатися.
pub const GIVE_UP: u32 = 5;

/// Вхід через профіль Firefox користувача: cookies читаються щоразу після зміни бази,
/// а без входу сайт відкривається в самому Firefox.
pub const ProfileSource = struct {
    gpa: Allocator,
    io: Io,
    program: []const u8,
    url: []const u8,
    profile: firefox.Profile,
    stamp_value: ?firefox.Profile.Stamp = null,
    opened: bool = false,

    pub fn create(gpa: Allocator, io: Io, program: []const u8, url: []const u8, profile: firefox.Profile) Allocator.Error!*ProfileSource {
        const self = try gpa.create(ProfileSource);
        errdefer gpa.destroy(self);
        const prog_copy = try gpa.dupe(u8, program);
        errdefer gpa.free(prog_copy);
        const url_copy = try gpa.dupe(u8, url);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .program = prog_copy,
            .url = url_copy,
            .profile = profile,
        };
        return self;
    }

    pub fn source(self: *ProfileSource) CookieSource {
        return .{ .ctx = self, .vtable = &.{
            .start = start,
            .changed = changed,
            .lost = lost,
            .prompt = prompt,
            .shared = shared,
            .deinit = deinit,
        } };
    }

    fn start(ctx: *anyopaque, d: *diag.Diag) Error![]const u8 {
        const self: *ProfileSource = @ptrCast(@alignCast(ctx));
        _ = self.profile.stamp(self.gpa, self.io) orelse
            return d.set("у профілі Firefox немає бази cookies", .{});
        return types.USER_AGENT;
    }

    fn changed(ctx: *anyopaque, d: *diag.Diag, alloc: Allocator) Error!?[]types.Cookie {
        const self: *ProfileSource = @ptrCast(@alignCast(ctx));
        const stamp = self.profile.stamp(self.gpa, self.io);
        if (std.meta.eql(stamp, self.stamp_value)) return null;
        const cookies = try self.profile.cookies(d, alloc, self.io, types.DOMAIN);
        self.stamp_value = stamp;
        return @as(?[]types.Cookie, cookies);
    }

    fn lost(ctx: *anyopaque) ?[]const u8 {
        _ = ctx;
        return null;
    }

    fn prompt(ctx: *anyopaque, d: *diag.Diag) Error!void {
        const self: *ProfileSource = @ptrCast(@alignCast(ctx));
        if (!self.opened) {
            self.opened = true;
            try firefox.openIn(d, self.gpa, self.io, self.program, self.url);
        }
    }

    fn shared(ctx: *anyopaque) bool {
        _ = ctx;
        return true;
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *ProfileSource = @ptrCast(@alignCast(ctx));
        self.gpa.free(self.program);
        self.gpa.free(self.url);
        self.gpa.free(self.profile.dir);
        self.gpa.destroy(self);
    }
};

/// Чекає, доки користувач увійде на сайті, і повертає сесію.
/// Помилки сайту очікування не обривають: користувач ще вводить пароль, а вони пригадуються наостанок.
pub fn login(
    source: *CookieSource,
    gpa: Allocator,
    io: Io,
    d: *diag.Diag,
    cancelled: *std.atomic.Value(bool),
) Error!Session {
    const user_agent = try source.start(d);
    var last: []types.Cookie = &.{};
    defer {
        for (last) |c| {
            gpa.free(c.name);
            gpa.free(c.value);
        }
        gpa.free(last);
    }
    var tick: u32 = 0;
    var failures: u32 = 0;
    var problem: ?[256]u8 = null;
    var seen: ?[]u8 = null;
    defer if (seen) |s| gpa.free(s);
    while (true) {
        if (cancelled.load(.monotonic)) {
            return d.set("вхід скасовано", .{});
        }
        if (source.lost()) |reason| {
            if (problem) |*p| {
                return d.set("{s}; остання відповідь сайту: {s}", .{ reason, message(p) });
            }
            return d.set("{s}", .{reason});
        }
        // База cookies у цю мить може переписуватися: даємо їй час, але не чекаємо безкінечно.
        const fresh = source.changed(d, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => blk: {
                failures += 1;
                if (failures >= GIVE_UP) return error.Failed;
                break :blk null;
            },
        };
        if (fresh) |cookies| {
            for (last) |c| {
                gpa.free(c.name);
                gpa.free(c.value);
            }
            gpa.free(last);
            last = cookies;
            failures = 0;
        }
        // Сайт питаємо лише коли cookies змінилися: зайвих запитів він не любить.
        // Джерело без сигналів (вікно браузера) віддає новий список щомиті, тож
        // порівнюємо сам заголовок Cookie, а не факт його отримання.
        const print = try Session.header(gpa, last);
        defer gpa.free(print);
        const changed_cookies = seen == null or !util.eql(print, seen.?) or
            tick % RECHECK == 0;
        if (changed_cookies) {
            if (seen) |old| gpa.free(old);
            seen = try gpa.dupe(u8, print);
        }
        tick +%= 1;
        if (!changed_cookies) {
            std.Io.sleep(io, POLL, .awake) catch unreachable;
            continue;
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var site_diag = diag.Diag.init(arena.allocator());
        defer site_diag.deinit();
        if (identify(gpa, io, &site_diag, last, user_agent)) |maybe_session| {
            if (maybe_session) |session| {
                var value = session;
                value.shared = source.shared();
                return value;
            }
            // Сайт ще не бачить входу: показати користувачеві сторінку входу.
            problem = null;
            try source.prompt(d);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Failed => {
                var buffer: [256]u8 = @splat(0);
                const text = site_diag.message();
                const n = @min(text.len, buffer.len);
                @memcpy(buffer[0..n], text[0..n]);
                problem = buffer;
            },
        }
        std.Io.sleep(io, POLL, .awake) catch unreachable;
    }
}

fn message(buffer: *const [256]u8) []const u8 {
    var len: usize = buffer.len;
    while (len > 0 and buffer[len - 1] == 0) len -= 1;
    return buffer[0..len];
}

test "session survives a file round trip" {
    const a = std.testing.allocator;
    var dir = std.Io.Dir.cwd();
    const io = std.testing.io;
    const path = try util.fmt(a, "/tmp/anitube-zig-session-{d}.json", .{std.Thread.getCurrentId()});
    defer {
        dir.deleteFile(io, path) catch {};
        a.free(path);
    }
    const session: Session = .{
        .name = "andriy",
        .profile = "https://anitube.in.ua/user/andriy/",
        .user_agent = "Mozilla/5.0 (test)",
        .cookies = &.{.{ .name = "PHPSESSID", .value = "abc" }},
        .shared = true,
    };
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    const w = &text.writer;
    try util.print(w, "{{\"name\":", .{});
    try writeJsonString(a, w, session.name);
    try util.print(w, ",\"profile\":", .{});
    try writeJsonString(a, w, session.profile.?);
    try util.print(w, ",\"user_agent\":", .{});
    try writeJsonString(a, w, session.user_agent);
    try util.print(w, ",\"cookies\":[[", .{});
    try writeJsonString(a, w, "PHPSESSID");
    try util.print(w, ",", .{});
    try writeJsonString(a, w, "abc");
    try util.print(w, "]],\"shared\":{}}}", .{true});
    try writeJsonFile(a, io, path, text.written());
    var loaded = (try read(a, io, path)).?;
    defer loaded.deinit(a);
    try std.testing.expectEqualStrings("andriy", loaded.name);
    try std.testing.expectEqualStrings("Mozilla/5.0 (test)", loaded.user_agent);
    try std.testing.expectEqualStrings("abc", loaded.cookies[0].value);
    try std.testing.expect(loaded.shared);
    try std.testing.expectEqualStrings("andriy", loaded.label());
}

test "broken files are ignored" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        "",
        "not json",
        "{\"user_agent\":\"x\",\"cookies\":[]}",
        "{\"user_agent\":\"\",\"cookies\":[[\"a\",\"b\"]]}",
        "{\"user_agent\":\"x\",\"cookies\":\"nope\"}",
    }) |text| {
        const decoded = try decode(a, text);
        try std.testing.expect(decoded == null);
    }
}

test "sessions saved before browser profiles are not shared" {
    const a = std.testing.allocator;
    var loaded = (try decode(a, "{\"name\":\"u\",\"profile\":null,\"user_agent\":\"x\",\"cookies\":[[\"a\",\"b\"]]}")).?;
    defer loaded.deinit(a);
    try std.testing.expect(!loaded.shared);
    try std.testing.expectEqualStrings("u", loaded.label());
}

test "cookie header lists every cookie" {
    const a = std.testing.allocator;
    const header = try Session.header(a, &.{
        .{ .name = "a", .value = "1" },
        .{ .name = "b", .value = "2" },
    });
    defer a.free(header);
    try std.testing.expectEqualStrings("a=1; b=2", header);
    const empty = try Session.header(a, &.{});
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);
    try std.testing.expectEqualStrings("увійдено", Session.label(&.{}));
}

test "analytics and cloudflare cookies are left out" {
    for ([_][]const u8{ "_ga", "_ga_ZVBHZVEFPN", "_gid", "__cf_bm", "cf_clearance" }) |name| {
        try std.testing.expect(Session.irrelevant(name));
    }
    for ([_][]const u8{ "dle_user_id", "dle_password", "PHPSESSID", "cfdomain", "gadget" }) |name| {
        try std.testing.expect(!Session.irrelevant(name));
    }
}
