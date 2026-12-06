//! Мінімальний HTML-розбір для сторінок сайту й плеєрів: дерево елементів і селектори
//! на кшталт `article.story`, `h2 a[href]`, `[href*='/user/']`, `.navi_pages > *`.
//! Прощає негарний HTML: незакриті теги, void-елементи, коментарі,entities.

const std = @import("std");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;

pub const Attr = struct { name: []const u8, value: []const u8 };

pub const Kind = enum { root, element, text };

pub const Node = struct {
    kind: Kind,
    /// Назва тега в нижньому регістрі (для `element`).
    name: []const u8 = "",
    attrs: []const Attr = &.{},
    /// Текст вузла (для `text`).
    text: []const u8 = "",
    children: std.ArrayList(*Node) = .empty,
    parent: ?*Node = null,

    pub fn attr(self: *const Node, name: []const u8) ?[]const u8 {
        for (self.attrs) |a| if (util.eql(a.name, name)) return a.value;
        return null;
    }

    pub fn hasClass(self: *const Node, class: []const u8) bool {
        const value = self.attr("class") orelse return false;
        var it = std.mem.tokenizeAny(u8, value, " \t\r\n\x0b\x0c");
        while (it.next()) |token| if (util.eql(token, class)) return true;
        return false;
    }

    /// Елемент із таким тегом.
    pub fn is(self: *const Node, tag: []const u8) bool {
        return self.kind == .element and util.eql(self.name, tag);
    }

    /// Увесь текст нащадків із стиснутими пропусками.
    pub fn textContent(self: *const Node, alloc: Allocator) Allocator.Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try collectText(self, alloc, &buf);
        return squash(alloc, buf.items);
    }

    /// Власний текст елемента без дочірніх тегів (стиснутий).
    pub fn ownText(self: *const Node, alloc: Allocator) Allocator.Error![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        for (self.children.items) |child| {
            if (child.kind == .text) try buf.appendSlice(alloc, child.text);
        }
        return squash(alloc, buf.items);
    }
};

/// Найбільша глибина вкладеності елементів: обходи дерева рекурсивні.
const MAX_DEPTH = 256;

fn collectText(node: *const Node, alloc: Allocator, buf: *std.ArrayList(u8)) Allocator.Error!void {
    if (node.kind == .text) {
        try buf.appendSlice(alloc, node.text);
        return;
    }
    for (node.children.items) |child| try collectText(child, alloc, buf);
}

/// Пропуски стискаються до одного пробілу, по краях обрізаються. Як `split_whitespace`
/// у Rust: усі символи з властивістю White_Space (у тому числі `&nbsp;`) — роздільники.
pub fn squash(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pending_space = false;
    var started = false;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len: usize = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const full = seq_len != 0 and i + seq_len <= s.len;
        var buf: [4]u8 = undefined;
        var cp: u21 = 0xFFFD;
        var consumed: usize = 1;
        if (full) {
            if (std.unicode.utf8Decode(s[i .. i + seq_len])) |decoded| {
                cp = decoded;
                consumed = seq_len;
            } else |_| {
                cp = 0xFFFD;
                consumed = seq_len;
            }
        }
        i += consumed;
        if (isRustWhitespace(cp)) {
            pending_space = started;
            continue;
        }
        if (pending_space) {
            try out.append(alloc, ' ');
            pending_space = false;
        }
        const encoded = std.unicode.utf8Encode(cp, &buf) catch 0;
        try out.appendSlice(alloc, buf[0..encoded]);
        started = true;
    }
    return out.toOwnedSlice(alloc);
}

/// Властивість White_Space (як `char::is_whitespace` у Rust).
fn isRustWhitespace(cp: u21) bool {
    return (cp >= 0x09 and cp <= 0x0D) or cp == 0x20 or cp == 0x85 or cp == 0xA0 or
        cp == 0x1680 or (cp >= 0x2000 and cp <= 0x200A) or cp == 0x2028 or
        cp == 0x2029 or cp == 0x202F or cp == 0x205F or cp == 0x3000;
}

/// Розібраний документ. Вузли й усе, що з них пораховано, живуть в арені, яку
/// передали в `parse` і в методи; власної арени в документа немає, тож його можна
/// повертати зі стека й зберігати, поки жива та арена.
pub const Document = struct {
    root: *Node,
    /// Вихідний HTML (для скриптів на кшталт `dle_login_hash`).
    source: []const u8,

    pub fn parse(alloc: Allocator, html: []const u8) Allocator.Error!Document {
        const root = try alloc.create(Node);
        root.* = .{ .kind = .root };
        var p: Tokenizer = .{
            .alloc = alloc,
            .html = html,
            .stack = .empty,
        };
        try p.stack.append(alloc, root);
        try p.run();
        return .{ .root = root, .source = html };
    }

    /// Усі елементи документа, що відповідають селектору, у порядку документа.
    pub fn select(self: *const Document, alloc: Allocator, selector: []const u8) Allocator.Error![]*Node {
        return selectWithin(alloc, self.root, selector);
    }

    pub fn selectFirst(self: *const Document, alloc: Allocator, selector: []const u8) Allocator.Error!?*Node {
        const found = try self.select(alloc, selector);
        return if (found.len > 0) found[0] else null;
    }
};

/// Елементи-нащадки `scope`, що відповідають селектору, у порядку документа.
pub fn selectWithin(alloc: Allocator, scope: *Node, selector: []const u8) Allocator.Error![]*Node {
    var sel = try Selector.parse(alloc, selector);
    var out: std.ArrayList(*Node) = .empty;
    try walk(scope, &sel, &out, alloc);
    return out.toOwnedSlice(alloc);
}

fn walk(node: *Node, sel: *const Selector, out: *std.ArrayList(*Node), alloc: Allocator) Allocator.Error!void {
    for (node.children.items) |child| {
        if (child.kind == .element) {
            if (matchesParsed(child, sel)) try out.append(alloc, child);
            try walk(child, sel, out, alloc);
        }
    }
}

/// Чи відповідає елемент селектору (з урахуванням предків для комбінаторів).
pub fn matches(node: *const Node, selector: []const u8) bool {
    var buf: [512]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const sel = Selector.parse(fba.allocator(), selector) catch return false;
    return matchesParsed(node, &sel);
}

fn matchesParsed(node: *const Node, sel: *const Selector) bool {
    if (node.kind != .element) return false;
    return matchStep(node, sel, sel.steps.items.len);
}

/// Чи задовольняє `node` кроки до `idx` (не включно), рухаючись до предків.
fn matchStep(node: *const Node, sel: *const Selector, idx: usize) bool {
    if (idx == 0) return true;
    const step = sel.steps.items[idx - 1];
    if (!matchCompound(node, step.compound)) return false;
    if (idx == 1) return true;
    switch (step.combinator) {
        .none => unreachable,
        .child => {
            const parent = node.parent orelse return false;
            return matchStep(parent, sel, idx - 1);
        },
        .descendant => {
            var ancestor = node.parent;
            while (ancestor) |a| : (ancestor = a.parent) {
                if (a.kind != .element) break;
                if (matchStep(a, sel, idx - 1)) return true;
            }
            return false;
        },
    }
}

fn matchCompound(node: *const Node, compound: []const Simple) bool {
    for (compound) |s| {
        switch (s) {
            .tag => |tag| if (!util.eql(node.name, tag)) return false,
            .any => {},
            .class => |class| if (!node.hasClass(class)) return false,
            .id => |id| {
                const value = node.attr("id") orelse return false;
                if (!util.eql(value, id)) return false;
            },
            .attr => |a| {
                const value = node.attr(a.name) orelse return false;
                const ok = switch (a.op) {
                    .present => true,
                    .eq => util.eql(value, a.value),
                    .contains => util.contains(value, a.value),
                    .starts => util.startsWith(value, a.value),
                };
                if (!ok) return false;
            },
        }
    }
    return true;
}

pub const Op = enum { present, eq, contains, starts };

pub const Simple = union(enum) {
    tag: []const u8,
    any,
    class: []const u8,
    id: []const u8,
    attr: struct { name: []const u8, op: Op, value: []const u8 = "" },
};

pub const Combinator = enum { none, descendant, child };

pub const Step = struct { combinator: Combinator, compound: []const Simple };

/// Розібраний селектор: послідовність складених умов із комбінаторами.
pub const Selector = struct {
    steps: std.ArrayList(Step) = .empty,

    pub fn parse(alloc: Allocator, selector: []const u8) Allocator.Error!Selector {
        var self = Selector{};
        var s = selector;
        while (true) {
            var combinator: Combinator = .none;
            s = util.trimStart(s);
            if (util.startsWith(s, ">")) {
                combinator = .child;
                s = util.trimStart(s[1..]);
            } else if (self.steps.items.len > 0) {
                combinator = .descendant;
            }
            const compound = try parseCompound(alloc, &s);
            if (compound.len == 0) break;
            try self.steps.append(alloc, .{ .combinator = combinator, .compound = compound });
            s = util.trimStart(s);
            if (s.len == 0) break;
        }
        return self;
    }
};

fn parseCompound(alloc: Allocator, s: *[]const u8) Allocator.Error![]const Simple {
    var list: std.ArrayList(Simple) = .empty;
    var rest = s.*;
    while (rest.len > 0) {
        const c = rest[0];
        if (c == '*') {
            try list.append(alloc, .any);
            rest = rest[1..];
        } else if (c == '#') {
            rest = rest[1..];
            const name = takeIdent(&rest);
            try list.append(alloc, .{ .id = name });
        } else if (c == '.') {
            rest = rest[1..];
            const name = takeIdent(&rest);
            try list.append(alloc, .{ .class = name });
        } else if (c == '[') {
            const end = util.indexOf(rest, "]") orelse break;
            const inner = rest[1..end];
            try list.append(alloc, try parseAttr(alloc, inner));
            rest = rest[end + 1 ..];
        } else if (isIdentChar(c) and c != '-') {
            const name = takeIdent(&rest);
            try list.append(alloc, .{ .tag = name });
        } else break;
    }
    s.* = rest;
    return list.toOwnedSlice(alloc);
}

fn parseAttr(alloc: Allocator, inner: []const u8) Allocator.Error!Simple {
    // name, name=v, name='v', name="v", name*=v, name^=v
    var s = util.trim(inner);
    var op: Op = .present;
    var i: usize = 0;
    while (i < s.len and isIdentChar(s[i])) : (i += 1) {}
    const name = s[0..i];
    s = util.trimStart(s[i..]);
    var value: []const u8 = "";
    if (util.startsWith(s, "*=")) {
        op = .contains;
        s = s[2..];
    } else if (util.startsWith(s, "^=")) {
        op = .starts;
        s = s[2..];
    } else if (util.startsWith(s, "=")) {
        op = .eq;
        s = s[1..];
    }
    if (op != .present) {
        s = util.trim(s);
        if (s.len >= 2 and (s[0] == '\'' or s[0] == '"') and s[s.len - 1] == s[0]) {
            s = s[1 .. s.len - 1];
        }
        value = s;
    }
    return .{ .attr = .{ .name = try util.dupe(alloc, name), .op = op, .value = try util.dupe(alloc, value) } };
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

fn takeIdent(s: *[]const u8) []const u8 {
    var i: usize = 0;
    const rest = s.*;
    while (i < rest.len and isIdentChar(rest[i])) : (i += 1) {}
    s.* = rest[i..];
    return rest[0..i];
}

const void_elements = [_][]const u8{
    "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
};

/// Теги, вміст яких — сирий текст до закривального тега.
const raw_text = [_][]const u8{ "script", "style", "textarea", "title" };

fn isVoid(name: []const u8) bool {
    for (void_elements) |v| if (util.eql(v, name)) return true;
    return false;
}

fn isRawText(name: []const u8) bool {
    for (raw_text) |v| if (util.eql(v, name)) return true;
    return false;
}

/// Тег, який на цей момент треба закрити, якщо відкривається `name`.
fn closes(name: []const u8, open: []const u8) bool {
    if (util.eql(name, "li")) return util.eql(open, "li");
    if (util.eql(name, "dt") or util.eql(name, "dd")) return util.eql(open, "dt") or util.eql(open, "dd");
    if (util.eql(name, "tr")) return util.eql(open, "tr") or util.eql(open, "td") or util.eql(open, "th");
    if (util.eql(name, "td") or util.eql(name, "th")) return util.eql(open, "td") or util.eql(open, "th");
    if (util.eql(name, "option")) return util.eql(open, "option");
    if (util.eql(name, "p")) return util.eql(open, "p");
    return false;
}

const Tokenizer = struct {
    alloc: Allocator,
    html: []const u8,
    pos: usize = 0,
    stack: std.ArrayList(*Node),

    fn top(self: *Tokenizer) *Node {
        return self.stack.items[self.stack.items.len - 1];
    }

    fn run(self: *Tokenizer) Allocator.Error!void {
        while (self.pos < self.html.len) {
            const rest = self.html[self.pos..];
            const lt = util.indexOf(rest, "<") orelse {
                try self.addText(rest);
                break;
            };
            if (lt > 0) try self.addText(rest[0..lt]);
            self.pos += lt;
            try self.tag();
        }
    }

    fn addText(self: *Tokenizer, raw: []const u8) Allocator.Error!void {
        if (raw.len == 0) return;
        const node = try self.alloc.create(Node);
        node.* = .{ .kind = .text, .text = try decodeEntities(self.alloc, raw) };
        try self.attach(node);
    }

    fn attach(self: *Tokenizer, node: *Node) Allocator.Error!void {
        const parent = self.top();
        node.parent = parent;
        try parent.children.append(self.alloc, node);
    }

    fn tag(self: *Tokenizer) Allocator.Error!void {
        const html = self.html;
        const pos = self.pos;
        if (util.startsWith(html[pos..], "<!--")) {
            const end = util.indexOf(html[pos + 4 ..], "-->") orelse {
                self.pos = html.len;
                return;
            };
            self.pos = pos + 4 + end + 3;
            return;
        }
        if (pos + 1 < html.len and html[pos + 1] == '!') {
            // DOCTYPE чи CDATA — до `>`.
            self.pos = if (util.indexOf(html[pos..], ">")) |end| pos + end + 1 else html.len;
            return;
        }
        if (pos + 1 < html.len and html[pos + 1] == '/') {
            const gt = util.indexOf(html[pos..], ">") orelse {
                self.pos = html.len;
                return;
            };
            const name = util.trim(html[pos + 2 .. pos + gt]);
            self.close(name);
            self.pos = pos + gt + 1;
            return;
        }
        // Початковий тег.
        var i = pos + 1;
        while (i < html.len and !std.ascii.isWhitespace(html[i]) and html[i] != '>' and html[i] != '/') : (i += 1) {}
        const raw_name = html[pos + 1 .. i];
        if (raw_name.len == 0) {
            // Самотній `<` — текст.
            try self.addText("<");
            self.pos = pos + 1;
            return;
        }
        var attrs: std.ArrayList(Attr) = .empty;
        var self_closing = false;
        while (i < html.len) {
            // Пропуски між атрибутами.
            while (i < html.len and std.ascii.isWhitespace(html[i])) i += 1;
            if (i >= html.len) break;
            if (html[i] == '>') {
                i += 1;
                break;
            }
            if (html[i] == '/') {
                self_closing = true;
                i += 1;
                continue;
            }
            // Ім'я атрибута.
            const start = i;
            while (i < html.len and html[i] != '=' and html[i] != '>' and !std.ascii.isWhitespace(html[i])) : (i += 1) {}
            const name = html[start..i];
            var value: []const u8 = "";
            const save = i;
            while (i < html.len and std.ascii.isWhitespace(html[i])) i += 1;
            if (i < html.len and html[i] == '=') {
                i += 1;
                while (i < html.len and std.ascii.isWhitespace(html[i])) i += 1;
                if (i < html.len and (html[i] == '"' or html[i] == '\'')) {
                    const quote = html[i];
                    i += 1;
                    const vstart = i;
                    while (i < html.len and html[i] != quote) : (i += 1) {}
                    value = html[vstart..i];
                    if (i < html.len) i += 1;
                } else {
                    const vstart = i;
                    while (i < html.len and !std.ascii.isWhitespace(html[i]) and html[i] != '>') : (i += 1) {}
                    value = html[vstart..i];
                }
            } else {
                i = save;
            }
            if (name.len > 0) {
                try attrs.append(self.alloc, .{
                    .name = try util.lower(self.alloc, name),
                    .value = try decodeEntities(self.alloc, value),
                });
            }
        }
        self.pos = i;
        const name = try util.lower(self.alloc, raw_name);
        const node = try self.alloc.create(Node);
        node.* = .{ .kind = .element, .name = name, .attrs = try attrs.toOwnedSlice(self.alloc) };
        // Неявно закриті відкриті теги (попередній `li`, `p` тощо).
        while (self.stack.items.len > 1 and closes(name, self.top().name)) _ = self.stack.pop();
        try self.attach(node);
        if (isVoid(name) or self_closing) return;
        if (isRawText(name)) {
            // Вміст до закривального тега — сирий текст.
            const end = findClose(self.html, self.pos, name);
            if (end.start > self.pos) try self.rawText(self.html[self.pos..end.start]);
            self.pos = if (end.close_len > 0) end.start + end.close_len else self.html.len;
            return;
        }
        // Незакриті теги ворожої сторінки не мають вичерпати стек рекурсивних обходів:
        // глибші елементи стають сусідами, а не нащадками.
        if (self.stack.items.len >= MAX_DEPTH) return;
        try self.stack.append(self.alloc, node);
    }

    fn rawText(self: *Tokenizer, raw: []const u8) Allocator.Error!void {
        const node = try self.alloc.create(Node);
        node.* = .{ .kind = .text, .text = raw };
        try self.attach(node);
    }

    /// `</name …>`: знімає зі стеку все до `name`; чужий закривальний тег ігнорується.
    fn close(self: *Tokenizer, name: []const u8) void {
        var i = self.stack.items.len;
        while (i > 1) {
            i -= 1;
            if (util.eqlIgnoreCase(self.stack.items[i].name, name)) {
                self.stack.shrinkRetainingCapacity(i);
                return;
            }
        }
    }
};

const Close = struct { start: usize, close_len: usize };

fn findClose(html: []const u8, from: usize, name: []const u8) Close {
    var i = from;
    while (i + 1 < html.len) : (i += 1) {
        if (html[i] == '<' and html[i + 1] == '/' and
            i + 2 + name.len <= html.len and util.eqlIgnoreCase(html[i + 2 .. i + 2 + name.len], name))
        {
            const gt = util.indexOf(html[i..], ">") orelse return .{ .start = i, .close_len = 0 };
            return .{ .start = i, .close_len = gt + 1 };
        }
    }
    return .{ .start = html.len, .close_len = 0 };
}

const entities = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "amp", .text = "&" },     .{ .name = "lt", .text = "<" },
    .{ .name = "gt", .text = ">" },      .{ .name = "quot", .text = "\"" },
    .{ .name = "apos", .text = "'" },    .{ .name = "nbsp", .text = "\u{a0}" },
    .{ .name = "laquo", .text = "«" },   .{ .name = "raquo", .text = "»" },
    .{ .name = "mdash", .text = "—" },   .{ .name = "ndash", .text = "–" },
    .{ .name = "hellip", .text = "…" },  .{ .name = "copy", .text = "©" },
    .{ .name = "reg", .text = "®" },     .{ .name = "deg", .text = "°" },
    .{ .name = "middot", .text = "·" },  .{ .name = "times", .text = "×" },
    .{ .name = "euro", .text = "€" },    .{ .name = "pound", .text = "£" },
    .{ .name = "yuml", .text = "ÿ" },    .{ .name = "uuml", .text = "ü" },
    .{ .name = "ouml", .text = "ö" },    .{ .name = "auml", .text = "ä" },
    .{ .name = "szlig", .text = "ß" },   .{ .name = "agrave", .text = "à" },
    .{ .name = "eacute", .text = "é" },  .{ .name = "ccedil", .text = "ç" },
};

/// Розкодовує `&amp;`, `&#NNN;`, `&#xHH;` та поширені іменовані entities; невідомі лишаються як є.
pub fn decodeEntities(alloc: Allocator, s: []const u8) Allocator.Error![]u8 {
    if (util.indexOf(s, "&") == null) return alloc.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '&') {
            try out.append(alloc, s[i]);
            i += 1;
            continue;
        }
        const semi = util.indexOf(s[i..], ";") orelse {
            try out.append(alloc, '&');
            i += 1;
            continue;
        };
        if (semi == 0 or semi > 12) {
            try out.append(alloc, '&');
            i += 1;
            continue;
        }
        const body = s[i + 1 .. i + semi];
        var decoded = false;
        if (body.len > 1 and body[0] == '#') {
            const digits = if (body[1] == 'x' or body[1] == 'X') body[2..] else body[1..];
            const radix: u8 = if (body[1] == 'x' or body[1] == 'X') 16 else 10;
            if (std.fmt.parseInt(u21, digits, radix)) |cp| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                try out.appendSlice(alloc, buf[0..n]);
                decoded = true;
            } else |_| {}
        } else {
            for (entities) |e| {
                if (util.eql(e.name, body)) {
                    try out.appendSlice(alloc, e.text);
                    decoded = true;
                    break;
                }
            }
        }
        if (!decoded) {
            try out.append(alloc, '&');
            i += 1;
            continue;
        }
        i += semi + 1;
    }
    return out.toOwnedSlice(alloc);
}

test "selectors find elements by class, attributes and ancestry" {
    const html =
        \\<body><article class="story cat"><h2><a href="/1-a.html">А &amp; Б</a></h2>
        \\<div class="story_infa">Рік: 2026<hr>Серій: 5</div></article>
        \\<article class="story"><h2><a href="/2-b.html">В</a></h2></article>
        \\<ul class="navigation"><li class="navi_pages"><span>1</span><a href="#">Наступна</a></li></ul>
        \\<a href="/xfsearch/year/2024/">2024</a><meta property="og:title" content="T">
        \\<img src="x.png"><p>one<p>two
        \\<script>var a = "<div>";</script>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try Document.parse(a, html);

    const stories = try doc.select(a, "article.story");
    try std.testing.expectEqual(@as(usize, 2), stories.len);
    const links = try selectWithin(a, stories[0], "h2 a[href]");
    try std.testing.expectEqual(@as(usize, 1), links.len);
    try std.testing.expectEqualStrings("/1-a.html", links[0].attr("href").?);
    const title = try links[0].textContent(a);
    try std.testing.expectEqualStrings("А & Б", title);

    const year = (try doc.select(a, "a[href*='/xfsearch/year/']"))[0];
    try std.testing.expectEqualStrings("2024", try year.textContent(a));
    const meta = (try doc.select(a, "meta[property='og:title']"))[0];
    try std.testing.expectEqualStrings("T", meta.attr("content").?);

    const pages = (try doc.select(a, ".navi_pages > *"));
    try std.testing.expectEqual(@as(usize, 2), pages.len);
    try std.testing.expectEqualStrings("span", pages[0].name);

    const next = (try doc.select(a, ".navigation a"))[0];
    try std.testing.expectEqualStrings("Наступна", try next.textContent(a));

    const infa = (try doc.select(a, ".story_infa"))[0];
    try std.testing.expectEqualStrings("Рік: 2026Серій: 5", try infa.textContent(a));
    // Обидва шматки — власний текст: `<hr>` тексту не має.
    try std.testing.expectEqualStrings("Рік: 2026Серій: 5", try infa.ownText(a));

    // Void-елемент і неявне закриття `<p>`.
    try std.testing.expectEqual(@as(usize, 1), (try doc.select(a, "img[src]")).len);
    try std.testing.expectEqual(@as(usize, 2), (try doc.select(a, "p")).len);
    const body = (try doc.select(a, "body"))[0];
    try std.testing.expectEqual(@as(usize, 1), (try selectWithin(a, body, "article div")).len);
    // Сирий текст `<script>` не стає елементами.
    try std.testing.expectEqual(@as(usize, 0), (try doc.select(a, "script div")).len);
    try std.testing.expect((try doc.selectFirst(a, "#nothing")) == null);
    try std.testing.expect(matches(links[0], "article.story h2 a"));
    try std.testing.expect(!matches(links[0], "ul a"));
}

test "entities decode and unknown ones stay" {
    const a = std.testing.allocator;
    const s = try decodeEntities(a, "&#1030;&#x440;&#1072; &amp; &copy; &bogus; a&b");
    defer a.free(s);
    try std.testing.expectEqualStrings("Іра & © &bogus; a&b", s);
}

test "catalog fixture yields story cards" {
    const fixtures = @import("fixtures");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try Document.parse(a, fixtures.catalog);
    const stories = try doc.select(a, "article.story");
    try std.testing.expectEqual(@as(usize, 11), stories.len);
    const links = try selectWithin(a, stories[0], "h2 a[href]");
    try std.testing.expectEqualStrings("Багряна маска", try links[0].textContent(a));
    var found = false;
    for (try doc.select(a, ".navigation a")) |link| {
        if (util.eql(try link.textContent(a), "Наступна")) found = true;
    }
    try std.testing.expect(found);
}

test "uppercase closing tags close elements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try Document.parse(a, "<!DOCTYPE html><div class=\"a\"><span>x</SPAN></DIV><b>y</b>");
    try std.testing.expectEqual(@as(usize, 0), (try doc.select(a, "div b")).len);
    try std.testing.expectEqual(@as(usize, 1), (try doc.select(a, "b")).len);
}
