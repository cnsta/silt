const std = @import("std");
const ascii = std.ascii;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Cache = @import("../cache.zig");
const Entry = @import("../Entry.zig");
const Journal = @import("../Journal.zig");
const Model = @import("../Model.zig");
const Progress = @import("../Progress.zig");
const dedup = @import("../dedup.zig");
const pstore = @import("../pstore.zig");
const classify = @import("../classify.zig");
const ui = @import("../ui.zig");
const Term = @import("Term.zig");
const keys = @import("keys.zig");
const yank = @import("yank.zig");

const color = ui.color;
const Key = keys.Key;
const App = @This();

pub const View = enum { summary, notable, last, all };

const Mode = enum { main, detail, boots, help };

const Cursor = struct { sel: usize = 0, top: usize = 0 };

const Context = struct {
    entries: []const Entry = &.{},
    cats: []const ui.Category = &.{},
    at_head: bool = true,
    at_tail: bool = true,
};

/// Entries read on each side of the one the context window is opened at.
const context_span = 1000;

const priority_names = [_][]const u8{ "emerg", "alert", "crit", "err", "warning", "notice", "info", "debug" };

gpa: Allocator,
term: Term,
journal: Journal,
cache: ?Cache,
boots: []const Journal.Boot,
model: Model,
options: Model.Options,
store: pstore.Status,
frame: Writer.Allocating,

mode: Mode = .main,
view: View = .summary,
cursors: std.EnumArray(View, Cursor) = .initFill(.{}),
search: std.ArrayList(u8) = .empty,
typing: bool = false,
/// The group views list only what is new in this boot.
only_new: bool = false,
/// Indices into the current view's items that match `search` and `only_new`.
visible: std.ArrayList(u32) = .empty,
marks: std.EnumArray(View, std.DynamicBitSetUnmanaged) = .initFill(.{}),
anchor: ?usize = null,
/// `center` indexes the model's entries, `top` the context window. The context
/// shows only the center entry's unit (`Journal.Source.of`) unless `all`.
detail: struct { center: usize = 0, top: usize = 0, group: ?dedup.Group = null, all: bool = false } = .{},
/// The entries around the detail view's one, read from the journal on demand
/// (the model holds only a fraction of the boot).
context: Context = .{},
context_arena: std.heap.ArenaAllocator,
picker: Cursor = .{},
/// The key list (`?`): the mode it returns to and its scroll offset.
help: struct { back: Mode = .main, top: usize = 0 } = .{},
/// One-shot footer message, e.g. a failed boot load. Cleared by the next key or
/// after `status_ms`.
status: []const u8 = "",
status_buf: [64]u8 = undefined,
size: Term.Size = .{ .rows = 24, .cols = 80 },

pub fn init(gpa: Allocator, term: Term, journal: Journal, cache: ?Cache, boots: []const Journal.Boot, model: Model, options: Model.Options, store: pstore.Status) App {
    return .{
        .gpa = gpa,
        .term = term,
        .journal = journal,
        .cache = cache,
        .boots = boots,
        .model = model,
        .options = options,
        .store = store,
        .frame = .init(gpa),
        .context_arena = .init(gpa),
    };
}

pub fn deinit(self: *App) void {
    self.search.deinit(self.gpa);
    self.visible.deinit(self.gpa);
    for (&self.marks.values) |*m| m.deinit(self.gpa);
    self.frame.deinit();
    self.context_arena.deinit();
    self.model.deinit();
}

const status_ms = 3000;

pub fn run(self: *App) !void {
    try self.refilter();
    var drawn: ?Term.Size = null;
    var buf: [64]u8 = undefined;
    // When the current `status` appeared.
    var status_since: ?i64 = null;
    while (true) {
        self.size = self.term.size();
        if (drawn == null or !std.meta.eql(drawn.?, self.size)) {
            try self.draw();
            drawn = self.size;
        }
        const input = try self.term.read(&buf, 200);
        if (input.len == 0) {
            if (status_since) |t| if (Progress.now() - t >= status_ms) {
                self.status = "";
                status_since = null;
                drawn = null;
            };
            continue;
        }
        var it: keys.Iterator = .{ .buf = input };
        while (it.next()) |k| {
            if (try self.handle(k)) return;
        }
        status_since = if (self.status.len > 0) Progress.now() else null;
        drawn = null;
    }
}

// Items of the list views.

fn itemCount(self: *const App, view: View) usize {
    const m = &self.model;
    return switch (view) {
        .summary => 0,
        .notable => m.notable.len,
        .all => m.all.len,
        .last => m.entries.len - m.tail,
    };
}

/// The entry an item points at (a group's first occurrence).
fn itemEntry(self: *const App, view: View, i: usize) usize {
    const m = &self.model;
    return switch (view) {
        .summary => unreachable,
        .notable => m.notable[i].first,
        .all => m.all[i].first,
        .last => m.tail + i,
    };
}

fn itemGroup(self: *const App, view: View, i: usize) ?dedup.Group {
    return switch (view) {
        .notable => self.model.notable[i],
        .all => self.model.all[i],
        .summary, .last => null,
    };
}

fn matches(self: *const App, view: View, i: usize) bool {
    if (self.only_new) {
        if (self.itemGroup(view, i)) |g| if (!g.new) return false;
        if (view == .last and !self.model.tail_new[i]) return false;
    }
    const q = self.search.items;
    if (q.len == 0) return true;
    const idx = self.itemEntry(view, i);
    const e = &self.model.entries[idx];
    return ascii.findIgnoreCase(e.message, q) != null or
        ascii.findIgnoreCase(e.ident, q) != null or
        ascii.findIgnoreCase(e.unit, q) != null or
        ascii.findIgnoreCase(self.model.cats[idx].label(), q) != null;
}

fn refilter(self: *App) !void {
    const marks = self.marks.getPtr(self.view);
    if (marks.bit_length != self.itemCount(self.view)) try marks.resize(self.gpa, self.itemCount(self.view), false);
    self.visible.clearRetainingCapacity();
    for (0..self.itemCount(self.view)) |i| {
        if (self.matches(self.view, i)) try self.visible.append(self.gpa, @intCast(i));
    }
    const cur = self.cursors.getPtr(self.view);
    cur.sel = @min(cur.sel, self.visible.items.len -| 1);
}

// Input.

/// True to quit.
fn handle(self: *App, k: Key) !bool {
    if (k == .ctrl_c) return true;
    self.status = "";
    switch (self.mode) {
        .main => return self.handleMain(k),
        .detail => self.handleDetail(k),
        .boots => try self.handleBoots(k),
        .help => self.handleHelp(k),
    }
    return false;
}

fn handleMain(self: *App, k: Key) !bool {
    if (self.typing) {
        switch (k) {
            .enter => self.typing = false,
            .esc => {
                self.typing = false;
                self.search.clearRetainingCapacity();
            },
            // A whole codepoint, not its last byte.
            .backspace => while (self.search.pop()) |b| {
                if (b & 0xc0 != 0x80) break;
            },
            .ctrl_u => self.search.clearRetainingCapacity(),
            .char => |c| if (c >= 0x20) try self.search.append(self.gpa, c),
            else => {},
        }
        try self.refilter();
        return false;
    }

    const page = self.listRows();
    const extends = switch (k) {
        .shift_up, .shift_down => true,
        .char => |c| c == 'x',
        else => false,
    };
    if (!extends) self.commitRange();
    switch (k) {
        .char => |c| switch (c) {
            'q' => return true,
            ' ' => if (self.cursorItem()) |i| self.marks.getPtr(self.view).toggle(i),
            'x' => if (self.anchor == null) self.extend(0) else self.extend(1),
            'y' => try self.yankSelection(),
            '1'...'4' => try self.setView(@fromBackingInt(@intCast(c - '1'))),
            'l' => try self.cycleView(1),
            'h' => try self.cycleView(-1),
            'j' => self.move(1),
            'k' => self.move(-1),
            'g' => self.move(-std.math.maxInt(i32)),
            'G' => self.move(std.math.maxInt(i32)),
            '/' => {
                if (self.view == .summary) try self.setView(.notable);
                self.typing = true;
            },
            'b' => self.openPicker(),
            '?' => self.openHelp(),
            '+' => {
                if (self.model.compared == 0) {
                    self.status = "no earlier boots to compare with";
                } else {
                    self.only_new = !self.only_new;
                    // Summary has no list to filter.
                    if (self.only_new and self.view == .summary) self.view = .notable;
                    try self.refilter();
                }
            },
            'n' => {
                // The footer's `n noise` shows the state.
                self.options.keep_noise = !self.options.keep_noise;
                if (!self.reload(Model.bootIndex(self.boots.len, self.model.offset).?)) {
                    self.options.keep_noise = !self.options.keep_noise;
                }
            },
            else => {},
        },
        .tab, .right => try self.cycleView(1),
        .backtab, .left => try self.cycleView(-1),
        .down => self.move(1),
        .up => self.move(-1),
        .shift_down => self.extend(1),
        .shift_up => self.extend(-1),
        .page_down => self.move(@intCast(page)),
        .page_up => self.move(-@as(i32, @intCast(page))),
        .ctrl_d => self.move(@intCast(page / 2)),
        .ctrl_u => self.move(-@as(i32, @intCast(page / 2))),
        .home => self.move(-std.math.maxInt(i32)),
        .end => self.move(std.math.maxInt(i32)),
        .enter => self.openDetail(),
        .esc => if (self.marks.get(self.view).count() > 0) {
            self.marks.getPtr(self.view).unsetAll();
        } else {
            self.search.clearRetainingCapacity();
            try self.refilter();
        },
        else => {},
    }
    return false;
}

fn handleDetail(self: *App, k: Key) void {
    const page: i64 = @intCast(self.contextRows());
    const delta: i64 = switch (k) {
        .esc, .enter, .backspace => {
            self.mode = .main;
            return;
        },
        .char => |c| switch (c) {
            'q', 'h' => {
                self.mode = .main;
                return;
            },
            'j' => 1,
            'k' => -1,
            'g' => return self.jumpContext(.head),
            'G' => return self.jumpContext(.tail),
            'y' => return self.copy(&.{self.detail.center}, &.{self.detail.group}),
            'u' => return self.toggleSource(),
            '?' => return self.openHelp(),
            else => return,
        },
        .left => {
            self.mode = .main;
            return;
        },
        .down => 1,
        .up => -1,
        .page_down, .ctrl_d => page,
        .page_up, .ctrl_u => -page,
        .home => return self.jumpContext(.head),
        .end => return self.jumpContext(.tail),
        else => return,
    };
    self.scrollContext(delta) catch |err| self.contextFailed(err);
}

/// Scrolls the context, reading further entries when it runs past the window.
fn scrollContext(self: *App, delta: i64) !void {
    const rows = self.contextRows();
    var top: i64 = @as(i64, @intCast(self.detail.top)) + delta;
    const past_head = top < 0 and !self.context.at_head;
    const past_tail = top + @as(i64, @intCast(rows)) > @as(i64, @intCast(self.context.entries.len)) and !self.context.at_tail;
    if ((past_head or past_tail) and self.context.entries.len > 0) {
        // Reopen the window around the current top entry; `context_span`
        // exceeds a page, so one reload covers the step.
        const anchor = try self.gpa.dupeSentinel(u8, self.context.entries[self.detail.top].cursor, 0);
        defer self.gpa.free(anchor);
        const focus = try self.loadContext(.{ .cursor = anchor });
        top = @as(i64, @intCast(focus)) + delta;
    }
    const max: i64 = @intCast(self.context.entries.len -| rows);
    self.detail.top = @intCast(std.math.clamp(top, 0, max));
}

/// Switches the context between the entry's unit and the whole boot, centered
/// on the entry again.
fn toggleSource(self: *App) void {
    if (self.centerSource() == .all) {
        self.status = "no unit to narrow to";
        return;
    }
    self.detail.all = !self.detail.all;
    self.centerContext();
}

fn centerSource(self: *const App) Journal.Source {
    return Journal.Source.of(&self.model.entries[self.detail.center]);
}

fn centerContext(self: *App) void {
    const focus = self.loadContext(.{ .cursor = self.model.entries[self.detail.center].cursor }) catch |err| return self.contextFailed(err);
    self.detail.top = focus -| self.contextRows() / 3;
}

fn jumpContext(self: *App, pos: Journal.Position) void {
    _ = self.loadContext(pos) catch |err| return self.contextFailed(err);
    self.detail.top = if (pos == .tail) self.context.entries.len -| self.contextRows() else 0;
}

/// Replaces the context window with one around `pos`. Returns the index of
/// `pos`'s entry in it.
fn loadContext(self: *App, pos: Journal.Position) !usize {
    _ = self.context_arena.reset(.retain_capacity);
    self.context = .{};
    const a = self.context_arena.allocator();
    const source: Journal.Source = if (self.detail.all) .all else self.centerSource();
    const w = try self.journal.around(a, self.model.boot.id, source, pos, context_span);
    const cats = try a.alloc(ui.Category, w.entries.len);
    for (w.entries, cats) |*e, *cat| cat.* = Model.categorize(e, self.options.keep_noise);
    self.context = .{ .entries = w.entries, .cats = cats, .at_head = w.at_head, .at_tail = w.at_tail };
    return w.focus;
}

fn contextFailed(self: *App, err: anyerror) void {
    self.mode = .main;
    self.status = @errorName(err);
}

fn handleBoots(self: *App, k: Key) !void {
    const n = self.boots.len;
    switch (k) {
        .esc, .left => self.mode = .main,
        .char => |c| switch (c) {
            'q', 'b', 'h' => self.mode = .main,
            'j' => self.picker.sel = @min(self.picker.sel + 1, n - 1),
            'k' => self.picker.sel -|= 1,
            'g' => self.picker.sel = 0,
            'G' => self.picker.sel = n - 1,
            '?' => self.openHelp(),
            else => {},
        },
        .down => self.picker.sel = @min(self.picker.sel + 1, n - 1),
        .up => self.picker.sel -|= 1,
        .home => self.picker.sel = 0,
        .end => self.picker.sel = n - 1,
        .enter => {
            self.mode = .main;
            _ = self.reload(n - 1 - self.picker.sel);
        },
        else => {},
    }
}

fn openHelp(self: *App) void {
    self.help = .{ .back = self.mode };
    self.mode = .help;
}

fn handleHelp(self: *App, k: Key) void {
    const page = self.bodyEnd() -| 1;
    switch (k) {
        .esc, .left, .enter, .backspace => self.mode = self.help.back,
        .char => |c| switch (c) {
            'q', 'h', '?' => self.mode = self.help.back,
            'j' => self.help.top += 1,
            'k' => self.help.top -|= 1,
            'g' => self.help.top = 0,
            'G' => self.help.top = help_lines.len,
            else => {},
        },
        .down => self.help.top += 1,
        .up => self.help.top -|= 1,
        .page_down, .ctrl_d => self.help.top += page,
        .page_up, .ctrl_u => self.help.top -|= page,
        .home => self.help.top = 0,
        .end => self.help.top = help_lines.len,
        else => {},
    }
    // drawHelp clamps it to the terminal; this keeps `k` from first undoing
    // the overshoot.
    self.help.top = @min(self.help.top, help_lines.len -| page);
}

fn setView(self: *App, view: View) !void {
    self.view = view;
    try self.refilter();
}

fn cycleView(self: *App, delta: i32) !void {
    const n: i32 = @intCast(std.enums.values(View).len);
    try self.setView(@fromBackingInt(@intCast(@mod(@as(i32, @backingInt(self.view)) + delta, n))));
}

fn move(self: *App, delta: i32) void {
    if (self.view == .summary) return;
    const cur = self.cursors.getPtr(self.view);
    const len: i64 = @intCast(self.visible.items.len);
    if (len == 0) return;
    cur.sel = @intCast(std.math.clamp(@as(i64, @intCast(cur.sel)) + delta, 0, len - 1));
}

/// Moves the cursor, extending the `x`/Shift range (started at the cursor).
fn extend(self: *App, delta: i32) void {
    if (self.view == .summary or self.visible.items.len == 0) return;
    if (self.anchor == null) self.anchor = self.cursors.get(self.view).sel;
    self.move(delta);
}

/// Turns the `x`/Shift range into marks.
fn commitRange(self: *App) void {
    const anchor = self.anchor orelse return;
    self.anchor = null;
    const sel = self.cursors.get(self.view).sel;
    const marks = self.marks.getPtr(self.view);
    for (self.visible.items[@min(anchor, sel) .. @max(anchor, sel) + 1]) |i| marks.set(i);
}

/// The item under the cursor.
fn cursorItem(self: *const App) ?u32 {
    if (self.view == .summary or self.visible.items.len == 0) return null;
    return self.visible.items[self.cursors.get(self.view).sel];
}

/// Whether row `idx` of `visible` is selected.
fn selected(self: *const App, idx: usize) bool {
    if (self.anchor) |a| {
        const sel = self.cursors.get(self.view).sel;
        if (idx >= @min(a, sel) and idx <= @max(a, sel)) return true;
    }
    return self.marks.get(self.view).isSet(self.visible.items[idx]);
}

/// Marks plus the unmarked part of the range.
fn selectionCount(self: *const App) usize {
    const marks = self.marks.get(self.view);
    var n = marks.count();
    if (self.anchor) |a| {
        const sel = self.cursors.get(self.view).sel;
        for (self.visible.items[@min(a, sel) .. @max(a, sel) + 1]) |i| n += @intFromBool(!marks.isSet(i));
    }
    return n;
}

/// Yanks the marked items, or the one under the cursor, and unmarks them.
fn yankSelection(self: *App) !void {
    const marks = self.marks.getPtr(self.view);
    var items: std.ArrayList(u32) = .empty;
    defer items.deinit(self.gpa);
    var it = marks.iterator(.{});
    while (it.next()) |i| try items.append(self.gpa, @intCast(i));
    if (items.items.len == 0) try items.append(self.gpa, self.cursorItem() orelse return);
    const entries = try self.gpa.alloc(usize, items.items.len);
    defer self.gpa.free(entries);
    const groups = try self.gpa.alloc(?dedup.Group, items.items.len);
    defer self.gpa.free(groups);
    for (items.items, entries, groups) |i, *e, *g| {
        e.* = self.itemEntry(self.view, i);
        g.* = self.itemGroup(self.view, i);
    }
    self.copy(entries, groups);
    marks.unsetAll();
}

/// Puts model entries (with their groups, if any) on the clipboard.
fn copy(self: *App, entries: []const usize, groups: []const ?dedup.Group) void {
    var text: Writer.Allocating = .init(self.gpa);
    defer text.deinit();
    var seq: Writer.Allocating = .init(self.gpa);
    defer seq.deinit();
    for (entries, groups) |e, g| yank.entry(&text.writer, &self.model.entries[e], g) catch return self.oom();
    yank.osc52(&seq.writer, text.written()) catch return self.oom();
    self.term.write(seq.written());
    self.status = std.fmt.bufPrint(&self.status_buf, "yanked {d} {s}", .{ entries.len, if (entries.len == 1) "entry" else "entries" }) catch unreachable;
}

fn oom(self: *App) void {
    self.status = "out of memory";
}

fn openDetail(self: *App) void {
    if (self.view == .summary or self.visible.items.len == 0) return;
    const i = self.visible.items[self.cursors.get(self.view).sel];
    self.detail = .{ .center = self.itemEntry(self.view, i), .group = self.itemGroup(self.view, i) };
    self.mode = .detail;
    self.centerContext();
}

fn openPicker(self: *App) void {
    const loaded = Model.bootIndex(self.boots.len, self.model.offset) orelse 0;
    self.picker = .{ .sel = self.boots.len - 1 - loaded };
    self.mode = .boots;
}

/// False if the boot couldn't be loaded: the old one stays and `status` says why.
fn reload(self: *App, index: usize) bool {
    var progress: Progress = .init(.{ .ctx = self, .show = showFooter });
    defer progress.finish();
    const m = Model.load(self.gpa, self.journal, self.cache, &progress, self.boots, index, self.options) catch |err| {
        self.status = @errorName(err);
        return false;
    };
    self.model.deinit();
    self.model = m;
    self.cursors = .initFill(.{});
    self.anchor = null;
    for (&self.marks.values) |*marks| marks.unsetAll();
    if (m.compared == 0) self.only_new = false;
    self.refilter() catch {};
    return true;
}

fn toggleHint(l: *ui.Line, hint: []const u8, on: bool) !void {
    if (on) try l.fg(color.yellow);
    try l.text(hint);
    if (on) try l.fg(color.base01);
}

/// The loading spinner, over the footer until the next frame.
fn showFooter(ctx: *anyopaque, line: []const u8) void {
    const self: *App = @ptrCast(@alignCast(ctx));
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[0m\x1b[K {s}", .{ self.size.rows, line }) catch return;
    self.term.write(s);
}

// Drawing.

/// Two rows of keys, one in a very short terminal.
fn footerRows(self: *const App) usize {
    return if (self.size.rows >= 8) 2 else 1;
}

/// Where the footer starts.
fn bodyEnd(self: *const App) usize {
    return self.size.rows -| self.footerRows();
}

/// Below the header and the tab bar.
fn listRows(self: *const App) usize {
    return self.bodyEnd() -| 2;
}

fn screenRows(self: *App, first: usize, end: usize) ui.Rows {
    return .{
        .w = &self.frame.writer,
        .width = self.size.cols,
        .colored = true,
        .screen = .{ .row = first, .end = @min(end, self.size.rows) },
    };
}

fn draw(self: *App) !void {
    self.frame.clearRetainingCapacity();
    const w = &self.frame.writer;
    try w.writeAll("\x1b[?2026h");
    try self.drawHeader();
    switch (self.mode) {
        .main => try self.drawMain(),
        .detail => try self.drawDetail(),
        .boots => try self.drawBoots(),
        .help => try self.drawHelp(),
    }
    try self.drawFooter();
    try w.writeAll("\x1b[?2026l");
    self.term.write(self.frame.written());
}

fn drawHeader(self: *App) !void {
    const m = &self.model;
    var rows = self.screenRows(0, 1);
    const l = (try rows.next()) orelse return;
    try l.bg(color.base02);
    try l.fg(color.blue);
    try l.bold();
    try l.text(" silt ");
    try l.reset();
    try l.fg(color.base1);
    try l.print(" boot {d} · ", .{m.offset});
    try l.range(m.boot.first, m.boot.last);

    const kind = m.end.kind;
    const label = kind.label();
    // "● " + label + " " in columns ("●" is one).
    const badge = label.len + 3;
    try l.padTo(self.size.cols -| badge);
    try l.fg(color.end(kind));
    try l.bold();
    try l.text("● ");
    try l.text(label);
    try l.fill();
    try rows.close();
}

fn drawMain(self: *App) !void {
    try self.drawTabs();
    switch (self.view) {
        .summary => {
            var rows = self.screenRows(2, self.bodyEnd());
            try ui.summary(&rows, &self.model, self.store, true);
            while (try rows.next()) |_| {}
            try rows.close();
        },
        else => try self.drawList(),
    }
}

fn drawTabs(self: *App) !void {
    var rows = self.screenRows(1, 2);
    const l = (try rows.next()) orelse return;
    const m = &self.model;
    var worst: ui.Category = .none;
    for (m.notable) |g| worst = @fromBackingInt(@intCast(@min(@backingInt(worst), @backingInt(g.cat))));
    for (std.enums.values(View)) |view| {
        const active = view == self.view;
        try l.text(" ");
        if (active) {
            try l.bg(color.base1);
            try l.fg(color.base03);
            try l.bold();
        } else {
            try l.fg(color.base0);
        }
        try l.text(" ");
        try l.text(switch (view) {
            .summary => "Summary",
            .notable => "Notable",
            .last => "Last 60s",
            .all => "All",
        });
        if (view != .summary) {
            if (!active and view == .notable and worst != .none) try l.fg(color.of(worst));
            try l.print(" {d}", .{self.itemCount(view)});
            if (view == .notable and m.new_notable > 0) {
                if (!active) try l.fg(color.new);
                try l.print(" +{d}", .{m.new_notable});
            }
        }
        try l.text(" ");
        l.background = null;
        try l.reset();
    }
    if (self.only_new) {
        try l.text("   ");
        try l.fg(color.new);
        try l.text("+ new only");
    }
    if (self.search.items.len > 0 and !self.typing) {
        try l.text("   ");
        try l.fg(color.yellow);
        try l.print("filter: {s}", .{self.search.items});
    }
    if (self.view != .summary and self.visible.items.len > 0) {
        var buf: [32]u8 = undefined;
        const pos = std.fmt.bufPrint(&buf, "{d}/{d} ", .{ self.cursors.get(self.view).sel + 1, self.visible.items.len }) catch unreachable;
        // Only if the tabs leave room for it.
        if (l.used + 1 + pos.len <= self.size.cols) {
            try l.padTo(self.size.cols - pos.len);
            try l.fg(color.base01);
            try l.text(pos);
        }
    }
    try rows.close();
}

fn drawList(self: *App) !void {
    const avail = self.listRows();
    const cur = self.cursors.getPtr(self.view);
    const len = self.visible.items.len;
    if (cur.sel < cur.top) cur.top = cur.sel;
    if (cur.sel >= cur.top + avail) cur.top = cur.sel + 1 - avail;
    cur.top = @min(cur.top, len -| avail);

    var rows = self.screenRows(2, self.bodyEnd());
    if (len == 0) {
        _ = try rows.next();
        const l = (try rows.next()) orelse return;
        try l.text("  ");
        if (self.search.items.len > 0) {
            try l.fg(color.base0);
            try l.print("no matches for \"{s}\"", .{self.search.items});
        } else if (self.only_new and self.itemCount(self.view) > 0) {
            try l.fg(color.green);
            try l.text(if (self.view == .last) "nothing new in the last 60 s" else "nothing new in this boot");
        } else {
            try l.fg(color.green);
            try l.text(if (self.view == .notable) "nothing notable in this boot" else "nothing here");
        }
    }
    for (0..avail) |r| {
        const l = (try rows.next()) orelse break;
        const idx = cur.top + r;
        if (idx >= len) continue;
        const i = self.visible.items[idx];
        if (idx == cur.sel) try l.bg(color.base02);
        l.marked = self.selected(idx);
        if (self.itemGroup(self.view, i)) |g| {
            try ui.groupRow(l, &self.model, g);
        } else {
            const e = self.itemEntry(self.view, i);
            try ui.entryRow(l, &self.model.entries[e], self.model.cats[e]);
        }
        if (idx == cur.sel) try l.fill();
    }
    try rows.close();
}

fn contextRows(self: *const App) usize {
    // The header, the message, its info line, a blank line and "context".
    return self.bodyEnd() -| (5 + self.messageLines());
}

/// The detail view shows at most this much of a message.
const max_message_lines = 8;

fn messageWrap(self: *const App) ui.Wrap {
    return .{ .rest = self.model.entries[self.detail.center].message, .cols = self.size.cols -| 4 };
}

fn messageLines(self: *const App) usize {
    var wrap = self.messageWrap();
    var n: usize = 0;
    while (n < max_message_lines and wrap.next() != null) n += 1;
    return @max(n, 1);
}

fn drawDetail(self: *App) !void {
    const m = &self.model;
    const e = &m.entries[self.detail.center];
    const cat = m.cats[self.detail.center];
    const prio = classify.priority(e);
    var rows = self.screenRows(1, self.bodyEnd());

    // The full message, wrapped.
    var wrap = self.messageWrap();
    for (0..self.messageLines()) |_| {
        const l = (try rows.next()) orelse return;
        try l.text("  ");
        try l.fg(color.priority(prio));
        try l.bold();
        try l.text(wrap.next() orelse "");
    }

    var l = (try rows.next()) orelse return;
    try l.text("  ");
    try l.fg(color.base01);
    try l.date(e.usec);
    try l.text(" ");
    try l.clock(e.usec);
    try l.text(" · ");
    try l.fg(color.base0);
    try l.text(e.ident);
    if (e.unit.len > 0) {
        try l.fg(color.base01);
        try l.print(" ({s})", .{e.unit});
    }
    try l.fg(color.base01);
    try l.print(" · {s}", .{priority_names[prio]});
    if (prio != e.priority) try l.print(" (logged {s})", .{priority_names[e.priority]});
    if (cat != .none) {
        try l.text(" · ");
        try l.fg(color.of(cat));
        try l.text(cat.label());
    }
    if (self.detail.group) |g| if (g.count > 1) {
        try l.fg(color.yellow);
        try l.print(" · ×{d}, last at ", .{g.count});
        try l.clock(g.last_usec);
    };

    _ = try rows.next();
    l = (try rows.next()) orelse return;
    try l.text("  ");
    try l.fg(color.base01);
    try l.text("context · ");
    try l.fg(color.base0);
    try l.text(if (self.detail.all) "all" else self.centerSource().label());

    // The window's length is fixed between reads, the terminal's isn't.
    const ctx = &self.context;
    const top = @min(self.detail.top, ctx.entries.len -| self.contextRows());
    self.detail.top = top;
    for (ctx.entries[top..], ctx.cats[top..]) |*ce, ce_cat| {
        l = (try rows.next()) orelse break;
        const here = std.mem.eql(u8, ce.cursor, e.cursor);
        if (here) try l.bg(color.base02);
        try ui.entryRow(l, ce, ce_cat);
        if (here) try l.fill();
    }
    while (try rows.next()) |_| {}
    try rows.close();
}

fn drawBoots(self: *App) !void {
    var rows = self.screenRows(1, self.bodyEnd());
    var l = (try rows.next()) orelse return;
    try l.text("  ");
    try l.fg(color.base1);
    try l.bold();
    try l.text("boots");
    try l.reset();
    try l.fg(color.base01);
    try l.text("  newest first; unclean = no \"Journal stopped\" at the end");

    const avail = self.bodyEnd() -| 2;
    const p = &self.picker;
    if (p.sel < p.top) p.top = p.sel;
    if (p.sel >= p.top + avail) p.top = p.sel + 1 - avail;
    const n = self.boots.len;
    const loaded = Model.bootIndex(n, self.model.offset);
    for (p.top..n) |row| {
        l = (try rows.next()) orelse break;
        const index = n - 1 - row;
        const boot = &self.boots[index];
        if (row == p.sel) try l.bg(color.base02);
        try l.fg(color.blue);
        try l.text(if (loaded == index) " ● " else "   ");
        try l.fg(color.base1);
        var num: [16]u8 = undefined;
        try l.print("{s: >4}  ", .{std.fmt.bufPrint(&num, "{d}", .{-@as(i64, @intCast(row))}) catch "?"});
        try l.date(boot.first);
        try l.text("  ");
        try l.fg(color.base0);
        const start = l.used;
        try l.span(boot.last -| boot.first);
        try l.padTo(start + 9);
        if (index == n - 1) {
            try l.fg(color.end(.running));
            try l.text("running");
        } else if (boot.clean) {
            try l.fg(color.end(.shutdown));
            try l.text("clean");
        } else {
            try l.fg(color.red);
            try l.bold();
            try l.text("unclean");
        }
        if (row == p.sel) try l.fill();
    }
    while (try rows.next()) |_| {}
    try rows.close();
}

const detail_hints_unit = detailHints("all units");
const detail_hints_all = detailHints("unit only");

fn detailHints(comptime u: []const u8) [5]Hint {
    return .{ .{ .key = "esc", .tag = "back" }, .{ .key = "↑↓", .tag = "scroll" }, .{ .key = "u", .tag = u }, .{ .key = "y", .tag = "yank" }, .{ .key = "g/G", .tag = "start/end" } };
}

/// Every key, for `?`: a heading where `keys` is empty.
const help_lines = [_]struct { keys: []const u8, does: []const u8 }{
    .{ .keys = "", .does = "Lists" },
    .{ .keys = "↑↓ j k", .does = "move" },
    .{ .keys = "PgUp PgDn", .does = "page" },
    .{ .keys = "^d ^u", .does = "half a page" },
    .{ .keys = "g G Home End", .does = "first / last" },
    .{ .keys = "↹ ⇧↹ ←→ h l", .does = "next / previous view" },
    .{ .keys = "1–4", .does = "Summary, Notable, Last 60s, All" },
    .{ .keys = "⌅", .does = "details, with its unit's lines around it" },
    .{ .keys = "/", .does = "search (⌅ keeps it, esc clears it, ^u erases)" },
    .{ .keys = "+", .does = "only what is new in this boot" },
    .{ .keys = "n", .does = "show the noise too" },
    .{ .keys = "b", .does = "open another boot" },
    .{ .keys = "q ^c", .does = "quit" },
    .{ .keys = "", .does = "" },
    .{ .keys = "", .does = "Selection" },
    .{ .keys = "x", .does = "select, extending down" },
    .{ .keys = "⇧↑ ⇧↓", .does = "select a range" },
    .{ .keys = "space", .does = "mark or unmark a line" },
    .{ .keys = "y", .does = "copy the selection, or the line, to the clipboard" },
    .{ .keys = "esc", .does = "clear the selection, then the search" },
    .{ .keys = "", .does = "" },
    .{ .keys = "", .does = "Details" },
    .{ .keys = "↑↓ j k", .does = "scroll" },
    .{ .keys = "PgUp PgDn ^d ^u", .does = "page" },
    .{ .keys = "g G Home End", .does = "start / end of the boot" },
    .{ .keys = "u", .does = "context: the entry's unit or the whole boot" },
    .{ .keys = "y", .does = "copy the entry" },
    .{ .keys = "esc q h ← ⌅ ⌫", .does = "back" },
    .{ .keys = "", .does = "" },
    .{ .keys = "", .does = "Boots" },
    .{ .keys = "↑↓ j k g G", .does = "move" },
    .{ .keys = "⌅", .does = "open" },
    .{ .keys = "esc q b h ←", .does = "back" },
};

fn drawHelp(self: *App) !void {
    const end = self.bodyEnd();
    const top = @min(self.help.top, help_lines.len -| (end -| 1));
    var rows = self.screenRows(1, end);
    for (help_lines[top..]) |h| {
        const l = (try rows.next()) orelse break;
        if (h.keys.len == 0) {
            try l.text("  ");
            try l.fg(color.base1);
            try l.bold();
            try l.text(h.does);
            continue;
        }
        try l.text("    ");
        try l.fg(color.yellow);
        try l.text(h.keys);
        try l.padTo(22);
        try l.fg(color.base0);
        try l.text(h.does);
    }
    while (try rows.next()) |_| {}
    try rows.close();
}

/// A footer shortcut: `key` in reverse video, then what it does (yellow while
/// `on`).
const Hint = struct { key: []const u8, tag: []const u8, on: bool = false };

fn drawFooter(self: *App) !void {
    const n_rows = self.footerRows();
    var rows = self.screenRows(self.bodyEnd(), self.size.rows);
    const n_selected = if (self.mode == .main) self.selectionCount() else 0;
    const main_hints = [_]Hint{
        .{ .key = "q", .tag = "quit" },
        .{ .key = "↹", .tag = "views" },
        .{ .key = "⌅", .tag = "details" },
        .{ .key = "?", .tag = "keys" },
        .{ .key = "/", .tag = "search" },
        .{ .key = "n", .tag = "noise", .on = self.options.keep_noise },
        .{ .key = "b", .tag = "boots" },
        .{ .key = "+", .tag = "new only", .on = self.only_new },
        .{ .key = "y", .tag = "yank" },
        .{ .key = "x", .tag = "select" },
    };
    const hints: []const Hint = if (self.typing)
        &.{ .{ .key = "⌅", .tag = "keep" }, .{ .key = "esc", .tag = "clear" } }
    else if (self.status.len == 0 and n_selected > 0)
        &.{ .{ .key = "y", .tag = "yank" }, .{ .key = "space", .tag = "toggle" }, .{ .key = "esc", .tag = "clear" } }
    else switch (self.mode) {
        .main => &main_hints,
        .detail => if (self.detail.all) &detail_hints_all else &detail_hints_unit,
        .boots => &.{ .{ .key = "esc", .tag = "back" }, .{ .key = "↑↓", .tag = "move" }, .{ .key = "⌅", .tag = "open" }, .{ .key = "?", .tag = "keys" } },
        .help => &.{ .{ .key = "esc", .tag = "back" }, .{ .key = "↑↓", .tag = "scroll" } },
    };

    // The search prompt, a message or the selection takes the top row.
    if (self.typing or self.status.len > 0 or n_selected > 0) {
        const l = (try rows.next()) orelse return;
        try l.text(" ");
        if (self.typing) {
            try l.fg(color.yellow);
            try l.text("/");
            try l.fg(color.base1);
            try l.text(self.search.items);
            try l.fg(color.yellow);
            try l.text("▏");
        } else if (self.status.len > 0) {
            try l.fg(color.yellow);
            try l.text(self.status);
        } else {
            try l.fg(color.blue);
            try l.print("{d} selected", .{n_selected});
        }
        try drawHints(&rows, n_rows - 1, self.size.cols, hints);
    } else {
        try drawHints(&rows, n_rows, self.size.cols, hints);
    }
    try rows.close();
}

/// nano's shortcut grid (winio.c `bottombars`): `n_rows` rows filled column by
/// column, as many columns as there is room for at about 20 cells each, the
/// last hints dropped when even that is too narrow, descriptions cut to fit.
fn drawHints(rows: *ui.Rows, n_rows: usize, cols: usize, hints: []const Hint) !void {
    if (n_rows == 0) return;
    const shown = @min(hints.len, (cols + 40) / 20 * n_rows);
    if (shown == 0) return;
    const width = cols / ((shown + n_rows - 1) / n_rows);
    if (width == 0) return;
    for (0..n_rows) |r| {
        const l = (try rows.next()) orelse return;
        var i = r;
        while (i < shown) : (i += n_rows) {
            const start = i / n_rows * width;
            var cell = width;
            // An uneven count leaves the last column half empty: the
            // penultimate hint gets both rows' width. The last column also
            // takes the slack.
            if (n_rows == 2 and shown % 2 == 1 and i + 2 == shown) cell += width;
            if (i + n_rows >= shown) cell += cols % width;
            try l.padTo(start);
            try drawHint(l, hints[i], start + cell);
        }
    }
}

fn drawHint(l: *ui.Line, h: Hint, end: usize) !void {
    const full = l.width;
    defer l.width = full;
    // One blank column before the next hint's key.
    l.width = if (end < full) end - 1 else full;
    try l.bg(color.base1);
    try l.fg(color.base03);
    try l.text(h.key);
    l.background = null;
    try l.reset();
    if (l.width -| l.used < 2) return;
    try l.text(" ");
    try l.fg(if (h.on) color.yellow else color.base0);
    try l.text(h.tag);
}
