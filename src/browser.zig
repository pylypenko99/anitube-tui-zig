//! Вхід через окреме тимчасове вікно браузера: браузер відкриває сайт із чистим профілем,
//! а програма стежить за його cookies через протокол віддаленого налагодження — CDP
//! (Chromium) або BiDi (Firefox без знайденого профілю). Власний профіль Firefox — у модулі `firefox`.
//!
//! WebSocket написано на сирих сокетах: на posix — через `std.posix`, на Windows —
//! через ws2_32 (приватні оголошення, бо в `std` 0.17 їх нема). Гілку Windows тут
//! не проженеш (немає Windows-оточення) — вона перевірена лише компіляцією.

const std = @import("std");
const builtin = @import("builtin");
const diag = @import("diag.zig");
const util = @import("util.zig");
const types = @import("types.zig");
const jsonx = @import("jsonx.zig");
const auth = @import("auth.zig");
const firefox_mod = @import("firefox.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const posix = std.posix;
const native_os = builtin.os.tag;
const Error = diag.Error;

/// Скільки чекати, поки браузер відкриє порт налагодження.
const READY_TIMEOUT: Io.Duration = .fromSeconds(30);
/// Тайм-аут сокета й одного виклику протоколу налагодження.
const IO_TIMEOUT: Io.Duration = .fromSeconds(2);
/// Браузерові нема чого надсилати більше — захист від зіпсованого кадру.
const MAX_FRAME: u64 = 16 << 20;
/// Пауза між спробами прочитати файл порту налагодження.
const POLL: Io.Duration = .fromMilliseconds(100);
/// Пауза між перевірками, чи браузер уже вийшов.
const WATCH_POLL: Io.Duration = .fromMilliseconds(50);
/// Скільки чекати на чемне закриття браузера й на покинутий виклик.
const DRAIN_TIMEOUT: Io.Duration = .fromSeconds(3);

/// Типові браузери в порядку переваги.
const BROWSERS = [_][]const u8{
    "firefox",
    "chromium",
    "chromium-browser",
    "google-chrome",
    "google-chrome-stable",
    "brave",
    "brave-browser",
    "microsoft-edge",
    "microsoft-edge-stable",
    "vivaldi-stable",
    "opera",
};

/// У Windows браузери зазвичай не в PATH: (змінна середовища, шлях усередині неї).
const WindowsBrowser = struct { variable: []const u8, path: []const u8 };
const WINDOWS = [_]WindowsBrowser{
    .{ .variable = "ProgramFiles", .path = "Mozilla Firefox\\firefox.exe" },
    .{ .variable = "ProgramFiles", .path = "Google\\Chrome\\Application\\chrome.exe" },
    .{ .variable = "LOCALAPPDATA", .path = "Google\\Chrome\\Application\\chrome.exe" },
    .{ .variable = "ProgramFiles(x86)", .path = "Microsoft\\Edge\\Application\\msedge.exe" },
};

/// Яким браузером входити: `explicit` (`--browser`), змінна `ANITUBE_BROWSER`, типові браузери.
pub fn program(alloc: Allocator, io: Io, explicit: ?[]const u8) Allocator.Error!?[]u8 {
    if (explicit) |e| return try alloc.dupe(u8, e);
    if (try util.env(alloc, "ANITUBE_BROWSER")) |name| {
        if (name.len > 0) return name;
        alloc.free(name);
    }
    if (native_os == .windows) {
        for (WINDOWS) |entry| {
            const base = (try util.env(alloc, entry.variable)) orelse continue;
            defer alloc.free(base);
            const joined = try std.Io.Dir.path.join(alloc, &.{ base, entry.path });
            if (isFile(io, joined)) return joined;
            alloc.free(joined);
        }
        for (BROWSERS) |name| {
            const exe = try util.fmt(alloc, "{s}.exe", .{name});
            defer alloc.free(exe);
            if (try inPath(alloc, io, exe)) |path| return path;
        }
        return null;
    }
    for (BROWSERS) |name| {
        if (try inPath(alloc, io, name)) |path| return path;
    }
    return null;
}

/// Пошук `name` у теках з `PATH`; повертає повний шлях до файла.
fn inPath(alloc: Allocator, io: Io, name: []const u8) Allocator.Error!?[]u8 {
    const path = (try util.env(alloc, "PATH")) orelse return null;
    defer alloc.free(path);
    const sep: u8 = if (native_os == .windows) ';' else ':';
    var dirs = std.mem.splitScalar(u8, path, sep);
    while (dirs.next()) |dir| {
        // Порожній елемент PATH — поточна тека (як у `env::split_paths`).
        const joined = if (dir.len == 0)
            try alloc.dupe(u8, name)
        else
            try std.Io.Dir.path.join(alloc, &.{ dir, name });
        if (isFile(io, joined)) return joined;
        alloc.free(joined);
    }
    return null;
}

fn isFile(io: Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Firefox (і його збірки) або Chromium-браузер: у них різні ключі запуску й протоколи.
pub fn isFirefox(program_name: []const u8) bool {
    for ([_][]const u8{ "firefox", "librewolf", "waterfox", "floorp", "zen", "tor-browser" }) |known| {
        if (containsIgnoreCase(fileStem(program_name), known)) return true;
    }
    return false;
}

/// Профілі в `~/.mozilla/firefox` (`%APPDATA%\Mozilla\Firefox`) — лише в самого Firefox
/// (і ESR, Developer Edition, Nightly); у LibreWolf, Floorp, Zen, Tor Browser свої теки.
pub fn usesFirefoxProfile(program_name: []const u8) bool {
    return containsIgnoreCase(fileStem(program_name), "firefox");
}

/// Останній компонент шляху без розширення (як `Path::file_stem`).
fn fileStem(path: []const u8) []const u8 {
    var name = path;
    if (util.lastIndexOf(name, "/")) |i| name = name[i + 1 ..];
    if (util.lastIndexOf(name, "\\")) |i| name = name[i + 1 ..];
    if (util.lastIndexOf(name, ".")) |i| {
        // Крапка на початку (.hidden) — це ще не розширення.
        if (i > 0) name = name[0..i];
    }
    return name;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Спільний хендл процесу: ним з іншого потоку можна зупинити браузер.
pub const ChildHandle = struct {
    mutex: Io.Mutex = .init,
    child: ?std.process.Child = null,
    /// Потік-спостерігач установлює, коли процес завершився (він же прибирає зомбі).
    exited: std.atomic.Value(bool) = .init(false),

    /// Зупиняє браузер, не чекаючи на нього: добити й прибрати зомбі допоможе спостерігач.
    pub fn stop(self: *ChildHandle, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const child = self.child orelse return;
        if (self.exited.load(.acquire)) return;
        const id = child.id orelse return;
        switch (native_os) {
            .windows => {
                _ = kernel32.TerminateProcess(id, 1);
            },
            else => posix.kill(id, posix.SIG.KILL) catch {},
        }
    }
};

/// Приватне оголошення для гілки Windows: у `std` 0.17 оголошень ws2_32 нема.
/// Компілюється для x86_64-windows, але в цьому оточенні не перевіряється живим браузером.
const kernel32 = struct {
    extern "kernel32" fn TerminateProcess(
        hProcess: std.os.windows.HANDLE,
        uExitCode: std.os.windows.UINT,
    ) callconv(.winapi) std.os.windows.BOOL;
};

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

var temp_profiles: std.atomic.Value(u64) = .init(0);

/// Тимчасовий профіль браузера: `<tmp>/anitube-tui-<pid>-<n>`.
fn tempProfile(gpa: Allocator, io: Io, d: *diag.Diag) Error![]u8 {
    const name = util.fmt(gpa, "anitube-tui-{d}-{d}", .{
        processId(),
        temp_profiles.fetchAdd(1, .monotonic),
    }) catch return error.OutOfMemory;
    defer gpa.free(name);
    const dir = std.Io.Dir.path.join(gpa, &.{ tempRoot(), name }) catch return error.OutOfMemory;
    errdefer gpa.free(dir);
    const cwd = std.Io.Dir.cwd();
    // Рештки попереднього запуску з тим самим pid.
    cwd.deleteTree(io, dir) catch {};
    // Лише для власника: інші користувачі не мають читати cookies тимчасового профілю.
    std.Io.Dir.createDirAbsolute(io, dir, firefox_mod.privateDirPermissions()) catch |err|
        return d.set("не вдалося створити тимчасовий профіль: {s}", .{@errorName(err)});
    return dir;
}

/// Браузер, відкритий на сайті з окремим тимчасовим профілем. Коли значення опускається
/// (`deinit`), браузер закривається, а профіль прибирається.
pub const Browser = struct {
    gpa: Allocator,
    io: Io,
    child_handle: *ChildHandle,
    profile: []u8,
    firefox: bool,
    remote: ?*Remote = null,
    /// User-Agent з протоколу налагодження; копія живе разом із браузером.
    user_agent: []u8 = "",

    /// Відкриває `url` у браузері `program`. Назва програми з «firefox» (і подібними) означає
    /// Firefox, решта вважається Chromium-браузером.
    pub fn launch(gpa: Allocator, io: Io, program_path: []const u8, url: []const u8, d: *diag.Diag) Error!*Browser {
        const profile = try tempProfile(gpa, io, d);
        errdefer {
            std.Io.Dir.cwd().deleteTree(io, profile) catch {};
            gpa.free(profile);
        }
        const firefox = isFirefox(program_path);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.append(gpa, program_path);
        // Аргумент із профілем живе до кінця launch: `spawn` читає argv лише тут.
        const data_dir: ?[]u8 = if (firefox) null else try util.fmt(gpa, "--user-data-dir={s}", .{profile});
        defer if (data_dir) |path| gpa.free(path);
        if (firefox) {
            // --no-remote: окремий процес, а не вкладка в уже відкритому Firefox.
            try argv.appendSlice(gpa, &.{ "--no-remote", "--profile", profile, "--remote-debugging-port=0" });
        } else {
            try argv.appendSlice(gpa, &.{ data_dir.?, "--remote-debugging-port=0", "--no-first-run", "--no-default-browser-check" });
        }
        try argv.append(gpa, url);

        const child = std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            // Окрема група процесів: закриття термінала не вб'є браузер.
            .pgid = if (native_os == .windows) null else 0,
        }) catch |err| return d.set("не вдалося запустити браузер: {s}", .{@errorName(err)});

        const shared = gpa.create(ChildHandle) catch return error.OutOfMemory;
        shared.* = .{ .child = child };
        // Спостерігач дізнається про вихід процесу першим і прибере зомбі.
        if (std.Thread.spawn(.{}, watch, .{ shared, io })) |thread| {
            thread.detach();
        } else |_| {}

        const self = gpa.create(Browser) catch return error.OutOfMemory;
        self.* = .{
            .gpa = gpa,
            .io = io,
            .child_handle = shared,
            .profile = profile,
            .firefox = firefox,
        };
        return self;
    }

    pub fn handle(self: *Browser) *ChildHandle {
        return self.child_handle;
    }

    /// Браузер ще не закрито (ані користувачем, ані через `ChildHandle.stop`).
    pub fn isRunning(self: *Browser) bool {
        return !self.child_handle.exited.load(.acquire);
    }

    /// Чекає, доки браузер відкриє порт налагодження, з'єднується з ним і повертає його User-Agent.
    pub fn connect(self: *Browser, d: *diag.Diag) Error![]const u8 {
        const io = self.io;
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = READY_TIMEOUT, .clock = .awake });
        const ws: Ws = while (true) {
            const expired = Io.Timestamp.now(io, .awake).compare(.gte, deadline.raw);
            const maybe = try self.endpoint();
            if (maybe) |ep| {
                defer self.gpa.free(ep.path);
                if (Ws.open(self.gpa, io, ep.port, ep.path)) |opened| {
                    break opened;
                } else |err| {
                    // Порт міг з'явитися раніше, ніж браузер почав його слухати.
                    if (expired) return d.set("браузер не приймає з'єднання налагодження: {s}", .{@errorName(err)});
                }
            } else {
                if (!self.isRunning()) return d.set("браузер одразу закрився", .{});
                if (expired) return d.set("браузер не відкрив порт налагодження — можливо, це snap або flatpak-збірка; вкажіть інший через --browser", .{});
            }
            std.Io.sleep(io, POLL, .awake) catch unreachable;
        };

        const remote = self.gpa.create(Remote) catch return error.OutOfMemory;
        // closeRemote чекає на покинуті виклики (тайм-аут), перш ніж звільнити з'єднання.
        errdefer self.closeRemote(remote);
        remote.* = .{ .gpa = self.gpa, .io = io, .ws = ws };

        const ua_copy: []u8 = blk: {
            var user_agent: []const u8 = "";
            if (self.firefox) {
                // У BiDi спершу потрібна сесія; на прямому з'єднанні вона обслуговує саме його.
                var caps = jsonx.parse(self.gpa, "{\"capabilities\":{}}") catch return error.OutOfMemory;
                defer caps.deinit();
                var reply = try remote.call(d, "session.new", caps.value);
                defer reply.deinit();
                user_agent = jsonx.str(jsonx.get(jsonx.get(reply.result, "capabilities"), "userAgent")) orelse "";
            } else {
                var empty = jsonx.parse(self.gpa, "{}") catch return error.OutOfMemory;
                defer empty.deinit();
                var reply = try remote.call(d, "Browser.getVersion", empty.value);
                defer reply.deinit();
                user_agent = jsonx.str(jsonx.get(reply.result, "userAgent")) orelse "";
            }
            break :blk self.gpa.dupe(u8, if (user_agent.len == 0) types.USER_AGENT else user_agent) catch return error.OutOfMemory;
        };
        if (self.remote) |old| self.closeRemote(old);
        self.remote = remote;
        errdefer {
            self.gpa.free(ua_copy);
            self.user_agent = "";
        }
        self.user_agent = ua_copy;
        return self.user_agent;
    }

    /// Cookies сайту на цю мить, сортовані за ім'ям.
    pub fn cookies(self: *Browser, d: *diag.Diag, alloc: Allocator) Error![]types.Cookie {
        const remote = self.remote orelse return &.{};
        const method: []const u8 = if (self.firefox) "storage.getCookies" else "Storage.getCookies";
        var empty = jsonx.parse(self.gpa, "{}") catch return error.OutOfMemory;
        defer empty.deinit();
        var reply = try remote.call(d, method, empty.value);
        defer reply.deinit();
        return siteCookies(alloc, reply.result, types.DOMAIN);
    }

    /// Чемне закриття, гарантована зупинка, видалення профілю й звільнення пам'яті.
    pub fn deinit(self: *Browser) void {
        const io = self.io;
        // Чемне закриття дає браузерові прибрати за собою; потім гарантуємо зупинку.
        if (self.remote) |remote| {
            var d = diag.Diag.init(self.gpa);
            defer d.deinit();
            const method: []const u8 = if (self.firefox) "browser.close" else "Browser.close";
            if (jsonx.parse(self.gpa, "{}")) |empty| {
                defer empty.deinit();
                if (remote.call(&d, method, empty.value)) |reply| {
                    var owned = reply;
                    owned.deinit();
                } else |_| {}
            } else |_| {}
            self.closeRemote(remote);
            self.remote = null;
        }
        // Чек ≤3 с на чемне закриття; потім добиваємо.
        const shared = self.child_handle;
        const deadline = Io.Timestamp.now(io, .awake).addDuration(DRAIN_TIMEOUT);
        while (!shared.exited.load(.acquire) and Io.Timestamp.now(io, .awake).compare(.lt, deadline)) {
            std.Io.sleep(io, WATCH_POLL, .awake) catch unreachable;
        }
        if (!shared.exited.load(.acquire)) {
            shared.stop(io);
            // Даємо спостерігачу прибрати процес, щоб безпечно звільнити хендл.
            const kill_deadline = Io.Timestamp.now(io, .awake).addDuration(DRAIN_TIMEOUT);
            while (!shared.exited.load(.acquire) and Io.Timestamp.now(io, .awake).compare(.lt, kill_deadline)) {
                std.Io.sleep(io, WATCH_POLL, .awake) catch unreachable;
            }
        }
        // Профіль видаляється не одразу: Windows тримає файли, поки живі процеси браузера.
        const cwd = std.Io.Dir.cwd();
        for (0..20) |_| {
            const gone = (cwd.statFile(io, self.profile, .{}) catch null) == null;
            if (gone) break;
            if (cwd.deleteTree(io, self.profile)) {
                break;
            } else |_| {
                std.Io.sleep(io, POLL, .awake) catch unreachable;
            }
        }
        if (self.user_agent.len > 0) self.gpa.free(self.user_agent);
        self.gpa.free(self.profile);
        // Хендл не звільняємо: з нього ще може прийти `stop` зі стану входу
        // (наприклад, коли програма завершується). Він малий і живе до кінця процесу.
        self.gpa.destroy(self);
    }

    /// Закриває з'єднання й звільняє `Remote`, давши покинутим викликам дочитати свою відповідь.
    fn closeRemote(self: *Browser, remote: *Remote) void {
        const io = self.io;
        const deadline = Io.Timestamp.now(io, .awake).addDuration(DRAIN_TIMEOUT);
        while (remote.refs.load(.acquire) > 1 and Io.Timestamp.now(io, .awake).compare(.lt, deadline)) {
            std.Io.sleep(io, WATCH_POLL, .awake) catch unreachable;
        }
        if (remote.refs.load(.acquire) > 1) return; // покинутий потік ще в сокеті: лишаємо до кінця процесу
        remote.ws.deinit();
        self.gpa.destroy(remote);
    }

    /// (порт, шлях) WebSocket-адреси браузера, якщо він уже її відкрив.
    fn endpoint(self: *Browser) Allocator.Error!?Endpoint {
        const gpa = self.gpa;
        const file_name: []const u8 = if (self.firefox) "WebDriverBiDiServer.json" else "DevToolsActivePort";
        const path = std.Io.Dir.path.join(gpa, &.{ self.profile, file_name }) catch return error.OutOfMemory;
        defer gpa.free(path);
        const text = readFileSmall(self.io, path, gpa) catch return null;
        defer gpa.free(text);
        if (self.firefox) {
            var parsed = jsonx.parse(gpa, text) catch return null;
            defer parsed.deinit();
            const port = jsonx.uint(jsonx.get(parsed.value, "ws_port")) orelse return null;
            const port16 = std.math.cast(u16, port) orelse return null;
            return .{ .port = port16, .path = try gpa.dupe(u8, "/session") };
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        const port_line = util.trim(lines.next() orelse return null);
        const port = util.parseUnsigned(u16, port_line) orelse return null;
        const path_line = util.trim(lines.next() orelse return null);
        if (path_line.len == 0) return null;
        return .{ .port = port, .path = try gpa.dupe(u8, path_line) };
    }
};

const Endpoint = struct { port: u16, path: []u8 };

fn readFileSmall(io: Io, path: []const u8, alloc: Allocator) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(alloc, .limited(1 << 20));
}

/// Потік-спостерігач: єдиний, хто дочікує процес, — прибирає зомбі й оновлює `exited`.
fn watch(handle: *ChildHandle, io: Io) void {
    if (handle.child) |child| {
        var owned = child;
        _ = owned.wait(io) catch {};
    }
    handle.exited.store(true, .release);
}

/// Відповідь протоколу налагодження: розібране повідомлення з полем `result`.
const Reply = struct {
    parsed: jsonx.Parsed,
    /// Значення поля `result` відповіді (позичене з `parsed`).
    result: jsonx.Value,

    fn deinit(self: *Reply) void {
        self.parsed.deinit();
        self.* = undefined;
    }
};

/// З'єднання з браузером: CDP (ціль «browser») або BiDi (сесія на прямому з'єднанні).
const Remote = struct {
    gpa: Allocator,
    io: Io,
    ws: Ws,
    next_id: u64 = 0,
    /// 1 — власник (`Browser`); кожен виклик у потоці додає одиницю, поки триває.
    refs: std.atomic.Value(u32) = .init(1),

    /// Викликає метод і повертає `result`. Виклик у окремому потоці з тайм-аутом 2 с:
    /// потік, що не встиг, сам прибирає за собою (результат викидає, сокет не закриває).
    fn call(self: *Remote, d: *diag.Diag, method: []const u8, params: jsonx.Value) Error!Reply {
        const io = self.io;
        self.next_id += 1;
        const id = self.next_id;
        // Текст запиту будуємо в головному потоці: після тайм-ауту викликач уже звільнить `params`.
        var request: std.Io.Writer.Allocating = .init(self.gpa);
        defer request.deinit();
        try util.print(&request.writer, "{{\"id\":{d},\"method\":", .{id});
        std.json.Stringify.encodeJsonString(method, .{}, &request.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        try util.writeAll(&request.writer, ",\"params\":");
        std.json.Stringify.value(params, .{}, &request.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        try util.writeAll(&request.writer, "}");
        const text = request.toOwnedSlice() catch return error.OutOfMemory;

        const job = self.gpa.create(Job) catch {
            self.gpa.free(text);
            return error.OutOfMemory;
        };
        job.* = .{ .gpa = self.gpa, .io = io, .remote = self, .request = text, .id = id };
        _ = self.refs.fetchAdd(1, .acq_rel);
        const thread = std.Thread.spawn(.{}, perform, .{job}) catch |err| {
            _ = self.refs.fetchSub(1, .acq_rel);
            self.gpa.free(text);
            self.gpa.destroy(job);
            return d.set("не вдалося почати виклик до браузера: {s}", .{@errorName(err)});
        };
        thread.detach();

        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = IO_TIMEOUT, .clock = .awake });
        job.mutex.lockUncancelable(io);
        while (!job.done) {
            job.cond.waitTimeout(io, &job.mutex, .{ .deadline = deadline }) catch |err| switch (err) {
                error.Canceled => unreachable,
                error.Timeout => {
                    if (job.done) break;
                    // Потік сам прибере за собою, коли дочекається відповіді або обриву.
                    job.taken = true;
                    job.mutex.unlock(io);
                    return d.set("браузер не відповідає: Timeout", .{});
                },
            };
        }
        job.taken = true;
        const outcome = job.result.?;
        const error_text = job.error_text;
        job.mutex.unlock(io);
        self.gpa.destroy(job);

        const parsed = outcome catch |err| {
            if (error_text) |slice| {
                defer self.gpa.free(slice);
                return d.set("{s}: {s}", .{ method, slice });
            }
            return d.set("браузер не відповідає: {s}", .{lostMessage(err)});
        };
        return .{ .parsed = parsed, .result = jsonx.get(parsed.value, "result") };
    }
};

fn lostMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.Timeout => "Timeout",
        error.EndOfStream => "браузер закрив з'єднання",
        else => @errorName(err),
    };
}

/// Один виклик протоколу: його виконує окремий потік, поки головний чекає з тайм-аутом.
const Job = struct {
    gpa: Allocator,
    io: Io,
    remote: *Remote,
    request: []u8,
    id: u64,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    done: bool = false,
    /// Той, хто чекав, уже пішов (тайм-аут): потік сам звільняє результат і себе.
    taken: bool = false,
    result: ?anyerror!jsonx.Parsed = null,
    /// Текст поля `error` відповіді; читає головний потік, якщо встиг.
    error_text: ?[]u8 = null,
};

fn perform(job: *Job) void {
    const io = job.io;
    const remote = job.remote;
    // Замок тримають на всю операцію: покинутий потік не повинен перетинатися з наступним.
    remote.ws.mutex.lockUncancelable(io);
    const outcome = performCall(job);
    remote.ws.mutex.unlock(io);
    job.mutex.lockUncancelable(io);
    job.result = outcome;
    job.done = true;
    const abandoned = job.taken;
    job.cond.signal(io);
    job.mutex.unlock(io);
    if (abandoned) {
        if (outcome) |parsed| {
            var owned = parsed;
            owned.deinit();
        } else |_| {}
        if (job.error_text) |slice| job.gpa.free(slice);
        job.gpa.destroy(job);
    }
    // Останній дотик до `remote`: далі власник може його звільнити.
    _ = remote.refs.fetchSub(1, .acq_rel);
}

fn performCall(job: *Job) anyerror!jsonx.Parsed {
    defer job.gpa.free(job.request);
    try job.remote.ws.send(job.gpa, job.request);
    while (true) {
        const text = try job.remote.ws.receive(job.gpa);
        defer job.gpa.free(text);
        var parsed = jsonx.parse(job.gpa, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue, // не JSON — пропускаємо
        };
        // Події без id і відповіді на інші виклики оминаємо.
        const got = jsonx.uint(jsonx.get(parsed.value, "id"));
        if (got == null or got.? != job.id) {
            parsed.deinit();
            continue;
        }
        const failure = jsonx.get(parsed.value, "error");
        if (failure == .null) return parsed;
        job.error_text = stringifyValue(job.gpa, failure) catch null;
        parsed.deinit();
        return error.Remote;
    }
}

fn stringifyValue(gpa: Allocator, value: jsonx.Value) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{}, &out.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

const CONTINUATION: u8 = 0x0;
const TEXT: u8 = 0x1;
const BINARY: u8 = 0x2;
const CLOSE: u8 = 0x8;
const PING: u8 = 0x9;
const PONG: u8 = 0xA;

/// Джерело байтів: сокет у браузера або курсор у тестах.
const Source = struct {
    ctx: *anyopaque,
    /// Повертає щойно прочитані байти; 0 — кінець.
    read: *const fn (ctx: *anyopaque, buf: []u8) anyerror!usize,
};

/// Мінімальний клієнт WebSocket для браузера на `127.0.0.1`: лише текстові повідомлення, без стиснення.
const Ws = struct {
    fd: Fd,
    io: Io,
    /// Замок на всю обміну: покинутий потік (тайм-аут) може ще дочитувати свою відповідь.
    mutex: Io.Mutex = .init,
    buf: [16384]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn open(gpa: Allocator, io: Io, port: u16, path: []const u8) (Allocator.Error || error{ Timeout, InvalidData, Unexpected, ConnectionRefused, ConnectionResetByPeer })!Ws {
        var self = Ws{ .fd = try socketOpen(), .io = io };
        errdefer self.deinit();
        try socketTimeouts(self.fd);
        try self.connectTo(port);

        // Рукостискання: 16 випадкових байтів у base64 як ключ.
        var key: [16]u8 = undefined;
        Io.random(io, &key);
        var key_b64: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key_b64, &key);
        var request: std.Io.Writer.Allocating = .init(gpa);
        defer request.deinit();
        try util.print(&request.writer, "GET {s} HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: {s}\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n", .{ path, port, key_b64 });
        try self.writeAll(request.written());

        var line: [1024]u8 = undefined;
        const status = try self.readLine(&line);
        if (!util.startsWith(status, "HTTP/1.1 101")) return error.InvalidData;
        // Заголовки читаємо до порожнього рядка; решта буфера лишається для кадрів.
        while ((try self.readLine(&line)).len != 0) {}
        return self;
    }

    fn deinit(self: *Ws) void {
        switch (native_os) {
            .windows => _ = wsa.closesocket(self.fd),
            else => _ = posix.system.close(self.fd),
        }
    }

    fn connectTo(self: *Ws, port: u16) (error{ Timeout, Unexpected, ConnectionRefused, ConnectionResetByPeer })!void {
        switch (native_os) {
            .windows => {
                var addr = std.os.windows.ws2_32.sockaddr.in{
                    .port = std.mem.nativeToBig(u16, port),
                    .addr = std.mem.nativeToBig(u32, 0x7F000001),
                };
                if (wsa.connect(self.fd, @ptrCast(&addr), @sizeOf(std.os.windows.ws2_32.sockaddr.in)) == socket_error) {
                    return wsaError();
                }
            },
            else => {
                var addr = posix.sockaddr.in{
                    .port = std.mem.nativeToBig(u16, port),
                    .addr = std.mem.nativeToBig(u32, 0x7F000001),
                };
                while (true) switch (posix.errno(posix.system.connect(self.fd, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)))) {
                    .SUCCESS => return,
                    .INTR => continue,
                    .AGAIN => return error.Timeout,
                    .CONNREFUSED => return error.ConnectionRefused,
                    .TIMEDOUT => return error.Timeout,
                    else => return error.Unexpected,
                };
            },
        }
    }

    /// Джерело для `decode` — власний буфер цього з'єднання.
    fn source(self: *Ws) Source {
        return .{ .ctx = self, .read = sourceRead };
    }

    fn sourceRead(ctx: *anyopaque, buf: []u8) anyerror!usize {
        const self: *Ws = @ptrCast(@alignCast(ctx));
        return self.readSome(buf);
    }

    fn readSome(self: *Ws, buf: []u8) (error{ Timeout, Unexpected, ConnectionRefused, ConnectionResetByPeer })!usize {
        if (self.start == self.end) {
            self.start = 0;
            self.end = try sysRead(self.fd, &self.buf);
            if (self.end == 0) return 0; // кінець з'єднання
        }
        const n = @min(buf.len, self.end - self.start);
        @memcpy(buf[0..n], self.buf[self.start..][0..n]);
        self.start += n;
        return n;
    }

    /// Рядок без `\r\n`; зайве — `error.InvalidData`.
    fn readLine(self: *Ws, buf: []u8) (Allocator.Error || error{ Timeout, Unexpected, InvalidData, ConnectionRefused, ConnectionResetByPeer })![]const u8 {
        var n: usize = 0;
        while (true) {
            var byte: [1]u8 = undefined;
            if (try self.readSome(&byte) == 0) return error.Unexpected;
            if (byte[0] == '\n') {
                if (n > 0 and buf[n - 1] == '\r') n -= 1;
                return buf[0..n];
            }
            if (n == buf.len) return error.InvalidData;
            buf[n] = byte[0];
            n += 1;
        }
    }

    fn writeAll(self: *Ws, bytes: []const u8) (Allocator.Error || error{ Timeout, Unexpected, ConnectionRefused, ConnectionResetByPeer })!void {
        var rest = bytes;
        while (rest.len > 0) {
            switch (native_os) {
                .windows => {
                    const chunk: c_int = @intCast(@min(rest.len, std.math.maxInt(c_int)));
                    const sent = wsa.send(self.fd, rest.ptr, chunk, 0);
                    if (sent == socket_error) return wsaError();
                    rest = rest[@intCast(sent)..];
                },
                else => {
                    const rc = posix.system.write(self.fd, rest.ptr, rest.len);
                    switch (posix.errno(rc)) {
                        .SUCCESS => {
                            const sent: usize = @intCast(rc);
                            if (sent == 0) return error.Unexpected;
                            rest = rest[sent..];
                        },
                        .AGAIN => return error.Timeout,
                        .INTR => continue,
                        else => return error.Unexpected,
                    }
                },
            }
        }
    }

    /// Надсилає текстовий кадр (замаскований, як і належить клієнту).
    fn send(self: *Ws, gpa: Allocator, text: []const u8) (Allocator.Error || error{ Timeout, Unexpected, ConnectionRefused, ConnectionResetByPeer })!void {
        const f = try frame(gpa, self.io, TEXT, text);
        defer gpa.free(f);
        try self.writeAll(f);
    }

    /// Наступне текстове повідомлення; на ping відповідає сам.
    fn receive(self: *Ws, gpa: Allocator) anyerror![]u8 {
        var message: std.ArrayList(u8) = .empty;
        errdefer message.deinit(gpa);
        var src = self.source();
        while (true) {
            const f = try decode(gpa, &src);
            defer gpa.free(f.payload);
            switch (f.opcode) {
                TEXT, BINARY, CONTINUATION => {
                    if (f.opcode != CONTINUATION) message.clearRetainingCapacity();
                    try message.appendSlice(gpa, f.payload);
                    if (f.fin) return message.toOwnedSlice(gpa);
                },
                PING => {
                    const pong = try frame(gpa, self.io, PONG, f.payload);
                    defer gpa.free(pong);
                    try self.writeAll(pong);
                },
                PONG => {},
                CLOSE => return error.EndOfStream,
                else => {},
            }
        }
    }
};

const Fd = if (native_os == .windows) usize else posix.socket_t;
const socket_error: c_int = -1;

const wsa = if (native_os == .windows) struct {
    extern "ws2_32" fn WSAStartup(wVersionRequested: c_ushort, lpWSAData: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn socket(af: c_int, sock_type: c_int, protocol: c_int) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, name: *const std.os.windows.ws2_32.sockaddr, namelen: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) c_int;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(s: usize, level: c_int, optname: c_int, optval: [*]const u8, optlen: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
} else struct {};

/// WSAStartup достатньо одного разу на процес; повторні виклики безшкідливі.
var wsa_started: std.atomic.Value(bool) = .init(false);

fn wsaError() error{ Timeout, Unexpected, ConnectionRefused, ConnectionResetByPeer } {
    return switch (wsa.WSAGetLastError()) {
        10035, 10060 => error.Timeout, // WSAEWOULDBLOCK / WSAETIMEDOUT
        10061 => error.ConnectionRefused, // WSAECONNREFUSED
        10054 => error.ConnectionResetByPeer, // WSAECONNRESET
        else => error.Unexpected,
    };
}

fn socketOpen() (error{Unexpected})!Fd {
    switch (native_os) {
        .windows => {
            if (!wsa_started.swap(true, .acq_rel)) {
                var data: [512]u8 align(8) = undefined;
                _ = wsa.WSAStartup(0x0202, &data);
            }
            const wsock = std.os.windows.ws2_32;
            const s = wsa.socket(wsock.AF.INET, wsock.SOCK.STREAM, wsock.IPPROTO.TCP);
            if (s == std.math.maxInt(usize)) return error.Unexpected;
            return s;
        },
        else => {
            const rc = posix.system.socket(posix.AF.INET, posix.SOCK.STREAM, posix.IPPROTO.TCP);
            switch (posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                else => return error.Unexpected,
            }
        },
    }
}

/// Тайм-аут на читання й запис: 2 с (на posix — timeval, на Windows — мілісекунди).
fn socketTimeouts(fd: Fd) (error{Unexpected})!void {
    switch (native_os) {
        .windows => {
            const ms: u32 = @intCast(IO_TIMEOUT.toMilliseconds());
            const wsock = std.os.windows.ws2_32;
            if (wsa.setsockopt(fd, wsock.SOL.SOCKET, wsock.SO.RCVTIMEO, std.mem.asBytes(&ms), @sizeOf(u32)) == socket_error) return error.Unexpected;
            if (wsa.setsockopt(fd, wsock.SOL.SOCKET, wsock.SO.SNDTIMEO, std.mem.asBytes(&ms), @sizeOf(u32)) == socket_error) return error.Unexpected;
        },
        else => {
            const tv = posix.timeval{ .sec = 2, .usec = 0 };
            posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch return error.Unexpected;
            posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch return error.Unexpected;
        },
    }
}

fn sysRead(fd: Fd, buf: []u8) (error{ Timeout, Unexpected, ConnectionRefused, ConnectionResetByPeer })!usize {
    switch (native_os) {
        .windows => {
            const got = wsa.recv(fd, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))), 0);
            if (got == 0) return 0; // кінець з'єднання
            if (got == socket_error) return wsaError();
            return @intCast(got);
        },
        else => {
            while (true) {
                const rc = posix.system.read(fd, buf.ptr, buf.len);
                switch (posix.errno(rc)) {
                    .SUCCESS => return @intCast(rc),
                    .AGAIN => return error.Timeout,
                    .INTR => continue,
                    .CONNRESET => return error.Unexpected,
                    else => return error.Unexpected,
                }
            }
        },
    }
}

/// Кадр клієнта — завжди замаскований (RFC 6455 §5.1).
fn frame(gpa: Allocator, io: Io, opcode: u8, payload: []const u8) Allocator.Error![]u8 {
    const len = payload.len;
    const extra: usize = if (len < 126) 0 else if (len <= 0xFFFF) 2 else 8;
    const out = try gpa.alloc(u8, 2 + extra + 4 + len);
    out[0] = 0x80 | opcode;
    var pos: usize = 2;
    if (len < 126) {
        out[1] = 0x80 | @as(u8, @intCast(len));
    } else if (len <= 0xFFFF) {
        out[1] = 0x80 | 126;
        std.mem.writeInt(u16, out[2..4], @intCast(len), .big);
        pos = 4;
    } else {
        out[1] = 0x80 | 127;
        std.mem.writeInt(u64, out[2..10], len, .big);
        pos = 10;
    }
    // У 0.17 криптовий генератор живе в `Io` (замість std.crypto.random).
    var mask: [4]u8 = undefined;
    Io.random(io, &mask);
    @memcpy(out[pos..][0..4], &mask);
    pos += 4;
    for (payload, 0..) |byte, i| out[pos + i] = byte ^ mask[i % 4];
    return out;
}

/// (opcode, fin, вміст) кадру сервера; замасковані кадри теж розпізнаються.
fn decode(gpa: Allocator, src: *Source) anyerror!Frame {
    var head: [2]u8 = undefined;
    try readExact(src, &head);
    const masked = head[1] & 0x80 != 0;
    var len: u64 = head[1] & 0x7F;
    switch (len) {
        126 => {
            var bytes: [2]u8 = undefined;
            try readExact(src, &bytes);
            len = std.mem.readInt(u16, &bytes, .big);
        },
        127 => {
            var bytes: [8]u8 = undefined;
            try readExact(src, &bytes);
            len = std.mem.readInt(u64, &bytes, .big);
        },
        else => {},
    }
    // Довжину перевіряємо до виділення пам'яті: зламаний кадр не має з'їсти купу.
    if (len > MAX_FRAME) return error.InvalidData;
    var mask: [4]u8 = undefined;
    if (masked) try readExact(src, &mask);
    const payload = try gpa.alloc(u8, @intCast(len));
    errdefer gpa.free(payload);
    try readExact(src, payload);
    if (masked) {
        for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
    }
    return .{ .opcode = head[0] & 0x0F, .fin = head[0] & 0x80 != 0, .payload = payload };
}

const Frame = struct { opcode: u8, fin: bool, payload: []u8 };

fn readExact(src: *Source, buf: []u8) anyerror!void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = try src.read(src.ctx, buf[done..]);
        if (n == 0) return error.Unexpected; // з'єднання обірвалося серед кадру
        done += n;
    }
}

/// З відповіді CDP `Storage.getCookies` або BiDi `storage.getCookies` — cookies домену `site`.
/// CDP value — рядок; BiDi — об'єкт { type: "string"|"base64", value } (base64 → UTF-8).
/// Відкидаються: чужі домени, імена/значення з символами поза 0x21..0x7E або ; , \ пробіл,
/// і іррелевантні (аналітика та захист Cloudflare).
pub fn siteCookies(alloc: Allocator, result: jsonx.Value, site: []const u8) Allocator.Error![]types.Cookie {
    var out: std.ArrayList(types.Cookie) = .empty;
    errdefer {
        for (out.items) |cookie| {
            alloc.free(cookie.name);
            alloc.free(cookie.value);
        }
        out.deinit(alloc);
    }
    for (jsonx.array(jsonx.get(result, "cookies"))) |cookie| {
        var domain = jsonx.str(jsonx.get(cookie, "domain")) orelse continue;
        while (domain.len > 0 and domain[0] == '.') domain = domain[1..];
        if (!util.eql(domain, site)) continue;
        const name = jsonx.str(jsonx.get(cookie, "name")) orelse continue;
        const value = (try cookieValue(alloc, jsonx.get(cookie, "value"))) orelse continue;
        // Заголовок Cookie не терпить керувальних символів, пропусків і роздільників.
        if (!plain(name) or !plain(value) or auth.Session.irrelevant(name)) {
            alloc.free(value);
            continue;
        }
        // Спочатку додаємо зі значенням, щоб помилка пам'яті не загубила його.
        try out.append(alloc, .{ .name = "", .value = value });
        out.items[out.items.len - 1].name = try alloc.dupe(u8, name);
    }
    std.mem.sort(types.Cookie, out.items, {}, cookieLess);
    return out.toOwnedSlice(alloc);
}

fn cookieLess(_: void, a: types.Cookie, b: types.Cookie) bool {
    const by_name = std.mem.order(u8, a.name, b.name);
    if (by_name != .eq) return by_name == .lt;
    return std.mem.order(u8, a.value, b.value) == .lt;
}

/// Значення cookie, скопійоване в `alloc`; нерозпізнане — `null`.
fn cookieValue(alloc: Allocator, value: jsonx.Value) Allocator.Error!?[]u8 {
    switch (value) {
        // CDP віддає значення рядком.
        .string => |s| return try alloc.dupe(u8, s),
        // BiDi — як BytesValue.
        .object => {
            const kind = jsonx.str(jsonx.get(value, "type")) orelse return null;
            const raw = jsonx.str(jsonx.get(value, "value")) orelse return null;
            if (util.eql(kind, "string")) return try alloc.dupe(u8, raw);
            if (util.eql(kind, "base64")) {
                const decoded = (try decodeBase64(alloc, raw)) orelse return null;
                defer alloc.free(decoded);
                return try lossyUtf8(alloc, decoded);
            }
            return null;
        },
        else => return null,
    }
}

fn decodeBase64(alloc: Allocator, raw: []const u8) Allocator.Error!?[]u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(raw) catch return null;
    const buf = try alloc.alloc(u8, size);
    errdefer alloc.free(buf);
    decoder.decode(buf, raw) catch return null;
    return buf;
}

/// Приблизний UTF-8: нечитабельні послідовності замінює на U+FFFD (як `from_utf8_lossy`).
fn lossyUtf8(alloc: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        };
        if (i + len > bytes.len) {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        }
        _ = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
            try out.appendSlice(alloc, "\xEF\xBF\xBD");
            i += 1;
            continue;
        };
        try out.appendSlice(alloc, bytes[i..][0..len]);
        i += len;
    }
    return out.toOwnedSlice(alloc);
}

fn plain(s: []const u8) bool {
    for (s) |b| {
        if (b < 0x21 or b > 0x7E) return false;
        if (b == ';' or b == ',' or b == '\\') return false;
    }
    return true;
}

test "frames_round_trip_in_every_length_form" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    for ([_]usize{ 0, 5, 125, 126, 70000 }) |len| {
        const payload = try a.alloc(u8, len);
        defer a.free(payload);
        for (payload, 0..) |*byte, i| byte.* = @intCast(i % 251);
        const sent = try frame(a, io, TEXT, payload);
        defer a.free(sent);
        var cursor = Cursor{ .data = sent };
        var src = cursor.source();
        const decoded = try decode(a, &src);
        defer a.free(decoded.payload);
        try std.testing.expectEqual(TEXT, decoded.opcode);
        try std.testing.expectEqual(true, decoded.fin);
        try std.testing.expectEqualSlices(u8, payload, decoded.payload);
        try std.testing.expectEqual(sent.len, cursor.pos);
    }
}

test "server_frames_are_read_unmasked_and_masked" {
    const a = std.testing.allocator;
    const unmasked = [_]u8{ 0x81, 0x02, 'o', 'k' };
    {
        var cursor = Cursor{ .data = &unmasked };
        var src = cursor.source();
        const decoded = try decode(a, &src);
        defer a.free(decoded.payload);
        try std.testing.expectEqual(TEXT, decoded.opcode);
        try std.testing.expectEqual(true, decoded.fin);
        try std.testing.expectEqualStrings("ok", decoded.payload);
    }
    const masked = [_]u8{ 0x81, 0x82, 1, 2, 3, 4, 'o' ^ 1, 'k' ^ 2 };
    {
        var cursor = Cursor{ .data = &masked };
        var src = cursor.source();
        const decoded = try decode(a, &src);
        defer a.free(decoded.payload);
        try std.testing.expectEqual(TEXT, decoded.opcode);
        try std.testing.expectEqual(true, decoded.fin);
        try std.testing.expectEqualStrings("ok", decoded.payload);
    }
    const fragmented = [_]u8{ 0x01, 0x01, 'a', 0x80, 0x01, 'b' };
    {
        var cursor = Cursor{ .data = &fragmented };
        var src = cursor.source();
        const first = try decode(a, &src);
        defer a.free(first.payload);
        try std.testing.expectEqual(TEXT, first.opcode);
        try std.testing.expectEqual(false, first.fin);
        try std.testing.expectEqualStrings("a", first.payload);
        const second = try decode(a, &src);
        defer a.free(second.payload);
        try std.testing.expectEqual(CONTINUATION, second.opcode);
        try std.testing.expectEqual(true, second.fin);
        try std.testing.expectEqualStrings("b", second.payload);
    }
}

test "oversized_frame_is_rejected_without_allocating" {
    const a = std.testing.allocator;
    // Оголошена довжина 2^60 байтів.
    const head = [_]u8{ 0x81, 127, 0x10, 0, 0, 0, 0, 0, 0, 0 };
    var cursor = Cursor{ .data = &head };
    var src = cursor.source();
    try std.testing.expectError(error.InvalidData, decode(a, &src));
}

test "site_cookies_come_from_both_protocols_for_the_site_only" {
    const a = std.testing.allocator;
    const cdp_text = "{\"cookies\":[" ++
        "{\"name\":\"_ga\",\"value\":\"GA1\",\"domain\":\".anitube.in.ua\"}," ++
        "{\"name\":\"PHPSESSID\",\"value\":\"abc\",\"domain\":\"anitube.in.ua\"}," ++
        "{\"name\":\"other\",\"value\":\"x\",\"domain\":\"ashdi.vip\"}," ++
        "{\"name\":\"bad;name\",\"value\":\"x\",\"domain\":\"anitube.in.ua\"}," ++
        "{\"name\":\"space\",\"value\":\"a b\",\"domain\":\"anitube.in.ua\"}" ++
        "]}";
    {
        var parsed = try jsonx.parse(a, cdp_text);
        defer parsed.deinit();
        const got = try siteCookies(a, parsed.value, types.DOMAIN);
        defer {
            for (got) |cookie| {
                a.free(cookie.name);
                a.free(cookie.value);
            }
            a.free(got);
        }
        // Аналітичний _ga лишається в браузері.
        try std.testing.expectEqual(@as(usize, 1), got.len);
        try std.testing.expectEqualStrings("PHPSESSID", got[0].name);
        try std.testing.expectEqualStrings("abc", got[0].value);
    }
    const bidi_text = "{\"cookies\":[" ++
        "{\"name\":\"PHPSESSID\",\"value\":{\"type\":\"string\",\"value\":\"abc\"},\"domain\":\"anitube.in.ua\",\"expiry\":-1}," ++
        "{\"name\":\"raw\",\"value\":{\"type\":\"base64\",\"value\":\"eHg=\"},\"domain\":\".anitube.in.ua\"}" ++
        "]}";
    {
        var parsed = try jsonx.parse(a, bidi_text);
        defer parsed.deinit();
        const got = try siteCookies(a, parsed.value, types.DOMAIN);
        defer {
            for (got) |cookie| {
                a.free(cookie.name);
                a.free(cookie.value);
            }
            a.free(got);
        }
        try std.testing.expectEqual(@as(usize, 2), got.len);
        try std.testing.expectEqualStrings("PHPSESSID", got[0].name);
        try std.testing.expectEqualStrings("abc", got[0].value);
        try std.testing.expectEqualStrings("raw", got[1].name);
        try std.testing.expectEqualStrings("xx", got[1].value);
    }
    for ([_][]const u8{ "{\"cookies\":[]}", "{}" }) |text| {
        var parsed = try jsonx.parse(a, text);
        defer parsed.deinit();
        const got = try siteCookies(a, parsed.value, types.DOMAIN);
        defer if (got.len > 0) a.free(got);
        try std.testing.expectEqual(@as(usize, 0), got.len);
    }
}

test "firefox_is_recognized_by_program_name" {
    for ([_][]const u8{ "firefox", "/usr/bin/firefox-esr", "C:\\Firefox\\firefox.exe", "librewolf", "zen-browser" }) |name| {
        try std.testing.expect(isFirefox(name));
    }
    for ([_][]const u8{ "chromium", "google-chrome-stable", "msedge.exe", "brave", "brave-browser" }) |name| {
        try std.testing.expect(!isFirefox(name));
    }
}

/// Джерело байтів для тестів `decode`: звичайний буфер із позицією.
const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn source(self: *Cursor) Source {
        return .{ .ctx = self, .read = read };
    }

    fn read(ctx: *anyopaque, buf: []u8) anyerror!usize {
        const self: *Cursor = @ptrCast(@alignCast(ctx));
        const n = @min(buf.len, self.data.len - self.pos);
        @memcpy(buf[0..n], self.data[self.pos..][0..n]);
        self.pos += n;
        return n;
    }
};
