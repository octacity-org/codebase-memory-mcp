//! search_guard.zig — `codebase-memory-mcp hook-guard`
//!
//! Implements cbm_cmd_hook_guard and cbm_search_guard_blocked_root from
//! src/cli/cli.h.
//!
//! The opt-in Claude Code search guard (`install --enforce-search`, issue
//! #200). It is a PreToolUse hook for the Bash tool: a recursive code search
//! (`grep -r`, `rg`, `ag`, `ack`, `git grep`) inside a git repository is
//! denied unless the session made a codebase-memory-mcp call within its last
//! ALLOWANCE such searches. A denial for an indexed repository carries
//! `search_code` results for the same pattern, so the first attempt still gets
//! an answer; an unindexed repository gets an `index_repository` instruction.
//!
//! Never blocked: pipeline filters (`... | grep x`), a single named file,
//! non-code files, older git revisions (`git grep <pattern> <rev>`), paths
//! outside a git repository, and paths that cannot be resolved (shell
//! variables).
//!
//! All state is derived from the payload's `transcript_path`; the guard keeps
//! no state file. It fails open: a missing index store, an unreadable
//! transcript, a timeout before the decision, or any internal error lets the
//! command run. hook-augment (Grep/Glob context) is unaffected and still never
//! blocks.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const interop = @import("../foundation/interop.zig");
const hook = @import("hook_augment.zig");

const is_windows = builtin.os.tag == .windows;
const Allocator = std.mem.Allocator;
const Words = []const []const u8;
const WordList = std.ArrayList([]const u8);

/// Recursive searches a codebase-memory-mcp call allows before the next one
/// is denied.
const ALLOWANCE = 3;
/// Starts every denial. Transcript readers use it to recognise a denied call,
/// and to count an answered denial (one that also contains ANSWER_MARKER) as
/// codebase-memory-mcp use.
const MARKER = "[cbm-guard]";
const ANSWER_MARKER = "The guard ran search_code for you:";
const CBM_TOOL_PREFIX = "mcp__codebase-memory-mcp__";
/// Status checks do not count as using codebase-memory-mcp.
const NON_UNLOCKING = [_][]const u8{ "list_projects", "index_status" };
const TRANSCRIPT_TAIL = 512 * 1024;
/// In-process budget; the settings.json hook timeout is the backstop.
const DEADLINE_MS = 4000;
const REPORT_ROWS = 10;
const REPORT_RAW_ROWS = 5;
const REPORT_CAP = 4000;

const NONCODE_EXT = [_][]const u8{
    "md",  "markdown", "rst", "txt", "adoc", "yml",  "yaml", "json", "jsonl", "toml", "lock",
    "log", "csv",      "tsv", "ini", "cfg",  "conf", "xml",  "html", "css",   "svg",
};
const NONCODE_TYPES = [_][]const u8{
    "md", "markdown", "txt", "yaml", "json", "toml", "log", "csv", "xml", "html", "css",
};
const VALUE_OPTIONS = [_][]const u8{
    "-A",        "-B",         "-C",            "-m",        "-f",               "-g",
    "-t",        "-T",         "-j",            "-M",        "--glob",           "--iglob",
    "--type",    "--type-not", "--max-count",   "--context", "--before-context", "--after-context",
    "--include", "--exclude",  "--exclude-dir", "--file",    "--max-depth",
};
const INCLUDE_OPTIONS = [_][]const u8{ "-g", "--glob", "--iglob", "--include" };
const TYPE_OPTIONS = [_][]const u8{ "-t", "--type" };
/// ripgrep modes that list or describe instead of searching file contents.
const RG_NON_SEARCH = [_][]const u8{ "--files", "--type-list", "--version", "--help" };

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// A NUL-terminated copy of s.
fn dupeZ(a: Allocator, s: []const u8) ![:0]u8 {
    const out = try a.allocSentinel(u8, s.len, 0);
    @memcpy(out, s);
    return out;
}

fn inSet(word: []const u8, set: []const []const u8) bool {
    for (set) |s| if (eql(word, s)) return true;
    return false;
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

// ── Shell command → pipeline segments ──────────────────────────────

/// Replace each here-document body with nothing, so text inside it (a Python
/// script that mentions grep, say) is never read as a command.
fn stripHeredocs(a: Allocator, cmd: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < cmd.len) {
        if (std.mem.startsWith(u8, cmd[i..], "<<<")) {
            try out.appendSlice(a, "<<<");
            i += 3;
            continue;
        }
        if (std.mem.startsWith(u8, cmd[i..], "<<")) {
            if (heredocEnd(cmd, i)) |span| {
                try out.appendSlice(a, "<<HEREDOC");
                try out.appendSlice(a, cmd[span.rest_start..span.line_end]);
                i = span.body_end;
                continue;
            }
        }
        try out.append(a, cmd[i]);
        i += 1;
    }
    return out.items;
}

const HeredocSpan = struct { rest_start: usize, line_end: usize, body_end: usize };

/// For a `<<` at `at`: the rest of its line and where its body ends, or null
/// when it has no delimiter or no terminator line.
fn heredocEnd(cmd: []const u8, at: usize) ?HeredocSpan {
    var j = at + 2;
    if (j < cmd.len and cmd[j] == '-') j += 1;
    while (j < cmd.len and (cmd[j] == ' ' or cmd[j] == '\t')) j += 1;
    var quote: u8 = 0;
    if (j < cmd.len and (cmd[j] == '\'' or cmd[j] == '"')) {
        quote = cmd[j];
        j += 1;
    }
    const start = j;
    while (j < cmd.len and isIdentChar(cmd[j])) j += 1;
    const delim = cmd[start..j];
    if (delim.len == 0) return null;
    if (quote != 0) {
        if (j >= cmd.len or cmd[j] != quote) return null;
        j += 1;
    }
    const line_end = std.mem.indexOfScalarPos(u8, cmd, j, '\n') orelse return null;
    var line_start = line_end + 1;
    while (line_start <= cmd.len) {
        const end = std.mem.indexOfScalarPos(u8, cmd, line_start, '\n') orelse cmd.len;
        if (eql(std.mem.trim(u8, cmd[line_start..end], " \t\r"), delim)) {
            return .{ .rest_start = j, .line_end = line_end, .body_end = end };
        }
        if (end == cmd.len) break;
        line_start = end + 1;
    }
    return null;
}

const Segment = struct { words: Words, starts_pipeline: bool };

/// True for an unquoted redirection word (`2>/dev/null`, `>`, `<<HEREDOC`).
/// `bare` is set when the target is the next word (`2>`, `>`).
fn isRedirect(word: []const u8, bare: *bool) bool {
    var i: usize = 0;
    if (std.mem.startsWith(u8, word, "&>")) {
        i = 1;
    } else {
        while (i < word.len and std.ascii.isDigit(word[i])) i += 1;
    }
    if (i >= word.len or (word[i] != '<' and word[i] != '>')) return false;
    while (i < word.len and (word[i] == '<' or word[i] == '>' or word[i] == '&')) i += 1;
    bare.* = i == word.len;
    return true;
}

const Tokenizer = struct {
    a: Allocator,
    segs: std.ArrayList(Segment) = .empty,
    words: WordList = .empty,
    word: std.ArrayList(u8) = .empty,
    in_word: bool = false,
    quoted: bool = false,
    skip_next: bool = false,
    starts: bool = true,

    fn endWord(self: *Tokenizer) !void {
        if (!self.in_word) return;
        defer {
            self.word = .empty;
            self.in_word = false;
            self.quoted = false;
        }
        if (self.skip_next) {
            self.skip_next = false;
            return;
        }
        var bare = false;
        if (!self.quoted and isRedirect(self.word.items, &bare)) {
            self.skip_next = bare;
            return;
        }
        try self.words.append(self.a, self.word.items);
    }

    fn endSegment(self: *Tokenizer, next_starts: bool) !void {
        try self.endWord();
        self.skip_next = false;
        try self.segs.append(self.a, .{ .words = self.words.items, .starts_pipeline = self.starts });
        self.words = .empty;
        self.starts = next_starts;
    }
};

/// Split on `;`, `&&`, `||`, `|` and newlines outside quotes, and each segment
/// into words with shell quoting removed. A segment after a single `|` does
/// not start a pipeline.
fn splitCommand(a: Allocator, cmd: []const u8) ![]const Segment {
    var t: Tokenizer = .{ .a = a };
    var i: usize = 0;
    while (i < cmd.len) {
        const ch = cmd[i];
        switch (ch) {
            '\'' => {
                t.in_word = true;
                t.quoted = true;
                i += 1;
                while (i < cmd.len and cmd[i] != '\'') : (i += 1) try t.word.append(a, cmd[i]);
                i += 1;
            },
            '"' => {
                t.in_word = true;
                t.quoted = true;
                i += 1;
                while (i < cmd.len and cmd[i] != '"') : (i += 1) {
                    if (cmd[i] == '\\' and i + 1 < cmd.len and std.mem.indexOfScalar(u8, "\"\\$`", cmd[i + 1]) != null) i += 1;
                    try t.word.append(a, cmd[i]);
                }
                i += 1;
            },
            '\\' => {
                if (i + 1 < cmd.len and cmd[i + 1] != '\n') {
                    t.in_word = true;
                    t.quoted = true;
                    try t.word.append(a, cmd[i + 1]);
                }
                i += 2;
            },
            ' ', '\t', '\r' => {
                try t.endWord();
                i += 1;
            },
            ';', '\n' => {
                try t.endSegment(true);
                i += 1;
            },
            '|' => {
                const double = i + 1 < cmd.len and cmd[i + 1] == '|';
                try t.endSegment(double);
                i += if (double) 2 else 1;
            },
            else => {
                if (ch == '&' and i + 1 < cmd.len and cmd[i + 1] == '&') {
                    try t.endSegment(true);
                    i += 2;
                    continue;
                }
                t.in_word = true;
                try t.word.append(a, ch);
                i += 1;
            },
        }
    }
    try t.endSegment(true);
    return t.segs.items;
}

/// `words` without leading VAR=value assignments.
fn stripAssignments(words: Words) Words {
    var rest = words;
    while (rest.len > 0) {
        const w = rest[0];
        var i: usize = 0;
        while (i < w.len and isIdentChar(w[i])) i += 1;
        if (i == 0 or i >= w.len or w[i] != '=') break;
        rest = rest[1..];
    }
    return rest;
}

fn unresolvable(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "$`") != null;
}

/// `path` resolved against `base` and normalized lexically ("~" expands to
/// the home directory).
fn joinNorm(a: Allocator, base: []const u8, path: []const u8) ![]const u8 {
    var full: std.ArrayList(u8) = .empty;
    if (eql(path, "~") or std.mem.startsWith(u8, path, "~/")) {
        const home = c.cbm_get_home_dir() orelse return error.NoHome;
        try full.appendSlice(a, std.mem.span(home));
        try full.appendSlice(a, path[1..]);
    } else if (std.mem.startsWith(u8, path, "/")) {
        try full.appendSlice(a, path);
    } else {
        try full.appendSlice(a, base);
        try full.append(a, '/');
        try full.appendSlice(a, path);
    }
    var parts: WordList = .empty;
    var i: usize = 0;
    while (i < full.items.len) {
        const end = std.mem.indexOfScalarPos(u8, full.items, i, '/') orelse full.items.len;
        const part = full.items[i..end];
        if (eql(part, "..")) {
            if (parts.items.len > 0) parts.items.len -= 1;
        } else if (part.len > 0 and !eql(part, ".")) {
            try parts.append(a, part);
        }
        i = end + 1;
    }
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |part| {
        try out.append(a, '/');
        try out.appendSlice(a, part);
    }
    if (out.items.len == 0) try out.append(a, '/');
    return out.items;
}

const Candidate = struct { words: Words, cwd: ?[]const u8 };

/// The first command of each pipeline with the directory it runs in (null =
/// unknown). `cd` segments are followed, not returned.
fn pipelineStarts(a: Allocator, command: []const u8, cwd: ?[]const u8) ![]const Candidate {
    var out: std.ArrayList(Candidate) = .empty;
    var dir = cwd;
    for (try splitCommand(a, try stripHeredocs(a, command))) |seg| {
        if (!seg.starts_pipeline) continue; // `... | grep x` filters output
        const words = stripAssignments(seg.words);
        if (words.len == 0) continue;
        if (eql(words[0], "cd")) {
            const target = if (words.len > 1) words[1] else "~";
            dir = if (dir == null or unresolvable(target) or eql(target, "-"))
                null
            else
                joinNorm(a, dir.?, target) catch null;
            continue;
        }
        try out.append(a, .{ .words = words, .cwd = dir });
    }
    return out.items;
}

// ── Search classifier ──────────────────────────────────────────────

fn isRecursiveSearch(words: Words) bool {
    if (words.len == 0) return false;
    const tool = words[0];
    if (eql(tool, "rg")) {
        for (words[1..]) |w| if (inSet(w, &RG_NON_SEARCH)) return false;
        return true;
    }
    if (eql(tool, "ag") or eql(tool, "ack")) return true;
    if (eql(tool, "git")) return words.len > 1 and eql(words[1], "grep");
    if (!inSet(tool, &.{ "grep", "egrep", "fgrep", "ggrep" })) return false;
    for (words[1..]) |w| {
        if (eql(w, "--recursive") or eql(w, "--dereference-recursive")) return true;
        if (w.len < 2 or w[0] != '-' or w[1] == '-') continue;
        for (w[1..]) |ch| {
            if (!isIdentChar(ch)) break;
            if (ch == 'r' or ch == 'R') return true;
        }
    }
    return false;
}

const Search = struct {
    git: bool,
    pattern: ?[]const u8 = null,
    fixed: bool = false,
    positional: WordList = .empty,
    pathspecs: Words = &.{},
    includes: WordList = .empty,
    types: WordList = .empty,
};

fn parseSearch(a: Allocator, words: Words) !Search {
    var info: Search = .{ .git = eql(words[0], "git") };
    const args = if (info.git) words[2..] else words[1..];
    var i: usize = 0;
    while (i < args.len) {
        const w = args[i];
        if (eql(w, "--")) {
            var rest = args[i + 1 ..];
            if (info.pattern == null and rest.len > 0) {
                info.pattern = rest[0];
                rest = rest[1..];
            }
            if (info.git) info.pathspecs = rest else try info.positional.appendSlice(a, rest);
            break;
        }
        if ((eql(w, "-e") or eql(w, "--regexp")) and i + 1 < args.len) {
            info.pattern = args[i + 1];
            i += 2;
            continue;
        }
        if (std.mem.startsWith(u8, w, "--")) {
            if (std.mem.indexOfScalar(u8, w, '=')) |eq| {
                const name = w[0..eq];
                const value = w[eq + 1 ..];
                if (inSet(name, &INCLUDE_OPTIONS)) {
                    try info.includes.append(a, value);
                } else if (inSet(name, &TYPE_OPTIONS)) {
                    try info.types.append(a, value);
                } else if (eql(name, "--regexp")) {
                    info.pattern = value;
                }
                i += 1;
                continue;
            }
        }
        if (w.len > 1 and w[0] == '-') {
            const long = std.mem.startsWith(u8, w, "--");
            if (eql(w, "--fixed-strings") or (!long and std.mem.indexOfScalar(u8, w[1..], 'F') != null)) info.fixed = true;
            if (inSet(w, &VALUE_OPTIONS) and i + 1 < args.len) {
                if (inSet(w, &INCLUDE_OPTIONS)) {
                    try info.includes.append(a, args[i + 1]);
                } else if (inSet(w, &TYPE_OPTIONS)) {
                    try info.types.append(a, args[i + 1]);
                }
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        if (info.pattern == null) info.pattern = w else try info.positional.append(a, w);
        i += 1;
    }
    return info;
}

/// The extension of a path or glob, lowercased into buf ("" when it has none).
fn extOf(text: []const u8, buf: []u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, text, '/')) |s| text[s + 1 ..] else text;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    const ext = base[dot + 1 ..];
    if (ext.len == 0 or ext.len > buf.len) return "";
    return std.ascii.lowerString(buf, ext);
}

fn isNoncodePath(path: []const u8) bool {
    var buf: [16]u8 = undefined;
    return inSet(extOf(path, &buf), &NONCODE_EXT);
}

/// True when an include glob (`*.md`, `*.{yml,yaml}`) names only non-code
/// files. A brace list is judged by its last alternative.
fn isNoncodeGlob(glob: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, glob, "}");
    const last = if (std.mem.lastIndexOfScalar(u8, trimmed, ',')) |comma| trimmed[comma + 1 ..] else trimmed;
    if (isNoncodePath(last)) return true;
    var buf: [16]u8 = undefined;
    if (last.len == 0 or last.len > buf.len or std.mem.indexOfScalar(u8, last, '.') != null) return false;
    return inSet(std.ascii.lowerString(&buf, last), &NONCODE_EXT);
}

fn statMode(a: Allocator, path: []const u8) ?c_uint {
    const z = dupeZ(a, path) catch return null;
    var st: c.struct_stat = undefined;
    if (c.stat(z.ptr, &st) != 0) return null;
    return @intCast(st.st_mode & c.S_IFMT);
}

fn isFile(a: Allocator, path: []const u8) bool {
    return statMode(a, path) == @as(c_uint, c.S_IFREG);
}

fn isDir(a: Allocator, path: []const u8) bool {
    return statMode(a, path) == @as(c_uint, c.S_IFDIR);
}

/// The nearest directory at or above `path` that holds a `.git` entry.
fn gitRoot(a: Allocator, path: []const u8) !?[]const u8 {
    var dir = path;
    if (!isDir(a, dir)) dir = std.fs.path.dirname(dir) orelse return null;
    if (!isDir(a, dir)) return null;
    while (true) {
        const probe = try std.fmt.allocPrint(a, "{s}/.git", .{if (eql(dir, "/")) "" else dir});
        if (statMode(a, probe) != null) return dir;
        if (eql(dir, "/")) return null;
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

/// True when `word` names a commit in the repository at `dir`.
fn isCommit(a: Allocator, dir: []const u8, word: []const u8) bool {
    if (word.len == 0 or word[0] == '-') return false;
    const dir_z = dupeZ(a, dir) catch return false;
    const spec = std.fmt.allocPrintSentinel(a, "{s}^{{commit}}", .{word}, 0) catch return false;
    const argv = [_:null]?[*:0]const u8{ "git", "-C", dir_z.ptr, "cat-file", "-e", spec.ptr };
    return c.cbm_exec_no_shell(@ptrCast(&argv)) == 0;
}

/// The repository root a search should be blocked for, or null to allow it.
fn blockedRoot(a: Allocator, words: Words, cwd: ?[]const u8) !?[]const u8 {
    const dir = cwd orelse return null;
    if (!isRecursiveSearch(words)) return null;
    const info = try parseSearch(a, words);

    if (info.types.items.len > 0) {
        var all = true;
        for (info.types.items) |t| all = all and inSet(t, &NONCODE_TYPES);
        if (all) return null;
    }
    if (info.includes.items.len > 0) {
        var all = true;
        for (info.includes.items) |g| all = all and isNoncodeGlob(g);
        if (all) return null;
    }

    var paths: WordList = .empty;
    if (info.git) {
        for (info.pathspecs) |p| {
            if (!std.mem.startsWith(u8, p, ":")) try paths.append(a, p); // magic pathspecs such as ':!vendor'
        }
        for (info.positional.items) |p| {
            if (std.mem.startsWith(u8, p, ":")) continue;
            // `git grep <pattern> <rev>` searches an older revision. git
            // itself refuses a word that is both a path and a revision.
            if (!unresolvable(p) and statMode(a, try joinNorm(a, dir, p)) == null and isCommit(a, dir, p)) return null;
            try paths.append(a, p);
        }
    } else {
        try paths.appendSlice(a, info.positional.items);
    }
    if (paths.items.len == 0) try paths.append(a, ".");

    for (paths.items) |p| if (unresolvable(p)) return null;
    var resolved: WordList = .empty;
    for (paths.items) |p| {
        // A glob is resolved by its fixed prefix.
        const fixed = p[0 .. std.mem.indexOfAny(u8, p, "*?[{") orelse p.len];
        try resolved.append(a, try joinNorm(a, dir, if (fixed.len == 0) "." else fixed));
    }

    var all_noncode_files = true;
    for (resolved.items) |p| all_noncode_files = all_noncode_files and isFile(a, p) and isNoncodePath(p);
    if (all_noncode_files) return null;
    if (resolved.items.len == 1 and isFile(a, resolved.items[0])) return null; // one named file
    for (resolved.items) |p| {
        if (try gitRoot(a, p)) |root| return root;
    }
    return null;
}

const Blocked = struct { root: []const u8, words: Words };

fn firstBlocked(a: Allocator, command: []const u8, cwd: ?[]const u8) !?Blocked {
    for (try pipelineStarts(a, command, cwd)) |cand| {
        if (try blockedRoot(a, cand.words, cand.cwd)) |root| return .{ .root = root, .words = cand.words };
    }
    return null;
}

/// Test seam for the classifier: true when `command`, run in `cwd`, is a
/// code search the guard would hold to the allowance. The repository root is
/// written to `out`.
pub export fn cbm_search_guard_blocked_root(command: [*c]const u8, cwd: [*c]const u8, out: [*c]u8, out_sz: usize) bool {
    if (command == null or cwd == null) return false;
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const hit = (firstBlocked(arena.allocator(), std.mem.span(command), std.mem.span(cwd)) catch return false) orelse return false;
    if (out != null and out_sz > 0) _ = interop.bprint(out[0..out_sz], "{s}", .{hit.root});
    return true;
}

// ── Session transcript ─────────────────────────────────────────────

const Call = struct {
    /// A codebase-memory-mcp call that resets the allowance; otherwise a Bash call.
    unlock: bool,
    id: []const u8 = "",
    command: []const u8 = "",
    cwd: ?[]const u8 = null,
};

const Transcript = struct { calls: []const Call, denied: Words };

fn dupeStr(a: Allocator, s: ?[*:0]const u8) ![]const u8 {
    return a.dupe(u8, std.mem.span(s orelse return ""));
}

fn containsMarker(content: ?*c.yyjson_val) bool {
    if (content == null) return false;
    if (c.yyjson_is_str(content)) return std.mem.indexOf(u8, std.mem.span(c.yyjson_get_str(content)), MARKER) != null;
    if (!c.yyjson_is_arr(content)) return false;
    var iter: c.yyjson_arr_iter = undefined;
    _ = c.yyjson_arr_iter_init(content, &iter);
    while (c.yyjson_arr_iter_next(&iter)) |item| {
        if (hook.objStr(item, "text")) |text| {
            if (std.mem.indexOf(u8, std.mem.span(text), MARKER) != null) return true;
        }
    }
    return false;
}

/// The tool calls in the tail of the session transcript, in order, and the
/// ids of the calls this guard denied.
fn readTranscript(a: Allocator, path: [*:0]const u8) !Transcript {
    const f = c.fopen(path, "rb") orelse return error.Unreadable;
    defer _ = c.fclose(f);
    if (c.fseek(f, 0, c.SEEK_END) != 0) return error.Unreadable;
    const size = c.ftell(f);
    if (size < 0) return error.Unreadable;
    const total: usize = @intCast(size);
    const start = total -| TRANSCRIPT_TAIL;
    if (c.fseek(f, @intCast(start), c.SEEK_SET) != 0) return error.Unreadable;
    const data = try a.alloc(u8, total - start);
    const got = c.fread(data.ptr, 1, data.len, f);

    var calls: std.ArrayList(Call) = .empty;
    var denied: WordList = .empty;
    var pos: usize = 0;
    // A tail that starts mid-file starts mid-line: skip to the next line.
    if (start > 0) pos = (std.mem.indexOfScalar(u8, data[0..got], '\n') orelse got) + 1;
    while (pos < got) {
        const end = std.mem.indexOfScalarPos(u8, data[0..got], pos, '\n') orelse got;
        const line = data[pos..end];
        pos = end + 1;
        if (std.mem.indexOf(u8, line, "\"tool_") == null) continue;
        const doc = c.yyjson_read(line.ptr, line.len, 0) orelse continue;
        defer c.yyjson_doc_free(doc);
        const root = c.yyjson_doc_get_root(doc);
        const content = c.yyjson_obj_get(c.yyjson_obj_get(root, "message"), "content");
        if (content == null or !c.yyjson_is_arr(content)) continue;
        var iter: c.yyjson_arr_iter = undefined;
        _ = c.yyjson_arr_iter_init(content, &iter);
        while (c.yyjson_arr_iter_next(&iter)) |item| {
            const kind = std.mem.span(hook.objStr(item, "type") orelse continue);
            if (eql(kind, "tool_result")) {
                if (containsMarker(c.yyjson_obj_get(item, "content"))) try denied.append(a, try dupeStr(a, hook.objStr(item, "tool_use_id")));
                continue;
            }
            if (!eql(kind, "tool_use")) continue;
            const name = std.mem.span(hook.objStr(item, "name") orelse continue);
            if (std.mem.startsWith(u8, name, CBM_TOOL_PREFIX)) {
                if (!inSet(name[CBM_TOOL_PREFIX.len..], &NON_UNLOCKING)) try calls.append(a, .{ .unlock = true });
            } else if (eql(name, "Bash")) {
                const cwd = hook.objStr(root, "cwd");
                try calls.append(a, .{
                    .unlock = false,
                    .id = try dupeStr(a, hook.objStr(item, "id")),
                    .command = try dupeStr(a, hook.objStr(c.yyjson_obj_get(item, "input"), "command")),
                    .cwd = if (cwd != null) try dupeStr(a, cwd) else null,
                });
            }
        }
    }
    return .{ .calls = calls.items, .denied = denied.items };
}

/// Searches that ran since the last unlocking codebase-memory-mcp call; null
/// when the transcript tail holds no such call. Denied attempts do not count.
fn allowanceUsed(a: Allocator, t: Transcript) !?usize {
    var last: ?usize = null;
    for (t.calls, 0..) |call, i| {
        if (call.unlock) last = i;
    }
    var used: usize = 0;
    for (t.calls[(last orelse return null) + 1 ..]) |call| {
        if (inSet(call.id, t.denied)) continue;
        if (try firstBlocked(a, call.command, call.cwd) != null) used += 1;
    }
    return used;
}

// ── codebase-memory-mcp queries ────────────────────────────────────

/// Run an MCP tool and return its parsed result document, or null when the
/// tool failed. Caller frees with yyjson_doc_free.
fn toolResult(srv: *c.cbm_mcp_server_t, tool: [*:0]const u8, args: [*:0]const u8) ?*c.yyjson_doc {
    const envelope = c.cbm_mcp_handle_tool(srv, tool, args) orelse return null;
    defer c.free(envelope);
    const edoc = c.yyjson_read(envelope, std.mem.len(envelope), 0) orelse return null;
    defer c.yyjson_doc_free(edoc);
    const eroot = c.yyjson_doc_get_root(edoc);
    const failed = c.yyjson_obj_get(eroot, "isError");
    if (failed != null and c.yyjson_is_true(failed)) return null;
    const content = c.yyjson_obj_get(eroot, "content");
    const item0 = if (content != null and c.yyjson_is_arr(content)) c.yyjson_arr_get(content, 0) else null;
    const inner = hook.objStr(item0, "text") orelse return null;
    return c.yyjson_read(inner, std.mem.len(inner), 0);
}

fn canonical(a: Allocator, path: []const u8) []const u8 {
    const z = dupeZ(a, path) catch return path;
    var buf: [4096]u8 = undefined;
    if (!c.cbm_canonical_path(z.ptr, &buf, buf.len)) return path;
    return a.dupe(u8, std.mem.sliceTo(&buf, 0)) catch path;
}

const Lookup = union(enum) { unavailable, unindexed, project: []const u8 };

/// The indexed project whose root is `root`.
fn findProject(a: Allocator, srv: *c.cbm_mcp_server_t, root: []const u8) Lookup {
    const doc = toolResult(srv, "list_projects", "{}") orelse return .unavailable;
    defer c.yyjson_doc_free(doc);
    const projects = c.yyjson_obj_get(c.yyjson_doc_get_root(doc), "projects");
    if (projects == null or !c.yyjson_is_arr(projects)) return .unavailable;
    const want = canonical(a, root);
    var iter: c.yyjson_arr_iter = undefined;
    _ = c.yyjson_arr_iter_init(projects, &iter);
    while (c.yyjson_arr_iter_next(&iter)) |p| {
        const root_path = std.mem.span(hook.objStr(p, "root_path") orelse continue);
        const name = hook.objStr(p, "project") orelse continue;
        if (eql(canonical(a, root_path), want)) return .{ .project = a.dupe(u8, std.mem.span(name)) catch return .unavailable };
    }
    return .unindexed;
}

fn longestIdentifier(pattern: []const u8) []const u8 {
    var best: []const u8 = "";
    var i: usize = 0;
    while (i < pattern.len) {
        if (std.ascii.isAlphabetic(pattern[i]) or pattern[i] == '_') {
            const start = i;
            while (i < pattern.len and isIdentChar(pattern[i])) i += 1;
            if (i - start > best.len) best = pattern[start..i];
        } else {
            i += 1;
        }
    }
    return if (best.len >= 4) best[0..@min(best.len, 96)] else "";
}

fn searchCode(a: Allocator, srv: *c.cbm_mcp_server_t, project: []const u8, pattern: []const u8, regex: bool) ?*c.yyjson_doc {
    const mdoc = c.yyjson_mut_doc_new(null) orelse return null;
    defer c.yyjson_mut_doc_free(mdoc);
    const root = c.yyjson_mut_obj(mdoc);
    c.yyjson_mut_doc_set_root(mdoc, root);
    const project_z = dupeZ(a, project) catch return null;
    const pattern_z = dupeZ(a, pattern) catch return null;
    _ = c.yyjson_mut_obj_add_str(mdoc, root, "project", project_z.ptr);
    _ = c.yyjson_mut_obj_add_str(mdoc, root, "pattern", pattern_z.ptr);
    _ = c.yyjson_mut_obj_add_bool(mdoc, root, "regex", regex);
    _ = c.yyjson_mut_obj_add_int(mdoc, root, "limit", REPORT_ROWS);
    const args = c.yyjson_mut_write(mdoc, 0, null) orelse return null;
    defer c.free(args);
    return toolResult(srv, "search_code", args);
}

fn str(v: ?*c.yyjson_val, key: [*:0]const u8) []const u8 {
    return std.mem.span(hook.objStr(v, key) orelse return "");
}

fn int(v: ?*c.yyjson_val, key: [*:0]const u8) i64 {
    return c.yyjson_get_sint(c.yyjson_obj_get(v, key));
}

/// search_code results for the denied pattern as text, or "" when the search
/// could not run.
fn searchCodeReport(a: Allocator, srv: *c.cbm_mcp_server_t, project: []const u8, search: Search) ![]const u8 {
    const pattern = search.pattern orelse return "";
    if (pattern.len == 0) return "";
    var regex = !search.fixed and std.mem.indexOfAny(u8, pattern, ".*+?[](){}|^$\\") != null;
    var query = pattern;
    if (regex) {
        // grep's basic syntax escapes the operators search_code takes bare.
        var plain: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < pattern.len) : (i += 1) {
            if (pattern[i] == '\\' and i + 1 < pattern.len and std.mem.indexOfScalar(u8, "|()", pattern[i + 1]) != null) i += 1;
            try plain.append(a, pattern[i]);
        }
        query = plain.items;
    }
    var doc = searchCode(a, srv, project, query, regex);
    if (doc == null and regex) {
        const ident = longestIdentifier(pattern);
        if (ident.len == 0) return "";
        query = ident;
        regex = false;
        doc = searchCode(a, srv, project, query, regex);
    }
    const result = doc orelse return "";
    defer c.yyjson_doc_free(result);
    const root = c.yyjson_doc_get_root(result);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try std.fmt.allocPrint(a, "search_code(project=\"{s}\", pattern=\"{s}\"{s}): {d} matches, {d} symbols", .{
        project, query, if (regex) ", regex=true" else "", int(root, "total_grep_matches"), int(root, "total_results"),
    }));
    var iter: c.yyjson_arr_iter = undefined;
    const rows = c.yyjson_obj_get(root, "results");
    if (rows != null and c.yyjson_is_arr(rows)) {
        _ = c.yyjson_arr_iter_init(rows, &iter);
        while (c.yyjson_arr_iter_next(&iter)) |r| {
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\n- {s}:{d}-{d} {s} ({s}) match lines ", .{
                str(r, "file"), int(r, "start_line"), int(r, "end_line"), str(r, "qualified_name"), str(r, "label"),
            }));
            const lines = c.yyjson_obj_get(r, "match_lines");
            var n: usize = 0;
            while (n < 6 and lines != null and n < c.yyjson_arr_size(lines)) : (n += 1) {
                try out.appendSlice(a, try std.fmt.allocPrint(a, "{s}{d}", .{ if (n == 0) "" else ",", c.yyjson_get_sint(c.yyjson_arr_get(lines, n)) }));
            }
        }
    }
    const raw = c.yyjson_obj_get(root, "raw_matches");
    if (raw != null and c.yyjson_is_arr(raw)) {
        var n: usize = 0;
        while (n < REPORT_RAW_ROWS and n < c.yyjson_arr_size(raw)) : (n += 1) {
            const m = c.yyjson_arr_get(raw, n);
            const text = str(m, "content");
            try out.appendSlice(a, try std.fmt.allocPrint(a, "\n- {s}:{d} {s}", .{ str(m, "file"), int(m, "line"), text[0..@min(text.len, 160)] }));
        }
    }
    return out.items[0..@min(out.items.len, REPORT_CAP)];
}

// ── Decision output ────────────────────────────────────────────────

const RULE_TAIL =
    "Read a symbol with get_code_snippet(qualified_name=...), callers/callees with trace_path, " ++
    "definitions with search_graph. Not blocked: non-code files, a single named file, older " ++
    "revisions (git grep <pattern> <ref>), and paths outside the repository.";

/// The PreToolUse deny payload for `reason` (malloc'd), or null.
fn denyJson(a: Allocator, reason: []const u8) ?[*:0]u8 {
    const reason_z = dupeZ(a, reason) catch return null;
    const doc = c.yyjson_mut_doc_new(null) orelse return null;
    defer c.yyjson_mut_doc_free(doc);
    const root = c.yyjson_mut_obj(doc);
    c.yyjson_mut_doc_set_root(doc, root);
    const hso = c.yyjson_mut_obj(doc);
    _ = c.yyjson_mut_obj_add_str(doc, hso, "hookEventName", "PreToolUse");
    _ = c.yyjson_mut_obj_add_str(doc, hso, "permissionDecision", "deny");
    _ = c.yyjson_mut_obj_add_str(doc, hso, "permissionDecisionReason", reason_z.ptr);
    _ = c.yyjson_mut_obj_add_val(doc, root, "hookSpecificOutput", hso);
    return c.yyjson_mut_write(doc, 0, null);
}

// Once a denial is decided, running out of time must not turn it into an
// allow: the deadline handler writes this prepared denial (the one without
// search_code results) before exiting.
var fallback_ptr: ?[*]const u8 = null;
var fallback_len: usize = 0;

fn deadlineExit(_: std.posix.SIG) callconv(.c) void {
    if (fallback_ptr) |p| _ = std.c.write(1, p, fallback_len);
    std.c._exit(0);
}

fn emitDeny(json: ?[*:0]u8) void {
    hook.disarmDeadline();
    const text = json orelse return;
    _ = c.fputs(text, interop.stdout());
    _ = c.fflush(interop.stdout());
}

fn guard(a: Allocator) !void {
    const input = hook.readStdin() orelse return;
    defer c.free(input);
    const doc = c.yyjson_read(input, std.mem.len(input), 0) orelse return;
    defer c.yyjson_doc_free(doc);
    const root = c.yyjson_doc_get_root(doc);

    if (!eql(std.mem.span(hook.objStr(root, "tool_name") orelse return), "Bash")) return;
    const command = std.mem.span(hook.objStr(c.yyjson_obj_get(root, "tool_input"), "command") orelse return);
    var cwdbuf: [4096]u8 = undefined;
    var cwd = hook.objStr(root, "cwd");
    if (cwd == null or cwd.?[0] != '/') {
        if (c.getcwd(&cwdbuf, cwdbuf.len) == null) return;
        cwd = @ptrCast(&cwdbuf);
    }

    const hit = (try firstBlocked(a, command, std.mem.span(cwd.?))) orelse return;
    const transcript = try readTranscript(a, hook.objStr(root, "transcript_path") orelse return);
    if (try allowanceUsed(a, transcript)) |used| {
        if (used < ALLOWANCE) return;
    }

    const srv = c.cbm_mcp_server_new() orelse return;
    defer c.cbm_mcp_server_free(srv);
    switch (findProject(a, srv, hit.root)) {
        .unavailable => return,
        .unindexed => emitDeny(denyJson(a, try std.fmt.allocPrint(a, MARKER ++ " {s} is not indexed in codebase-memory-mcp. " ++
            "Call index_repository(repo_path=\"{s}\") now, then search with codebase-memory-mcp: search_graph for " ++
            "definitions, search_code for text, trace_path for callers/callees, get_code_snippet to read a " ++
            "symbol. A codebase-memory-mcp call allows the next {d} recursive searches.", .{ hit.root, hit.root, ALLOWANCE }))),
        .project => |project| {
            const head = try std.fmt.allocPrint(a, MARKER ++ " Recursive code search in {s} is blocked: no codebase-memory-mcp call " ++
                "in the last {d} searches. A codebase-memory-mcp call (other than list_projects/index_status) " ++
                "allows the next {d}.", .{ hit.root, ALLOWANCE, ALLOWANCE });
            const plain = denyJson(a, try std.fmt.allocPrint(a, "{s}\n\n" ++ RULE_TAIL, .{head}));
            if (plain) |p| {
                fallback_len = std.mem.len(p);
                fallback_ptr = p;
            }
            const report = searchCodeReport(a, srv, project, try parseSearch(a, hit.words)) catch "";
            if (report.len == 0) return emitDeny(plain);
            emitDeny(denyJson(a, try std.fmt.allocPrint(a, "{s} " ++ ANSWER_MARKER ++ "\n\n{s}\n\n" ++ RULE_TAIL, .{ head, report })));
        },
    }
}

pub export fn cbm_cmd_hook_guard() c_int {
    if (is_windows) return 0; // not supported: the command always runs
    hook.armDeadline(DEADLINE_MS, deadlineExit);
    // The guard writes one JSON object to stdout and nothing else; git and
    // index-store diagnostics must not reach the hook's stderr.
    _ = c.freopen("/dev/null", "w", interop.stderr());
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    guard(arena.allocator()) catch {};
    return 0;
}
