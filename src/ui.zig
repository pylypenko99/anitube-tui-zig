//! Відмальовування інтерфейсу на `tui.Screen`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const app = @import("app.zig");
const auth = @import("auth.zig");
const types = @import("types.zig");
const history = @import("history.zig");
const tui = @import("tui.zig");
const width = @import("width.zig");
const util = @import("util.zig");

const App = app.App;
const Catalog = app.Catalog;
const Pane = app.Pane;
const Popup = app.Popup;
const Screen = app.Screen;

const ACCENT: tui.Style = .{ .fg = .cyan };
const LABEL: tui.Style = .{ .fg = .yellow };
const DIM: tui.Style = .{ .dim = true };
const SELECTED: tui.Style = .{ .reversed = true };
const RED: tui.Style = .{ .fg = .red };
const GREEN: tui.Style = .{ .fg = .green };
const GREEN_BOLD: tui.Style = .{ .fg = .green, .bold = true };
const BOLD: tui.Style = .{ .bold = true };
const HEADER: tui.Style = .{ .fg = .black, .bg = .cyan, .bold = true };
const SPINNER = [_][]const u8{ "|", "/", "-", "\\" };

/// Фрагмент рядка зі стилем.
const Seg = struct { s: []const u8, style: tui.Style };

/// Малює рядок і повертає зайняту ширину (вже в `u16`).
fn put(s: *tui.Screen, x: u16, y: u16, text: []const u8, style: tui.Style) u16 {
    return @intCast(s.text(x, y, text, style));
}

fn putTrunc(s: *tui.Screen, x: u16, y: u16, text: []const u8, max_w: u16, style: tui.Style) u16 {
    return @intCast(s.textTruncated(x, y, text, max_w, style));
}

const HELP = [_]struct { key: []const u8, action: []const u8 }{
    .{ .key = "", .action = "Список" },
    .{ .key = "↑ ↓  j k  PgUp PgDn", .action = "вибір (далі сторінки догружаються самі)" },
    .{ .key = "Enter  →", .action = "відкрити аніме" },
    .{ .key = "/  s", .action = "пошук" },
    .{ .key = "g  y", .action = "жанри, роки" },
    .{ .key = "n", .action = "новинки" },
    .{ .key = "i", .action = "історія: продовжити з місця, де зупинилися" },
    .{ .key = "o", .action = "відкрити в браузері" },
    .{ .key = "r", .action = "оновити" },
    .{ .key = "", .action = "Аніме" },
    .{ .key = "Tab  ← →", .action = "озвучка ↔ серії" },
    .{ .key = "Enter", .action = "дивитися серію в mpv" },
    .{ .key = "✓ ◐ ▶", .action = "досмотрена, розпочата, зараз грає серія" },
    .{ .key = "o", .action = "серія в браузері (якщо плеєр не підтримується)" },
    .{ .key = "Esc", .action = "назад до списку" },
    .{ .key = "", .action = "Відтворення" },
    .{ .key = "a", .action = "автопродовження: наступна серія після кінця" },
    .{ .key = "x", .action = "зупинити відтворення" },
    .{ .key = "q", .action = "вихід (зупиняє mpv)" },
    .{ .key = "", .action = "Аккаунт" },
    .{ .key = "u", .action = "увійти через браузер; після входу — профіль у браузері або вихід" },
    .{ .key = "Esc", .action = "скасувати очікування входу" },
};

/// Пункти меню аккаунта: перший — профіль у браузері, другий — вийти.
const ACCOUNT_MENU = [_][]const u8{ "Профіль у браузері", "Вийти" };

pub fn draw(screen: *tui.Screen, app_state: *App, alloc: Allocator) void {
    const cols = screen.cols;
    const rows = screen.rows;
    screen.clear(.{});
    const header: tui.Rect = .{ .x = 0, .y = 0, .w = cols, .h = 1 };
    const body: tui.Rect = .{ .x = 0, .y = 1, .w = cols, .h = rows -| 3 };
    const status: tui.Rect = .{ .x = 0, .y = rows -| 2, .w = cols, .h = 1 };
    const keys: tui.Rect = .{ .x = 0, .y = rows -| 1, .w = cols, .h = 1 };
    drawHeader(screen, header, app_state, alloc);
    switch (app_state.screen) {
        .catalog => drawCatalog(screen, body, app_state, alloc),
        .anime => drawAnime(screen, body, app_state, alloc),
    }
    drawStatus(screen, status, app_state, alloc);
    drawKeys(screen, keys, app_state);
    drawPopup(screen, app_state, alloc);
}

fn drawHeader(screen: *tui.Screen, area: tui.Rect, app_state: *App, alloc: Allocator) void {
    const account: []const u8 = if (app_state.loginPending())
        "вхід…"
    else if (app_state.session()) |s|
        s.label()
    else
        "гість";
    const autoplay_state: []const u8 = if (app_state.autoplay) "так" else "ні";
    const right = util.fmt(
        alloc,
        "{s} · автопродовження: {s} · ? довідка ",
        .{ account, autoplay_state },
    ) catch "";
    var x = area.x;
    x += put(screen, x, area.y, " AniTube ", HEADER);
    x += put(screen, x, area.y, " ", .{});
    x += put(screen, x, area.y, sourceTitle(app_state, alloc), .{});
    if (app_state.screen == .anime) {
        if (app_state.anime) |*view| {
            x += put(screen, x, area.y, " › ", .{});
            _ = screen.textTruncated(x, area.y, view.title(), area.right() -| x, BOLD);
        }
    }
    if (right.len > 0) {
        const w: u16 = @intCast(width.strWidth(right, area.w));
        if (w > 0 and w < area.w) {
            _ = putTrunc(screen, area.right() - w, area.y, right, w, .{});
        }
    }
}

fn sourceTitle(app_state: *App, alloc: Allocator) []const u8 {
    return app_state.catalog.source.title(alloc) catch "";
}

fn drawCatalog(screen: *tui.Screen, area: tui.Rect, app_state: *App, alloc: Allocator) void {
    const catalog = &app_state.catalog;
    var list_area = area;
    var info_area: tui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    if (area.w >= 90) {
        const left_w: u16 = @intCast(@as(u32, area.w) * 55 / 100);
        list_area = .{ .x = area.x, .y = area.y, .w = left_w, .h = area.h };
        info_area = .{ .x = area.x + left_w, .y = area.y, .w = area.w - left_w, .h = area.h };
    }
    catalog.viewport = @max(list_area.h, 2) - 2;

    const count = util.fmt(alloc, " {s} ", .{countText(catalog, alloc)}) catch "";
    const title_text = sourceTitle(app_state, alloc);
    const inner = boxed(screen, list_area, ACCENT, title_text, count);

    if (catalog.items.items.len == 0) {
        if (!inner.isEmpty()) {
            if (catalog.error_text) |err| {
                _ = drawErrorParagraph(screen, inner, errorLines(err, alloc));
            } else if (catalog.loading) {
                _ = putTrunc(screen, inner.x, inner.y, "Завантаження…", inner.w, .{});
            } else {
                const notice = catalog.notice orelse "";
                _ = drawParagraph(screen, inner, wrapText(alloc, notice, @max(inner.w, 1)) catch &.{});
            }
        }
    } else {
        // Рядки карток: назва, рік · серій, позначка історії.
        var rows: std.ArrayList([]const Seg) = .empty;
        var extra: std.ArrayList([]const Seg) = .empty;
        defer rows.deinit(alloc);
        defer extra.deinit(alloc);
        for (catalog.items.items) |*card| {
            rows.append(alloc, cardRow(card, app_state, alloc)) catch break;
        }
        if (catalog.loading) {
            if (alloc.alloc(Seg, 1)) |row| {
                row[0] = .{ .s = "  завантаження…", .style = .{} };
                extra.append(alloc, row) catch {};
            } else |_| {}
        } else if (catalog.error_text) |err| {
            const text = util.fmt(alloc, "  помилка: {s} (r — ще раз)", .{err}) catch "";
            if (alloc.alloc(Seg, 1)) |row| {
                row[0] = .{ .s = text, .style = RED };
                extra.append(alloc, row) catch {};
            } else |_| {}
        }
        var all: std.ArrayList([]const Seg) = .empty;
        defer all.deinit(alloc);
        all.appendSlice(alloc, rows.items) catch {};
        all.appendSlice(alloc, extra.items) catch {};
        drawListRows(screen, inner, all.items, catalog.state.selected);
    }

    if (!info_area.isEmpty()) {
        const inner_info = boxed(screen, info_area, DIM, " Опис ", "");
        if (catalog.selected()) |card| {
            const progress = if (app_state.hist.get(card.url)) |entry|
                (entry.summary(alloc) catch "")
            else
                "";
            const text = detailsLines(alloc, inner_info.w, card.title, card.fields, card.description, card, progress) catch &.{};
            drawParagraphClipped(screen, inner_info, text);
        }
    }
}

fn countText(catalog: *const Catalog, alloc: Allocator) []const u8 {
    if (catalog.found) |found| {
        return util.fmt(alloc, "{d} з {d}", .{ catalog.items.items.len, found }) catch "";
    }
    if (catalog.last_page) |last| {
        return util.fmt(alloc, "стор. {d} з {d}", .{ catalog.pages, last }) catch "";
    }
    return util.fmt(alloc, "{d}", .{catalog.items.items.len}) catch "";
}

fn cardRow(card: *const types.Card, app_state: *App, alloc: Allocator) []const Seg {
    var segs: std.ArrayList(Seg) = .empty;
    segs.append(alloc, .{ .s = card.title, .style = .{} }) catch return segs.items;
    var meta: std.ArrayList([]const u8) = .empty;
    defer meta.deinit(alloc);
    if (card.field("Рік")) |year| meta.append(alloc, year) catch {};
    if (card.field("Серій")) |episodes| meta.append(alloc, shortEpisodes(episodes)) catch {};
    if (meta.items.len > 0) {
        const joined = std.mem.join(alloc, " · ", meta.items) catch "";
        const text = util.fmt(alloc, "  {s}", .{joined}) catch "";
        segs.append(alloc, .{ .s = text, .style = DIM }) catch return segs.items;
    }
    if (app_state.hist.get(card.url)) |entry| {
        const progress = entry.progress(alloc) catch "";
        const text = util.fmt(alloc, "  {s}", .{progress}) catch "";
        segs.append(alloc, .{ .s = text, .style = GREEN }) catch return segs.items;
    }
    return segs.items;
}

/// «5 з 12 (23 хв.)» → «5 з 12».
fn shortEpisodes(value: []const u8) []const u8 {
    const head: []const u8 = if (util.splitOnce(value, " (")) |pair| pair.head else value;
    return util.trim(head);
}

fn drawAnime(screen: *tui.Screen, area: tui.Rect, app_state: *App, alloc: Allocator) void {
    var lists_area = area;
    var info_area: tui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    if (area.h >= 18) {
        const top_h: u16 = @intCast(@as(u32, area.h) * 55 / 100);
        lists_area = .{ .x = area.x, .y = area.y, .w = area.w, .h = top_h };
        info_area = .{ .x = area.x, .y = area.y + top_h, .w = area.w, .h = area.h - top_h };
    }
    if (app_state.anime == null) return;
    const view = &app_state.anime.?;
    const playing_url: ?[]const u8 = if (app_state.playback) |*p| p.target.episode().url else null;
    const entry = app_state.hist.get(view.card.url);

    if (view.loading or view.error_text != null or view.groups.len == 0) {
        const inner = boxed(screen, lists_area, ACCENT, " Серії ", "");
        if (!inner.isEmpty()) {
            if (view.error_text) |err| {
                _ = drawErrorParagraph(screen, inner, errorLines(err, alloc));
            } else if (view.loading) {
                _ = putTrunc(screen, inner.x, inner.y, "Завантаження…", inner.w, .{});
            } else {
                _ = putTrunc(
                    screen,
                    inner.x,
                    inner.y,
                    "На сторінці немає серій. o — відкрити сторінку в браузері",
                    inner.w,
                    .{},
                );
            }
        }
    } else {
        const left_w: u16 = @intCast(@as(u32, lists_area.w) * 55 / 100);
        const groups_area = tui.Rect{ .x = lists_area.x, .y = lists_area.y, .w = left_w, .h = lists_area.h };
        const episodes_area = tui.Rect{
            .x = lists_area.x + left_w,
            .y = lists_area.y,
            .w = lists_area.w - left_w,
            .h = lists_area.h,
        };

        // Панель варіантів: назва + кількість серій + причина недоступності.
        var group_rows: std.ArrayList([]const Seg) = .empty;
        defer group_rows.deinit(alloc);
        for (view.groups) |*group| {
            var segs: std.ArrayList(Seg) = .empty;
            const base: tui.Style = if (group.playable()) .{} else DIM;
            const label = group.label(alloc) catch "";
            segs.append(alloc, .{ .s = label, .style = base }) catch break;
            const count = util.fmt(alloc, "  {d}", .{group.episodes.len}) catch "";
            segs.append(alloc, .{ .s = count, .style = DIM }) catch break;
            if (!group.playable()) {
                const note: []const u8 = if (group.dead() != null) "  не працює" else "  браузер";
                segs.append(alloc, .{ .s = note, .style = DIM }) catch break;
            }
            group_rows.append(alloc, segs.items) catch break;
        }
        const groups_focused = view.focus == .groups;
        const groups_inner = boxed(
            screen,
            groups_area,
            if (groups_focused) ACCENT else DIM,
            " Озвучка · студія · плеєр ",
            "",
        );
        drawListRowsStyled(screen, groups_inner, group_rows.items, view.group_state.selected, groups_focused);

        // Панель серій: позначки ▶ ✓ ◐.
        var episode_rows: std.ArrayList([]const Seg) = .empty;
        defer episode_rows.deinit(alloc);
        if (view.group()) |group| {
            for (group.episodes) |episode| {
                var mark: []const u8 = "  ";
                var style: tui.Style = .{};
                if (playing_url != null and util.eql(playing_url.?, episode.url)) {
                    mark = "▶ ";
                    style = GREEN_BOLD;
                } else if (entry != null and entry.?.isWatched(episode)) {
                    mark = "✓ ";
                    style = DIM;
                } else if (entry != null and entry.?.inProgress(episode)) {
                    mark = "◐ ";
                    style = ACCENT;
                }
                const title_text = util.fmt(alloc, "{s}{s}", .{ mark, episode.title }) catch episode.title;
                const row = alloc.alloc(Seg, 1) catch break;
                row[0] = .{ .s = title_text, .style = style };
                episode_rows.append(alloc, row) catch break;
            }
        }
        const episodes_focused = view.focus == .episodes;
        const episodes_inner = boxed(
            screen,
            episodes_area,
            if (episodes_focused) ACCENT else DIM,
            " Серії ",
            "",
        );
        drawListRowsStyled(screen, episodes_inner, episode_rows.items, view.episode_state.selected, episodes_focused);
    }

    if (!info_area.isEmpty()) {
        const inner_info = boxed(screen, info_area, DIM, " Опис ", "");
        const card = &view.card;
        var fields = card.fields;
        var description = card.description;
        if (view.details) |details| {
            fields = details.fields;
            if (details.description.len > 0) description = details.description;
        }
        const progress = if (entry) |e| (e.summary(alloc) catch "") else "";
        const text = detailsLines(alloc, inner_info.w, view.title(), fields, description, card, progress) catch &.{};
        drawParagraphClipped(screen, inner_info, text);
    }
}

fn drawStatus(screen: *tui.Screen, area: tui.Rect, app_state: *App, alloc: Allocator) void {
    var right_width: u16 = 0;
    if (app_state.playback) |*p| {
        const progress_text = if (p.progress) |progress| progress.text() else "запуск…";
        const right = util.fmt(alloc, "▶ {s} · {s} ", .{ p.target.episode().title, progress_text }) catch "";
        right_width = @intCast(width.strWidth(right, area.w));
        if (right_width > 0 and right_width < area.w) {
            _ = putTrunc(screen, area.right() - right_width, area.y, right, right_width, GREEN);
        }
    }
    const left_area = tui.Rect{ .x = area.x, .y = area.y, .w = area.w - right_width, .h = 1 };
    if (app_state.activity(alloc) catch null) |activity_text| {
        const spinner = SPINNER[(app_state.tick / 2) % SPINNER.len];
        const spinner_text = util.fmt(alloc, " {s} ", .{spinner}) catch "";
        var x = left_area.x;
        x += put(screen, x, left_area.y, spinner_text, ACCENT);
        _ = screen.textTruncated(x, left_area.y, activity_text, left_area.right() -| x, .{});
    } else if (app_state.status) |status| {
        const style: tui.Style = if (status.is_error) RED else .{};
        const text = util.fmt(alloc, " {s}", .{status.text}) catch status.text;
        _ = screen.textTruncated(left_area.x, left_area.y, text, left_area.w, style);
    }
}

fn drawKeys(screen: *tui.Screen, area: tui.Rect, app_state: *App) void {
    const keyset: []const KeyHint = keysFor(app_state);
    var x = area.x;
    for (keyset) |hint| {
        if (x >= area.right()) break;
        var key_buf: [64]u8 = undefined;
        const key_text = std.fmt.bufPrint(&key_buf, " {s}", .{hint.key}) catch break;
        x += putTrunc(screen, x, area.y, key_text, area.right() -| x, .{ .fg = .cyan, .bold = true });
        var action_buf: [128]u8 = undefined;
        const action_text = std.fmt.bufPrint(&action_buf, " {s} ", .{hint.action}) catch break;
        x += putTrunc(screen, x, area.y, action_text, area.right() -| x, .{});
    }
}

const KeyHint = struct { key: []const u8, action: []const u8 };

const KEY_CATALOG = [_]KeyHint{
    .{ .key = "Enter", .action = "відкрити" },
    .{ .key = "/", .action = "пошук" },
    .{ .key = "g", .action = "жанри" },
    .{ .key = "y", .action = "роки" },
    .{ .key = "n", .action = "новинки" },
    .{ .key = "i", .action = "історія" },
    .{ .key = "u", .action = "аккаунт" },
    .{ .key = "o", .action = "браузер" },
    .{ .key = "?", .action = "довідка" },
    .{ .key = "q", .action = "вихід" },
};

const KEY_ANIME = [_]KeyHint{
    .{ .key = "Enter", .action = "дивитися" },
    .{ .key = "Tab", .action = "панель" },
    .{ .key = "o", .action = "браузер" },
    .{ .key = "a", .action = "автопродовження" },
    .{ .key = "x", .action = "стоп" },
    .{ .key = "i", .action = "історія" },
    .{ .key = "u", .action = "аккаунт" },
    .{ .key = "Esc", .action = "назад" },
    .{ .key = "q", .action = "вихід" },
};

const KEY_SEARCH = [_]KeyHint{
    .{ .key = "Enter", .action = "шукати" },
    .{ .key = "Esc", .action = "скасувати" },
};

const KEY_MENU = [_]KeyHint{
    .{ .key = "↑↓", .action = "вибір" },
    .{ .key = "Enter", .action = "відкрити" },
    .{ .key = "Esc", .action = "закрити" },
};

const KEY_ACCOUNT = [_]KeyHint{
    .{ .key = "↑↓", .action = "вибір" },
    .{ .key = "Enter", .action = "вибрати" },
    .{ .key = "Esc", .action = "закрити" },
};

const KEY_HISTORY = [_]KeyHint{
    .{ .key = "↑↓", .action = "вибір" },
    .{ .key = "Enter", .action = "продовжити" },
    .{ .key = "d", .action = "вилучити" },
    .{ .key = "Esc", .action = "закрити" },
};

const KEY_HELP = [_]KeyHint{
    .{ .key = "будь-яка клавіша", .action = "закрити" },
};

fn keysFor(app_state: *App) []const KeyHint {
    if (app_state.popup) |popup| {
        return switch (popup) {
            .search => &KEY_SEARCH,
            .genres, .years => &KEY_MENU,
            .account => &KEY_ACCOUNT,
            .hist => &KEY_HISTORY,
            .help => &KEY_HELP,
        };
    }
    return switch (app_state.screen) {
        .catalog => &KEY_CATALOG,
        .anime => &KEY_ANIME,
    };
}

fn drawPopup(screen: *tui.Screen, app_state: *App, alloc: Allocator) void {
    const area = tui.Rect{ .x = 0, .y = 0, .w = screen.cols, .h = screen.rows };
    const account_label: []const u8 = if (app_state.session()) |s| s.label() else "";
    switch (app_state.popup orelse return) {
        .help => drawHelp(screen, area, alloc) catch return,
        .search => |query| {
            const rect = centered(area, 60, 3);
            screen.fill(rect, .{});
            const inner = boxed(screen, rect, ACCENT, " Пошук аніме ", "");
            // Довгий запит прокручується: видно кінець, де курсор.
            const max = @max(inner.w, 1) - 1;
            var shown_start: usize = 0;
            while (width.strWidth(query.items[shown_start..], 10000) > max) {
                // Відрізаємо від початку по одному кодпойнту.
                var i: usize = shown_start + 1;
                while (i < query.items.len and (query.items[i] & 0xC0) == 0x80) i += 1;
                if (i >= query.items.len) break;
                shown_start = i;
            }
            const shown = query.items[shown_start..];
            const shown_w = put(screen, inner.x, inner.y, shown, .{});
            // Курсор (терміналовий сховано; малюємо зворотним клітинкою).
            const cursor_x = inner.x + shown_w;
            if (cursor_x < inner.right() and shown_w < max + 1) {
                _ = screen.text(cursor_x, inner.y, " ", .{ .reversed = true });
            }
        },
        .genres => |*state| drawMenu(screen, area, " Жанри ", linkRows(app_state.genres, alloc), state, 34),
        .years => |*state| drawMenu(screen, area, " Роки ", linkRows(app_state.years, alloc), state, 34),
        .hist => |*state| drawMenu(screen, area, " Історія ", historyRows(app_state, alloc), state, 80),
        .account => |*state| {
            var rows: std.ArrayList([]const Seg) = .empty;
            defer rows.deinit(alloc);
            for (ACCOUNT_MENU) |name| {
                const row = alloc.alloc(Seg, 1) catch break;
                row[0] = .{ .s = name, .style = .{} };
                rows.append(alloc, row) catch break;
            }
            const title = util.fmt(alloc, " Аккаунт: {s} ", .{account_label}) catch " Аккаунт ";
            drawMenu(screen, area, title, rows.items, state, 34);
        },
    }
}

fn linkRows(links: []const types.Link, alloc: Allocator) []const []const Seg {
    var rows: std.ArrayList([]const Seg) = .empty;
    for (links) |link| {
        const row = alloc.alloc(Seg, 1) catch break;
        row[0] = .{ .s = link.name, .style = .{} };
        rows.append(alloc, row) catch break;
    }
    return rows.items;
}

/// Рядки меню історії: назва аніме і те, на чому зупинилися.
fn historyRows(app_state: *App, alloc: Allocator) []const []const Seg {
    const entries = app_state.hist.items();
    var rows: std.ArrayList([]const Seg) = .empty;
    if (entries.len == 0) {
        const row = alloc.alloc(Seg, 1) catch return rows.items;
        row[0] = .{
            .s = "Поки порожньо: тут з'явиться аніме, яке ви почнете дивитися",
            .style = .{},
        };
        rows.append(alloc, row) catch {};
        return rows.items;
    }
    for (entries) |*entry| {
        const progress = entry.progress(alloc) catch "";
        const suffix = util.fmt(alloc, "  {s}", .{progress}) catch "";
        const row = alloc.alloc(Seg, 2) catch break;
        row[0] = .{ .s = entry.title, .style = .{} };
        row[1] = .{ .s = suffix, .style = DIM };
        rows.append(alloc, row) catch break;
    }
    return rows.items;
}

fn drawMenu(
    screen: *tui.Screen,
    area: tui.Rect,
    title: []const u8,
    items: []const []const Seg,
    state: *app.ListState,
    menu_width: u16,
) void {
    const height = @max(@as(u16, @intCast(@min(items.len + 2, @as(usize, area.h) -| 4))), 3);
    const rect = centered(area, menu_width, height);
    screen.fill(rect, .{});
    const inner = boxed(screen, rect, ACCENT, title, "");
    drawListRows(screen, inner, items, state.selected);
}

fn drawHelp(screen: *tui.Screen, area: tui.Rect, alloc: Allocator) Allocator.Error!void {
    var key_width: usize = 0;
    for (HELP) |hint| key_width = @max(key_width, width.strWidth(hint.key, 1000));
    key_width += 2;
    var lines: std.ArrayList([]const Seg) = .empty;
    defer lines.deinit(alloc);
    for (HELP) |hint| {
        if (hint.key.len == 0) {
            const row = try alloc.alloc(Seg, 1);
            row[0] = .{ .s = hint.action, .style = .{ .fg = .cyan, .bold = true } };
            try lines.append(alloc, row);
        } else {
            const key_w = width.strWidth(hint.key, 1000);
            const label = try util.fmt(alloc, "  {s}", .{hint.key});
            const pad = try alloc.alloc(u8, key_width -| key_w);
            @memset(pad, ' ');
            const row = try alloc.alloc(Seg, 2);
            row[0] = .{ .s = try util.concat(alloc, &.{ label, pad }), .style = LABEL };
            row[1] = .{ .s = hint.action, .style = .{} };
            try lines.append(alloc, row);
        }
    }
    const rect = centered(area, 76, @as(u16, @intCast(lines.items.len + 2)));
    screen.fill(rect, .{});
    const inner = boxed(screen, rect, ACCENT, " Довідка ", "");
    drawParagraphClipped(screen, inner, lines.items);
}

/// Рядки в прямокутнику з прокруткою, як у ratatui `List`.
fn drawListRows(
    screen: *tui.Screen,
    inner: tui.Rect,
    rows: []const []const Seg,
    selected: ?usize,
) void {
    drawListRowsStyled(screen, inner, rows, selected, true);
}

fn drawListRowsStyled(
    screen: *tui.Screen,
    inner: tui.Rect,
    rows: []const []const Seg,
    selected: ?usize,
    focused: bool,
) void {
    if (inner.isEmpty() or rows.len == 0) return;
    const view_h: usize = inner.h;
    var offset: usize = 0;
    if (selected) |sel| {
        // Застарілий вибір (список змінився) просто не підсвічують.
        if (sel < rows.len and sel >= view_h) offset = sel - view_h + 1;
    }
    var y = inner.y;
    for (rows[offset..], offset..) |row, i| {
        if (y >= inner.bottom()) break;
        const is_selected = if (selected) |sel| (sel < rows.len and i == sel) else false;
        var x = inner.x;
        // Символ вибору «> » або відступ під нього.
        if (is_selected) {
            const marker_style: tui.Style = if (focused)
                .{ .reversed = true }
            else
                .{ .bold = true };
            x += put(screen, x, y, "> ", marker_style);
        } else {
            x += put(screen, x, y, "  ", .{});
        }
        for (row) |seg| {
            if (x >= inner.right()) break;
            var style = seg.style;
            if (is_selected) {
                // Як у ratatui: виділення додається зверху стилю фрагмента.
                style = .{
                    .fg = seg.style.fg,
                    .bg = seg.style.bg,
                    .bold = seg.style.bold or !focused,
                    .dim = if (focused) false else seg.style.dim,
                    .reversed = focused,
                };
            }
            x += putTrunc(screen, x, y, seg.s, inner.right() -| x, style);
        }
        y += 1;
    }
}

/// Абзац із переносом слів; повертає кількість зайнятих рядків.
fn drawParagraph(screen: *tui.Screen, area: tui.Rect, lines: []const []const u8) u16 {
    var row = area.y;
    for (lines) |line| {
        if (row >= area.bottom()) break;
        _ = screen.textTruncated(area.x, row, line, area.w, .{});
        row += 1;
    }
    return row - area.y;
}

/// Повідомлення про помилку: перший рядок — червоний, підказка — звичайна.
fn drawErrorParagraph(screen: *tui.Screen, area: tui.Rect, lines: []const []const u8) u16 {
    var row = area.y;
    for (lines, 0..) |line, i| {
        if (row >= area.bottom()) break;
        _ = screen.textTruncated(area.x, row, line, area.w, if (i == 0) RED else .{});
        row += 1;
    }
    return row - area.y;
}

fn drawParagraphClipped(screen: *tui.Screen, inner: tui.Rect, lines: []const []const Seg) void {
    var y = inner.y;
    for (lines) |row| {
        if (y >= inner.bottom()) break;
        var x = inner.x;
        for (row) |seg| {
            if (x >= inner.right()) break;
            x += putTrunc(screen, x, y, seg.s, inner.right() -| x, seg.style);
        }
        y += 1;
    }
}

fn errorLines(err: []const u8, alloc: Allocator) []const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    const first = util.fmt(alloc, "Помилка: {s}", .{err}) catch return lines.items;
    lines.append(alloc, first) catch return lines.items;
    lines.append(alloc, "") catch {};
    lines.append(alloc, "r — спробувати ще раз") catch {};
    return lines.items;
}

/// Текст деталів: назва, мітки, прогрес, поля, «додано», опис.
fn detailsLines(
    alloc: Allocator,
    max_w: u16,
    title: []const u8,
    fields: []const types.Field,
    description: []const u8,
    card: *const types.Card,
    progress: []const u8,
) Allocator.Error![]const []const Seg {
    var lines: std.ArrayList([]const Seg) = .empty;
    errdefer lines.deinit(alloc);
    const title_row = try alloc.alloc(Seg, 1);
    title_row[0] = .{ .s = title, .style = .{ .fg = .cyan, .bold = true } };
    try lines.append(alloc, title_row);

    var badges: std.ArrayList([]const u8) = .empty;
    defer badges.deinit(alloc);
    if (card.age) |age| try badges.append(alloc, age);
    if (card.rating) |rating| {
        try badges.append(alloc, try util.fmt(alloc, "рейтинг {s}", .{rating}));
    }
    if (badges.items.len > 0) {
        const joined = try std.mem.join(alloc, " · ", badges.items);
        const row = try alloc.alloc(Seg, 1);
        row[0] = .{ .s = joined, .style = DIM };
        try lines.append(alloc, row);
    }
    if (progress.len > 0) {
        const row = try alloc.alloc(Seg, 1);
        row[0] = .{ .s = progress, .style = GREEN };
        try lines.append(alloc, row);
    }
    for (fields) |field| {
        const label = try util.fmt(alloc, "{s}: ", .{field.name});
        const row = try alloc.alloc(Seg, 2);
        row[0] = .{ .s = label, .style = LABEL };
        row[1] = .{ .s = field.value, .style = .{} };
        try lines.append(alloc, row);
    }
    if (card.added) |added| {
        const row = try alloc.alloc(Seg, 1);
        row[0] = .{ .s = added, .style = GREEN };
        try lines.append(alloc, row);
    }
    if (description.len > 0) {
        try lines.append(alloc, try alloc.alloc(Seg, 0));
        for (try wrapText(alloc, description, @as(usize, @max(max_w, 1)))) |part| {
            const row = try alloc.alloc(Seg, 1);
            row[0] = .{ .s = part, .style = .{} };
            try lines.append(alloc, row);
        }
    }
    return lines.items;
}

/// Жадібний перенос слів за шириною клітинок.
fn wrapText(alloc: Allocator, text: []const u8, max_w: usize) Allocator.Error![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |paragraph| {
        var current: std.ArrayList(u8) = .empty;
        defer current.deinit(alloc);
        var current_w: usize = 0;
        var words = std.mem.tokenizeAny(u8, paragraph, " \t");
        while (words.next()) |word| {
            const word_w = width.strWidth(word, 100000);
            const with_space = if (current.items.len > 0) current_w + 1 else 0;
            if (current.items.len > 0 and with_space + word_w > max_w and current_w > 0) {
                try lines.append(alloc, try current.toOwnedSlice(alloc));
                current = .empty;
                current_w = 0;
            }
            if (current.items.len > 0) try current.append(alloc, ' ');
            try current.appendSlice(alloc, word);
            current_w += (if (current_w > 0) @as(usize, 1) else 0) + word_w;
            if (current_w > max_w and current.items.len >= max_w) {
                // Одне довге слово: переносимо як є (обріже екран).
                try lines.append(alloc, try current.toOwnedSlice(alloc));
                current = .empty;
                current_w = 0;
            }
        }
        if (current.items.len > 0) try lines.append(alloc, try current.toOwnedSlice(alloc));
    }
    return lines.toOwnedSlice(alloc);
}

/// Прямокутник із рамкою й заголовками; повертає внутрішню область.
fn boxed(screen: *tui.Screen, area: tui.Rect, style: tui.Style, title: []const u8, title_right: []const u8) tui.Rect {
    if (area.w < 2 or area.h < 2) return .{ .x = area.x, .y = area.y, .w = 0, .h = 0 };
    // Кути й боки.
    _ = screen.text(area.x, area.y, "┌", style);
    _ = screen.text(area.right() - 1, area.y, "┐", style);
    _ = screen.text(area.x, area.bottom() - 1, "└", style);
    _ = screen.text(area.right() - 1, area.bottom() - 1, "┘", style);
    var x = area.x + 1;
    while (x < area.right() - 1) : (x += 1) {
        _ = screen.text(x, area.y, "─", style);
        _ = screen.text(x, area.bottom() - 1, "─", style);
    }
    var y = area.y + 1;
    while (y < area.bottom() - 1) : (y += 1) {
        _ = screen.text(area.x, y, "│", style);
        _ = screen.text(area.right() - 1, y, "│", style);
    }
    // Заголовок ліворуч (викликач передає з відступами, напр. « Опис »).
    if (title.len > 0) {
        _ = screen.textTruncated(area.x + 1, area.y, title, area.w - 2, style);
    }
    if (title_right.len > 0) {
        const w: u16 = @intCast(width.strWidth(title_right, area.w - 2));
        if (w > 0) {
            _ = putTrunc(screen, area.right() - 1 - w, area.y, title_right, w, style);
        }
    }
    return .{
        .x = area.x + 1,
        .y = area.y + 1,
        .w = area.w - 2,
        .h = area.h - 2,
    };
}

fn ACCENT_BOLD() tui.Style {
    return .{ .fg = .cyan, .bold = true };
}

fn centered(area: tui.Rect, w: u16, h: u16) tui.Rect {
    const width_value = @min(w, area.w);
    const height_value = @min(h, area.h);
    return .{
        .x = area.x + (area.w - width_value) / 2,
        .y = area.y + (area.h - height_value) / 2,
        .w = width_value,
        .h = height_value,
    };
}

test "короткі серії: хвіст із тривалістю відкидається" {
    try std.testing.expectEqualStrings("5 з 12", shortEpisodes("5 з 12 (23 хв.)"));
    try std.testing.expectEqualStrings("12", shortEpisodes("12"));
    try std.testing.expectEqualStrings("5", shortEpisodes(" 5 "));
}

test "перенос слів" {
    const a = std.testing.allocator;
    const lines = try wrapText(a, "перший рядок тексту і ще", 10);
    defer {
        for (lines) |line| a.free(line);
        a.free(lines);
    }
    try std.testing.expect(lines.len >= 3);
    try std.testing.expectEqualStrings("перший", lines[0]);
}

test "центрування прямокутника" {
    const area: tui.Rect = .{ .x = 0, .y = 0, .w = 80, .h = 24 };
    const rect = centered(area, 60, 3);
    try std.testing.expectEqual(@as(u16, 10), rect.x);
    try std.testing.expectEqual(@as(u16, 10), rect.y);
    try std.testing.expectEqual(@as(u16, 60), rect.w);
    // Більше за екран — обрізається.
    const tiny = centered(area, 100, 40);
    try std.testing.expectEqual(@as(u16, 80), tiny.w);
    try std.testing.expectEqual(@as(u16, 24), tiny.h);
}
