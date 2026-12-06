//! Запуск зовнішнього відеоплеєра (типово mpv).

const std = @import("std");
const builtin = @import("builtin");
const util = @import("util.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = diag.Error;

/// Рядок стану mpv: `AV: 00:01:02 / 00:23:50 (4%)`.
pub const Progress = struct {
    /// Те, що показується: `00:01:02 / 00:23:50 (4%)` або `пауза …` (без виділення пам'яті).
    buf: [128]u8 = undefined,
    len: usize = 0,
    /// Місце у відео та його тривалість у секундах, якщо mpv їх знає.
    pos: ?f64 = null,
    duration: ?f64 = null,

    pub fn text(self: *const Progress) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Player = struct {
    gpa: Allocator,
    io: Io,
    program: []u8,
    mpv: bool,

    /// Пріоритет: `--player`, змінна `ANITUBE_PLAYER`, mpv поруч із програмою, `mpv` з PATH.
    pub fn init(gpa: Allocator, io: Io, explicit: ?[]const u8) Allocator.Error!Player {
        var program: ?[]u8 = null;
        if (explicit) |e| {
            if (e.len > 0) program = try util.dupe(gpa, e);
        }
        if (program == null) {
            if (try util.env(gpa, "ANITUBE_PLAYER")) |value| {
                defer gpa.free(value);
                if (value.len > 0) program = try util.dupe(gpa, value);
            }
        }
        if (program == null) {
            if (try bundledMpv(gpa, io)) |bundled| {
                defer gpa.free(bundled);
                program = try util.dupe(gpa, bundled);
            }
        }
        const chosen = program orelse try util.dupe(gpa, "mpv");
        const mpv = isMpv(chosen);
        return .{ .gpa = gpa, .io = io, .program = chosen, .mpv = mpv };
    }

    pub fn deinit(self: *Player) void {
        self.gpa.free(self.program);
        self.* = undefined;
    }

    pub fn name(self: *const Player) []const u8 {
        return self.program;
    }

    /// Запускає плеєр у фоні. Вивід mpv читається, щоб знати, чим скінчилося відтворення.
    /// Заголовки й субтитри хостингу отримує лише mpv: іншим плеєрам передається тільки посилання.
    /// `start` — з якої секунди почати (лише mpv): так продовжують недосмотрену серію.
    pub fn spawn(self: *Player, d: *diag.Diag, stream: *const types.Stream, title: []const u8, start: ?f64) Error!*std.process.Child {
        // Адреса від хостингу стоїть в argv останньою: не http(s) — і плеєр прочитав би
        // її як власний параметр (`--log-file=…`).
        if (!util.startsWith(stream.url, "https://") and !util.startsWith(stream.url, "http://")) {
            return d.set("хостинг віддав непідтримуване посилання на відео", .{});
        }
        // Аргументи — в тимчасовій арені: spawn копіює їх собі, після повернення арену звільнено.
        var argv_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer argv_arena.deinit();
        const a = argv_arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.program);
        if (self.mpv) {
            try argv.append(a, try util.fmt(a, "--force-media-title={s}", .{title}));
            try argv.append(a, "--ytdl=no");
            if (start) |s| {
                try argv.append(a, try util.fmt(a, "--start={d:.3}", .{s}));
            }
            for (stream.headers) |header| {
                try argv.append(a, switch (headerName(header.name)) {
                    .referer => try util.fmt(a, "--referrer={s}", .{header.value}),
                    .user_agent => try util.fmt(a, "--user-agent={s}", .{header.value}),
                    .other => try util.fmt(a, "--http-header-fields-append={s}: {s}", .{ header.name, header.value }),
                });
            }
            for (stream.audio) |track| {
                try argv.append(a, try util.fmt(a, "--audio-file={s}", .{track}));
            }
            for (stream.subtitles) |subtitle| {
                try argv.append(a, try util.fmt(a, "--sub-file={s}", .{subtitle}));
            }
            if (stream.subtitle_delay_ms != 0) {
                const delay = @as(f64, @floatFromInt(stream.subtitle_delay_ms)) / 1000.0;
                try argv.append(a, try util.fmt(a, "--sub-delay={d}", .{delay}));
            }
        }
        // Для mpv `--` завершує параметри: далі лише адреса.
        if (self.mpv) try argv.append(a, "--");
        try argv.append(a, stream.url);

        const child = std.process.spawn(self.io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |err| {
            if (err == error.FileNotFound) {
                return d.set(
                    "Плеєр «{s}» не знайдено. Встановіть mpv (https://mpv.io/installation/) або вкажіть --player",
                    .{self.program},
                );
            }
            return d.set("не вдалося запустити «{s}»: {s}", .{ self.program, @errorName(err) });
        };
        const heap = try self.gpa.create(std.process.Child);
        heap.* = child;
        return heap;
    }
};

const HeaderName = enum { referer, user_agent, other };

fn headerName(name: []const u8) HeaderName {
    if (util.eqlIgnoreCase(name, "Referer")) return .referer;
    if (util.eqlIgnoreCase(name, "User-Agent")) return .user_agent;
    return .other;
}

fn isMpv(program: []const u8) bool {
    // Хвостове ім'я без розширення дорівнює mpv — ігноруючи регістр.
    return util.eqlIgnoreCase(std.fs.path.stem(program), "mpv");
}

/// Портативний mpv, покладений поруч із anitube-tui (зручно для Windows).
fn bundledMpv(gpa: Allocator, io: Io) Allocator.Error!?[]u8 {
    var buffer: [1024]u8 = undefined;
    const len = std.process.executablePath(io, &buffer) catch return null;
    const exe = buffer[0..len];
    const dir = std.fs.path.dirname(exe) orelse ".";
    const name: []const u8 = if (builtin.os.tag == .windows) "mpv.exe" else "mpv";
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (stat.kind != .file) return null;
    return @as(?[]u8, try util.dupe(gpa, path));
}

fn startsWithAny(line: []const u8, prefixes: []const []const u8) ?[]const u8 {
    for (prefixes) |prefix| {
        if (util.startsWith(line, prefix)) return line[prefix.len..];
    }
    return null;
}

/// Рядок стану mpv → прогрес; `null` для всього іншого.
pub fn progress(line: []const u8) ?Progress {
    var rest = line;
    var paused = false;
    if (util.startsWith(rest, "(Paused) ")) {
        paused = true;
        rest = rest["(Paused) ".len..];
    }
    rest = if (util.startsWith(rest, "(Buffering) ")) rest["(Buffering) ".len..] else rest;
    rest = startsWithAny(rest, &.{ "AV: ", "A: ", "V: " }) orelse return null;
    const end = if (util.indexOf(rest, ")")) |i| i + 1 else rest.len;
    const time = util.trim(rest[0..end]);
    var result: Progress = .{};
    if (util.splitOnce(time, " / ")) |parts| {
        result.pos = seconds(parts.head);
        const duration_part = util.splitAny(parts.tail, "(").head;
        result.duration = seconds(util.trim(duration_part));
    } else {
        result.pos = seconds(time);
    }
    // Запис у фіксований буфер без виділення пам'яті.
    var fba: [160]u8 = undefined;
    var fixed = std.Io.Writer.fixed(&fba);
    if (paused) {
        util.print(&fixed, "пауза {s}", .{time}) catch return null;
    } else {
        util.print(&fixed, "{s}", .{time}) catch return null;
    }
    const written = fixed.buffered();
    if (written.len > result.buf.len) return null;
    @memcpy(result.buf[0..written.len], written);
    result.len = written.len;
    return result;
}

/// `00:01:02`, `1:02:03`, `02:03` або `62.5` → секунди; усе інше (`--`, порожнече) — `null`.
pub fn seconds(text: []const u8) ?f64 {
    var total: f64 = 0;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |part| {
        const value = std.fmt.parseFloat(f64, util.trim(part)) catch return null;
        total = total * 60.0 + value;
    }
    return total;
}

/// Причина виходу mpv: `Exiting... (End of file)` → `End of file`.
pub fn exitReason(line: []const u8) ?[]const u8 {
    if (!util.startsWith(line, "Exiting... (")) return null;
    const rest = line["Exiting... (".len..];
    if (!util.endsWith(rest, ")")) return null;
    return rest[0 .. rest.len - 1];
}

const fixtures = struct {};

test "status line gives place and duration" {
    const p = progress("AV: 00:01:02 / 00:23:50 (4%)").?;
    try std.testing.expectEqualStrings("00:01:02 / 00:23:50 (4%)", p.text());
    try std.testing.expectEqual(@as(?f64, 62), p.pos);
    try std.testing.expectEqual(@as(?f64, 1430), p.duration);
    const paused = progress("(Paused) A: 1:02:03 / 2:00:00 (52%)").?;
    try std.testing.expectEqualStrings("пауза 1:02:03 / 2:00:00 (52%)", paused.text());
    try std.testing.expectEqual(@as(?f64, 3723), paused.pos);
    try std.testing.expectEqual(@as(?f64, 7200), paused.duration);
    // Невідома тривалість: місце є, тривалість — нуль.
    const buffering = progress("(Buffering) V: 00:00:03 / 00:00:00 (0%)").?;
    try std.testing.expectEqual(@as(?f64, 3), buffering.pos);
    try std.testing.expectEqual(@as(?f64, 0), buffering.duration);
    const unknown = progress("AV: -- / -- (--%)").?;
    try std.testing.expect(unknown.pos == null and unknown.duration == null);
}

test "other output is not progress" {
    try std.testing.expect(progress("Exiting... (Quit)") == null);
    try std.testing.expect(progress("● Audio  --aid=1") == null);
    try std.testing.expect(progress("(Paused) 00:00:01 / 00:00:02 (50%)") == null);
}

test "exit reasons" {
    try std.testing.expectEqualStrings("End of file", exitReason("Exiting... (End of file)").?);
    try std.testing.expectEqualStrings("Quit", exitReason("Exiting... (Quit)").?);
    try std.testing.expect(exitReason("Exiting...") == null);
    try std.testing.expect(exitReason("AV: 00:00:01 / 00:00:02 (50%)") == null);
}
