//! Gregorian UTC dates and Lua date formatting.
const std = @import("std");

pub const platform = @cImport({
    @cInclude("time.h");
});
const Tm = platform.struct_tm;
extern fn strftime(out: [*]u8, size: usize, spec: [*:0]const u8, tm: *const Tm) usize;

// Gregorian dates repeat every 400 years. Project into a cycle starting at
// 1970 so Zig's unsigned epoch helpers can also decode pre-epoch dates.
pub fn utcFields(stamp: i64) ?Tm {
    const days = @divFloor(stamp, std.time.s_per_day);
    const cycle_days = 146097;
    const day: std.time.epoch.EpochDay = .{ .day = @intCast(@mod(days, cycle_days)) };
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock: std.time.epoch.DaySeconds = .{ .secs = @intCast(@mod(stamp, std.time.s_per_day)) };
    return .{
        .tm_year = std.math.cast(c_int, @divFloor(days, cycle_days) * 400 + year_day.year - 1900) orelse return null,
        .tm_mon = @intFromEnum(month_day.month) - 1,
        .tm_mday = @as(c_int, month_day.day_index) + 1,
        .tm_hour = clock.getHoursIntoDay(),
        .tm_min = clock.getMinutesIntoHour(),
        .tm_sec = clock.getSecondsIntoMinute(),
        .tm_wday = @intCast(@mod(days + 4, 7)),
        .tm_yday = year_day.day,
        .tm_isdst = 0,
    };
}

pub fn localFields(stamp: i64) ?Tm {
    const native_stamp = std.math.cast(platform.time_t, stamp) orelse return null;
    var fields: Tm = undefined;
    if (@import("builtin").os.tag == .windows) {
        const convert = if (@bitSizeOf(platform.time_t) == 32) platform._localtime32_s else platform._localtime64_s;
        if (convert(&fields, &native_stamp) != 0) return null;
    } else if (platform.localtime_r(&native_stamp, &fields) == null) return null;
    return fields;
}

pub fn format(allocator: std.mem.Allocator, format_string: []const u8, tm: *const Tm, utc: bool) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);
    var i: usize = 0;
    while (i < format_string.len) {
        const start = i;
        while (i < format_string.len and format_string[i] != '%') i += 1;
        try buffer.appendSlice(allocator, format_string[start..i]);
        if (i == format_string.len) break;
        const percent = i;
        i += 1;
        const allowed: []const u8 = if (i < format_string.len and format_string[i] == 'E') blk: {
            i += 1;
            break :blk "CXYcxy";
        } else if (i < format_string.len and format_string[i] == 'O') blk: {
            i += 1;
            break :blk "HIMSUVWdemuwy";
        } else "%ABCDFGHIMRSTUVWXYZabcdeghjmnprtuwxyz";
        if (i == format_string.len or std.mem.indexOfScalar(u8, allowed, format_string[i]) == null)
            return error.InvalidDateFormat;
        i += 1;
        if (utc and i - percent == 2 and try appendUtc(&buffer, allocator, format_string[i - 1], tm)) continue;
        var spec: [4]u8 = @splat(0);
        @memcpy(spec[0 .. i - percent], format_string[percent..i]);
        var out: [250]u8 = undefined;
        const len = strftime(&out, out.len, @ptrCast(&spec), tm);
        try buffer.appendSlice(allocator, out[0..len]);
    }
    return buffer.toOwnedSlice(allocator);
}

fn daysInYear(year: i64) i32 {
    return if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 366 else 365;
}

fn appendYear(buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, year: i64) !void {
    if (year < 0) try buffer.append(allocator, '-');
    try buffer.print(allocator, "{d}", .{@abs(year)});
}

fn appendUtc(buffer: *std.ArrayList(u8), allocator: std.mem.Allocator, conversion: u8, tm: *const Tm) !bool {
    const year = @as(i64, tm.tm_year) + 1900;
    const month: u8 = @intCast(tm.tm_mon + 1);
    const day: u8 = @intCast(tm.tm_mday);
    const hour: u8 = @intCast(tm.tm_hour);
    const minute: u8 = @intCast(tm.tm_min);
    const second: u8 = @intCast(tm.tm_sec);
    const weekday: u8 = @intCast(tm.tm_wday);
    const iso_weekday = if (weekday == 0) @as(u8, 7) else weekday;
    const short_year: u8 = @intCast(@mod(year, 100));
    switch (conversion) {
        'm' => try buffer.print(allocator, "{d:0>2}", .{month}),
        'd' => try buffer.print(allocator, "{d:0>2}", .{day}),
        'e' => try buffer.print(allocator, "{d: >2}", .{day}),
        'H' => try buffer.print(allocator, "{d:0>2}", .{hour}),
        'M' => try buffer.print(allocator, "{d:0>2}", .{minute}),
        'S' => try buffer.print(allocator, "{d:0>2}", .{second}),
        'I' => try buffer.print(allocator, "{d:0>2}", .{if (hour % 12 == 0) @as(u8, 12) else hour % 12}),
        'j' => try buffer.print(allocator, "{d:0>3}", .{@as(u16, @intCast(tm.tm_yday + 1))}),
        'u' => try buffer.print(allocator, "{d}", .{iso_weekday}),
        'w' => try buffer.print(allocator, "{d}", .{weekday}),
        'y' => try buffer.print(allocator, "{d:0>2}", .{short_year}),
        'D' => try buffer.print(allocator, "{d:0>2}/{d:0>2}/{d:0>2}", .{ month, day, short_year }),
        'U', 'W' => {
            const start = if (conversion == 'U') weekday else iso_weekday - 1;
            const week: u8 = @intCast(@divTrunc(tm.tm_yday + 7 - start, 7));
            try buffer.print(allocator, "{d:0>2}", .{week});
        },
        'G', 'g', 'V' => {
            // The Thursday of an ISO week determines its week-numbering year.
            var thursday = tm.tm_yday + 4 - iso_weekday;
            var iso_year = year;
            if (thursday < 0) {
                iso_year -= 1;
                thursday += daysInYear(iso_year);
            } else if (thursday >= daysInYear(year)) {
                thursday -= daysInYear(year);
                iso_year += 1;
            }
            switch (conversion) {
                'V' => try buffer.print(allocator, "{d:0>2}", .{@as(u8, @intCast(@divTrunc(thursday, 7) + 1))}),
                'g' => try buffer.print(allocator, "{d:0>2}", .{@as(u8, @intCast(@mod(iso_year, 100)))}),
                else => try appendYear(buffer, allocator, iso_year),
            }
        },
        'Y' => try appendYear(buffer, allocator, year),
        'C' => try appendYear(buffer, allocator, @divFloor(year, 100)),
        'F' => {
            try appendYear(buffer, allocator, year);
            try buffer.print(allocator, "-{d:0>2}-{d:0>2}", .{ month, day });
        },
        'R' => try buffer.print(allocator, "{d:0>2}:{d:0>2}", .{ hour, minute }),
        'T' => try buffer.print(allocator, "{d:0>2}:{d:0>2}:{d:0>2}", .{ hour, minute, second }),
        'z' => try buffer.appendSlice(allocator, "+0000"),
        'Z' => try buffer.appendSlice(allocator, "GMT"),
        '%' => try buffer.append(allocator, '%'),
        'n' => try buffer.append(allocator, '\n'),
        't' => try buffer.append(allocator, '\t'),
        else => return false,
    }
    return true;
}

test "date formatting preserves binary literals and frees partial results on invalid directives" {
    const stamp = utcFields(0).?;
    const allocator = std.testing.allocator;
    const binary = try format(allocator, "%H\x00%M%n%t%%", &stamp, true);
    defer allocator.free(binary);
    try std.testing.expectEqualStrings("00\x0000\n\t%", binary);
    for ([_][]const u8{ "before%", "before%E", "before%O", "before%Q", "before%Oz" }) |invalid| {
        try std.testing.expectError(error.InvalidDateFormat, format(allocator, invalid, &stamp, true));
    }
}

test "UTC year and century formatting use signed Gregorian years" {
    const allocator = std.testing.allocator;
    var tm = utcFields(0).?;
    tm.tm_year = -1901;
    const text = try format(allocator, "%Y %C %y %F", &tm, true);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("-1 -1 99 -1-01-01", text);
}
