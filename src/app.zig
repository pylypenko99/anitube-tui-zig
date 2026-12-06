//! Стан програми, клавіші та фонові завдання (мережа, плеєр).
//!
//! Володіння пам'яттю: кожне фонове завдання створює власну арену на купі; усе,
//! що повертається в інтерфейс, живе в ній. Повідомлення несе покажчик на арену,
//! інтерфейсний потік «усиновляє» арену у відповідний стан (Catalog/AnimeView/
//! Playback) і нищить стару арену того самого стану — тож жоден покажчик не висить.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Arena = std.heap.ArenaAllocator;

const util = @import("util.zig");
const diag = @import("diag.zig");
const types = @import("types.zig");
const site = @import("site.zig");
const player = @import("player.zig");
const history = @import("history.zig");
const auth = @import("auth.zig");
const tui = @import("tui.zig");
const firefox = @import("firefox.zig");
const browser = @import("browser.zig");

const ui = @import("ui.zig");

const Error = diag.Error;

/// Як часто під час відтворення історія перегляду записується на диск.
pub const HISTORY_SAVE: Io.Duration = .fromSeconds(10);

/// Як довго чекати на звіт фонового входу перед виходом із програми.
const LOGIN_QUIT_WAIT: Io.Duration = .fromSeconds(5);

pub const Screen = enum { catalog, anime };

pub const Pane = enum { groups, episodes };

/// Вибір у списку (заміна ratatui `ListState`).
pub const ListState = struct {
    selected: ?usize = null,

    pub fn select(self: *ListState, index: ?usize) void {
        self.selected = index;
    }
};

pub const Popup = union(enum) {
    genres: ListState,
    years: ListState,
    /// Історія перегляду: продовжити з місця зупинки.
    hist: ListState,
    search: std.ArrayList(u8),
    /// Меню увійденого: профіль у браузері, вийти.
    account: ListState,
    help,
};

/// Каталог: список аніме з пагінацією. Рядки карток живуть в аренах сторінок
/// (`page_arenas`), джерело списку — у власній арені.
pub const Catalog = struct {
    gpa: Allocator,
    /// Джерело списку та `PageRef` для догрузки.
    arena: *Arena,
    source: site.Source,
    req: u64 = 0,
    items: std.ArrayList(types.Card) = .empty,
    seen: std.ArrayList([]u8) = .empty,
    state: ListState = .{},
    next: ?types.NextPage = null,
    pages: u32 = 0,
    last_page: ?u32 = null,
    found: ?u32 = null,
    loading: bool = true,
    error_text: ?[]const u8 = null,
    notice: ?[]const u8 = null,
    /// Скільки рядків списку видно на екрані (оновлює UI).
    viewport: usize = 0,
    /// Арени відповідей: тримають рядки карток, помилок і повідомлень сайту.
    page_arenas: std.ArrayList(*Arena) = .empty,

    /// Створює каталог у новій арені; `source` копіюється (його рядки можуть
    /// жити в арені, яку зараз нищимо).
    pub fn create(gpa: Allocator, source: site.Source) Allocator.Error!Catalog {
        const arena = try gpa.create(Arena);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const copied = try copySource(arena.allocator(), source);
        return .{ .gpa = gpa, .arena = arena, .source = copied };
    }

    pub fn deinit(self: *Catalog) void {
        self.items.deinit(self.gpa);
        for (self.seen.items) |s| self.gpa.free(s);
        self.seen.deinit(self.gpa);
        for (self.page_arenas.items) |a| destroyArena(self.gpa, a);
        self.page_arenas.deinit(self.gpa);
        destroyArena(self.gpa, self.arena);
    }

    pub fn selected(self: *const Catalog) ?*const types.Card {
        const i = self.state.selected orelse return null;
        if (i >= self.items.items.len) return null;
        return &self.items.items[i];
    }
};

/// Джерело списку з копіями рядків в `alloc`.
fn copySource(alloc: Allocator, source: site.Source) Allocator.Error!site.Source {
    return switch (source) {
        .latest => .latest,
        .genre => |g| .{ .genre = .{
            .name = try alloc.dupe(u8, g.name),
            .url = try alloc.dupe(u8, g.url),
        } },
        .year => |y| .{ .year = .{
            .name = try alloc.dupe(u8, y.name),
            .url = try alloc.dupe(u8, y.url),
        } },
        .search => |q| .{ .search = try alloc.dupe(u8, q) },
    };
}

pub const AnimeView = struct {
    gpa: Allocator,
    /// Картка (копія) і, після відповіді, details/groups/помилка — все тут.
    arena: *Arena,
    card: types.Card,
    req: u64,
    loading: bool = true,
    error_text: ?[]const u8 = null,
    details: ?types.Details = null,
    groups: []const types.Group = &.{},
    group_state: ListState = .{},
    episode_state: ListState = .{},
    focus: Pane = .episodes,

    /// Картка копіюється в нову арену: рядки з каталогу можуть зникнути.
    pub fn create(gpa: Allocator, card: types.Card, req: u64) Allocator.Error!AnimeView {
        const arena = try gpa.create(Arena);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const copied = types.Card{
            .title = try a.dupe(u8, card.title),
            .url = try a.dupe(u8, card.url),
            .age = if (card.age) |v| try a.dupe(u8, v) else null,
            .rating = if (card.rating) |v| try a.dupe(u8, v) else null,
            .added = if (card.added) |v| try a.dupe(u8, v) else null,
            .fields = try copyFields(a, card.fields),
            .description = try a.dupe(u8, card.description),
        };
        return .{ .gpa = gpa, .arena = arena, .card = copied, .req = req };
    }

    pub fn title(self: *const AnimeView) []const u8 {
        if (self.details) |d| {
            if (d.title.len > 0) return d.title;
        }
        return self.card.title;
    }

    pub fn group(self: *const AnimeView) ?*const types.Group {
        const i = self.group_state.selected orelse return null;
        if (i >= self.groups.len) return null;
        return &self.groups[i];
    }

    fn episode(self: *const AnimeView) ?types.Episode {
        const g = self.group() orelse return null;
        const i = self.episode_state.selected orelse return null;
        if (i >= g.episodes.len) return null;
        return g.episodes[i];
    }
};

fn copyFields(alloc: Allocator, fields: []const types.Field) Allocator.Error![]const types.Field {
    const out = try alloc.alloc(types.Field, fields.len);
    for (fields, 0..) |f, i| {
        out[i] = .{
            .name = try alloc.dupe(u8, f.name),
            .value = try alloc.dupe(u8, f.value),
        };
    }
    return out;
}

/// Що відтворюється. Серії скопійовано в власну арену, щоб автопродовження
/// працювало й після виходу зі сторінки аніме.
pub const PlayTarget = struct {
    arena: *Arena,
    anime: []const u8,
    anime_url: []const u8,
    group: usize,
    /// Варіант серій (озвучка → студія → плеєр) — для історії перегляду.
    path: []const []const u8,
    episodes: []const types.Episode,
    index: usize,

    pub fn create(
        gpa: Allocator,
        anime: []const u8,
        anime_url: []const u8,
        group: usize,
        path: []const []const u8,
        episodes: []const types.Episode,
        index: usize,
    ) Allocator.Error!PlayTarget {
        const arena = try gpa.create(Arena);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const path_copy = try a.alloc([]const u8, path.len);
        for (path, 0..) |part, i| path_copy[i] = try a.dupe(u8, part);
        const eps = try a.alloc(types.Episode, episodes.len);
        for (episodes, 0..) |e, i| {
            eps[i] = .{
                .title = try a.dupe(u8, e.title),
                .url = try a.dupe(u8, e.url),
            };
        }
        return .{
            .arena = arena,
            .anime = try a.dupe(u8, anime),
            .anime_url = try a.dupe(u8, anime_url),
            .group = group,
            .path = path_copy,
            .episodes = eps,
            .index = index,
        };
    }

    /// Арену нищить той, хто володіє цільовим станом (Playback/Resolving).
    pub fn deinit(self: *PlayTarget) void {
        destroyArena(self.arena.child_allocator, self.arena);
    }

    pub fn episode(self: *const PlayTarget) types.Episode {
        return self.episodes[self.index];
    }

    /// Наступна серія з тієї ж арени: оригінальну ціль після цього не нищать.
    pub fn next(self: *const PlayTarget) ?PlayTarget {
        if (self.index + 1 >= self.episodes.len) return null;
        return .{
            .arena = self.arena,
            .anime = self.anime,
            .anime_url = self.anime_url,
            .group = self.group,
            .path = self.path,
            .episodes = self.episodes,
            .index = self.index + 1,
        };
    }

    /// «Аніме — серія».
    pub fn title(self: *const PlayTarget, alloc: Allocator) Allocator.Error![]u8 {
        const e = self.episode();
        return util.fmt(alloc, "{s} — {s}", .{ self.anime, e.title });
    }
};

pub const Playback = struct {
    id: u64,
    child: *std.process.Child,
    target: PlayTarget,
    progress: ?player.Progress = null,
};

pub const Status = struct {
    text: []u8,
    is_error: bool,
};

/// Серія, для якої зараз шукається пряме посилання.
const Resolving = struct {
    req: u64,
    target: PlayTarget,
    /// «Аніме — серія», рядок живе в арені цілі.
    title: []const u8,
};

const ExitReason = enum { end_of_file, quit, other, none };

pub const Failed = struct {
    arena: *Arena,
    text: []const u8,
};

/// Відповідь пошуку прямого посилання. Арена тримає потік і текст помилки.
const StreamOutcome = struct {
    req: u64,
    arena: *Arena,
    target: PlayTarget,
    stream: ?types.Stream = null,
    error_text: []const u8 = "",
};

/// Іде вхід через браузер; Esc і вихід з програми скасовують його.
const LoginState = struct {
    req: u64,
    /// Прапорець скасування для джерела без процесу (профіль Firefox).
    cancel: *std.atomic.Value(bool),
    /// Процес тимчасового вікна браузера, якщо вхід іде через нього: фонове
    /// завдання тримає браузера і прибирає його, коли вхід завершився.
    child: ?*browser.ChildHandle = null,
    /// Скасовано: доки фонове завдання не звітиться, вхід лишається в стані.
    cancelled: bool = false,
};

const Msg = union(enum) {
    listing: struct { req: u64, arena: *Arena, page: ?types.ListingPage, error_text: []const u8 },
    anime: struct { req: u64, arena: *Arena, page: ?site.AnimePage, error_text: []const u8 },
    stream: *StreamOutcome,
    progress: struct { id: u64, progress: player.Progress },
    exited: struct { id: u64, reason: ExitReason, last_line: [256]u8, last_line_len: usize },
    failed: *Failed,
    login: struct { req: u64, arena: *Arena, session: ?auth.Session, error_text: ?[]const u8, cancel: *std.atomic.Value(bool) },
};

/// Черга повідомлень від фонових завдань (заміна `mpsc`).
pub const Queue = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    not_empty: Io.Condition = .init,
    items: std.ArrayList(Msg) = .empty,
    /// Програма завершується: нові повідомлення нікому обробляти.
    closed: bool = false,

    pub fn push(self: *Queue, msg: Msg) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) {
            // Власник повідомлення вже пішов: звільняємо те, що воно несе.
            discardMsg(msg);
            return;
        }
        self.items.append(self.gpa, msg) catch {
            // Пам'яті немає: ресурси повідомлення лишаємо (вони ще можуть
            // належати стану App), краще витік, ніж подвійне звільнення.
            return;
        };
        self.not_empty.signal(self.io);
    }

    /// Закриває чергу на виході. Пам'ять самої черги навмисно лишається:
    /// фонові завдання можуть ще писати в неї, а процес усе одно завершується.
    pub fn close(self: *Queue) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
    }

    /// Черга не порожня? Забирає одне повідомлення.
    pub fn tryPop(self: *Queue) ?Msg {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }

    /// Чекає на повідомлення не довше за `timeout`; `null` — час вийшов.
    pub fn popTimed(self: *Queue, timeout: Io.Duration) ?Msg {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const deadline = Io.Clock.Timestamp.fromNow(self.io, .{ .raw = timeout, .clock = .awake });
        while (self.items.items.len == 0) {
            self.not_empty.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch {
                return null; // час вийшов або скасовано: м'ютекс знову захоплений
            };
        }
        return self.items.orderedRemove(0);
    }

    /// Повідомлення з ресурсами (аренами) тут навмисно не звільняються: під час
    /// виходу завдання можуть ще писати в них. Пам'ять поверне ОС із процесом.
    pub fn deinit(self: *Queue) void {
        self.mutex.lockUncancelable(self.io);
        self.items.deinit(self.gpa);
        self.mutex.unlock(self.io);
    }
};

/// Звільнює ресурси, які повідомлення несе в собі (арени, сесії, цілі).
fn discardMsg(msg: Msg) void {
    switch (msg) {
        .listing => |payload| destroyArena(payload.arena.child_allocator, payload.arena),
        .anime => |payload| destroyArena(payload.arena.child_allocator, payload.arena),
        .stream => |outcome| {
            outcome.target.deinit();
            const gpa = outcome.arena.child_allocator;
            destroyArena(gpa, outcome.arena);
            gpa.destroy(outcome);
        },
        .failed => |failed| {
            const gpa = failed.arena.child_allocator;
            destroyArena(gpa, failed.arena);
            gpa.destroy(failed);
        },
        .login => |payload| {
            var maybe_session = payload.session;
            if (maybe_session) |*s| s.deinit(payload.arena.child_allocator);
            payload.arena.child_allocator.destroy(payload.cancel);
            destroyArena(payload.arena.child_allocator, payload.arena);
        },
        .progress, .exited => {},
    }
}

/// Джерело cookies із тимчасового вікна браузера — обгортка `browser.Browser`
/// під `auth.CookieSource` (в Rust це робив сам `Browser`).
const BrowserSource = struct {
    gpa: Allocator,
    b: *browser.Browser,

    fn create(gpa: Allocator, b: *browser.Browser) Allocator.Error!*BrowserSource {
        const self = try gpa.create(BrowserSource);
        self.* = .{ .gpa = gpa, .b = b };
        return self;
    }

    fn source(self: *BrowserSource) auth.CookieSource {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = auth.CookieSource.VTable{
        .start = start,
        .changed = changed,
        .lost = lost,
        .prompt = prompt,
        .shared = shared,
        .deinit = deinit,
    };

    fn start(ctx: *anyopaque, d: *diag.Diag) Error![]const u8 {
        const self: *BrowserSource = @ptrCast(@alignCast(ctx));
        return self.b.connect(d);
    }

    /// Браузер сам не сигналізує про зміни, тож cookies просто перечитуються.
    fn changed(ctx: *anyopaque, d: *diag.Diag, alloc: Allocator) Error!?[]types.Cookie {
        const self: *BrowserSource = @ptrCast(@alignCast(ctx));
        return try self.b.cookies(d, alloc);
    }

    fn lost(ctx: *anyopaque) ?[]const u8 {
        const self: *BrowserSource = @ptrCast(@alignCast(ctx));
        return if (!self.b.isRunning()) "вікно браузера закрито без входу" else null;
    }

    /// Тимчасове вікно від самого запуску відкрите на сайті.
    fn prompt(ctx: *anyopaque, d: *diag.Diag) Error!void {
        _ = ctx;
        _ = d;
    }

    fn shared(ctx: *anyopaque) bool {
        _ = ctx;
        return false;
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *BrowserSource = @ptrCast(@alignCast(ctx));
        self.b.deinit();
        self.gpa.destroy(self);
    }
};

pub const App = struct {
    gpa: Allocator,
    io: Io,
    site: *site.Site,
    player: player.Player,
    queue: *Queue,
    seq: u64 = 0,
    /// Чим відкривати сайт для входу.
    browser_program: ?[]u8 = null,
    login: ?LoginState = null,
    screen: Screen = .catalog,
    catalog: Catalog,
    anime: ?AnimeView = null,
    popup: ?Popup = null,
    /// Жанри та роки копіюються в окрему арену: живуть довше за сторінки каталогу.
    menus: *Arena,
    genres: []const types.Link = &.{},
    years: []const types.Link = &.{},
    status: ?Status = null,
    resolving: ?Resolving = null,
    playback: ?Playback = null,
    /// Історія перегляду: досмотрені серії та місце, де зупинилися.
    hist: history.History,
    /// Коли історію останній раз записували на диск.
    saved: Io.Timestamp,
    autoplay: bool = true,
    tick: usize = 0,
    quit: bool = false,
    /// Арена кадру: малювання щоразу починається з нуля.
    frame: Arena,
    /// Буфер екрана для малювання.
    paint: tui.Screen = undefined,
    paint_cols: u16 = 0,
    paint_rows: u16 = 0,
    has_paint: bool = false,
    d: diag.Diag,

    /// Сайт уже з сесією (головний потік завантажив її з диска).
    /// Історію (`History.load` або порожню в тестах) App забирає собі.
    pub fn create(
        gpa: Allocator,
        io: Io,
        site_ptr: *site.Site,
        player_value: player.Player,
        browser_program: ?[]u8,
        history_value: history.History,
    ) Allocator.Error!*App {
        var hist = history_value;
        errdefer hist.deinit();
        const menus = try gpa.create(Arena);
        errdefer gpa.destroy(menus);
        menus.* = .init(gpa);
        const catalog = try Catalog.create(gpa, .latest);
        errdefer {
            var c = catalog;
            c.deinit();
        }
        const queue = try gpa.create(Queue);
        errdefer gpa.destroy(queue);
        queue.* = .{ .gpa = gpa, .io = io };
        const self = try gpa.create(App);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .site = site_ptr,
            .player = player_value,
            .queue = queue,
            .browser_program = browser_program,
            .catalog = catalog,
            .menus = menus,
            .hist = hist,
            .saved = Io.Timestamp.now(io, .awake),
            .frame = .init(gpa),
            .d = diag.Diag.init(gpa),
        };
        return self;
    }

    /// Повне прибирання. Безпечне після `run` (ідемпотентне); арени завдань, що
    /// ще працюють, навмисно лишаються ОС — писати в них ми не можемо.
    pub fn deinit(self: *App) void {
        self.cancelLogin();
        // Прапорець скасування не звільняємо: поток входу може ще його читати.
        // На нормальному шляху його звільняє onLogin; тут процес усе одно завершується.
        self.login = null;
        self.stopPlayback();
        // Ціль пошуку потоку належить фоновому завданню: воно звільнить її,
        // коли відповідь прийде в закриту чергу. Тут лише відчіпляємося.
        self.resolving = null;
        self.closePopup();
        self.catalog.deinit();
        if (self.anime) |view| self.disposeView(view);
        self.anime = null;
        self.menus.deinit();
        self.gpa.destroy(self.menus);
        self.hist.deinit();
        if (self.status) |s| self.gpa.free(s.text);
        // Черга живе до кінця процесу: фонові завдання можуть писати в неї
        // після звільнення App, і вони не мають звертатися до мертвої пам'яті.
        self.queue.close();
        self.d.deinit();
        self.frame.deinit();
        if (self.has_paint) self.paint.deinit();
        self.player.deinit();
        if (self.browser_program) |p| self.gpa.free(p);
        self.site.release();
        self.gpa.destroy(self);
    }

    /// Чи чекаємо на вхід у браузері.
    pub fn loginPending(self: *const App) bool {
        const login = self.login orelse return false;
        return !login.cancelled;
    }

    /// Сесія браузера, якщо користувач увійшов.
    pub fn session(self: *App) ?*const auth.Session {
        return self.site.session();
    }

    /// Що зараз завантажується (для індикатора в рядку стану).
    pub fn activity(self: *App, alloc: Allocator) Allocator.Error!?[]const u8 {
        if (self.loginPending()) {
            return try util.dupe(alloc, "Чекаю на вхід у браузері… (Esc — скасувати)");
        }
        if (self.resolving) |r| {
            return try util.fmt(alloc, "Отримую відео: {s}", .{r.title});
        }
        if (self.screen == .anime) {
            if (self.anime) |*view| {
                if (view.loading) return try util.dupe(alloc, "Завантажую сторінку аніме…");
            }
        }
        if (self.catalog.loading) {
            return try util.dupe(alloc, if (self.catalog.items.items.len == 0)
                "Завантажую список…"
            else
                "Завантажую наступну сторінку…");
        }
        return null;
    }

    fn nextReq(self: *App) u64 {
        self.seq += 1;
        return self.seq;
    }

    fn setStatus(self: *App, text: []const u8, is_error: bool) void {
        const copy = self.gpa.dupe(u8, text) catch return;
        if (self.status) |old| self.gpa.free(old.text);
        self.status = .{ .text = copy, .is_error = is_error };
    }

    fn info(self: *App, text: []const u8) void {
        self.setStatus(text, false);
    }

    fn errorStatus(self: *App, text: []const u8) void {
        self.setStatus(text, true);
    }

    /// Приймає вже виділений рядок стану, не роблячи другу копію.
    fn setStatusOwned(self: *App, text: []u8, is_error: bool) void {
        if (self.status) |old| self.gpa.free(old.text);
        self.status = .{ .text = text, .is_error = is_error };
    }

    fn infoOwned(self: *App, text: []u8) void {
        self.setStatusOwned(text, false);
    }

    fn errorStatusOwned(self: *App, text: []u8) void {
        self.setStatusOwned(text, true);
    }

    pub fn run(self: *App, terminal: *tui.Terminal) Error!void {
        self.loadCatalog(.latest);
        while (!self.quit) {
            const size = terminal.size();
            if (size.cols != self.paint_cols or size.rows != self.paint_rows) {
                self.screenResize(size.cols, size.rows) catch
                    return self.d.set("не вистачило пам'яті для екрана", .{});
            }
            self.draw(terminal) catch |err| switch (err) {
                error.OutOfMemory => return self.d.set("не вистачило пам'яті для кадру", .{}),
                error.WriteFailed => return self.d.set("не вдалося вивести кадр у термінал", .{}),
            };
            const key = terminal.pollKey(.fromMilliseconds(100)) catch
                return self.d.set("помилка читання клавіш", .{});
            if (key) |k| self.onKey(k);
            while (self.queue.tryPop()) |msg| self.onMsg(msg);
            // Місце в серії час від часу пишемо на диск: раптове закриття
            // термінала його не втратить.
            const elapsed = self.saved.untilNow(self.io, .awake);
            if (elapsed.nanoseconds >= HISTORY_SAVE.nanoseconds) {
                self.syncHistory();
            }
            self.tick +%= 1;
        }
        self.quitLogin();
        self.stopPlayback();
        self.hist.save(self.io) catch
            return self.d.set("не вдалося зберегти історію при виході", .{});
    }

    // ── малювання ──────────────────────────────────────────────────────────

    fn screenResize(self: *App, cols: u16, rows: u16) Allocator.Error!void {
        if (self.has_paint) {
            try self.paint.resize(self.gpa, cols, rows);
        } else {
            self.paint = try tui.Screen.init(self.gpa, cols, rows);
            self.has_paint = true;
        }
        self.paint_cols = cols;
        self.paint_rows = rows;
    }

    fn draw(self: *App, terminal: *tui.Terminal) error{ OutOfMemory, WriteFailed }!void {
        _ = self.frame.reset(.{ .retain_with_limit = 512 * 1024 });
        var writer = std.Io.Writer.Allocating.init(self.frame.allocator());
        ui.draw(&self.paint, self, self.frame.allocator());
        try self.paint.render(&writer.writer);
        try terminal.write(writer.written());
    }

    // ── клавіші ────────────────────────────────────────────────────────────

    fn onKey(self: *App, key: tui.Key) void {
        if (key == .ctrl_c) {
            self.quit = true;
            return;
        }
        if (self.popup != null) {
            self.onPopupKey(key);
            return;
        }
        // Esc спершу скасовує очікування входу, а вже потім повертає назад.
        if (key == .esc and self.loginPending()) {
            self.cancelLogin();
            self.info("Вхід скасовано");
            return;
        }
        if (key == .char and key.char == 'q') {
            self.quit = true;
        } else if ((key == .char and key.char == '?') or key == .f1) {
            self.popup = .help;
        } else if (key == .char and (key.char == '/' or key.char == 's')) {
            self.popup = .{ .search = .empty };
        } else if (key == .char and key.char == 'g') {
            self.openMenu(true);
        } else if (key == .char and key.char == 'y') {
            self.openMenu(false);
        } else if (key == .char and key.char == 'n') {
            self.loadCatalog(.latest);
        } else if (key == .char and key.char == 'i') {
            self.openHistory();
        } else if (key == .char and key.char == 'u') {
            self.account();
        } else if (key == .char and key.char == 'a') {
            self.autoplay = !self.autoplay;
            self.info(if (self.autoplay)
                "Автопродовження увімкнено: після серії запуститься наступна"
            else
                "Автопродовження вимкнено");
        } else if (key == .char and key.char == 'x') {
            if (self.playback != null or self.resolving != null) {
                // Незавершений пошук потоку звільнить свою ціль сам.
                self.resolving = null;
                self.stopPlayback();
                self.info("Відтворення зупинено");
            }
        } else {
            switch (self.screen) {
                .catalog => self.onCatalogKey(key),
                .anime => self.onAnimeKey(key),
            }
        }
    }

    fn onPopupKey(self: *App, key: tui.Key) void {
        switch (self.popup.?) {
            .help => self.closePopup(),
            .search => |*query| {
                switch (key) {
                    .esc => self.closePopup(),
                    .enter => {
                        const trimmed = util.trim(query.items);
                        const text = self.gpa.dupe(u8, trimmed) catch {
                            self.closePopup();
                            return;
                        };
                        self.closePopup();
                        if (text.len > 0) {
                            self.loadCatalog(.{ .search = text });
                            self.gpa.free(text);
                        } else {
                            self.gpa.free(text);
                        }
                    },
                    .backspace => popChar(query),
                    .ctrl_u => query.clearRetainingCapacity(),
                    .char => |c| pushChar(query, self.gpa, c) catch {},
                    else => {},
                }
            },
            .genres => |*state| self.onMenuPopupKey(state, key, true),
            .years => |*state| self.onMenuPopupKey(state, key, false),
            .hist => |*state| {
                const len = self.hist.items().len;
                switch (key) {
                    .esc => self.closePopup(),
                    .char => |c| {
                        if (c == 'q') {
                            self.closePopup();
                        } else if (c == 'd') {
                            self.removeHistoryEntry(state);
                        } else {
                            _ = navigate(state, len, key);
                        }
                    },
                    .enter => {
                        const card: ?types.Card = blk: {
                            const i = state.selected orelse break :blk null;
                            const items = self.hist.items();
                            if (i >= items.len) break :blk null;
                            break :blk .{ .title = items[i].title, .url = items[i].url };
                        };
                        self.closePopup();
                        if (card) |c| self.openAnime(c, false);
                    },
                    .delete => self.removeHistoryEntry(state),
                    else => _ = navigate(state, len, key),
                }
            },
            .account => |*state| {
                switch (key) {
                    .esc => self.closePopup(),
                    .char => |c| {
                        if (c == 'q') self.closePopup() else _ = navigate(state, 2, key);
                    },
                    .enter => {
                        // Перший пункт — профіль у браузері, другий — вийти.
                        const profile = (state.selected orelse 0) == 0;
                        self.closePopup();
                        if (profile) {
                            const url: []const u8 = if (self.session()) |s|
                                (s.profile orelse types.BASE ++ "/")
                            else
                                types.BASE ++ "/";
                            self.openBrowser(url);
                        } else {
                            self.logout();
                        }
                    },
                    else => _ = navigate(state, 2, key),
                }
            },
        }
    }

    fn onMenuPopupKey(self: *App, state: *ListState, key: tui.Key, genres_menu: bool) void {
        const links = if (genres_menu) self.genres else self.years;
        switch (key) {
            .esc => self.closePopup(),
            .char => |c| {
                if (c == 'q') {
                    self.closePopup();
                } else {
                    _ = navigate(state, links.len, key);
                }
            },
            .enter => {
                const link: ?types.Link = blk: {
                    const i = state.selected orelse break :blk null;
                    if (i >= links.len) break :blk null;
                    break :blk links[i];
                };
                self.closePopup();
                if (link) |l| {
                    self.loadCatalog(if (genres_menu) .{ .genre = l } else .{ .year = l });
                }
            },
            else => _ = navigate(state, links.len, key),
        }
    }

    fn removeHistoryEntry(self: *App, state: *ListState) void {
        const index = state.selected orelse return;
        var entry = self.hist.remove(index) orelse return;
        defer entry.deinit(self.gpa);
        // Вибір лишається на тому самому місці списку.
        const last = self.hist.items().len -| 1;
        state.select(@min(index, last));
        const text = util.fmt(self.gpa, "Видалено з історії: {s}", .{entry.title}) catch return;
        self.infoOwned(text);
        self.saveHistory();
    }

    fn openMenu(self: *App, genres_menu: bool) void {
        const links = if (genres_menu) self.genres else self.years;
        if (links.len == 0) {
            self.errorStatus("Меню ще не завантажено: зачекайте на список або натисніть r");
            return;
        }
        const current: ?usize = switch (self.catalog.source) {
            .genre => |link| if (genres_menu) indexOfLink(links, link) else null,
            .year => |link| if (!genres_menu) indexOfLink(links, link) else null,
            else => null,
        };
        var state = ListState{};
        state.select(current orelse 0);
        self.popup = if (genres_menu) .{ .genres = state } else .{ .years = state };
    }

    /// `i`: історія перегляду — звідси продовжують з місця зупинки.
    fn openHistory(self: *App) void {
        var state = ListState{};
        state.select(0);
        self.popup = .{ .hist = state };
    }

    fn closePopup(self: *App) void {
        if (self.popup) |popup| {
            switch (popup) {
                .search => |query| {
                    var q = query;
                    q.deinit(self.gpa);
                },
                else => {},
            }
            self.popup = null;
        }
    }

    fn onCatalogKey(self: *App, key: tui.Key) void {
        if (navigate(&self.catalog.state, self.catalog.items.items.len, key)) {
            self.maybeLoadMore();
            return;
        }
        if (key == .enter or key == .right or (key == .char and key.char == 'l')) {
            if (self.catalog.selected()) |card| self.openAnime(card.*, false);
        } else if (key == .char and key.char == 'o') {
            if (self.catalog.selected()) |card| self.openBrowser(card.url);
        } else if (key == .char and key.char == 'r') {
            if (self.catalog.error_text != null and self.catalog.items.items.len > 0) {
                self.loadMore();
            } else {
                self.loadCatalog(self.catalog.source);
            }
        } else if (key == .esc and !self.catalog.source.isLatest()) {
            self.loadCatalog(.latest);
        }
    }

    fn onAnimeKey(self: *App, key: tui.Key) void {
        if (self.anime == null) {
            self.screen = .catalog;
            return;
        }
        const view = &self.anime.?;
        if (key == .esc or key == .backspace) {
            self.screen = .catalog;
        } else if (key == .tab or key == .backtab) {
            view.focus = if (view.focus == .groups) .episodes else .groups;
        } else if (key == .left or (key == .char and key.char == 'h')) {
            view.focus = .groups;
        } else if (key == .right or (key == .char and key.char == 'l')) {
            view.focus = .episodes;
        } else if (key == .enter and view.focus == .groups) {
            if (view.group() != null) view.focus = .episodes;
        } else if (key == .enter) {
            self.playSelected();
        } else if (key == .char and key.char == 'r') {
            const card = view.card;
            self.openAnime(card, true);
        } else if (key == .char and key.char == 'o') {
            const url = if (view.focus == .episodes)
                (if (view.episode()) |e| e.url else view.card.url)
            else
                view.card.url;
            self.openBrowser(url);
        } else {
            switch (view.focus) {
                .groups => {
                    if (navigate(&view.group_state, view.groups.len, key)) {
                        // Номер серії зберігається при зміні озвучки.
                        const len = if (view.group()) |g| g.episodes.len else 0;
                        const episode_index = view.episode_state.selected orelse 0;
                        view.episode_state.select(if (len > 0) @min(episode_index, len - 1) else null);
                    }
                },
                .episodes => {
                    const len = if (view.group()) |g| g.episodes.len else 0;
                    _ = navigate(&view.episode_state, len, key);
                },
            }
        }
    }

    // ── фонові завдання ────────────────────────────────────────────────────

    fn loadCatalog(self: *App, source: site.Source) void {
        self.screen = .catalog;
        const req = self.nextReq();
        var catalog = Catalog.create(self.gpa, source) catch return;
        catalog.req = req;
        self.catalog.deinit();
        self.catalog = catalog;
        const page = self.catalog.source.firstPage(self.catalog.arena.allocator()) catch return;
        self.fetchListing(req, page);
    }

    fn loadMore(self: *App) void {
        const catalog = &self.catalog;
        const next = catalog.next orelse return;
        const page = (catalog.source.page(next) catch return) orelse return;
        catalog.loading = true;
        catalog.error_text = null;
        self.fetchListing(catalog.req, page);
    }

    /// Догружає сторінки, поки до кінця списку менше ніж екран.
    fn maybeLoadMore(self: *App) void {
        const catalog = &self.catalog;
        const margin = @max(catalog.viewport, 3);
        const near_end = if (catalog.state.selected) |i|
            i + margin >= catalog.items.items.len
        else
            false;
        if (near_end and !catalog.loading and catalog.error_text == null and catalog.next != null) {
            self.loadMore();
        }
    }

    /// Копіює сторінку в арену завдання: старі арени можуть зникнути раніш, ніж
    /// завдання почне працювати.
    fn fetchListing(self: *App, req: u64, page: site.PageRef) void {
        const arena = self.gpa.create(Arena) catch return;
        arena.* = .init(self.gpa);
        const copied: site.PageRef = switch (page) {
            .url => |url| .{ .url = arena.allocator().dupe(u8, url) catch {
                destroyArena(self.gpa, arena);
                return;
            } },
            .search => |s| .{ .search = .{
                .query = arena.allocator().dupe(u8, s.query) catch {
                    destroyArena(self.gpa, arena);
                    return;
                },
                .start = s.start,
            } },
        };
        self.site.retain();
        const thread = std.Thread.spawn(.{}, listingTask, .{ self.site, self.queueRef(), arena, req, copied }) catch {
            self.site.release();
            destroyArena(self.gpa, arena);
            return;
        };
        thread.detach();
    }

    fn listingTask(
        site_ptr: *site.Site,
        queue: *Queue,
        arena: *Arena,
        req: u64,
        page: site.PageRef,
    ) void {
        defer site_ptr.release();
        var d = diag.Diag.init(arena.allocator());
        defer d.deinit();
        if (site_ptr.listing(&d, arena.allocator(), page)) |page_value| {
            queue.push(.{ .listing = .{ .req = req, .arena = arena, .page = page_value, .error_text = "" } });
        } else |_| {
            const text = arena.allocator().dupe(u8, d.message()) catch "";
            queue.push(.{ .listing = .{ .req = req, .arena = arena, .page = null, .error_text = text } });
        }
    }

    fn openAnime(self: *App, card: types.Card, reload: bool) void {
        self.screen = .anime;
        const same = if (self.anime) |*view|
            util.eql(view.card.url, card.url) and view.error_text == null
        else
            false;
        if (same and !reload) return;
        const req = self.nextReq();
        const view = AnimeView.create(self.gpa, card, req) catch return;
        if (self.anime) |old| self.disposeView(old);
        self.anime = view;
        self.site.retain();
        const thread = std.Thread.spawn(.{}, animeTask, .{ self.site, self.queueRef(), view.arena, req, view.card.url }) catch {
            self.site.release();
            self.anime = null;
            destroyArena(self.gpa, view.arena);
            return;
        };
        thread.detach();
    }

    fn animeTask(
        site_ptr: *site.Site,
        queue: *Queue,
        arena: *Arena,
        req: u64,
        url: []const u8,
    ) void {
        defer site_ptr.release();
        var d = diag.Diag.init(arena.allocator());
        defer d.deinit();
        if (site_ptr.anime(&d, arena.allocator(), url)) |page| {
            queue.push(.{ .anime = .{ .req = req, .arena = arena, .page = page, .error_text = "" } });
        } else |_| {
            const text = arena.allocator().dupe(u8, d.message()) catch "";
            queue.push(.{ .anime = .{ .req = req, .arena = arena, .page = null, .error_text = text } });
        }
    }

    fn playSelected(self: *App) void {
        if (self.anime == null) return;
        const view = &self.anime.?;
        const group_index = view.group_state.selected orelse return;
        const index = view.episode_state.selected orelse return;
        const group = view.group() orelse return;
        if (index >= group.episodes.len) return;
        if (!group.playable()) {
            const text = if (group.dead()) |reason|
                util.fmt(
                    self.gpa,
                    "Плеєр {s} більше не працює: {s}",
                    .{ group.player(), reason },
                ) catch return
            else
                util.fmt(
                    self.gpa,
                    "Плеєр {s} не підтримується — o: відкрити серію в браузері",
                    .{group.player()},
                ) catch return;
            self.errorStatusOwned(text);
            return;
        }
        const target = PlayTarget.create(
            self.gpa,
            view.title(),
            view.card.url,
            group_index,
            group.path,
            group.episodes,
            index,
        ) catch return;
        self.resolve(target);
    }

    /// Шукає пряме посилання на серію у фоні; плеєр стартує після відповіді.
    fn resolve(self: *App, target: PlayTarget) void {
        const req = self.nextReq();
        const title = target.title(target.arena.allocator()) catch "";
        // Старе очікування більше не потрібне; його ціль звільнить завдання,
        // коли прийде відповідь (req тоді вже не збігається).
        self.resolving = .{ .req = req, .target = target, .title = title };
        // Адреса серії копіюється в арену завдання: ціль може зникнути.
        const arena = self.gpa.create(Arena) catch {
            self.abortResolve();
            return;
        };
        arena.* = .init(self.gpa);
        const url = arena.allocator().dupe(u8, target.episode().url) catch {
            destroyArena(self.gpa, arena);
            self.abortResolve();
            return;
        };
        // Звіт виділяється тут: без пам'яті в завданні очікування лишилося б без відповіді,
        // а ціль, на яку дивиться екран, — звільненою.
        const outcome = self.gpa.create(StreamOutcome) catch {
            destroyArena(self.gpa, arena);
            self.abortResolve();
            return;
        };
        const target_copy = self.resolving.?.target;
        self.site.retain();
        const thread = std.Thread.spawn(.{}, streamTask, .{ self.site, self.queueRef(), arena, outcome, req, target_copy, url }) catch {
            self.site.release();
            self.gpa.destroy(outcome);
            destroyArena(self.gpa, arena);
            self.abortResolve();
            return;
        };
        thread.detach();
    }

    fn abortResolve(self: *App) void {
        if (self.resolving) |r| {
            var target = r.target;
            target.deinit();
        }
        self.resolving = null;
    }

    fn streamTask(
        site_ptr: *site.Site,
        queue: *Queue,
        arena: *Arena,
        outcome: *StreamOutcome,
        req: u64,
        target: PlayTarget,
        embed: []const u8,
    ) void {
        defer site_ptr.release();
        var d = diag.Diag.init(arena.allocator());
        defer d.deinit();
        if (site_ptr.stream(&d, arena.allocator(), embed)) |stream| {
            outcome.* = .{ .req = req, .arena = arena, .target = target, .stream = stream, .error_text = "" };
        } else |_| {
            const text = arena.allocator().dupe(u8, d.message()) catch "";
            outcome.* = .{ .req = req, .arena = arena, .target = target, .stream = null, .error_text = text };
        }
        queue.push(.{ .stream = outcome });
    }

    fn launch(self: *App, target_in: PlayTarget, stream: *const types.Stream, outcome_arena: *Arena) void {
        var target = target_in;
        self.stopPlayback();
        const title = target.title(self.gpa) catch {
            target.deinit();
            destroyArena(self.gpa, outcome_arena);
            return;
        };
        // Серія, на якій зупинилися, починається з того самого місця.
        const start: ?f64 = if (self.hist.get(target.anime_url)) |entry|
            entry.resumePosition(target.episode())
        else
            null;
        const child = self.player.spawn(&self.d, stream, title, start) catch {
            self.errorStatus(self.d.message());
            self.d.text.clearRetainingCapacity();
            self.gpa.free(title);
            target.deinit();
            destroyArena(self.gpa, outcome_arena);
            return;
        };
        const id = self.nextReq();
        if (child.stdout) |stdout| {
            if (std.Thread.spawn(.{}, watchPlayer, .{ id, stdout, self.queueRef(), self.io, self.gpa })) |t| {
                // watchPlayer стає єдиним власником stdout і закриває його на EOF.
                child.stdout = null;
                t.detach();
            } else |_| {}
        }
        self.hist.started(
            target.anime_url,
            target.anime,
            target.path,
            target.episode(),
            target.episodes.len,
        ) catch {
            child.kill(self.io);
            self.gpa.destroy(child);
            self.gpa.free(title);
            target.deinit();
            destroyArena(self.gpa, outcome_arena);
            return;
        };
        if (self.anime) |*view| {
            if (util.eql(view.card.url, target.anime_url)) {
                view.group_state.select(target.group);
                view.episode_state.select(target.index);
            }
        }
        if (util.fmt(self.gpa, "Відтворення: {s}", .{title})) |text| {
            self.infoOwned(text);
        } else |_| {}
        self.gpa.free(title);
        self.saveHistory();
        self.playback = .{ .id = id, .child = child, .target = target };
        // Потік потрібен лише для запуску плеєра.
        destroyArena(self.gpa, outcome_arena);
    }

    fn stopPlayback(self: *App) void {
        var playback = (self.playback) orelse return;
        self.playback = null;
        recordHistory(&self.hist, playback.target, playback.progress, false);
        playback.child.kill(self.io);
        self.gpa.destroy(playback.child);
        playback.target.deinit();
    }

    /// Записує історію на диск; помилка показується в рядку стану.
    fn saveHistory(self: *App) void {
        self.hist.save(self.io) catch {
            self.errorStatus("Не вдалося зберегти історію");
            return;
        };
    }

    /// Пише поточне місце в серії та історію на диск.
    fn syncHistory(self: *App) void {
        self.saved = Io.Timestamp.now(self.io, .awake);
        if (self.playback) |*playback| {
            recordHistory(&self.hist, playback.target, playback.progress, false);
        }
        self.saveHistory();
    }

    fn openBrowser(self: *App, url: []const u8) void {
        const text = util.fmt(self.gpa, "Відкриваю в браузері: {s}", .{url}) catch return;
        self.infoOwned(text);
        const arena = self.gpa.create(Arena) catch return;
        arena.* = .init(self.gpa);
        const url_copy = arena.allocator().dupe(u8, url) catch {
            destroyArena(self.gpa, arena);
            return;
        };
        const thread = std.Thread.spawn(.{}, openBrowserTask, .{ self.queueRef(), arena, self.io, url_copy }) catch {
            destroyArena(self.gpa, arena);
            return;
        };
        thread.detach();
    }

    fn openBrowserTask(queue: *Queue, arena: *Arena, io: Io, url: []const u8) void {
        const gpa = arena.child_allocator;
        // Без cmd.exe: у ньому `&` з адреси (`?a=1&b=2`) став би наступною командою.
        const target = browserUrl(arena.allocator(), url) catch url;
        const argv: []const []const u8 = if (@import("builtin").os.tag == .windows)
            &.{ "rundll32", "url.dll,FileProtocolHandler", target }
        else
            &.{ "xdg-open", target };
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = if (@import("builtin").os.tag == .windows) null else 0,
        }) catch {
            const failed = gpa.create(Failed) catch {
                destroyArena(gpa, arena);
                return;
            };
            const text = util.fmt(
                arena.allocator(),
                "Не вдалося відкрити браузер: {s}",
                .{@errorName(error.FileNotFound)},
            ) catch {
                destroyArena(gpa, arena);
                gpa.destroy(failed);
                return;
            };
            failed.* = .{ .arena = arena, .text = text };
            queue.push(.{ .failed = failed });
            return;
        };
        // Процес короткий: дочекаємося, щоб не лишити зомбі.
        if (child.wait(io)) |_| {} else |_| {}
        destroyArena(gpa, arena);
    }

    /// Адреса для браузера: пробіли й лапки — у %-коді, щоб вона лишалася одним аргументом.
    fn browserUrl(alloc: Allocator, url: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (url) |c| switch (c) {
            ' ' => try out.appendSlice(alloc, "%20"),
            '"' => try out.appendSlice(alloc, "%22"),
            else => try out.append(alloc, c),
        };
        return out.toOwnedSlice(alloc);
    }

    /// `u`: гість входить через браузер, увійдений бачить меню аккаунта.
    fn account(self: *App) void {
        if (self.loginPending()) {
            self.info("Браузер уже чекає на вхід: Esc — скасувати");
        } else if (self.session() != null) {
            self.popup = .{ .account = .{ .selected = 0 } };
        } else {
            self.startLogin();
        }
    }

    fn startLogin(self: *App) void {
        const program = self.browser_program orelse {
            self.errorStatus(
                "Браузер не знайдено: потрібен Firefox або Chromium-браузер, або вкажіть --browser",
            );
            return;
        };
        const req = self.nextReq();
        const url: []const u8 = types.BASE ++ "/";
        const cancel = self.gpa.create(std.atomic.Value(bool)) catch return;
        cancel.* = .init(false);
        // Арена звіту виділяється тут: без неї завдання не змогло б відповісти,
        // і вхід лишився б у стані з уже звільненим прапорцем.
        const arena = self.gpa.create(Arena) catch {
            self.gpa.destroy(cancel);
            return;
        };
        arena.* = .init(self.gpa);
        // Firefox віддає вхід із власного профілю користувача — з уже наявними
        // паролями й входами. Без профілю (і в Chromium-браузерів, чиї cookies
        // зашифровані) — з окремого чистого вікна.
        var child: ?*browser.ChildHandle = null;
        var source: ?auth.CookieSource = null;
        if (browser.usesFirefoxProfile(program)) {
            if (firefox.find(self.gpa, self.io)) |profile| {
                if (auth.ProfileSource.create(self.gpa, self.io, program, url, profile)) |ps| {
                    source = ps.source();
                } else |_| {}
            }
        }
        if (source == null) {
            const launched = browser.Browser.launch(self.gpa, self.io, program, url, &self.d) catch {
                self.errorStatus(self.d.message());
                self.d.text.clearRetainingCapacity();
                destroyArena(self.gpa, arena);
                self.gpa.destroy(cancel);
                return;
            };
            child = launched.handle();
            const wrapper = BrowserSource.create(self.gpa, launched) catch {
                launched.deinit();
                destroyArena(self.gpa, arena);
                self.gpa.destroy(cancel);
                return;
            };
            source = wrapper.source();
        }
        self.login = .{ .req = req, .cancel = cancel, .child = child };
        const thread = std.Thread.spawn(.{}, loginTask, .{ self.queueRef(), source.?, arena, self.io, req, cancel }) catch {
            source.?.vtable.deinit(source.?.ctx);
            destroyArena(self.gpa, arena);
            self.gpa.destroy(cancel);
            self.login = null;
            return;
        };
        thread.detach();
    }

    fn loginTask(
        queue: *Queue,
        source_value: auth.CookieSource,
        arena: *Arena,
        io: Io,
        req: u64,
        cancel: *std.atomic.Value(bool),
    ) void {
        var source = source_value;
        const gpa = arena.child_allocator;
        var d = diag.Diag.init(arena.allocator());
        defer d.deinit();
        if (auth.login(&source, gpa, io, &d, cancel)) |session_value| {
            // Спершу закрити тимчасове вікно і прибрати профіль, лише потім
            // повідомити: на це повідомлення чекає вихід із програми.
            source.vtable.deinit(source.ctx);
            queue.push(.{ .login = .{ .req = req, .arena = arena, .session = session_value, .error_text = null, .cancel = cancel } });
        } else |_| {
            source.vtable.deinit(source.ctx);
            const text = arena.allocator().dupe(u8, d.message()) catch "";
            queue.push(.{ .login = .{ .req = req, .arena = arena, .session = null, .error_text = text, .cancel = cancel } });
        }
    }

    fn onLogin(self: *App, req: u64, arena: *Arena, result: ?auth.Session, error_text: ?[]const u8, cancel: *std.atomic.Value(bool)) void {
        defer self.gpa.destroy(cancel);
        // Скасований або застарілий вхід ігноруємо: про нього вже сказано.
        var maybe_result = result;
        const login = self.login orelse {
            if (maybe_result) |*s| s.deinit(self.gpa);
            destroyArena(self.gpa, arena);
            return;
        };
        if (login.req != req) {
            if (maybe_result) |*s| s.deinit(self.gpa);
            destroyArena(self.gpa, arena);
            return;
        }
        self.login = null;
        if (login.cancelled) {
            if (maybe_result) |*s| s.deinit(self.gpa);
            destroyArena(self.gpa, arena);
            return;
        }
        if (maybe_result) |result_session| {
            var session_value = result_session;
            const name = self.gpa.dupe(u8, session_value.label()) catch {
                session_value.deinit(self.gpa);
                destroyArena(self.gpa, arena);
                return;
            };
            defer self.gpa.free(name);
            if (session_value.save(self.gpa, self.io)) {
                if (util.fmt(self.gpa, "Ви увійшли як {s}", .{name})) |text| {
                    self.infoOwned(text);
                } else |_| {}
            } else |_| {
                if (util.fmt(self.gpa, "Ви увійшли як {s}, але сесію не збережено", .{name})) |text| {
                    self.errorStatusOwned(text);
                } else |_| {}
            }
            self.site.replaceSession(session_value);
            session_value.deinit(self.gpa);
            // Завантажене як гість застаріло.
            self.clearAnime();
            self.loadCatalog(self.catalog.source);
        } else {
            self.errorStatus(error_text orelse "не вдалося увійти");
        }
        destroyArena(self.gpa, arena);
    }

    fn logout(self: *App) void {
        const session_ptr = self.site.session();
        const shared = if (session_ptr) |s| s.shared else false;
        if (session_ptr) |s| {
            if (!s.shared) {
                if (copySession(self.gpa, s)) |copy| {
                    if (std.Thread.spawn(.{}, logoutTask, .{ copy, self.gpa, self.io })) |thread| {
                        thread.detach();
                    } else |_| {
                        var c = copy;
                        c.deinit(self.gpa);
                    }
                } else |_| {}
            }
        }
        auth.Session.forget(self.gpa, self.io);
        self.site.clearSession();
        self.clearAnime();
        self.info(if (shared)
            "Сесію браузера забуто: у самому браузері ви досі увійшли"
        else
            "Ви вийшли");
        self.loadCatalog(self.catalog.source);
    }

    fn logoutTask(session_value: auth.Session, gpa: Allocator, io: Io) void {
        var s = session_value;
        defer s.deinit(gpa);
        auth.logout(&s, gpa, io);
    }

    /// Сторінка аніме більше не потрібна. Якщо її ще завантажують, арену
    /// звільнить звіт завдання; інакше звільняємо одразу.
    fn clearAnime(self: *App) void {
        if (self.anime) |old| self.disposeView(old);
        self.anime = null;
    }

    fn disposeView(self: *App, view: AnimeView) void {
        if (!view.loading) destroyArena(self.gpa, view.arena);
    }

    /// Сайт більше не вважає сесію чинною: закінчилася або вийшли в браузері.
    fn expireSession(self: *App) void {
        auth.Session.forget(self.gpa, self.io);
        self.site.clearSession();
        self.errorStatus("Сесія закінчилася: u — увійти ще раз");
    }

    /// Скасовує вхід. Фонове завдання побачить скасування (або закрите
    /// тимчасове вікно), прибере тимчасовий профіль і лише тоді звітиться —
    /// до того вхід лишається в стані.
    fn cancelLogin(self: *App) void {
        if (self.login) |*login| {
            login.cancelled = true;
            login.cancel.store(true, .monotonic);
            if (login.child) |child| child.stop(self.io);
        }
    }

    /// Перед виходом: скасовуємо вхід, а якщо відкрите тимчасове вікно —
    /// дочікуємося прибирання профілю.
    fn quitLogin(self: *App) void {
        const login = self.login orelse return;
        const waits = login.child != null;
        const req = login.req;
        self.cancelLogin();
        if (!waits) return;
        const deadline = Io.Clock.Timestamp.fromNow(self.io, .{ .raw = LOGIN_QUIT_WAIT, .clock = .awake });
        while (self.login != null) {
            const remaining = Io.Clock.Timestamp.now(self.io, .awake).durationTo(deadline);
            if (remaining.raw.nanoseconds <= 0) break;
            const msg = self.queue.popTimed(remaining.raw) orelse break;
            if (msg == .login and msg.login.req == req) {
                self.onMsg(msg);
                break;
            }
            self.onMsg(msg);
        }
    }

    fn onMsg(self: *App, msg: Msg) void {
        switch (msg) {
            .listing => |payload| self.onListing(payload.req, payload.arena, payload.page, payload.error_text),
            .anime => |payload| self.onAnime(payload.req, payload.arena, payload.page, payload.error_text),
            .stream => |outcome| self.onStream(outcome),
            .progress => |payload| {
                if (self.playback) |*playback| {
                    if (playback.id == payload.id) {
                        playback.progress = payload.progress;
                    }
                }
            },
            .exited => |payload| self.onExited(payload.id, payload.reason, payload.last_line[0..payload.last_line_len]),
            .failed => |failed| {
                self.errorStatus(failed.text);
                const gpa = failed.arena.child_allocator;
                destroyArena(gpa, failed.arena);
                gpa.destroy(failed);
            },
            .login => |payload| self.onLogin(payload.req, payload.arena, payload.session, payload.error_text, payload.cancel),
        }
    }

    fn onListing(self: *App, req: u64, arena: *Arena, result: ?types.ListingPage, error_text: []const u8) void {
        if (req != self.catalog.req) {
            destroyArena(self.gpa, arena);
            return;
        }
        const catalog = &self.catalog;
        catalog.loading = false;
        const page = result orelse {
            catalog.error_text = if (error_text.len > 0) error_text else "помилка запиту";
            catalog.page_arenas.append(self.gpa, arena) catch {};
            return;
        };
        if (self.genres.len == 0 and page.genres.len > 0) {
            self.genres = self.copyLinks(page.genres);
        }
        if (self.years.len == 0 and page.years.len > 0) {
            self.years = self.copyLinks(page.years);
        }
        for (page.cards) |card| {
            if (self.markSeen(card.url))
                catalog.items.append(self.gpa, card) catch {};
        }
        catalog.next = page.next;
        catalog.pages += 1;
        catalog.last_page = page.last_page orelse catalog.last_page;
        catalog.found = page.found orelse catalog.found;
        if (catalog.items.items.len == 0) {
            catalog.notice = page.notice orelse "Тут поки порожньо";
        } else if (catalog.state.selected == null) {
            catalog.state.select(0);
        }
        catalog.page_arenas.append(self.gpa, arena) catch {};
        self.maybeLoadMore();
        if (self.session() != null and !page.logged_in) {
            self.expireSession();
        }
    }

    fn copyLinks(self: *App, links: []const types.Link) []const types.Link {
        const alloc = self.menus.allocator();
        const out = alloc.alloc(types.Link, links.len) catch return &.{};
        for (links, 0..) |link, i| {
            out[i] = .{
                .name = alloc.dupe(u8, link.name) catch return out[0..i],
                .url = alloc.dupe(u8, link.url) catch return out[0..i],
            };
        }
        return out;
    }

    /// Повертає true, якщо адресу бачимо вперше (помічник дедуплікації).
    fn markSeen(self: *App, url: []const u8) bool {
        for (self.catalog.seen.items) |seen| {
            if (util.eql(seen, url)) return false;
        }
        const copy = self.gpa.dupe(u8, url) catch return false;
        self.catalog.seen.append(self.gpa, copy) catch {
            self.gpa.free(copy);
            return false;
        };
        return true;
    }

    fn onAnime(self: *App, req: u64, arena: *Arena, result: ?site.AnimePage, error_text: []const u8) void {
        // Звіт про сторінку, яку вже замінено: арена більше не потрібна.
        const view = &(self.anime orelse {
            destroyArena(self.gpa, arena);
            return;
        });
        if (view.req != req) {
            destroyArena(self.gpa, arena);
            return;
        }
        view.loading = false;
        const page = result orelse {
            view.error_text = if (error_text.len > 0) error_text else "помилка запиту";
            return;
        };
        view.details = page.details;
        view.groups = page.groups;
        const playing: ?PlayTarget = if (self.playback) |*playback|
            (if (util.eql(playback.target.anime_url, view.card.url) and playback.target.group < view.groups.len)
                playback.target
            else
                null)
        else
            null;
        var group: ?usize = null;
        var episode_index: ?usize = null;
        if (playing) |target| {
            group = target.group;
            episode_index = target.index;
        } else if (self.hist.get(view.card.url)) |entry| {
            // Нічого не дивилися або варіант серій зник із сайту — типовий
            // варіант; тут — є збережене місце.
            if (entry.resumeIn(view.groups)) |resumed| {
                group = resumed.group;
                episode_index = resumed.episode;
            }
        }
        if (group == null) {
            group = defaultGroup(view.groups);
            episode_index = if (group != null) 0 else null;
        }
        view.group_state.select(group);
        view.episode_state.select(episode_index);
        view.focus = if (group != null) .episodes else .groups;
    }

    fn onStream(self: *App, outcome: *StreamOutcome) void {
        const resolving = self.resolving orelse {
            discardOutcome(outcome);
            return;
        };
        if (resolving.req != outcome.req) {
            discardOutcome(outcome);
            return;
        }
        self.resolving = null;
        if (outcome.stream) |*stream| {
            // Володіння переходить у launch: арену нищить він (у разі невдачі — там само).
            const target = outcome.target;
            const stream_val = stream.*;
            const outcome_arena = outcome.arena;
            self.gpa.destroy(outcome);
            self.launch(target, &stream_val, outcome_arena);
            return;
        }
        const title = outcome.target.title(self.frame.allocator()) catch "";
        if (util.fmt(self.gpa, "{s}: {s}", .{ title, outcome.error_text })) |text| {
            self.errorStatusOwned(text);
        } else |_| {}
        discardOutcome(outcome);
    }

    fn discardOutcome(outcome: *StreamOutcome) void {
        outcome.target.deinit();
        const gpa = outcome.arena.child_allocator;
        destroyArena(gpa, outcome.arena);
        gpa.destroy(outcome);
    }

    fn onExited(self: *App, id: u64, reason: ExitReason, last_line: []const u8) void {
        var playback = self.playback orelse return;
        if (playback.id != id) return;
        self.playback = null;
        if (playback.child.wait(self.io)) |_| {} else |_| {}
        self.gpa.destroy(playback.child);
        // Кінець серії: mpv сказав «End of file»; або mpv закрили на ендінгу (менше 10%
        // і не більше 3 хвилин до кінця — те саме правило, що й для «досмотрено»);
        // або mpv завершився інакше (помилка, без рядка виходу) в останніх секундах.
        const reached_end = reason == .end_of_file or nearEnd(playback.progress) or
            (reason != .quit and atEnd(playback.progress));
        recordHistory(&self.hist, playback.target, playback.progress, reached_end);
        if (reached_end) self.saveHistory();
        switch (if (reached_end) ExitReason.end_of_file else reason) {
            .end_of_file => {
                // Поки шукається серія, яку вибрав користувач, автопродовження її не перебиває.
                if (self.autoplay and self.resolving == null) {
                    if (playback.target.next()) |next_target| {
                        if (util.fmt(self.gpa, "Далі: {s}", .{next_target.episode().title})) |text| {
                            self.infoOwned(text);
                        } else |_| {}
                        // Арена цілі переходить у нове очікування.
                        self.resolve(next_target);
                        return;
                    }
                }
                if (self.resolving == null) self.info("Перегляд завершено");
            },
            .quit, .none => self.info("Плеєр закрито"),
            .other => {
                if (last_line.len > 0) {
                    if (util.fmt(
                        self.gpa,
                        "Плеєр завершився з помилкою: {s}",
                        .{last_line},
                    )) |text| {
                        self.errorStatusOwned(text);
                    } else |_| {}
                } else if (util.fmt(self.gpa, "Плеєр завершився з помилкою", .{})) |text| {
                    self.errorStatusOwned(text);
                } else |_| {}
            },
        }
        playback.target.deinit();
    }

    fn queueRef(self: *App) *Queue {
        return self.queue;
    }
};

/// Записує в історію, де зупинилося відтворення. Серію після її кінця або
/// неподалік від нього (`nearEnd`) вважаємо досмотреною.
fn recordHistory(
    hist: *history.History,
    target: PlayTarget,
    progress: ?player.Progress,
    reached_end: bool,
) void {
    const episode = target.episode();
    const position: ?f64 = if (progress) |p| p.pos else null;
    const duration: ?f64 = if (progress) |p| p.duration else null;
    hist.updatePosition(target.anime_url, episode, position, duration);
    if (reached_end or nearEnd(progress)) {
        hist.finished(target.anime_url, episode.title);
    }
}

/// Неподалік від кінця: менше 10% і не більше 3 хвилин — ендінг або титри.
fn nearEnd(progress: ?player.Progress) bool {
    const p = progress orelse return false;
    const pos = p.pos orelse return false;
    const duration = p.duration orelse return false;
    return duration > 0.0 and pos >= duration * 0.9 and duration - pos <= 180.0;
}

/// Скільки секунд до кінця ще вважаються кінцем: рядок стану mpv оновлюється не щомиті.
const END_SLACK: f64 = 5.0;

/// Останнє відоме місце — в останніх секундах серії.
fn atEnd(progress: ?player.Progress) bool {
    const p = progress orelse return false;
    const pos = p.pos orelse return false;
    const duration = p.duration orelse return false;
    return duration > 0.0 and duration - pos <= END_SLACK;
}

test "кінець серії: ендінг і останні секунди" {
    // Закрили на ендінгу: півтори хвилини до кінця 23-хвилинної серії.
    try testing.expect(nearEnd(.{ .pos = 1330, .duration = 1420 }));
    // Середина серії й довгий фільм за 5 хвилин до кінця — ще не кінець.
    try testing.expect(!nearEnd(.{ .pos = 700, .duration = 1420 }));
    try testing.expect(!nearEnd(.{ .pos = 6900, .duration = 7200 }));
    // Останні секунди — кінець навіть для коротких файлів.
    try testing.expect(atEnd(.{ .pos = 27, .duration = 30 }));
    try testing.expect(!atEnd(.{ .pos = 20, .duration = 30 }));
    // Тривалість невідома — судити нема з чого.
    try testing.expect(!nearEnd(.{ .pos = 1330 }));
    try testing.expect(!atEnd(null));
}

/// Типовий варіант: українська озвучка в плеєрі з прямим потоком.
fn defaultGroup(groups: []const types.Group) ?usize {
    for (groups, 0..) |g, i| {
        if (g.playable() and g.path.len > 0 and util.startsWith(g.path[0], "ОЗВУЧ")) return i;
    }
    for (groups, 0..) |g, i| {
        if (g.playable()) return i;
    }
    return if (groups.len > 0) 0 else null;
}

/// Переміщення у списку; повертає `true`, якщо клавіша навігаційна.
pub fn navigate(state: *ListState, len: usize, key: tui.Key) bool {
    const delta: isize = switch (key) {
        .up => -1,
        .down => 1,
        .page_up => -10,
        .page_down => 10,
        .home => std.math.minInt(isize),
        .end => std.math.maxInt(isize),
        .char => |c| switch (c) {
            'k' => -1,
            'j' => 1,
            else => return false,
        },
        else => return false,
    };
    if (len > 0) {
        const current: isize = @intCast(state.selected orelse 0);
        const shifted = std.math.add(isize, current, delta) catch
            @as(isize, if (delta < 0) std.math.minInt(isize) else std.math.maxInt(isize));
        const target = std.math.clamp(shifted, 0, @as(isize, @intCast(len)) - 1);
        state.select(@intCast(target));
    }
    return true;
}

fn indexOfLink(links: []const types.Link, link: types.Link) ?usize {
    for (links, 0..) |l, i| {
        if (util.eql(l.url, link.url)) return i;
    }
    return null;
}

fn destroyArena(gpa: Allocator, arena: *Arena) void {
    arena.deinit();
    gpa.destroy(arena);
}

/// Вставляє символ UTF-8 у кінець буфера пошуку.
fn pushChar(query: *std.ArrayList(u8), gpa: Allocator, c: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(c, &buf) catch return;
    try query.appendSlice(gpa, buf[0..n]);
}

/// Видаляє останній кодпойнт (не байт) із буфера пошуку.
fn popChar(query: *std.ArrayList(u8)) void {
    var len = query.items.len;
    while (len > 0 and (query.items[len - 1] & 0xC0) == 0x80) len -= 1;
    if (len > 0) len -= 1;
    query.shrinkRetainingCapacity(len);
}

fn copySession(alloc: Allocator, session: *const auth.Session) Allocator.Error!auth.Session {
    var cookies: std.ArrayList(types.Cookie) = .empty;
    errdefer {
        for (cookies.items) |c| {
            alloc.free(c.name);
            alloc.free(c.value);
        }
        cookies.deinit(alloc);
    }
    for (session.cookies) |c| {
        try cookies.append(alloc, .{
            .name = try alloc.dupe(u8, c.name),
            .value = try alloc.dupe(u8, c.value),
        });
    }
    return .{
        .name = try alloc.dupe(u8, session.name),
        .profile = if (session.profile) |p| try alloc.dupe(u8, p) else null,
        .user_agent = try alloc.dupe(u8, session.user_agent),
        .cookies = try cookies.toOwnedSlice(alloc),
        .shared = session.shared,
    };
}

/// Читає вивід mpv: прогрес і причина завершення (`Exiting... (End of file)`).
fn watchPlayer(id: u64, stdout: Io.File, queue: *Queue, io: Io, gpa: Allocator) void {
    defer stdout.close(io);
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(gpa);
    var reason: ExitReason = .none;
    var last_line: [256]u8 = undefined;
    var last_line_len: usize = 0;
    var shown: [128]u8 = undefined;
    var shown_len: usize = 0;
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = stdout.readStreaming(io, &.{&chunk}) catch break;
        if (n == 0) break;
        acc.appendSlice(gpa, chunk[0..n]) catch break;
        consumePlayerLines(&acc, id, queue, &reason, &last_line, &last_line_len, &shown, &shown_len, false);
    }
    consumePlayerLines(&acc, id, queue, &reason, &last_line, &last_line_len, &shown, &shown_len, true);
    queue.push(.{ .exited = .{
        .id = id,
        .reason = reason,
        .last_line = last_line,
        .last_line_len = last_line_len,
    } });
}

fn consumePlayerLines(
    acc: *std.ArrayList(u8),
    id: u64,
    queue: *Queue,
    reason: *ExitReason,
    last_line: *[256]u8,
    last_line_len: *usize,
    shown: *[128]u8,
    shown_len: *usize,
    flush_tail: bool,
) void {
    // Обробляємо завершені рядки (mpv оновлює прогрес через `\r`); хвіст без роздільника лишається на потім.
    var start: usize = 0;
    while (std.mem.indexOfAnyPos(u8, acc.items, start, "\r\n")) |sep| {
        handleLine(
            acc.items[start..sep],
            id,
            queue,
            reason,
            last_line,
            last_line_len,
            shown,
            shown_len,
        );
        start = sep + 1;
    }
    if (flush_tail and start < acc.items.len) {
        handleLine(
            acc.items[start..],
            id,
            queue,
            reason,
            last_line,
            last_line_len,
            shown,
            shown_len,
        );
        start = acc.items.len;
    }
    if (start > 0) {
        std.mem.copyForwards(u8, acc.items[0 .. acc.items.len - start], acc.items[start..]);
        acc.shrinkRetainingCapacity(acc.items.len - start);
    }
}

fn handleLine(
    raw: []const u8,
    id: u64,
    queue: *Queue,
    reason: *ExitReason,
    last_line: *[256]u8,
    last_line_len: *usize,
    shown: *[128]u8,
    shown_len: *usize,
) void {
    var it = std.mem.splitScalar(u8, raw, '\r');
    while (it.next()) |segment| {
        const line = util.trim(segment);
        if (line.len == 0) continue;
        if (player.exitReason(line)) |exit| {
            reason.* = if (util.eql(exit, "End of file"))
                .end_of_file
            else if (util.eql(exit, "Quit"))
                .quit
            else
                .other;
        } else if (player.progress(line)) |progress_value| {
            if (!util.eql(progress_value.text(), shown[0..shown_len.*])) {
                const copy_len = @min(progress_value.text().len, shown.len);
                @memcpy(shown[0..copy_len], progress_value.text()[0..copy_len]);
                shown_len.* = copy_len;
                queue.push(.{ .progress = .{ .id = id, .progress = progress_value } });
            }
        } else {
            const copy_len = @min(line.len, last_line.len);
            @memcpy(last_line[0..copy_len], line[0..copy_len]);
            last_line_len.* = copy_len;
        }
    }
}

// ── розбір аргументів командного рядка ─────────────────────────────────────

pub const Args = struct {
    player: ?[]const u8 = null,
    browser: ?[]const u8 = null,
    help: bool = false,
    version: bool = false,
};

pub const ArgsError = error{ Unknown, MissingPlayer, MissingBrowser, OutOfMemory };

/// Розбір аргументів без імені програми: `--player`, `--browser`, `--player=`,
/// `--browser=`, `-h/--help`, `-V/--version`.
pub fn parseArgs(args: []const []const u8) ArgsError!Args {
    var result: Args = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (util.eql(arg, "-h") or util.eql(arg, "--help")) {
            result.help = true;
        } else if (util.eql(arg, "-V") or util.eql(arg, "--version")) {
            result.version = true;
        } else if (util.eql(arg, "--player")) {
            i += 1;
            if (i >= args.len) return error.MissingPlayer;
            result.player = args[i];
        } else if (util.startsWith(arg, "--player=")) {
            result.player = arg["--player=".len..];
        } else if (util.eql(arg, "--browser")) {
            i += 1;
            if (i >= args.len) return error.MissingBrowser;
            result.browser = args[i];
        } else if (util.startsWith(arg, "--browser=")) {
            result.browser = arg["--browser=".len..];
        } else {
            return error.Unknown;
        }
    }
    return result;
}

// ── тести ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "аргументи: плеєр, браузер, довідка, версія" {
    const args = try parseArgs(&.{ "--player", "mpv", "--browser", "firefox" });
    try testing.expectEqualStrings("mpv", args.player.?);
    try testing.expectEqualStrings("firefox", args.browser.?);
    try testing.expect(!args.help and !args.version);

    const eq = try parseArgs(&.{"--player=/usr/bin/mpv"});
    try testing.expectEqualStrings("/usr/bin/mpv", eq.player.?);
    const eq_browser = try parseArgs(&.{"--browser=chromium"});
    try testing.expectEqualStrings("chromium", eq_browser.browser.?);

    const help = try parseArgs(&.{ "-h", "--help" });
    try testing.expect(help.help and !help.version);
    const version = try parseArgs(&.{"-V"});
    try testing.expect(version.version and !version.help);
    try testing.expect(parseArgs(&.{"--nope"}) == error.Unknown);
    try testing.expect(parseArgs(&.{"--player"}) == error.MissingPlayer);
    try testing.expect(parseArgs(&.{"--browser"}) == error.MissingBrowser);
    const empty = try parseArgs(&.{});
    try testing.expect(empty.player == null and empty.browser == null);
}

test "черга повідомлень: push, pop і тайм-аут" {
    const io = testing.io;
    const gpa = testing.allocator;
    var queue: Queue = .{ .gpa = gpa, .io = io };
    defer queue.deinit();
    try testing.expect(queue.tryPop() == null);
    try testing.expect(queue.popTimed(.fromMilliseconds(1)) == null);
    queue.push(.{ .progress = .{ .id = 7, .progress = .{} } });
    queue.push(.{ .progress = .{ .id = 9, .progress = .{} } });
    try testing.expectEqual(@as(u64, 7), queue.tryPop().?.progress.id);
    try testing.expectEqual(@as(u64, 9), queue.tryPop().?.progress.id);
    // Черга з чергового потоку: очікування завершується сигналом.
    const Pusher = struct {
        fn run(q: *Queue) void {
            std.Io.sleep(q.io, .fromMilliseconds(10), .awake) catch unreachable;
            q.push(.{ .progress = .{ .id = 42, .progress = .{} } });
        }
    };
    const thread = try std.Thread.spawn(.{}, Pusher.run, .{&queue});
    defer thread.join();
    const msg = queue.popTimed(.fromSeconds(2)).?;
    try testing.expectEqual(@as(u64, 42), msg.progress.id);
}

test "черга: першим увійшло — першим вийшло (FIFO)" {
    const io = testing.io;
    const gpa = testing.allocator;
    var queue: Queue = .{ .gpa = gpa, .io = io };
    defer queue.deinit();
    for (0..5) |i| queue.push(.{ .progress = .{ .id = i, .progress = .{} } });
    for (0..5) |i| {
        const msg = queue.tryPop().?;
        try testing.expectEqual(@as(u64, i), msg.progress.id);
    }
}

test "ціль відтворення: назва, наступна серія, спільна арена" {
    const gpa = testing.allocator;
    const episodes = [_]types.Episode{
        .{ .title = "1 серія", .url = "https://ashdi.vip/1" },
        .{ .title = "2 серія", .url = "https://ashdi.vip/2" },
    };
    const path = [_][]const u8{ "ОЗВУЧЕННЯ", "Студія", "ПЛЕЄР ASHDI" };
    var target = try PlayTarget.create(gpa, "Аніме", "https://anitube.in.ua/a.html", 0, &path, &episodes, 0);
    const title = try target.title(gpa);
    defer gpa.free(title);
    try testing.expectEqualStrings("Аніме — 1 серія", title);
    try testing.expectEqualStrings("1 серія", target.episode().title);
    const next_target = target.next().?;
    try testing.expectEqualStrings("2 серія", next_target.episode().title);
    try testing.expect(next_target.arena == target.arena);
    try testing.expect(next_target.next() == null);
    try testing.expectEqualStrings("https://anitube.in.ua/a.html", target.anime_url);
    // Арена одна на всі цілі — нищиться один раз.
    target.deinit();
}

test "навігація списком: межі й сторінки" {
    var state = ListState{};
    try testing.expect(navigate(&state, 0, .down)); // клавіша навігаційна, хоча список порожній
    try testing.expect(navigate(&state, 5, .down));
    // Як і в Rust: без вибору «вниз» веде з нульової позиції на наступну.
    try testing.expectEqual(@as(?usize, 1), state.selected);
    _ = navigate(&state, 5, .down);
    try testing.expectEqual(@as(?usize, 2), state.selected);
    _ = navigate(&state, 5, .page_down);
    try testing.expectEqual(@as(?usize, 4), state.selected);
    _ = navigate(&state, 5, .down); // далі не йде
    try testing.expectEqual(@as(?usize, 4), state.selected);
    _ = navigate(&state, 5, .home);
    try testing.expectEqual(@as(?usize, 0), state.selected);
    _ = navigate(&state, 5, .{ .char = 'j' });
    try testing.expectEqual(@as(?usize, 1), state.selected);
    _ = navigate(&state, 5, .up);
    try testing.expectEqual(@as(?usize, 0), state.selected);
    _ = navigate(&state, 5, .up); // вище не йде
    try testing.expectEqual(@as(?usize, 0), state.selected);
    _ = navigate(&state, 5, .end);
    try testing.expectEqual(@as(?usize, 4), state.selected);
    try testing.expect(!navigate(&state, 5, .left));
}

test "пошуковий буфер: вставка й видалення символів UTF-8" {
    const gpa = testing.allocator;
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(gpa);
    try pushChar(&query, gpa, 'ф');
    try pushChar(&query, gpa, 'і');
    try testing.expectEqualStrings("фі", query.items);
    popChar(&query);
    try testing.expectEqualStrings("ф", query.items);
    popChar(&query);
    try testing.expectEqual(@as(usize, 0), query.items.len);
    popChar(&query); // порожнє — без змін
    try testing.expectEqual(@as(usize, 0), query.items.len);
}

test "типовий варіант: українська озвучка з прямим потоком" {
    const playable: types.Group = .{
        .path = &.{ "ОЗВУЧЕННЯ", "Glass Moon", "ПЛЕЄР ASHDI" },
        .episodes = &.{.{ .title = "1", .url = "https://ashdi.vip/1" }},
    };
    const subtitles: types.Group = .{
        .path = &.{"СУБТИТРИ"},
        .episodes = &.{.{ .title = "1", .url = "https://ashdi.vip/2" }},
    };
    const dead: types.Group = .{
        .path = &.{"ПЛЕЄР ЗНИК"},
        .episodes = &.{.{ .title = "1", .url = "https://gone.example/1" }},
    };
    try testing.expectEqual(@as(?usize, 1), defaultGroup(&.{ subtitles, playable }));
    try testing.expectEqual(@as(?usize, 1), defaultGroup(&.{ dead, playable }));
    try testing.expectEqual(@as(?usize, 0), defaultGroup(&.{dead}));
    try testing.expectEqual(@as(?usize, null), defaultGroup(&.{}));
}

test "читач плеєра: прогрес, причина виходу, останній рядок" {
    const io = testing.io;
    const gpa = testing.allocator;
    var queue: Queue = .{ .gpa = gpa, .io = io };
    defer queue.deinit();
    var reason: ExitReason = .none;
    var last_line: [256]u8 = undefined;
    var last_line_len: usize = 0;
    var shown: [128]u8 = undefined;
    var shown_len: usize = 0;
    handleLine(
        "AV: 00:00:01 / 00:00:10 (10%)\rExiting... (End of file)\rщось інше",
        3,
        &queue,
        &reason,
        &last_line,
        &last_line_len,
        &shown,
        &shown_len,
    );
    try testing.expectEqual(ExitReason.end_of_file, reason);
    try testing.expectEqualStrings("щось інше", last_line[0..last_line_len]);
    const msg = queue.tryPop().?;
    try testing.expectEqual(@as(u64, 3), msg.progress.id);
    try testing.expectEqualStrings("00:00:01 / 00:00:10 (10%)", msg.progress.progress.text());
    try testing.expect(queue.tryPop() == null);
}

test "читач плеєра: \\r без \\n і хвіст на EOF" {
    const io = testing.io;
    const gpa = testing.allocator;
    var queue: Queue = .{ .gpa = gpa, .io = io };
    defer queue.deinit();
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(gpa);
    var reason: ExitReason = .none;
    var last_line: [256]u8 = undefined;
    var last_line_len: usize = 0;
    var shown: [128]u8 = undefined;
    var shown_len: usize = 0;

    try acc.appendSlice(gpa, "AV: 00:00:05 / 00:24:00 (0%)\rAV: 00:00:06");
    consumePlayerLines(&acc, 11, &queue, &reason, &last_line, &last_line_len, &shown, &shown_len, false);
    const first = queue.tryPop().?;
    try testing.expectEqualStrings("00:00:05 / 00:24:00 (0%)", first.progress.progress.text());
    try testing.expect(queue.tryPop() == null);
    try testing.expectEqualStrings("AV: 00:00:06", acc.items);

    consumePlayerLines(&acc, 11, &queue, &reason, &last_line, &last_line_len, &shown, &shown_len, true);
    const tail = queue.tryPop().?;
    try testing.expectEqualStrings("00:00:06", tail.progress.progress.text());
    try testing.expectEqual(@as(usize, 0), acc.items.len);
}

test "скасований вхід ігнорується без помилки та витоків" {
    const io = testing.io;
    const gpa = testing.allocator;
    const s = try site.Site.create(gpa, io, null);
    const p = try player.Player.init(gpa, io, "/bin/true");
    const app = try App.create(gpa, io, s, p, null, .{ .gpa = gpa, .io = io });
    const queue = app.queue;
    defer {
        queue.deinit();
        gpa.destroy(queue);
    }
    defer app.deinit();

    const cancel = try gpa.create(std.atomic.Value(bool));
    cancel.* = .init(true);
    app.login = .{ .req = 7, .cancel = cancel, .cancelled = true };
    app.info("Вхід скасовано");

    const arena = try gpa.create(Arena);
    arena.* = .init(gpa);
    app.onLogin(7, arena, null, "помилка", cancel);

    try testing.expect(app.login == null);
    try testing.expect(app.session() == null);
    try testing.expect(!app.status.?.is_error);
    try testing.expectEqualStrings("Вхід скасовано", app.status.?.text);
}

test "onStream не губить StreamOutcome при помилці запуску" {
    const io = testing.io;
    const gpa = testing.allocator;
    const s = try site.Site.create(gpa, io, null);
    const p = try player.Player.init(gpa, io, "/nonexistent-player-xyz-123");
    const app = try App.create(gpa, io, s, p, null, .{ .gpa = gpa, .io = io });
    const queue = app.queue;
    defer {
        queue.deinit();
        gpa.destroy(queue);
    }
    defer app.deinit();

    const episodes = [_]types.Episode{.{ .title = "1 серія", .url = "https://ashdi.vip/1" }};
    const path = [_][]const u8{"ПЛЕЄР ASHDI"};
    const target = try PlayTarget.create(gpa, "Аніме", "https://anitube.in.ua/a.html", 0, &path, &episodes, 0);
    app.resolving = .{ .req = 5, .target = target, .title = "Аніме — 1 серія" };

    const outcome_arena = try gpa.create(Arena);
    outcome_arena.* = .init(gpa);
    const outcome = try gpa.create(StreamOutcome);
    outcome.* = .{
        .req = 5,
        .arena = outcome_arena,
        .target = target,
        .stream = .{ .url = try outcome_arena.allocator().dupe(u8, "https://cdn.example/1.m3u8") },
    };
    app.onStream(outcome);

    try testing.expect(app.resolving == null);
    try testing.expect(app.playback == null);
    try testing.expect(app.status.?.is_error);
}
