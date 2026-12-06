//! HTTP(S)-клієнт на `std.http.Client`. Тайм-аут на весь запит — через окремий потік:
//! запит, що не встиг у час, сам прибирає за собою, коли відповідь усе ж приходить.
//! Помилки мережі пояснюються словами в `Diag` (як `From<ureq::Error>` у Rust-версії).

const std = @import("std");
const diag = @import("diag.zig");
const util = @import("util.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Error = diag.Error;

pub const Header = std.http.Header;

pub const Response = struct {
    status: u16,
    /// Значення `Content-Type` (копія) або `null`.
    content_type: ?[]const u8,
    /// Тіло відповіді.
    body: []u8,

    pub fn deinit(self: *Response, gpa: Allocator) void {
        gpa.free(self.body);
        if (self.content_type) |ct| gpa.free(ct);
        self.* = undefined;
    }

    /// Сайт прислав HTML-сторінку замість файла.
    pub fn isHtml(self: *const Response) bool {
        const ct = self.content_type orelse return false;
        return util.contains(ct, "text/html");
    }
};

/// Спільний `std.http.Client` із власним лічильником посилань: запит може
/// пережити і `Client`, і `Site`, які його запустили (тайм-аут).
const Core = struct {
    gpa: Allocator,
    io: Io,
    refs: std.atomic.Value(u32) = .init(1),
    http: std.http.Client,

    fn create(gpa: Allocator, io: Io) Allocator.Error!*Core {
        const self = try gpa.create(Core);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .http = .{ .allocator = gpa, .io = io },
        };
        return self;
    }

    fn retain(self: *Core) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *Core) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            self.http.deinit();
            self.gpa.destroy(self);
        }
    }
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    core: *Core,
    user_agent: []const u8,
    /// Тайм-аут на весь запит; `Io.Duration.zero` — чекати скільки завгодно.
    timeout: Io.Duration,
    max_body: usize = 64 << 20,

    pub fn init(gpa: Allocator, io: Io, user_agent: []const u8, timeout: Io.Duration) Allocator.Error!Client {
        return .{
            .gpa = gpa,
            .io = io,
            .core = try Core.create(gpa, io),
            .user_agent = user_agent,
            .timeout = timeout,
        };
    }

    pub fn deinit(self: *Client) void {
        self.core.release();
        self.* = undefined;
    }

    pub fn get(self: *Client, d: *diag.Diag, url: []const u8, headers: []const Header) Error!Response {
        return self.sendOpts(d, .GET, url, headers, null, "", null);
    }

    pub fn getWithAgent(self: *Client, d: *diag.Diag, url: []const u8, headers: []const Header, user_agent_override: ?[]const u8) Error!Response {
        return self.sendOpts(d, .GET, url, headers, null, "", user_agent_override);
    }

    pub fn post(self: *Client, d: *diag.Diag, url: []const u8, headers: []const Header, content_type: []const u8, body: []const u8) Error!Response {
        return self.sendOpts(d, .POST, url, headers, content_type, body, null);
    }

    pub fn postWithAgent(self: *Client, d: *diag.Diag, url: []const u8, headers: []const Header, content_type: []const u8, body: []const u8, user_agent_override: ?[]const u8) Error!Response {
        return self.sendOpts(d, .POST, url, headers, content_type, body, user_agent_override);
    }

    /// Запит із повним тілом відповіді в пам'яті.
    pub fn send(self: *Client, d: *diag.Diag, method: std.http.Method, url: []const u8, headers: []const Header, content_type: ?[]const u8, payload: []const u8) Error!Response {
        return self.sendOpts(d, method, url, headers, content_type, payload, null);
    }

    fn sendOpts(self: *Client, d: *diag.Diag, method: std.http.Method, url: []const u8, headers: []const Header, content_type: ?[]const u8, payload: []const u8, user_agent_override: ?[]const u8) Error!Response {
        const job = try self.newJob(method, url, headers, content_type, payload, null, user_agent_override);
        const th = std.Thread.spawn(.{}, perform, .{job}) catch |err| {
            job.destroy();
            return d.set("не вдалося почати запит: {s}", .{@errorName(err)});
        };
        th.detach();
        return self.await(d, job);
    }

    /// Тіло відповіді передається шматками `sink` (міні-проксі MEGA); без тайм-ауту:
    /// mpv читає потік, поки триває серія.
    pub fn stream(self: *Client, d: *diag.Diag, method: std.http.Method, url: []const u8, headers: []const Header, ctx: *anyopaque, sink: *const fn (ctx: *anyopaque, chunk: []const u8) anyerror!void) Error!void {
        const job = try self.newJob(method, url, headers, null, "", .{ .ctx = ctx, .write = sink }, null);
        const th = std.Thread.spawn(.{}, perform, .{job}) catch |err| {
            job.destroy();
            return d.set("не вдалося почати запит: {s}", .{@errorName(err)});
        };
        th.detach();
        var response = try self.await(d, job);
        response.deinit(self.gpa);
    }

    /// Копіює все, що запиту потрібно після повернення з `send`: дані
    /// виклику живуть в арені завдання, яке може завершитися раніше за запит.
    fn newJob(
        self: *Client,
        method: std.http.Method,
        url: []const u8,
        headers: []const Header,
        content_type: ?[]const u8,
        payload: []const u8,
        sink: ?Sink,
        user_agent_override: ?[]const u8,
    ) Allocator.Error!*Job {
        const gpa = self.gpa;
        const url_copy = try gpa.dupe(u8, url);
        errdefer gpa.free(url_copy);
        const payload_copy = try gpa.dupe(u8, payload);
        errdefer gpa.free(payload_copy);
        const agent_copy = try gpa.dupe(u8, user_agent_override orelse self.user_agent);
        errdefer gpa.free(agent_copy);
        const type_copy: ?[]u8 = if (content_type) |ct| try gpa.dupe(u8, ct) else null;
        errdefer if (type_copy) |ct| gpa.free(ct);
        const header_copy = try dupeHeaders(gpa, headers);
        errdefer freeHeaders(gpa, header_copy);
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{
            .gpa = gpa,
            .io = self.io,
            .core = self.core,
            .method = method,
            .url = url_copy,
            .headers = header_copy,
            .content_type = type_copy,
            .payload = payload_copy,
            .user_agent = agent_copy,
            .max_body = self.max_body,
            .sink = sink,
        };
        job.core.retain();
        return job;
    }

    /// Чекає на потік запиту з тайм-аутом клієнта; пояснює помилки мережі.
    fn await(self: *Client, d: *diag.Diag, job: *Job) Error!Response {
        const io = self.io;
        job.mutex.lockUncancelable(io);
        var unlocked = false;
        defer if (!unlocked) job.mutex.unlock(io);
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = self.timeout, .clock = .awake });
        while (!job.ready) {
            if (self.timeout.nanoseconds == 0 or job.sink != null) {
                job.cond.wait(io, &job.mutex) catch unreachable;
            } else {
                job.cond.waitTimeout(io, &job.mutex, .{ .deadline = deadline }) catch |err| switch (err) {
                    error.Timeout => {
                        if (!job.ready) {
                            // Потік запиту ще живий: він сам звільнить Job і відповідь.
                            job.abandoned = true;
                            unlocked = true;
                            job.mutex.unlock(io);
                            return d.set("сайт не відповідає (тайм-аут)", .{});
                        }
                    },
                    error.Canceled => unreachable,
                };
            }
        }
        const result = job.result.?;
        unlocked = true;
        job.mutex.unlock(io);
        if (result) |response| {
            job.destroy();
            return response;
        } else |err| {
            job.destroy();
            return d.set("{s}", .{networkMessage(err)});
        }
    }
};

/// Пояснення помилки мережі для рядка стану.
pub fn networkMessage(err: anyerror) []const u8 {
    const name = @errorName(err);
    const connection = [_][]const u8{
        "ConnectionRefused",       "ConnectionResetByPeer", "ConnectionTimedOut",  "NetworkUnreachable",
        "UnknownHostName",         "NameServerFailure",     "HostLacksNetworkAddresses", "BrokenPipe",
        "ConnectionReset",         "NotOpenForReading",     "EndOfStream",         "WouldBlock",
        "SocketNotConnected",      "AddressInUse",          "ProcessFdQuotaExceeded", "SystemFdQuotaExceeded",
        "Unexpected",              "Unanticipated",         "OperationAborted",    "InputOutput",
        "IsDir",                   "NotSupported",          "OutOfMemory",         "ReadFailed",
    };
    for (connection) |c| if (std.mem.eql(u8, c, name)) return "немає з'єднання з сайтом";
    if (std.mem.eql(u8, name, "UnexpectedStatus")) return "помилка відповіді сервера";
    if (util.contains(name, "Tls") or util.contains(name, "Certificate")) {
        return "помилка захищеного з'єднання";
    }
    return name;
}

const Sink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, chunk: []const u8) anyerror!void,
};

const Job = struct {
    gpa: Allocator,
    io: Io,
    core: *Core,
    method: std.http.Method,
    url: []u8,
    headers: []Header,
    content_type: ?[]u8,
    payload: []u8,
    user_agent: []u8,
    max_body: usize,
    sink: ?Sink,

    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    ready: bool = false,
    result: ?anyerror!Response = null,
    /// Той, хто чекав, уже пішов (тайм-аут): потік сам звільняє результат і Job.
    abandoned: bool = false,

    fn destroy(self: *Job) void {
        const gpa = self.gpa;
        freeHeaders(gpa, self.headers);
        gpa.free(self.url);
        gpa.free(self.payload);
        gpa.free(self.user_agent);
        if (self.content_type) |ct| gpa.free(ct);
        self.core.release();
        gpa.destroy(self);
    }
};

fn dupeHeaders(gpa: Allocator, headers: []const Header) Allocator.Error![]Header {
    const out = try gpa.alloc(Header, headers.len);
    var done: usize = 0;
    errdefer {
        for (out[0..done]) |h| {
            gpa.free(h.name);
            gpa.free(h.value);
        }
        gpa.free(out);
    }
    for (headers, 0..) |header, i| {
        const name = try gpa.dupe(u8, header.name);
        const value = gpa.dupe(u8, header.value) catch |err| {
            gpa.free(name);
            return err;
        };
        out[i] = .{ .name = name, .value = value };
        done = i + 1;
    }
    return out;
}

fn freeHeaders(gpa: Allocator, headers: []Header) void {
    for (headers) |header| {
        gpa.free(header.name);
        gpa.free(header.value);
    }
    gpa.free(headers);
}

fn perform(job: *Job) void {
    const res = doRequest(job);
    job.mutex.lockUncancelable(job.io);
    job.result = res;
    job.ready = true;
    const abandoned = job.abandoned;
    // Сигнал під замком: після розблокування чекач може знищити Job.
    job.cond.signal(job.io);
    job.mutex.unlock(job.io);
    if (abandoned) {
        if (res) |value| {
            var response = value;
            response.deinit(job.gpa);
        } else |_| {}
        job.destroy();
    }
}

fn doRequest(job: *Job) anyerror!Response {
    const gpa = job.gpa;
    const uri = try std.Uri.parse(job.url);
    var req = try job.core.http.request(job.method, uri, .{
        .headers = .{
            .user_agent = .{ .override = job.user_agent },
            .accept_encoding = .omit,
            .content_type = if (job.content_type) |ct| .{ .override = ct } else .default,
        },
        // Cookie лишається в extra_headers: у Zig 0.17.1 `sendHead` privileged_headers
        // не пише взагалі, тож сесія до сайту просто не доходила б.
        .extra_headers = job.headers,
    });
    defer req.deinit();

    if (job.method == .POST) {
        req.transfer_encoding = .{ .content_length = job.payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(job.payload);
        try body.end();
        try req.connection.?.flush();
    } else {
        try req.sendBodiless();
    }

    var redirect_buffer: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buffer);
    const status: u16 = @intFromEnum(response.head.status);
    // Рядки заголовків живуть у буфері, який знищується разом із початком читання тіла.
    const content_type: ?[]const u8 = if (response.head.content_type) |ct| try gpa.dupe(u8, ct) else null;
    errdefer if (content_type) |ct| gpa.free(ct);

    if (job.sink != null and (status < 200 or status >= 300)) {
        return error.UnexpectedStatus;
    }

    var transfer_buffer: [16384]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    if (job.sink) |sink| {
        var chunk: [64 * 1024]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch |err| switch (err) {
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
            if (n == 0) break;
            try sink.write(sink.ctx, chunk[0..n]);
        }
        return .{ .status = status, .content_type = content_type, .body = try gpa.alloc(u8, 0) };
    }
    const body = reader.allocRemaining(gpa, .limited(job.max_body)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => return err,
    };
    return .{ .status = status, .content_type = content_type, .body = body };
}
