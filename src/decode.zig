//! The TOON decoder. Strict mode errors on every condition of SPEC.md section 14; with
//! `strict = false` only the five recoveries of section 14.4 apply and everything else still errors.
const std = @import("std");
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const shared = @import("shared.zig");

pub const DecodeError = shared.DecodeError;

const FieldNode = struct { name: []const u8, children: ?[]const FieldNode = null };

const ParsedLine = struct {
    raw: []const u8,
    depth: usize,
    indent: usize,
    content: []const u8,
    line_number: usize,
};

const BlankLine = struct { line_number: usize };

const Header = struct {
    key: ?[]const u8,
    length: usize,
    delim: u8,
    fields: ?[]const FieldNode,
    keyed: bool,
    inline_values: ?[]const u8,
    /// A duplicate field name: an error in strict mode, last-write-wins otherwise.
    duplicate_field: bool,
};

const HeaderParse = union(enum) { header: Header, not_header, invalid };

/// Decode `text`. Everything allocated lives in `arena`; pass an arena and free it whole.
pub fn decode(arena: Allocator, text: []const u8, opts: shared.DecodeOptions, diag: ?*shared.Diagnostic) DecodeError!Value {
    if (opts.indent_size == 0) {
        if (diag) |d| d.* = .{ .message = "indent_size must be positive" };
        return error.InvalidIndent;
    }
    if (!std.unicode.utf8ValidateSlice(text)) {
        if (diag) |d| d.* = .{ .message = "ill-formed UTF-8" };
        return error.InvalidUtf8;
    }
    var d = Decoder{ .a = arena, .opts = opts, .strict = opts.strict, .diag = diag };
    try d.scan(text);
    return d.document();
}

const Decoder = struct {
    a: Allocator,
    opts: shared.DecodeOptions,
    strict: bool,
    diag: ?*shared.Diagnostic,
    lines: std.ArrayList(ParsedLine) = .empty,
    blanks: std.ArrayList(BlankLine) = .empty,
    pos: usize = 0,
    last_line: ?ParsedLine = null,

    fn fail(self: *Decoder, line: ?ParsedLine, msg: []const u8) DecodeError {
        if (self.diag) |dg| dg.* = .{ .line = if (line) |l| l.line_number else 0, .message = msg };
        return error.Syntax;
    }

    fn failAt(self: *Decoder, line_number: usize, msg: []const u8) DecodeError {
        if (self.diag) |dg| dg.* = .{ .line = line_number, .message = msg };
        return error.Syntax;
    }

    // line scanning

    fn scan(self: *Decoder, text_in: []const u8) DecodeError!void {
        var text = text_in;
        if (std.mem.startsWith(u8, text, "\u{feff}")) text = text[3..];
        const indent_size: usize = self.opts.indent_size;
        var number: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw_in| {
            number += 1;
            var raw = raw_in;
            if (raw.len > 0 and raw[raw.len - 1] == '\r') raw = raw[0 .. raw.len - 1];

            var lead: usize = 0;
            while (lead < raw.len and (raw[lead] == ' ' or raw[lead] == '\t')) lead += 1;
            const first_tab = std.mem.indexOfScalar(u8, raw[0..lead], '\t');
            // Strict rejects tab indentation below, so only the spaces before the first tab count there.
            const indent = if (self.strict and first_tab != null) first_tab.? else lead;
            var tab_indent: usize = 0;
            if (!self.strict and first_tab != null) {
                for (raw[0..lead]) |c| if (c == '\t') {
                    tab_indent += 1;
                };
            }
            // Trailing spaces go: a line of "-" and spaces is the bare empty-object marker.
            var content = raw[indent..];
            while (content.len > 0 and content[content.len - 1] == ' ') content = content[0 .. content.len - 1];

            // Comment lines vanish before blank tracking and validation; only spaces may precede '#'.
            if (first_tab == null and content.len > 0 and content[0] == '#') continue;

            const depth = (indent - tab_indent) / indent_size + tab_indent;
            if (content.len > 0 and depth > self.opts.max_depth) return self.failAt(number, "nesting deeper than max_depth");
            if (content.len == 0) {
                try self.blanks.append(self.a, .{ .line_number = number });
                continue;
            }
            if (self.strict) {
                if (first_tab != null) return self.failAt(number, "tabs are not allowed in indentation in strict mode");
                if (indent > 0 and indent % indent_size != 0) return self.failAt(number, "indentation must be an exact multiple of indent_size");
            }
            try self.lines.append(self.a, .{ .raw = raw, .depth = depth, .indent = indent, .content = content, .line_number = number });
        }
    }

    fn peek(self: *Decoder) ?ParsedLine {
        return if (self.pos < self.lines.items.len) self.lines.items[self.pos] else null;
    }

    fn read(self: *Decoder) ?ParsedLine {
        const l = self.peek() orelse return null;
        self.pos += 1;
        self.last_line = l;
        return l;
    }

    // document

    fn document(self: *Decoder) DecodeError!Value {
        const first = self.peek() orelse return .{ .object = .empty };
        if (first.depth != 0) return self.overIndented(first, 0);

        if (std.mem.eql(u8, shared.trimSpaces(first.content), "[]")) {
            _ = self.read();
            try self.assertFullyConsumed();
            return .{ .array = std.json.Array.init(self.a) };
        }

        if (isArrayHeaderContent(first.content)) {
            if (try self.parseHeaderResolved(first.content, first)) |h| {
                _ = self.read();
                const v = try self.arrayFromHeader(h, 0, first);
                try self.assertFullyConsumed();
                return v;
            }
        }

        _ = self.read();
        const following = self.peek();
        if (following == null and !isKeyValueContent(first.content)) return self.primitiveToken(first.content, first);
        if (!isKeyValueContent(first.content) and following != null and following.?.depth == 0)
            return self.fail(first, "top-level document must start with a key-value or array-header line");

        var seen = SeenKeys.init(self.strict);
        var obj: ObjectMap = .empty;
        try self.keyValue(first, 0, &obj, &seen);
        while (self.peek()) |line| {
            if (line.depth != 0) return self.overIndented(line, 0);
            _ = self.read();
            try self.keyValue(line, 0, &obj, &seen);
        }
        return .{ .object = obj };
    }

    fn assertFullyConsumed(self: *Decoder) DecodeError!void {
        if (self.peek()) |l| return self.fail(l, "unexpected content after the document root");
    }

    fn overIndented(self: *Decoder, line: ParsedLine, _: usize) DecodeError {
        return self.fail(line, "over-indented line");
    }

    // sibling key tracking: strict mode rejects a repeated key, non-strict lets the last write win

    const SeenKeys = struct {
        set: ?std.StringHashMapUnmanaged(void),

        fn init(strict: bool) SeenKeys {
            return .{ .set = if (strict) .empty else null };
        }
    };

    fn noteKey(self: *Decoder, k: []const u8, line: ParsedLine, seen: *SeenKeys) DecodeError!void {
        if (seen.set) |*s| {
            const gop = try s.getOrPut(self.a, k);
            if (gop.found_existing) return self.fail(line, "duplicate sibling key");
        }
    }

    // key-value lines

    fn keyValue(self: *Decoder, line: ParsedLine, base_depth: usize, obj: *ObjectMap, seen: *SeenKeys) DecodeError!void {
        const content = line.content;
        if (try self.parseHeaderResolved(content, line)) |h| {
            if (h.key) |k| {
                try self.noteKey(k, line, seen);
                const v = try self.arrayFromHeader(h, base_depth, line);
                try obj.put(self.a, k, v);
                return;
            }
            return self.fail(line, if (h.keyed) "keyless keyed header is only valid at the document root" else "keyless array header is only valid at the document root or as a list item");
        }

        const kt = try self.parseKeyToken(content, 0, line);
        const rest = shared.trimSpaces(content[kt.end..]);
        try self.noteKey(kt.key, line, seen);

        if (rest.len == 0) {
            if (self.peek()) |next| {
                if (next.depth > base_depth) {
                    try self.assertNoDepthJump(next, base_depth);
                    var child: ObjectMap = .empty;
                    try self.objectFields(&child, base_depth + 1);
                    try obj.put(self.a, kt.key, .{ .object = child });
                    return;
                }
            }
            try obj.put(self.a, kt.key, .{ .object = .empty });
            return;
        }
        if (std.mem.eql(u8, rest, "[]")) {
            try obj.put(self.a, kt.key, .{ .array = std.json.Array.init(self.a) });
            return;
        }
        try obj.put(self.a, kt.key, try self.primitiveToken(rest, line));
    }

    fn assertNoDepthJump(self: *Decoder, first_nested: ParsedLine, parent_depth: usize) DecodeError!void {
        if (self.strict and first_nested.depth > parent_depth + 1) return self.fail(first_nested, "indentation depth jump");
    }

    fn objectFields(self: *Decoder, obj: *ObjectMap, base_depth: usize) DecodeError!void {
        var computed: ?usize = null;
        var seen = SeenKeys.init(self.strict);
        while (self.peek()) |line| {
            if (line.depth < base_depth) break;
            if (computed == null) computed = line.depth;
            if (line.depth != computed.?) return self.overIndented(line, computed.?);
            _ = self.read();
            try self.keyValue(line, computed.?, obj, &seen);
        }
    }

    fn scopeContentDepth(self: *Decoder, base_depth: usize) DecodeError!usize {
        const first = self.peek() orelse return base_depth + 1;
        if (first.depth <= base_depth + 1) return base_depth + 1;
        try self.assertNoDepthJump(first, base_depth);
        return first.depth;
    }

    // arrays

    fn arrayFromHeader(self: *Decoder, h: Header, base_depth: usize, header_line: ParsedLine) DecodeError!Value {
        if (h.keyed) return self.keyedObject(h, base_depth, header_line);
        if (h.inline_values) |iv| return self.inlineArray(h, iv, header_line);
        if (h.fields) |f| if (f.len > 0) return self.tabularArray(h, base_depth, header_line);
        return self.listArray(h, base_depth, header_line);
    }

    fn assertCount(self: *Decoder, actual: usize, expected: usize, line: ParsedLine, what: []const u8) DecodeError!void {
        if (actual != expected) return self.fail(line, what);
    }

    fn inlineArray(self: *Decoder, h: Header, inline_values: []const u8, line: ParsedLine) DecodeError!Value {
        const tokens = try self.delimited(inline_values, h.delim);
        if (self.strict) try self.assertCount(tokens.len, h.length, line, "inline array length mismatch");
        var arr = std.json.Array.init(self.a);
        for (tokens) |t| try arr.append(try self.primitiveToken(t, line));
        return .{ .array = arr };
    }

    fn leafCount(fields: []const FieldNode) usize {
        var n: usize = 0;
        for (fields) |f| n += if (f.children) |c| leafCount(c) else 1;
        return n;
    }

    /// Build the object a row or entry describes, taking cells in depth-first field order.
    fn objectFromFields(self: *Decoder, fields: []const FieldNode, cells: []const Value, at: *usize) DecodeError!Value {
        var o: ObjectMap = .empty;
        for (fields) |f| {
            if (f.children) |c| {
                try o.put(self.a, f.name, try self.objectFromFields(c, cells, at));
            } else {
                try o.put(self.a, f.name, cells[at.*]);
                at.* += 1;
            }
        }
        return .{ .object = o };
    }

    fn cellsOf(self: *Decoder, tokens: []const []const u8, line: ParsedLine) DecodeError![]const Value {
        const out = try self.a.alloc(Value, tokens.len);
        for (tokens, 0..) |t, i| out[i] = try self.primitiveToken(t, line);
        return out;
    }

    fn keyedObject(self: *Decoder, h: Header, base_depth: usize, header_line: ParsedLine) DecodeError!Value {
        const entry_depth = try self.scopeContentDepth(base_depth);
        const fields = h.fields.?;
        const leaves = leafCount(fields);
        var seen = SeenKeys.init(self.strict);
        var count: usize = 0;
        var start: ?usize = null;
        var end: ?usize = null;
        var last_entry = header_line;
        var obj: ObjectMap = .empty;

        while (self.peek()) |line| {
            if (line.depth <= base_depth) break;
            if (line.depth != entry_depth) return self.overIndented(line, entry_depth);
            if (shared.findUnquotedChar(line.content, ':', 0) == null) return self.fail(line, "expected an entry row inside a keyed tabular object");
            _ = self.read();
            if (start == null) start = line.line_number;
            end = line.line_number;
            last_entry = line;

            const kt = try self.parseKeyToken(line.content, 0, line);
            try self.noteKey(kt.key, line, &seen);
            const cells_content = shared.trimSpaces(line.content[kt.end..]);
            const tokens = if (cells_content.len == 0) &[_][]const u8{} else try self.delimited(cells_content, h.delim);
            try self.assertCount(tokens.len, leaves, line, "keyed entry cell count mismatch");
            const cells = try self.cellsOf(tokens, line);
            var at: usize = 0;
            try obj.put(self.a, kt.key, try self.objectFromFields(fields, cells, &at));
            count += 1;
        }
        if (self.strict) {
            try self.assertCount(count, h.length, last_entry, "keyed entry count mismatch");
            try self.noBlankLinesInRange(start, end);
        }
        return .{ .object = obj };
    }

    fn noBlankLinesInRange(self: *Decoder, start: ?usize, end: ?usize) DecodeError!void {
        const s = start orelse return;
        const e = end orelse return;
        for (self.blanks.items) |b| if (b.line_number > s and b.line_number < e)
            return self.failAt(b.line_number, "blank lines inside an array are not allowed in strict mode");
    }

    fn isDataRow(content: []const u8, delim: u8) bool {
        const colon = shared.findUnquotedChar(content, ':', 0);
        const d = shared.findUnquotedChar(content, delim, 0);
        if (colon == null) return true;
        if (d != null and d.? < colon.?) return true;
        return false;
    }

    fn tabularArray(self: *Decoder, h: Header, base_depth: usize, header_line: ParsedLine) DecodeError!Value {
        const row_depth = try self.scopeContentDepth(base_depth);
        const fields = h.fields.?;
        const leaves = leafCount(fields);
        var count: usize = 0;
        var start: ?usize = null;
        var end: ?usize = null;
        var last_row = header_line;
        var arr = std.json.Array.init(self.a);

        // Only strict stops at N, leaving the surplus to the extra-rows check; non-strict reads
        // on so a declared length never truncates.
        while (!self.strict or count < h.length) {
            const line = self.peek() orelse break;
            if (line.depth <= base_depth) break;
            if (line.depth != row_depth) return self.overIndented(line, row_depth);
            if (!isDataRow(line.content, h.delim)) break;
            if (start == null) start = line.line_number;
            end = line.line_number;
            last_row = line;
            _ = self.read();
            const tokens = try self.delimited(line.content, h.delim);
            try self.assertCount(tokens.len, leaves, line, "tabular row cell count mismatch");
            const cells = try self.cellsOf(tokens, line);
            var at: usize = 0;
            try arr.append(try self.objectFromFields(fields, cells, &at));
            count += 1;
        }
        if (self.strict) {
            try self.assertCount(count, h.length, last_row, "tabular row count mismatch");
            try self.noBlankLinesInRange(start, end);
            if (self.peek()) |next| {
                if (next.depth == row_depth and !std.mem.startsWith(u8, next.content, "- ") and isDataRow(next.content, h.delim))
                    return self.fail(next, "more tabular rows than declared");
            }
        }
        return .{ .array = arr };
    }

    fn isListItemLine(content: []const u8) bool {
        return std.mem.startsWith(u8, content, "- ") or std.mem.eql(u8, content, "-");
    }

    fn listArray(self: *Decoder, h: Header, base_depth: usize, header_line: ParsedLine) DecodeError!Value {
        const item_depth = try self.scopeContentDepth(base_depth);
        var count: usize = 0;
        var start: ?usize = null;
        var end: ?usize = null;
        var last_item = header_line;
        var arr = std.json.Array.init(self.a);

        while (!self.strict or count < h.length) {
            const line = self.peek() orelse break;
            if (line.depth <= base_depth) break;
            if (line.depth != item_depth) return self.overIndented(line, item_depth);
            if (!isListItemLine(line.content)) break;
            if (start == null) start = line.line_number;
            end = line.line_number;
            last_item = line;
            try arr.append(try self.listItem(item_depth));
            if (self.last_line) |ll| {
                end = ll.line_number;
                last_item = ll;
            }
            count += 1;
        }
        if (self.strict) {
            try self.assertCount(count, h.length, last_item, "list item count mismatch");
            try self.noBlankLinesInRange(start, end);
            if (self.peek()) |next| {
                if (next.depth == item_depth and std.mem.startsWith(u8, next.content, "- ")) return self.fail(next, "more list items than declared");
            }
        }
        return .{ .array = arr };
    }

    fn listItem(self: *Decoder, base_depth: usize) DecodeError!Value {
        const line = self.read().?;
        if (std.mem.eql(u8, line.content, "-")) return .{ .object = .empty };
        if (!std.mem.startsWith(u8, line.content, "- ")) return self.fail(line, "expected a list item");
        var after = line.content[2..];
        while (after.len > 0 and after[0] == ' ') after = after[1..];
        if (shared.trimSpaces(after).len == 0) return .{ .object = .empty };
        if (std.mem.eql(u8, shared.trimSpaces(after), "[]")) return .{ .array = std.json.Array.init(self.a) };

        var item_line = line;
        item_line.content = after;

        if (isArrayHeaderContent(after)) {
            if (try self.parseHeaderResolved(after, item_line)) |h| {
                if (h.keyed) return self.fail(item_line, "keyless keyed header is only valid at the document root");
                if (h.fields != null) return self.fail(item_line, "keyless header with a field list is only valid at the document root");
                return self.arrayFromHeader(h, base_depth, item_line);
            }
        }

        if (try self.parseHeaderResolved(after, item_line)) |h| {
            if (h.key != null and h.fields != null) {
                var seen = SeenKeys.init(self.strict);
                try self.noteKey(h.key.?, item_line, &seen);
                var obj: ObjectMap = .empty;
                // Rows sit at base_depth + 2: the first field stands one level below the hyphen.
                const v = try self.arrayFromHeader(h, base_depth + 1, item_line);
                try obj.put(self.a, h.key.?, v);
                try self.followSiblingFields(&obj, base_depth + 1, &seen);
                return .{ .object = obj };
            }
        }

        if (isKeyValueContent(after)) {
            var seen = SeenKeys.init(self.strict);
            var obj: ObjectMap = .empty;
            try self.keyValue(item_line, base_depth + 1, &obj, &seen);
            try self.followSiblingFields(&obj, base_depth + 1, &seen);
            return .{ .object = obj };
        }
        return self.primitiveToken(after, item_line);
    }

    fn followSiblingFields(self: *Decoder, obj: *ObjectMap, follow_depth: usize, seen: *SeenKeys) DecodeError!void {
        while (self.peek()) |next| {
            if (next.depth < follow_depth) break;
            if (next.depth != follow_depth) return self.overIndented(next, follow_depth);
            _ = self.read();
            try self.keyValue(next, follow_depth, obj, seen);
        }
    }

    // header parsing

    /// Parse and apply the strict/non-strict policy: null when the line is not a header.
    fn parseHeaderResolved(self: *Decoder, content: []const u8, line: ParsedLine) DecodeError!?Header {
        const r = try self.parseHeaderLine(content, line);
        switch (r) {
            .not_header => return null,
            .invalid => return self.fail(line, "invalid array header"),
            .header => |h| {
                if (self.strict and h.duplicate_field) return self.fail(line, "duplicate field name in field list");
                return h;
            },
        }
    }

    fn parseHeaderLine(self: *Decoder, content: []const u8, line: ParsedLine) DecodeError!HeaderParse {
        var bracket_start: usize = undefined;
        if (content.len > 0 and content[0] == '"') {
            const close = shared.findClosingQuote(content, 0) orelse return .not_header;
            if (close + 1 >= content.len or content[close + 1] != '[') return .not_header;
            bracket_start = close + 1;
        } else {
            bracket_start = shared.findUnquotedChar(content, '[', 0) orelse return .not_header;
        }

        const first_colon = shared.findUnquotedChar(content, ':', 0) orelse return .not_header;
        if (first_colon < bracket_start) return .not_header;

        const bracket_end = shared.findUnquotedChar(content, ']', bracket_start) orelse return .invalid;

        var brace_end: usize = bracket_end + 1;
        const brace_start = shared.findUnquotedChar(content, '{', bracket_end);
        const colon_after_bracket = shared.findUnquotedChar(content, ':', bracket_end);
        if (brace_start != null and colon_after_bracket != null and brace_start.? < colon_after_bracket.?) {
            if (brace_start.? != bracket_end + 1) return .invalid; // anything between ']' and '{'
            if (findMatchingBrace(content, brace_start.?)) |be| brace_end = be + 1;
        }

        const colon_index = shared.findUnquotedChar(content, ':', @max(bracket_end, brace_end)) orelse return .invalid;
        const gap_start = @max(bracket_end + 1, brace_end);
        if (colon_index != gap_start) return .invalid; // nothing may sit between the header parts and the colon

        var key: ?[]const u8 = null;
        if (bracket_start > 0) {
            const raw_key = content[0..bracket_start];
            const last = raw_key[raw_key.len - 1];
            if (last == ' ' or last == '\t') return .invalid;
            key = if (raw_key[0] == '"') try self.stringLiteral(raw_key, line) else raw_key;
        }

        const after_colon = shared.trimSpaces(content[colon_index + 1 ..]);
        const bracket_content = content[bracket_start + 1 .. bracket_end];
        const br = parseBracketSegment(bracket_content) orelse return .invalid;

        var fields: ?[]const FieldNode = null;
        if (brace_start != null and brace_start.? < colon_index) {
            if (findMatchingBrace(content, brace_start.?)) |be| {
                if (be < colon_index) {
                    const fields_content = content[brace_start.? + 1 .. be];
                    if (hasUnquotedMismatchedDelimiter(fields_content, br.delim)) return .invalid;
                    fields = (try self.parseFieldEntries(fields_content, br.delim, line)) orelse return .invalid;
                }
            }
        }

        const dup = if (fields) |f| hasDuplicateFieldName(self.a, f) else false;
        if (br.keyed and fields == null) return .invalid;
        if (fields != null and after_colon.len > 0) return .invalid;

        return .{ .header = .{
            .key = key,
            .length = br.length,
            .delim = br.delim,
            .fields = fields,
            .keyed = br.keyed,
            .inline_values = if (after_colon.len > 0) after_colon else null,
            .duplicate_field = dup,
        } };
    }

    const Bracket = struct { length: usize, delim: u8, keyed: bool };

    fn parseBracketSegment(seg: []const u8) ?Bracket {
        var c = seg;
        var delim: u8 = ',';
        if (c.len > 0 and c[c.len - 1] == '\t') {
            delim = '\t';
            c = c[0 .. c.len - 1];
        } else if (c.len > 0 and c[c.len - 1] == '|') {
            delim = '|';
            c = c[0 .. c.len - 1];
        }
        var keyed = false;
        if (c.len > 0 and c[c.len - 1] == ':') {
            keyed = true;
            c = c[0 .. c.len - 1];
        }
        if (c.len == 0) return null;
        if (c.len > 1 and c[0] == '0') return null;
        for (c) |ch| if (!std.ascii.isDigit(ch)) return null;
        // A count too large to represent still forms a header; it is simply never met.
        const n = std.fmt.parseInt(usize, c, 10) catch std.math.maxInt(usize);
        return .{ .length = n, .delim = delim, .keyed = keyed };
    }

    /// Fields of a (possibly nested) group; null when the list is malformed.
    fn parseFieldEntries(self: *Decoder, content: []const u8, delim: u8, line: ParsedLine) DecodeError!?[]const FieldNode {
        const entries = try splitFieldEntries(self.a, content, delim);
        var nodes: std.ArrayList(FieldNode) = .empty;
        for (entries) |entry| {
            const t = shared.trimSpaces(entry);
            if (t.len == 0) return null;
            const group_start = shared.findUnquotedChar(t, '{', 0);
            if (group_start == null) {
                try nodes.append(self.a, .{ .name = try self.stringLiteral(t, line) });
                continue;
            }
            const gs = group_start.?;
            if (gs == 0) return null; // nameless group
            if (t[gs - 1] == ' ') return null; // whitespace before the group
            const ge = findMatchingBrace(t, gs) orelse return null;
            if (ge != t.len - 1) return null;
            const children = (try self.parseFieldEntries(t[gs + 1 .. ge], delim, line)) orelse return null;
            try nodes.append(self.a, .{ .name = try self.stringLiteral(t[0..gs], line), .children = children });
        }
        return nodes.items;
    }

    // tokens

    const KeyToken = struct { key: []const u8, end: usize };

    fn parseKeyToken(self: *Decoder, content: []const u8, start: usize, line: ParsedLine) DecodeError!KeyToken {
        if (start < content.len and content[start] == '"') {
            const close = shared.findClosingQuote(content, start) orelse return self.fail(line, "unterminated quoted key");
            const key = shared.unescape(self.a, content[start + 1 .. close]) catch |e| return self.unescapeFail(e, line);
            var p = close + 1;
            while (p < content.len and content[p] == ' ') p += 1;
            if (p >= content.len or content[p] != ':') return self.fail(line, "missing colon after key");
            return .{ .key = key, .end = p + 1 };
        }
        const colon = shared.findUnquotedChar(content, ':', start) orelse return self.fail(line, "missing colon after key");
        return .{ .key = shared.trimSpaces(content[start..colon]), .end = colon + 1 };
    }

    fn unescapeFail(self: *Decoder, e: shared.UnescapeError, line: ParsedLine) DecodeError {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadEscape => self.fail(line, "invalid escape sequence"),
        };
    }

    fn stringLiteral(self: *Decoder, token: []const u8, line: ParsedLine) DecodeError![]const u8 {
        const t = shared.trimSpaces(token);
        if (t.len > 0 and t[0] == '"') {
            const close = shared.findClosingQuote(t, 0) orelse return self.fail(line, "unterminated string");
            if (close != t.len - 1) return self.fail(line, "unexpected characters after closing quote");
            return shared.unescape(self.a, t[1..close]) catch |e| self.unescapeFail(e, line);
        }
        return t;
    }

    fn primitiveToken(self: *Decoder, token: []const u8, line: ParsedLine) DecodeError!Value {
        const t = shared.trimSpaces(token);
        if (t.len == 0) return .{ .string = "" };
        if (t[0] == '"') return .{ .string = try self.stringLiteral(t, line) };
        if (std.mem.eql(u8, t, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, t, "false")) return .{ .bool = false };
        if (std.mem.eql(u8, t, "null")) return .null;
        if (shared.isNumericLiteral(t)) {
            if (std.mem.indexOfAny(u8, t, ".eE") == null) {
                if (std.fmt.parseInt(i64, t, 10)) |i| return .{ .integer = i } else |_| {}
            }
            const f = std.fmt.parseFloat(f64, t) catch return .{ .string = t };
            return .{ .float = if (f == 0) 0 else f };
        }
        return .{ .string = t };
    }

    /// Split on the active delimiter outside quoted spans, trimming each token's spaces.
    fn delimited(self: *Decoder, input: []const u8, delim: u8) DecodeError![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var in_quotes = false;
        var start: usize = 0;
        var i: usize = 0;
        while (i < input.len) {
            const c = input[i];
            if (c == '\\' and i + 1 < input.len and in_quotes) {
                i += 2;
                continue;
            }
            if (c == '"') {
                in_quotes = !in_quotes;
                i += 1;
                continue;
            }
            if (c == delim and !in_quotes) {
                try out.append(self.a, shared.trimSpaces(input[start..i]));
                start = i + 1;
            }
            i += 1;
        }
        if (start < input.len or out.items.len > 0) try out.append(self.a, shared.trimSpaces(input[start..]));
        return out.items;
    }
};

fn isArrayHeaderContent(content: []const u8) bool {
    const t = shared.trimSpaces(content);
    return t.len > 0 and t[0] == '[' and shared.findUnquotedChar(content, ':', 0) != null;
}

fn isKeyValueContent(content: []const u8) bool {
    return shared.findUnquotedChar(content, ':', 0) != null;
}

fn findMatchingBrace(content: []const u8, brace_start: usize) ?usize {
    var in_quotes = false;
    var depth: i32 = 0;
    var i = brace_start;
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
        if (!in_quotes) {
            if (c == '{') {
                depth += 1;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) return i;
            }
        }
        i += 1;
    }
    return null;
}

fn splitFieldEntries(a: Allocator, content: []const u8, delim: u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var in_quotes = false;
    var depth: i32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c == '\\' and i + 1 < content.len and in_quotes) {
            i += 2;
            continue;
        }
        if (c == '"') {
            in_quotes = !in_quotes;
        } else if (!in_quotes) {
            if (c == '{') {
                depth += 1;
            } else if (c == '}') {
                depth -= 1;
            } else if (c == delim and depth == 0) {
                try out.append(a, content[start..i]);
                start = i + 1;
            }
        }
        i += 1;
    }
    try out.append(a, content[start..]);
    return out.items;
}

fn hasUnquotedMismatchedDelimiter(content: []const u8, active: u8) bool {
    for ([_]u8{ ',', '\t', '|' }) |cand| {
        if (cand == active) continue;
        if (shared.findUnquotedChar(content, cand, 0) != null) return true;
    }
    return false;
}

fn hasDuplicateFieldName(a: Allocator, fields: []const FieldNode) bool {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (fields) |f| {
        const gop = seen.getOrPut(a, f.name) catch return false;
        if (gop.found_existing) return true;
        if (f.children) |c| if (hasDuplicateFieldName(a, c)) return true;
    }
    return false;
}
