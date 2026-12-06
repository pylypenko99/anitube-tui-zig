//! Мінімальна TUI-бібліотека: сирій режим, альтернативний екран, буфер клітинок
//! із diff-рендером і розбір клавіш. Заміна ratatui + crossterm.
//!
//! - `Screen` — подвійний буфер клітинок (front — новий кадр, prev — показаний);
//!   `render` порівнює їх і виводить лише відмінності.
//! - `Terminal` — вмикає сирій режим (termios на Unix / SetConsoleMode на
//!   Windows), альтернативний екран, ховає курсор, віддає розмір і клавіші.
//!
//! Windows-гілки (termios немає, консольні API extern): логіка повна, але не
//! перевірена живим терміналом — у цьому оточенні немає Windows-терміналу.
//! Перевірено лише компіляцією (`zig test -target x86_64-windows --test-no-exec`).

const std = @import("std");
const builtin = @import("builtin");
const width = @import("width.zig");

const Allocator = std.mem.Allocator;
const posix = std.posix;
const win = std.os.windows;

/// Базові 16 кольорів + значення «за замовчуванням» термінала.
pub const Color = enum(u8) {
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    gray,
    bright_black,
    bright_red,
    bright_green,
    bright_yellow,
    bright_blue,
    bright_magenta,
    bright_cyan,
    bright_white,
    default,
};

/// Стиль клітинки: колір тексту/фону та атрибути.
pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    reversed: bool = false,

    pub fn eql(a: Style, b: Style) bool {
        return a.fg == b.fg and a.bg == b.bg and a.bold == b.bold and
            a.dim == b.dim and a.reversed == b.reversed;
    }
};

/// Прямокутник на екрані; `right`/`bottom` — виключні межі.
pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn isEmpty(r: Rect) bool {
        return r.w == 0 or r.h == 0;
    }

    pub fn contains(r: Rect, x: u16, y: u16) bool {
        // Ширші типи — щоб x+w не переповнилося на u16.
        return x >= r.x and @as(u32, x) < @as(u32, r.x) + r.w and
            y >= r.y and @as(u32, y) < @as(u32, r.y) + r.h;
    }

    /// Виключна права межа: x + w (насичувано, щоб не переповнитися на u16).
    pub fn right(r: Rect) u16 {
        return r.x +| r.w;
    }

    /// Виключна нижня межа: y + h.
    pub fn bottom(r: Rect) u16 {
        return r.y +| r.h;
    }
};

/// Розібрана клавіша. `other` — усе, чого не знаємо; `char` — друкований
/// символ (включно з багатобайтним UTF-8).
pub const Key = union(enum) {
    up,
    down,
    left,
    right,
    home,
    end,
    page_up,
    page_down,
    insert,
    delete,
    enter,
    backspace,
    tab,
    backtab,
    esc,
    f1,
    f2,
    f3,
    f4,
    ctrl_c,
    ctrl_u,
    other,
    char: u21,
};

const csi_keys = [_]u8{ 0x30, 0x3f };

/// Розбирає першу послідовність із `bytes`. `null` — неповна (чекати ще
/// байтів). Повертає клавішу і кількість спожитих байтів.
pub fn decodeKey(bytes: []const u8) ?struct { key: Key, len: usize } {
    if (bytes.len == 0) return null;
    const b = bytes[0];
    if (b == 0x1b) {
        if (bytes.len == 1) return .{ .key = .esc, .len = 1 };
        switch (bytes[1]) {
            'O' => {
                if (bytes.len < 3) return null; // неповна SS3-послідовність
                const k: ?Key = switch (bytes[2]) {
                    'P' => .f1,
                    'Q' => .f2,
                    'R' => .f3,
                    'S' => .f4,
                    else => null,
                };
                if (k) |kk| return .{ .key = kk, .len = 3 };
                return .{ .key = .other, .len = 1 };
            },
            '[' => {
                if (bytes.len < 3) return null; // неповна CSI-послідовність
                // Параметри — друковані розділові/цифрові байти 0x30..0x3f.
                var i: usize = 2;
                while (i < bytes.len and bytes[i] >= csi_keys[0] and bytes[i] <= csi_keys[1]) : (i += 1) {}
                if (i >= bytes.len) return null; // фінального байта ще немає
                const params = bytes[2..i];
                const k: ?Key = switch (bytes[i]) {
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    'H' => .home,
                    'F' => .end,
                    'Z' => .backtab,
                    '~' => blk: {
                        // Модифікатор після ';': беремо перший сегмент.
                        const seg = if (std.mem.indexOfScalar(u8, params, ';')) |semi|
                            params[0..semi]
                        else
                            params;
                        const n = std.fmt.parseInt(u16, seg, 10) catch break :blk null;
                        break :blk switch (n) {
                            1 => .home,
                            2 => .insert,
                            3 => .delete,
                            4 => .end,
                            5 => .page_up,
                            6 => .page_down,
                            15 => .other, // F5 немає в Key (контракт) — тож `15~` лишається нерозпізнаним
                            else => null,
                        };
                    },
                    else => null,
                };
                if (k) |kk| return .{ .key = kk, .len = i + 1 };
                return .{ .key = .other, .len = 1 };
            },
            else => return .{ .key = .esc, .len = 1 }, // одиночний ESC попереду
        }
    }
    // Керувальні байти.
    if (b < 0x20) {
        return switch (b) {
            0x03 => .{ .key = .ctrl_c, .len = 1 },
            0x15 => .{ .key = .ctrl_u, .len = 1 },
            0x0d, 0x0a => .{ .key = .enter, .len = 1 },
            0x08 => .{ .key = .backspace, .len = 1 },
            0x09 => .{ .key = .tab, .len = 1 },
            else => .{ .key = .other, .len = 1 },
        };
    }
    if (b == 0x7f or b == 0x08) return .{ .key = .backspace, .len = 1 };
    // UTF-8, зокрема 3–4 байти.
    const n = std.unicode.utf8ByteSequenceLength(b) catch
        return .{ .key = .other, .len = 1 };
    if (n > bytes.len) return null; // продовження ще не дочиталось
    const cp = std.unicode.utf8Decode(bytes[0..n]) catch
        return .{ .key = .other, .len = 1 };
    return .{ .key = .{ .char = cp }, .len = n };
}

/// Максимальна кількість байтів UTF-8 в одній клітинці: основний кодпойнт
/// (до 4 байтів) плюс прикріплені нульової ширини.
const max_cell_bytes = 16;

/// Клітинка буфера: байти UTF-8, стиль, прапор продовження широкої літери.
const Cell = struct {
    bytes: [max_cell_bytes]u8 = @splat(' '),
    len: u8 = 1,
    cont: bool = false,
    style: Style = .{},

    /// Порожня клітинка — пробіл із даним стилем.
    fn blank(style: Style) Cell {
        return .{ .bytes = @splat(' '), .len = 1, .cont = false, .style = style };
    }

    fn eql(a: Cell, b: Cell) bool {
        return a.len == b.len and a.cont == b.cont and a.style.eql(b.style) and
            std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
    }
};

/// Подвійний буфер клітинок: `front` — кадр, який малює застосунок,
/// `prev` — те, що термінал уже показує. `render` виводить різницю.
pub const Screen = struct {
    gpa: Allocator,
    cols: u16,
    rows: u16,
    /// Обидва буфери в одному виділенні: [0..n) — front, [n..2n) — prev.
    cells: []Cell,
    /// prev ще ніколи не малювався — перший `render` повний.
    painted: bool = false,
    /// Поточний SGR-стан термінала: `null` — невідомий (малюємо стилі).
    sgr_state: ?Style = null,

    pub fn init(gpa: Allocator, cols: u16, rows: u16) Allocator.Error!Screen {
        const n = @as(usize, cols) * @as(usize, rows);
        const cells = try gpa.alloc(Cell, 2 * n);
        var s = Screen{ .gpa = gpa, .cols = cols, .rows = rows, .cells = cells };
        s.blankAll();
        return s;
    }

    pub fn deinit(self: *Screen) void {
        self.gpa.free(self.cells);
        self.cells = &.{};
        self.cols = 0;
        self.rows = 0;
    }

    /// Змінює розмір; обидва буфери очищаються, наступний кадр — повний.
    pub fn resize(self: *Screen, gpa: Allocator, cols: u16, rows: u16) Allocator.Error!void {
        const n = @as(usize, cols) * @as(usize, rows);
        const cells = try gpa.realloc(self.cells, 2 * n);
        self.cells = cells;
        self.cols = cols;
        self.rows = rows;
        self.painted = false;
        self.sgr_state = null;
        self.blankAll();
    }

    fn blankAll(self: *Screen) void {
        for (self.cells) |*c| c.* = Cell.blank(.{});
    }

    fn cellCount(self: *const Screen) usize {
        return @as(usize, self.cols) * @as(usize, self.rows);
    }

    /// Клітинка front-буфера.
    fn cellAt(self: *Screen, row: u16, col: u16) *Cell {
        return &self.cells[@as(usize, row) * self.cols + col];
    }

    fn frontSlice(self: *Screen) []Cell {
        return self.cells[0..self.cellCount()];
    }

    fn prevSlice(self: *Screen) []Cell {
        const n = self.cellCount();
        return self.cells[n .. 2 * n];
    }

    /// Заповнює весь екран пробілами зі стилем.
    pub fn clear(self: *Screen, style: Style) void {
        self.fill(.{ .x = 0, .y = 0, .w = self.cols, .h = self.rows }, style);
    }

    /// Заповнює прямокутник пробілами зі стилем, кліпаючи в межах екрана.
    pub fn fill(self: *Screen, rect: Rect, style: Style) void {
        if (rect.isEmpty()) return;
        const x0: u32 = rect.x;
        const y0: u32 = rect.y;
        const x1 = @min(@as(u32, rect.x) + rect.w, self.cols);
        const y1 = @min(@as(u32, rect.y) + rect.h, self.rows);
        if (x0 >= x1 or y0 >= y1) return;
        var y: u32 = y0;
        while (y < y1) : (y += 1) {
            const ry: u16 = @intCast(y);
            // Не лишаємо сирітських половин широких літер на межах прямокутника.
            if (x0 > 0 and self.cellAt(ry, @intCast(x0)).cont) {
                const left = self.cellAt(ry, @intCast(x0 - 1));
                left.* = Cell.blank(left.style);
            }
            if (x1 < self.cols and self.cellAt(ry, @intCast(x1)).cont) {
                const right = self.cellAt(ry, @intCast(x1));
                right.* = Cell.blank(right.style);
            }
            var x: u32 = x0;
            while (x < x1) : (x += 1) {
                self.cellAt(ry, @intCast(x)).* = Cell.blank(style);
            }
        }
    }

    /// Рядок від (x, y), обрізаний межами екрана. Кодпойнти нульової ширини
    /// додаються до попередньої клітинки. Повертає ширину в клітинках.
    pub fn text(self: *Screen, x: u16, y: u16, s: []const u8, style: Style) usize {
        return self.writeText(x, y, s, null, style);
    }

    /// Те саме, але не далі `max_width` клітинок; широкий символ не
    /// розрізається — обрізання по повній клітинці.
    pub fn textTruncated(self: *Screen, x: u16, y: u16, s: []const u8, max_width: usize, style: Style) usize {
        return self.writeText(x, y, s, max_width, style);
    }

    fn writeText(self: *Screen, x: u16, y: u16, s: []const u8, max_width: ?usize, style: Style) usize {
        if (y >= self.rows or x >= self.cols) return 0;
        var limit: u32 = self.cols;
        if (max_width) |mw| {
            if (mw == 0) return 0;
            if (mw < self.cols) {
                limit = @min(@as(u32, x) + @as(u32, @intCast(mw)), self.cols);
            }
        }
        var col: u32 = x;
        var last: ?usize = null; // індекс останньої намальованої клітинки
        var i: usize = 0;
        while (i < s.len) {
            var n: usize = 1;
            var cp: u21 = 0xFFFD;
            const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
            if (seq != 0 and i + seq <= s.len) {
                if (std.unicode.utf8Decode(s[i .. i + seq])) |good| {
                    cp = good;
                    n = seq;
                } else |_| {
                    cp = 0xFFFD;
                    n = 1;
                }
            }
            const cw = width.charWidth(cp);
            if (cw == 0) {
                // Нульової ширини: приціплюємо до попередньої клітинки. Керівні символи
                // (ESC, BEL, CSI…) з тексту сайту відкидаємо: інакше сторінка керувала б терміналом.
                if (!isControl(cp)) {
                    if (last) |li| self.appendZeroWidth(li, cp);
                }
                i += n;
                continue;
            }
            if (col + cw > limit) break;
            const idx = @as(usize, y) * self.cols + col;
            const cell = &self.cells[idx];
            // Пишемо на праву половину широкої літери: ліва лишилась би сиротою.
            if (cell.cont and col > 0) {
                self.cells[idx - 1] = Cell.blank(style);
            }
            cell.len = @intCast(std.unicode.utf8Encode(cp, &cell.bytes) catch unreachable);
            cell.cont = false;
            cell.style = style;
            // Якщо тут раніше була широка літера — знімаємо її продовження,
            // інакше стара права половина лишилась би на екрані.
            if (cw == 2) {
                if (col + 2 < self.cols and self.cells[idx + 2].cont) {
                    self.cells[idx + 2] = Cell.blank(style);
                }
                self.cells[idx + 1] = .{ .len = 0, .cont = true, .style = style };
            } else if (col + 1 < self.cols and self.cells[idx + 1].cont) {
                self.cells[idx + 1] = Cell.blank(style);
            }
            last = idx;
            col += cw;
            i += n;
        }
        return col - x;
    }

    /// Додає кодпойнт нульової ширини до клітинки `idx`, якщо влазить.
    fn appendZeroWidth(self: *Screen, idx: usize, cp: u21) void {
        if (cp == 0) return;
        const cell = &self.cells[idx];
        var tmp: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &tmp) catch return;
        if (cell.len + n > max_cell_bytes) return;
        @memcpy(cell.bytes[cell.len..][0..n], tmp[0..n]);
        cell.len += @intCast(n);
    }

    /// Різниця front/prev → escape-послідовності в `w`; після — prev = front.
    /// Перший кадр (prev ніколи не малювався) — повний. Клітинки-продовження
    /// широкої літери не виводяться. Наприкінці кадру SGR скидається.
    pub fn render(self: *Screen, w: *std.Io.Writer) error{WriteFailed}!void {
        var changed = false;
        // Позиція курсора термінала; maxInt — «невідома» (на початку кадру).
        var pos_row: u32 = std.math.maxInt(u16);
        var pos_col: u32 = 0;
        var idx: usize = 0;
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            var col: u16 = 0;
            while (col < self.cols) : (col += 1) {
                const cell = self.cells[idx];
                idx += 1;
                if (cell.cont) continue; // не малюємо половину широкої літери
                if (self.painted and cell.eql(self.prevSlice()[self.frontIndexOf(row, col)])) continue;
                changed = true;
                if (pos_row != row or pos_col != col) {
                    try w.print("\x1b[{d};{d}H", .{ @as(u32, row) + 1, @as(u32, col) + 1 });
                    pos_row = row;
                    pos_col = col;
                }
                if (self.sgr_state == null or !self.sgr_state.?.eql(cell.style)) {
                    try writeSgr(w, cell.style);
                    self.sgr_state = cell.style;
                }
                try w.writeAll(cell.bytes[0..cell.len]);
                // Курсор після широкої літери зсунувся на дві клітинки.
                pos_col = col + if (col + 1 < self.cols and
                    self.cells[self.frontIndexOf(row, col) + 1].cont) @as(u16, 2) else 1;
            }
        }
        if (changed) {
            try w.writeAll("\x1b[0m");
            self.sgr_state = .{};
        }
        @memcpy(self.prevSlice(), self.frontSlice());
        self.painted = true;
    }

    fn frontIndexOf(self: *const Screen, row: u16, col: u16) usize {
        return @as(usize, row) * self.cols + col;
    }
};

/// Пише повний SGR-стан стилем (зі скиданням `\x1b[0` попереду, щоб вимкнути
/// старі атрибути).
fn writeSgr(w: *std.Io.Writer, s: Style) error{WriteFailed}!void {
    // Повністю дефолтний стиль — просто скидання.
    if (s.eql(.{})) {
        try w.writeAll("\x1b[0m");
        return;
    }
    try w.writeAll("\x1b[0");
    if (s.bold) try w.writeAll(";1");
    if (s.dim) try w.writeAll(";2");
    if (s.reversed) try w.writeAll(";7");
    switch (s.fg) {
        .default => try w.writeAll(";39"),
        else => {
            const v = @intFromEnum(s.fg);
            if (v < 8) try w.print(";3{d}", .{v}) else try w.print(";9{d}", .{v - 8});
        },
    }
    switch (s.bg) {
        .default => try w.writeAll(";49"),
        else => {
            const v = @intFromEnum(s.bg);
            if (v < 8) try w.print(";4{d}", .{v}) else try w.print(";10{d}", .{v - 8});
        },
    }
    try w.writeAll("m");
}

/// C0, DEL і C1: у тексті сайту такі символи — спроба керувати терміналом.
fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

// --- Windows: консольні режими й константи очікування ---
const STD_INPUT_HANDLE: win.DWORD = 0xFFFF_FFF6;
const STD_OUTPUT_HANDLE: win.DWORD = 0xFFFF_FFF5;
const ENABLE_PROCESSED_INPUT: win.DWORD = 0x0001;
const ENABLE_LINE_INPUT: win.DWORD = 0x0002;
const ENABLE_ECHO_INPUT: win.DWORD = 0x0004;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: win.DWORD = 0x0004;
const ENABLE_INSERT_MODE: win.DWORD = 0x0020;
const ENABLE_VIRTUAL_TERMINAL_INPUT: win.DWORD = 0x0200;
const WAIT_OBJECT_0: win.DWORD = 0;
const WAIT_TIMEOUT: win.DWORD = 0x0000_0102;
const WAIT_INFINITE: win.DWORD = 0xFFFF_FFFF;

/// Прямокутник видимої області консолі (Windows SMALL_RECT).
const SmallRect = extern struct {
    left: i16,
    top: i16,
    right: i16,
    bottom: i16,
};

const ConsoleScreenBufferInfo = extern struct {
    dwSize: win.COORD,
    dwCursorPosition: win.COORD,
    wAttributes: win.WORD,
    srWindow: SmallRect,
    dwMaximumWindowSize: win.COORD,
};

const KEY_EVENT: u16 = 0x0001;

/// KEY_EVENT_RECORD: символ клавіші приходить в UTF-16 незалежно від кодової сторінки.
const KeyEventRecord = extern struct {
    key_down: i32,
    repeat_count: u16,
    virtual_key_code: u16,
    virtual_scan_code: u16,
    unicode_char: u16,
    control_key_state: u32,
};

/// INPUT_RECORD: решта подій (миша, фокус, розмір, меню) не більші за 16 байтів.
const InputRecord = extern struct {
    event_type: u16,
    event: extern union {
        key: KeyEventRecord,
        other: [16]u8,
    },
};

/// Extern-оголошення kernel32, яких немає в std.os.windows. Аналізуються
/// лише на цілі Windows; додані в стилі std.
const kernel32 = struct {
    extern "kernel32" fn GetStdHandle(nStdHandle: win.DWORD) callconv(.winapi) win.HANDLE;
    extern "kernel32" fn GetConsoleMode(h: win.HANDLE, mode: *win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn SetConsoleMode(h: win.HANDLE, mode: win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(h: win.HANDLE, info: *ConsoleScreenBufferInfo) callconv(.winapi) win.BOOL;
    extern "kernel32" fn WaitForSingleObject(h: win.HANDLE, ms: win.DWORD) callconv(.winapi) win.DWORD;
    extern "kernel32" fn ReadConsoleInputW(h: win.HANDLE, records: [*]InputRecord, len: win.DWORD, read: *win.DWORD) callconv(.winapi) win.BOOL;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) win.UINT;
    extern "kernel32" fn SetConsoleOutputCP(code_page: win.UINT) callconv(.winapi) win.BOOL;
    extern "kernel32" fn WriteFile(h: win.HANDLE, buf: [*]const u8, to_write: win.DWORD, written: *win.DWORD, overlapped: ?*anyopaque) callconv(.winapi) win.BOOL;
};

const UnixState = struct {
    orig: posix.termios = undefined,
};

const WindowsState = struct {
    h_in: win.HANDLE = undefined,
    h_out: win.HANDLE = undefined,
    old_in: win.DWORD = 0,
    old_out: win.DWORD = 0,
    /// Перша половина сурогатної пари чекає на другу.
    high_surrogate: u16 = 0,
};

const OsState = switch (builtin.os.tag) {
    .windows => WindowsState,
    else => UnixState,
};

/// Термінал у сирій режимі з альтернативним екраном і прихованим курсором.
pub const Terminal = struct {
    io: std.Io,
    cols: u16 = 80,
    rows: u16 = 24,
    /// Залишок непочатої послідовності між викликами pollKey.
    buf: [64]u8 = undefined,
    buf_len: usize = 0,
    state: OsState,

    pub const InitError = error{ TermFailed, WriteFailed };
    pub const WriteError = error{WriteFailed};
    pub const PollError = error{TermFailed};

    /// Вмикає сирій режим, альтернативний екран і ховає курсор.
    pub fn init(io: std.Io) InitError!Terminal {
        var t = Terminal{ .io = io, .state = .{} };
        if (builtin.os.tag == .windows) {
            t.state.h_in = kernel32.GetStdHandle(STD_INPUT_HANDLE);
            if (t.state.h_in == win.INVALID_HANDLE_VALUE) return error.TermFailed;
            t.state.h_out = kernel32.GetStdHandle(STD_OUTPUT_HANDLE);
            if (t.state.h_out == win.INVALID_HANDLE_VALUE) return error.TermFailed;
            // Сирій ввід: без обробки рядків/сигналів/відлуння/вставки,
            // зате з VT-розбором послідовностей.
            var old_in: win.DWORD = 0;
            if (!kernel32.GetConsoleMode(t.state.h_in, &old_in).toBool()) return error.TermFailed;
            t.state.old_in = old_in;
            const new_in = (old_in & ~(ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT |
                ENABLE_ECHO_INPUT | ENABLE_INSERT_MODE)) | ENABLE_VIRTUAL_TERMINAL_INPUT;
            if (!kernel32.SetConsoleMode(t.state.h_in, new_in).toBool()) return error.TermFailed;
            var old_out: win.DWORD = 0;
            if (!kernel32.GetConsoleMode(t.state.h_out, &old_out).toBool()) return error.TermFailed;
            t.state.old_out = old_out;
            // VT-обробка виходу: escape-послідовності працюють.
            if (!kernel32.SetConsoleMode(t.state.h_out, old_out | ENABLE_VIRTUAL_TERMINAL_PROCESSING).toBool())
                return error.TermFailed;
            t.reloadSize();
        } else {
            const orig = try getAttr();
            t.state.orig = orig;
            var raw = orig;
            raw.lflag.ICANON = false;
            raw.lflag.ECHO = false;
            raw.lflag.ISIG = false;
            raw.lflag.IEXTEN = false;
            // Ctrl-S не має заморожувати вивід.
            raw.iflag.IXON = false;
            // OPOST не вимикаємо: ми самі не малюємо \n.
            try setAttr(raw);
            t.reloadSize();
        }
        t.write("\x1b[?1049h\x1b[?25l") catch |err| {
            // Не лишаємо термінал у сирому режимі, якщо вивести кадр не вдалося.
            t.deinit();
            return err;
        };
        return t;
    }

    /// Показує курсор, виходить з альтернативного екрана, відновлює termios.
    pub fn deinit(self: *Terminal) void {
        self.write("\x1b[?25h\x1b[?1049l") catch {};
        if (builtin.os.tag == .windows) {
            _ = kernel32.SetConsoleMode(self.state.h_in, self.state.old_in);
            _ = kernel32.SetConsoleMode(self.state.h_out, self.state.old_out);
        } else {
            setAttr(self.state.orig) catch {};
        }
    }

    fn reloadSize(self: *Terminal) void {
        const s = querySize(self.state);
        self.cols = s.cols;
        self.rows = s.rows;
    }

    /// Поточний розмір термінала; перечитує щоразу (SIGWINCH не ловимо).
    pub fn size(self: *Terminal) struct { cols: u16, rows: u16 } {
        self.reloadSize();
        return .{ .cols = self.cols, .rows = self.rows };
    }

    fn querySize(state: OsState) struct { cols: u16, rows: u16 } {
        if (builtin.os.tag == .windows) {
            var info: ConsoleScreenBufferInfo = undefined;
            if (kernel32.GetConsoleScreenBufferInfo(state.h_out, &info).toBool()) {
                const c: i32 = info.srWindow.right - info.srWindow.left + 1;
                const r: i32 = info.srWindow.bottom - info.srWindow.top + 1;
                if (c > 0 and r > 0) return .{
                    .cols = @intCast(c),
                    .rows = @intCast(r),
                };
            }
            return .{ .cols = 80, .rows = 24 };
        } else {
            var ws: posix.winsize = undefined;
            const ok = blk: {
                if (builtin.os.tag == .linux) {
                    const rc = std.os.linux.ioctl(
                        0,
                        @as(u32, std.os.linux.T.IOCGWINSZ),
                        @intFromPtr(&ws),
                    );
                    break :blk rc == 0;
                } else {
                    // BSD/macOS: libc ioctl з TIOCGWINSZ.
                    const rc = std.c.ioctl(0, @as(c_int, std.c.T.IOCGWINSZ), @intFromPtr(&ws));
                    break :blk rc == 0;
                }
            };
            if (ok and ws.col > 0 and ws.row > 0) return .{ .cols = ws.col, .rows = ws.row };
            return .{ .cols = 80, .rows = 24 };
        }
    }

    /// Пише байти прямо в stdout (на Windows — у консоль через WriteFile).
    pub fn write(self: *Terminal, bytes: []const u8) WriteError!void {
        if (builtin.os.tag == .windows) {
            var written: win.DWORD = 0;
            if (kernel32.WriteFile(
                self.state.h_out,
                bytes.ptr,
                @intCast(bytes.len),
                &written,
                null,
            ).toBool() == false) return error.WriteFailed;
            if (written != bytes.len) return error.WriteFailed;
        } else {
            var i: usize = 0;
            while (i < bytes.len) {
                const rc = std.posix.system.write(1, bytes[i..].ptr, bytes[i..].len);
                switch (std.posix.errno(rc)) {
                    .SUCCESS => {
                        const n: usize = @intCast(rc);
                        if (n == 0) return error.WriteFailed;
                        i += n;
                    },
                    .INTR => continue,
                    .AGAIN => {
                        // stdout у блокувальному режимі; даємо йому трохи часу.
                        std.Io.sleep(self.io, .fromMilliseconds(1), .awake) catch
                            return error.WriteFailed;
                    },
                    else => return error.WriteFailed,
                }
            }
        }
    }

    /// Чекає клавішу не довше за `timeout`; `null` — тайм-аут.
    /// Від'ємний тривалість чекає без обмеження. Незавершена ESC-послідовність
    /// після тайм-ауту повертається як `.esc`.
    pub fn pollKey(self: *Terminal, timeout: std.Io.Duration) PollError!?Key {
        const start = std.Io.Timestamp.now(self.io, .awake);
        const deadline = start.addDuration(timeout);
        while (true) {
            // Одинокий ESC може бути початком послідовності стрілки, яку
            // термінал віддав окремими читаннями: даємо їй час до дедлайну.
            const lone_esc = self.buf_len == 1 and self.buf[0] == 0x1b and
                timeout.nanoseconds >= 0;
            if (self.buf_len > 0 and !lone_esc) {
                if (decodeKey(self.buf[0..self.buf_len])) |got| {
                    self.consume(got.len);
                    return got.key;
                }
            }
            if (self.buf_len == self.buf.len) {
                // Ніде більше читати: зкидаємо як нерозпізнане.
                self.buf_len = 0;
                return .other;
            }
            const now = std.Io.Timestamp.now(self.io, .awake);
            const remaining = now.durationTo(deadline);
            if (timeout.nanoseconds >= 0 and remaining.nanoseconds <= 0) {
                return self.timeoutResult();
            }
            if (builtin.os.tag == .windows) {
                const wait_ms: win.DWORD = if (timeout.nanoseconds < 0)
                    WAIT_INFINITE
                else
                    winMs(remaining);
                const r = kernel32.WaitForSingleObject(self.state.h_in, wait_ms);
                if (r == WAIT_TIMEOUT) return self.timeoutResult();
                if (r != WAIT_OBJECT_0) return error.TermFailed;
                // Сигнал дають і відпускання клавіш, фокус, миша. ReadFile такі записи
                // пропустив би й чекав наступного символу — головний цикл завмирав би
                // до натискання. Тож читаємо записи самі й беремо натискання із символом
                // (в UTF-16, тож кирилиця не залежить від кодової сторінки консолі).
                var records: [16]InputRecord = undefined;
                var got: win.DWORD = 0;
                if (!kernel32.ReadConsoleInputW(self.state.h_in, &records, records.len, &got).toBool())
                    return error.TermFailed;
                for (records[0..got]) |record| {
                    if (record.event_type != KEY_EVENT) continue;
                    const key = record.event.key;
                    if (key.key_down == 0 or key.unicode_char == 0) continue;
                    self.pushUtf16(key.unicode_char);
                }
            } else {
                var fds = [_]posix.pollfd{.{
                    .fd = 0,
                    .events = posix.POLL.IN,
                    .revents = 0,
                }};
                const ready = posix.poll(
                    &fds,
                    if (timeout.nanoseconds < 0) -1 else pollMs(remaining),
                ) catch return error.TermFailed;
                if (ready == 0) return self.timeoutResult();
                const got = posix.read(0, self.buf[self.buf_len..]) catch return error.TermFailed;
                if (got == 0) return null; // EOF stdin
                self.buf_len += got;
            }
        }
    }

    /// Що віддати, коли час вийшов, а в буфері лишились неповні байти.
    fn timeoutResult(self: *Terminal) ?Key {
        if (self.buf_len == 0) return null;
        const esc = self.buf[0] == 0x1b;
        self.buf_len = 0;
        return if (esc) .esc else .other;
    }

    fn consume(self: *Terminal, n: usize) void {
        std.mem.copyForwards(u8, self.buf[0 .. self.buf_len - n], self.buf[n..self.buf_len]);
        self.buf_len -= n;
    }

    /// Символ консолі (UTF-16) → UTF-8 у буфер ключів.
    fn pushUtf16(self: *Terminal, unit: u16) void {
        var cp: u21 = unit;
        switch (unit) {
            0xD800...0xDBFF => {
                self.state.high_surrogate = unit;
                return;
            },
            0xDC00...0xDFFF => {
                const high = self.state.high_surrogate;
                self.state.high_surrogate = 0;
                if (high == 0) return;
                cp = 0x10000 + ((@as(u21, high - 0xD800) << 10) | (unit - 0xDC00));
            },
            else => self.state.high_surrogate = 0,
        }
        var bytes: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &bytes) catch return;
        // Повний буфер: символ губиться, але межі не порушуються.
        if (self.buf_len + n > self.buf.len) return;
        @memcpy(self.buf[self.buf_len..][0..n], bytes[0..n]);
        self.buf_len += n;
    }
};

/// Перетворює тривалість на мілісекунди для poll(); нуль або менше — без очікування.
fn pollMs(d: std.Io.Duration) i32 {
    const m = d.toMilliseconds();
    if (m <= 0) return 0;
    return @intCast(@min(m, std.math.maxInt(i32)));
}

/// Те саме для WaitForSingleObject (DWORD).
fn winMs(d: std.Io.Duration) win.DWORD {
    const m = d.toMilliseconds();
    if (m <= 0) return 0;
    return @intCast(@min(m, @as(i64, std.math.maxInt(win.DWORD))));
}

/// termios на Linux — прямим ioctl. Zig 0.17 описує `std.c.termios` ядерною структурою
/// (44 байти), а tcgetattr із glibc пише свою на 60: зайві 16 байтів затирали стек
/// (у ReleaseFast — регістр з адресою App, і програма падала на старті).
fn getAttr() error{TermFailed}!posix.termios {
    if (builtin.os.tag == .linux) {
        var t: std.os.linux.termios = undefined;
        if (std.os.linux.errno(std.os.linux.tcgetattr(0, &t)) != .SUCCESS) return error.TermFailed;
        return t;
    }
    const t = posix.tcgetattr(0) catch return error.TermFailed;
    return t;
}

fn setAttr(t: posix.termios) error{TermFailed}!void {
    if (builtin.os.tag == .linux) {
        if (std.os.linux.errno(std.os.linux.tcsetattr(0, .NOW, &t)) != .SUCCESS) return error.TermFailed;
        return;
    }
    posix.tcsetattr(0, .NOW, t) catch return error.TermFailed;
}

/// Кодова сторінка виводу консолі до запуску; 0 — консолі немає.
var saved_output_cp: win.UINT = 0;

/// Windows: консоль показує байти у своїй кодовій сторінці (OEM), а програма пише UTF-8.
/// Перемикає на UTF-8 на весь час роботи; `restoreConsole` повертає як було.
pub fn useUtf8Console() void {
    if (builtin.os.tag == .windows) {
        saved_output_cp = kernel32.GetConsoleOutputCP();
        if (saved_output_cp != 0) _ = kernel32.SetConsoleOutputCP(65001);
    }
}

pub fn restoreConsole() void {
    if (builtin.os.tag == .windows) {
        if (saved_output_cp != 0) _ = kernel32.SetConsoleOutputCP(saved_output_cp);
    }
}

// ------------------------------------------------------------------ тести

const testing = std.testing;

fn expectKey(bytes: []const u8, comptime tag: std.meta.Tag(Key)) !void {
    const got = decodeKey(bytes) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(tag, std.meta.activeTag(got.key));
    try testing.expectEqual(bytes.len, got.len);
}

fn expectChar(bytes: []const u8, cp: u21) !void {
    const got = decodeKey(bytes) orelse return error.TestUnexpectedResult;
    try testing.expect(got.key == .char and got.key.char == cp);
    try testing.expectEqual(bytes.len, got.len);
}

test "decodeKey: стрілки та навігація" {
    try expectKey("\x1b[A", .up);
    try expectKey("\x1b[B", .down);
    try expectKey("\x1b[C", .right);
    try expectKey("\x1b[D", .left);
    try expectKey("\x1b[H", .home);
    try expectKey("\x1b[1~", .home);
    try expectKey("\x1b[F", .end);
    try expectKey("\x1b[4~", .end);
    try expectKey("\x1b[2~", .insert);
    try expectKey("\x1b[3~", .delete);
    try expectKey("\x1b[5~", .page_up);
    try expectKey("\x1b[6~", .page_down);
    try expectKey("\x1b[Z", .backtab);
    try expectKey("\x1bOP", .f1);
    try expectKey("\x1bOQ", .f2);
    try expectKey("\x1bOR", .f3);
    try expectKey("\x1bOS", .f4);
    try expectKey("\x1b[15~", .other); // F5 немає в Key (контракт)
}

test "decodeKey: модифікатори дають базову клавішу" {
    try expectKey("\x1b[1;5A", .up);
    try expectKey("\x1b[1;2B", .down);
    try expectKey("\x1b[1;3C", .right);
    try expectKey("\x1b[1;7D", .left);
    try expectKey("\x1b[3;5~", .delete);
}

test "decodeKey: керувальні байти" {
    try expectKey("\x03", .ctrl_c);
    try expectKey("\x15", .ctrl_u);
    try expectKey("\x7f", .backspace);
    try expectKey("\x08", .backspace);
    try expectKey("\r", .enter);
    try expectKey("\n", .enter);
    try expectKey("\t", .tab);
    try expectKey("\x01", .other);
    try expectKey("\x1f", .other);
    try expectKey("\x00", .other);
    try expectKey("\x1b", .esc);
}

test "decodeKey: UTF-8, зокрема багатобайтні" {
    try expectChar("a", 'a');
    try expectChar("~", '~');
    try expectChar("ф", 0x0444);
    try expectChar("ї", 0x0457);
    try expectChar("日", 0x65E5);
    try expectChar("😀", 0x1F600);
    // Кирилиця двічі підряд: перша послідовність споживає тільки свій байт.
    const two = decodeKey("аб") orelse return error.TestUnexpectedResult;
    try testing.expect(two.key == .char and two.key.char == 0x0430);
    try testing.expectEqual(@as(usize, 2), two.len);
}

test "decodeKey: неповні й невідомі" {
    try testing.expectEqual(@as(?usize, null), blk: {
        const r = decodeKey("");
        break :blk if (r) |g| g.len else null;
    });
    try testing.expect(decodeKey("\x1b[") == null);
    try testing.expect(decodeKey("\x1b[1;") == null);
    try testing.expect(decodeKey("\x1bO") == null);
    try testing.expect(decodeKey("\xd1") == null); // розрізаний UTF-8
    const unknown = decodeKey("\x1b[y") orelse return error.TestUnexpectedResult;
    try testing.expect(unknown.key == .other and unknown.len == 1); // невідома CSI, len = 1
    const paste = decodeKey("\x1b[99~") orelse return error.TestUnexpectedResult;
    try testing.expect(paste.key == .other and paste.len == 1);
    const ot = decodeKey("\x1bOT") orelse return error.TestUnexpectedResult;
    try testing.expect(ot.key == .other and ot.len == 1);
}

test "Style.eql і Rect" {
    const plain: Style = .{};
    const bold: Style = .{ .bold = true };
    try testing.expect(plain.eql(plain));
    try testing.expect(!plain.eql(bold));
    const r: Rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 };
    try testing.expect(!r.isEmpty());
    try testing.expect(r.contains(1, 2));
    try testing.expect(r.contains(3, 5));
    try testing.expect(!r.contains(4, 2));
    try testing.expect(!r.contains(0, 0));
    try testing.expectEqual(@as(u16, 4), r.right());
    try testing.expectEqual(@as(u16, 6), r.bottom());
    try testing.expect((Rect{ .w = 0, .h = 5 }).isEmpty());
}

test "Screen.text: ширина, обрізання, нульової ширини, широкі" {
    var s = try Screen.init(testing.allocator, 8, 2);
    defer s.deinit();
    // Ширина в клітинках.
    try testing.expectEqual(@as(usize, 3), s.text(0, 0, "абв", .{}));
    try testing.expectEqual(@as(usize, 2), s.cellAt(0, 0).len); // "а" — 2 байти
    try testing.expectEqual(@as(usize, 8), s.text(0, 0, "日本語テ", .{}));
    try testing.expectEqual(@as(u8, 3), s.cellAt(0, 0).len); // "日" — 3 байти
    try testing.expectEqual(@as(u8, 0xE6), s.cellAt(0, 0).bytes[0]);
    // Обрізання за межами екрана.
    try testing.expectEqual(@as(usize, 8), s.text(0, 1, "abcdefghij", .{}));
    try testing.expectEqual(@as(usize, 0), s.text(8, 0, "ab", .{}));
    try testing.expectEqual(@as(usize, 0), s.text(0, 5, "ab", .{}));
    // Нульової ширини додаються до попередньої клітинки.
    try testing.expectEqual(@as(usize, 2), s.text(0, 0, "a\u{0301}b", .{}));
    try testing.expectEqual(@as(u8, 3), s.cellAt(0, 0).len); // a + U+0301
    try testing.expectEqual(@as(u21, 'b'), blk: {
        const got = std.unicode.utf8Decode(s.cellAt(0, 1).bytes[0..1]) catch unreachable;
        break :blk got;
    });
    // Нульової ширини на самому початку нікуди діватися.
    try testing.expectEqual(@as(usize, 1), s.text(0, 0, "\u{0301}a", .{}));
    // Широкі літери: друга половина — окрема клітинка-продовження.
    try testing.expectEqual(@as(usize, 3), s.text(3, 1, "日a", .{}));
    try testing.expect(!s.cellAt(1, 3).cont);
    try testing.expect(s.cellAt(1, 4).cont); // продовження широкої літери
    try testing.expect(!s.cellAt(1, 5).cont); // 'a'
    // Широка на самій правій колонці не влазить — не малюється.
    var s3 = try Screen.init(testing.allocator, 3, 1);
    defer s3.deinit();
    try testing.expectEqual(@as(usize, 0), s3.text(2, 0, "日", .{}));
    try testing.expectEqual(@as(usize, 1), s3.text(2, 0, "a", .{}));
}

test "Screen.textTruncated: обрізання по повній клітинці" {
    var s = try Screen.init(testing.allocator, 16, 1);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 2), s.textTruncated(0, 0, "日本語", 3, .{}));
    try testing.expectEqual(@as(usize, 3), s.textTruncated(0, 0, "abcde", 3, .{}));
    try testing.expectEqual(@as(usize, 0), s.textTruncated(0, 0, "日本語", 0, .{}));
    try testing.expectEqual(@as(usize, 0), s.textTruncated(0, 0, "日本語", 1, .{}));
    try testing.expectEqual(@as(usize, 4), s.textTruncated(0, 0, "日本語", 4, .{}));
    // Обмеження не ширше за екран.
    try testing.expectEqual(@as(usize, 5), s.textTruncated(0, 0, "abcde", 100, .{}));
}

test "Screen.fill і clear" {
    var s = try Screen.init(testing.allocator, 8, 4);
    defer s.deinit();
    s.fill(.{ .x = 2, .y = 1, .w = 3, .h = 2 }, .{ .bg = .red });
    try testing.expect(s.cellAt(1, 2).style.bg == .red);
    try testing.expectEqual(@as(u8, 1), s.cellAt(1, 2).len);
    try testing.expectEqual(@as(u8, ' '), s.cellAt(1, 2).bytes[0]);
    try testing.expect(s.cellAt(1, 5).style.bg != .red); // за межами прямокутника
    try testing.expect(s.cellAt(3, 2).style.bg != .red);
    // Кліпання по межах екрана.
    s.fill(.{ .x = 6, .y = 0, .w = 100, .h = 100 }, .{ .fg = .green });
    try testing.expect(s.cellAt(3, 7).style.fg == .green);
    try testing.expect(s.cellAt(0, 0).style.fg != .green);
    // Порожній прямокутник нічого не змінює.
    s.fill(.{ .x = 0, .y = 0, .w = 0, .h = 5 }, .{ .bg = .yellow });
    try testing.expect(s.cellAt(0, 0).style.bg != .yellow);
    s.clear(.{ .fg = .cyan });
    try testing.expect(s.cellAt(3, 7).style.fg == .cyan);
}

test "render: перший кадр малює все, другий без змін — порожній" {
    var s = try Screen.init(testing.allocator, 4, 2);
    defer s.deinit();
    _ = s.text(0, 0, "ab", .{});
    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try s.render(&aw.writer);
    // Весь перший рядок одразу після CUP, потім другий, потим скидання SGR.
    try testing.expectEqualStrings(
        "\x1b[1;1H\x1b[0mab  \x1b[2;1H    \x1b[0m",
        aw.written(),
    );
    // Після render вміст front == prev.
    try testing.expectEqualSlices(Cell, s.frontSlice(), s.prevSlice());
    // Другий кадр без змін — жодного байта.
    aw.clearRetainingCapacity();
    try s.render(&aw.writer);
    try testing.expectEqualStrings("", aw.written());
}

test "render: мінімальна зміна однієї клітинки" {
    var s = try Screen.init(testing.allocator, 4, 2);
    defer s.deinit();
    _ = s.text(0, 0, "ab", .{});
    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try s.render(&aw.writer);
    // Той самий стиль, новий символ: один CUP + текст, без SGR.
    _ = s.text(0, 0, "x", .{});
    aw.clearRetainingCapacity();
    try s.render(&aw.writer);
    try testing.expectEqualStrings("\x1b[1;1Hx\x1b[0m", aw.written());
    // Зі зміною стилю — повний SGR.
    _ = s.text(1, 0, "y", .{ .fg = .red });
    aw.clearRetainingCapacity();
    try s.render(&aw.writer);
    try testing.expectEqualStrings("\x1b[1;2H\x1b[0;31;49my\x1b[0m", aw.written());
}

test "render: стиль через clear і широкий кадр" {
    var s = try Screen.init(testing.allocator, 4, 2);
    defer s.deinit();
    s.clear(.{ .bg = .blue });
    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try s.render(&aw.writer);
    try testing.expectEqualStrings("\x1b[1;1H\x1b[0;39;44m    \x1b[2;1H    \x1b[0m", aw.written());
    // Клітинки-продовження широкої літери не виводяться, але курсор
    // зсунувся на дві клітинки — наступна зміна без CUP у межах літери.
    s.clear(.{});
    _ = s.text(0, 0, "日a", .{});
    aw.clearRetainingCapacity();
    try s.render(&aw.writer);
    // front після першого кадру — усі пробіли; тепер «日» + 'a': CUP, SGR,
    // «日», 'a' поспіль, решта рядка пробілами, CUP на другий рядок, пробіли.
    try testing.expectEqualStrings(
        "\x1b[1;1H日a \x1b[2;1H    \x1b[0m",
        aw.written(),
    );
}

test "Screen.resize: розмір змінюється, буфери очищаються" {
    var s = try Screen.init(testing.allocator, 4, 2);
    defer s.deinit();
    _ = s.text(0, 0, "xx", .{ .fg = .red });
    try s.resize(testing.allocator, 6, 3);
    try testing.expectEqual(@as(u16, 6), s.cols);
    try testing.expectEqual(@as(u16, 3), s.rows);
    try testing.expect(s.cellAt(0, 0).eql(Cell.blank(.{})));
    try testing.expect(s.cellAt(2, 5).eql(Cell.blank(.{})));
}

test "pollMs і winMs з від'ємною тривалістю повертають 0" {
    try testing.expectEqual(@as(i32, 0), pollMs(.fromMilliseconds(-5)));
    try testing.expectEqual(@as(win.DWORD, 0), winMs(.fromMilliseconds(-5)));
    try testing.expectEqual(@as(i32, 50), pollMs(.fromMilliseconds(50)));
}

test "широкі літери не лишають сиріт при writeText і fill" {
    var s = try Screen.init(testing.allocator, 6, 1);
    defer s.deinit();
    _ = s.text(0, 0, "日本語", .{});
    // Перезапис зі зсувом 1 колонку: права половина «日» (col=1) і «本» (col=2,3) мають бути коректно затерті.
    _ = s.text(1, 0, "語", .{});
    try testing.expect(!s.cellAt(0, 0).cont);
    try testing.expectEqual(@as(u8, ' '), s.cellAt(0, 0).bytes[0]);
    try testing.expect(!s.cellAt(0, 1).cont);
    try testing.expect(s.cellAt(0, 2).cont);
    try testing.expect(!s.cellAt(0, 3).cont);
    try testing.expectEqual(@as(u8, ' '), s.cellAt(0, 3).bytes[0]);

    // fill поверх лівої/правої половини широкого символу чистить сусіда.
    _ = s.text(0, 0, "日本語", .{});
    s.fill(.{ .x = 1, .y = 0, .w = 2, .h = 1 }, .{});
    try testing.expectEqual(@as(u8, ' '), s.cellAt(0, 0).bytes[0]);
    try testing.expect(!s.cellAt(0, 0).cont);
    try testing.expectEqual(@as(u8, ' '), s.cellAt(0, 3).bytes[0]);
    try testing.expect(!s.cellAt(0, 3).cont);
}
