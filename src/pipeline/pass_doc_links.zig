//! pass_doc_links.zig — Link doc-comment references to the symbols they name.
//!
//! Pre-dump pass. Scans each documented node's `docstring` property for
//! per-language symbol references (C#, Go, Java, Kotlin, Rust, Perl,
//! TypeScript/JavaScript, PHP, and C/C++), resolves each reference to a
//! definition node only when it names exactly one definition (ambiguous names
//! produce no edge), emits `MENTIONS` edges, and stamps a `doc_links` summary
//! (`found`, `linked`, `unresolved`) on the `Project` node for `index_status`.

const std = @import("std");
const c = @import("c");
const interop = @import("../foundation/interop.zig");
const util = @import("util.zig");

const CStr = util.CStr;
const MutStr = util.MutStr;
const ix = util.ix;
const Node = c.cbm_gbuf_node_t;
const Gbuf = c.cbm_gbuf_t;
const Ctx = c.cbm_pipeline_ctx_t;
const gpa = std.heap.c_allocator;

const MAX_REF_LEN = 256;
const MAX_REFS_PER_DOC = 128;

const DocRef = struct {
    buf: [MAX_REF_LEN]u8 = undefined,
    len: usize = 0,
    local_only: bool = false,

    fn slice(self: *const DocRef) []const u8 {
        return self.buf[0..self.len];
    }

    fn cstr(self: *const DocRef) [*:0]const u8 {
        return self.buf[0..self.len :0];
    }
};

const RefList = struct {
    items: std.ArrayList(DocRef) = .empty,

    fn deinit(self: *RefList) void {
        self.items.deinit(gpa);
    }

    fn add(self: *RefList, text: []const u8, local_only: bool) void {
        if (text.len == 0 or text.len >= MAX_REF_LEN or self.items.items.len >= MAX_REFS_PER_DOC) return;
        for (self.items.items) |*existing| {
            if (existing.local_only == local_only and std.mem.eql(u8, existing.slice(), text)) return;
        }
        var item: DocRef = .{ .len = text.len, .local_only = local_only };
        @memcpy(item.buf[0..text.len], text);
        item.buf[text.len] = 0;
        self.items.append(gpa, item) catch {};
    }
};

// ── Language helpers ────────────────────────────────────────────────

fn isSupportedDocLang(lang: c.CBMLanguage) bool {
    return switch (lang) {
        c.CBM_LANG_CSHARP,
        c.CBM_LANG_GO,
        c.CBM_LANG_JAVA,
        c.CBM_LANG_KOTLIN,
        c.CBM_LANG_RUST,
        c.CBM_LANG_PERL,
        c.CBM_LANG_TYPESCRIPT,
        c.CBM_LANG_TSX,
        c.CBM_LANG_JAVASCRIPT,
        c.CBM_LANG_PHP,
        c.CBM_LANG_C,
        c.CBM_LANG_CPP,
        => true,
        else => false,
    };
}

fn langFromFilePath(file_path: CStr) c.CBMLanguage {
    if (file_path == null or file_path[0] == 0) return c.CBM_LANG_COUNT;
    const slash: CStr = c.strrchr(file_path, '/');
    const base: CStr = if (slash != null) slash + 1 else file_path;
    return c.cbm_language_for_filename(base);
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isNoiseWord(w: []const u8) bool {
    const words = [_][]const u8{
        "true",
        "false",
        "null",
        "nil",
        "none",
        "None",
        "void",
        "int",
        "uint",
        "bool",
        "byte",
        "char",
        "float",
        "double",
        "str",
        "string",
        "String",
        "self",
        "Self",
        "this",
        "super",
        "return",
        "error",
        "err",
        "ok",
        "Ok",
        "Err",
        "Some",
        "Option",
        "Result",
        "Vec",
        "Box",
        "Map",
        "List",
        "Set",
        "Object",
        "Array",
        "Promise",
        "undefined",
        "NaN",
        "TODO",
        "FIXME",
        "NOTE",
        "XXX",
        "HACK",
        "var",
        "let",
        "const",
        "func",
        "function",
        "class",
        "struct",
        "enum",
        "trait",
        "interface",
        "type",
        "package",
        "import",
        "export",
        "public",
        "private",
        "static",
        "async",
        "await",
        "sizeof",
        "typeof",
        "if",
        "else",
        "for",
        "while",
        "switch",
        "case",
        "break",
        "continue",
        "default",
        "new",
        "delete",
        "try",
        "catch",
        "finally",
        "throw",
        "throws",
        "yield",
        "match",
        "mut",
        "ref",
        "impl",
        "pub",
        "mod",
        "use",
        "crate",
        "fn",
        "sub",
        "my",
        "our",
        "local",
        "undef",
        "int8",
        "int16",
        "int32",
        "int64",
        "uint8",
        "uint16",
        "uint32",
        "uint64",
        "i8",
        "i16",
        "i32",
        "i64",
        "u8",
        "u16",
        "u32",
        "u64",
        "f32",
        "f64",
        "usize",
        "isize",
        "size_t",
        "NULL",
        "EOF",
        "stdin",
        "stdout",
        "stderr",
        "argv",
        "argc",
        "any",
        "unknown",
        "never",
        "number",
        "boolean",
        "symbol",
        "bigint",
        "object",
        "mixed",
        "callable",
        "iterable",
        "array",
        "resource",
        "include",
        "define",
        "ifdef",
        "ifndef",
        "endif",
        "pragma",
        "elif",
        "warning",
    };
    for (words) |nw| {
        if (std.mem.eql(u8, w, nw)) return true;
    }
    return false;
}

fn isUrlLike(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "http://") or
        std.mem.startsWith(u8, s, "https://") or
        std.mem.startsWith(u8, s, "ftp://") or
        std.mem.startsWith(u8, s, "mailto:") or
        std.mem.startsWith(u8, s, "www.");
}

fn startsWithIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (hay.len < needle.len) return false;
    for (hay[0..needle.len], needle) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

// ── Reference normalization ─────────────────────────────────────────

fn stripRustDisambiguator(s: []const u8) []const u8 {
    const prefixes = [_][]const u8{
        "struct@",
        "enum@",
        "trait@",
        "fn@",
        "mod@",
        "type@",
        "macro@",
        "const@",
        "static@",
        "union@",
        "derive@",
        "prim@",
        "value@",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, s, p)) return s[p.len..];
    }
    return s;
}

fn normalizeAndAdd(raw_in: []const u8, lang: c.CBMLanguage, out: *RefList) void {
    var s = std.mem.trim(u8, raw_in, " \t\r\n`'\"");
    if (s.len == 0 or isUrlLike(s)) return;

    var local_only = false;

    switch (lang) {
        c.CBM_LANG_CSHARP => {
            // Strip XML doc member prefix: T:, M:, P:, F:, E:, N:, !:
            if (s.len >= 3 and s[1] == ':' and std.mem.indexOfScalar(u8, "TMPFEN!", s[0]) != null) {
                s = s[2..];
            }
            if (std.mem.indexOfScalar(u8, s, '(')) |p| s = s[0..p];
        },
        c.CBM_LANG_RUST => {
            s = stripRustDisambiguator(s);
            if (std.mem.startsWith(u8, s, "crate::")) {
                s = s[7..];
            } else if (std.mem.startsWith(u8, s, "self::")) {
                s = s[6..];
            } else if (std.mem.startsWith(u8, s, "super::")) {
                s = s[7..];
            }
            if (std.mem.endsWith(u8, s, "()")) s = s[0 .. s.len - 2];
            if (s.len > 0 and s[s.len - 1] == '!') s = s[0 .. s.len - 1];
            if (std.mem.indexOf(u8, s, "::<")) |tf| s = s[0..tf];
        },
        c.CBM_LANG_GO => {
            if (s.len > 0 and s[0] == '*') s = s[1..];
            if (std.mem.endsWith(u8, s, "()")) s = s[0 .. s.len - 2];
        },
        c.CBM_LANG_JAVA, c.CBM_LANG_TYPESCRIPT, c.CBM_LANG_TSX, c.CBM_LANG_JAVASCRIPT => {
            if (std.mem.indexOfScalar(u8, s, '(')) |p| s = s[0..p];
            if (s.len > 0 and s[0] == '#') {
                local_only = true;
                s = s[1..];
            }
        },
        c.CBM_LANG_PHP => {
            if (std.mem.indexOfScalar(u8, s, '(')) |p| s = s[0..p];
            if (s.len > 0 and s[0] == '$') return; // bare PHP variable
            while (s.len > 0 and s[0] == '\\') s = s[1..];
        },
        c.CBM_LANG_PERL => {
            if (std.mem.indexOfScalar(u8, s, '(')) |p| {
                // Skip manpage references like perlfunc(1), allow sub().
                if (p + 1 < s.len and std.ascii.isDigit(s[p + 1])) return;
                s = s[0..p];
            }
            if (s.len > 0 and s[0] == '/') {
                local_only = true;
                s = s[1..];
            }
        },
        c.CBM_LANG_KOTLIN, c.CBM_LANG_C, c.CBM_LANG_CPP => {
            if (std.mem.indexOfScalar(u8, s, '(')) |p| s = s[0..p];
            while (s.len > 0 and (s[0] == ':' or s[0] == '#' or s[0] == '&')) s = s[1..];
        },
        else => return,
    }

    // Strip trailing punctuation left over from prose.
    s = std.mem.trimEnd(u8, s, ".,;:!?)");
    if (s.len == 0) return;

    // Normalize separators (::, #, \, /, ~) and strip generic brackets (<...>, {...}, `N).
    var norm: [MAX_REF_LEN]u8 = undefined;
    var nlen: usize = 0;
    var i: usize = 0;
    var angle_depth: usize = 0;
    var brace_depth: usize = 0;
    while (i < s.len) {
        const ch = s[i];
        if (ch == '<') {
            angle_depth += 1;
            i += 1;
            continue;
        }
        if (ch == '>') {
            if (angle_depth == 0) return;
            angle_depth -= 1;
            i += 1;
            continue;
        }
        if (ch == '{') {
            brace_depth += 1;
            i += 1;
            continue;
        }
        if (ch == '}') {
            if (brace_depth == 0) return;
            brace_depth -= 1;
            i += 1;
            continue;
        }
        if (angle_depth > 0 or brace_depth > 0) {
            i += 1;
            continue;
        }
        // C# generic arity suffix: Foo`1
        if (lang == c.CBM_LANG_CSHARP and ch == '`') {
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            continue;
        }
        // Perl quoted section name inside L<Foo/"bar">
        if (lang == c.CBM_LANG_PERL and ch == '"') {
            i += 1;
            continue;
        }
        // PHP static property Class::$prop -> Class.prop
        if (lang == c.CBM_LANG_PHP and ch == '$' and nlen > 0 and norm[nlen - 1] == '.') {
            i += 1;
            continue;
        }
        if (ch == ':' and i + 1 < s.len and s[i + 1] == ':') {
            if (nlen > 0 and norm[nlen - 1] != '.') {
                if (nlen >= norm.len - 1) return;
                norm[nlen] = '.';
                nlen += 1;
            }
            i += 2;
            continue;
        }
        if (ch == '.' or ch == '#' or ch == '\\' or ch == '/' or ch == '~') {
            if (nlen > 0 and norm[nlen - 1] != '.') {
                if (nlen >= norm.len - 1) return;
                norm[nlen] = '.';
                nlen += 1;
            }
            i += 1;
            continue;
        }
        if (!isIdentChar(ch)) return;
        if (nlen >= norm.len - 1) return;
        norm[nlen] = ch;
        nlen += 1;
        i += 1;
    }
    if (angle_depth != 0 or brace_depth != 0) return;
    while (nlen > 0 and norm[nlen - 1] == '.') nlen -= 1;
    if (nlen == 0) return;

    const final_ref = norm[0..nlen];
    // Validate every dot-separated segment.
    var seg_count: usize = 0;
    var seg_it = std.mem.splitScalar(u8, final_ref, '.');
    while (seg_it.next()) |seg| {
        if (seg.len == 0 or !isIdentStart(seg[0])) return;
        seg_count += 1;
    }
    if (seg_count == 0) return;
    if (seg_count == 1) {
        if (final_ref.len < 2 or isNoiseWord(final_ref)) return;
    }
    out.add(final_ref, local_only);
}

// ── Fenced code block filter ────────────────────────────────────────

fn lineStartsFence(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '/' or line[i] == '*' or line[i] == '#' or line[i] == '!')) : (i += 1) {}
    const rest = line[i..];
    return std.mem.startsWith(u8, rest, "```") or std.mem.startsWith(u8, rest, "~~~");
}

// ── Shared token scanners ───────────────────────────────────────────

/// Read a reference token starting at text[pos], allowing balanced parens
/// (e.g. `Foo#bar(int, String)`) and stopping at whitespace, `}`, `|`, or line end.
fn readTagTarget(text: []const u8, start: usize, stop_at_brace: bool, stop_at_pipe: bool) struct { slice: []const u8, end: usize } {
    var i = start;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
    const tok_start = i;
    var paren_depth: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '\n' or ch == '\r') break;
        if (stop_at_brace and ch == '}' and paren_depth == 0) break;
        if (stop_at_pipe and ch == '|' and paren_depth == 0) break;
        if (ch == '(') {
            paren_depth += 1;
        } else if (ch == ')') {
            if (paren_depth == 0) break;
            paren_depth -= 1;
        } else if ((ch == ' ' or ch == '\t') and paren_depth == 0) {
            break;
        }
        i += 1;
    }
    return .{ .slice = text[tok_start..i], .end = i };
}

fn scanBackticks(line: []const u8, lang: c.CBMLanguage, out: *RefList) void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != '`') {
            i += 1;
            continue;
        }
        // Skip multi-backtick spans (`` or ```).
        if (i + 1 < line.len and line[i + 1] == '`') {
            while (i < line.len and line[i] == '`') : (i += 1) {}
            continue;
        }
        const start = i + 1;
        if (std.mem.indexOfScalarPos(u8, line, start, '`')) |end| {
            normalizeAndAdd(line[start..end], lang, out);
            i = end + 1;
        } else {
            break;
        }
    }
}

fn scanInlineBraceTags(line: []const u8, tags: []const []const u8, stop_at_pipe: bool, lang: c.CBMLanguage, out: *RefList) void {
    var i: usize = 0;
    while (i + 2 < line.len) {
        if (line[i] == '{' and line[i + 1] == '@') {
            var matched: ?usize = null;
            for (tags) |tag| {
                const after = i + 2 + tag.len;
                if (after < line.len and std.mem.eql(u8, line[i + 2 .. after], tag) and (line[after] == ' ' or line[after] == '\t')) {
                    matched = after;
                    break;
                }
            }
            if (matched) |after_tag| {
                const tok = readTagTarget(line, after_tag, true, stop_at_pipe);
                if (tok.slice.len > 0) normalizeAndAdd(tok.slice, lang, out);
                i = tok.end;
                continue;
            }
        }
        i += 1;
    }
}

fn scanBlockTags(line: []const u8, prefix_chars: []const u8, tags: []const []const u8, lang: c.CBMLanguage, out: *RefList) void {
    var i: usize = 0;
    while (i + 2 < line.len) {
        if (std.mem.indexOfScalar(u8, prefix_chars, line[i]) != null and (i == 0 or (!isIdentChar(line[i - 1]) and line[i - 1] != '{'))) {
            var matched: ?usize = null;
            for (tags) |tag| {
                const after = i + 1 + tag.len;
                if (after < line.len and std.mem.eql(u8, line[i + 1 .. after], tag) and (line[after] == ' ' or line[after] == '\t')) {
                    matched = after;
                    break;
                }
            }
            if (matched) |after_tag| {
                var j = after_tag;
                while (j < line.len and (line[j] == ' ' or line[j] == '\t')) : (j += 1) {}
                if (j < line.len and line[j] != '"' and line[j] != '<' and line[j] != '{') {
                    const tok = readTagTarget(line, j, false, false);
                    if (tok.slice.len > 0) normalizeAndAdd(tok.slice, lang, out);
                    i = tok.end;
                    continue;
                }
            }
        }
        i += 1;
    }
}

fn scanCSharpXmlCref(line: []const u8, out: *RefList) void {
    var i: usize = 0;
    while (i + 6 < line.len) {
        if (startsWithIgnoreCase(line[i..], "cref") and (i == 0 or !isIdentChar(line[i - 1]))) {
            var j = i + 4;
            while (j < line.len and (line[j] == ' ' or line[j] == '\t')) : (j += 1) {}
            if (j < line.len and line[j] == '=') {
                j += 1;
                while (j < line.len and (line[j] == ' ' or line[j] == '\t')) : (j += 1) {}
                if (j < line.len and (line[j] == '"' or line[j] == '\'')) {
                    const quote = line[j];
                    const start = j + 1;
                    if (std.mem.indexOfScalarPos(u8, line, start, quote)) |end| {
                        normalizeAndAdd(line[start..end], c.CBM_LANG_CSHARP, out);
                        i = end + 1;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }
}

fn scanBracketLinks(line: []const u8, lang: c.CBMLanguage, allow_paren_target: bool, allow_ref_def: bool, out: *RefList) void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] != '[') {
            i += 1;
            continue;
        }
        if (i > 0 and (line[i - 1] == '\\' or line[i - 1] == '!')) {
            i += 1;
            continue;
        }
        const close = std.mem.indexOfScalarPos(u8, line, i + 1, ']') orelse break;
        const inner = line[i + 1 .. close];
        const next = close + 1;
        if (next < line.len and line[next] == '[') {
            // [label][target]
            if (std.mem.indexOfScalarPos(u8, line, next + 1, ']')) |close2| {
                const target = line[next + 1 .. close2];
                if (target.len > 0) {
                    normalizeAndAdd(target, lang, out);
                } else {
                    normalizeAndAdd(inner, lang, out);
                }
                i = close2 + 1;
                continue;
            }
        } else if (next < line.len and line[next] == '(') {
            // [label](target)
            if (std.mem.indexOfScalarPos(u8, line, next + 1, ')')) |close2| {
                if (allow_paren_target) {
                    const target = std.mem.trim(u8, line[next + 1 .. close2], " \t");
                    if (target.len > 0 and target[0] != '#' and !isUrlLike(target) and
                        !std.mem.endsWith(u8, target, ".md") and !std.mem.endsWith(u8, target, ".html"))
                    {
                        normalizeAndAdd(target, lang, out);
                    }
                }
                i = close2 + 1;
                continue;
            }
        } else if (next < line.len and line[next] == ':') {
            // [label]: Target (rustdoc reference link definition)
            if (allow_ref_def) {
                const tok = readTagTarget(line, next + 1, false, false);
                if (tok.slice.len > 0 and !isUrlLike(tok.slice)) {
                    normalizeAndAdd(tok.slice, lang, out);
                }
                i = tok.end;
                continue;
            }
            i = next + 1;
            continue;
        } else {
            // Bare [Target]
            normalizeAndAdd(inner, lang, out);
        }
        i = close + 1;
    }
}

fn scanJavaCodeTags(line: []const u8, out: *RefList) void {
    var i: usize = 0;
    while (i + 13 <= line.len) {
        if (startsWithIgnoreCase(line[i..], "<code>")) {
            const start = i + 6;
            var j = start;
            while (j + 7 <= line.len) : (j += 1) {
                if (startsWithIgnoreCase(line[j..], "</code>")) {
                    normalizeAndAdd(line[start..j], c.CBM_LANG_JAVA, out);
                    i = j + 7;
                    break;
                }
            } else break;
            continue;
        }
        i += 1;
    }
}

fn scanPerlPodTag(line: []const u8, tag: u8, split_pipe: bool, out: *RefList) void {
    var i: usize = 0;
    while (i + 3 < line.len) {
        if (line[i] == tag and line[i + 1] == '<' and (i == 0 or !isIdentChar(line[i - 1]))) {
            // Count opening '<' (POD allows L<< ... >>).
            var angles: usize = 1;
            while (i + 1 + angles < line.len and line[i + 1 + angles] == '<') : (angles += 1) {}
            const start = i + 1 + angles;
            var j = start;
            var found_end: ?usize = null;
            while (j + angles <= line.len) : (j += 1) {
                var all_gt = true;
                for (0..angles) |k| {
                    if (line[j + k] != '>') {
                        all_gt = false;
                        break;
                    }
                }
                if (all_gt) {
                    found_end = j;
                    break;
                }
            }
            if (found_end) |end| {
                var body = std.mem.trim(u8, line[start..end], " \t");
                if (split_pipe) {
                    if (std.mem.indexOfScalar(u8, body, '|')) |pipe| {
                        body = std.mem.trim(u8, body[pipe + 1 ..], " \t");
                    }
                }
                normalizeAndAdd(body, c.CBM_LANG_PERL, out);
                i = end + angles;
                continue;
            }
        }
        i += 1;
    }
}

fn scanCDocExtras(line: []const u8, lang: c.CBMLanguage, out: *RefList) void {
    // 1. Doxygen `#symbol` (not preceded by ident char, not `#include`/`#define`/etc.).
    var i: usize = 0;
    while (i + 2 < line.len) {
        if (line[i] == '#' and (i == 0 or (!isIdentChar(line[i - 1]) and line[i - 1] != '#')) and isIdentStart(line[i + 1])) {
            var j = i + 1;
            while (j < line.len and (isIdentChar(line[j]) or (line[j] == ':' and j + 1 < line.len and line[j + 1] == ':'))) {
                if (line[j] == ':') {
                    j += 2;
                } else {
                    j += 1;
                }
            }
            normalizeAndAdd(line[i + 1 .. j], lang, out);
            i = j;
            continue;
        }
        i += 1;
    }
    // 2. Kernel-doc / C doc `func_name()` pattern.
    i = 0;
    while (i < line.len) {
        if (isIdentStart(line[i]) and (i == 0 or !isIdentChar(line[i - 1]))) {
            var j = i;
            while (j < line.len) {
                if (isIdentChar(line[j])) {
                    j += 1;
                } else if (line[j] == ':' and j + 1 < line.len and line[j + 1] == ':') {
                    j += 2;
                } else {
                    break;
                }
            }
            if (j + 1 < line.len and line[j] == '(' and line[j + 1] == ')') {
                normalizeAndAdd(line[i..j], lang, out);
                i = j + 2;
                continue;
            }
            i = j;
            continue;
        }
        i += 1;
    }
}

fn extractDocRefs(lang: c.CBMLanguage, doc: []const u8, out: *RefList) void {
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, doc, '\n');
    while (lines.next()) |line| {
        if (lineStartsFence(line)) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;

        switch (lang) {
            c.CBM_LANG_CSHARP => {
                scanCSharpXmlCref(line, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_GO => {
                scanBracketLinks(line, lang, false, false, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_JAVA => {
                scanInlineBraceTags(line, &.{ "link", "linkplain", "value" }, false, lang, out);
                scanBlockTags(line, "@", &.{ "see", "throws", "exception" }, lang, out);
                scanJavaCodeTags(line, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_KOTLIN => {
                scanBracketLinks(line, lang, false, false, out);
                scanBlockTags(line, "@", &.{ "see", "throws", "exception", "sample" }, lang, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_RUST => {
                scanBracketLinks(line, lang, true, true, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_PERL => {
                scanPerlPodTag(line, 'L', true, out);
                scanPerlPodTag(line, 'C', false, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_TYPESCRIPT, c.CBM_LANG_TSX, c.CBM_LANG_JAVASCRIPT => {
                scanInlineBraceTags(line, &.{ "link", "linkcode", "linkplain" }, true, lang, out);
                scanBlockTags(line, "@", &.{"see"}, lang, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_PHP => {
                scanInlineBraceTags(line, &.{ "see", "link" }, false, lang, out);
                scanBlockTags(line, "@", &.{ "see", "uses", "throws" }, lang, out);
                scanBackticks(line, lang, out);
            },
            c.CBM_LANG_C, c.CBM_LANG_CPP => {
                scanBlockTags(line, "@\\", &.{ "ref", "see", "sa", "copydoc", "link" }, lang, out);
                scanCDocExtras(line, lang, out);
                scanBackticks(line, lang, out);
            },
            else => {},
        }
    }
}

// ── Unambiguous symbol resolution ───────────────────────────────────

fn isDefinitionTarget(node: *const Node) bool {
    if (node.label == null) return false;
    if (c.cbm_label_is_type_like(node.label)) return true;
    const defs = [_][*:0]const u8{
        "Function",
        "Method",
        "Field",
        "Variable",
        "Macro",
    };
    for (defs) |d| {
        if (util.streq(node.label, d)) return true;
    }
    return false;
}

fn qnMatchesSuffix(qn_c: CStr, suffix: []const u8) bool {
    if (qn_c == null) return false;
    const qn = std.mem.span(qn_c);
    if (qn.len < suffix.len) return false;
    if (!std.mem.endsWith(u8, qn, suffix)) return false;
    return qn.len == suffix.len or qn[qn.len - suffix.len - 1] == '.';
}

fn sameFile(a: CStr, b: CStr) bool {
    if (a == null or b == null) return false;
    return util.streq(a, b);
}

const ResolveOutcome = union(enum) {
    self_ref,
    unresolved,
    linked: i64,
};

fn resolveDocRef(gb: *const Gbuf, src: *const Node, ref: *const DocRef) ResolveOutcome {
    const text = ref.slice();
    const dot_pos = std.mem.lastIndexOfScalar(u8, text, '.');
    const simple_slice = if (dot_pos) |dp| text[dp + 1 ..] else text;

    // Unqualified mention of the documented symbol's own name (e.g. Go
    // "// Close closes..." or Rust "/// `Foo` does...") is a self-reference.
    if (dot_pos == null and !ref.local_only and src.name != null and std.mem.eql(u8, std.mem.span(src.name), text)) {
        return .self_ref;
    }

    var simple_buf: [MAX_REF_LEN]u8 = undefined;
    if (simple_slice.len >= simple_buf.len) return .unresolved;
    @memcpy(simple_buf[0..simple_slice.len], simple_slice);
    simple_buf[simple_slice.len] = 0;

    var nodes: [*c][*c]const Node = null;
    var count: c_int = 0;
    if (c.cbm_gbuf_find_by_name(gb, &simple_buf, &nodes, &count) != 0 or count <= 0 or nodes == null) {
        return .unresolved;
    }

    if (ref.local_only) {
        var match_id: i64 = 0;
        var match_count: usize = 0;
        var saw_self = false;
        for (0..ix(count)) |i| {
            const cand: *const Node = @as(?*const Node, nodes[i]) orelse continue;
            if (!isDefinitionTarget(cand)) continue;
            if (!sameFile(cand.file_path, src.file_path)) continue;
            if (dot_pos != null and !qnMatchesSuffix(cand.qualified_name, text)) continue;
            if (cand.id == src.id) {
                saw_self = true;
                continue;
            }
            match_id = cand.id;
            match_count += 1;
            if (match_count > 1) return .unresolved;
        }
        if (match_count == 1) {
            if (saw_self) return .unresolved;
            return .{ .linked = match_id };
        }
        if (saw_self) return .self_ref;
        return .unresolved;
    }

    // Try the full qualified suffix first; if zero definitions match (e.g.
    // C# namespace `MyNs.Foo.Bar` or PHP `\App\Service::handle` where CBM's
    // QN is path-derived like `proj.src.Foo.Bar`), progressively drop leading
    // qualifiers down to `Type.member`, requiring exactly one match at each
    // step and stopping immediately on ambiguity (>1 match). Never fall back
    // from a qualified reference to a bare short name so external library refs
    // like `java.util.List#add` cannot bind to an unrelated project `add`.
    var suffix: []const u8 = text;
    while (true) {
        var match_id: i64 = 0;
        var match_count: usize = 0;
        var saw_self = false;
        const is_qualified = std.mem.indexOfScalar(u8, suffix, '.') != null;

        for (0..ix(count)) |i| {
            const cand: *const Node = @as(?*const Node, nodes[i]) orelse continue;
            if (!isDefinitionTarget(cand)) continue;
            if (is_qualified and !qnMatchesSuffix(cand.qualified_name, suffix)) continue;
            if (cand.id == src.id) {
                saw_self = true;
                continue;
            }
            match_id = cand.id;
            match_count += 1;
            if (match_count > 1) return .unresolved; // ambiguous -> no edge
        }

        if (match_count == 1) {
            if (saw_self) return .unresolved;
            return .{ .linked = match_id };
        }
        if (saw_self) return .self_ref;

        const next_dot = std.mem.indexOfScalar(u8, suffix, '.') orelse return .unresolved;
        const next_suffix = suffix[next_dot + 1 ..];
        if (std.mem.indexOfScalar(u8, next_suffix, '.') == null) return .unresolved;
        suffix = next_suffix;
    }
}

// ── Node collection & Project node stamping ─────────────────────────

const SourceList = struct {
    nodes: std.ArrayList(*const Node) = .empty,
};

fn collectDocumentedVisitor(node: [*c]const Node, userdata: ?*anyopaque) callconv(.c) void {
    const list: *SourceList = @ptrCast(@alignCast(userdata));
    const n: *const Node = @as(?*const Node, node) orelse return;
    if (n.properties_json == null) return;
    if (c.strstr(n.properties_json, "\"docstring\"") == null) return;
    list.nodes.append(gpa, n) catch {};
}

fn stampProjectDocLinks(gb: *Gbuf, project: CStr, found: c_int, linked: c_int, unresolved: c_int) void {
    if (project == null) return;
    const pnode: *const Node = @as(?*const Node, c.cbm_gbuf_find_by_qn(gb, project)) orelse return;
    const old_json: CStr = if (pnode.properties_json != null and pnode.properties_json[0] != 0)
        pnode.properties_json
    else
        "{}";
    const idoc = c.yyjson_read(old_json, c.strlen(old_json), 0);
    const mdoc = c.yyjson_mut_doc_new(null);
    if (mdoc == null) {
        if (idoc != null) c.yyjson_doc_free(idoc);
        return;
    }
    defer c.yyjson_mut_doc_free(mdoc);

    var mroot: [*c]c.yyjson_mut_val = null;
    if (idoc != null) {
        const iroot = c.yyjson_doc_get_root(idoc);
        if (iroot != null and c.yyjson_is_obj(iroot)) {
            mroot = c.yyjson_val_mut_copy(mdoc, iroot);
        }
        c.yyjson_doc_free(idoc);
    }
    if (mroot == null) mroot = c.yyjson_mut_obj(mdoc);
    c.yyjson_mut_doc_set_root(mdoc, mroot);

    _ = c.yyjson_mut_obj_remove_key(mroot, "doc_links");
    const dl = c.yyjson_mut_obj(mdoc);
    _ = c.yyjson_mut_obj_add_int(mdoc, dl, "found", found);
    _ = c.yyjson_mut_obj_add_int(mdoc, dl, "linked", linked);
    _ = c.yyjson_mut_obj_add_int(mdoc, dl, "unresolved", unresolved);
    _ = c.yyjson_mut_obj_add_val(mdoc, mroot, "doc_links", dl);

    const out: MutStr = c.yyjson_mut_write(mdoc, 0, null);
    if (out != null) {
        _ = c.cbm_gbuf_set_node_props(gb, project, out);
        c.free(out);
    }
}

fn emitMentionsEdge(gb: *Gbuf, source_id: i64, target_id: i64, ref: *const DocRef) void {
    var props: [MAX_REF_LEN + 64]u8 = undefined;
    _ = c.snprintf(&props, props.len, "{\"source\":\"doc_comment\",\"ref\":\"%s\"}", ref.cstr());
    _ = c.cbm_gbuf_insert_edge(gb, source_id, target_id, "MENTIONS", &props);
}

// ── Public C ABI ────────────────────────────────────────────────────

pub export fn cbm_doc_links_extract_for_tests(lang: c.CBMLanguage, docstring: CStr, out: MutStr, out_sz: usize) c_int {
    if (out != null and out_sz > 0) out[0] = 0;
    if (docstring == null or !isSupportedDocLang(lang)) return 0;

    var refs: RefList = .{};
    defer refs.deinit();
    extractDocRefs(lang, std.mem.span(docstring), &refs);

    if (out != null and out_sz > 0) {
        var pos: usize = 0;
        for (refs.items.items) |*ref| {
            const prefix_len: usize = if (ref.local_only) 1 else 0;
            const need = prefix_len + ref.len + 1;
            if (pos + need >= out_sz) break;
            if (ref.local_only) {
                out[pos] = '#';
                pos += 1;
            }
            @memcpy(out[pos .. pos + ref.len], ref.slice());
            pos += ref.len;
            out[pos] = '\n';
            pos += 1;
        }
        out[pos] = 0;
    }
    return @intCast(refs.items.items.len);
}

pub export fn cbm_pipeline_pass_doc_links(ctx_c: ?*Ctx) c_int {
    const ctx = ctx_c orelse return 0;
    const gb: *Gbuf = @as(?*Gbuf, ctx.gbuf) orelse return 0;

    var sources: SourceList = .{};
    defer sources.nodes.deinit(gpa);
    c.cbm_gbuf_foreach_node(gb, collectDocumentedVisitor, &sources);

    var found: c_int = 0;
    var linked: c_int = 0;
    var unresolved: c_int = 0;

    var refs: RefList = .{};
    defer refs.deinit();
    var linked_targets: std.ArrayList(i64) = .empty;
    defer linked_targets.deinit(gpa);

    for (sources.nodes.items) |src| {
        const lang = langFromFilePath(src.file_path);
        if (!isSupportedDocLang(lang)) continue;

        const props = src.properties_json;
        if (props == null or props[0] == 0) continue;
        const doc = c.yyjson_read(props, c.strlen(props), 0);
        if (doc == null) continue;
        defer c.yyjson_doc_free(doc);
        const root = c.yyjson_doc_get_root(doc);
        const ds_val = c.yyjson_obj_get(root, "docstring");
        if (ds_val == null or !c.yyjson_is_str(ds_val)) continue;
        const ds_ptr = c.yyjson_get_str(ds_val);
        const ds_len = c.yyjson_get_len(ds_val);
        if (ds_ptr == null or ds_len == 0) continue;

        refs.items.clearRetainingCapacity();
        linked_targets.clearRetainingCapacity();
        extractDocRefs(lang, ds_ptr[0..ds_len], &refs);

        for (refs.items.items) |*ref| {
            switch (resolveDocRef(gb, src, ref)) {
                .self_ref => {},
                .unresolved => {
                    found += 1;
                    unresolved += 1;
                },
                .linked => |target_id| {
                    var already_linked = false;
                    for (linked_targets.items) |seen_id| {
                        if (seen_id == target_id) {
                            already_linked = true;
                            break;
                        }
                    }
                    if (!already_linked) {
                        linked_targets.append(gpa, target_id) catch {};
                        found += 1;
                        linked += 1;
                        emitMentionsEdge(gb, src.id, target_id, ref);
                    }
                },
            }
        }
    }

    stampProjectDocLinks(gb, ctx.project_name, found, linked, unresolved);
    interop.logInfo("pass.done", .{
        "pass",       "doc_links",
        "found",      c.cbm_log_itoa(found),
        "linked",     c.cbm_log_itoa(linked),
        "unresolved", c.cbm_log_itoa(unresolved),
    });
    return linked;
}
