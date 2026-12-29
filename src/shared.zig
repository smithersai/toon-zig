//! Character-level rules shared by the encoder and the decoder: what needs quoting, how strings
//! escape, where quoted spans start and end. Syntax characters are ASCII, so everything here works
//! on UTF-8 bytes without decoding them.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Delimiter = enum {
    comma,
    tab,
    pipe,

    pub fn char(self: Delimiter) u8 {
        return switch (self) {
            .comma => ',',
            .tab => '\t',
            .pipe => '|',
        };
    }
};

pub const EncodeOptions = struct {
    /// Use @toon-format/toon 2.3.1 default output rules for tabular data and strings.
    npm_v2: bool = false,
    /// Spaces per indentation level. Zero returns error.InvalidIndent.
    indent_size: u8 = 2,
    /// The document delimiter: declared in every header and used in inline arrays, rows and
    /// entry rows.
    delimiter: Delimiter = .comma,
};

pub const DecodeOptions = struct {
    /// Spaces per indentation level. Zero returns error.InvalidIndent.
    indent_size: u8 = 2,
    /// Enforce every condition of the spec's error checklist. With `false` only the five
    /// documented recoveries apply (declared counts, duplicate keys, indentation, blank lines
    /// inside a header span, depth jumps).
    strict: bool = true,
    /// Deepest indentation level accepted; deeper input errors instead of exhausting the stack.
    max_depth: usize = 256,
};

/// Where a decode failed.
pub const Diagnostic = struct {
    /// 1-based line number, 0 when the error is not tied to a line.
    line: usize = 0,
    message: []const u8 = "",
};

pub const DecodeError = error{ Syntax, InvalidUtf8, InvalidIndent, OutOfMemory };

/// Trims U+0020 only. Tabs outside their delimiter role and every other Unicode space are content.
pub fn trimSpaces(value: []const u8) []const u8 {
    var s: usize = 0;
    var e: usize = value.len;
    while (s < e and value[s] == ' ') s += 1;
    while (e > s and value[e - 1] == ' ') e -= 1;
    return value[s..e];
}

pub fn isBooleanOrNullLiteral(t: []const u8) bool {
    return std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "false") or std.mem.eql(u8, t, "null");
}

/// `-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?` and nothing else: the JSON number grammar.
pub fn matchesJsonNumber(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    if (i >= s.len) return false;
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    } else return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const f = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == f) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const e = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == e) return false;
    }
    return i == s.len;
}

/// A token that decodes as a number: the grammar above, and finite once parsed.
pub fn isNumericLiteral(token: []const u8) bool {
    if (token.len == 0 or !matchesJsonNumber(token)) return false;
    const f = std.fmt.parseFloat(f64, token) catch return false;
    return std.math.isFinite(f);
}

/// `[+-]?\d+(\.\d+)?([eE][+-]?\d+)?`: what an unquoted string must never look like.
fn isNumericLike(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    const d0 = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == d0) return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const f = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == f) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const e = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == e) return false;
    }
    return i == s.len;
}

/// `[A-Za-z_][A-Za-z0-9_.]*`
pub fn isValidUnquotedKey(key: []const u8) bool {
    if (key.len == 0) return false;
    if (!(std.ascii.isAlphabetic(key[0]) or key[0] == '_')) return false;
    for (key[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return false;
    return true;
}

/// Whether a string value can go out without quotes.
pub fn isSafeUnquoted(value: []const u8, delim: u8) bool {
    return isSafeUnquotedFor(value, delim, false);
}

/// Non-ASCII whitespace removed by ECMAScript String.prototype.trim().
fn hasTrimmedEdge(value: []const u8) bool {
    if (value[0] < 128 and value[value.len - 1] < 128) return false;
    for ([_][]const u8{
        "\u{a0}",   "\u{1680}", "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}",
        "\u{2004}", "\u{2005}", "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}",
        "\u{200a}", "\u{2028}", "\u{2029}", "\u{202f}", "\u{205f}", "\u{3000}",
        "\u{feff}",
    }) |edge| if (std.mem.startsWith(u8, value, edge) or std.mem.endsWith(u8, value, edge)) return true;
    return false;
}

pub fn isSafeUnquotedFor(value: []const u8, delim: u8, npm_v2: bool) bool {
    if (value.len == 0) return false;
    if (value[0] == ' ' or value[0] == '\t' or value[value.len - 1] == ' ' or value[value.len - 1] == '\t') return false;
    if (npm_v2 and hasTrimmedEdge(value)) return false;
    if (isBooleanOrNullLiteral(value) or ((!npm_v2 or value[0] != '+') and isNumericLike(value))) return false;
    for (value) |c| {
        switch (c) {
            ':', '"', '\\', '[', ']', '{', '}' => return false,
            0...0x1f => return false,
            else => {},
        }
        if (c == delim) return false;
    }
    if (value[0] == '-' or (!npm_v2 and value[0] == '#')) return false;
    return true;
}

/// Append `value` with the escapes of §7.1: `\\ \" \n \r \t`, other controls as `\u00xx`.
pub fn appendEscaped(out: *std.ArrayList(u8), alloc: Allocator, value: []const u8) Allocator.Error!void {
    for (value) |c| switch (c) {
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '"' => try out.appendSlice(alloc, "\\\""),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        0...8, 11, 12, 14...0x1f => try out.print(alloc, "\\u{x:0>4}", .{c}),
        else => try out.append(alloc, c),
    };
}

pub const UnescapeError = error{ BadEscape, OutOfMemory };

/// Decode the inside of a quoted token. Rejects unknown escapes, short or non-hex `\u`, and any
/// `\uXXXX` that is a surrogate. Raw controls (HTAB included) decode as themselves.
pub fn unescape(alloc: Allocator, value: []const u8) UnescapeError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];
        if (c != '\\') {
            try out.append(alloc, c);
            i += 1;
            continue;
        }
        if (i + 1 >= value.len) return error.BadEscape;
        const n = value[i + 1];
        switch (n) {
            'n' => try out.append(alloc, '\n'),
            't' => try out.append(alloc, '\t'),
            'r' => try out.append(alloc, '\r'),
            '\\' => try out.append(alloc, '\\'),
            '"' => try out.append(alloc, '"'),
            'u' => {
                if (i + 6 > value.len) return error.BadEscape;
                const hex = value[i + 2 .. i + 6];
                for (hex) |h| if (!std.ascii.isHex(h)) return error.BadEscape;
                const cp = std.fmt.parseInt(u21, hex, 16) catch return error.BadEscape;
                if (cp >= 0xD800 and cp <= 0xDFFF) return error.BadEscape;
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch return error.BadEscape;
                try out.appendSlice(alloc, buf[0..len]);
                i += 6;
                continue;
            },
            else => return error.BadEscape,
        }
        i += 2;
    }
    return out.toOwnedSlice(alloc);
}

/// Index of the closing quote of the span opened at `start`, skipping escape pairs; null when
/// the span runs to the end of the line.
pub fn findClosingQuote(content: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < content.len) {
        if (content[i] == '\\' and i + 1 < content.len) {
            i += 2;
            continue;
        }
        if (content[i] == '"') return i;
        i += 1;
    }
    return null;
}

/// First occurrence of `ch` at or after `start` outside a quoted span. A `"` opens a span
/// wherever it occurs; backslash only escapes inside one.
pub fn findUnquotedChar(content: []const u8, ch: u8, start: usize) ?usize {
    var in_quotes = false;
    var i = start;
    while (i < content.len) {
        const c = content[i];
        if (c == '\\' and i + 1 < content.len and in_quotes) {
            i += 2;
            continue;
        }
        if (c == '"') {
            in_quotes = !in_quotes;
            i += 1;
            continue;
        }
        if (c == ch and !in_quotes) return i;
        i += 1;
    }
    return null;
}
