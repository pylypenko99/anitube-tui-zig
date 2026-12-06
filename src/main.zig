//! anitube-tui — термінальний клієнт для anitube.in.ua.

const std = @import("std");
const app_mod = @import("app.zig");
const auth = @import("auth.zig");
const browser = @import("browser.zig");
const history = @import("history.zig");
const player_mod = @import("player.zig");
const site_mod = @import("site.zig");
const tui = @import("tui.zig");
const util = @import("util.zig");

const version = @import("build_info").version;

const USAGE =
    "anitube-tui — перегляд anitube.in.ua у терміналі\n" ++
    "\n" ++
    "Використання: anitube-tui [--player <програма>] [--browser <програма>]\n" ++
    "\n" ++
    "  --player <програма>   відеоплеєр (типово mpv; або змінна ANITUBE_PLAYER)\n" ++
    "  --browser <програма>  браузер для входу на сайт (типово Firefox або Chromium\n" ++
    "                        з системи; або змінна ANITUBE_BROWSER)\n" ++
    "  -h, --help           ця довідка\n" ++
    "  -V, --version        версія\n" ++
    "\n" ++
    "Клавіші описано в самій програмі: натисніть ?.\n";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    // Windows: рядки програми — в UTF-8; консоль перемикається на весь час роботи.
    tui.useUtf8Console();
    defer tui.restoreConsole();

    var args_list: std.ArrayList([]const u8) = .empty;
    var it = try std.process.Args.Iterator.initAllocator(init.minimal.args, arena);
    defer it.deinit();
    _ = it.next(); // ім'я програми
    while (it.next()) |arg| {
        const copy = try arena.dupe(u8, arg);
        args_list.append(arena, copy) catch {};
    }

    const parsed = app_mod.parseArgs(args_list.items) catch |err| switch (err) {
        error.MissingPlayer => fail("--player: не вказано програму", 2),
        error.MissingBrowser => fail("--browser: не вказано програму", 2),
        error.OutOfMemory => fail("Не вистачило пам'яті", 1),
        error.Unknown => {
            const unknown = unknownArg(args_list.items) orelse "";
            std.debug.print("Невідомий параметр: {s}\n\n{s}", .{ unknown, USAGE });
            exit(2);
        },
    };
    if (parsed.help) {
        writeStdout(io, USAGE ++ "\n");
        return;
    }
    if (parsed.version) {
        writeStdout(io, "anitube-tui " ++ version ++ "\n");
        return;
    }

    const session = auth.Session.load(gpa, io) catch null;
    const site_ptr = site_mod.Site.create(gpa, io, session) catch
        fail("Не вистачило пам'яті", 1);
    if (session) |value| {
        var owned = value;
        owned.deinit(gpa);
    }

    const player_value = player_mod.Player.init(gpa, io, parsed.player) catch
        fail("Не вистачило пам'яті", 1);
    const browser_program = browser.program(gpa, io, parsed.browser) catch null;

    const hist = history.History.load(gpa, io) catch fail("Не вистачило пам'яті", 1);
    const app = app_mod.App.create(gpa, io, site_ptr, player_value, browser_program, hist) catch
        fail("Не вистачило пам'яті", 1);

    var terminal = tui.Terminal.init(io) catch {
        std.debug.print("Не вдалося підготувати термінал\n", .{});
        app.deinit();
        exit(1);
    };
    app.run(&terminal) catch {
        terminal.deinit();
        const message = app.d.message();
        std.debug.print("Помилка: {s}\n", .{message});
        app.deinit();
        exit(1);
    };
    terminal.deinit();
    app.deinit();
    // Фонові завдання можуть ще тримати мережу/арени; не даємо
    // деініціалізатору алокатора змагатися з ними — процес завершує ОС.
    exit(0);
}

fn fail(message: []const u8, code: u8) noreturn {
    std.debug.print("{s}\n", .{message});
    exit(code);
}

/// Вихід із поверненням кодової сторінки консолі (defer при `exit` не виконується).
fn exit(code: u8) noreturn {
    tui.restoreConsole();
    std.process.exit(code);
}

/// Перший аргумент, який `parseArgs` не приймає (з урахуванням значень прапорців).
fn unknownArg(args: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (util.eql(arg, "-h") or util.eql(arg, "--help") or
            util.eql(arg, "-V") or util.eql(arg, "--version") or
            util.startsWith(arg, "--player=") or util.startsWith(arg, "--browser="))
        {
            continue;
        }
        if (util.eql(arg, "--player") or util.eql(arg, "--browser")) {
            i += 1; // значення прапорця
            continue;
        }
        return arg;
    }
    return null;
}

fn writeStdout(io: std.Io, bytes: []const u8) void {
    var file = std.Io.File.stdout();
    file.writeStreamingAll(io, bytes) catch {};
}
