//! Lua 5.2 pattern matching — ported from lstrlib.c
//!
//! This module implements Lua's lightweight pattern matching (not regex).
//! Supports character classes (%a/%d/etc.), anchors (^/$), captures (%1-%9),
//! repetition (*/+/ -/?), balanced pairs (%bxy), and frontier patterns (%f).
//!
//! Callers should use the high-level API:
//!   pattern.strFind(haystack, needle, init_pos)  → MatchResult or null
//!   pattern.strMatch(haystack, pattern, init_pos) → MatchResult or null
//!   pattern.gmatchNext(&state)                    → MatchResult or null
//!
//! Test:
//!   zig test src/shared/pattern.zig

const std = @import("std");
const mem = std.mem;
const ascii = std.ascii;

pub const LUA_MAXCAPTURES = 32;
pub const CAP_UNFINISHED: i32 = -1;
pub const CAP_POSITION: i32 = -2;
pub const MAXCCALLS = 200;
pub const L_ESC: u8 = '%';
pub const SPECIALS = "^$*+?.([%-";

pub const Capture = struct {
    init: ?[*]const u8 = null,
    len: i32 = CAP_UNFINISHED,
};

pub const Diagnostic = struct {
    failure: ?enum { malformed, unfinished, invalid_close, invalid_capture, captures, frontier, complex } = null,
    capture: u8 = '0',

    pub fn message(self: Diagnostic, buffer: []u8) []const u8 {
        return switch (self.failure orelse .malformed) {
            .malformed => "malformed pattern",
            .unfinished => "unfinished capture",
            .invalid_close => "invalid pattern capture",
            .invalid_capture => std.fmt.bufPrint(buffer, "invalid capture index %{c}", .{self.capture}) catch "invalid capture index",
            .captures => "too many captures",
            .frontier => "missing '[' after '%f' in pattern",
            .complex => "pattern too complex",
        };
    }
};

pub const MatchState = struct {
    matchdepth_: i32 = MAXCCALLS,
    src: []const u8,
    pat: []const u8,
    level: usize = 0,
    capture: [LUA_MAXCAPTURES]Capture = @splat(Capture{}),
    diagnostic: Diagnostic = .{},

    pub fn captureCount(self: *const MatchState) usize {
        return if (self.level == 0 and self.matchdepth_ >= 0) 0 else self.level;
    }
};

pub const MatchResult = struct {
    start: usize,
    end: usize,
    captures: [LUA_MAXCAPTURES]?[]const u8 = @splat(null),
    positions: [LUA_MAXCAPTURES]?usize = @splat(null),
    capture_count: usize = 0,
};

// -- Helpers ----------------------------------------------------------------

fn checkCapture(ms: *MatchState, l: usize) !usize {
    if (l >= ms.level or ms.capture[l].len < 0)
        return error.InvalidCapture;
    return l;
}

fn captureToClose(ms: *MatchState) !usize {
    var i = ms.level;
    while (i > 0) {
        i -= 1;
        if (ms.capture[i].len == CAP_UNFINISHED) return i;
    }
    return error.InvalidCapture;
}

fn classend(p: []const u8) !usize {
    if (p.len == 0) return error.MalformedPattern;
    var i: usize = 1;
    switch (p[0]) {
        L_ESC => {
            if (i >= p.len) return error.MalformedPattern;
            return i + 1;
        },
        '[' => {
            if (i < p.len and p[i] == '^') i += 1;
            while (i < p.len) {
                if (p[i] == L_ESC and i + 1 < p.len) i += 1;
                i += 1;
                // The first ']' in a class is a literal, not its terminator.
                if (i < p.len and p[i] == ']') return i + 1;
            }
            return error.MalformedPattern;
        },
        else => return i,
    }
}

fn matchClass(c: u8, cl: u8) bool {
    const res = switch (ascii.toLower(cl)) {
        'a' => ascii.isAlphabetic(c),
        'c' => ascii.isControl(c),
        'd' => ascii.isDigit(c),
        'g' => ascii.isGraphical(c),
        'l' => ascii.isLower(c),
        'p' => ascii.isPunctuation(c),
        's' => ascii.isWhitespace(c),
        'u' => ascii.isUpper(c),
        'w' => ascii.isAlphanumeric(c),
        'x' => ascii.isHex(c),
        'z' => c == 0,
        else => return cl == c,
    };
    return if (ascii.isLower(cl)) res else !res;
}

fn matchbracketclass(c: u8, p: []const u8, ec: usize) bool {
    var sig = true;
    var i: usize = 1; // skip '['
    if (i < ec and p[i] == '^') {
        sig = false;
        i += 1;
    }
    while (i < ec) {
        if (p[i] == L_ESC) {
            i += 1;
            if (i < ec and matchClass(c, p[i])) return sig;
            i += 1;
        } else if (i + 2 < ec and p[i + 1] == '-') {
            if (p[i] <= c and c <= p[i + 2]) return sig;
            i += 3;
        } else {
            if (p[i] == c) return sig;
            i += 1;
        }
    }
    return !sig;
}

fn singlematch(ms: *MatchState, s: usize, p: []const u8, ep: usize) bool {
    if (s >= ms.src.len) return false;
    const c = ms.src[s];
    switch (p[0]) {
        '.' => return true,
        L_ESC => return matchClass(c, p[1]),
        '[' => return matchbracketclass(c, p, ep - 1),
        else => return p[0] == c,
    }
}

// -- Core matching engine (recursive, with matchdepth guard) ----------------

fn matchbalance(ms: *MatchState, s: usize, p: []const u8) ?usize {
    if (p.len < 2) {
        ms.diagnostic.failure = .malformed;
        return null;
    }
    if (s >= ms.src.len or ms.src[s] != p[0]) return null;
    const e = p[1];
    var cont: i32 = 1;
    var pos = s + 1;
    while (pos < ms.src.len) {
        if (ms.src[pos] == e) {
            cont -= 1;
            if (cont == 0) return pos + 1;
        } else if (ms.src[pos] == p[0]) cont += 1;
        pos += 1;
    }
    return null;
}

fn maxExpand(ms: *MatchState, s: usize, p: []const u8, ep: usize) ?usize {
    var i: usize = 0;
    while (singlematch(ms, s + i, p, ep)) i += 1;
    while (true) {
        if (match_impl(ms, s + i, p[ep + 1 ..])) |res| return res;
        if (ms.diagnostic.failure != null) return null;
        if (i == 0) return null;
        i -= 1;
    }
}

fn minExpand(ms: *MatchState, s: usize, p: []const u8, ep: usize) ?usize {
    var pos = s;
    while (true) {
        if (match_impl(ms, pos, p[ep + 1 ..])) |res| return res;
        if (ms.diagnostic.failure != null) return null;
        if (!singlematch(ms, pos, p, ep)) return null;
        pos += 1;
    }
}

fn startCapture(ms: *MatchState, s: usize, p: []const u8, what: i32) ?usize {
    if (ms.level >= LUA_MAXCAPTURES) {
        ms.diagnostic.failure = .captures;
        return null;
    }
    const level = ms.level;
    ms.capture[level] = .{ .init = ms.src.ptr + s, .len = what };
    ms.level = level + 1;
    const res = match_impl(ms, s, p);
    if (res == null) {
        ms.capture[level].len = CAP_UNFINISHED;
        ms.level = level;
    }
    return res;
}

fn endCapture(ms: *MatchState, s: usize, p: []const u8) ?usize {
    const l = captureToClose(ms) catch {
        ms.diagnostic.failure = .invalid_close;
        return null;
    };
    const capture_init_offset = @intFromPtr(ms.capture[l].init) - @intFromPtr(ms.src.ptr);
    ms.capture[l].len = @as(i32, @intCast(s - capture_init_offset));
    const res = match_impl(ms, s, p);
    if (res == null) ms.capture[l].len = CAP_UNFINISHED;
    return res;
}

fn matchCapture(ms: *MatchState, s: usize, l: usize) ?usize {
    const ci = checkCapture(ms, l) catch {
        ms.diagnostic.failure = .invalid_capture;
        ms.diagnostic.capture = @intCast(l + '1');
        return null;
    };
    const len = @as(usize, @intCast(ms.capture[ci].len));
    if (s + len > ms.src.len) return null;
    const cap_init_offset = @intFromPtr(ms.capture[ci].init) - @intFromPtr(ms.src.ptr);
    if (mem.eql(u8, ms.src[cap_init_offset .. cap_init_offset + len], ms.src[s .. s + len]))
        return s + len;
    return null;
}

/// The main matching loop. Uses while(true) with continue for tail-recursion,
/// which mirrors the C code's `goto init` pattern.
fn match_impl(ms: *MatchState, start_s: usize, pat: []const u8) ?usize {
    if (ms.diagnostic.failure != null) return null;
    if (ms.matchdepth_ <= 0) {
        ms.diagnostic.failure = .complex;
        return null;
    }
    ms.matchdepth_ -= 1;

    var s = start_s;
    var pi: usize = 0; // position in pattern

    while (pi < pat.len) {
        switch (pat[pi]) {
            '(' => {
                if (pi + 1 < pat.len and pat[pi + 1] == ')') {
                    s = startCapture(ms, s, pat[pi + 2 ..], CAP_POSITION) orelse {
                        ms.matchdepth_ += 1;
                        return null;
                    };
                    pi = pat.len; // consumed
                } else {
                    s = startCapture(ms, s, pat[pi + 1 ..], CAP_UNFINISHED) orelse {
                        ms.matchdepth_ += 1;
                        return null;
                    };
                    pi = pat.len; // consumed
                }
            },
            ')' => {
                s = endCapture(ms, s, pat[pi + 1 ..]) orelse {
                    ms.matchdepth_ += 1;
                    return null;
                };
                pi = pat.len; // consumed
            },
            '$' => {
                if (pi + 1 == pat.len) { // $ at end
                    const result = if (s == ms.src.len) s else null;
                    ms.matchdepth_ += 1;
                    return result;
                }
                // $ not at end — fall through to default (treat as literal)
                s = dflt(ms, s, pat[pi..], &pi) orelse {
                    ms.matchdepth_ += 1;
                    return null;
                };
            },
            L_ESC => {
                if (pi + 1 >= pat.len) {
                    ms.diagnostic.failure = .malformed;
                    ms.matchdepth_ += 1;
                    return null;
                }
                switch (pat[pi + 1]) {
                    'b' => {
                        s = matchbalance(ms, s, pat[pi + 2 ..]) orelse {
                            ms.matchdepth_ += 1;
                            return null;
                        };
                        pi += 4;
                        continue; // skip %bxy
                    },
                    'f' => {
                        pi += 2; // skip %f
                        if (pi >= pat.len or pat[pi] != '[') {
                            ms.diagnostic.failure = .frontier;
                            ms.matchdepth_ += 1;
                            return null;
                        }
                        const ep = classend(pat[pi..]) catch {
                            ms.diagnostic.failure = .malformed;
                            ms.matchdepth_ += 1;
                            return null;
                        };
                        const actual_ep = pi + ep;
                        const previous: u8 = if (s == 0) 0 else ms.src[s - 1];
                        const current: u8 = if (s == ms.src.len) 0 else ms.src[s];
                        if (!matchbracketclass(previous, pat[pi .. pi + ep], ep - 1) and
                            matchbracketclass(current, pat[pi .. pi + ep], ep - 1))
                        {
                            pi = actual_ep;
                            continue;
                        }
                        ms.matchdepth_ += 1;
                        return null;
                    },
                    '0'...'9' => {
                        // %0 is only meaningful in replacement templates.
                        if (pat[pi + 1] == '0') {
                            ms.diagnostic.failure = .invalid_capture;
                            ms.diagnostic.capture = '0';
                            ms.matchdepth_ += 1;
                            return null;
                        }
                        const cap_idx = pat[pi + 1] - '1';
                        s = matchCapture(ms, s, cap_idx) orelse {
                            ms.matchdepth_ += 1;
                            return null;
                        };
                        pi += 2;
                        continue;
                    },
                    else => {
                        s = dflt(ms, s, pat[pi..], &pi) orelse {
                            ms.matchdepth_ += 1;
                            return null;
                        };
                    },
                }
            },
            else => {
                s = dflt(ms, s, pat[pi..], &pi) orelse {
                    ms.matchdepth_ += 1;
                    return null;
                };
            },
        }
    }

    ms.matchdepth_ += 1;
    return s;
}

/// Handle a pattern class with optional suffix ('*', '+', '-', '?').
/// Updates `pi` to point past the consumed pattern. Returns new `s` or null.
fn dflt(ms: *MatchState, s: usize, p: []const u8, pi: *usize) ?usize {
    const ep = classend(p) catch {
        ms.diagnostic.failure = .malformed;
        return null;
    };
    const matched = singlematch(ms, s, p, ep);

    if (!matched) {
        if (ep < p.len and (p[ep] == '*' or p[ep] == '?' or p[ep] == '-')) {
            // Accept empty match
            pi.* += ep + 1;
            return s;
        }
        return null; // '+' or no suffix — fail
    }

    if (ep >= p.len) {
        // No suffix — match one char
        pi.* += ep;
        return s + 1;
    }

    switch (p[ep]) {
        '?' => {
            if (match_impl(ms, s + 1, p[ep + 1 ..])) |res| {
                pi.* = std.math.maxInt(usize);
                return res;
            }
            pi.* += ep + 1;
            return s;
        },
        '+' => {
            // maxExpand recurses into rest of pattern, so tell caller to stop
            pi.* = std.math.maxInt(usize);
            return maxExpand(ms, s + 1, p, ep);
        },
        '*' => {
            pi.* = std.math.maxInt(usize);
            return maxExpand(ms, s, p, ep);
        },
        '-' => {
            pi.* = std.math.maxInt(usize);
            return minExpand(ms, s, p, ep);
        },
        else => {
            pi.* += ep;
            return s + 1;
        },
    }
}

// -- High-level API ---------------------------------------------------------

/// Find the first occurrence of `pattern` in `src`, starting at `init`.
/// Returns null if not found.
pub fn strFind(src: []const u8, pattern: []const u8, init: usize) ?MatchResult {
    var diagnostic: Diagnostic = .{};
    return strFindChecked(src, pattern, init, &diagnostic) catch null;
}

/// Match the pattern against `src`, returning captures.
/// Returns null if no match.
pub fn strMatch(src: []const u8, pattern: []const u8, init: usize) ?MatchResult {
    var diagnostic: Diagnostic = .{};
    return strMatchChecked(src, pattern, init, &diagnostic) catch null;
}

pub fn strFindChecked(src: []const u8, pattern: []const u8, init: usize, diagnostic: *Diagnostic) error{InvalidPattern}!?MatchResult {
    return strFindAux(src, pattern, init, true, diagnostic);
}

pub fn strMatchChecked(src: []const u8, pattern: []const u8, init: usize, diagnostic: *Diagnostic) error{InvalidPattern}!?MatchResult {
    return strFindAux(src, pattern, init, false, diagnostic);
}

fn strFindAux(src: []const u8, pattern: []const u8, init: usize, is_find: bool, diagnostic: *Diagnostic) error{InvalidPattern}!?MatchResult {
    diagnostic.* = .{};
    if (init > src.len) return null;

    // Check for special characters
    var has_specials = false;
    outer: for (pattern) |c| {
        for (SPECIALS) |s| {
            if (c == s) {
                has_specials = true;
                break :outer;
            }
        }
    }

    if (is_find and !has_specials) {
        if (mem.indexOf(u8, src[init..], pattern)) |pos| {
            return .{ .start = init + pos, .end = init + pos + pattern.len };
        }
        return null;
    }

    var ms = MatchState{ .src = src, .pat = pattern };
    defer diagnostic.* = ms.diagnostic;
    const anchor = pattern.len > 0 and pattern[0] == '^';
    const p_adj = if (anchor) pattern[1..] else pattern;
    if (anchor) ms.pat = p_adj;

    var s1 = init;
    while (s1 <= ms.src.len) {
        ms.level = 0;
        ms.matchdepth_ = MAXCCALLS;
        const matched = match_impl(&ms, s1, p_adj);
        if (ms.diagnostic.failure != null) return error.InvalidPattern;
        if (matched) |res| {
            var mr = MatchResult{ .start = s1, .end = res };
            if (!is_find or ms.level > 0) {
                mr.capture_count = if (ms.level > 0) ms.level else 1;
                for (0..mr.capture_count) |i| {
                    if (i < ms.level) {
                        const cap = ms.capture[i];
                        if (cap.len == CAP_UNFINISHED) {
                            ms.diagnostic.failure = .unfinished;
                            return error.InvalidPattern;
                        }
                        if (cap.len == CAP_POSITION) {
                            const offset = @intFromPtr(cap.init) - @intFromPtr(src.ptr);
                            mr.positions[i] = offset + 1;
                            mr.captures[i] = src[offset..offset];
                        } else if (cap.len >= 0) {
                            const offset = @intFromPtr(cap.init) - @intFromPtr(src.ptr);
                            mr.captures[i] = src[offset .. offset + @as(usize, @intCast(cap.len))];
                        }
                    } else {
                        mr.captures[i] = src[s1..res];
                    }
                }
            }
            return mr;
        }
        s1 += 1;
        if (anchor) break;
    }
    return null;
}

/// State for iterating over gmatch results.
pub const GMatchState = struct {
    src: []const u8,
    pattern: []const u8,
    pos: usize = 0,
    last_end: ?usize = null,
};

/// Execute one step of gmatch iteration. Returns the next match or null.
pub fn gmatchNext(gms: *GMatchState) ?MatchResult {
    var diagnostic: Diagnostic = .{};
    return gmatchNextChecked(gms, &diagnostic) catch null;
}

pub fn gmatchNextChecked(gms: *GMatchState, diagnostic: *Diagnostic) error{InvalidPattern}!?MatchResult {
    var ms = MatchState{ .src = gms.src, .pat = gms.pattern };
    defer diagnostic.* = ms.diagnostic;
    while (gms.pos <= ms.src.len) {
        ms.level = 0;
        ms.matchdepth_ = MAXCCALLS;
        const matched = match_impl(&ms, gms.pos, gms.pattern);
        if (ms.diagnostic.failure != null) return error.InvalidPattern;
        if (matched) |e| {
            if (gms.last_end != null and e == gms.last_end.?) {
                gms.pos += 1;
                continue;
            }
            var mr = MatchResult{ .start = gms.pos, .end = e };
            mr.capture_count = if (ms.level > 0) ms.level else 1;
            for (0..mr.capture_count) |i| {
                if (i < ms.level) {
                    const cap = ms.capture[i];
                    if (cap.len == CAP_UNFINISHED) {
                        ms.diagnostic.failure = .unfinished;
                        return error.InvalidPattern;
                    }
                    if (cap.len == CAP_POSITION) {
                        const offset = @intFromPtr(cap.init) - @intFromPtr(gms.src.ptr);
                        mr.positions[i] = offset + 1;
                        mr.captures[i] = gms.src[offset..offset];
                    } else if (cap.len >= 0) {
                        const offset = @intFromPtr(cap.init) - @intFromPtr(gms.src.ptr);
                        mr.captures[i] = gms.src[offset .. offset + @as(usize, @intCast(cap.len))];
                    }
                } else {
                    mr.captures[i] = gms.src[gms.pos..e];
                }
            }
            gms.pos = e;
            gms.last_end = e;
            return mr;
        }
        gms.pos += 1;
    }
    return null;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;



test "terminal classes and zero-width end matches" {
    const digit = strFind("a1b2", "%d", 0).?;
    try std.testing.expectEqual(@as(usize, 1), digit.start);
    try std.testing.expectEqual(@as(usize, 2), digit.end);
    try std.testing.expect(strFind("ab", "[ab]", 0) != null);
    try std.testing.expect(strFind("", "", 0) != null);
    try std.testing.expect(strFind("a", "", 1) != null);
    try std.testing.expect(strFind("a", "", 2) == null);
    const frontier = strFind("a", "%f[%z]", 0).?;
    try std.testing.expectEqual(@as(usize, 1), frontier.start);
    try std.testing.expectEqual(frontier.start, frontier.end);
}

test "gmatch preserves position captures and suppresses repeated empty ends" {
    var iterator: GMatchState = .{ .src = "ab", .pattern = "()(%a)" };
    const first = gmatchNext(&iterator).?;
    try std.testing.expectEqual(@as(?usize, 1), first.positions[0]);
    try std.testing.expectEqualStrings("a", first.captures[1].?);
    const second = gmatchNext(&iterator).?;
    try std.testing.expectEqual(@as(?usize, 2), second.positions[0]);
    try std.testing.expectEqualStrings("b", second.captures[1].?);
    try std.testing.expect(gmatchNext(&iterator) == null);
    iterator = .{ .src = "a", .pattern = "a*" };
    try std.testing.expectEqualStrings("a", gmatchNext(&iterator).?.captures[0].?);
    try std.testing.expect(gmatchNext(&iterator) == null);
    iterator = .{ .src = "", .pattern = "()" };
    try std.testing.expectEqual(@as(?usize, 1), gmatchNext(&iterator).?.positions[0]);
    try std.testing.expect(gmatchNext(&iterator) == null);
}

test "checked patterns distinguish no match from malformed patterns" {
    var diagnostic: Diagnostic = .{};
    for ([_][]const u8{ "[a", "[]", "[^]", "[a%]", "%b", "%ba", "%" }) |pat| {
        try std.testing.expectError(error.InvalidPattern, strFindChecked("a", pat, 0, &diagnostic));
        try std.testing.expectEqualStrings("malformed pattern", diagnostic.message(&.{}));
    }
    try std.testing.expect((try strFindChecked("z", "a[", 0, &diagnostic)) == null);
    try std.testing.expectError(error.InvalidPattern, strMatchChecked("a", "(.", 0, &diagnostic));
    try std.testing.expectEqualStrings("unfinished capture", diagnostic.message(&.{}));
    try std.testing.expectError(error.InvalidPattern, strMatchChecked("a", "()%1", 0, &diagnostic));
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("invalid capture index %1", diagnostic.message(&buffer));
    const plain = (try strMatchChecked("abc", "abc", 0, &diagnostic)).?;
    try std.testing.expectEqual(@as(usize, 1), plain.capture_count);
    try std.testing.expectEqualStrings("abc", plain.captures[0].?);
}

test "checked patterns bound recursive backtracking" {
    var pattern_buffer: [602]u8 = undefined;
    for (0..300) |i| @memcpy(pattern_buffer[i * 2 ..][0..2], "a?");
    pattern_buffer[600] = 'b';
    pattern_buffer[601] = '$';
    const source = [_]u8{'a'} ** 300;
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.InvalidPattern, strMatchChecked(&source, &pattern_buffer, 0, &diagnostic));
    try std.testing.expectEqualStrings("pattern too complex", diagnostic.message(&.{}));
}

test "literal match" {
    const r = strFind("hello world", "world", 0);
    try testing.expect(r != null);
    try testing.expectEqual(@as(usize, 6), r.?.start);
    try testing.expectEqual(@as(usize, 11), r.?.end);
}

test "not found" {
    try testing.expect(strFind("hello", "xyz", 0) == null);
}

test "class %a+" {
    const r = strFind("hello123", "%a+", 0) orelse return error.NoMatch;
    try testing.expectEqual(@as(usize, 0), r.start);
    try testing.expectEqual(@as(usize, 5), r.end);
}

test "class %d+" {
    const r = strFind("abc456def", "%d+", 0) orelse return error.NoMatch;
    try testing.expectEqual(@as(usize, 3), r.start);
    try testing.expectEqual(@as(usize, 6), r.end);
}

test "anchor ^" {
    const r = strFind("hello", "^hell", 0) orelse return error.NoMatch;
    try testing.expectEqual(@as(usize, 0), r.start);
}

test "anchor $" {
    try testing.expect(strFind("hello", "llo$", 0) != null);
}

test "dot ." {
    try testing.expect(strFind("hello", "h.ll.", 0) != null);
}

test "bracket class [aeiou]" {
    const r = strFind("hello", "[aeiou]+", 0) orelse return error.NoMatch;
    try testing.expectEqual(r.start, 1);
}

test "capture ()" {
    const r = strFind("hello123", "(%a+)", 0) orelse return error.NoMatch;
    try testing.expectEqual(r.capture_count, 1);
}

test "capture backref %1" {
    try testing.expect(strFind("abab", "(..)%1", 0) != null);
}

test "gmatch iteration" {
    var gms = GMatchState{ .src = "hello 123 world", .pattern = "%a+" };
    var count: usize = 0;
    while (gmatchNext(&gms) != null) count += 1;
    try testing.expectEqual(@as(usize, 2), count);
}

test "non-greedy -" {
    const r = strFind("aabb", "a.-b", 0) orelse return error.NoMatch;
    try testing.expectEqual(@as(usize, 3), r.end); // "aab" not "aabb"
}

test "class negation %A" {
    const r = strFind("abc123", "%A+", 0) orelse return error.NoMatch;
    // %A (uppercase) means "not alphabetic" — matches "123" starting at 3
    try testing.expectEqual(@as(usize, 3), r.start);
}

test "bracket negation [^a]" {
    const r = strFind("abc", "[^a]+", 0) orelse return error.NoMatch;
    try testing.expectEqual(@as(usize, 1), r.start);
}

test "optional ? — present" {
    try testing.expect(strFind("hello", "he?l", 0) != null);
}

test "optional ? — absent" {
    try testing.expect(strFind("hlo", "he?l", 0) != null);
}

test "star *" {
    try testing.expect(strFind("hello", "he*l+o", 0) != null);
}

test "plus +" {
    try testing.expect(strFind("hello", "h.+o", 0) != null);
}
