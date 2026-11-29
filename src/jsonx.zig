//! Помічники для `std.json.Value`: доступ без ланцюжків `orelse`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = std.json.Value;

/// Розібраний JSON: звільняється `deinit`, поки потрібні значення.
pub const Parsed = std.json.Parsed(Value);

pub fn parse(gpa: Allocator, text: []const u8) !Parsed {
    return std.json.parseFromSlice(Value, gpa, text, .{});
}

/// Значення ключа об'єкта; для не-об'єктів і відсутніх ключів — `null`.
pub fn get(value: Value, key: []const u8) Value {
    return switch (value) {
        .object => |map| map.get(key) orelse .null,
        else => .null,
    };
}

/// Елемент масиву; поза межами або для не-масивів — `null`.
pub fn at(value: Value, index: usize) Value {
    return switch (value) {
        .array => |list| if (index < list.items.len) list.items[index] else .null,
        else => .null,
    };
}

/// Елементи масиву; для не-масивів — порожньо.
pub fn array(value: Value) []const Value {
    return switch (value) {
        .array => |list| list.items,
        else => &.{},
    };
}

pub fn str(value: Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

pub fn int(value: Value) ?i64 {
    return switch (value) {
        .integer => |i| i,
        .float => |f| if (f == @trunc(f) and f >= -9.2e18 and f <= 9.2e18) @intFromFloat(f) else null,
        else => null,
    };
}

pub fn uint(value: Value) ?u64 {
    const i = int(value) orelse return null;
    return std.math.cast(u64, i);
}

pub fn float(value: Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

pub fn boolean(value: Value) ?bool {
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

pub fn isString(value: Value) bool {
    return value == .string;
}

pub fn isNull(value: Value) bool {
    return value == .null;
}

/// Рядок у лапках JSON (для запису файлів власними силами).
pub fn quote(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.encodeJsonString(s, .{}, &out.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

test "value access is forgiving" {
    const parsed = try parse(std.testing.allocator, "{\"a\":[1,\"x\",2.5],\"b\":null,\"c\":true}");
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("x", str(at(get(v, "a"), 1)).?);
    try std.testing.expectEqual(@as(i64, 1), int(at(get(v, "a"), 0)).?);
    try std.testing.expect(int(at(get(v, "a"), 2)) == null);
    try std.testing.expect(float(at(get(v, "a"), 2)).? == 2.5);
    try std.testing.expect(isNull(at(get(v, "a"), 9)));
    try std.testing.expect(isNull(get(v, "zzz")));
    try std.testing.expect(get(v, "b") == .null and isNull(get(v, "b")));
    try std.testing.expectEqual(true, boolean(get(v, "c")).?);
    try std.testing.expectEqual(@as(usize, 0), array(get(v, "b")).len);
    try std.testing.expect(str(get(v, "a")) == null);
}

test "strings are quoted for json output" {
    const a = std.testing.allocator;
    const q = try quote(a, "a\"b\\c\nд");
    defer a.free(q);
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nд\"", q);
}
