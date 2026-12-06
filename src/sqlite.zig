//! Мінімальний читач файлів баз SQLite: лише те, що треба для cookies Firefox.
//!
//! Читає файл цілком у пам'ять разом із WAL-журналом (свіжі записи, яких ще немає
//! в основному файлі) і віддає рядки таблиці. Лише читання: база Firefox потрібна,
//! щоб дізнатися сесію, поки сам Firefox тримає її замкненою.

const std = @import("std");
const diag = @import("diag.zig");
const util = @import("util.zig");

const Allocator = std.mem.Allocator;
const mem = std.mem;

pub const OpenError = error{ Failed, OutOfMemory };

/// Одне значення запису.
pub const Value = union(enum) {
    null,
    integer: i64,
    real: f64,
    text: []const u8,
    blob: []const u8,
};

/// Відкрита база: основний файл, накладка WAL і розмір сторінки.
pub const Db = struct {
    gpa: Allocator,
    db: []u8,
    wal: []u8,
    page_size: u32,
    /// Сторінка без урахування зарезервованих у кінці байтів (SQLite: usable size).
    usable: u32,
    /// Останній кадр кожної сторінки з WAL: номер сторінки → її байти.
    frames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    /// Звільняє прочитані файли й карту кадрів.
    pub fn deinit(self: *Db) void {
        self.gpa.free(self.db);
        if (self.wal.len > 0) self.gpa.free(self.wal);
        self.frames.deinit(self.gpa);
        self.* = undefined;
    }

    /// Байти сторінки: з WAL-накладки, якщо вона там є, інакше з основного файла.
    fn page(self: *const Db, d: *diag.Diag, pgno: u32) diag.Error![]const u8 {
        if (pgno == 0) {
            return d.set("база cookies пошкоджена: сторінка {d} за межами файла", .{pgno});
        }
        if (self.frames.get(pgno)) |bytes| return bytes;
        const start = (@as(u64, pgno) - 1) * self.page_size;
        const end = start + self.page_size;
        if (end > self.db.len) {
            return d.set("база cookies пошкоджена: сторінка {d} за межами файла", .{pgno});
        }
        return self.db[@intCast(start)..@intCast(end)];
    }

    /// Рядки таблиці `table`: у кожному — значення запитаних колонок.
    /// NULL стає `null`, TEXT — рядком, BLOB — байтами з U+FFFD замість невалідного,
    /// INTEGER — десятковим рядком. Кожен рядок і клітинка — окреме виділення `alloc`.
    pub fn rows(
        self: *Db,
        d: *diag.Diag,
        alloc: Allocator,
        table: []const u8,
        columns: []const []const u8,
    ) diag.Error![]const []const ?[]const u8 {
        // Проміжні структури живуть в арені й звільняються разом.
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const root = try self.tableRoot(d, a, table);
        const column_names = try self.tableColumns(d, a, table);
        var indices: std.ArrayList(usize) = .empty;
        for (columns) |wanted| {
            for (column_names, 0..) |name, i| {
                if (mem.eql(u8, name, wanted)) {
                    try indices.append(a, i);
                    break;
                }
            } else return d.set("у таблиці {s} немає колонки {s}", .{ table, wanted });
        }

        var records: std.ArrayList([]Value) = .empty;
        try self.collect(d, a, root, &records, 0);

        var out: std.ArrayList([]const ?[]const u8) = .empty;
        errdefer {
            for (out.items) |row| freeRow(alloc, row);
            out.deinit(alloc);
        }
        for (records.items) |record| {
            const row = try alloc.alloc(?[]const u8, indices.items.len);
            errdefer alloc.free(row);
            for (indices.items, 0..) |index, i| {
                row[i] = if (index < record.len) try cellValue(alloc, record[index]) else null;
            }
            try out.append(alloc, row);
        }
        return out.toOwnedSlice(alloc);
    }

    /// Коренева сторінка таблиці зі `sqlite_master`.
    fn tableRoot(self: *Db, d: *diag.Diag, alloc: Allocator, table: []const u8) diag.Error!u32 {
        var records: std.ArrayList([]Value) = .empty;
        try self.collect(d, alloc, 1, &records, 0);
        for (records.items) |record| {
            if (record.len < 4) continue;
            const kind = record[0];
            const name = record[1];
            if (kind != .text or !mem.eql(u8, kind.text, "table") or
                name != .text or !mem.eql(u8, name.text, table)) continue;
            return switch (record[3]) {
                .integer => |root| std.math.cast(u32, root) orelse
                    d.set("таблиця {s}: некоректна коренева сторінка", .{table}),
                else => d.set("таблиця {s}: коренева сторінка не число", .{table}),
            };
        }
        return d.set("у базі немає таблиці {s}", .{table});
    }

    /// Назви колонок зі `sql` у `sqlite_master` (розбір CREATE TABLE верхнього рівня).
    fn tableColumns(self: *Db, d: *diag.Diag, alloc: Allocator, table: []const u8) diag.Error![]const []const u8 {
        var records: std.ArrayList([]Value) = .empty;
        try self.collect(d, alloc, 1, &records, 0);
        for (records.items) |record| {
            if (record.len < 5 or record[0] != .text or !mem.eql(u8, record[0].text, "table") or
                record[1] != .text or !mem.eql(u8, record[1].text, table)) continue;
            if (record[4] != .text) break;
            return parseColumns(alloc, record[4].text) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Corrupt => return d.set("таблиця {s}: незрозумілий CREATE TABLE", .{table}),
            };
        }
        return d.set("таблиця {s}: немає опису схеми", .{table});
    }

    /// Усі записи b-tree таблиці: листки (0x0D) читає, внутрішні (0x05) обходить.
    fn collect(
        self: *Db,
        d: *diag.Diag,
        alloc: Allocator,
        pgno: u32,
        out: *std.ArrayList([]Value),
        depth: u8,
    ) diag.Error!void {
        if (depth > 64) return d.set("база cookies пошкоджена: занадто глибоке дерево", .{});
        const bytes = try self.page(d, pgno);
        const base: usize = if (pgno == 1) 100 else 0;
        if (base + 8 > bytes.len) return d.set("база cookies пошкоджена: сторінка {d} без заголовка", .{pgno});
        const header = bytes[base..];
        const kind = header[0];
        const cell_count = readInt(u16, header[3..5]);
        const header_size: usize = switch (kind) {
            0x0D => 8,
            0x05 => 12,
            else => return d.set("база cookies пошкоджена: сторінка {d} не таблиця", .{pgno}),
        };
        const pointers_at = base + header_size;
        if (pointers_at + 2 * @as(usize, cell_count) > bytes.len) {
            return d.set("база cookies пошкоджена: сторінка {d} зі зіпсованими комірками", .{pgno});
        }
        for (0..cell_count) |i| {
            // Зсуви комірок — від почат­ку сторінки, не від заголовка.
            const cell: usize = readInt(u16, bytes[pointers_at + 2 * i ..][0..2]);
            if (cell >= bytes.len) return d.set("база cookies пошкоджена: комірка {d} за межами сторінки", .{pgno});
            switch (kind) {
                // Листок: payload, rowid, записи.
                0x0D => {
                    var pos = cell;
                    const total = readVarint(bytes, &pos) orelse
                        return d.set("база cookies пошкоджена: обірваний payload", .{});
                    _ = readVarint(bytes, &pos) orelse
                        return d.set("база cookies пошкоджена: обірваний rowid", .{});
                    // Payload живе до кінця виклику `rows` (в арені): значення
                    // запису посилаються на нього.
                    const payload = try self.cellPayload(d, alloc, bytes[pos..], total);
                    const values = parseRecord(alloc, payload) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Corrupt => return d.set("база cookies пошкоджена: зіпсований запис", .{}),
                    };
                    try out.append(alloc, values);
                },
                // Внутрішня: покажчик на ліву дитину + ключ.
                0x05 => {
                    if (cell + 4 > bytes.len) {
                        return d.set("база cookies пошкоджена: комірка {d} за межами сторінки", .{pgno});
                    }
                    const child = readInt(u32, bytes[cell..][0..4]);
                    try self.collect(d, alloc, child, out, depth + 1);
                },
                else => unreachable,
            }
        }
        // Права дитина внутрішньої сторінки — остання.
        if (kind == 0x05) {
            const right = readInt(u32, header[8..12]);
            try self.collect(d, alloc, right, out, depth + 1);
        }
    }

    /// Payload комірки: локальна частина + ланцюг overflow-сторінок.
    fn cellPayload(
        self: *Db,
        d: *diag.Diag,
        alloc: Allocator,
        local: []const u8,
        total: u64,
    ) diag.Error![]u8 {
        const max_local: u64 = self.usable - 35;
        // Загальний розмір бази — верхня межа для будь-якого запису.
        if (total > @as(u64, @intCast(self.db.len + self.wal.len))) {
            return d.set("база cookies пошкоджена: payload задовгий", .{});
        }
        if (total <= max_local) {
            if (total > local.len) return d.set("база cookies пошкоджена: payload обірваний", .{});
            return alloc.dupe(u8, local[0..@intCast(total)]);
        }
        const min_local: u64 = (self.usable - 12) * 32 / 255 - 23;
        const k = min_local + (total - min_local) % (self.usable - 4);
        const local_size: u64 = if (k <= max_local) k else min_local;
        if (local_size + 4 > local.len) return d.set("база cookies пошкоджена: payload обірваний", .{});

        var out = try alloc.alloc(u8, @intCast(total));
        errdefer alloc.free(out);
        @memcpy(out[0..@intCast(local_size)], local[0..@intCast(local_size)]);
        var filled: u64 = local_size;
        var next = readInt(u32, local[@intCast(local_size)..][0..4]);
        while (next != 0) {
            if (filled >= total) return d.set("база cookies пошкоджена: overflow задовгий", .{});
            const overflow_page = try self.page(d, next);
            const chunk = @min(self.usable - 4, total - filled);
            @memcpy(out[@intCast(filled)..@intCast(filled + chunk)], overflow_page[4..][0..@intCast(chunk)]);
            filled += chunk;
            next = readInt(u32, overflow_page[0..4]);
        }
        if (filled != total) return d.set("база cookies пошкоджена: overflow обірваний", .{});
        return out;
    }
};

/// Відкриває базу: основний файл і, якщо є, WAL-журнал цілком у пам'яті.
pub fn open(
    gpa: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    db_path: []const u8,
    wal_path: ?[]const u8,
) OpenError!Db {
    const db = dir.readFileAlloc(io, db_path, gpa, .limited(256 << 20)) catch
        return error.Failed;
    errdefer gpa.free(db);
    var wal: []u8 = &.{};
    if (wal_path) |path| {
        wal = dir.readFileAlloc(io, path, gpa, .limited(256 << 20)) catch |err| switch (err) {
            error.FileNotFound => &.{},
            else => return error.Failed,
        };
    }
    var db_struct: Db = .{ .gpa = gpa, .db = db, .wal = wal, .page_size = 0, .usable = 0 };
    errdefer {
        if (db_struct.wal.len > 0) gpa.free(db_struct.wal);
        db_struct.frames.deinit(gpa);
    }

    // Розмір сторінки: з основного файла, а якщо він ще порожній — із заголовка WAL.
    if (db.len >= 21) {
        const raw = readInt(u16, db[16..18]);
        db_struct.page_size = if (raw == 1) 65536 else raw;
        // Зарезервовані байти віднімаються лише від перевіреного розміру сторінки.
        if (db_struct.page_size < 512 or db[20] > db_struct.page_size - 480) return error.Failed;
        db_struct.usable = db_struct.page_size - db[20];
    } else if (wal.len >= 12) {
        const raw = readInt(u32, wal[8..12]);
        db_struct.page_size = if (raw == 1) 65536 else raw;
        db_struct.usable = db_struct.page_size;
    } else return error.Failed;
    if (db_struct.page_size < 512 or db_struct.page_size > 65536 or
        (db_struct.page_size & (db_struct.page_size - 1)) != 0) return error.Failed;
    if (db_struct.usable < 480 or db_struct.usable > db_struct.page_size) return error.Failed;

    db_struct.frames = try parseWal(gpa, wal, db_struct.page_size);

    // Сторінка 1 мусить починатися з підпису SQLite: з основного файла або з WAL.
    const first_page = db_struct.frames.get(1) orelse blk: {
        if (db.len < db_struct.page_size) return error.Failed;
        break :blk db[0..db_struct.page_size];
    };
    if (!mem.eql(u8, first_page[0..16], "SQLite format 3\x00")) return error.Failed;
    return db_struct;
}

/// Назви колонок зі `sql` (`CREATE TABLE`): розбір верхнього рівня — комі, лапки,
/// дужки; TABLE-обмеження (PRIMARY KEY, UNIQUE, …) — не колонки, їх пропущено.
fn parseColumns(alloc: Allocator, sql: []const u8) (Allocator.Error || error{Corrupt})![][]const u8 {
    const opening = mem.indexOfScalar(u8, sql, '(') orelse return error.Corrupt;
    const body_end = closingParen(sql, opening) orelse return error.Corrupt;
    const body = sql[opening + 1 .. body_end];

    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    var start: usize = 0;
    var index: usize = 0;
    var depth: usize = 0;
    while (index <= body.len) : (index += 1) {
        if (index == body.len or (body[index] == ',' and depth == 0)) {
            if (try columnName(alloc, util.trim(body[start..index]))) |name| {
                try list.append(alloc, name);
            }
            start = index + 1;
            continue;
        }
        switch (body[index]) {
            '(' => depth += 1,
            ')' => depth -= 1,
            '"', '\'', '`' => index = mem.indexOfScalarPos(u8, body, index + 1, body[index]) orelse return error.Corrupt,
            '[' => index = mem.indexOfScalarPos(u8, body, index + 1, ']') orelse return error.Corrupt,
            else => {},
        }
    }
    if (list.items.len == 0) return error.Corrupt;
    return list.toOwnedSlice(alloc);
}

/// Кінець дужки, що відкривається на `open`, з урахуванням лапок і вкладених дужок.
fn closingParen(sql: []const u8, opening: usize) ?usize {
    var depth: usize = 0;
    var i: usize = opening;
    while (i < sql.len) : (i += 1) {
        switch (sql[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            '"', '\'', '`' => i = mem.indexOfScalarPos(u8, sql, i + 1, sql[i]) orelse return null,
            '[' => i = mem.indexOfScalarPos(u8, sql, i + 1, ']') orelse return null,
            else => {},
        }
    }
    return null;
}

/// Назва колонки з одного визначення; `null` — це TABLE-обмеження, а не колонка.
fn columnName(alloc: Allocator, def: []const u8) (Allocator.Error || error{Corrupt})!?[]const u8 {
    if (def.len == 0) return null;
    switch (def[0]) {
        '"', '\'', '`' => {
            const close = mem.indexOfScalarPos(u8, def, 1, def[0]) orelse return error.Corrupt;
            return try alloc.dupe(u8, def[1..close]);
        },
        '[' => {
            const close = mem.indexOfScalarPos(u8, def, 1, ']') orelse return error.Corrupt;
            return try alloc.dupe(u8, def[1..close]);
        },
        else => {},
    }
    var end: usize = 0;
    while (end < def.len and def[end] != ' ' and def[end] != '\t' and def[end] != '\n' and def[end] != '\r' and def[end] != '(') : (end += 1) {}
    const word = def[0..end];
    for ([_][]const u8{ "PRIMARY", "UNIQUE", "CHECK", "CONSTRAINT", "FOREIGN" }) |constraint| {
        if (util.eqlIgnoreCase(word, constraint)) return null;
    }
    return try alloc.dupe(u8, word);
}

/// Останні кадри WAL до найостаннішого коміту: номер сторінки → її байти.
/// Кадри перевіряються наскрізною контрольною сумою, як у самій SQLite: копія,
/// знята посеред запису, обривається на першому неповному кадрі.
fn parseWal(gpa: Allocator, wal: []const u8, expected_page_size: u32) OpenError!std.AutoHashMapUnmanaged(u32, []const u8) {
    var frames: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
    errdefer frames.deinit(gpa);
    if (wal.len < 32) return frames;
    const magic = readInt(u32, wal[0..4]);
    if (magic != 0x377f0682 and magic != 0x377f0683) return error.Failed;
    const page_size = readPageSize(wal);
    if (page_size != expected_page_size) return error.Failed;
    // Порядок слів суми: 0x377f0683 — big-endian, 0x377f0682 — little-endian.
    const order: std.builtin.Endian = if (magic == 0x377f0683) .big else .little;
    var sum: [2]u32 = .{ 0, 0 };
    walChecksum(order, wal[0..24], &sum);
    if (sum[0] != readInt(u32, wal[24..28]) or sum[1] != readInt(u32, wal[28..32])) return error.Failed;
    const salt1 = readInt(u32, wal[16..20]);
    const salt2 = readInt(u32, wal[20..24]);
    const stride: usize = 24 + page_size;

    // Останній коміт: кадри, де db-size != 0, закривають транзакцію.
    var commits: usize = 0;
    {
        var offset: usize = 32;
        var seen: usize = 0;
        while (offset + stride <= wal.len) : (offset += stride) {
            if (readInt(u32, wal[offset + 8 ..][0..4]) != salt1 or
                readInt(u32, wal[offset + 12 ..][0..4]) != salt2) break;
            // Сума наскрізна: заголовок кадру (8 байтів) і сторінка поверх попередньої.
            walChecksum(order, wal[offset..][0..8], &sum);
            walChecksum(order, wal[offset + 24 ..][0..page_size], &sum);
            if (sum[0] != readInt(u32, wal[offset + 16 ..][0..4]) or
                sum[1] != readInt(u32, wal[offset + 20 ..][0..4])) break;
            seen += 1;
            if (readInt(u32, wal[offset + 4 ..][0..4]) != 0) commits = seen;
        }
    }

    // Останній кадр кожної сторінки до того коміту перемагає.
    var offset: usize = 32;
    for (0..commits) |_| {
        const pgno = readInt(u32, wal[offset..][0..4]);
        try frames.put(gpa, pgno, wal[offset + 24 ..][0..page_size]);
        offset += stride;
    }
    return frames;
}

/// Контрольна сума WAL (формат SQLite): пари 32-бітних слів, наскрізно від попередньої.
fn walChecksum(order: std.builtin.Endian, data: []const u8, sum: *[2]u32) void {
    var i: usize = 0;
    while (i + 8 <= data.len) : (i += 8) {
        sum[0] +%= mem.readInt(u32, data[i..][0..4], order) +% sum[1];
        sum[1] +%= mem.readInt(u32, data[i + 4 ..][0..4], order) +% sum[0];
    }
}

fn readPageSize(wal: []const u8) usize {
    const raw = readInt(u32, wal[8..12]);
    return if (raw == 1) 65536 else raw;
}

/// Значення клітинки для віддачі назовні: рядок, байти без валідного UTF-8 → U+FFFD, число → десятковий рядок.
fn cellValue(alloc: Allocator, value: Value) Allocator.Error!?[]const u8 {
    return switch (value) {
        .null => null,
        .text => |text| try alloc.dupe(u8, text),
        .blob => |blob| try utf8Lossy(alloc, blob),
        .integer => |int| try std.fmt.allocPrint(alloc, "{d}", .{int}),
        .real => |real| try std.fmt.allocPrint(alloc, "{d}", .{real}),
    };
}

fn freeRow(alloc: Allocator, row: []const ?[]const u8) void {
    for (row) |cell| if (cell) |bytes| alloc.free(bytes);
    alloc.free(row);
}

/// Байти з U+FFFD замість усього, що не читається як UTF-8 (як `from_utf8_lossy` в Rust).
fn utf8Lossy(alloc: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(alloc, "\u{fffd}");
            i += 1;
            continue;
        };
        if (i + len > bytes.len) {
            try out.appendSlice(alloc, "\u{fffd}");
            i += 1;
            continue;
        }
        _ = std.unicode.utf8Decode(bytes[i .. i + len]) catch {
            try out.appendSlice(alloc, "\u{fffd}");
            i += 1;
            continue;
        };
        try out.appendSlice(alloc, bytes[i .. i + len]);
        i += len;
    }
    return out.toOwnedSlice(alloc);
}

/// Запис: кількість колонок, serial-типи й тіло.
fn parseRecord(alloc: Allocator, payload: []const u8) (Allocator.Error || error{Corrupt})![]Value {
    var pos: usize = 0;
    const header_len = readVarint(payload, &pos) orelse return error.Corrupt;
    if (header_len > payload.len) return error.Corrupt;
    const header_end: usize = @intCast(header_len);

    var kinds: std.ArrayList(u64) = .empty;
    defer kinds.deinit(alloc);
    while (pos < header_end) {
        const kind = readVarint(payload, &pos) orelse return error.Corrupt;
        try kinds.append(alloc, kind);
    }

    const values = try alloc.alloc(Value, kinds.items.len);
    errdefer alloc.free(values);
    var body = header_end;
    for (kinds.items, 0..) |kind, i| {
        const size = serialSize(kind);
        if (body + size > payload.len) return error.Corrupt;
        const slice = payload[body .. body + size];
        body += size;
        values[i] = switch (kind) {
            0, 10, 11 => .null, // 10 і 11 зарезервовані: читаємо як NULL
            1, 2, 3, 4, 5, 6 => .{ .integer = decodeInt(slice) },
            7 => .{ .real = @bitCast(readInt(u64, slice[0..8])) },
            8 => .{ .integer = 0 },
            9 => .{ .integer = 1 },
            // Парні — байти, непарні — текст.
            else => if (kind % 2 == 0) Value{ .blob = slice } else Value{ .text = slice },
        };
    }
    return values;
}

fn serialSize(kind: u64) usize {
    return switch (kind) {
        0, 8, 9, 10, 11 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        5 => 6,
        6, 7 => 8,
        else => @intCast((kind - 12) / 2),
    };
}

fn decodeInt(bytes: []const u8) i64 {
    var v: u64 = 0;
    for (bytes) |b| v = (v << 8) | b;
    if (bytes.len == 8) return @bitCast(v);
    const bits: u6 = @intCast(bytes.len * 8);
    if ((v >> (bits - 1)) & 1 == 1) v |= ~@as(u64, 0) << bits;
    return @bitCast(v);
}

fn readInt(comptime T: type, bytes: *const [(@bitSizeOf(T) + 7) / 8]u8) T {
    return mem.readInt(T, bytes, .big);
}

/// Varint SQLite: 7 біт на байт, старший біт — ознака продовження; 9-й байт цілий.
fn readVarint(bytes: []const u8, pos: *usize) ?u64 {
    var result: u64 = 0;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        if (pos.* >= bytes.len) return null;
        const b = bytes[pos.*];
        pos.* += 1;
        result = (result << 7) | (b & 0x7f);
        if (b & 0x80 == 0) return result;
    }
    if (pos.* >= bytes.len) return null;
    result = (result << 8) | bytes[pos.*];
    pos.* += 1;
    return result;
}

const testing = @import("std").testing;

var test_counter: u64 = 0;

/// Тимчасова тека для файлів фікстур.
fn testDir(a: Allocator, io: std.Io) ![]u8 {
    const name = try std.fmt.allocPrint(a, "/tmp/anitube-sqlite-test-{d}-{d}", .{
        switch (@import("builtin").os.tag) {
            .windows => 0,
            else => @as(u32, @intCast(std.os.linux.getpid())),
        },
        test_counter,
    });
    test_counter += 1;
    defer a.free(name);
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, name) catch {};
    try std.Io.Dir.createDirAbsolute(io, name, .default_dir);
    return try a.dupe(u8, name);
}

fn freeRows(alloc: Allocator, rows: []const []const ?[]const u8) void {
    for (rows) |row| {
        for (row) |cell| if (cell) |bytes| alloc.free(bytes);
        alloc.free(row);
    }
    alloc.free(rows);
}

fn findCell(rows: []const []const ?[]const u8, name: []const u8, column: usize) ?[]const u8 {
    for (rows) |row| {
        const cell = row[0] orelse continue;
        if (mem.eql(u8, cell, name)) return row[column];
    }
    return null;
}

test "rows: wal overlay, overflow and nulls" {
    const io = testing.io;
    const a = testing.allocator;
    const fixtures = @import("fixtures");
    var d = diag.Diag.init(a);
    defer d.deinit();

    const cwd = std.Io.Dir.cwd();
    const dir = try testDir(a, io);
    defer a.free(dir);
    defer cwd.deleteTree(io, dir) catch {};
    const db_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite" });
    defer a.free(db_path);
    const wal_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies.sqlite-wal" });
    defer a.free(wal_path);
    try cwd.writeFile(io, .{ .sub_path = db_path, .data = fixtures.cookies });
    try cwd.writeFile(io, .{ .sub_path = wal_path, .data = fixtures.cookies_wal });

    // Записи ще лише в WAL-журналі: читається накладка поверх основного файла.
    var db = try open(a, io, cwd, db_path, wal_path);
    defer db.deinit();
    const rows = try db.rows(&d, a, "moz_cookies", &.{ "name", "value", "host" });
    defer freeRows(a, rows);
    try testing.expectEqual(@as(usize, 8), rows.len);
    try testing.expectEqualStrings("hash", findCell(rows, "dle_password", 1).?);
    try testing.expectEqualStrings("anitube.in.ua", findCell(rows, "dle_password", 2).?);
    try testing.expectEqualStrings("42", findCell(rows, "dle_user_id", 1).?);
    try testing.expectEqualStrings(".anitube.in.ua", findCell(rows, "_ga", 2).?);
    try testing.expectEqualStrings("ashdi.vip", findCell(rows, "sid", 2).?);
    try testing.expectEqualStrings("dark", findCell(rows, "theme", 1).?);
    // Значення без тексту: NULL лишається null.
    try testing.expect(findCell(rows, "nullish", 1) == null);
    // Довге значення зібране з overflow-сторінок повністю.
    const long = findCell(rows, "long", 1).?;
    try testing.expectEqual(@as(usize, 3000), long.len);
    try testing.expect(mem.eql(u8, "L", long[0..1]) and mem.eql(u8, "L", long[long.len - 1 ..]));

    // Колонки йдуть за назвами зі схеми; немає ні колонки, ні таблиці — помилка.
    try testing.expectError(error.Failed, db.rows(&d, a, "moz_cookies", &.{"неіснуюча"}));
    try testing.expectError(error.Failed, db.rows(&d, a, "нема_таблиці", &.{"name"}));
}

test "rows: checkpointed base reads the same" {
    const io = testing.io;
    const a = testing.allocator;
    const fixtures = @import("fixtures");
    var d = diag.Diag.init(a);
    defer d.deinit();

    const cwd = std.Io.Dir.cwd();
    const dir = try testDir(a, io);
    defer a.free(dir);
    defer cwd.deleteTree(io, dir) catch {};
    const check_path = try std.Io.Dir.path.join(a, &.{ dir, "cookies_check.sqlite" });
    defer a.free(check_path);
    try cwd.writeFile(io, .{ .sub_path = check_path, .data = fixtures.cookies_check });

    var db = try open(a, io, cwd, check_path, null);
    defer db.deinit();
    const rows = try db.rows(&d, a, "moz_cookies", &.{ "name", "value", "host" });
    defer freeRows(a, rows);
    try testing.expectEqual(@as(usize, 8), rows.len);
    try testing.expectEqualStrings("hash", findCell(rows, "dle_password", 1).?);
    const long = findCell(rows, "long", 1).?;
    try testing.expectEqual(@as(usize, 3000), long.len);
    try testing.expect(findCell(rows, "nullish", 1) == null);

    // Не база SQLite — помилка відкриття.
    const junk_path = try std.Io.Dir.path.join(a, &.{ dir, "junk.sqlite" });
    defer a.free(junk_path);
    try cwd.writeFile(io, .{ .sub_path = junk_path, .data = "це точно не база" });
    try testing.expectError(error.Failed, open(a, io, cwd, junk_path, null));

    // Зіпсований WAL або невідповідний розмір сторінки — помилка відкриття.
    const bad_wal_path = try std.Io.Dir.path.join(a, &.{ dir, "bad.wal" });
    defer a.free(bad_wal_path);
    const bad_wal: [32]u8 = @splat(0);
    try cwd.writeFile(io, .{ .sub_path = bad_wal_path, .data = &bad_wal });
    try testing.expectError(error.Failed, open(a, io, cwd, check_path, bad_wal_path));

    // Нульовий номер сторінки не викликає підтікання.
    var db2 = try open(a, io, cwd, check_path, null);
    defer db2.deinit();
    try testing.expectError(error.Failed, db2.page(&d, 0));
}
