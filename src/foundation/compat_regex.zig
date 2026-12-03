//! compat_regex.zig — Portable regular expression implementation.
//!
//! Implements src/foundation/compat_regex.h.
//! POSIX: direct wrappers around <regex.h>.
//! Windows: vendored TRE regex library (BSD-licensed).

const builtin = @import("builtin");
const std = @import("std");
const c = @import("c");

const is_windows = builtin.os.tag == .windows;

const regcomp = if (is_windows) c.tre_regcomp else c.regcomp;
const regexec = if (is_windows) c.tre_regexec else c.regexec;
const regfree = if (is_windows) c.tre_regfree else c.regfree;

const MAX_MATCHES = 32;
const REGEX_GROUP_DEPTH_MAX = 64;

// Compile-size guard (shared by POSIX libc and Windows TRE).
// Both backends expand bounded repetition X{m,n} at compile time (nested
// intervals multiply) and charge K-way alternations ~K^2 position-set entries.
// Size patterns in one linear pass with saturating arithmetic and refuse
// oversized ones with CBM_REG_ETOOBIG before the platform compiler allocates.

const RegexFrame = struct {
    total: u64 = 0, // units in this group so far; includes `last`
    last: u64 = 0, // units of the element a following quantifier applies to
    branches: u64 = 1, // alternatives in this group: 1 + count of '|'

    fn atom(self: *RegexFrame, cost: u64) void {
        self.total +|= cost;
        self.last = cost;
    }

    fn repeatLast(self: *RegexFrame, copies: u64) void {
        const grown = self.last *| copies;
        self.total = (self.total -| self.last) +| grown;
        self.last = grown;
    }

    fn units(self: *const RegexFrame) u64 {
        const alternation = (self.branches *| self.branches) / 8;
        const sum = self.total +| alternation;
        return if (sum != 0) sum else 1;
    }
};

/// Skip the bracket expression opening at p[i] == '['. Returns the index just
/// past its closing ']', or the end of the string when unterminated.
fn skipBracket(p: [*:0]const u8, i: usize) usize {
    var j = i + 1;
    if (p[j] == '^') j += 1;
    if (p[j] == ']') j += 1;
    while (p[j] != 0 and p[j] != ']') {
        if (p[j] == '[' and (p[j + 1] == ':' or p[j + 1] == '=' or p[j + 1] == '.')) {
            const close = p[j + 1];
            var k = j + 2;
            while (p[k] != 0 and !(p[k] == close and p[k + 1] == ']')) {
                k += 1;
            }
            j = if (p[k] != 0) k + 2 else k;
        } else {
            j += 1;
        }
    }
    return if (p[j] != 0) j + 1 else j;
}

fn parseDigits(p: [*:0]const u8, i: *usize, value: *u64) bool {
    var any = false;
    value.* = 0;
    while (p[i.*] >= '0' and p[i.*] <= '9') {
        value.* = (value.* *| 10) +| @as(u64, p[i.*] - '0');
        i.* += 1;
        any = true;
    }
    return any;
}

const Interval = struct { copies: u64, end: usize };

fn parseInterval(p: [*:0]const u8, start: usize, extended: bool) ?Interval {
    var i = start;
    var lower: u64 = 0;
    var upper: u64 = 0;
    const has_lower = parseDigits(p, &i, &lower);
    var has_upper = false;
    if (p[i] == ',') {
        i += 1;
        has_upper = parseDigits(p, &i, &upper);
    } else {
        if (!has_lower) return null;
        upper = lower;
        has_upper = true;
    }
    if (extended) {
        if (p[i] != '}') return null;
        i += 1;
    } else {
        if (p[i] != '\\' or p[i + 1] != '}') return null;
        i += 2;
    }
    const n = if (has_upper) @max(lower, upper) else lower;
    return .{ .copies = if (n != 0) n else 1, .end = i };
}

fn isBreOp(ch: u8) bool {
    return switch (ch) {
        '(', ')', '{', '|', '+', '?' => true,
        else => false,
    };
}

fn isEreOp(ch: u8) bool {
    return switch (ch) {
        '(', ')', '{', '|', '*', '+', '?' => true,
        else => false,
    };
}

pub export fn cbm_regcomp_estimate_units(pattern_opt: ?[*:0]const u8, flags: c_int) u64 {
    const p = pattern_opt orelse return 1;
    const extended = (flags & c.CBM_REG_EXTENDED) != 0;
    var frames: [REGEX_GROUP_DEPTH_MAX]RegexFrame = undefined;
    var depth: usize = 0;
    frames[0] = .{};

    var i: usize = 0;
    while (p[i] != 0) {
        const ch = p[i];
        if (ch == '[') {
            i = skipBracket(p, i);
            frames[depth].atom(1);
            continue;
        }
        var op: u8 = 0;
        var len: usize = 1;
        if (ch == '\\') {
            len = if (p[i + 1] != 0) 2 else 1;
            if (!extended and len == 2 and isBreOp(p[i + 1])) {
                op = p[i + 1];
            }
        } else if (if (extended) isEreOp(ch) else ch == '*') {
            op = ch;
        }
        const f = &frames[depth];
        switch (op) {
            '(' => {
                if (depth + 1 >= REGEX_GROUP_DEPTH_MAX) return std.math.maxInt(u64);
                depth += 1;
                frames[depth] = .{};
            },
            ')' => {
                if (depth == 0) {
                    f.atom(1);
                } else {
                    const u = f.units();
                    depth -= 1;
                    frames[depth].atom(u);
                }
            },
            '|' => {
                f.branches +|= 1;
                f.last = 0;
            },
            '{' => {
                if (parseInterval(p, i + len, extended)) |iv| {
                    f.repeatLast(iv.copies);
                    i = iv.end;
                    continue;
                }
                f.atom(1);
            },
            '*', '+', '?' => {}, // unbounded or optional repetition is not expanded
            else => f.atom(1),
        }
        i += len;
    }
    while (depth > 0) {
        const u = frames[depth].units();
        depth -= 1;
        frames[depth].atom(u);
    }
    return frames[0].units();
}

fn regexCompileGuard(pattern: [*:0]const u8, flags: c_int) c_int {
    var len: usize = 0;
    while (len <= c.CBM_REGEX_PATTERN_MAX_BYTES and pattern[len] != 0) {
        len += 1;
    }
    if (len > c.CBM_REGEX_PATTERN_MAX_BYTES) return c.CBM_REG_ETOOBIG;
    if (cbm_regcomp_estimate_units(pattern, flags) > c.CBM_REGEX_COMPILE_BUDGET_UNITS) {
        return c.CBM_REG_ETOOBIG;
    }
    return c.CBM_REG_OK;
}

comptime {
    // Our opaque buffer must be large enough for the platform's regex_t.
    // If this fires, increase cbm_regex_t.opaque size. glibc's regex_t has
    // bitfields, so translate-c gives an opaque type with no size here; the
    // same check in c_shim.c covers every platform.
    if (@typeInfo(c.regex_t) != .@"opaque" and @sizeOf(c.regex_t) > @sizeOf(c.cbm_regex_t)) {
        @compileError("cbm_regex_t opaque buffer too small for regex_t");
    }
}

/// The regex_t stored in the opaque buffer. cbm_regex_t is a char array, so
/// its alignment is 1; like the C cast, this does not check alignment.
fn regexOf(r: *const c.cbm_regex_t) *c.regex_t {
    @setRuntimeSafety(false);
    return @ptrCast(@alignCast(@constCast(&r.@"opaque")));
}

fn translateFlags(flags: c_int) c_int {
    var out: c_int = 0;
    if (flags & c.CBM_REG_EXTENDED != 0) out |= c.REG_EXTENDED;
    if (flags & c.CBM_REG_ICASE != 0) out |= c.REG_ICASE;
    if (flags & c.CBM_REG_NOSUB != 0) out |= c.REG_NOSUB;
    if (flags & c.CBM_REG_NEWLINE != 0) out |= c.REG_NEWLINE;
    if (!is_windows and @hasDecl(c, "REG_ENHANCED")) {
        if (flags & c.CBM_REG_ENHANCED != 0) out |= c.REG_ENHANCED;
    }
    return out;
}

pub export fn cbm_regcomp(r: *c.cbm_regex_t, pattern: ?[*:0]const u8, flags: c_int) c_int {
    const pat = pattern orelse return c.CBM_REG_NOMATCH;
    const refused = regexCompileGuard(pat, flags);
    if (refused != c.CBM_REG_OK) return refused;
    const rc = regcomp(regexOf(r), pat, translateFlags(flags));
    return if (rc == 0) c.CBM_REG_OK else rc;
}

pub export fn cbm_regexec(r: *const c.cbm_regex_t, str: ?[*:0]const u8, nmatch: c_int, matches: ?[*]c.cbm_regmatch_t, eflags: c_int) c_int {
    const re = regexOf(r);
    const out = matches orelse {
        const rc = regexec(re, str, 0, null, eflags);
        return if (rc == 0) c.CBM_REG_OK else c.CBM_REG_NOMATCH;
    };
    if (nmatch <= 0) {
        const rc = regexec(re, str, 0, null, eflags);
        return if (rc == 0) c.CBM_REG_OK else c.CBM_REG_NOMATCH;
    }

    // Map through the platform regmatch_t
    var pmatch: [MAX_MATCHES]c.regmatch_t = undefined;
    const n: usize = @intCast(@min(nmatch, MAX_MATCHES));
    const rc = regexec(re, str, n, &pmatch, eflags);
    if (rc != 0) return c.CBM_REG_NOMATCH;
    for (out[0..n], pmatch[0..n]) |*dst, src| {
        dst.rm_so = @truncate(src.rm_so);
        dst.rm_eo = @truncate(src.rm_eo);
    }
    return c.CBM_REG_OK;
}

pub export fn cbm_regfree(r: *c.cbm_regex_t) void {
    regfree(regexOf(r));
}
