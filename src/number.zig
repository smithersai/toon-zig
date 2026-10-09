//! Number formatting: the fewest digits that round-trip, in plain decimal for 1e-6 <= |n| < 1e21
//! and as `d.ddde+XX` outside it. Same digits and thresholds as ECMAScript's Number::toString,
//! which is what the reference implementation prints.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Append a finite, non-zero `f`.
pub fn appendFloat(out: *std.ArrayList(u8), alloc: Allocator, f: f64) Allocator.Error!void {
    var buf: [64]u8 = undefined;
    // Shortest round-trip scientific form: [-]d[.ddd]e<exp>
    const sci = std.fmt.bufPrint(&buf, "{e}", .{@abs(f)}) catch unreachable;
    if (f < 0) try out.append(alloc, '-');
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    const mantissa = sci[0..e_at];
    const exp10 = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    var digits_buf: [32]u8 = undefined;
    var k: usize = 0;
    for (mantissa) |c| if (c != '.') {
        digits_buf[k] = c;
        k += 1;
    };
    const digits = digits_buf[0..k];
    // value = 0.DIGITS x 10^n
    const n: i32 = exp10 + 1;
    const kk: i32 = @intCast(k);
    if (kk <= n and n <= 21) {
        try out.appendSlice(alloc, digits);
        try out.appendNTimes(alloc, '0', @intCast(n - kk));
    } else if (0 < n and n <= 21) {
        try out.appendSlice(alloc, digits[0..@intCast(n)]);
        try out.append(alloc, '.');
        try out.appendSlice(alloc, digits[@intCast(n)..]);
    } else if (-6 < n and n <= 0) {
        try out.appendSlice(alloc, "0.");
        try out.appendNTimes(alloc, '0', @intCast(-n));
        try out.appendSlice(alloc, digits);
    } else {
        const e = n - 1;
        try out.append(alloc, digits[0]);
        if (k > 1) {
            try out.append(alloc, '.');
            try out.appendSlice(alloc, digits[1..]);
        }
        try out.print(alloc, "e{c}{d}", .{ @as(u8, if (e < 0) '-' else '+'), @abs(e) });
    }
}

test "plain decimal inside the canonical range, exponent outside" {
    const cases = [_]struct { f: f64, want: []const u8 }{
        .{ .f = 1e6, .want = "1000000" },
        .{ .f = 1.5, .want = "1.5" },
        .{ .f = 0.1, .want = "0.1" },
        .{ .f = 0.000001, .want = "0.000001" },
        .{ .f = 1e-7, .want = "1e-7" },
        .{ .f = 1.5e-7, .want = "1.5e-7" },
        .{ .f = 1e21, .want = "1e+21" },
        .{ .f = 1.2345e25, .want = "1.2345e+25" },
        .{ .f = 1.2345678901234568e20, .want = "123456789012345680000" },
        .{ .f = -2.5, .want = "-2.5" },
        .{ .f = -1e-9, .want = "-1e-9" },
        .{ .f = 3.14159, .want = "3.14159" },
        .{ .f = 0.30000000000000004, .want = "0.30000000000000004" },
        .{ .f = 5e-324, .want = "5e-324" },
        .{ .f = 1.7976931348623157e308, .want = "1.7976931348623157e+308" },
    };
    for (cases) |c| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try appendFloat(&out, std.testing.allocator, c.f);
        try std.testing.expectEqualStrings(c.want, out.items);
    }
}
