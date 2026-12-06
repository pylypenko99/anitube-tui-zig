//! Ширина символів у клітинках термінала (як `unicode-width` у ratatui:
//! сумнівні за Східною Азією символи — `✓`, `▶`, `→` — займають одну клітинку).

const std = @import("std");

/// `0` — керувальний або той, що накладається; `2` — широкий; інакше `1`.
pub fn charWidth(cp: u21) u8 {
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if (isCombining(cp)) return 0;
    if (isWide(cp)) return 2;
    return 1;
}

fn inRanges(cp: u21, ranges: []const [2]u21) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const r = ranges[mid];
        if (cp < r[0]) {
            hi = mid;
        } else if (cp > r[1]) {
            lo = mid + 1;
        } else return true;
    }
    return false;
}

const combining = [_][2]u21{
    .{ 0x0300, 0x036F }, .{ 0x0483, 0x0489 }, .{ 0x0591, 0x05BD }, .{ 0x05BF, 0x05BF },
    .{ 0x05C1, 0x05C2 }, .{ 0x05C4, 0x05C5 }, .{ 0x05C7, 0x05C7 }, .{ 0x0610, 0x061A },
    .{ 0x064B, 0x065F }, .{ 0x0670, 0x0670 }, .{ 0x06D6, 0x06DC }, .{ 0x06DF, 0x06E4 },
    .{ 0x06E7, 0x06E8 }, .{ 0x06EA, 0x06ED }, .{ 0x0711, 0x0711 }, .{ 0x0730, 0x074A },
    .{ 0x07A6, 0x07B0 }, .{ 0x0816, 0x0819 }, .{ 0x081B, 0x0823 }, .{ 0x0825, 0x0827 },
    .{ 0x0829, 0x082D }, .{ 0x0900, 0x0902 }, .{ 0x093A, 0x093A }, .{ 0x093C, 0x093C },
    .{ 0x0941, 0x0948 }, .{ 0x094D, 0x094D }, .{ 0x0951, 0x0957 }, .{ 0x0962, 0x0963 },
    .{ 0x0E31, 0x0E31 }, .{ 0x0E34, 0x0E3A }, .{ 0x0E47, 0x0E4E }, .{ 0x1AB0, 0x1AFF },
    .{ 0x1DC0, 0x1DFF }, .{ 0x200B, 0x200F }, .{ 0x202A, 0x202E }, .{ 0x2060, 0x2064 },
    .{ 0x20D0, 0x20F0 }, .{ 0xFE00, 0xFE0F }, .{ 0xFE20, 0xFE2F }, .{ 0xFEFF, 0xFEFF },
    .{ 0xE0100, 0xE01EF },
};

const wide = [_][2]u21{
    .{ 0x1100, 0x115F }, .{ 0x231A, 0x231B }, .{ 0x2329, 0x232A }, .{ 0x23E9, 0x23EC },
    .{ 0x25FD, 0x25FE }, .{ 0x2648, 0x2653 }, .{ 0x267F, 0x267F }, .{ 0x2693, 0x2693 },
    .{ 0x26A1, 0x26A1 }, .{ 0x26AA, 0x26AB }, .{ 0x26BD, 0x26BE }, .{ 0x26C4, 0x26C5 },
    .{ 0x26CE, 0x26CE }, .{ 0x26D4, 0x26D4 }, .{ 0x26EA, 0x26EA }, .{ 0x26F2, 0x26F3 },
    .{ 0x26F5, 0x26F5 }, .{ 0x26FA, 0x26FA }, .{ 0x26FD, 0x26FD }, .{ 0x2705, 0x2705 },
    .{ 0x270A, 0x270B }, .{ 0x2728, 0x2728 }, .{ 0x274C, 0x274C }, .{ 0x274E, 0x274E },
    .{ 0x2753, 0x2755 }, .{ 0x2757, 0x2757 }, .{ 0x2795, 0x2797 }, .{ 0x27B0, 0x27B0 },
    .{ 0x27BF, 0x27BF }, .{ 0x2B1B, 0x2B1C }, .{ 0x2B50, 0x2B50 }, .{ 0x2B55, 0x2B55 },
    .{ 0x2E80, 0x303E }, .{ 0x3041, 0x33FF }, .{ 0x3400, 0x4DBF }, .{ 0x4E00, 0x9FFF },
    .{ 0xA000, 0xA4CF }, .{ 0xA960, 0xA97F }, .{ 0xAC00, 0xD7A3 }, .{ 0xF900, 0xFAFF },
    .{ 0xFE10, 0xFE19 }, .{ 0xFE30, 0xFE6F }, .{ 0xFF00, 0xFF60 }, .{ 0xFFE0, 0xFFE6 },
    .{ 0x16FE0, 0x16FE4 }, .{ 0x17000, 0x18AFF }, .{ 0x1B000, 0x1B2FF }, .{ 0x1F004, 0x1F004 },
    .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E }, .{ 0x1F191, 0x1F19A }, .{ 0x1F200, 0x1F320 },
    .{ 0x1F32D, 0x1F335 }, .{ 0x1F337, 0x1F37C }, .{ 0x1F37E, 0x1F393 }, .{ 0x1F3A0, 0x1F3CA },
    .{ 0x1F3CF, 0x1F3D3 }, .{ 0x1F3E0, 0x1F3F0 }, .{ 0x1F3F4, 0x1F3F4 }, .{ 0x1F3F8, 0x1F43E },
    .{ 0x1F440, 0x1F440 }, .{ 0x1F442, 0x1F4FC }, .{ 0x1F4FF, 0x1F53D }, .{ 0x1F54B, 0x1F54E },
    .{ 0x1F550, 0x1F567 }, .{ 0x1F57A, 0x1F57A }, .{ 0x1F595, 0x1F596 }, .{ 0x1F5A4, 0x1F5A4 },
    .{ 0x1F5FB, 0x1F64F }, .{ 0x1F680, 0x1F6C5 }, .{ 0x1F6CC, 0x1F6CC }, .{ 0x1F6D0, 0x1F6D2 },
    .{ 0x1F6EB, 0x1F6EC }, .{ 0x1F6F4, 0x1F6FC }, .{ 0x1F7E0, 0x1F7EB }, .{ 0x1F90C, 0x1F9FF },
    .{ 0x1FA70, 0x1FAFF }, .{ 0x20000, 0x2FFFD }, .{ 0x30000, 0x3FFFD },
};

pub fn isCombining(cp: u21) bool {
    return inRanges(cp, &combining);
}

pub fn isWide(cp: u21) bool {
    return inRanges(cp, &wide);
}

/// Ширина рядка в клітинках; кінець у межах `limit` (решта не рахується).
pub fn strWidth(s: []const u8, limit: usize) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        var n: usize = 1;
        var cp: u21 = 0xFFFD;
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (seq != 0 and i + seq <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + seq])) |good| {
                cp = good;
                n = seq;
            } else |_| {
                cp = 0xFFFD;
                n = 1;
            }
        }
        const w = charWidth(cp);
        if (total + w > limit) break;
        total += w;
        i += n;
    }
    return total;
}

test "widths follow the terminal" {
    try std.testing.expectEqual(@as(u8, 1), charWidth('я'));
    try std.testing.expectEqual(@as(u8, 1), charWidth('✓'));
    try std.testing.expectEqual(@as(u8, 1), charWidth('▶'));
    try std.testing.expectEqual(@as(u8, 1), charWidth('→'));
    try std.testing.expectEqual(@as(u8, 1), charWidth('½'));
    try std.testing.expectEqual(@as(u8, 2), charWidth('日'));
    try std.testing.expectEqual(@as(u8, 2), charWidth(0x1F600));
    try std.testing.expectEqual(@as(u8, 0), charWidth(0x0301));
    try std.testing.expectEqual(@as(u8, 0), charWidth(0));
    try std.testing.expectEqual(@as(usize, 9), strWidth("Багряна ✓", 100));
    try std.testing.expectEqual(@as(usize, 5), strWidth("Багряна ✓", 5));
    try std.testing.expectEqual(@as(usize, 4), strWidth("日本語", 4));
    try std.testing.expectEqual(@as(usize, 3), strWidth("\xFFa\x80", 100));
}
