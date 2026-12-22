const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const addr: std.Io.net.IpAddress = try .parse("127.0.0.1", 25556);
    var sock = try addr.connect(io, .{ .mode = .stream });
    defer sock.close(io);

    const N = 1_000_000;
    var send_buf: [64]u8 = undefined;
    var recv_buf: [4096]u8 = undefined;

    var w = sock.writer(io, &.{});
    var r = sock.reader(io, &recv_buf);
    // every SET reply is 2 bytes; unread replies would block the server, then us
    var drain = try io.concurrent(std.Io.Reader.discardAll, .{ &r.interface, 2 * N });
    defer drain.cancel(io) catch {};

    const start = std.Io.Clock.now(.awake, io);

    for (0..N) |i| {
        const msg = std.mem.print(&send_buf, "SET key{d} val{d}\n", .{ i, i }) catch unreachable;
        try w.interface.writeAll(msg);
    }

    const end = std.Io.Clock.now(.awake, io);
    const elapsed_ns = start.durationTo(end).toNanoseconds();
    const elapsed_s: f64 = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
    const ops_per_sec: f64 = @as(f64, N) / elapsed_s;
    std.debug.print("{d} inserts in {d:.2}s ({d:.0} ops/sec)\n", .{ N, elapsed_s, ops_per_sec });
    try drain.await(io);
}
