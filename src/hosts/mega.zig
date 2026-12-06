//! MEGA (mega.nz): файл зашифровано AES-128-CTR ключем з адреси (`#<ключ>`), тому mpv отримує
//! його через локальний HTTP-сервер, який розшифровує запитані діапазони на льоту.

const std = @import("std");
const util = @import("../util.zig");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const types = @import("../types.zig");
const jsonx = @import("../jsonx.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = diag.Error;

const api_url = "https://g.api.mega.co.nz/cs?id=0";
/// Схільник AES: шифрувальний контекст AES-128.
const AesEncrypt = std.crypto.core.aes.AesEncryptCtx(std.crypto.core.aes.Aes128);

/// Розшифровувач файлу: ключ AES і початковий лічильник CTR.
const FileKey = struct {
    aes: [16]u8,
    iv: [16]u8,

    /// 32-байтовий ключ з посилання: AES = k[0..16] ⊕ k[16..32], IV = k[16..24] і вісім нулів.
    fn unpack(key: *const [32]u8) FileKey {
        var aes: [16]u8 = undefined;
        for (0..16) |i| aes[i] = key[i] ^ key[i + 16];
        var iv: [16]u8 = @splat(0);
        @memcpy(iv[0..8], key[16..24]);
        return .{ .aes = aes, .iv = iv };
    }

    /// Розшифровувач потоку, що починається з позиції `offset` у файлі.
    fn cipher(self: FileKey, offset: u64) Cipher {
        return .{
            .ctx = AesEncrypt.init(self.aes),
            .iv = self.iv,
            .pos = offset,
        };
    }
};

/// Потоковий шифр: ксорює дані з ключовим потоком CTR для поточної позиції у файлі.
const Cipher = struct {
    ctx: AesEncrypt,
    iv: [16]u8,
    /// Позиція наступного байта у файлі (лічильник зсунутий на pos/16 блоків).
    pos: u64,

    /// Ксорює `data` ключовим потоком; при шифруванні CTR це і розшифрування.
    fn apply(self: *Cipher, data: []u8) void {
        const base: u128 = std.mem.readInt(u128, &self.iv, .big);
        var i: usize = 0;
        while (i < data.len) {
            var counter: [16]u8 = undefined;
            std.mem.writeInt(u128, &counter, base +% (self.pos / 16), .big);
            var keystream: [16]u8 = undefined;
            self.ctx.encrypt(&keystream, &counter);
            const offset: usize = @intCast(self.pos % 16);
            const take = @min(data.len - i, 16 - offset);
            for (data[i .. i + take], 0..) |*byte, t| byte.* ^= keystream[offset + t];
            self.pos += take;
            i += take;
        }
    }
};

/// Публічне посилання: `/embed/<id>#<ключ>`, `/file/<id>#<ключ>` або старе `#!<id>!<ключ>`.
fn link(url: []const u8) ?struct { handle: []const u8, key: FileKey } {
    const hash = util.splitOnce(url, "#") orelse return null;
    var handle: []const u8 = undefined;
    var key_text: []const u8 = undefined;
    if (util.startsWith(hash.tail, "!")) {
        const rest = util.splitOnce(hash.tail[1..], "!") orelse return null;
        handle = rest.head;
        key_text = rest.tail;
    } else {
        const path = std.mem.trimEnd(u8, hash.head, "/");
        handle = if (util.lastIndexOf(path, "/")) |i| path[i + 1 ..] else path;
        key_text = hash.tail;
    }
    const trimmed = std.mem.trimEnd(u8, key_text, "=");
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(trimmed) catch return null;
    if (size != 32) return null;
    var key: [32]u8 = undefined;
    decoder.decode(&key, trimmed) catch return null;
    if (handle.len == 0 or !validHandle(handle)) return null;
    return .{ .handle = handle, .key = FileKey.unpack(&key) };
}

fn validHandle(handle: []const u8) bool {
    for (handle) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_')) return false;
    }
    return true;
}

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const parsed = link(embed) orelse return d.set("у посиланні немає ключа файлу", .{});
    const body = try util.fmt(alloc, "[{{\"a\":\"g\",\"g\":1,\"ssl\":2,\"p\":\"{s}\"}}]", .{parsed.handle});
    var response = try client.post(d, api_url, &.{}, "application/json", body);
    defer response.deinit(client.gpa);
    if (response.status < 200 or response.status >= 300) {
        return @import("../hosts.zig").unexpectedStatus(d, response.status);
    }
    const downloaded = try download(d, alloc, response.body);
    const proxy = try ensureProxy(client.io, client.gpa, d);
    return .{ .url = try proxy.add(alloc, downloaded.url, downloaded.size, parsed.key) };
}

const Downloaded = struct { url: []const u8, size: u64 };

/// Відповідь API на `{"a":"g"}`: `[{"g": адреса, "s": розмір, …}]` або код помилки.
fn download(d: *diag.Diag, alloc: Allocator, body: []const u8) Error!Downloaded {
    var parsed = jsonx.parse(alloc, body) catch |err|
        return d.set("незрозуміла відповідь MEGA: {s}", .{@errorName(err)});
    defer parsed.deinit();
    var item = parsed.value;
    if (item == .array and item.array.items.len > 0) item = item.array.items[0];
    if (jsonx.int(item) orelse jsonx.int(jsonx.get(item, "e"))) |code| return apiError(d, code);
    const url = jsonx.str(jsonx.get(item, "g")) orelse
        return d.set("MEGA не віддав адресу завантаження", .{});
    if (!util.startsWith(url, "http")) return d.set("MEGA не віддав адресу завантаження", .{});
    const size = jsonx.uint(jsonx.get(item, "s")) orelse
        return d.set("MEGA не повідомив розмір файлу", .{});
    return .{ .url = try alloc.dupe(u8, url), .size = size };
}

fn apiError(d: *diag.Diag, code: i64) Error {
    return switch (code) {
        -9 => d.set("файл видалено або посилання недійсне", .{}),
        -11, -16 => d.set("файл заблоковано", .{}),
        -17 => d.set("вичерпано ліміт завантаження MEGA, спробуйте пізніше", .{}),
        -3, -4, -6 => d.set("MEGA перевантажено, спробуйте пізніше", .{}),
        else => d.set("MEGA відповів помилкою {d}", .{code}),
    };
}

/// Файл, який віддає локальний сервер.
const File = struct {
    url: []const u8,
    size: u64,
    key: FileKey,
};

const Proxy = struct {
    io: Io,
    gpa: Allocator,
    port: u16,
    server: Io.net.Server,
    mutex: Io.Mutex = .init,
    files: std.ArrayList(*File) = .empty,

    /// Адреса, за якою mpv отримає розшифрований файл.
    fn add(self: *Proxy, alloc: Allocator, url: []const u8, size: u64, key: FileKey) Allocator.Error![]const u8 {
        const file = try self.gpa.create(File);
        errdefer self.gpa.destroy(file);
        const url_copy = try self.gpa.dupe(u8, url);
        errdefer self.gpa.free(url_copy);
        file.* = .{ .url = url_copy, .size = size, .key = key };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Адреса — до вставки: після неї невдача лишила б у списку звільнений файл.
        const address = try util.fmt(alloc, "http://127.0.0.1:{d}/{d}", .{ self.port, self.files.items.len });
        errdefer alloc.free(address);
        try self.files.append(self.gpa, file);
        return address;
    }
};

/// Сервер один на програму: порт і список файлів під глобальним замком.
var proxy_state: ?Proxy = null;
var proxy_mutex: Io.Mutex = .init;

/// Сервер запускається з першою серією MEGA і живе до виходу з програми.
pub fn ensureProxy(io: Io, gpa: Allocator, d: *diag.Diag) Error!*Proxy {
    proxy_mutex.lockUncancelable(io);
    defer proxy_mutex.unlock(io);
    if (proxy_state != null) return &proxy_state.?;

    var address: Io.net.IpAddress = Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var server = address.listen(io, .{}) catch |err|
        return d.set("не вдалося запустити локальний сервер для MEGA: {s}", .{@errorName(err)});
    proxy_state = .{
        .io = io,
        .gpa = gpa,
        .port = server.socket.address.getPort(),
        .server = server,
    };
    const proxy = &proxy_state.?;
    const thread = std.Thread.spawn(.{}, acceptLoop, .{proxy}) catch |err| {
        server.deinit(io);
        proxy_state = null;
        return d.set("не вдалося запустити локальний сервер для MEGA: {s}", .{@errorName(err)});
    };
    thread.detach();
    return proxy;
}

fn acceptLoop(proxy: *Proxy) void {
    const io = proxy.io;
    while (true) {
        const conn = proxy.server.accept(io) catch {
            // Постійна помилка (вичерпані дескриптори тощо) не має крутити ядро на 100%.
            Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
            continue;
        };
        const thread = std.Thread.spawn(.{}, serveConnection, .{ proxy, conn }) catch {
            conn.close(io);
            continue;
        };
        thread.detach();
    }
}

fn serveConnection(proxy: *Proxy, conn: Io.net.Stream) void {
    serve(proxy, conn) catch return;
}

/// Один запит mpv: `GET /<номер> HTTP/1.1` з необов'язковим `Range: bytes=…`.
fn serve(proxy: *Proxy, conn: Io.net.Stream) !void {
    const io = proxy.io;
    defer conn.close(io);

    var head_buffer: [8192]u8 = undefined;
    var used: usize = 0;
    const head_end = while (true) {
        if (std.mem.indexOf(u8, head_buffer[0..used], "\r\n\r\n")) |i| break i;
        if (used == head_buffer.len) return error.NameTooLong;
        var data: [1][]u8 = .{head_buffer[used..]};
        const n = try conn.read(io, &data);
        if (n == 0) return error.EndOfStream;
        used += n;
    } else unreachable;

    var lines = std.mem.splitSequence(u8, head_buffer[0..head_end], "\r\n");
    const request_line = lines.next() orelse "";
    var range: ?[]const u8 = null;
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const pair = util.splitOnce(line, ":") orelse continue;
        if (util.eqlIgnoreCase(util.trim(pair.head), "range")) range = util.trim(pair.tail);
    }

    var tokens = std.mem.tokenizeAny(u8, request_line, " ");
    const method = tokens.next() orelse "";
    const path = tokens.next() orelse "";

    var file: ?*File = null;
    if (util.parseUnsigned(usize, std.mem.trimStart(u8, path, "/"))) |index| {
        proxy.mutex.lockUncancelable(io);
        defer proxy.mutex.unlock(io);
        if (index < proxy.files.items.len) file = proxy.files.items[index];
    }

    var writer_buffer: [4096]u8 = undefined;
    var writer = conn.writer(io, &writer_buffer);
    const out = &writer.interface;

    const target = file orelse {
        out.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
        out.flush() catch return;
        return;
    };

    var start: u64 = 0;
    var end: u64 = 0;
    var ranged = false;
    if (range) |spec| {
        const found = byteRange(spec, target.size) orelse {
            var head: Io.Writer.Allocating = .init(proxy.gpa);
            defer head.deinit();
            try util.print(&head.writer, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{d}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{target.size});
            out.writeAll(head.written()) catch return;
            out.flush() catch return;
            return;
        };
        start = found.start;
        end = found.end;
        ranged = true;
    } else if (target.size == 0) {
        out.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
        out.flush() catch return;
        return;
    } else {
        end = target.size - 1;
    }

    const len = end - start + 1;
    var head: Io.Writer.Allocating = .init(proxy.gpa);
    defer head.deinit();
    if (ranged) {
        try util.print(&head.writer, "HTTP/1.1 206 Partial Content\r\n", .{});
    } else {
        try util.print(&head.writer, "HTTP/1.1 200 OK\r\n", .{});
    }
    try util.print(&head.writer, "Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: {d}\r\nConnection: close\r\n", .{len});
    if (ranged) try util.print(&head.writer, "Content-Range: bytes {d}-{d}/{d}\r\n", .{ start, end, target.size });
    try util.writeAll(&head.writer, "\r\n");
    if (util.eqlIgnoreCase(method, "HEAD")) {
        out.writeAll(head.written()) catch return;
        out.flush() catch return;
        return;
    }

    // MEGA віддає шифровані діапазони за стандартним заголовком Range.
    const range_value = try util.fmt(proxy.gpa, "bytes={d}-{d}", .{ start, end });
    defer proxy.gpa.free(range_value);
    const headers = [_]http.Header{.{ .name = "Range", .value = range_value }};

    var request_diag = diag.Diag.init(proxy.gpa);
    defer request_diag.deinit();
    var client = http.Client.init(proxy.gpa, io, types.USER_AGENT, Io.Duration.zero) catch return;
    defer client.deinit();

    // Заголовок відповіді йде з першим шматком від MEGA: так mpv не отримає
    // обіцяних 200/206 без жодного байта, якщо адреса протермінувалася.
    var stream_state = StreamState{
        .writer = out,
        .head = head.written(),
        .cipher = target.key.cipher(start),
        .left = len,
    };
    client.stream(&request_diag, .GET, target.url, &headers, @ptrCast(&stream_state), streamChunk) catch {};
    if (!stream_state.head_sent) {
        out.writeAll("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch return;
        out.flush() catch return;
    }
}

/// Стан передачі: куди писати, чим розшифровувати і скільки байтів лишилося.
const StreamState = struct {
    writer: *Io.Writer,
    /// Заголовок HTTP-відповіді mpv; пишеться перед першим шматком даних.
    head: []const u8 = "",
    head_sent: bool = false,
    cipher: Cipher,
    left: u64,
};

/// Розшифровує шматок від MEGA і пише його в з'єднання mpv.
fn streamChunk(context: *anyopaque, chunk: []const u8) anyerror!void {
    const state: *StreamState = @ptrCast(@alignCast(context));
    if (!state.head_sent) {
        try state.writer.writeAll(state.head);
        state.head_sent = true;
    }
    const take: usize = @intCast(@min(chunk.len, state.left));
    if (take == 0) return error.StreamFinished;
    var buffer: [16 * 1024]u8 = undefined;
    var i: usize = 0;
    while (i < take) {
        const part = @min(take - i, buffer.len);
        @memcpy(buffer[0..part], chunk[i .. i + part]);
        state.cipher.apply(buffer[0..part]);
        try state.writer.writeAll(buffer[0..part]);
        try state.writer.flush();
        i += part;
    }
    state.left -= take;
    if (state.left == 0) return error.StreamFinished;
}

/// Включний діапазон байтів файлу.
pub const Range = struct { start: u64, end: u64 };

/// `bytes=a-b`, `bytes=a-` або `bytes=-n` → включний діапазон у межах файлу;
/// `null`, якщо діапазон поза файлом або незрозумілий.
pub fn byteRange(value: []const u8, size: u64) ?Range {
    if (!util.startsWith(value, "bytes=")) return null;
    var specs = std.mem.splitScalar(u8, value["bytes=".len..], ',');
    const first = specs.next() orelse return null;
    const spec = util.trim(first);
    const bound = util.splitOnce(spec, "-") orelse return null;
    if (size == 0) return null;
    const last = size - 1;
    var start: u64 = undefined;
    var end: u64 = undefined;
    if (bound.head.len == 0) {
        const suffix = util.parseUnsigned(u64, bound.tail) orelse return null;
        start = size - @min(suffix, size);
        end = last;
    } else {
        start = util.parseUnsigned(u64, bound.head) orelse return null;
        end = if (bound.tail.len == 0)
            last
        else
            @min(util.parseUnsigned(u64, bound.tail) orelse return null, last);
    }
    if (start > end) return null;
    return .{ .start = start, .end = end };
}

test "link forms give handle and key" {
    const parsed = link("https://mega.nz/embed/xmwyjZwS#24X7aXx8UNqGY3eOFmtGrjMfenzD3nsB6ywSYewytXU").?;
    try std.testing.expectEqualStrings("xmwyjZwS", parsed.handle);
    const old = link("https://mega.nz/#!xmwyjZwS!24X7aXx8UNqGY3eOFmtGrjMfenzD3nsB6ywSYewytXU").?;
    try std.testing.expectEqualStrings(old.handle, parsed.handle);
    try std.testing.expect(std.mem.eql(u8, &old.key.aes, &parsed.key.aes));
    try std.testing.expect(std.mem.eql(u8, &old.key.iv, &parsed.key.iv));
    try std.testing.expect(link("https://mega.nz/embed/xmwyjZwS") == null);
    try std.testing.expect(link("https://mega.nz/embed/xmwyjZwS#short") == null);
}

test "ranges are clamped to the file" {
    try std.testing.expectEqual(Range{ .start = 0, .end = 999 }, byteRange("bytes=0-", 1000).?);
    try std.testing.expectEqual(Range{ .start = 100, .end = 199 }, byteRange("bytes=100-199", 1000).?);
    try std.testing.expectEqual(Range{ .start = 900, .end = 999 }, byteRange("bytes=900-5000", 1000).?);
    try std.testing.expectEqual(Range{ .start = 900, .end = 999 }, byteRange("bytes=-100", 1000).?);
    try std.testing.expectEqual(Range{ .start = 0, .end = 999 }, byteRange("bytes=-5000", 1000).?);
    try std.testing.expect(byteRange("bytes=1000-", 1000) == null);
    try std.testing.expect(byteRange("bytes=5-1", 1000) == null);
    try std.testing.expect(byteRange("bytes=0-", 0) == null);
    try std.testing.expect(byteRange("items=0-1", 1000) == null);
}

test "api errors are explained" {
    var d = diag.Diag.init(std.testing.allocator);
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.Failed, download(&d, a, "[-9]"));
    try std.testing.expectEqualStrings("файл видалено або посилання недійсне", d.message());

    try std.testing.expectError(error.Failed, download(&d, a, "-17"));
    var expected = diag.Diag.init(std.testing.allocator);
    defer expected.deinit();
    const explained: Error!void = apiError(&expected, -17);
    try std.testing.expectError(error.Failed, explained);
    try std.testing.expectEqualStrings(expected.message(), d.message());

    const got = try download(&d, a,
        \\[{"s": 42, "g": "https://gfs.userstorage.mega.co.nz/dl/x"}]
    );
    try std.testing.expectEqualStrings("https://gfs.userstorage.mega.co.nz/dl/x", got.url);
    try std.testing.expectEqual(@as(u64, 42), got.size);
}

test "aes ctr decryption matches the known vector" {
    // Ключ із 16 байтів 0x2a і нульовий IV: розшифрування нулів дає ключовий потік.
    const file_key = FileKey{ .aes = @splat(0x2a), .iv = @splat(0) };

    var cipher = file_key.cipher(0);
    var data: [64]u8 = @splat(0);
    cipher.apply(&data);
    var expected: [64]u8 = undefined;
    try std.testing.expectEqual(64, (try std.fmt.hexToBytes(&expected, "0f9aa26d2d58fd7c063b32e804de35053558e62b10c129c216684cf194c4d057f122099e57cbd04fe3fff1e910a2ac9aaefcebcb06d01787a77f37f77763ae05")).len);
    try std.testing.expectEqualSlices(u8, &expected, &data);

    // Зсув на 8 байтів усередині блока лічильника.
    var shifted = file_key.cipher(8);
    var tail: [32]u8 = @splat(0);
    shifted.apply(&tail);
    var expected_tail: [32]u8 = undefined;
    try std.testing.expectEqual(32, (try std.fmt.hexToBytes(&expected_tail, "063b32e804de35053558e62b10c129c216684cf194c4d057f122099e57cbd04f")).len);
    try std.testing.expectEqualSlices(u8, &expected_tail, &tail);
}
