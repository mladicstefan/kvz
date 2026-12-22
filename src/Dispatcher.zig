const std = @import("std");
const expect = std.testing.expect;
const expectError = std.testing.expectError;

const Store = @import("Store.zig");
const SwissTable = @import("SwissTable.zig");

const Dispatcher = @This();
const HandlerFn = *const fn (tokens: [][]const u8, store: Store, out: *std.Io.Writer) std.Io.Writer.Error!void;

cmd_table: [16]u8,
handlers: [4]HandlerFn,

const MAX_CMD_LEN = 4;

// The computations of the @Vec masks for all CMD vecs will be done at compile time :)
const GET_VEC: @Vector(MAX_CMD_LEN, u8) = blk: {
    var buf: [MAX_CMD_LEN]u8 = @splat(0); //pad with 0's
    buf[0] = 'g';
    buf[1] = 'e';
    buf[2] = 't';
    break :blk buf;
};

const SET_VEC: @Vector(MAX_CMD_LEN, u8) = blk: {
    var buf: [MAX_CMD_LEN]u8 = @splat(0);
    buf[0] = 's';
    buf[1] = 'e';
    buf[2] = 't';
    break :blk buf;
};

const DEL_VEC: @Vector(MAX_CMD_LEN, u8) = blk: {
    var buf: [MAX_CMD_LEN]u8 = @splat(0);
    buf[0] = 'd';
    buf[1] = 'e';
    buf[2] = 'l';
    break :blk buf;
};

const HANDLERS: [3]HandlerFn = .{ getHandler, putHandler, delHandler };
const MIN_TOKENS: [3]usize = .{ 2, 3, 2 };

fn simdEqlCMDIgnoreCaseVec(a: []const u8, comptime b: @Vector(MAX_CMD_LEN, u8), comptime b_len: u8) bool {
    if (a.len != b_len) return false;
    if (a.len > MAX_CMD_LEN) return false;

    const comptime_mask: @Vector(MAX_CMD_LEN, u8) = @splat(0x20);
    const b_lowered: @Vector(MAX_CMD_LEN, u8) = comptime b | comptime_mask;

    var buf: [MAX_CMD_LEN]u8 = @splat(0);
    @memcpy(buf[0..a.len], a[0..a.len]);
    const vec: @Vector(MAX_CMD_LEN, u8) = buf;

    return @reduce(.And, (vec | comptime_mask) == b_lowered);
}

pub fn dispatch(tokens: [][]const u8, store: Store, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const cmds = comptime .{
        .{ GET_VEC, 3, 0b0001 },
        .{ SET_VEC, 3, 0b0010 },
        .{ DEL_VEC, 3, 0b0100 },
    };

    var match_mask: u4 = 0;
    inline for (cmds) |cmd| {
        if (simdEqlCMDIgnoreCaseVec(tokens[0], cmd[0], cmd[1])) {
            match_mask |= cmd[2];
        }
    }

    if (match_mask == 0) return out.writeAll("!\n");
    const index = @ctz(match_mask);
    if (tokens.len < MIN_TOKENS[index]) return out.writeAll("!\n");
    return HANDLERS[index](tokens, store, out);
}

fn getHandler(tokens: [][]const u8, store: Store, out: *std.Io.Writer) std.Io.Writer.Error!void {
    const val = store.get(tokens[1]) orelse return out.writeAll("-\n");
    try out.print("{d}\n", .{val});
}
fn putHandler(tokens: [][]const u8, store: Store, out: *std.Io.Writer) std.Io.Writer.Error!void {
    if (tokens[1].len > SwissTable.MAX_KEY_LEN) return out.writeAll("!\n");
    const val = std.fmt.parseInt(u64, tokens[2], 10) catch return out.writeAll("!\n");
    store.put(tokens[1], val) catch return out.writeAll("!\n");
    try out.writeAll("+\n");
}
fn delHandler(tokens: [][]const u8, store: Store, out: *std.Io.Writer) std.Io.Writer.Error!void {
    try out.writeAll(if (store.del(tokens[1])) "+\n" else "-\n");
}

test "replies" {
    const store = try SwissTable.init(4, std.testing.allocator, std.testing.io);
    defer @as(*SwissTable, @ptrCast(@alignCast(store.ptr))).deinit();

    const lines = [_][3][]const u8{
        .{ "GET", "a", "" },
        .{ "SET", "a", "18446744073709551615" },
        .{ "GET", "a", "" },
        .{ "SET", "a", "x" },
        .{ "DEL", "a", "" },
        .{ "DEL", "a", "" },
        .{ "NOPE", "a", "" },
    };
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    for (lines) |line| {
        var tokens = line;
        try dispatch(&tokens, store, &out);
    }
    try std.testing.expectEqualStrings("-\n+\n18446744073709551615\n!\n+\n-\n!\n", out.buffered());
}

test "dispatch rejects missing arguments" {
    var buf: [6]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var tokens = [_][]const u8{ "SET", "foo" };
    try dispatch(&tokens, undefined, &out);
    tokens[0] = "GET";
    try dispatch(tokens[0..1], undefined, &out);
    tokens[0] = "DEL";
    try dispatch(tokens[0..1], undefined, &out);
    try std.testing.expectEqualStrings("!\n!\n!\n", out.buffered());
}
