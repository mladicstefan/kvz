//! Load generator for a running kvz server, or with --resp a Redis-compatible one: YCSB A/B/C
//! mixes and a pool shaped like Facebook's USR. Workloads, constants and method are the "Recommendation" of
//! docs/research/kv-benchmarks.md; section names in comments refer to that note.
const std = @import("std");
const linux = std.os.linux;

// "Workloads"
const RECORDS = 1_000_000;
// "Client", step 1: YCSB workload_template's operationcount, repeated when it runs out
const OPERATIONS = 3_000_000;
// "Client", step 2
const LOAD_PIPELINE = 30;
// "Client": an open run with this many unanswered requests on a connection is overloaded
const MAX_IN_FLIGHT = 4096;
const STALL_NS = 10 * std.time.ns_per_s;

const Options = struct {
    workload: Workload = .b,
    conns: u32 = 50,
    pipeline: u32 = 1,
    /// Requests per second over all connections; 0 is a closed loop.
    rate: u32 = 0,
    warmup: u32 = 10,
    seconds: u32 = 30,
    /// The server, for its CPU use.
    pid: u32 = 0,
    /// Speak the Redis protocol instead of kvz's.
    resp: bool = false,
};

const Workload = enum {
    a,
    b,
    c,
    usr,

    fn setShare(w: Workload) f64 {
        return switch (w) {
            .a => 0.5,
            .b => 0.05,
            .c => 0,
            .usr => 0.002,
        };
    }

    /// Never 0. Depends only on the record, so every GET can be checked.
    fn value(w: Workload, record: u64) u16 {
        return @intCast(if (w == .usr) 10 + fnv(record) % 90 else 100 + fnv(record) % 900);
    }

    fn writeKey(w: Workload, record: u64, out: *std.Io.Writer) !void {
        if (w == .usr) return out.print("u{d:0>20}", .{fnv(record)});
        return out.print("user{d}", .{fnv(record)});
    }
};

/// `resp` is known at compile time so that it costs the kvz path nothing.
fn Request(comptime resp: bool) type {
    return struct {
        line: [if (resp) 52 else 32]u8, // the longest is 52, or 31 bytes and '\n'
        len: u8,
        /// The value a GET must return; 0 for a SET, which must return "+".
        want: u16,

        fn init(op: enum { GET, SET }, w: Workload, record: u64) !@This() {
            var r: @This() = undefined;
            var out: std.Io.Writer = .fixed(&r.line);
            if (resp) {
                var text: [24]u8 = undefined;
                var key: std.Io.Writer = .fixed(&text);
                try w.writeKey(record, &key);
                try out.print("*{d}\r\n$3\r\n{t}\r\n${d}\r\n{s}\r\n", .{ @as(u8, if (op == .SET) 3 else 2), op, key.end, key.buffered() });
                // values have 2 digits in usr and 3 in the others
                if (op == .SET) try out.print("${d}\r\n{d}\r\n", .{ @as(u8, if (w == .usr) 2 else 3), w.value(record) });
            } else {
                try out.print("{t} ", .{op});
                try w.writeKey(record, &out);
                if (op == .SET) try out.print(" {d}", .{w.value(record)});
                try out.writeByte('\n');
            }
            r.len = @intCast(out.end);
            r.want = if (op == .SET) 0 else w.value(record);
            return r;
        }
    };
}

// "Key generator": YCSB's FNV-1a and scrambled zipfian
fn fnv(v: u64) u64 {
    var h: u64 = 0xCBF29CE484222325;
    for (0..8) |i| h = (h ^ ((v >> @intCast(8 * i)) & 0xff)) *% 1099511628211;
    return @abs(@as(i64, @bitCast(h)));
}

fn zipfRank(u: f64) u64 {
    const theta = 0.99;
    const zetan = 26.46902820178302;
    const items = 10_000_000_001.0;
    const alpha = 1.0 / (1.0 - theta);
    const zeta2 = 1.0 + comptime std.math.pow(f64, 0.5, theta);
    const eta = (1.0 - comptime std.math.pow(f64, 2.0 / items, 1.0 - theta)) / (1.0 - zeta2 / zetan);

    const uz = u * zetan;
    if (uz < 1.0) return 0;
    if (uz < zeta2) return 1;
    return @trunc(items * std.math.pow(f64, eta * u - eta + 1.0, alpha));
}

fn nextRecord(random: std.Random) u64 {
    while (true) {
        const record = fnv(zipfRank(random.float(f64))) % (RECORDS + 1);
        if (record < RECORDS) return record;
    }
}

/// "Histogram": log-linear, error at most 1/1024.
const Histogram = struct {
    counts: [27_648]u64 = @splat(0),
    total: u64 = 0,
    max: u64 = 0,

    fn record(h: *Histogram, ns: u64) void {
        const v: u64 = @min(ns, (1 << 36) - 1);
        const shift: u6 = @intCast((64 - @as(u32, @clz(v))) -| 11);
        h.counts[@as(usize, shift) * 1024 + (v >> shift)] += 1;
        h.total += 1;
        h.max = @max(h.max, ns);
    }

    /// The highest value that shares a bucket with the sample at `q`, in microseconds.
    fn percentile(h: *const Histogram, q: f64) f64 {
        const rank: u64 = @ceil(q * @as(f64, @floatFromInt(h.total)));
        var seen: u64 = 0;
        for (h.counts, 0..) |n, i| {
            seen += n;
            if (seen < @max(rank, 1)) continue;
            const shift: u6 = @intCast((i / 1024) -| 1);
            const top = ((i - @as(u64, shift) * 1024 + 1) << shift) - 1;
            return us(@min(top, h.max));
        }
        return 0;
    }
};

fn us(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_us;
}

const Conn = struct {
    stream: std.Io.net.Stream,
    /// In flight, oldest first: entries `answered..asked`, modulo the length.
    pending: [MAX_IN_FLIGHT]struct { start: u64, want: u16 } = undefined,
    asked: usize = 0,
    answered: usize = 0,
    /// Requests not yet taken by the kernel: `out[out_start..out_end]`.
    out: [MAX_IN_FLIGHT * 52]u8 = undefined,
    out_start: usize = 0,
    out_end: usize = 0,
    /// A reply line that has not fully arrived.
    line: [24]u8 = undefined,
    line_len: usize = 0,

    fn ask(c: *Conn, r: anytype, start: u64) !void {
        if (c.asked - c.answered == MAX_IN_FLIGHT) return error.Overloaded;
        c.pending[c.asked % MAX_IN_FLIGHT] = .{ .start = start, .want = r.want };
        c.asked += 1;
        if (c.out_end + r.len > c.out.len) {
            @memmove(c.out[0 .. c.out_end - c.out_start], c.out[c.out_start..c.out_end]);
            c.out_end -= c.out_start;
            c.out_start = 0;
        }
        @memcpy(c.out[c.out_end..][0..r.len], r.line[0..r.len]);
        c.out_end += r.len;
    }

    fn flush(c: *Conn) !void {
        const unsent = c.out[c.out_start..c.out_end];
        if (unsent.len == 0) return;
        const rc = linux.sendto(c.stream.socket.handle, unsent.ptr, unsent.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => c.out_start += rc,
            .AGAIN => return,
            else => return error.SendFailed,
        }
        if (c.out_start == c.out_end) {
            c.out_start = 0;
            c.out_end = 0;
        }
    }

    /// The start time of the request this byte completes the reply to, if it does.
    fn take(c: *Conn, comptime resp: bool, byte: u8) !?u64 {
        // the first of the two lines of a hit is "$3\r\n"; a miss, "$-1\r\n", is one line
        if (byte != '\n' or (resp and c.line_len == 3 and c.line[0] == '$')) {
            if (c.line_len == c.line.len) return error.WrongReply;
            c.line[c.line_len] = byte;
            c.line_len += 1;
            return null;
        }
        const reply = c.line[0..c.line_len];
        c.line_len = 0;
        if (c.answered == c.asked) {
            std.debug.print("unrequested reply '{s}'\n", .{reply});
            return error.WrongReply;
        }
        const p = c.pending[c.answered % MAX_IN_FLIGHT];
        c.answered += 1;
        const ok = if (p.want == 0)
            std.mem.eql(u8, reply, if (resp) "+OK\r" else "+")
        else
            (std.fmt.parseInt(u16, if (resp) bulk(reply) else reply, 10) catch 0) == p.want;
        if (!ok) {
            std.debug.print("reply '{s}', wanted {d} (0 is '+')\n", .{ reply, p.want });
            return error.WrongReply;
        }
        return p.start;
    }
};

/// The value in "$3\r\n123\r", a RESP hit without its last '\n'; "" for any other reply.
fn bulk(reply: []const u8) []const u8 {
    if (reply.len < 6) return "";
    const value = reply[4 .. reply.len - 1];
    const framed = reply[0] == '$' and reply[1] == '0' + value.len and
        std.mem.eql(u8, reply[2..4], "\r\n") and reply[reply.len - 1] == '\r';
    return if (framed) value else "";
}

const Result = struct {
    latency: Histogram = .{},
    send_lag: Histogram = .{},
    /// Replies that arrived in the measured window.
    replies: u64 = 0,
    server_cpu: f64 = 0,
    core_idle: f64 = 0,
};

const Client = struct {
    io: std.Io,
    conns: []Conn,
    epoll: i32,

    fn connect(io: std.Io, arena: std.mem.Allocator, n: usize) !Client {
        const address: std.Io.net.IpAddress = try .parse("127.0.0.1", 25556);
        const rc = linux.epoll_create1(0);
        if (linux.errno(rc) != .SUCCESS) return error.EpollFailed;
        const c: Client = .{ .io = io, .conns = try arena.alloc(Conn, n), .epoll = @intCast(rc) };
        for (c.conns, 0..) |*conn, i| {
            conn.* = .{ .stream = try address.connect(io, .{ .mode = .stream }) };
            const fd = conn.stream.socket.handle;
            try std.posix.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, &std.mem.toBytes(@as(c_int, 1)));
            var event: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .u64 = i } };
            if (linux.errno(linux.epoll_ctl(c.epoll, linux.EPOLL.CTL_ADD, fd, &event)) != .SUCCESS) return error.EpollFailed;
        }
        return c;
    }

    fn close(c: Client) void {
        for (c.conns) |conn| conn.stream.close(c.io);
        _ = linux.close(c.epoll);
    }

    fn now(c: Client) u64 {
        return @intCast(std.Io.Clock.awake.now(c.io).toNanoseconds());
    }

    /// Plays `requests` until the time is up, or once if `o` is null, then waits for every reply.
    /// A sample counts if its request started in the measured window, however late the reply.
    fn play(c: Client, comptime resp: bool, requests: []const Request(resp), o: ?Options, result: *Result) !void {
        const opts = o orelse Options{ .pipeline = LOAD_PIPELINE };
        const open = opts.rate != 0;
        const mean_gap = 1e9 / @as(f64, @floatFromInt(@max(opts.rate, 1)));
        // shortcut: fixed seed, so every repetition offers the same arrivals
        var prng: std.Random.DefaultPrng = .init(1);

        const began = c.now();
        const from = if (o != null) began + @as(u64, opts.warmup) * std.time.ns_per_s else std.math.maxInt(u64);
        const to = if (o != null) from + @as(u64, opts.seconds) * std.time.ns_per_s else std.math.maxInt(u64);
        var planned: f64 = @floatFromInt(began);
        var before: ?CpuUse = null;
        var issued: usize = 0;
        var turn: usize = 0;
        var in_flight: usize = 0;
        var last_reply = began;
        var events: [64]linux.epoll_event = undefined;
        var buf: [16 * 1024]u8 = undefined;

        if (!open) for (c.conns) |*conn| for (0..opts.pipeline) |_| {
            try conn.ask(&requests[issued % requests.len], began);
            issued += 1;
            in_flight += 1;
        };

        while (true) {
            const t = c.now();
            // just before the window, because reading it holds up the client
            if (before == null and t >= from -| 10 * std.time.ns_per_ms) before = try .read(c, opts.pid);

            const issuing = if (open) planned < @as(f64, @floatFromInt(to)) else t < to and (o != null or issued < requests.len);
            if (!issuing and in_flight == 0 and (o == null or t >= to)) {
                const b = before orelse return;
                const a: CpuUse = try .read(c, opts.pid);
                // USER_HZ is 100 on every Linux architecture Zig targets
                const elapsed = @as(f64, @floatFromInt(a.at - b.at)) / 1e7;
                result.server_cpu = @as(f64, @floatFromInt(a.server - b.server)) / elapsed;
                result.core_idle = @as(f64, @floatFromInt(a.idle - b.idle)) / elapsed;
                return;
            }
            if (in_flight != 0 and t -| last_reply > STALL_NS) {
                std.debug.print("{d} replies outstanding; can the server serve {d} connections at once?\n", .{ in_flight, c.conns.len });
                return error.Stalled;
            }

            // one request per pass, sent on its own, so a late client cannot turn into a pipelining one
            if (open and issuing and @as(f64, @floatFromInt(t)) >= planned) {
                const start: u64 = @trunc(planned);
                try c.conns[turn].ask(&requests[issued % requests.len], start);
                if (start >= from) result.send_lag.record(t - start);
                turn = (turn + 1) % c.conns.len;
                issued += 1;
                in_flight += 1;
                planned += prng.random().floatExp(f64) * mean_gap;
            }
            for (c.conns) |*conn| try conn.flush();

            const rc = linux.epoll_wait(c.epoll, &events, events.len, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.EpollFailed,
            }
            for (events[0..rc]) |event| {
                const conn = &c.conns[event.data.u64];
                const got = linux.recvfrom(conn.stream.socket.handle, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
                switch (linux.errno(got)) {
                    .SUCCESS => if (got == 0) return error.ConnectionClosed,
                    .AGAIN, .INTR => continue,
                    else => return error.ReceiveFailed,
                }
                last_reply = c.now();
                for (buf[0..got]) |byte| {
                    const start = try conn.take(resp, byte) orelse continue;
                    in_flight -= 1;
                    if (start >= from and start < to) result.latency.record(last_reply - start);
                    if (last_reply >= from and last_reply < to) result.replies += 1;
                    if (!open and last_reply < to and (o != null or issued < requests.len)) {
                        try conn.ask(&requests[issued % requests.len], last_reply);
                        issued += 1;
                        in_flight += 1;
                    }
                }
            }
        }
    }
};

/// Clock ticks from proc_pid_stat(5) and proc_stat(5).
const CpuUse = struct {
    at: u64,
    /// User and system time of all the server's threads. With IRQ_TIME_ACCOUNTING this leaves out
    /// the loopback TCP work done in softirqs, so a saturated server can stay well under 1.
    server: u64,
    /// Idle time of the core the server is on, which does show saturation if the server is pinned.
    idle: u64,

    fn read(c: Client, pid: u32) !CpuUse {
        var path: [32]u8 = undefined;
        var buf: [16 * 1024]u8 = undefined;
        const cwd = std.Io.Dir.cwd();
        const process = try cwd.readFile(c.io, try std.mem.print(&path, "/proc/{d}/stat", .{pid}), &buf);
        // the name in field 2 may contain spaces
        var it = std.mem.tokenizeScalar(u8, process[std.mem.findScalarLast(u8, process, ')').? + 1 ..], ' ');
        var fields: [40]u64 = undefined;
        _ = it.next(); // field 3 is a letter
        // some later fields can be negative
        for (fields[4..]) |*field| field.* = std.fmt.parseInt(u64, it.next().?, 10) catch 0;

        const label = try std.mem.print(&path, "\ncpu{d} ", .{fields[39]});
        const system = try cwd.readFile(c.io, "/proc/stat", &buf);
        const row = std.mem.find(u8, system, label) orelse return error.NoCpuLine;
        it = std.mem.tokenizeScalar(u8, system[row + label.len ..], ' ');
        for (0..3) |_| _ = it.next();
        return .{
            .at = c.now(),
            .server = fields[14] + fields[15],
            .idle = try std.fmt.parseInt(u64, it.next().?, 10) + try std.fmt.parseInt(u64, it.next().?, 10),
        };
    }
};

fn parseOptions(args: std.process.Args) !Options {
    var o: Options = .{};
    var it = args.iterate();
    _ = it.next();
    next: while (it.next()) |arg| {
        const s = @typeInfo(Options).@"struct";
        inline for (s.field_names, s.field_types) |name, T| {
            if (std.mem.eql(u8, arg, "--" ++ name)) {
                if (T == bool) {
                    @field(o, name) = true;
                    continue :next;
                }
                const text = it.next() orelse return error.MissingValue;
                @field(o, name) = if (T == Workload)
                    std.meta.stringToEnum(Workload, text) orelse return error.UnknownWorkload
                else
                    try std.fmt.parseInt(T, text, 10);
                continue :next;
            }
        }
        std.debug.print("unknown option {s}\n", .{arg});
        return error.UnknownOption;
    }
    if (o.pid == 0) return error.PidOfServerRequired;
    if (o.conns == 0 or o.pipeline == 0 or o.pipeline > MAX_IN_FLIGHT or o.seconds == 0) return error.OutOfRange;
    return o;
}

pub fn main(init: std.process.Init) !void {
    const o = try parseOptions(init.minimal.args);
    return if (o.resp) run(true, init, o) else run(false, init, o);
}

fn run(comptime resp: bool, init: std.process.Init, o: Options) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const inserts = try arena.alloc(Request(resp), RECORDS);
    for (inserts, 0..) |*r, i| r.* = try .init(.SET, o.workload, i);
    // shortcut: fixed seed, so every repetition plays the same operations
    var prng: std.Random.DefaultPrng = .init(0);
    const random = prng.random();
    const requests = try arena.alloc(Request(resp), OPERATIONS);
    for (requests) |*r| {
        r.* = try .init(if (random.float(f64) < o.workload.setShare()) .SET else .GET, o.workload, nextRecord(random));
    }

    const result = try arena.create(Result);
    result.* = .{};
    // closed again before the run: the server may serve only one connection at a time
    const loader: Client = try .connect(io, arena, 1);
    try loader.play(resp, inserts, null, result);
    loader.close();

    const client: Client = try .connect(io, arena, o.conns);
    defer client.close();
    try client.play(resp, requests, o, result);

    const achieved = @as(f64, @floatFromInt(result.replies)) / @as(f64, @floatFromInt(o.seconds));
    // "Output": an open run counts only at 99% of its target
    if (achieved < 0.99 * @as(f64, @floatFromInt(o.rate))) {
        std.debug.print("achieved {d:.0} of {d} requests/s\n", .{ achieved, o.rate });
        return error.BelowTarget;
    }

    var text: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&text);
    try out.writeAll(
        \\# Values are 2-3 digit integers, not YCSB's 1 KB records: a YCSB mix and distribution, not a YCSB result.
        \\# usr: popularity skew assumed, not published. Closed: closed-loop latency, not the server's latency.
        \\# Times in microseconds, rates in requests per second.
        \\# Saturated means core_idle near 0. server_cpu misses the kernel's loopback work, so it stays under 1.
        \\
    );
    try out.writeAll("workload\tmode\tconns\tpipeline\ttarget\tachieved\tp50\tp90\tp99\tp99.9\tp99.99\tmax\tsend_lag_p99\tserver_cpu\tcore_idle\n");
    try out.print("{s}\t{s}\t{d}\t{d}\t{d}\t{d:.0}", .{
        if (o.workload == .usr) "usr(skew-assumed)" else @tagName(o.workload),
        if (o.rate != 0) "open" else "closed",
        o.conns,
        if (o.rate != 0) 1 else o.pipeline,
        o.rate,
        achieved,
    });
    for ([_]f64{ 0.5, 0.9, 0.99, 0.999, 0.9999 }) |q| try out.print("\t{d:.1}", .{result.latency.percentile(q)});
    try out.print("\t{d:.1}\t{d:.1}\t{d:.2}\t{d:.2}\n", .{
        us(result.latency.max), result.send_lag.percentile(0.99), result.server_cpu, result.core_idle,
    });
    try std.Io.File.stdout().writeStreamingAll(io, out.buffered());
}

test "requests match YCSB's keys and fit the server's line" {
    const keys = [_]struct { u64, []const u8 }{
        .{ 0, "GET user6284781860667377211\n" },
        .{ 1, "GET user8517097267634966620\n" },
        .{ 2, "GET user1820151046732198393\n" },
        .{ 999_999, "GET user2744965632448235251\n" },
    };
    for (keys) |k| {
        const r: Request(false) = try .init(.GET, .b, k[0]);
        try std.testing.expectEqualStrings(k[1], r.line[0..r.len]);
    }
    // init fails if a line is too long; one with a full 19 digit key is the longest
    for (0..1000) |i| {
        _ = try Request(false).init(.SET, .b, i);
        _ = try Request(true).init(.SET, .b, i);
    }
    const r: Request(false) = try .init(.SET, .usr, 0);
    try std.testing.expectEqualStrings("SET u06284781860667377211 91\n", r.line[0..r.len]);
}

test "zipfian ranks and record frequencies match YCSB" {
    try std.testing.expectEqual(0, zipfRank(0.03));
    try std.testing.expectEqual(1, zipfRank(0.05));
    try std.testing.expectEqual(296, zipfRank(0.25));
    try std.testing.expectEqual(134552, zipfRank(0.5));
    try std.testing.expectEqual(801_320, fnv(0) % (RECORDS + 1));
    try std.testing.expectEqual(216_074, fnv(1) % (RECORDS + 1));

    const gpa = std.testing.allocator;
    const counts = try gpa.alloc(u32, RECORDS);
    defer gpa.free(counts);
    @memset(counts, 0);
    var prng: std.Random.DefaultPrng = .init(0);
    for (0..OPERATIONS) |_| counts[nextRecord(prng.random())] += 1;
    try std.testing.expectApproxEqAbs(0.0378, @as(f64, @floatFromInt(counts[801_320])) / OPERATIONS, 0.0005);
    std.mem.sort(u32, counts, {}, std.sort.desc(u32));
    var hottest: u64 = 0;
    for (counts[0 .. RECORDS / 100]) |n| hottest += n;
    try std.testing.expectApproxEqAbs(0.40, @as(f64, @floatFromInt(hottest)) / OPERATIONS, 0.02);
}

test "histogram percentiles are within 1/1024 of the exact ones" {
    var h: Histogram = .{};
    for (1..100_001) |i| h.record(i * 1000); // 1 us to 100 ms
    for ([_]f64{ 0.5, 0.9, 0.99, 0.999, 0.9999, 1 }) |q| {
        const exact = q * 100_000;
        const got = h.percentile(q);
        try std.testing.expect(got >= exact and got <= exact * (1.0 + 1.0 / 1024.0) + 0.001);
    }
    h.record(std.math.maxInt(u64)); // off the scale: last bucket, exact max
    try std.testing.expectEqual(1, h.counts[h.counts.len - 1]);
    try std.testing.expectEqual(std.math.maxInt(u64), h.max);
}

test "replies are matched in order and checked" {
    var c: Conn = .{ .stream = undefined };
    const get: Request(false) = try .init(.GET, .b, 0);
    const set: Request(false) = try .init(.SET, .b, 0);
    try c.ask(&get, 7);
    try c.ask(&set, 8);
    var text: [8]u8 = undefined;
    // record 0's value, split across two reads
    for (try std.mem.print(&text, "{d}", .{get.want})) |byte| try std.testing.expectEqual(null, try c.take(false, byte));
    try std.testing.expectEqual(7, try c.take(false, '\n'));
    try std.testing.expectEqual(null, try c.take(false, '+'));
    try std.testing.expectEqual(8, try c.take(false, '\n'));
    for ([_]u8{ '!', '-' }) |bad| {
        try c.ask(&set, 9);
        _ = try c.take(false, bad);
        try std.testing.expectError(error.WrongReply, c.take(false, '\n'));
    }
    try std.testing.expectError(error.WrongReply, c.take(false, '\n')); // nothing was asked
}

test "RESP requests are encoded and replies checked" {
    const get: Request(true) = try .init(.GET, .b, 0);
    const set: Request(true) = try .init(.SET, .b, 0);
    const usr: Request(true) = try .init(.SET, .usr, 0);
    var text: [16]u8 = undefined;
    const hit = try std.mem.print(&text, "$3\r\n{d}\r\n", .{get.want});
    try std.testing.expectEqualStrings("*2\r\n$3\r\nGET\r\n$23\r\nuser6284781860667377211\r\n", get.line[0..get.len]);
    try std.testing.expectEqualStrings("*3\r\n$3\r\nSET\r\n$23\r\nuser6284781860667377211\r\n", set.line[0 .. set.len - hit.len]);
    try std.testing.expectEqualStrings(hit, set.line[set.len - hit.len .. set.len]);
    try std.testing.expectEqualStrings("*3\r\n$3\r\nSET\r\n$21\r\nu06284781860667377211\r\n$2\r\n91\r\n", usr.line[0..usr.len]);

    var c: Conn = .{ .stream = undefined };
    const Case = struct { *const Request(true), []const u8, bool };
    for ([_]Case{
        .{ &get, hit, true },
        .{ &set, "+OK\r\n", true },
        .{ &get, "$-1\r\n", false },
        .{ &get, "_\r\n", false },
        .{ &get, "$2\r\n99\r\n", false }, // framed, but not the value: those have 3 digits
        .{ &get, "$2\r\n100\r\n", false },
        .{ &get, "+OK\r\n", false },
        .{ &get, "$3\r\n\r\n", false },
        .{ &set, "-ERR\r\n", false },
        .{ &set, "+OK\n", false },
    }) |case| {
        const request, const reply, const good = case;
        try c.ask(request, 7);
        for (reply[0 .. reply.len - 1]) |byte| try std.testing.expectEqual(null, try c.take(true, byte));
        if (good)
            try std.testing.expectEqual(7, try c.take(true, '\n'))
        else
            try std.testing.expectError(error.WrongReply, c.take(true, '\n'));
    }
}
