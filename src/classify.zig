const std = @import("std");
const mem = std.mem;

const Entry = @import("Entry.zig");

pub const Category = enum {
    kernel,
    hardware,
    oom,
    crash,
    gpu,
    unit,
    err,
    warn,
    none,

    /// Shown on the Notable tab, warnings only make the All tab.
    pub fn notable(cat: Category) bool {
        return switch (cat) {
            .warn, .none => false,
            else => true,
        };
    }

    pub fn label(cat: Category) []const u8 {
        return switch (cat) {
            .kernel => "kernel",
            .hardware => "hardware",
            .oom => "oom",
            .crash => "crash",
            .gpu => "gpu",
            .unit => "unit",
            .err => "error",
            .warn => "warning",
            .none => "",
        };
    }
};

/// systemd catalog MESSAGE_IDs (`journalctl --list-catalog`).
pub const id = struct {
    pub const coredump = "fc2e22bc6ee647b6b90729ab34a250b1";
    pub const terminated_abnormally = "1f4e0a44a88649939aaea34fc6da8c95";
    pub const unit_failed = "d9b373ed55a64feb8242e02dbe79a49c";
    pub const job_failed = "be02cf6855d2428ba40df7e9d022f03d";
    pub const oomd_kill = "d989611b15e44c9dbf31e3c81256e4ed";
    /// "A process of this unit has been killed by the OOM killer."
    pub const unit_oom = "fe6faa94e7774663a0da52717891d8ef";
    pub const shutdown = "98268866d1d54a499c4e98921d93bc40";
    pub const job_done = "39f53479d3a045ac8e11786248231fbf";
    pub const journal_started = "f77379a8490b408bbe5f6940505a777b";
    pub const journal_stopped = "d93fb3c9c24d451a97cea615ce59c00b";
};

/// Every id `of` turns into a category on its own. `Journal.Scope.classified`
/// filters on it, so an id added to `of` must be added here too.
pub const classified_ids = [_][]const u8{
    id.coredump, id.terminated_abnormally, id.oomd_kill, id.unit_oom, id.unit_failed, id.job_failed,
};

test classified_ids {
    for (classified_ids) |i| try std.testing.expect(of(&.{ .usec = 0, .message_id = i }) != .none);
}

const process_crash = [_][]const u8{ "segfault at", "traps: " };

const kernel_trouble = [_][]const u8{
    "Kernel panic",
    "BUG: ",
    "kernel BUG",
    "Oops",
    "general protection fault",
    "soft lockup",
    "hard LOCKUP",
    "detected stall",
    "blocked for more than",
    "WARNING: CPU:",
};

/// Always hardware trouble, whatever the priority.
const hardware_fatal = [_][]const u8{ "Machine check", "Hardware Error" };

/// Hardware trouble at warning priority or worse ("EDAC MC: Ver: 3.0.0" is info).
const hardware_trouble = [_][]const u8{
    "EDAC",
    "I/O error",
    "Medium Error",
    "PCIe Bus Error",
    "temperature above threshold",
    "critical temperature",
};

const gpu_drivers = [_][]const u8{ "amdgpu", "[drm", "NVRM", "nouveau", "i915", "xe " };
/// Not plain "fault": "(default)" contains it.
const gpu_trouble = [_][]const u8{ "timeout", "timed out", "page fault", "GPU fault", "lockup", "recover", "failed", "*ERROR*" };
/// Only at the start of a word: "changed" contains "hang", "preset" "reset".
const gpu_trouble_words = [_][]const u8{ "reset", "hang" };

/// The priority to judge `e` by. Podman logs every line a container writes to
/// stderr at err (stdout at info), and most programs log everything to
/// stderr, so for those lines the level the text states wins; with none
/// stated, stderr is only worth a warning.
pub fn priority(e: *const Entry) u3 {
    if (e.container and e.priority == 3) return textLevel(e.message) orelse 4;
    return e.priority;
}

/// Level words as programs print them: uppercase anywhere ("INFO (Main)",
/// "[WRN]", "production.DEBUG:"), lowercase only before a colon or as a
/// `level=` value.
const level_words = [_]struct { []const u8, u3 }{
    .{ "fatal", 2 },   .{ "ftl", 2 },    .{ "critical", 2 }, .{ "crit", 2 },
    .{ "error", 3 },   .{ "err", 3 },    .{ "warning", 4 },  .{ "warn", 4 },
    .{ "wrn", 4 },     .{ "notice", 5 }, .{ "info", 6 },     .{ "inf", 6 },
    .{ "debug", 7 },   .{ "dbg", 7 },    .{ "trace", 7 },    .{ "trc", 7 },
    .{ "verbose", 7 }, .{ "vrb", 7 },
};

/// Keys whose value is a level: logfmt `level=info`, JSON `"level":"info"`.
const level_keys = [_][]const u8{ "level", "lvl", "severity", "levelname", "loglevel" };

/// How far into a message a level word may sit (after a timestamp, logger
/// name and thread id). Keys may sit further into a JSON object.
const word_window = 120;
const key_window = 512;

/// The syslog priority a message's text states, if any. ANSI color codes are
/// skipped; the first level found wins.
pub fn textLevel(message: []const u8) ?u3 {
    var buf: [key_window]u8 = undefined;
    const s = stripAnsi(message, &buf);
    var i: usize = 0;
    while (i < s.len) {
        if (!isWordChar(s[i]) or (i > 0 and isWordChar(s[i - 1]))) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < s.len and isWordChar(s[end])) end += 1;
        const word = s[i..end];
        defer i = end;

        if (eqlAnyIgnoreCase(word, &level_keys)) {
            if (keyValue(s[end..])) |v| if (levelOf(v)) |p| return p;
            continue;
        }
        if (i >= word_window) continue;
        const p = levelOf(word) orelse continue;
        if (isUpper(word)) return p;
        // Lowercase: "info: msg" at the start, or after "name: " (s6-overlay's
        // "s6-rc: info: service …").
        const colon_after = end < s.len and s[end] == ':';
        const at_start = mem.trim(u8, s[0..i], " ").len == 0;
        const after_colon = i >= 2 and s[i - 1] == ' ' and s[i - 2] == ':';
        if (isLower(word) and colon_after and (at_start or after_colon)) return p;
    }
    return null;
}

/// The value after a level key: `=info`, `="info"`, `":"info"`, `": 30`.
fn keyValue(rest: []const u8) ?[]const u8 {
    var j: usize = 0;
    if (j < rest.len and rest[j] == '"') j += 1;
    if (j >= rest.len or (rest[j] != '=' and rest[j] != ':')) return null;
    j += 1;
    while (j < rest.len and (rest[j] == ' ' or rest[j] == '"')) j += 1;
    var end = j;
    while (end < rest.len and isWordChar(rest[end])) end += 1;
    return if (end > j) rest[j..end] else null;
}

/// A level word in any case, or a pino/bunyan number (30 info … 60 fatal).
fn levelOf(word: []const u8) ?u3 {
    for (level_words) |lw| if (std.ascii.eqlIgnoreCase(word, lw[0])) return lw[1];
    const n = std.fmt.parseInt(u8, word, 10) catch return null;
    return switch (n) {
        10, 20 => 7,
        30 => 6,
        40 => 4,
        50 => 3,
        60 => 2,
        else => null,
    };
}

/// The first `buf.len` bytes of `s` without CSI sequences (ESC [ … final byte).
fn stripAnsi(s: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < buf.len) {
        if (s[i] == 0x1b) {
            i += 1;
            if (i < s.len and s[i] == '[') {
                i += 1;
                while (i < s.len and !(s[i] >= 0x40 and s[i] <= 0x7e)) i += 1;
                i += 1;
            }
            continue;
        }
        buf[n] = s[i];
        n += 1;
        i += 1;
    }
    return buf[0..n];
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch);
}

fn isUpper(word: []const u8) bool {
    for (word) |ch| if (!std.ascii.isUpper(ch)) return false;
    return true;
}

fn isLower(word: []const u8) bool {
    for (word) |ch| if (!std.ascii.isLower(ch)) return false;
    return true;
}

fn eqlAnyIgnoreCase(s: []const u8, options: []const []const u8) bool {
    for (options) |o| if (std.ascii.eqlIgnoreCase(s, o)) return true;
    return false;
}

pub fn of(e: *const Entry) Category {
    if (eqlAny(e.message_id, &.{ id.coredump, id.terminated_abnormally })) return .crash;
    if (eqlAny(e.message_id, &.{ id.oomd_kill, id.unit_oom })) return .oom;
    if (eqlAny(e.message_id, &.{ id.unit_failed, id.job_failed })) return .unit;
    if (e.kernel) {
        // Before kernel_trouble: user-space traps also say "general protection fault".
        if (containsAny(e.message, &process_crash)) return .crash;
        if (mem.indexOf(u8, e.message, "Out of memory") != null) return .oom;
        if (containsAny(e.message, &kernel_trouble)) return .kernel;
        if (containsAny(e.message, &hardware_fatal)) return .hardware;
        if (e.priority <= 4 and containsAny(e.message, &hardware_trouble)) return .hardware;
        if (containsAny(e.message, &gpu_drivers) and
            (containsAny(e.message, &gpu_trouble) or startsWordAny(e.message, &gpu_trouble_words))) return .gpu;
    }
    const p = priority(e);
    if (p <= 3) return .err;
    if (p == 4) return .warn;
    return .none;
}

const Noise = struct {
    ident: []const u8 = "",
    text: []const u8,
};

/// Routine complaints that are never why a boot went wrong.
const noise = [_]Noise{
    .{ .ident = "dbus-broker-launch", .text = "Ignoring duplicate name" },
    .{ .text = "without calling gtk_widget_measure" },
    .{ .text = "is invalid or out of range for property" },
    .{ .text = "Failed to adjust io pressure threshold" },
    .{ .ident = "systemd-logind", .text = ": Version string " },
    // Logged at crit on every boot when amdgpu overclocking is unlocked.
    .{ .ident = "kernel", .text = "amdgpu: Overdrive is enabled" },
};

/// Only plain errors and warnings can be noise, the specific categories never are.
pub fn isNoise(e: *const Entry, cat: Category) bool {
    if (cat != .err and cat != .warn) return false;
    for (noise) |n| {
        if (n.ident.len != 0 and !mem.eql(u8, n.ident, e.ident)) continue;
        if (mem.indexOf(u8, e.message, n.text) != null) return true;
    }
    return false;
}

fn eqlAny(s: []const u8, options: []const []const u8) bool {
    for (options) |o| if (mem.eql(u8, s, o)) return true;
    return false;
}

fn containsAny(s: []const u8, needles: []const []const u8) bool {
    for (needles) |n| if (mem.indexOf(u8, s, n) != null) return true;
    return false;
}

/// Whether one of `needles` occurs in `s` not preceded by a letter.
fn startsWordAny(s: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        var from: usize = 0;
        while (mem.findPos(u8, s, from, n)) |i| : (from = i + 1) {
            if (i == 0 or !std.ascii.isAlphabetic(s[i - 1])) return true;
        }
    }
    return false;
}

test of {
    const t = std.testing;
    try t.expectEqual(.crash, of(&.{ .usec = 0, .message_id = id.coredump }));
    try t.expectEqual(.unit, of(&.{ .usec = 0, .priority = 3, .message_id = id.unit_failed }));
    try t.expectEqual(.kernel, of(&.{ .usec = 0, .kernel = true, .message = "BUG: kernel NULL pointer dereference" }));
    try t.expectEqual(.crash, of(&.{ .usec = 0, .kernel = true, .message = "traps: foo[12] general protection fault ip:1" }));
    try t.expectEqual(.oom, of(&.{ .usec = 0, .kernel = true, .message = "Out of memory: Killed process 1234 (zen)" }));
    try t.expectEqual(.gpu, of(&.{ .usec = 0, .kernel = true, .message = "amdgpu 0000:03:00.0: amdgpu: ring gfx_0.0.0 timeout" }));
    try t.expectEqual(.none, of(&.{ .usec = 0, .kernel = true, .message = "amdgpu: SMU is initialized successfully!" }));
    try t.expectEqual(.none, of(&.{ .usec = 0, .kernel = true, .message = "amdgpu: TMZ feature disabled as experimental (default)" }));
    try t.expectEqual(.gpu, of(&.{ .usec = 0, .kernel = true, .message = "amdgpu 0000:03:00.0: amdgpu: GPU reset begin!" }));
    try t.expectEqual(.gpu, of(&.{ .usec = 0, .kernel = true, .message = "[drm] GPU hang detected" }));
    try t.expectEqual(.none, of(&.{ .usec = 0, .kernel = true, .message = "[drm] link rate changed, preset 2" }));
    try t.expectEqual(.oom, of(&.{ .usec = 0, .priority = 4, .message_id = id.unit_oom }));
    try t.expectEqual(.none, of(&.{ .usec = 0, .kernel = true, .message = "EDAC MC: Ver: 3.0.0" }));
    try t.expectEqual(.hardware, of(&.{ .usec = 0, .kernel = true, .priority = 3, .message = "mce: [Hardware Error]: CPU 0" }));
    // Only kernel lines count as kernel trouble.
    try t.expectEqual(.none, of(&.{ .usec = 0, .message = "BUG: in my app" }));
    try t.expectEqual(.err, of(&.{ .usec = 0, .priority = 3, .message = "boom" }));
    try t.expectEqual(.warn, of(&.{ .usec = 0, .priority = 4, .message = "hmm" }));
}

test textLevel {
    const t = std.testing;
    const cases = [_]struct { []const u8, ?u3 }{
        // logrus logfmt (navidrome), slog (miniflux).
        .{ "time=\"2026-12-12T07:08:29Z\" level=info msg=\"Starting scheduler\"", 6 },
        .{ "time=\"2026-12-12T07:08:34Z\" level=warning msg=\"Could not get background images\"", 4 },
        .{ "level=INFO msg=\"Running database migrations\" current_version=137", 6 },
        // s6-overlay.
        .{ "s6-rc: info: service fix-attrs: starting", 6 },
        .{ "/package/admin/s6-overlay/libexec/preinit: info: container permissions: uid=0", 6 },
        .{ "s6-rc-compile: warning: source /etc/s6-overlay/s6-rc.d is empty", 4 },
        // Python logging (bazarr), with the level ~80 bytes in.
        .{ "2026-12-12 08:08:44,659 - root                             (7be969c6db28) :  INFO (scheduler:78) - BAZARR", 6 },
        .{ "2026-12-16 13:00:00,820 - root                             (7be83500eb30) :  ERROR (jobs_queue:582) - Exception", 3 },
        // Colored (music-assistant, home-assistant).
        .{ "\x1b[32m2026-12-12 08:08:32.489 INFO (MainThread) [music_assistant] Starting\x1b[0m", 6 },
        .{ "\x1b[31m2026-12-13 02:41:02.025 ERROR (Thread-8) [pychromecast.socket_client] Failed\x1b[0m", 3 },
        .{ "\x1b[33m2026-12-12 08:08:36.207+01:00 WARNING (Recorder) [homeassistant] not shut down cleanly\x1b[0m", 4 },
        // Laravel (speedtest-tracker), tdarr, Serilog (jellyfin).
        .{ "[2026-12-12 08:17:03] production.DEBUG: Pinged hostname {\"host\":\"icanhazip.com\"}", 7 },
        .{ "[2026-12-19T16:41:33.050] [INFO] Tdarr_Server - Starting file scan", 6 },
        .{ "[08:08:30] [WRN] [12] Main: something", 4 },
        .{ "WARNING: apt does not have a stable CLI interface.", 4 },
        // JSON, pino numbers.
        .{ "{\"time\":\"2026-12-12\",\"level\":\"info\",\"msg\":\"x\"}", 6 },
        .{ "{\"level\": 50, \"msg\": \"boom\"}", 3 },
        // Nothing stated.
        .{ "Resolving github.com (github.com)... 172.130.99.48", null },
        .{ "[matroska,webm @ 0x735a03cae000] Could not find codec parameters for stream 12", null },
        .{ "usermod: user abc is currently used by process 1", null },
        .{ "Fontconfig error: No writable cache directories", null },
        .{ "/usr/lib/python3.12/site-packages/cherrypy/process/servers.py:410: UserWarning: Unable to verify", null },
        // Lowercase words only count before a colon at the start or after "x: ".
        .{ "failed to send info to the server", null },
        .{ "an error: occurred", null },
        // Timestamps aren't pino levels.
        .{ "08:08:30 Started", null },
    };
    for (cases) |case| t.expectEqual(case[1], textLevel(case[0])) catch |err| {
        std.debug.print("textLevel(\"{s}\")\n", .{case[0]});
        return err;
    };
}

test priority {
    const t = std.testing;
    const info: Entry = .{ .usec = 0, .priority = 3, .container = true, .message = "level=info msg=x" };
    try t.expectEqual(6, priority(&info));
    try t.expectEqual(.none, of(&info));
    const unmarked: Entry = .{ .usec = 0, .priority = 3, .container = true, .message = "Resolving github.com..." };
    try t.expectEqual(.warn, of(&unmarked));
    const marked_err: Entry = .{ .usec = 0, .priority = 3, .container = true, .message = "12:00 ERROR (x) boom" };
    try t.expectEqual(.err, of(&marked_err));
    // Not a container, or a container's stdout: the priority stands.
    const host: Entry = .{ .usec = 0, .priority = 3, .message = "level=info msg=x" };
    try t.expectEqual(.err, of(&host));
    const stdout: Entry = .{ .usec = 0, .priority = 6, .container = true, .message = "ERROR boom" };
    try t.expectEqual(.none, of(&stdout));
    // Message ids still win.
    const failed: Entry = .{ .usec = 0, .priority = 3, .container = true, .message_id = id.unit_failed, .message = "level=info" };
    try t.expectEqual(.unit, of(&failed));
}

test isNoise {
    const dup: Entry = .{ .usec = 0, .priority = 4, .ident = "dbus-broker-launch", .message = "Ignoring duplicate name 'x'" };
    try std.testing.expect(isNoise(&dup, .warn));
    try std.testing.expect(!isNoise(&dup, .unit));
    const other: Entry = .{ .usec = 0, .priority = 4, .ident = "foo", .message = "Ignoring duplicate name 'x'" };
    try std.testing.expect(!isNoise(&other, .warn));
}
