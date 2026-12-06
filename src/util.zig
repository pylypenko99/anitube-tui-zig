//! Дрібні помічники: рядки, числа, адреси.

const std = @import("std");
const builtin = @import("builtin");
const mem = std.mem;
const Allocator = mem.Allocator;

pub const Pair = struct { head: []const u8, tail: []const u8 };

pub fn trim(s: []const u8) []const u8 {
    return mem.trim(u8, s, " \t\r\n\x0b\x0c");
}

pub fn trimStart(s: []const u8) []const u8 {
    return mem.trimStart(u8, s, " \t\r\n\x0b\x0c");
}

pub fn trimEnd(s: []const u8) []const u8 {
    return mem.trimEnd(u8, s, " \t\r\n\x0b\x0c");
}

pub fn startsWith(s: []const u8, prefix: []const u8) bool {
    return mem.startsWith(u8, s, prefix);
}

pub fn endsWith(s: []const u8, suffix: []const u8) bool {
    return mem.endsWith(u8, s, suffix);
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b);
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn contains(s: []const u8, needle: []const u8) bool {
    return mem.indexOf(u8, s, needle) != null;
}

pub fn indexOf(s: []const u8, needle: []const u8) ?usize {
    return mem.indexOf(u8, s, needle);
}

pub fn lastIndexOf(s: []const u8, needle: []const u8) ?usize {
    return mem.lastIndexOf(u8, s, needle);
}

/// `s` розділений першим `sep`: до нього й після нього.
pub fn splitOnce(s: []const u8, sep: []const u8) ?Pair {
    const i = mem.indexOf(u8, s, sep) orelse return null;
    return .{ .head = s[0..i], .tail = s[i + sep.len ..] };
}

/// `s` розділений останнім `sep`.
pub fn rsplitOnce(s: []const u8, sep: []const u8) ?Pair {
    const i = mem.lastIndexOf(u8, s, sep) orelse return null;
    return .{ .head = s[0..i], .tail = s[i + sep.len ..] };
}

/// До першого символу з `set` (не включно) і решта після нього; без такого символу хвіст порожній.
pub fn splitAny(s: []const u8, set: []const u8) Pair {
    const i = mem.indexOfAny(u8, s, set) orelse return .{ .head = s, .tail = s[s.len..] };
    return .{ .head = s[0..i], .tail = s[i + 1 ..] };
}

pub fn fmt(alloc: Allocator, comptime format: []const u8, args: anytype) Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, format, args);
}

pub fn dupe(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    return alloc.dupe(u8, s);
}

pub fn concat(alloc: Allocator, parts: []const []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, parts);
}

/// Копія рядка в нижньому регістрі (лише ASCII).
pub fn lower(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    const out = try alloc.dupe(u8, s);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

pub fn parseUnsigned(comptime T: type, s: []const u8) ?T {
    return std.fmt.parseInt(T, s, 10) catch null;
}

pub fn parseFloat(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

pub fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn isHttp(url: []const u8) bool {
    return startsWith(url, "https://") or startsWith(url, "http://");
}

/// Друк у записувач: `error.WriteFailed` — це вичерпана пам'ять.
pub fn print(w: *std.Io.Writer, comptime format: []const u8, args: anytype) Allocator.Error!void {
    w.print(format, args) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

/// Дописування рядка в записувач; так само мапить помилку запису на пам'ять.
pub fn writeAll(w: *std.Io.Writer, s: []const u8) Allocator.Error!void {
    w.writeAll(s) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
}

/// `Lena+Zolotova` → `Lena Zolotova`: у посиланні на профіль логін закодований як у формах.
pub fn percentDecode(alloc: Allocator, value: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] == '%' and i + 3 <= value.len and
            std.ascii.isHex(value[i + 1]) and std.ascii.isHex(value[i + 2]))
        {
            const code: u8 = std.fmt.parseInt(u8, value[i + 1 .. i + 3], 16) catch unreachable;
            try out.append(alloc, code);
            i += 3;
        } else {
            try out.append(alloc, if (value[i] == '+') ' ' else value[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

/// Частини адреси.
pub const Url = struct {
    scheme: []const u8,
    host: []const u8,
    port: ?u16,
    /// Шлях разом із запитом і фрагментом (`/vod/1?x=1#k`), може бути порожній.
    rest: []const u8,
};

pub fn parseUrl(url: []const u8) ?Url {
    const p = splitOnce(url, "://") orelse return null;
    const rest = p.tail;
    const authority = splitAny(rest, "/?#").head;
    const hostport = if (rsplitOnce(authority, "@")) |at| at.tail else authority;
    const hp = rsplitOnce(hostport, ":");
    const host_name = if (hp) |h| h.head else hostport;
    const port: ?u16 = if (hp) |h| parseUnsigned(u16, h.tail) else null;
    if (host_name.len == 0) return null;
    return .{
        .scheme = p.head,
        .host = host_name,
        .port = port,
        .rest = rest[authority.len..],
    };
}

/// Домен з адреси: `https://www.example.com/x` → `www.example.com`.
pub fn hostOf(url: []const u8) ?[]const u8 {
    const u = parseUrl(url) orelse return null;
    return u.host;
}

/// `domain` — це `name` або його піддомен.
pub fn domainIs(domain: []const u8, name: []const u8) bool {
    if (eql(domain, name)) return true;
    return endsWith(domain, name) and domain.len > name.len and domain[domain.len - name.len - 1] == '.';
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]u8;

/// Значення змінної середовища (копія в `alloc`) або `null`. У Windows — з блоку
/// оточення процесу (UTF-16 → WTF-8): getenv віддав би ANSI-кодування, і шлях
/// на кшталт `C:\Users\Андрій` став би непридатним.
pub fn env(alloc: Allocator, name: []const u8) Allocator.Error!?[]u8 {
    if (builtin.os.tag == .windows) {
        var entries = std.os.windows.peb().ProcessParameters.Environment;
        while (entries[0] != 0) {
            const wide = mem.sliceTo(entries, 0);
            entries += wide.len + 1;
            const entry = try std.unicode.wtf16LeToWtf8Alloc(alloc, wide);
            defer alloc.free(entry);
            // Імена на кшталт `=C:` починаються з `=`: роздільник шукаємо з другого символу.
            const eq = mem.indexOfScalarPos(u8, entry, 1, '=') orelse continue;
            if (std.ascii.eqlIgnoreCase(entry[0..eq], name)) return @as(?[]u8, try alloc.dupe(u8, entry[eq + 1 ..]));
        }
        return null;
    }
    const n = try alloc.allocSentinel(u8, name.len, 0);
    defer alloc.free(n);
    @memcpy(n, name);
    const value = getenv(n.ptr) orelse return null;
    return @as(?[]u8, try alloc.dupe(u8, mem.sliceTo(value, 0)));
}

/// Відсоткове кодування для значень запиту (як у формах): усе, крім `A-Za-z0-9-._~`, — `%HH`.
pub fn urlEncode(alloc: Allocator, value: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (value) |c| {
        const safe = std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
        if (safe) {
            try out.append(alloc, c);
        } else {
            try out.append(alloc, '%');
            const hex = "0123456789ABCDEF";
            try out.append(alloc, hex[c >> 4]);
            try out.append(alloc, hex[c & 0xF]);
        }
    }
    return out.toOwnedSlice(alloc);
}

test "url parts" {
    const u = parseUrl("https://www.secvideo1.online/embed/696010/?x=1").?;
    try std.testing.expectEqualStrings("https", u.scheme);
    try std.testing.expectEqualStrings("www.secvideo1.online", u.host);
    try std.testing.expectEqual(u.port, null);
    try std.testing.expectEqualStrings("/embed/696010/?x=1", u.rest);
    const p = parseUrl("http://a4.mp4upload.com:183/d/video.mp4").?;
    try std.testing.expectEqual(@as(?u16, 183), p.port);
    try std.testing.expectEqualStrings("a4.mp4upload.com", p.host);
    try std.testing.expect(parseUrl("ashdi.vip/vod/1") == null);
    try std.testing.expectEqualStrings("ashdi.vip", hostOf("https://ashdi.vip/vod/294356").?);
}

test "domain and subdomains" {
    try std.testing.expect(domainIs("ashdi.vip", "ashdi.vip"));
    try std.testing.expect(domainIs("cdn.ashdi.vip", "ashdi.vip"));
    try std.testing.expect(!domainIs("notashdi.vip", "ashdi.vip"));
    try std.testing.expect(!domainIs("ashdi.vip.evil", "ashdi.vip"));
}

test "percent decoding" {
    const a = std.testing.allocator;
    const s = try percentDecode(a, "Lena+Zolotova");
    defer a.free(s);
    try std.testing.expectEqualStrings("Lena Zolotova", s);
    const pct = try percentDecode(a, "%D0%86%D1%80%D0%B0");
    defer a.free(pct);
    try std.testing.expectEqualStrings("Іра", pct);
    const broken = try percentDecode(a, "100%+a%zz");
    defer a.free(broken);
    try std.testing.expectEqualStrings("100% a%zz", broken);
}

test "url encoding" {
    const a = std.testing.allocator;
    const s = try urlEncode(a, "Наруто a+b/c");
    defer a.free(s);
    try std.testing.expectEqualStrings("%D0%9D%D0%B0%D1%80%D1%83%D1%82%D0%BE%20a%2Bb%2Fc", s);
}

test "splitting" {
    const p = splitOnce("a=b=c", "=").?;
    try std.testing.expectEqualStrings("a", p.head);
    try std.testing.expectEqualStrings("b=c", p.tail);
    const any = splitAny("host:8080/x", "/?#");
    try std.testing.expectEqualStrings("host:8080", any.head);
    try std.testing.expectEqualStrings("x", any.tail);
    try std.testing.expect(splitOnce("abc", "=") == null);
    try std.testing.expect(allDigits("696010") and !allDigits("696a10") and !allDigits(""));
}
