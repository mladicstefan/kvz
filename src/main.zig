const std = @import("std");
const linux = std.os.linux;
const log = std.log.debug;

const Dispatcher = @import("Dispatcher.zig");
const Parser = @import("Parser.zig");
const SwissTable = @import("SwissTable.zig");
const Store = @import("Store.zig");
const builtin = @import("builtin");

comptime {
    const v = builtin.zig_version;
    if (v.major != 0 or v.minor < 18) {
        @compileError("requires Zig 0.18.x");
    }
}

const PORT = 25556;
/// Connections are indexed by fd. Below the usual RLIMIT_NOFILE of 1024, so the limit is ours to enforce.
const MAX_FDS = 1000;
/// Each connection has at most one recv and one send in flight, so the submission queue cannot fill up.
const RING_ENTRIES = 2048;
/// Most bytes taken from one connection at a time, which also bounds its replies.
const RECV_SIZE = 4096;
const MAX_REPLY = "18446744073709551615\n".len;
/// Most reply bytes one recv can produce: "GET \n" is the shortest request with the longest reply,
/// and the first line may have started in an earlier recv.
const MAX_REPLIES = MAX_REPLY * (RECV_SIZE / "GET \n".len + 1);

const Event = bitpack struct(u64) {
    op: enum(u32) { accept, accept_retry, recv, send },
    fd: linux.fd_t = -1,
};

const Conn = struct {
    receiving: bool = false,
    sending: bool = false,
    closing: bool = false,
    in: [RECV_SIZE]u8 = undefined,
    /// Start of a request whose newline has not arrived. One byte longer than the parser
    /// accepts, so an over-long line is still rejected after its tail is dropped.
    line: [Parser.MAX_LEN]u8 = undefined,
    line_len: usize = 0,
    /// Replies not yet accepted by the socket; a send in flight always covers a prefix.
    out: [2 * MAX_REPLIES]u8 = undefined,
    out_len: usize = 0,

    /// Answers every complete line of `input` and keeps the partial one at its end.
    fn feed(self: *Conn, input: []const u8, store: Store) void {
        var out: std.Io.Writer = .fixed(self.out[self.out_len..]);
        var parser = Parser.init();
        var rest = input;
        while (std.mem.findScalar(u8, rest, '\n')) |end| {
            var query = rest[0..end];
            rest = rest[end + 1 ..];
            if (self.line_len > 0) {
                self.carry(query);
                query = self.line[0..self.line_len];
                self.line_len = 0;
            }
            if (parser.parse(query)) {
                // `advance` receives only when the replies are sure to fit
                Dispatcher.dispatch(parser.tokens[0..parser.token_count], store, &out) catch unreachable;
            } else |_| out.writeAll("!\n") catch unreachable;
        }
        self.carry(rest);
        self.out_len += out.end;
    }

    fn carry(self: *Conn, part: []const u8) void {
        const n = @min(part.len, self.line.len - self.line_len);
        @memcpy(self.line[self.line_len..][0..n], part[0..n]);
        self.line_len += n;
    }

    /// Drops the `n` bytes the socket accepted from the front of `out`.
    fn sent(self: *Conn, n: usize) void {
        self.out_len -= n;
        @memmove(self.out[0..self.out_len], self.out[n..][0..self.out_len]);
    }
};

pub fn main(init: std.process.Init) !void {
    return serverMain(init.gpa, init.io);
}

fn listenSocket() !linux.fd_t {
    const fd: linux.fd_t = @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    errdefer _ = linux.close(fd);
    // not std.Io.net's reuse_address: it adds SO_REUSEPORT, which lets a second server share the port
    try std.posix.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&@as(c_int, 1)));
    // accepted sockets inherit it; without it a reply waits for the ACK of the one before, up to 40 ms
    try std.posix.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&@as(c_int, 1)));
    const address: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, PORT),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    _ = try check(linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in)));
    _ = try check(linux.listen(fd, 128));
    return fd;
}

fn check(rc: usize) !usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .ADDRINUSE => error.AddressInUse,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

/// Sends the replies, queues whatever `conn` waits for next, or closes it once nothing is left to do.
fn advance(ring: *linux.IoUring, fd: linux.fd_t, conn: *Conn) !void {
    if (!conn.sending and conn.out_len > 0) {
        // sent through the ring, each reply leaves later: 4% fewer requests/s on one connection
        const rc = linux.sendto(fd, &conn.out, conn.out_len, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
        if (linux.errno(rc) == .SUCCESS) conn.sent(rc);
        // the socket is full, or broken and the ring will report it
        if (conn.out_len > 0) {
            _ = try ring.send(@bitCast(Event{ .op = .send, .fd = fd }), fd, conn.out[0..conn.out_len], linux.MSG.NOSIGNAL);
            conn.sending = true;
        }
    }
    // a client that does not read its replies is not read from either
    if (!conn.receiving and !conn.closing and conn.out.len - conn.out_len >= MAX_REPLIES) {
        // not multishot: that keeps receiving whether or not there is room for the replies
        _ = try ring.recv(@bitCast(Event{ .op = .recv, .fd = fd }), fd, .{ .buffer = &conn.in }, 0);
        conn.receiving = true;
    }
    if (conn.closing and !conn.sending and !conn.receiving) _ = linux.close(fd);
}

pub fn serverMain(gpa: std.mem.Allocator, io: std.Io) !void {
    const store = try SwissTable.init(10, gpa, io);
    defer @as(*SwissTable, @ptrCast(@alignCast(store.ptr))).deinit();

    const conns = try gpa.alloc(Conn, MAX_FDS);
    defer gpa.free(conns);

    // the kernel frees a killed server's ring, and with it the port, a few ms after the process is gone
    const listener = for (0..10) |_| {
        break listenSocket() catch |err| {
            if (err != error.AddressInUse) return err;
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
    } else return error.AddressInUse;
    defer _ = linux.close(listener);

    var ring = linux.IoUring.init(RING_ENTRIES, linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN) catch |err|
        std.process.fatal("io_uring setup: {t}. kvz needs Linux 6.1 or newer with io_uring enabled (sysctl kernel.io_uring_disabled=0)", .{err});
    defer ring.deinit();

    const accept: u64 = @bitCast(Event{ .op = .accept });
    _ = try ring.accept_multishot(accept, listener, null, null, linux.SOCK.CLOEXEC);
    log("Listening on port:{d}...\n", .{PORT});

    var cqes: [256]linux.io_uring_cqe = undefined;
    while (true) {
        _ = ring.submit_and_wait(1) catch |err| switch (err) {
            error.SignalInterrupt, error.SystemResources, error.CompletionQueueOvercommitted => {},
            else => return err,
        };
        for (cqes[0..try ring.copy_cqes(&cqes, 0)]) |cqe| {
            const event: Event = @bitCast(cqe.user_data);
            switch (event.op) {
                .accept => {
                    if (cqe.res >= MAX_FDS) {
                        _ = linux.close(cqe.res);
                    } else if (cqe.res >= 0) {
                        const conn = &conns[@intCast(cqe.res)];
                        conn.* = .{};
                        try advance(&ring, cqe.res, conn);
                    }
                    if (cqe.flags & linux.IORING_CQE_F_MORE == 0) {
                        // out of fds, most likely: accepting again at once would fail at once
                        _ = try ring.timeout(@bitCast(Event{ .op = .accept_retry }), &.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, 0, 0);
                    }
                },
                .accept_retry => _ = try ring.accept_multishot(accept, listener, null, null, linux.SOCK.CLOEXEC),
                .recv => {
                    const conn = &conns[@intCast(event.fd)];
                    conn.receiving = false;
                    if (cqe.res > 0) {
                        conn.feed(conn.in[0..@intCast(cqe.res)], store);
                    } else {
                        conn.closing = true;
                    }
                    try advance(&ring, event.fd, conn);
                },
                .send => {
                    const conn = &conns[@intCast(event.fd)];
                    conn.sending = false;
                    if (cqe.res >= 0) {
                        conn.sent(@intCast(cqe.res));
                    } else {
                        conn.out_len = 0;
                        conn.closing = true;
                        // ends a recv still in flight
                        _ = linux.shutdown(event.fd, linux.SHUT.RDWR);
                    }
                    try advance(&ring, event.fd, conn);
                },
            }
        }
    }
}

test "a request may be split at any byte" {
    const store = try SwissTable.init(4, std.testing.allocator, std.testing.io);
    defer @as(*SwissTable, @ptrCast(@alignCast(store.ptr))).deinit();
    // deletes `a` if it is cut off instead of rejected
    const long = "DEL a " ++ @as([Parser.MAX_LEN - "DEL a ".len]u8, @splat('x'));
    const key: [32]u8 = @splat('k');
    const huge: [1500]u8 = @splat('y');
    const input = "SET a 18446744073709551615\nGET a\n\nget a\n" ++ long ++ "\nSET a x\nGET\n" ++ huge ++
        "\nDEL a\nDEL a\nNOPE a\n1 2 3 4 5 6\nSET a 12345678901234567890123\nGET a\n" ++
        "SET " ++ key ++ " 18446744073709551615\nGET " ++ key ++ "\nSET " ++ key ++ "k 1\nGET " ++ key ++ "\nGET";
    const want = "+\n18446744073709551615\n!\n18446744073709551615\n!\n!\n!\n!\n+\n-\n!\n!\n!\n-\n" ++
        "+\n18446744073709551615\n!\n18446744073709551615\n";

    var conn: Conn = .{};
    for (0..input.len + 1) |i| {
        conn.feed(input[0..i], store);
        conn.feed(input[i..], store);
        try std.testing.expectEqualStrings(want, conn.out[0..conn.out_len]);
        conn = .{};
    }
    for (input) |byte| conn.feed(&.{byte}, store);
    try std.testing.expectEqualStrings(want, conn.out[0..conn.out_len]);
}

test "the largest replies to one recv fit" {
    const store = try SwissTable.init(4, std.testing.allocator, std.testing.io);
    defer @as(*SwissTable, @ptrCast(@alignCast(store.ptr))).deinit();
    var conn: Conn = .{};
    conn.feed("SET  18446744073709551615\nGET ", store);
    conn.sent(conn.out_len);
    var input: [RECV_SIZE]u8 = undefined;
    for (&input, 0..) |*byte, i| byte.* = "\nGET "[i % 5];
    conn.feed(&input, store);
    try std.testing.expectEqual(MAX_REPLIES, conn.out_len);
}

test "a short send keeps the rest in order" {
    var conn: Conn = .{};
    @memcpy(conn.out[0..6], "1\n2\n3\n");
    conn.out_len = 6;
    conn.sent(3);
    try std.testing.expectEqualStrings("\n3\n", conn.out[0..conn.out_len]);
    conn.sent(3);
    try std.testing.expectEqual(0, conn.out_len);
}
