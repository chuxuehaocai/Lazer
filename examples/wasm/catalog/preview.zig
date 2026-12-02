//! Build two original one-second PCM previews at compile time. No host calls,
//! sockets, lazy audio synthesis, or audio assets outside the module.
const std = @import("std");
const rate = 8000;
pub const duration_ms = 1000;
pub const bit_rate = rate * 8; // Mono unsigned 8-bit PCM.
pub const wav_bytes = 44 + rate * duration_ms / 1000;
const prefix = "data:audio/wav;base64,";
const Encoder = std.base64.standard.Encoder;

fn preview(comptime period: usize) [prefix.len + Encoder.calcSize(wav_bytes)]u8 {
    @setEvalBranchQuota(2_000_000);
    var wav = [_]u8{0} ** wav_bytes;
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], wav_bytes - 8, .little);
    @memcpy(wav[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, wav[22..24], 1, .little); // Channels
    std.mem.writeInt(u32, wav[24..28], rate, .little);
    std.mem.writeInt(u32, wav[28..32], rate, .little);
    std.mem.writeInt(u16, wav[32..34], 1, .little); // Frame size
    std.mem.writeInt(u16, wav[34..36], 8, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], wav_bytes - 44, .little);
    for (wav[44..], 0..) |*sample, i| {
        const phase = i % period;
        const ramp: i32 = @intCast(@min(phase, period - phase));
        const triangle = 4 * ramp - @as(i32, period);
        const fade: i32 = @intCast(@min(i, wav_bytes - 45 - i, 128));
        sample.* = @intCast(128 + @divTrunc(triangle * fade, 128));
    }
    var url: [prefix.len + Encoder.calcSize(wav_bytes)]u8 = undefined;
    @memcpy(url[0..prefix.len], prefix);
    _ = Encoder.encode(url[prefix.len..], &wav);
    return url;
}

const harbor = preview(32);
const orbit = preview(24);
pub const urls = [_][]const u8{ &harbor, &orbit };
