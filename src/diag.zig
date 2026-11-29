//! Пояснення помилок: Zig-помилка `Failed` завжди йде разом із текстом у `Diag`.
//! Кожен потік має власний `Diag`, тож пояснення не конфліктують.

const std = @import("std");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;

pub const Error = error{ Failed, OutOfMemory };

pub const Diag = struct {
    gpa: Allocator,
    text: std.Io.Writer.Allocating,

    pub fn init(gpa: Allocator) Diag {
        return .{ .gpa = gpa, .text = .init(gpa) };
    }

    pub fn deinit(self: *Diag) void {
        self.text.deinit();
    }

    /// Пояснення останньої помилки.
    pub fn message(self: *Diag) []const u8 {
        return self.text.written();
    }

    /// Записує пояснення й повертає `error.Failed`.
    pub fn set(self: *Diag, comptime format: []const u8, args: anytype) Error {
        self.text.clearRetainingCapacity();
        try util.print(&self.text.writer, format, args);
        return error.Failed;
    }

    /// Додає текст на початок уже записаного пояснення: `MEGA: <відповідь хоста>`.
    pub fn prefix(self: *Diag, comptime format: []const u8, args: anytype) Error {
        var fresh: std.Io.Writer.Allocating = .init(self.gpa);
        try util.print(&fresh.writer, format, args);
        try util.writeAll(&fresh.writer, self.text.written());
        self.text.deinit();
        self.text = fresh;
        return error.Failed;
    }
};

test "messages are replaced and prefixed" {
    var d = Diag.init(std.testing.allocator);
    defer d.deinit();
    const first: Error!void = d.set("перше {d}", .{1});
    try std.testing.expectError(error.Failed, first);
    try std.testing.expectEqualStrings("перше 1", d.message());
    const second: Error!void = d.set("друге", .{});
    try std.testing.expectError(error.Failed, second);
    try std.testing.expectEqualStrings("друге", d.message());
    const prefixed: Error!void = d.prefix("MEGA: ", .{});
    try std.testing.expectError(error.Failed, prefixed);
    try std.testing.expectEqualStrings("MEGA: друге", d.message());
}
