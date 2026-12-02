//! Lazer gateway ABI v1. Target: wasm32-freestanding (MVP), Zig 0.13.0.
const std = @import("std");
const audio = @import("preview.zig");

const Artist = struct { id: []const u8, name: []const u8 };
const Song = struct {
    id: []const u8,
    title: []const u8,
    translatedTitle: []const u8,
    artists: []const Artist = &.{.{ .id = "pocket", .name = "Pocket Catalog" }},
    durationMs: u32 = audio.duration_ms,
    contentType: []const u8 = "audio/wav",
    suffix: []const u8 = "wav",
    bitRate: u32 = audio.bit_rate,
};
const tracks = [_]Song{
    .{ .id = "harbor", .title = "Harbor Lights", .translatedTitle = "港湾灯火" },
    .{ .id = "orbit", .title = "Quiet Orbit", .translatedTitle = "静默轨道" },
};
// Use the JSON scanner directly for these two wire types. Avoid coercing byte
// arrays to strings or linking a floating-point parser for integer pagination.
fn Field(comptime T: type) type {
    return struct {
        value: T,
        pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !@This() {
            const token = try source.nextAllocMax(allocator, .alloc_if_needed, options.max_value_len.?);
            if (T == u32) return switch (token) {
                inline .number, .allocated_number => |n| .{ .value = try std.fmt.parseUnsigned(u32, n, 10) },
                else => error.UnexpectedToken,
            };
            return switch (token) {
                inline .string, .allocated_string => |s| .{ .value = s },
                else => error.UnexpectedToken,
            };
        }
    };
}
const Text = Field([]const u8);
const Count = Field(u32);
const Request = struct {
    operation: Text,
    args: struct {
        query: Text = .{ .value = "" },
        id: Text = .{ .value = "" },
        offset: Count = .{ .value = 0 },
        limit: Count = .{ .value = 30 },
    },
};

// One synchronous call at a time. Only the alloc/call/result_len exports expose
// these buffers; scratch and the result are reused, not leaked between calls.
var input: [256 * 1024]u8 = undefined;
var scratch: [384 * 1024]u8 = undefined;
var output: [16 * 1024]u8 = undefined;
var reserved: i32 = -1;
var result_len: i32 = 0;

export fn lazer_alloc(size: i32) i32 {
    reserved = -1;
    if (size < 0 or size > input.len) return -1;
    reserved = size;
    return @intCast(@intFromPtr(&input));
}

export fn lazer_result_len() i32 {
    return result_len;
}

fn emit(value: anytype) i32 {
    var stream = std.io.fixedBufferStream(&output);
    std.json.stringify(value, .{}, stream.writer()) catch return -1;
    result_len = @intCast(stream.pos);
    return @intCast(@intFromPtr(&output));
}

fn fail(code: u16, message: []const u8) i32 {
    return emit(.{ .@"error" = .{ .code = code, .message = message } });
}

fn matches(song: Song, query: []const u8) bool {
    const fields = [_][]const u8{ song.title, song.translatedTitle, song.id, song.artists[0].name };
    for (fields) |field| {
        if (std.ascii.indexOfIgnoreCase(field, query) != null) return true;
    }
    return false;
}

export fn lazer_call(ptr: i32, len: i32) i32 {
    result_len = 0;
    if (ptr != @as(i32, @intCast(@intFromPtr(&input))) or len < 0 or len > reserved) return -1;
    reserved = -1;
    const bytes = input[0..@intCast(len)];
    if (!std.unicode.utf8ValidateSlice(bytes)) return fail(400, "Invalid UTF-8");
    var arena = std.heap.FixedBufferAllocator.init(&scratch);
    const req = std.json.parseFromSliceLeaky(Request, arena.allocator(), bytes, .{
        .ignore_unknown_fields = true, // Includes the host-supplied args.platform.
    }) catch return fail(400, "Expected a JSON request with operation and args");
    const op = req.operation.value;
    const is = std.mem.eql;
    if (is(u8, op, "describe")) {
        return emit(.{ .providers = .{.{
            .id = "wasmdemo",
            .name = "Wasm Pocket Catalog",
            .auth = [_][]const u8{},
            .capabilities = [_][]const u8{"search"},
        }} });
    }
    if (is(u8, op, "session")) return emit(null);
    if (is(u8, op, "logout")) return emit(true);
    if (is(u8, op, "search")) {
        const query = std.mem.trim(u8, req.args.query.value, " \t\r\n");
        var page: [tracks.len]Song = undefined;
        var n: usize = 0;
        var skip = req.args.offset.value;
        for (tracks) |song| {
            if (!matches(song, query)) continue;
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (n >= req.args.limit.value) break;
            page[n] = song;
            n += 1;
        }
        const empty = [_]Song{};
        return emit(.{ .songs = page[0..n], .albums = empty, .artists = empty, .playlists = empty });
    }
    if (is(u8, op, "song") or is(u8, op, "stream")) {
        for (tracks, 0..) |song, index| {
            if (!is(u8, req.args.id.value, song.id)) continue;
            if (is(u8, op, "song")) return emit(song);
            return emit(.{
                .url = audio.urls[index],
                .contentType = song.contentType,
                .suffix = song.suffix,
                .bitRate = song.bitRate,
                .size = @as(u32, audio.wav_bytes),
            });
        }
        return fail(404, "Unknown track id");
    }
    return fail(400, "Unsupported operation");
}
