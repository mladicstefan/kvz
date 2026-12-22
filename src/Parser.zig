const meta = @import("std").meta;
const expect = @import("std").testing.expect;
const std = @import("std");
const debug = std.debug.print;

const ParserError = error{
    SyntaxError,
};

/// Accepted lines are shorter than this. The longest useful one, "SET", a 32-byte key and a u64, is 57 bytes.
pub const MAX_LEN = 64;
const Mask = @Int(.unsigned, MAX_LEN);
const MAX_CMD_LEN = 5;

pub const Parser = @This();
query: []const u8,
tokens: [MAX_CMD_LEN][]const u8,
token_count: u8,

pub fn init() @This() {
    return .{ .query = undefined, .tokens = undefined, .token_count = 0 };
}

fn simdGetBitMask(query: []const u8, delimiter: u8) Mask {
    const len = query.len;
    var buf: [MAX_LEN]u8 = @splat(0);
    @memcpy(buf[0..len], query[0..len]);

    const query_vec: @Vector(MAX_LEN, u8) = buf;
    const delim_vec: @Vector(MAX_LEN, u8) = @splat(delimiter);

    const matches: @Vector(MAX_LEN, bool) = query_vec == delim_vec;
    return @bitCast(matches);
}

fn simdTokenize(self: *@This(), delimiter: u8) ParserError!void {
    // len_mask needs one bit past the query, so MAX_LEN itself does not fit
    if (self.query.len >= MAX_LEN) return ParserError.SyntaxError;
    var prev: usize = 0;
    const len_mask: Mask = (@as(Mask, 1) << @intCast(self.query.len));
    //const len_mask: u32 = (1 << x.len);
    // const len_mask = simdGetBitMask(x, '\r');
    var mask = simdGetBitMask(self.query, delimiter);
    mask ^= len_mask;
    const count = @popCount(mask);
    if (count > MAX_CMD_LEN) return ParserError.SyntaxError;
    self.token_count = count;
    for (0..count) |i| {
        const pos = @ctz(mask);
        self.tokens[i] = self.query[prev..pos];
        mask &= mask - 1;
        prev = pos + 1;
    }
}

pub fn parse(self: *@This(), query: []const u8) ParserError!void {
    self.query = query;
    try self.simdTokenize(' ');
}

test "parse" {
    // const tokens: [MAX_CMD_LEN][]const u8 = undefined;
    var p: Parser = init();
    const query: []const u8 = "A bat drew a cat";
    try p.parse(query);
    debug("{any}\n", .{p});
    try std.testing.expectEqualStrings("A", p.tokens[0]);
    try std.testing.expectEqualStrings("bat", p.tokens[1]);
    try std.testing.expectEqualStrings("drew", p.tokens[2]);
    try std.testing.expectEqualStrings("a", p.tokens[3]);
    try std.testing.expectEqualStrings("cat", p.tokens[4]);
}

test "simdTokenize" {
    const query: []const u8 = "A bat drew a cat";

    // const tokens: [MAX_CMD_LEN][]const u8 = undefined;
    var p: Parser = init();
    p.query = query;
    try p.simdTokenize(std.ascii.whitespace[0]);

    try std.testing.expectEqualStrings("A", p.tokens[0]);
    try std.testing.expectEqualStrings("bat", p.tokens[1]);
    try std.testing.expectEqualStrings("drew", p.tokens[2]);
    try std.testing.expectEqualStrings("a", p.tokens[3]);
    try std.testing.expectEqualStrings("cat", p.tokens[4]);
}

test "parse resets token_count between calls" {
    var p: Parser = init();
    try p.parse("SET foo 42");
    try p.parse("GET foo");
    try std.testing.expectEqual(2, p.token_count);
}

test "a line may be 63 bytes long" {
    var p: Parser = init();
    const key: [32]u8 = @splat('k');
    const max = "18446744073709551615";
    try p.parse("SET " ++ key ++ " " ++ max ++ " 12345");
    try std.testing.expectEqual(63, p.query.len);
    try std.testing.expectEqual(4, p.token_count);
    try std.testing.expectEqualStrings(&key, p.tokens[1]);
    try std.testing.expectEqualStrings(max, p.tokens[2]);
    try std.testing.expectEqualStrings("12345", p.tokens[3]);
    try std.testing.expectError(error.SyntaxError, p.parse("SET " ++ key ++ " " ++ max ++ " 123456"));
}

test "parse rejects input that does not fit" {
    var p: Parser = init();
    try p.parse(&@as([MAX_LEN - 1]u8, @splat('x')));
    try std.testing.expectError(error.SyntaxError, p.parse(&@as([MAX_LEN]u8, @splat('x'))));
    try p.parse("1 2 3 4 5");
    try std.testing.expectError(error.SyntaxError, p.parse("1 2 3 4 5 6"));
}
