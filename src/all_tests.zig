//! Корінь тестів: посилається на всі модулі, щоб `zig build test` перевірив кожен.

test {
    _ = @import("util.zig");
    _ = @import("diag.zig");
    _ = @import("jsonx.zig");
    _ = @import("width.zig");
    _ = @import("html.zig");
    _ = @import("http.zig");
    _ = @import("types.zig");
    _ = @import("hosts.zig");
    _ = @import("hosts/ashdi.zig");
    _ = @import("hosts/fenix.zig");
    _ = @import("hosts/fourshared.zig");
    _ = @import("hosts/gdrive.zig");
    _ = @import("hosts/mega.zig");
    _ = @import("hosts/monstro.zig");
    _ = @import("hosts/moon.zig");
    _ = @import("hosts/mp4upload.zig");
    _ = @import("hosts/peertube.zig");
    _ = @import("hosts/sibnet.zig");
    _ = @import("hosts/tortuga.zig");
    _ = @import("hosts/ufdub.zig");
    _ = @import("hosts/unimay.zig");
    _ = @import("parse.zig");
    _ = @import("site.zig");
    _ = @import("auth.zig");
    _ = @import("browser.zig");
    _ = @import("firefox.zig");
    _ = @import("sqlite.zig");
    _ = @import("history.zig");
    _ = @import("player.zig");
    _ = @import("tui.zig");
    _ = @import("app.zig");
    _ = @import("ui.zig");
}
