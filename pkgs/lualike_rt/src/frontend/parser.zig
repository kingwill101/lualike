//! Lua 5.5 lexer and recursive-descent parser.
//!
//! Builds an arena-allocated AST from Lua source code.
//!
//! Usage:
//!   const parser = @import("frontend/parser.zig");
//!   var p = parser.Parser.init("return 1 + 2");
//!   defer p.deinit();
//!   const chunk = try p.parseChunk();

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const AllocError = std.mem.Allocator.Error;

// ===========================================================================
// Tokens
// ===========================================================================

pub fn shortSource(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, name, "=")) return name[1..][0..@min(59, name.len - 1)];
    if (std.mem.startsWith(u8, name, "@")) {
        if (name.len <= 60) return name[1..];
        return std.fmt.allocPrint(allocator, "...{s}", .{name[name.len - 56 ..]});
    }
    const line_end = std.mem.indexOfScalar(u8, name, '\n') orelse name.len;
    return std.fmt.allocPrint(allocator, "[string \"{s}{s}\"]", .{ name[0..@min(line_end, 45)], if (line_end != name.len or line_end >= 45) "..." else "" });
}

pub const TokenType = enum(u8) {
    eof,
    name,
    number,
    string,
    integer,
    and_kw,
    break_kw,
    do_kw,
    else_kw,
    elseif_kw,
    end_kw,
    false_kw,
    for_kw,
    function_kw,
    global_kw,
    goto_kw,
    if_kw,
    in_kw,
    local_kw,
    nil_kw,
    not_kw,
    or_kw,
    repeat_kw,
    return_kw,
    then_kw,
    true_kw,
    until_kw,
    while_kw,
    plus,
    minus,
    star,
    slash,
    caret,
    percent,
    hash,
    lt,
    gt,
    eq,
    le,
    ge,
    ne,
    amp,
    pipe,
    tilde,
    lshift,
    rshift,
    slash_slash,
    assign,
    lparen,
    rparen,
    lbrac,
    rbrac,
    lbrace,
    rbrace,
    semicolon,
    colon,
    double_colon,
    comma,
    dot,
    dotdot,
    dotdotdot,
};

pub const Token = struct { kind: TokenType, start: usize, end: usize, line: u32, is_long_string: bool = false, raw_start: ?usize = null, raw_end: ?usize = null, unfinished: bool = false };

// ===========================================================================
// Lexer
// ===========================================================================

pub const Lexer = struct {
    source: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    start: usize = 0,
    malformed_number: ?[]const u8 = null,
    unfinished_short: ?Token = null,
    long_start_line: u32 = 1,
    long_comment: bool = false,

    pub fn init(source: []const u8) Lexer {
        return .{ .source = source };
    }

    fn consumeNewline(self: *Lexer) void {
        const first = self.source[self.pos];
        self.pos += 1;
        if (self.pos < self.source.len and self.source[self.pos] != first and
            (self.source[self.pos] == '\n' or self.source[self.pos] == '\r')) self.pos += 1;
        self.line += 1;
    }

    pub fn next(self: *Lexer) (error{ UnexpectedChar, UnterminatedString }!Token) {
        try self.skipSpace();
        self.start = self.pos;
        const prev_line = self.line;
        if (self.pos >= self.source.len) return .{ .kind = .eof, .start = self.start, .end = self.pos, .line = prev_line };
        const c = self.source[self.pos];
        if (isDigit(c) or (c == '.' and self.pos + 1 < self.source.len and isDigit(self.source[self.pos + 1]))) return self.readNumber();
        if (isAlpha(c) or c == '_') return self.readNameOrKeyword();
        if (c == '\'' or c == '"') return self.readShortString();
        if (c == '[') {
            if (longBracketLevel(self.source, self.pos)) |level| return self.readLongString(level);
        }
        self.pos += 1;
        if (c == '+') return .{ .kind = .plus, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '-') {
            if (self.pos < self.source.len and self.source[self.pos] == '-') {
                self.pos += 1;
                try self.skipComment();
                return self.next();
            }
            return .{ .kind = .minus, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '*') return .{ .kind = .star, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '/') {
            if (self.pos < self.source.len and self.source[self.pos] == '/') {
                self.pos += 1;
                return .{ .kind = .slash_slash, .start = self.start, .end = self.pos, .line = prev_line };
            }
            return .{ .kind = .slash, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '^') return .{ .kind = .caret, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '%') return .{ .kind = .percent, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '#') return .{ .kind = .hash, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '(') return .{ .kind = .lparen, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == ')') return .{ .kind = .rparen, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '[') return .{ .kind = .lbrac, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == ']') return .{ .kind = .rbrac, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '{') return .{ .kind = .lbrace, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '}') return .{ .kind = .rbrace, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == ',') return .{ .kind = .comma, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == ';') return .{ .kind = .semicolon, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == ':') {
            if (self.pos < self.source.len and self.source[self.pos] == ':') {
                self.pos += 1;
                return .{ .kind = .double_colon, .start = self.start, .end = self.pos, .line = prev_line };
            }
            return .{ .kind = .colon, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '&') return .{ .kind = .amp, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '|') return .{ .kind = .pipe, .start = self.start, .end = self.pos, .line = prev_line };
        if (c == '\n' or c == '\r') {
            self.pos -= 1;
            self.consumeNewline();
            return self.next();
        }
        if (c == '=') {
            if (self.pos < self.source.len and self.source[self.pos] == '=') {
                self.pos += 1;
                return .{ .kind = .eq, .start = self.start, .end = self.pos, .line = prev_line };
            }
            return .{ .kind = .assign, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '<') {
            if (self.pos < self.source.len and self.source[self.pos] == '<') {
                self.pos += 1;
                return .{ .kind = .lshift, .start = self.start, .end = self.pos, .line = prev_line };
            }
            if (self.pos < self.source.len and self.source[self.pos] == '=') {
                self.pos += 1;
                return .{ .kind = .le, .start = self.start, .end = self.pos, .line = prev_line };
            }
            return .{ .kind = .lt, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '>') {
            if (self.pos < self.source.len and self.source[self.pos] == '>') {
                self.pos += 1;
                return .{ .kind = .rshift, .start = self.start, .end = self.pos, .line = prev_line };
            }
            if (self.pos < self.source.len and self.source[self.pos] == '=') {
                self.pos += 1;
                return .{ .kind = .ge, .start = self.start, .end = self.pos, .line = prev_line };
            }
            return .{ .kind = .gt, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '~') {
            if (self.pos < self.source.len and self.source[self.pos] == '=') {
                self.pos += 1;
                return .{ .kind = .ne, .start = self.start, .end = self.pos, .line = prev_line };
            }
            return .{ .kind = .tilde, .start = self.start, .end = self.pos, .line = prev_line };
        }
        if (c == '.') {
            if (self.pos < self.source.len and self.source[self.pos] == '.') {
                self.pos += 1;
                if (self.pos < self.source.len and self.source[self.pos] == '.') {
                    self.pos += 1;
                    return .{ .kind = .dotdotdot, .start = self.start, .end = self.pos, .line = prev_line };
                }
                return .{ .kind = .dotdot, .start = self.start, .end = self.pos, .line = prev_line };
            }
            if (self.pos < self.source.len and isDigit(self.source[self.pos])) return self.readNumber();
            return .{ .kind = .dot, .start = self.start, .end = self.pos, .line = prev_line };
        }
        return error.UnexpectedChar;
    }

    fn skipSpace(self: *Lexer) error{UnterminatedString}!void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '\n' or c == '\r') {
                self.consumeNewline();
            } else if (std.ascii.isWhitespace(c)) {
                self.pos += 1;
            } else if (c == '-' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '-') {
                self.pos += 2;
                try self.skipComment();
            } else break;
        }
    }

    fn skipComment(self: *Lexer) error{UnterminatedString}!void {
        if (longBracketLevel(self.source, self.pos)) |level| {
            self.long_comment = true;
            self.long_start_line = self.line;
            self.pos += level + 2;
            _ = try self.scanLongBracket(level);
        } else {
            while (self.pos < self.source.len and self.source[self.pos] != '\n' and self.source[self.pos] != '\r') self.pos += 1;
        }
    }

    fn scanLongBracket(self: *Lexer, level: usize) error{UnterminatedString}!usize {
        while (self.pos < self.source.len) {
            if (longCloseAt(self.source, self.pos, level)) {
                const content_end = self.pos;
                self.pos += level + 2;
                return content_end;
            }
            if (self.source[self.pos] == '\n' or self.source[self.pos] == '\r') {
                self.consumeNewline();
                continue;
            }
            self.pos += 1;
        }
        return error.UnterminatedString;
    }

    fn readLongString(self: *Lexer, level: usize) error{UnterminatedString}!Token {
        const prev = self.line;
        self.long_comment = false;
        self.long_start_line = prev;
        self.pos += level + 2;
        var content_start = self.pos;
        if (content_start < self.source.len and (self.source[content_start] == '\n' or self.source[content_start] == '\r')) {
            self.pos = content_start;
            self.consumeNewline();
            content_start = self.pos;
        }
        self.pos = content_start;
        const content_end = try self.scanLongBracket(level);
        return .{ .kind = .string, .start = content_start, .end = content_end, .line = prev, .is_long_string = true, .raw_start = self.start, .raw_end = self.pos };
    }

    fn finishMalformedNumber(self: *Lexer) void {
        while (self.pos < self.source.len and
            (isHexDigit(self.source[self.pos]) or self.source[self.pos] == '.')) self.pos += 1;
        if (self.pos < self.source.len and
            (isAlpha(self.source[self.pos]) or self.source[self.pos] == '_')) self.pos += 1;
        self.malformed_number = self.source[self.start..self.pos];
    }

    fn numberContinues(self: *Lexer) bool {
        if (self.pos == self.source.len) return false;
        const c = self.source[self.pos];
        return isAlpha(c) or c == '_' or c == '.';
    }

    fn readNumber(self: *Lexer) (error{UnexpectedChar}!Token) {
        errdefer self.finishMalformedNumber();
        const prev = self.line;
        const hex = self.source[self.pos] == '0' and self.pos + 1 < self.source.len and (self.source[self.pos + 1] == 'x' or self.source[self.pos + 1] == 'X');
        if (hex) {
            self.pos += 2;
            var digits: usize = 0;
            while (self.pos < self.source.len and isHexDigit(self.source[self.pos])) : (self.pos += 1) digits += 1;
            var float = false;
            if (self.pos < self.source.len and self.source[self.pos] == '.') {
                if (self.pos + 1 < self.source.len and self.source[self.pos + 1] == '.') return error.UnexpectedChar;
                float = true;
                self.pos += 1;
                while (self.pos < self.source.len and isHexDigit(self.source[self.pos])) : (self.pos += 1) digits += 1;
            }
            if (digits == 0) return error.UnexpectedChar;
            if (self.pos < self.source.len and (self.source[self.pos] == 'p' or self.source[self.pos] == 'P')) {
                float = true;
                self.pos += 1;
                if (self.pos < self.source.len and (self.source[self.pos] == '+' or self.source[self.pos] == '-')) self.pos += 1;
                const exp_start = self.pos;
                while (self.pos < self.source.len and isDigit(self.source[self.pos])) self.pos += 1;
                if (exp_start == self.pos) return error.UnexpectedChar;
            }
            if (self.numberContinues()) return error.UnexpectedChar;
            return .{ .kind = if (float) .number else .integer, .start = self.start, .end = self.pos, .line = prev };
        }
        var float = self.source[self.pos] == '.';
        if (float) self.pos += 1;
        while (self.pos < self.source.len and isDigit(self.source[self.pos])) self.pos += 1;
        if (!float and self.pos < self.source.len and self.source[self.pos] == '.' and !(self.pos + 1 < self.source.len and self.source[self.pos + 1] == '.')) {
            float = true;
            self.pos += 1;
            while (self.pos < self.source.len and isDigit(self.source[self.pos])) self.pos += 1;
        }
        if (self.pos < self.source.len and (self.source[self.pos] == 'e' or self.source[self.pos] == 'E')) {
            float = true;
            self.pos += 1;
            if (self.pos < self.source.len and (self.source[self.pos] == '+' or self.source[self.pos] == '-')) self.pos += 1;
            const exp_start = self.pos;
            while (self.pos < self.source.len and isDigit(self.source[self.pos])) self.pos += 1;
            if (exp_start == self.pos) return error.UnexpectedChar;
        }
        if (self.numberContinues()) return error.UnexpectedChar;
        return .{ .kind = if (float) .number else .integer, .start = self.start, .end = self.pos, .line = prev };
    }

    fn readNameOrKeyword(self: *Lexer) Token {
        const prev = self.line;
        while (self.pos < self.source.len and (isAlphaNum(self.source[self.pos]) or self.source[self.pos] == '_')) self.pos += 1;
        const name = self.source[self.start..self.pos];
        return .{ .kind = kwType(name) orelse .name, .start = self.start, .end = self.pos, .line = prev };
    }

    fn readShortString(self: *Lexer) (error{UnterminatedString}!Token) {
        const quote = self.source[self.pos];
        const prev = self.line;
        self.pos += 1;
        while (self.pos < self.source.len) {
            if (self.source[self.pos] == '\\') {
                self.pos += 1;
                if (self.pos < self.source.len) {
                    if (self.source[self.pos] == '\n' or self.source[self.pos] == '\r') {
                        self.consumeNewline();
                    } else {
                        self.pos += 1;
                    }
                }
            } else if (self.source[self.pos] == quote) {
                self.pos += 1;
                return .{ .kind = .string, .start = self.start, .end = self.pos, .line = prev };
            } else {
                if (self.source[self.pos] == '\n' or self.source[self.pos] == '\r') self.consumeNewline() else self.pos += 1;
            }
        }
        self.unfinished_short = .{ .kind = .string, .start = self.start, .end = self.pos, .line = prev, .unfinished = true };
        return error.UnterminatedString;
    }

    pub fn slice(self: *Lexer, token: Token) []const u8 {
        return self.source[token.start..token.end];
    }
};

fn longBracketLevel(source: []const u8, start: usize) ?usize {
    if (start >= source.len or source[start] != '[') return null;
    var i = start + 1;
    while (i < source.len and source[i] == '=') : (i += 1) {}
    if (i < source.len and source[i] == '[') return i - start - 1;
    return null;
}

fn longCloseAt(source: []const u8, start: usize, level: usize) bool {
    if (start >= source.len or source[start] != ']') return false;
    var i = start + 1;
    var count: usize = 0;
    while (i < source.len and source[i] == '=' and count < level) : (i += 1) count += 1;
    return count == level and i < source.len and source[i] == ']';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}
fn isAlphaNum(c: u8) bool {
    return isDigit(c) or isAlpha(c);
}
fn isHexDigit(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

pub fn parseLuaFloat(text: []const u8) error{InvalidNumber}!f64 {
    if (text.len < 2 or text[0] != '0' or (text[1] != 'x' and text[1] != 'X'))
        return std.fmt.parseFloat(f64, text) catch error.InvalidNumber;
    var i: usize = 2;
    var value: f64 = 0;
    while (i < text.len and text[i] != '.' and text[i] != 'p' and text[i] != 'P') : (i += 1) {
        value = value * 16 + @as(f64, @floatFromInt(std.fmt.charToDigit(text[i], 16) catch return error.InvalidNumber));
    }
    if (i < text.len and text[i] == '.') {
        i += 1;
        var place: f64 = 1.0 / 16.0;
        while (i < text.len and text[i] != 'p' and text[i] != 'P') : (i += 1) {
            value += @as(f64, @floatFromInt(std.fmt.charToDigit(text[i], 16) catch return error.InvalidNumber)) * place;
            place /= 16.0;
        }
    }
    if (i >= text.len or (text[i] != 'p' and text[i] != 'P')) return value;
    const exponent = std.fmt.parseInt(i32, text[i + 1 ..], 10) catch return error.InvalidNumber;
    return value * std.math.pow(f64, 2.0, @floatFromInt(exponent));
}

fn kwType(name: []const u8) ?TokenType {
    if (name.len == 2) {
        if (name[0] == 'd' and name[1] == 'o') return .do_kw;
        if (name[0] == 'i' and name[1] == 'f') return .if_kw;
        if (name[0] == 'i' and name[1] == 'n') return .in_kw;
        if (name[0] == 'o' and name[1] == 'r') return .or_kw;
    }
    if (name.len == 3) {
        if (mem.eql(u8, name, "end")) return .end_kw;
        if (mem.eql(u8, name, "nil")) return .nil_kw;
        if (mem.eql(u8, name, "for")) return .for_kw;
        if (mem.eql(u8, name, "not")) return .not_kw;
        if (mem.eql(u8, name, "and")) return .and_kw;
    }
    if (name.len == 4) {
        if (mem.eql(u8, name, "else")) return .else_kw;
        if (mem.eql(u8, name, "then")) return .then_kw;
        if (mem.eql(u8, name, "true")) return .true_kw;
        if (mem.eql(u8, name, "goto")) return .goto_kw;
    }
    if (name.len == 6) {
        if (mem.eql(u8, name, "global")) return .global_kw;
        if (mem.eql(u8, name, "elseif")) return .elseif_kw;
        if (mem.eql(u8, name, "repeat")) return .repeat_kw;
        if (mem.eql(u8, name, "return")) return .return_kw;
    }
    if (name.len == 5) {
        if (mem.eql(u8, name, "break")) return .break_kw;
        if (mem.eql(u8, name, "false")) return .false_kw;
        if (mem.eql(u8, name, "local")) return .local_kw;
        if (mem.eql(u8, name, "until")) return .until_kw;
        if (mem.eql(u8, name, "while")) return .while_kw;
    }
    if (name.len == 8) {
        if (mem.eql(u8, name, "function")) return .function_kw;
    }
    return null;
}

// ===========================================================================
// AST — arena-allocated expression and statement nodes
// ===========================================================================

pub const UnOp = enum { minus, not_op, len, bnot };
pub const BinOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    pow,
    idiv,
    band,
    bor,
    bxor,
    shl,
    shr,
    concat,
    lt,
    gt,
    le,
    ge,
    eq,
    ne,
    and_op,
    or_op,
};

/// Expression node — allocated via Parser arena.
pub const Exp = union(enum) {
    nil_literal,
    bool_literal: bool,
    number_literal: f64,
    integer_literal: i64,
    string_literal: []const u8,
    vararg,
    vararg_single,
    var_name: []const u8,
    unop: struct { line: u32 = 1, op: UnOp, rhs: *Exp },
    binop: struct { line: u32 = 1, end_line: u32 = 1, op: BinOp, lhs: *Exp, rhs: *Exp },
    call: struct { func: *Exp, args: []*Exp, line: u32 = 1, single_result: bool = false },
    table: struct { fields: []*Exp },
    field: struct { key: *Exp, value: *Exp },
    index: struct { obj: *Exp, key: *Exp },
    dot: struct { obj: *Exp, key: []const u8 },
    method_call: struct { obj: *Exp, method: []const u8, args: []*Exp, line: u32 = 1, single_result: bool = false },
    function: struct { params: [][]const u8, is_vararg: bool, body: []*Stat, vararg_name: ?[]const u8 = null, first_line: u32 = 0, last_line: u32 = 0 },
};

pub const Attribute = enum { none, constant, close };

/// Statement node — allocated via Parser arena.
pub const Stat = union(enum) {
    assign: struct { vars: []*Exp, vals: []*Exp },
    local_assign: struct { names: [][]const u8, vals: []*Exp, attributes: []Attribute = &.{} },
    global_decl: struct {
        default_attribute: Attribute,
        is_wildcard: bool,
        names: [][]const u8,
        attributes: []Attribute,
        vals: []*Exp,
    },
    expr_call: *Exp,
    block: []*Stat,
    if_stmt: struct { cond_line: u32 = 1, cond: *Exp, then_block: []*Stat, else_block: ?[]*Stat },
    while_stmt: struct { cond: *Exp, body: []*Stat },
    repeat_stmt: struct { cond_line: u32 = 1, body: []*Stat, cond: *Exp },
    for_stmt: struct { var_name: []const u8, start: *Exp, end: *Exp, step: ?*Exp, body: []*Stat },
    foreach_stmt: struct { iterator_line: u32 = 1, iter_vars: [][]const u8, iter_exprs: []*Exp, body: []*Stat },
    ret_stmt: struct { vals: []*Exp },
    break_stmt,
    goto_stmt: []const u8,
    label_stmt: []const u8,
    func_def: struct {
        name: []const u8,
        name_fields: [][]const u8 = &.{},
        method_name: ?[]const u8 = null,
        params: [][]const u8,
        is_vararg: bool,
        vararg_name: ?[]const u8 = null,
        body: []*Stat,
        explicit_global: bool = false,
        first_line: u32 = 0,
        last_line: u32 = 0,
    },
    local_func_def: struct { first_line: u32 = 0, last_line: u32 = 0, name: []const u8, params: [][]const u8, is_vararg: bool, body: []*Stat, vararg_name: ?[]const u8 = null },
};

/// A parsed chunk (top-level block of statements).
pub const Chunk = struct { stats: []*Stat };

// Parser error set — explicit to break mutual-recursion inference loops.
const PErr = AllocError || error{ ParseError, UnexpectedChar, UnterminatedString };

pub const Diagnostic = struct {
    message: ?[]const u8 = null,
    line: u32 = 0,
};

// ===========================================================================
// Parser
// ===========================================================================

pub const Parser = struct {
    lexer: Lexer,
    arena: std.heap.ArenaAllocator,
    tok: Token = undefined,
    last_token_line: u32 = 1,
    peek_tok: Token = undefined,
    has_peek: bool = false,
    is_at_end: bool = false,
    vararg_allowed: bool = true,
    diagnostic: ?*Diagnostic = null,
    statement_lines: std.AutoHashMapUnmanaged(*const Stat, u32) = .empty,
    expression_depth: usize = 0,
    unary_depth: usize = 0,
    statement_depth: usize = 0,
    branch_depth: usize = 0,
    table_depth: usize = 0,
    function_line: u32 = 0,

    const max_list_items = 16_384;
    const max_parse_depth = 128;

    fn depthLimit(self: *Parser) PErr {
        if (self.diagnostic) |diagnostic| {
            diagnostic.message = "C stack overflow";
        }
        return error.ParseError;
    }

    fn appendBounded(comptime T: type, list: *std.ArrayList(T), allocator: std.mem.Allocator, value: T) PErr!void {
        if (list.items.len >= max_list_items) return error.ParseError;
        try list.append(allocator, value);
    }

    pub fn init(source: []const u8) Parser {
        return Parser{
            .lexer = Lexer.init(source),
            .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        };
    }

    pub fn initDiagnosed(source: []const u8, diagnostic: *Diagnostic) Parser {
        var p = init(source);
        p.diagnostic = diagnostic;
        return p;
    }

    fn syntaxError(self: *Parser, token: Token, message: []const u8) PErr {
        if (self.diagnostic) |diagnostic| {
            const spelling = self.lexer.source[token.raw_start orelse token.start .. token.raw_end orelse token.end];
            const near = if (token.kind == .eof) "<eof>" else std.fmt.allocPrint(self.arena.allocator(), "'{s}'", .{spelling}) catch return error.OutOfMemory;
            diagnostic.* = .{ .line = token.line, .message = std.fmt.allocPrint(self.arena.allocator(), "{s} near {s}", .{ message, near }) catch return error.OutOfMemory };
        }
        return error.ParseError;
    }

    fn reportExpected(self: *Parser, token: Token, expected: []const u8) void {
        if (self.diagnostic) |diagnostic| {
            diagnostic.line = token.line;
            diagnostic.message = std.fmt.allocPrint(
                self.arena.allocator(),
                "expected {s}, got {s}",
                .{ expected, @tagName(token.kind) },
            ) catch null;
        }
    }

    pub fn deinit(self: *Parser) void {
        self.arena.deinit();
    }

    // -------- token helpers --------

    fn lexToken(self: *Parser) (error{ UnterminatedString, UnexpectedChar }!Token) {
        return self.lexer.next() catch |err| {
            if (err == error.UnterminatedString) {
                if (self.lexer.unfinished_short) |token| {
                    self.lexer.unfinished_short = null;
                    return token;
                }
                if (self.diagnostic) |diagnostic| diagnostic.* = .{
                    .message = std.fmt.allocPrint(self.arena.allocator(), "unfinished long {s} (starting at line {d}) near <eof>", .{ if (self.lexer.long_comment) "comment" else "string", self.lexer.long_start_line }) catch null,
                    .line = self.lexer.line,
                };
            }
            return err;
        };
    }

    fn nextT(self: *Parser) (error{ UnterminatedString, UnexpectedChar }!Token) {
        if (self.is_at_end) return .{ .kind = .eof, .start = self.lexer.pos, .end = self.lexer.pos, .line = self.lexer.line };
        if (self.has_peek) {
            self.has_peek = false;
            self.last_token_line = self.peek_tok.line;
            return self.peek_tok;
        }
        self.tok = try self.lexToken();
        self.last_token_line = self.tok.line;
        if (self.tok.kind == .global_kw) self.tok.kind = .name;
        if (self.tok.kind == .eof) self.is_at_end = true;
        return self.tok;
    }

    fn peekT(self: *Parser) (error{ UnterminatedString, UnexpectedChar }!Token) {
        if (self.is_at_end) return .{ .kind = .eof, .start = self.lexer.pos, .end = self.lexer.pos, .line = self.lexer.line };
        if (!self.has_peek) {
            self.peek_tok = try self.lexToken();
            if (self.peek_tok.kind == .global_kw) self.peek_tok.kind = .name;
            self.has_peek = true;
            if (self.peek_tok.kind == .eof) self.is_at_end = true;
        }
        return self.peek_tok;
    }

    fn expect(self: *Parser, kind: TokenType) PErr!void {
        const t = try self.nextT();
        if (t.kind != kind) {
            self.reportExpected(t, @tagName(kind));
            return error.ParseError;
        }
    }

    fn stringError(self: *Parser, token: Token, reason: []const u8, end: usize) PErr {
        if (self.diagnostic) |diagnostic| {
            const prefix = self.lexer.slice(token)[0..@min(end, token.end - token.start)];
            var location = Lexer.init(prefix);
            location.line = token.line;
            while (location.pos < prefix.len) {
                if (prefix[location.pos] == '\r' or prefix[location.pos] == '\n')
                    location.consumeNewline()
                else
                    location.pos += 1;
            }
            diagnostic.* = .{
                .message = std.fmt.allocPrint(self.arena.allocator(), "{s} near '{s}'", .{ reason, prefix }) catch return error.OutOfMemory,
                .line = location.line,
            };
        }
        return error.ParseError;
    }

    fn stringValue(self: *Parser, token: Token) PErr![]const u8 {
        var raw = self.lexer.slice(token);
        const is_short = !token.is_long_string;
        if (is_short) raw = raw[1 .. raw.len - @intFromBool(!token.unfinished)];
        var out = try self.arena.allocator().alloc(u8, raw.len);
        var len: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (is_short and raw[i] == '\\') {
                i += 1;
                if (i == raw.len) break;
                const c = raw[i];
                if (c == 'z') {
                    while (i + 1 < raw.len and std.ascii.isWhitespace(raw[i + 1])) i += 1;
                    continue;
                }
                if (c == 'u') {
                    i += 1;
                    if (i == raw.len or raw[i] != '{') return self.stringError(token, "missing '{'", i + 2);
                    i += 1;
                    const start = i;
                    var cp: u32 = 0;
                    while (i < raw.len and raw[i] != '}') : (i += 1) {
                        const digit = std.fmt.charToDigit(raw[i], 16) catch break;
                        if (cp > (@as(u32, 0x7fffffff) - digit) / 16) return self.stringError(token, "UTF-8 value too large", i + 2);
                        cp = cp * 16 + digit;
                    }
                    if (i == start) return self.stringError(token, "hexadecimal digit expected", i + 2);
                    if (i == raw.len or raw[i] != '}') return self.stringError(token, "missing '}'", i + 2);
                    var buffer: [6]u8 = undefined;
                    const encoded = @import("../shared/utf8.zig").encode(cp, &buffer) catch return error.ParseError;
                    @memcpy(out[len..][0..encoded.len], encoded);
                    len += encoded.len;
                    continue;
                }
                out[len] = switch (c) {
                    'a' => 7,
                    'b' => 8,
                    'f' => 12,
                    'n' => 10,
                    'r' => 13,
                    't' => 9,
                    'v' => 11,
                    '\\', '"', '\'' => c,
                    '\r', '\n' => blk: {
                        if (i + 1 < raw.len and raw[i + 1] != c and
                            (raw[i + 1] == '\r' or raw[i + 1] == '\n')) i += 1;
                        break :blk '\n';
                    },
                    'x' => blk: {
                        if (i + 1 >= raw.len) return self.stringError(token, "hexadecimal digit expected", i + 3);
                        const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return self.stringError(token, "hexadecimal digit expected", i + 3);
                        if (i + 2 >= raw.len) return self.stringError(token, "hexadecimal digit expected", i + 4);
                        const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return self.stringError(token, "hexadecimal digit expected", i + 4);
                        i += 2;
                        break :blk hi * 16 + lo;
                    },
                    '0'...'9' => blk: {
                        var n: u16 = c - '0';
                        var count: usize = 1;
                        while (count < 3 and i + 1 < raw.len and std.ascii.isDigit(raw[i + 1])) : (count += 1) {
                            i += 1;
                            n = n * 10 + raw[i] - '0';
                        }
                        if (n > 255) return self.stringError(token, "decimal escape too large", i + 3);
                        break :blk @intCast(n);
                    },
                    else => return self.stringError(token, "invalid escape sequence", i + 2),
                };
                len += 1;
            } else if (is_short and (raw[i] == '\r' or raw[i] == '\n')) {
                return error.ParseError;
            } else if (raw[i] == '\r') {
                out[len] = '\n';
                len += 1;
                if (i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            } else if (raw[i] == '\n') {
                out[len] = '\n';
                len += 1;
                if (i + 1 < raw.len and raw[i + 1] == '\r') i += 1;
            } else {
                out[len] = raw[i];
                len += 1;
            }
        }
        if (token.unfinished) {
            if (self.diagnostic) |diagnostic| diagnostic.* = .{ .line = self.lexer.line, .message = "unfinished string near <eof>" };
            return error.UnterminatedString;
        }
        return out[0..len];
    }

    fn tryConsume(self: *Parser, kind: TokenType) bool {
        const t = self.peekT() catch return false;
        if (t.kind == kind) {
            _ = self.nextT() catch {};
            return true;
        }
        return false;
    }

    fn isNext(self: *Parser, kind: TokenType) bool {
        const t = self.peekT() catch return false;
        return t.kind == kind;
    }

    fn curSlice(self: *Parser) []const u8 {
        if (self.has_peek) return self.lexer.slice(self.peek_tok);
        return self.lexer.slice(self.tok);
    }

    // -------- arena allocation --------

    fn allocExp(self: *Parser, kind: Exp) AllocError!*Exp {
        const ptr = try self.arena.allocator().create(Exp);
        ptr.* = kind;
        return ptr;
    }

    fn allocStat(self: *Parser, kind: Stat) AllocError!*Stat {
        const ptr = try self.arena.allocator().create(Stat);
        ptr.* = kind;
        return ptr;
    }

    fn allocSlice(self: *Parser, comptime T: type, items: []const T) AllocError![]T {
        const copy = try self.arena.allocator().alloc(T, items.len);
        @memcpy(copy, items[0..copy.len]);
        return copy;
    }

    fn allocExps(self: *Parser, items: []const *Exp) AllocError![]*Exp {
        return self.allocSlice(*Exp, items);
    }

    fn allocStats(self: *Parser, items: []const *Stat) AllocError![]*Stat {
        return self.allocSlice(*Stat, items);
    }

    fn allocNames(self: *Parser, items: []const []const u8) AllocError![][]const u8 {
        return self.allocSlice([]const u8, items);
    }

    // -------- chunk --------

    pub fn parseChunk(self: *Parser) PErr!Chunk {
        var buf: [1024]*Stat = undefined;
        var len: usize = 0;
        while (true) {
            const t = try self.peekT();
            if (t.kind == .eof) break;
            if (t.kind == .semicolon) {
                _ = try self.nextT();
                continue;
            }
            if (t.kind == .return_kw) {
                if (len == buf.len) return error.ParseError;
                buf[len] = try self.parseReturn();
                try self.statement_lines.put(self.arena.allocator(), buf[len], t.line);
                len += 1;
                break;
            }
            if (len == buf.len) return error.ParseError;
            buf[len] = try self.parseStat();
            try self.statement_lines.put(self.arena.allocator(), buf[len], t.line);
            len += 1;
        }
        return Chunk{ .stats = try self.allocStats(buf[0..len]) };
    }

    /// Loading a complete source string must not ignore tokens after RETURN.
    pub fn parseCompleteChunk(self: *Parser) PErr!Chunk {
        const chunk = self.parseChunk() catch |err| {
            if (self.diagnostic) |diagnostic| {
                if (diagnostic.message == null and err == error.ParseError) {
                    const token = try self.peekT();
                    self.reportExpected(token, "valid syntax");
                }
            }
            return err;
        };
        if ((try self.peekT()).kind == .semicolon) _ = try self.nextT();
        const trailing = try self.peekT();
        if (trailing.kind != .eof) {
            self.reportExpected(trailing, "end of input");
            return error.ParseError;
        }
        return chunk;
    }

    // -------- statements --------

    fn parseStat(self: *Parser) PErr!*Stat {
        if (self.statement_depth >= max_parse_depth) return self.depthLimit();
        self.statement_depth += 1;
        defer self.statement_depth -= 1;
        const t = try self.peekT();
        // "global" is contextual, not reserved in expressions or name positions.
        if (t.kind == .name and mem.eql(u8, self.lexer.slice(t), "global")) {
            var lookahead = self.lexer;
            switch ((try lookahead.next()).kind) {
                .name, .global_kw, .lt, .star, .function_kw => return self.parseGlobal(),
                else => {},
            }
        }
        return switch (t.kind) {
            .if_kw => self.parseIf(),
            .while_kw => self.parseWhile(),
            .repeat_kw => self.parseRepeat(),
            .for_kw => self.parseFor(),
            .local_kw => self.parseLocal(),
            .function_kw => self.parseTopFuncDef(),
            .break_kw => self.parseBreak(),
            .goto_kw => self.parseGoto(),
            .double_colon => self.parseLabel(),
            .do_kw => self.parseDoBlock(),
            .return_kw => self.parseReturn(),
            .semicolon => blk: {
                _ = try self.nextT();
                break :blk try self.parseStat();
            },
            else => self.parseAssignOrCall(),
        };
    }

    fn parseReturn(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const t = try self.peekT();
        if (isStmtEnd(t.kind)) {
            return self.allocStat(Stat{ .ret_stmt = .{ .vals = &[_]*Exp{} } });
        }
        const vals = try self.parseExpList();
        return self.allocStat(Stat{ .ret_stmt = .{ .vals = vals } });
    }

    fn parseBlock(self: *Parser) PErr![]*Stat {
        var buf: [1024]*Stat = undefined;
        var len: usize = 0;
        while (true) {
            const t = try self.peekT();
            if (isBlockEnd(t.kind)) break;
            if (t.kind == .semicolon) {
                _ = try self.nextT();
                continue;
            }
            if (len == buf.len) return error.ParseError;
            buf[len] = try self.parseStat();
            try self.statement_lines.put(self.arena.allocator(), buf[len], t.line);
            len += 1;
        }
        return self.allocStats(buf[0..len]);
    }

    fn parseIf(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const statement = try self.parseIfBranch();
        try self.expect(.end_kw);
        return statement;
    }

    // `if` and every `elseif` share a condition/body rule. Only the outer
    // statement consumes `end`, regardless of the number of branches.
    fn parseIfBranch(self: *Parser) PErr!*Stat {
        if (self.branch_depth >= max_parse_depth) return self.depthLimit();
        self.branch_depth += 1;
        defer self.branch_depth -= 1;
        const cond_line = (try self.peekT()).line;
        const cond = try self.parseExp();
        try self.expect(.then_kw);
        const then_block = try self.parseBlock();
        var else_block: ?[]*Stat = null;
        if (self.tryConsume(.elseif_kw)) {
            const branch = try self.parseIfBranch();
            else_block = try self.allocStats(&[_]*Stat{branch});
        } else if (self.tryConsume(.else_kw)) {
            else_block = try self.parseBlock();
        }
        return self.allocStat(Stat{
            .if_stmt = .{ .cond_line = cond_line, .cond = cond, .then_block = then_block, .else_block = else_block },
        });
    }

    fn parseWhile(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const cond = try self.parseExp();
        try self.expect(.do_kw);
        const body = try self.parseBlock();
        try self.expect(.end_kw);
        return self.allocStat(Stat{ .while_stmt = .{ .cond = cond, .body = body } });
    }

    fn parseRepeat(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const body = try self.parseBlock();
        try self.expect(.until_kw);
        const cond_line = (try self.peekT()).line;
        const cond = try self.parseExp();
        return self.allocStat(Stat{ .repeat_stmt = .{ .body = body, .cond = cond, .cond_line = cond_line } });
    }

    fn parseFor(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const name_tok = try self.nextT();
        if (name_tok.kind != .name) return self.syntaxError(name_tok, "<name> expected");
        const var_name = self.lexer.slice(name_tok);
        const t = try self.peekT();
        if (t.kind == .assign) {
            // numeric for: for var = start, end, step do
            _ = try self.nextT();
            const start = try self.parseExp();
            try self.expect(.comma);
            const end = try self.parseExp();
            var step: ?*Exp = null;
            if (self.tryConsume(.comma)) {
                step = try self.parseExp();
            }
            try self.expect(.do_kw);
            const body = try self.parseBlock();
            try self.expect(.end_kw);
            return self.allocStat(Stat{ .for_stmt = .{
                .var_name = var_name,
                .start = start,
                .end = end,
                .step = step,
                .body = body,
            } });
        } else {
            // generic for: for n1, n2, ... in iter do
            var vbuf: [64][]const u8 = undefined;
            var vlen: usize = 0;
            if (vlen == vbuf.len) return error.ParseError;
            vbuf[vlen] = var_name;
            vlen += 1;
            while (self.tryConsume(.comma)) {
                const v = try self.nextT();
                if (v.kind != .name or vlen == vbuf.len) return error.ParseError;
                vbuf[vlen] = self.lexer.slice(v);
                vlen += 1;
            }
            try self.expect(.in_kw);
            const iter = try self.parseExpList();
            const iterator_line = self.last_token_line;
            try self.expect(.do_kw);
            const body = try self.parseBlock();
            try self.expect(.end_kw);
            return self.allocStat(Stat{ .foreach_stmt = .{
                .iterator_line = iterator_line,
                .iter_vars = try self.allocNames(vbuf[0..vlen]),
                .iter_exprs = iter,
                .body = body,
            } });
        }
    }

    fn parseLocal(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const keyword = try self.peekT();
        if (self.tryConsume(.function_kw)) {
            const name_tok = try self.nextT();
            if (name_tok.kind != .name) return error.ParseError;
            const fn_name = self.lexer.slice(name_tok);
            const params = try self.parseParams();
            const enclosing_line = self.function_line;
            self.function_line = keyword.line;
            defer self.function_line = enclosing_line;
            const outer_vararg_allowed = self.vararg_allowed;
            self.vararg_allowed = params.is_vararg;
            defer self.vararg_allowed = outer_vararg_allowed;
            const body = try self.parseBlock();
            const end = try self.peekT();
            try self.expect(.end_kw);
            return self.allocStat(Stat{ .local_func_def = .{ .first_line = keyword.line, .last_line = end.line, .name = fn_name, .params = params.names, .is_vararg = params.is_vararg, .vararg_name = params.vararg_name, .body = body } });
        }
        const default_attribute = try self.parseAttribute();
        const declaration = try self.parseAttributedNames();
        if (declaration.names.len > 200) {
            if (self.diagnostic) |diagnostic| diagnostic.* = .{
                .line = keyword.line,
                .message = try std.fmt.allocPrint(self.arena.allocator(), "too many local variables in function at line {d}", .{self.function_line}),
            };
            return error.ParseError;
        }
        for (declaration.attributes) |*attribute| {
            if (attribute.* == .none) attribute.* = default_attribute;
        }
        var vals: []*Exp = &[_]*Exp{};
        if (self.tryConsume(.assign)) {
            vals = try self.parseExpList();
        }
        return self.allocStat(Stat{ .local_assign = .{
            .names = declaration.names,
            .vals = vals,
            .attributes = declaration.attributes,
        } });
    }

    const AttributedNames = struct { names: [][]const u8, attributes: []Attribute };

    fn parseAttributedNames(self: *Parser) PErr!AttributedNames {
        var names: [256][]const u8 = undefined;
        var attributes: [256]Attribute = undefined;
        var count: usize = 0;
        while (true) {
            if (count == names.len) return self.syntaxError(try self.peekT(), "too many names");
            const name = try self.nextT();
            if (name.kind != .name) return error.ParseError;
            names[count] = self.lexer.slice(name);
            attributes[count] = try self.parseAttribute();
            count += 1;
            if (!self.tryConsume(.comma)) break;
        }
        return .{
            .names = try self.allocNames(names[0..count]),
            .attributes = try self.allocSlice(Attribute, attributes[0..count]),
        };
    }

    fn parseAttribute(self: *Parser) PErr!Attribute {
        if (!self.tryConsume(.lt)) return .none;
        const attribute = try self.nextT();
        if (attribute.kind != .name) {
            self.reportExpected(attribute, "attribute name");
            return error.ParseError;
        }
        const name = self.lexer.slice(attribute);
        const result: Attribute = if (mem.eql(u8, name, "const"))
            .constant
        else if (mem.eql(u8, name, "close"))
            .close
        else {
            if (self.diagnostic) |diagnostic| {
                diagnostic.line = attribute.line;
                diagnostic.message = std.fmt.allocPrint(
                    self.arena.allocator(),
                    "unknown attribute '{s}'",
                    .{name},
                ) catch null;
            }
            return error.ParseError;
        };
        try self.expect(.gt);
        return result;
    }

    fn parseGlobal(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        if (self.isNext(.function_kw)) {
            const declaration = try self.parseTopFuncDef();
            // Explicit global declarations introduce one name, not a table field.
            if (declaration.*.func_def.name_fields.len != 0 or declaration.*.func_def.method_name != null) return error.ParseError;
            declaration.*.func_def.explicit_global = true;
            return declaration;
        }
        const default_attribute = try self.parseAttribute();
        if (self.tryConsume(.star)) {
            return self.allocStat(.{ .global_decl = .{
                .default_attribute = default_attribute,
                .is_wildcard = true,
                .names = &.{},
                .attributes = &.{},
                .vals = &.{},
            } });
        }
        // As in the Dart AST, `global none` is retained as a named declaration;
        // interpreting the declaration policy belongs to semantic analysis.
        const declaration = try self.parseAttributedNames();
        const vals: []*Exp = if (self.tryConsume(.assign)) try self.parseExpList() else &.{};
        return self.allocStat(.{ .global_decl = .{
            .default_attribute = default_attribute,
            .is_wildcard = false,
            .names = declaration.names,
            .attributes = declaration.attributes,
            .vals = vals,
        } });
    }

    fn parseTopFuncDef(self: *Parser) PErr!*Stat {
        const keyword = try self.nextT();
        const name_tok = try self.nextT();
        if (name_tok.kind != .name) return error.ParseError;
        const fn_name = self.lexer.slice(name_tok);
        var fields: std.ArrayList([]const u8) = .empty;
        while (self.tryConsume(.dot)) {
            const field = try self.nextT();
            if (field.kind != .name) return error.ParseError;
            try fields.append(self.arena.allocator(), self.lexer.slice(field));
        }
        var method: ?[]const u8 = null;
        if (self.tryConsume(.colon)) {
            const field = try self.nextT();
            if (field.kind != .name) return error.ParseError;
            method = self.lexer.slice(field);
        }
        const params = try self.parseParams();
        const enclosing_line = self.function_line;
        self.function_line = keyword.line;
        defer self.function_line = enclosing_line;
        const outer_vararg_allowed = self.vararg_allowed;
        self.vararg_allowed = params.is_vararg;
        defer self.vararg_allowed = outer_vararg_allowed;
        const body = try self.parseBlock();
        const end = try self.peekT();
        try self.expect(.end_kw);
        return self.allocStat(Stat{ .func_def = .{
            .first_line = keyword.line,
            .last_line = end.line,
            .name = fn_name,
            .name_fields = try fields.toOwnedSlice(self.arena.allocator()),
            .method_name = method,
            .params = params.names,
            .is_vararg = params.is_vararg,
            .vararg_name = params.vararg_name,
            .body = body,
        } });
    }

    fn parseBreak(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        return self.allocStat(Stat{ .break_stmt = {} });
    }

    fn parseGoto(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const name = try self.nextT();
        if (name.kind != .name) return error.ParseError;
        return self.allocStat(.{ .goto_stmt = self.lexer.slice(name) });
    }

    fn parseLabel(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const name = try self.nextT();
        if (name.kind != .name) return error.ParseError;
        try self.expect(.double_colon);
        return self.allocStat(.{ .label_stmt = self.lexer.slice(name) });
    }

    fn parseDoBlock(self: *Parser) PErr!*Stat {
        _ = try self.nextT();
        const body = try self.parseBlock();
        try self.expect(.end_kw);
        return self.allocStat(Stat{ .block = body });
    }

    const Params = struct { names: [][]const u8, is_vararg: bool, vararg_name: ?[]const u8 };

    fn parseParams(self: *Parser) PErr!Params {
        try self.expect(.lparen);
        var names: std.ArrayList([]const u8) = .empty;
        var is_vararg = false;
        var vararg_name: ?[]const u8 = null;
        while (true) {
            const t = try self.peekT();
            if (t.kind == .rparen) break;
            if (t.kind == .dotdotdot) {
                _ = try self.nextT();
                is_vararg = true;
                if (self.isNext(.name)) {
                    const name = try self.nextT();
                    vararg_name = self.lexer.slice(name);
                }
                break;
            }
            const name_tok = try self.nextT();
            if (name_tok.kind != .name) return error.ParseError;
            try names.append(self.arena.allocator(), self.lexer.slice(name_tok));
            if (!self.tryConsume(.comma)) break;
        }
        try self.expect(.rparen);
        return .{
            .names = try names.toOwnedSlice(self.arena.allocator()),
            .is_vararg = is_vararg,
            .vararg_name = vararg_name,
        };
    }

    fn parseAssignOrCall(self: *Parser) PErr!*Stat {
        const prefix = try self.parsePrefixExp();
        const lhs = prefix.node;
        const t = try self.peekT();
        if ((t.kind == .assign or t.kind == .comma) and !prefix.assignable) return error.ParseError;
        if (t.kind == .assign) {
            _ = try self.nextT();
            const vals = try self.parseExpList();
            return self.allocStat(Stat{ .assign = .{ .vars = try self.allocExps(&[_]*Exp{lhs}), .vals = vals } });
        }
        if (t.kind == .comma) {
            var vbuf: [256]*Exp = undefined;
            var vlen: usize = 0;
            vbuf[vlen] = lhs;
            vlen += 1;
            while (self.tryConsume(.comma)) {
                const next = try self.parsePrefixExp();
                if (!next.assignable) return error.ParseError;
                if (vlen == vbuf.len) return self.syntaxError(try self.peekT(), "too many variables");
                vbuf[vlen] = next.node;
                vlen += 1;
            }
            try self.expect(.assign);
            const vals = try self.parseExpList();
            return self.allocStat(Stat{ .assign = .{ .vars = try self.allocExps(vbuf[0..vlen]), .vals = vals } });
        }
        if (!prefix.call_statement) return self.syntaxError(t, "syntax error");
        return self.allocStat(Stat{ .expr_call = lhs });
    }

    // -------- expressions --------

    fn parseExp(self: *Parser) PErr!*Exp {
        return self.parseSubExp(0);
    }

    fn parseSubExp(self: *Parser, min_prec: usize) PErr!*Exp {
        if (self.expression_depth >= max_parse_depth) return self.depthLimit();
        self.expression_depth += 1;
        defer self.expression_depth -= 1;
        return self.parseBinopRest(try self.parseUnary(), min_prec);
    }

    fn parseBinopRest(self: *Parser, initial: *Exp, min_prec: usize) PErr!*Exp {
        var lhs = initial;
        while (true) {
            const t = try self.peekT();
            const binop = tokenToBinop(t.kind) orelse break;
            const prec = binopPrecedence(binop);
            if (prec < min_prec) break;
            _ = try self.nextT();
            const right_associative = binop == .pow or binop == .concat;
            const rhs = try self.parseSubExp(if (right_associative) prec else prec + 1);
            lhs = try self.allocExp(Exp{ .binop = .{ .line = t.line, .end_line = self.last_token_line, .op = binop, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    fn parseUnary(self: *Parser) PErr!*Exp {
        if (self.unary_depth >= max_parse_depth) return self.depthLimit();
        self.unary_depth += 1;
        defer self.unary_depth -= 1;
        const t = try self.peekT();
        const op: UnOp = switch (t.kind) {
            .minus => .minus,
            .not_kw => .not_op,
            .hash => .len,
            .tilde => .bnot,
            else => return self.parsePrimary(),
        };
        _ = try self.nextT();
        return self.allocExp(.{ .unop = .{ .line = t.line, .op = op, .rhs = try self.parseSubExp(binopPrecedence(.pow)) } });
    }

    fn parsePrimary(self: *Parser) PErr!*Exp {
        const t = try self.nextT();
        if (t.kind == .nil_kw) return self.allocExp(Exp{ .nil_literal = {} });
        if (t.kind == .true_kw) return self.allocExp(Exp{ .bool_literal = true });
        if (t.kind == .false_kw) return self.allocExp(Exp{ .bool_literal = false });
        if (t.kind == .number) {
            const slice = self.lexer.slice(t);
            const val = parseLuaFloat(slice) catch return error.ParseError;
            return self.allocExp(Exp{ .number_literal = val });
        }
        if (t.kind == .integer) {
            const slice = self.lexer.slice(t);
            var val: i64 = undefined;
            if (slice.len > 2 and slice[0] == '0' and (slice[1] == 'x' or slice[1] == 'X')) {
                var bits: u64 = 0;
                for (slice[2..]) |c| bits = bits *% 16 +% @as(u64, std.fmt.charToDigit(c, 16) catch return error.ParseError);
                val = @bitCast(bits);
            } else {
                val = std.fmt.parseInt(i64, slice, 10) catch |err| switch (err) {
                    error.Overflow => return self.allocExp(.{
                        .number_literal = parseLuaFloat(slice) catch return error.ParseError,
                    }),
                    else => return error.ParseError,
                };
            }
            return self.allocExp(Exp{ .integer_literal = val });
        }
        if (t.kind == .string) {
            return self.allocExp(Exp{ .string_literal = try self.stringValue(t) });
        }
        if (t.kind == .dotdotdot) {
            if (!self.vararg_allowed) return error.ParseError;
            return self.allocExp(Exp{ .vararg = {} });
        }
        if (t.kind == .name) {
            const name = self.lexer.slice(t);
            const exp = try self.allocExp(Exp{ .var_name = name });
            return self.parseSuffix(exp);
        }
        if (t.kind == .lparen) {
            const exp = try self.parseExp();
            try self.expect(.rparen);
            if (exp.* == .call) exp.call.single_result = true;
            if (exp.* == .method_call) exp.method_call.single_result = true;
            if (exp.* == .vararg) exp.* = .vararg_single;
            return self.parseSuffix(exp);
        }
        if (t.kind == .lbrace) return self.parseTableConstructor(t.line);
        if (t.kind == .function_kw) return self.parseFuncExp(t.line);
        return self.syntaxError(t, "unexpected symbol");
    }

    fn parseSuffix(self: *Parser, exp: *Exp) PErr!*Exp {
        var current = exp;
        while (true) {
            const t = try self.peekT();
            if (t.kind == TokenType.dot) {
                _ = try self.nextT();
                const name_tok = try self.nextT();
                if (name_tok.kind != .name) return error.ParseError;
                const key = self.lexer.slice(name_tok);
                current = try self.allocExp(Exp{ .dot = .{ .obj = current, .key = key } });
            } else if (t.kind == .lbrac) {
                _ = try self.nextT();
                const key = try self.parseExp();
                try self.expect(.rbrac);
                current = try self.allocExp(Exp{ .index = .{ .obj = current, .key = key } });
            } else if (t.kind == .colon) {
                _ = try self.nextT();
                const name_tok = try self.nextT();
                if (name_tok.kind != .name) return error.ParseError;
                const method = self.lexer.slice(name_tok);
                const args = try self.parseCallArgs();
                current = try self.allocExp(Exp{ .method_call = .{ .obj = current, .method = method, .args = args, .line = t.line } });
            } else if (t.kind == .lparen or t.kind == .lbrace or t.kind == .string) {
                const args = try self.parseCallArgs();
                current = try self.allocExp(Exp{ .call = .{ .func = current, .args = args, .line = t.line } });
            } else {
                break;
            }
        }
        return current;
    }

    fn parseCallArgs(self: *Parser) PErr![]*Exp {
        const t = try self.peekT();
        if (t.kind == .lparen) {
            _ = try self.nextT();
            var buf: [256]*Exp = undefined;
            var len: usize = 0;
            while (true) {
                const n = try self.peekT();
                if (n.kind == .rparen) break;
                if (len == buf.len) return self.syntaxError(try self.peekT(), "too many registers");
                buf[len] = try self.parseExp();
                len += 1;
                if (!self.tryConsume(.comma)) break;
            }
            try self.expect(.rparen);
            return self.allocExps(buf[0..len]);
        }
        if (t.kind == .lbrace) {
            _ = try self.nextT();
            const table = try self.parseTableConstructor(t.line);
            return self.allocExps(&[_]*Exp{table});
        }
        if (t.kind == .string) {
            _ = try self.nextT();
            const val = try self.allocExp(Exp{ .string_literal = try self.stringValue(t) });
            return self.allocExps(&[_]*Exp{val});
        }
        return error.ParseError;
    }

    const Prefix = struct { node: *Exp, assignable: bool, call_statement: bool };

    fn parsePrefixExp(self: *Parser) PErr!Prefix {
        const t = try self.peekT();
        if (t.kind == .lparen) {
            _ = try self.nextT();
            const exp = try self.parseExp();
            try self.expect(.rparen);
            const result = try self.parseSuffix(exp);
            return .{
                .node = result,
                .assignable = result != exp and (result.* == .dot or result.* == .index),
                .call_statement = result != exp and (result.* == .call or result.* == .method_call),
            };
        }
        if (t.kind == .name) {
            const name_tok = try self.nextT();
            const name = self.lexer.slice(name_tok);
            const result = try self.parseSuffix(try self.allocExp(Exp{ .var_name = name }));
            return .{
                .node = result,
                .assignable = result.* == .var_name or result.* == .dot or result.* == .index,
                .call_statement = result.* == .call or result.* == .method_call,
            };
        }
        return self.syntaxError(t, "unexpected symbol");
    }

    fn parseExpList(self: *Parser) PErr![]*Exp {
        var buf: [256]*Exp = undefined;
        var len: usize = 0;
        buf[len] = try self.parseExp();
        len += 1;
        while (self.tryConsume(.comma)) {
            if (len == buf.len) return self.syntaxError(try self.peekT(), "too many registers");
            buf[len] = try self.parseExp();
            len += 1;
        }
        return self.allocExps(buf[0..len]);
    }

    fn parseTableConstructor(self: *Parser, first_line: u32) PErr!*Exp {
        // NOTE: caller must have already consumed '{'
        if (self.table_depth >= max_parse_depth) return self.depthLimit();
        self.table_depth += 1;
        defer self.table_depth -= 1;
        var fields: std.ArrayList(*Exp) = .empty;
        defer fields.deinit(self.arena.allocator());
        while (true) {
            const t = try self.peekT();
            if (t.kind == .rbrace) break;
            if (t.kind == .lbrac) {
                _ = try self.nextT();
                const key = try self.parseExp();
                try self.expect(.rbrac);
                try self.expect(.assign);
                const val = try self.parseExp();
                try appendBounded(*Exp, &fields, self.arena.allocator(), try self.allocExp(Exp{ .field = .{ .key = key, .value = val } }));
            } else if (t.kind == .name) {
                const name_tok = try self.nextT();
                const name = self.lexer.slice(name_tok);
                if (self.tryConsume(.assign)) {
                    const key = try self.allocExp(Exp{ .string_literal = name });
                    const val = try self.parseExp();
                    try appendBounded(*Exp, &fields, self.arena.allocator(), try self.allocExp(Exp{ .field = .{ .key = key, .value = val } }));
                } else {
                    // A bare name may begin a call or indexed expression in a field.
                    const expression = try self.parseSuffix(try self.allocExp(Exp{ .var_name = name }));
                    try appendBounded(*Exp, &fields, self.arena.allocator(), try self.parseBinopRest(expression, 0));
                }
            } else {
                try appendBounded(*Exp, &fields, self.arena.allocator(), try self.parseExp());
            }
            if (self.tryConsume(.comma) or self.tryConsume(.semicolon)) continue;
            const closing = try self.peekT();
            if (closing.kind != .rbrace) {
                const msg = if (closing.line == first_line) "'}' expected" else try std.fmt.allocPrint(self.arena.allocator(), "'}}' expected (to close '{{' at line {d})", .{first_line});
                return self.syntaxError(closing, msg);
            }
        }
        try self.expect(.rbrace);
        return self.allocExp(Exp{ .table = .{ .fields = try self.allocExps(fields.items) } });
    }

    fn parseFuncExp(self: *Parser, first_line: u32) PErr!*Exp {
        // parsePrimary has already consumed the function keyword.
        const params = try self.parseParams();
        const enclosing_line = self.function_line;
        self.function_line = first_line;
        defer self.function_line = enclosing_line;
        const outer_vararg_allowed = self.vararg_allowed;
        self.vararg_allowed = params.is_vararg;
        defer self.vararg_allowed = outer_vararg_allowed;
        const body = try self.parseBlock();
        const end = try self.peekT();
        try self.expect(.end_kw);
        return self.allocExp(Exp{ .function = .{ .first_line = first_line, .last_line = end.line, .params = params.names, .is_vararg = params.is_vararg, .vararg_name = params.vararg_name, .body = body } });
    }
};

fn tokenToBinop(kind: TokenType) ?BinOp {
    return switch (kind) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .slash => .div,
        .slash_slash => .idiv,
        .caret => .pow,
        .percent => .mod,
        .amp => .band,
        .pipe => .bor,
        .tilde => .bxor,
        .lshift => .shl,
        .rshift => .shr,
        .dotdot => .concat,
        .lt => .lt,
        .gt => .gt,
        .le => .le,
        .ge => .ge,
        .eq => .eq,
        .ne => .ne,
        .and_kw => .and_op,
        .or_kw => .or_op,
        else => null,
    };
}

fn binopPrecedence(op: BinOp) usize {
    return switch (op) {
        .or_op => 10,
        .and_op => 20,
        .lt, .gt, .le, .ge, .eq, .ne => 30,
        .concat => 40,
        .add, .sub => 50,
        .mul, .div, .idiv, .mod => 60,
        .band => 33,
        .bxor => 32,
        .bor => 31,
        .shl, .shr => 34,
        .pow => 70,
    };
}

fn isStmtEnd(kind: TokenType) bool {
    return switch (kind) {
        .eof, .end_kw, .until_kw, .else_kw, .elseif_kw, .rparen, .rbrac, .semicolon => true,
        else => false,
    };
}

fn isBlockEnd(kind: TokenType) bool {
    return switch (kind) {
        .eof, .end_kw, .until_kw, .else_kw, .elseif_kw => true,
        else => false,
    };
}

// ===========================================================================
// Tests
// ===========================================================================

test "parser: statement targets retain parenthesized lvalue distinctions" {
    for ([_][]const u8{ "(x)=1", "x,(y)=1,2", "(t.x)=1", "(f())", "x" }) |source| {
        var p = Parser.init(source);
        defer p.deinit();
        try testing.expectError(error.ParseError, p.parseCompleteChunk());
    }
    for ([_][]const u8{ "(t).x=1", "(t)[1]=2", "(f)()", "(f())()", "f().x=1" }) |source| {
        var p = Parser.init(source);
        defer p.deinit();
        _ = try p.parseCompleteChunk();
    }
}

test "parser decodes short escapes once and preserves long strings" {
    var p = Parser.init("return '\\u{0}\\u{D800}\\u{7FFFFFFF}\\x41\\065\\z \n Z', [=[\\u{41}]=]");
    defer p.deinit();
    const values = (try p.parseCompleteChunk()).stats[0].ret_stmt.vals;
    try testing.expectEqualStrings("\x00\xed\xa0\x80\xfd\xbf\xbf\xbf\xbf\xbfAAZ", values[0].string_literal);
    try testing.expectEqualStrings("\\u{41}", values[1].string_literal);
    for ([_][]const u8{ "return '\\u{}'", "return '\\u{80000000}'", "return '\\x0g'", "return '\\256'", "return '\\q'", "return 'raw\nnewline'" }) |source| {
        var invalid = Parser.init(source);
        defer invalid.deinit();
        try testing.expectError(error.ParseError, invalid.parseCompleteChunk());
    }
}

test "malformed string diagnostics include the bytes consumed by the escape" {
    const Case = struct { source: []const u8, message: []const u8 };
    for ([_]Case{
        .{ .source = "return '\\x5'", .message = "hexadecimal digit expected near ''\\x5''" },
        .{ .source = "return '\\x5", .message = "hexadecimal digit expected near ''\\x5'" },
        .{ .source = "return '\\256a'", .message = "decimal escape too large near ''\\256a'" },
        .{ .source = "return '\\u{80000000}'", .message = "UTF-8 value too large near ''\\u{80000000'" },
        .{ .source = "return '\\u{20", .message = "missing '}' near ''\\u{20'" },
        .{ .source = "return '\\g'", .message = "invalid escape sequence near ''\\g'" },
    }) |case| {
        var diagnostic: Diagnostic = .{};
        var parser = Parser.initDiagnosed(case.source, &diagnostic);
        defer parser.deinit();
        try testing.expectError(error.ParseError, parser.parseCompleteChunk());
        try testing.expectEqualStrings(case.message, diagnostic.message.?);
    }
}

test "lexer — integer" {
    var l = Lexer.init("42");
    const t = try l.next();
    try testing.expectEqual(t.kind, .integer);
    try testing.expectEqual(t.end - t.start, @as(usize, 2));
    try testing.expectEqualStrings("42", l.slice(t));
}

test "lexer — number" {
    var l = Lexer.init("3.14");
    try testing.expectEqual((try l.next()).kind, .number);
}

test "lexer — operators" {
    var l = Lexer.init("+ - * / // ^ %");
    try testing.expectEqual((try l.next()).kind, .plus);
    try testing.expectEqual((try l.next()).kind, .minus);
    try testing.expectEqual((try l.next()).kind, .star);
    try testing.expectEqual((try l.next()).kind, .slash);
    try testing.expectEqual((try l.next()).kind, .slash_slash);
    try testing.expectEqual((try l.next()).kind, .caret);
    try testing.expectEqual((try l.next()).kind, .percent);
}

test "lexer — comparisons" {
    var l = Lexer.init("< > <= >= == ~=");
    try testing.expectEqual((try l.next()).kind, .lt);
    try testing.expectEqual((try l.next()).kind, .gt);
    try testing.expectEqual((try l.next()).kind, .le);
    try testing.expectEqual((try l.next()).kind, .ge);
    try testing.expectEqual((try l.next()).kind, .eq);
    try testing.expectEqual((try l.next()).kind, .ne);
}

test "lexer — keywords" {
    var l = Lexer.init("if then else end while do function return");
    try testing.expectEqual((try l.next()).kind, .if_kw);
    try testing.expectEqual((try l.next()).kind, .then_kw);
    try testing.expectEqual((try l.next()).kind, .else_kw);
    try testing.expectEqual((try l.next()).kind, .end_kw);
    try testing.expectEqual((try l.next()).kind, .while_kw);
    try testing.expectEqual((try l.next()).kind, .do_kw);
    try testing.expectEqual((try l.next()).kind, .function_kw);
    try testing.expectEqual((try l.next()).kind, .return_kw);
}

test "lexer — string" {
    var l = Lexer.init("\"hello\"");
    try testing.expectEqual((try l.next()).kind, .string);
}

test "lexer — comment" {
    var l = Lexer.init("-- comment\n42");
    try testing.expectEqual((try l.next()).kind, .integer);
}

test "lexer — long comment" {
    var l = Lexer.init("--[[ long\ncomment ]]\n99");
    try testing.expectEqual((try l.next()).kind, .integer);
}

test "lexer — long comments match delimiter depth and reject unterminated input" {
    var l = Lexer.init("--[=[ ignored ]] still comment ]=] 99");
    try testing.expectEqual(.integer, (try l.next()).kind);
    var bad = Lexer.init("--[==[ never closed");
    try testing.expectError(error.UnterminatedString, bad.next());
    var bad_string = Lexer.init("[=[ never closed");
    try testing.expectError(error.UnterminatedString, bad_string.next());
}

test "parser — long strings normalize newlines and share shorthand call decoding" {
    var p = Parser.init("return identity[=[\r\none\r\ntwo]=]");
    defer p.deinit();
    const chunk = try p.parseChunk();
    switch (chunk.stats[0].*.ret_stmt.vals[0].*) {
        .call => |call| switch (call.args[0].*) {
            .string_literal => |value| try testing.expectEqualStrings("one\ntwo", value),
            else => return error.TestFailed,
        },
        else => return error.TestFailed,
    }
    var q = Parser.init("return [==[x ]=] y]==]");
    defer q.deinit();
    const nested = try q.parseChunk();
    switch (nested.stats[0].*.ret_stmt.vals[0].*) {
        .string_literal => |value| try testing.expectEqualStrings("x ]=] y", value),
        else => return error.TestFailed,
    }
    var quotes = Parser.init("return [=[\"quoted\"]=]");
    defer quotes.deinit();
    const quoted = try quotes.parseChunk();
    switch (quoted.stats[0].*.ret_stmt.vals[0].*) {
        .string_literal => |value| try testing.expectEqualStrings("\"quoted\"", value),
        else => return error.TestFailed,
    }
    var lfcr = Parser.init("return [=[\n\rbody\n\rnext]=]");
    defer lfcr.deinit();
    const paired = try lfcr.parseChunk();
    switch (paired.stats[0].*.ret_stmt.vals[0].*) {
        .string_literal => |value| try testing.expectEqualStrings("body\nnext", value),
        else => return error.TestFailed,
    }
}

test "parser — table fields continue expressions and reject missing separators" {
    var p = Parser.init("return {a[1] + b[1], f = function() return 1 end, g()}");
    defer p.deinit();
    const chunk = try p.parseChunk();
    const fields = chunk.stats[0].*.ret_stmt.vals[0].*.table.fields;
    try testing.expectEqual(@as(usize, 3), fields.len);
    try testing.expect(fields[0].* == .binop);
    try testing.expect(fields[1].* == .field);
    try testing.expect(fields[2].* == .call);

    var malformed = Parser.init("return {a b}");
    defer malformed.deinit();
    try testing.expectError(error.ParseError, malformed.parseChunk());
}

test "parser — string suffixes require a parenthesized prefix expression" {
    var indexed = Parser.init("local value = \"x\"[1]");
    defer indexed.deinit();
    try testing.expectError(error.ParseError, indexed.parseChunk());

    var method = Parser.init("local value = \"x\":sub(1)");
    defer method.deinit();
    try testing.expectError(error.ParseError, method.parseChunk());

    var parenthesized = Parser.init("local value = (\"x\"):sub(1)");
    defer parenthesized.deinit();
    _ = try parenthesized.parseChunk();
}

test "parser — trailing block semicolons are empty statements" {
    var p = Parser.init("for i = 1, 2 do local x = i; end;;");
    defer p.deinit();
    _ = try p.parseChunk();
}

test "parser — elseif chains consume one outer end" {
    var p = Parser.init("if false then return 1 elseif false then return 2 elseif true then return 3 else return 4 end; return 5");
    defer p.deinit();
    const chunk = try p.parseChunk();
    try testing.expectEqual(@as(usize, 2), chunk.stats.len);
    const first = chunk.stats[0].*.if_stmt;
    const second = first.else_block.?[0].*.if_stmt;
    const third = second.else_block.?[0].*.if_stmt;
    try testing.expect(third.cond.*.bool_literal);
    try testing.expectEqual(@as(i64, 4), third.else_block.?[0].*.ret_stmt.vals[0].*.integer_literal);

    var no_else = Parser.init("if a then elseif b then elseif c then end");
    defer no_else.deinit();
    _ = try no_else.parseChunk();
}

test "parser — function literals share the expression path" {
    var p = Parser.init("local a = function(x) return x end; local b = a or function(x,y) return x < y end; return consume(function() return 2 end)");
    defer p.deinit();
    const chunk = try p.parseChunk();
    try testing.expect(chunk.stats[0].*.local_assign.vals[0].* == .function);
    const fallback = chunk.stats[1].*.local_assign.vals[0].*.binop;
    try testing.expectEqual(BinOp.or_op, fallback.op);
    try testing.expectEqual(@as(usize, 2), fallback.rhs.*.function.params.len);
    try testing.expect(chunk.stats[2].*.ret_stmt.vals[0].*.call.args[0].* == .function);
}

test "parser — global declarations preserve policy and binding metadata" {
    var p = Parser.init("global<const> *; global none; global x, y<const> = 1, 2; global function f(a) return a end");
    defer p.deinit();
    const chunk = try p.parseChunk();
    try testing.expectEqual(@as(usize, 4), chunk.stats.len);
    const wildcard = chunk.stats[0].*.global_decl;
    try testing.expect(wildcard.is_wildcard);
    try testing.expectEqual(Attribute.constant, wildcard.default_attribute);
    try testing.expectEqualStrings("none", chunk.stats[1].*.global_decl.names[0]);
    const bindings = chunk.stats[2].*.global_decl;
    try testing.expectEqual(@as(usize, 2), bindings.names.len);
    try testing.expectEqual(Attribute.none, bindings.attributes[0]);
    try testing.expectEqual(Attribute.constant, bindings.attributes[1]);
    try testing.expectEqual(@as(usize, 2), bindings.vals.len);
    try testing.expect(chunk.stats[3].*.func_def.explicit_global);
    try testing.expectEqualStrings("f", chunk.stats[3].*.func_def.name);
}

test "parser — local default attributes and per-name overrides are retained" {
    var p = Parser.init("local<const> a, b<close> = 1, 2; local plain, closed<close>");
    defer p.deinit();
    const chunk = try p.parseChunk();
    try testing.expectEqualSlices(Attribute, &.{ .constant, .close }, chunk.stats[0].*.local_assign.attributes);
    try testing.expectEqualSlices(Attribute, &.{ .none, .close }, chunk.stats[1].*.local_assign.attributes);
}

test "parser — malformed declarations are rejected" {
    for ([_][]const u8{
        "global <unknown> x",
        "local x <unknown>",
        "global * = 1",
        "global a,",
    }) |source| {
        var p = Parser.init(source);
        defer p.deinit();
        try testing.expectError(error.ParseError, p.parseChunk());
    }
}

test "parser — qualified function names retain fields and method identity" {
    var p = Parser.init("function mt.__gc(o) end; function a.b:test(x) end");
    defer p.deinit();
    const chunk = try p.parseChunk();
    const field = chunk.stats[0].*.func_def;
    try testing.expectEqualStrings("mt", field.name);
    try testing.expectEqualStrings("__gc", field.name_fields[0]);
    try testing.expect(field.method_name == null);
    const method = chunk.stats[1].*.func_def;
    try testing.expectEqualStrings("a", method.name);
    try testing.expectEqualStrings("b", method.name_fields[0]);
    try testing.expectEqualStrings("test", method.method_name.?);
    try testing.expectEqualStrings("x", method.params[0]);

    for ([_][]const u8{ "function a.() end", "function a:b.c() end", "global function a.b() end" }) |source| {
        var invalid = Parser.init(source);
        defer invalid.deinit();
        try testing.expectError(error.ParseError, invalid.parseChunk());
    }
}

test "parser — named varargs are retained in every function form" {
    var p = Parser.init("function f(a, ...t) return ... end; local function g(... values) return values end; local h = function(...args) return args end");
    defer p.deinit();
    const chunk = try p.parseChunk();
    try testing.expectEqualStrings("t", chunk.stats[0].*.func_def.vararg_name.?);
    try testing.expectEqual(@as(usize, 1), chunk.stats[0].*.func_def.params.len);
    try testing.expectEqualStrings("values", chunk.stats[1].*.local_func_def.vararg_name.?);
    try testing.expectEqualStrings("args", chunk.stats[2].*.local_assign.vals[0].*.function.vararg_name.?);
    var invalid = Parser.init("function f(...t, x) end");
    defer invalid.deinit();
    try testing.expectError(error.ParseError, invalid.parseChunk());
}

test "parser — goto and labels preserve target names" {
    var p = Parser.init("goto finish; ::finish::; object:method()");
    defer p.deinit();
    const chunk = try p.parseChunk();
    try testing.expectEqualStrings("finish", chunk.stats[0].*.goto_stmt);
    try testing.expectEqualStrings("finish", chunk.stats[1].*.label_stmt);
    try testing.expect(chunk.stats[2].*.expr_call.* == .method_call);
    for ([_][]const u8{ "goto 1", "::finish", "::::", ": : name : :" }) |source| {
        var invalid = Parser.init(source);
        defer invalid.deinit();
        try testing.expectError(error.ParseError, invalid.parseChunk());
    }
}

test "parser — empty returns accept a trailing semicolon" {
    var p = Parser.init("local function f() if true then return; else return 1; end; end");
    defer p.deinit();
    const branch = (try p.parseChunk()).stats[0].*.local_func_def.body[0].*.if_stmt;
    try testing.expectEqual(@as(usize, 0), branch.then_block[0].*.ret_stmt.vals.len);
}

test "parser — large decimal integers fall back to floating point" {
    var p = Parser.init("return 10000000000000000000000, 10000000000000000000000.0");
    defer p.deinit();
    const vals = (try p.parseChunk()).stats[0].*.ret_stmt.vals;
    try testing.expectEqual(@as(f64, 1e22), vals[0].*.number_literal);
    try testing.expectEqual(vals[1].*.number_literal, vals[0].*.number_literal);
}

test "parser — generic for retains all iterator expressions" {
    var p = Parser.init("for k, v in next, {}, nil, closer do break end; for i in f, nil, 1 do end");
    defer p.deinit();
    const chunk = try p.parseChunk();
    const first = chunk.stats[0].*.foreach_stmt;
    try testing.expectEqual(@as(usize, 4), first.iter_exprs.len);
    try testing.expectEqualStrings("next", first.iter_exprs[0].*.var_name);
    try testing.expect(first.iter_exprs[1].* == .table);
    try testing.expect(first.iter_exprs[2].* == .nil_literal);
    try testing.expectEqualStrings("closer", first.iter_exprs[3].*.var_name);
    try testing.expectEqual(@as(usize, 3), chunk.stats[1].*.foreach_stmt.iter_exprs.len);
    var invalid = Parser.init("for k in next, do end");
    defer invalid.deinit();
    try testing.expectError(error.ParseError, invalid.parseChunk());
}

test "parser — checked-in Lua scripts parse individually" {
    const files = [_][]const u8{
        "api.lua",        "attrib.lua",     "goto.lua",    "bitwise.lua",
        "bwcoercion.lua", "big.lua",        "strings.lua", "literals.lua",
        "tpack.lua",      "utf8.lua",       "files.lua",   "vararg.lua",
        "events.lua",     "calls.lua",      "gc.lua",      "gengc.lua",
        "tracegc.lua",    "constructs.lua", "sort.lua",    "verybig.lua",
        "math.lua",       "nextvar.lua",    "code.lua",    "coroutine.lua",
        "pm.lua",         "locals.lua",     "db.lua",      "errors.lua",
        "cstack.lua",     "closure.lua",    "heavy.lua",
    };
    var failures: usize = 0;
    for (files) |file| {
        const path = try std.fmt.allocPrint(testing.allocator, "../lualike/luascripts/test/{s}", .{file});
        defer testing.allocator.free(path);
        const source = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64 * 1024 * 1024));
        defer testing.allocator.free(source);
        var p = Parser.init(source);
        defer p.deinit();
        _ = p.parseChunk() catch |err| {
            failures += 1;
            std.debug.print("FAIL {s}: line {d}, byte {d}: {s}\n", .{ file, p.lexer.line, p.lexer.pos, @errorName(err) });
            continue;
        };
        std.debug.print("PASS {s}\n", .{file});
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "lexer — name" {
    var l = Lexer.init("hello_world");
    try testing.expectEqual((try l.next()).kind, .name);
}

test "lexer — dots" {
    var l = Lexer.init(".. ... .");
    try testing.expectEqual((try l.next()).kind, .dotdot);
    try testing.expectEqual((try l.next()).kind, .dotdotdot);
    try testing.expectEqual((try l.next()).kind, .dot);
}

test "lexer — hex number" {
    var l = Lexer.init("0xFF");
    const t = try l.next();
    try testing.expectEqual(t.kind, .integer);
}

test "Lua power and concatenation associate right and shifts follow arithmetic" {
    var p = Parser.init("return -2^3^2, a..b..c, 1|2~3&4<<5+6");
    defer p.deinit();
    const exprs = (try p.parseCompleteChunk()).stats[0].ret_stmt.vals;
    try testing.expectEqual(BinOp.pow, exprs[0].unop.rhs.binop.op);
    try testing.expectEqual(BinOp.pow, exprs[0].unop.rhs.binop.rhs.binop.op);
    try testing.expectEqual(BinOp.concat, exprs[1].binop.rhs.binop.op);
    var expr = exprs[2];
    for ([_]BinOp{ .bor, .bxor, .band, .shl, .add }) |op| {
        try testing.expectEqual(op, expr.binop.op);
        expr = expr.binop.rhs;
    }
}

test "parser — Lua decimal and hexadecimal numerals" {
    var p = Parser.init("return 0xF0.0, 0x1p4, 0x1.8p1, 0xFF, 0xffffffffffffffff, .5, 1e-2, 1 .. 2");
    defer p.deinit();
    const vals = (try p.parseChunk()).stats[0].*.ret_stmt.vals;
    try testing.expectEqual(@as(f64, 240), vals[0].*.number_literal);
    try testing.expectEqual(@as(f64, 16), vals[1].*.number_literal);
    try testing.expectEqual(@as(f64, 3), vals[2].*.number_literal);
    try testing.expectEqual(@as(i64, 255), vals[3].*.integer_literal);
    try testing.expectEqual(@as(i64, -1), vals[4].*.integer_literal);
    try testing.expectEqual(@as(f64, 0.5), vals[5].*.number_literal);
    try testing.expectEqual(@as(f64, 0.01), vals[6].*.number_literal);
    try testing.expect(vals[7].* == .binop);
    try testing.expectEqual(BinOp.concat, vals[7].*.binop.op);
}

test "numeral errors preserve the Lua scanner prefix and distinguish a missing operand" {
    for ([_][]const u8{ "1print()", "1.2.3", "0xep-p", "123_foo" }, [_][]const u8{ "1p", "1.2.3", "0xep-p", "123_" }) |input, expected| {
        var lexer = Lexer.init(input);
        try testing.expectError(error.UnexpectedChar, lexer.next());
        try testing.expectEqualStrings(expected, lexer.malformed_number.?);
    }
    var diagnostic: Diagnostic = .{};
    var parser = Parser.initDiagnosed("return 0xe-", &diagnostic);
    defer parser.deinit();
    try testing.expectError(error.ParseError, parser.parseCompleteChunk());
    try testing.expectEqualStrings("unexpected symbol near <eof>", diagnostic.message.?);
}

test "lexer — malformed numeric exponents and hex prefixes" {
    for ([_][]const u8{ "1e+", "0x", "0x1p-", "1..2", "0x1..2" }) |source| {
        var lexer = Lexer.init(source);
        try testing.expectError(error.UnexpectedChar, lexer.next());
    }
}

test "lexer — EOF" {
    var l = Lexer.init(" ");
    try testing.expectEqual((try l.next()).kind, .eof);
}

// ===========================================================================
// Parser tests
// ===========================================================================

/// Run a test closure with a parser. The arena stays alive until the closure returns.
fn withParser(source: []const u8, comptime action: fn (*Parser) anyerror!void) !void {
    var p = Parser.init(source);
    defer p.deinit();
    try action(&p);
}

test "parser — return nil" {
    try withParser("return nil", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            try testing.expectEqual(@as(usize, 1), chunk.stats.len);
            switch (chunk.stats[0].*) {
                .ret_stmt => {},
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — return integer" {
    try withParser("return 42", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            try testing.expectEqual(@as(usize, 1), chunk.stats.len);
        }
    }.run);
}

test "parser — return expression" {
    try withParser("return 1 + 2", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            try testing.expectEqual(@as(usize, 1), chunk.stats.len);
            switch (chunk.stats[0].*) {
                .ret_stmt => |ret| {
                    try testing.expectEqual(@as(usize, 1), ret.vals.len);
                    switch (ret.vals[0].*) {
                        .binop => |b| try testing.expectEqual(BinOp.add, b.op),
                        else => return error.TestFailed,
                    }
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — local assignment" {
    try withParser("local x = 42", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .local_assign => |la| {
                    try testing.expectEqual(@as(usize, 1), la.names.len);
                    try testing.expectEqualStrings("x", la.names[0]);
                    try testing.expectEqual(@as(usize, 1), la.vals.len);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — multi local" {
    try withParser("local a, b = 1, 2", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .local_assign => |la| {
                    try testing.expectEqual(@as(usize, 2), la.names.len);
                    try testing.expectEqual(@as(usize, 2), la.vals.len);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — if statement" {
    try withParser("if true then return 1 end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .if_stmt => |ifs| {
                    try testing.expect(ifs.then_block.len > 0);
                    try testing.expect(ifs.else_block == null);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — if-else" {
    try withParser("if true then return 1 else return 2 end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .if_stmt => |ifs| {
                    try testing.expect(ifs.else_block != null);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — while loop" {
    try withParser("while true do break end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .while_stmt => |w| {
                    try testing.expect(w.body.len > 0);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — repeat loop" {
    try withParser("repeat x = 1 until x > 0", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .repeat_stmt => |r| {
                    try testing.expect(r.body.len > 0);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — numeric for" {
    try withParser("for i = 1, 10 do break end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .for_stmt => |fs| {
                    try testing.expectEqualStrings("i", fs.var_name);
                    try testing.expect(fs.step == null);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — function definition" {
    try withParser("function f(x, y) return x + y end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .func_def => |fd| {
                    try testing.expectEqualStrings("f", fd.name);
                    try testing.expectEqual(@as(usize, 2), fd.params.len);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — anonymous function" {
    try withParser("local f = function(x) return x end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .local_assign => |la| {
                    try testing.expectEqual(@as(usize, 1), la.vals.len);
                    switch (la.vals[0].*) {
                        .function => |fn_node| try testing.expectEqual(@as(usize, 1), fn_node.params.len),
                        else => return error.TestFailed,
                    }
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — vararg function parameters" {
    try withParser("function f(a, ...) return ... end; local function g(...) return ... end; local x = function(a, ...) return ... end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            switch (chunk.stats[0].*) {
                .func_def => |f| {
                    try testing.expectEqualStrings("f", f.name);
                    try testing.expectEqual(@as(usize, 1), f.params.len);
                    try testing.expectEqualStrings("a", f.params[0]);
                    try testing.expect(f.is_vararg);
                },
                else => return error.TestFailed,
            }
            switch (chunk.stats[1].*) {
                .local_func_def => |f| {
                    try testing.expect(f.is_vararg);
                    try testing.expectEqual(@as(usize, 0), f.params.len);
                },
                else => return error.TestFailed,
            }
            switch (chunk.stats[2].*) {
                .local_assign => |a| switch (a.vals[0].*) {
                    .function => |f| {
                        try testing.expect(f.is_vararg);
                        try testing.expectEqual(@as(usize, 1), f.params.len);
                    },
                    else => return error.TestFailed,
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — rejects parameters after varargs" {
    var p = Parser.init("function f(..., a) end");
    defer p.deinit();
    try testing.expectError(error.ParseError, p.parseChunk());
}

test "parser — rejects varargs outside declared vararg functions" {
    var p = Parser.init("function f() return ... end");
    defer p.deinit();
    try testing.expectError(error.ParseError, p.parseChunk());
}

test "parser — nested function does not inherit outer varargs" {
    var p = Parser.init("function f(...) return function() return ... end end");
    defer p.deinit();
    try testing.expectError(error.ParseError, p.parseChunk());
}

test "parser — table constructor" {
    try withParser("local t = {1, 2, 3}", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .local_assign => |la| {
                    switch (la.vals[0].*) {
                        .table => |t| try testing.expectEqual(@as(usize, 3), t.fields.len),
                        else => return error.TestFailed,
                    }
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — table with key-value" {
    try withParser("local t = {a = 1, [2] = \"two\"}", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            _ = chunk;
        }
    }.run);
}

test "parser — function call" {
    try withParser("print(\"hello\")", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .expr_call => |call| {
                    switch (call.*) {
                        .call => |c| {
                            switch (c.func.*) {
                                .var_name => |n| try testing.expectEqualStrings("print", n),
                                else => return error.TestFailed,
                            }
                        },
                        else => return error.TestFailed,
                    }
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — multiple statements" {
    try withParser("local a = 1\nlocal b = 2\nreturn a + b", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            try testing.expect(chunk.stats.len >= 3);
        }
    }.run);
}

test "parser — comparison operators" {
    try withParser("return 1 < 2 and 3 >= 4", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            _ = chunk;
        }
    }.run);
}

test "parser — dot access" {
    try withParser("return t.x", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .ret_stmt => |ret| {
                    switch (ret.vals[0].*) {
                        .dot => |d| {
                            try testing.expectEqualStrings("x", d.key);
                        },
                        else => return error.TestFailed,
                    }
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — index access" {
    try withParser("return t[1]", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            _ = chunk;
        }
    }.run);
}

test "parser — local function" {
    try withParser("local function f(x) return x end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .local_func_def => |fd| {
                    try testing.expectEqualStrings("f", fd.name);
                    try testing.expectEqual(@as(usize, 1), fd.params.len);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "parser — generic for" {
    try withParser("for k, v in pairs(t) do break end", struct {
        fn run(p: *Parser) anyerror!void {
            const chunk = try p.parseChunk();
            const stat = chunk.stats[0];
            switch (stat.*) {
                .foreach_stmt => |fe| {
                    try testing.expectEqual(@as(usize, 2), fe.iter_vars.len);
                },
                else => return error.TestFailed,
            }
        }
    }.run);
}

test "syntax errors identify statement tokens and unmatched table delimiters" {
    const Case = struct { source: []const u8, line: u32, message: []const u8 };
    for ([_]Case{
        .{ .source = "syntax error", .line = 1, .message = "syntax error near 'error'" },
        .{ .source = "for >> do end", .line = 1, .message = "<name> expected near '>>'" },
        .{ .source = "while << do end", .line = 1, .message = "unexpected symbol near '<<'" },
        .{ .source = "*a = 1", .line = 1, .message = "unexpected symbol near '*'" },
        .{ .source = "local a = {4\n\n", .line = 3, .message = "'}' expected (to close '{' at line 1) near <eof>" },
    }) |case| {
        var diagnostic: Diagnostic = .{};
        var parser = Parser.initDiagnosed(case.source, &diagnostic);
        defer parser.deinit();
        try testing.expectError(error.ParseError, parser.parseCompleteChunk());
        try testing.expectEqual(case.line, diagnostic.line);
        try testing.expectEqualStrings(case.message, diagnostic.message.?);
    }
}

test "parser diagnostics report unknown attributes and expected syntax" {
    var diagnostic: Diagnostic = .{};
    var p = Parser.initDiagnosed("local x <mystery>", &diagnostic);
    defer p.deinit();
    try testing.expectError(error.ParseError, p.parseCompleteChunk());
    try testing.expectEqualStrings("unknown attribute 'mystery'", diagnostic.message.?);

    const malformed = [_][]const u8{ "for x do end", "x:call" };
    for (malformed) |source| {
        var syntax_diagnostic: Diagnostic = .{};
        var syntax_parser = Parser.initDiagnosed(source, &syntax_diagnostic);
        defer syntax_parser.deinit();
        try testing.expectError(error.ParseError, syntax_parser.parseCompleteChunk());
        try testing.expect(syntax_diagnostic.message != null);
        try testing.expect(std.mem.indexOf(u8, syntax_diagnostic.message.?, "expected") != null);
    }
}

test "parser grows constructor fields beyond the former fixed limit" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.append(testing.allocator, '{');
    for (0..257) |index| {
        if (index != 0) try source.append(testing.allocator, ',');
        try source.appendSlice(testing.allocator, "1");
    }
    try source.append(testing.allocator, '}');
    var p = Parser.init(source.items);
    defer p.deinit();
    const exp = try p.parseExp();
    try testing.expectEqual(@as(usize, 257), exp.table.fields.len);
}

test "parser rejects oversized fixed lists and deeply nested expressions" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "f(");
    for (0..257) |index| {
        if (index != 0) try source.append(testing.allocator, ',');
        try source.append(testing.allocator, '1');
    }
    try source.appendSlice(testing.allocator, ")");
    var args_parser = Parser.init(source.items);
    defer args_parser.deinit();
    try testing.expectError(error.ParseError, args_parser.parseCompleteChunk());

    source.clearRetainingCapacity();
    try source.appendSlice(testing.allocator, "return ");
    for (0..129) |_| try source.appendSlice(testing.allocator, "- ");
    try source.append(testing.allocator, '1');
    var nested_parser = Parser.init(source.items);
    defer nested_parser.deinit();
    try testing.expectError(error.ParseError, nested_parser.parseCompleteChunk());

    source.clearRetainingCapacity();
    for (0..1025) |_| try source.appendSlice(testing.allocator, "break;");
    var statements_parser = Parser.init(source.items);
    defer statements_parser.deinit();
    try testing.expectError(error.ParseError, statements_parser.parseCompleteChunk());
}

test "parser bounds nested shorthand table constructors" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "return ");
    for (0..170) |_| try source.appendSlice(testing.allocator, "{f");
    try source.appendSlice(testing.allocator, "{}");
    for (0..170) |_| try source.append(testing.allocator, '}');
    var p = Parser.init(source.items);
    defer p.deinit();
    try testing.expectError(error.ParseError, p.parseCompleteChunk());
}

test "lexer accepts vertical tab and form feed without advancing the line" {
    var lexer = Lexer.init("\x0b\x0c x\x0c\x0b\r\ny");
    const x = try lexer.next();
    try testing.expectEqualStrings("x", lexer.slice(x));
    try testing.expectEqual(@as(u32, 1), x.line);
    const y = try lexer.next();
    try testing.expectEqualStrings("y", lexer.slice(y));
    try testing.expectEqual(@as(u32, 2), y.line);
}

test "parser diagnostics count mixed newline pairs once" {
    const source = "local x = 1\r\nlocal y = 2\n\rlocal z <bad>";
    var diagnostic: Diagnostic = .{};
    var p = Parser.initDiagnosed(source, &diagnostic);
    defer p.deinit();
    try testing.expectError(error.ParseError, p.parseCompleteChunk());
    try testing.expectEqual(@as(u32, 3), diagnostic.line);
}
