//! What the encoder and decoder agree on.
const std = @import("std");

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

pub const Options = struct {
    /// Spaces per nesting level.
    indent: u8 = 2,
    /// Separator for inline arrays, tabular headers and rows. A non-comma delimiter is announced
    /// inside the length bracket, as the format requires.
    delimiter: Delimiter = .comma,
    /// Write `[#3]` instead of `[3]`.
    length_marker: bool = false,
    /// Cut arrays at a row boundary once the output would pass this many bytes. The array's count
    /// then reflects the rows kept and a final `truncated: true` line is added to the root.
    max_bytes: ?usize = null,
};

/// A key that needs no quotes: `[A-Za-z_][A-Za-z0-9_]*`. Dotted keys are quoted so a reader that
/// expands dotted paths cannot misread them.
pub fn isIdentifier(k: []const u8) bool {
    if (k.len == 0) return false;
    if (!(std.ascii.isAlphabetic(k[0]) or k[0] == '_')) return false;
    for (k[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// `-?digits(.digits)?([eE][+-]?digits)?`, which also catches leading-zero forms like 007.
pub fn isNumberLike(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    const d0 = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == d0) return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const f0 = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == f0) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const e0 = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == e0) return false;
    }
    return i == s.len;
}

/// Whether a string value must be quoted. The comma, colon, quote, backslash, brackets, braces and
/// control characters are always quoted whatever the delimiter, so one set of rules reads the same
/// in every context; the active delimiter is added to it.
pub fn needsQuote(s: []const u8, delim: u8) bool {
    if (s.len == 0) return true;
    if (s[0] == ' ' or s[s.len - 1] == ' ') return true;
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "null")) return true;
    if (std.mem.eql(u8, s, "-") or std.mem.startsWith(u8, s, "- ")) return true;
    if (isNumberLike(s)) return true;
    for (s) |c| {
        if (c == delim) return true;
        switch (c) {
            ',', ':', '"', '\\', '[', ']', '{', '}', '\n', '\r', '\t' => return true,
            0...8, 11, 12, 14...31, 127 => return true,
            else => {},
        }
    }
    return false;
}

pub fn quotedEnd(text: []const u8, start: usize) error{Malformed}!usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == '"') return i;
    }
    return error.Malformed;
}
