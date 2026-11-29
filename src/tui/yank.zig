const std = @import("std");
const Writer = std.Io.Writer;

const Entry = @import("../Entry.zig");
const dedup = @import("../dedup.zig");
const timefmt = @import("../timefmt.zig");
const ui = @import("../ui.zig");

pub fn entry(w: *Writer, e: *const Entry, group: ?dedup.Group) Writer.Error!void {
    try timefmt.stamp(w, e.usec);
    try w.writeByte(' ');
    var l: ui.Line = .{ .w = w, .width = std.math.maxInt(usize), .colored = false };
    try l.text(e.ident);
    if (e.unit.len > 0) {
        try l.text(" (");
        try l.text(e.unit);
        try l.text(")");
    }
    try l.text(": ");
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, e.message, "\r\n"), '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeByte('\n');
        try l.text(std.mem.trimEnd(u8, line, "\r"));
        if (first) if (group) |g| if (g.count > 1) {
            try w.print(" (×{d}, last ", .{g.count});
            try timefmt.clock(w, g.last_usec);
            try w.writeByte(')');
        };
        first = false;
    }
    try w.writeByte('\n');
}

pub fn osc52(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeAll("\x1b]52;c;");
    try std.base64.standard.Encoder.encodeWriter(w, text);
    try w.writeAll("\x07");
}

test entry {
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    const e: Entry = .{ .usec = 0, .ident = "systemd-coredump", .unit = "foo.service", .message = "dumped\x1b core\r\n\n#0 abort\n" };
    try entry(&w, &e, .{ .first = 0, .last_usec = 0, .count = 3, .cat = .none, .key = 0 });
    // The timestamp depends on TZ.
    const out = w.buffered();
    try std.testing.expectEqual(' ', out[19]);
    try std.testing.expectEqualStrings("systemd-coredump (foo.service): dumped  core (×3, last ", out[20..][0..56]);
    try std.testing.expectEqualStrings(")\n\n#0 abort\n", out[out.len - 12 ..]);

    w = .fixed(&buf);
    try entry(&w, &.{ .usec = 0, .ident = "kernel", .message = "x" }, .{ .first = 0, .last_usec = 0, .count = 1, .cat = .none, .key = 0 });
    try std.testing.expectEqualStrings("kernel: x\n", w.buffered()[20..]);
}

test osc52 {
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try osc52(&w, "hi\n");
    try std.testing.expectEqualStrings("\x1b]52;c;aGkK\x07", w.buffered());
}
