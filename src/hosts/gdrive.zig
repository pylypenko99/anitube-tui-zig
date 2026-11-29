//! GG (drive.google.com): файл віддається напряму через `drive.usercontent.google.com`
//! з обходом вірусного попередження; більшість файлів на сайті вже видалено.

const std = @import("std");
const diag = @import("../diag.zig");
const http = @import("../http.zig");
const types = @import("../types.zig");
const util = @import("../util.zig");
const Allocator = std.mem.Allocator;
const Error = diag.Error;

/// Ідентифікатор файлу з `https://drive.google.com/file/d/<id>/preview`.
pub fn fileId(embed: []const u8) ?[]const u8 {
    const p = util.splitOnce(embed, "/file/d/") orelse return null;
    const id = util.splitAny(p.tail, "/?#").head;
    if (id.len == 0) return null;
    return id;
}

/// Пряме посилання на файл: `confirm=t` обходить сторінку «вірусне попередження».
pub fn downloadUrl(alloc: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return util.fmt(alloc, "https://drive.usercontent.google.com/download?id={s}&export=download&confirm=t", .{id});
}

pub fn resolve(d: *diag.Diag, client: *http.Client, embed: []const u8, alloc: Allocator) Error!types.Stream {
    const id = fileId(embed) orelse return d.set("незрозуміла адреса файлу", .{});
    const url = try downloadUrl(alloc, id);
    // Дешевий запит двох байтів перевіряє файл до того, як mpv почне завантаження.
    const headers = [_]http.Header{.{ .name = "Range", .value = "bytes=0-1" }};
    var response = try client.get(d, url, &headers);
    defer response.deinit(client.gpa);
    switch (response.status) {
        200, 206 => {},
        404 => return d.set("файл видалено з Google Drive", .{}),
        else => return @import("../hosts.zig").unexpectedStatus(d, response.status),
    }
    if (response.isHtml()) {
        return d.set("Google обмежив завантаження цього файла, спробуйте пізніше", .{});
    }
    return .{ .url = url };
}

test "embed url gives file id" {
    try std.testing.expectEqualStrings(
        "1ijMTPplqF-_Hpdf6Mgb3sDKI_AJeitg9",
        fileId("https://drive.google.com/file/d/1ijMTPplqF-_Hpdf6Mgb3sDKI_AJeitg9/preview").?,
    );
    try std.testing.expectEqualStrings(
        "1ijMTPplqF",
        fileId("https://drive.google.com/file/d/1ijMTPplqF/view?usp=sharing").?,
    );
    try std.testing.expect(fileId("https://drive.google.com/drive/folders/x") == null);
}

test "download url bypasses virus scan" {
    const a = std.testing.allocator;
    const url = try downloadUrl(a, "1ijMTPplqF");
    defer a.free(url);
    try std.testing.expectEqualStrings(
        "https://drive.usercontent.google.com/download?id=1ijMTPplqF&export=download&confirm=t",
        url,
    );
}
