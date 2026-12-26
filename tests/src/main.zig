const std = @import("std");
const zstd = @import("zstd");
const zlib = @import("zlib");

pub fn main() !void {
    const zstd_version = zstd.ZSTD_versionNumber();
    if (zstd_version == 0) return error.ZstdVersionFailed;

    const input = "hello zstd from xmake-tools";
    var compressed: [256]u8 = undefined;
    const compressed_len = zstd.ZSTD_compress(&compressed, compressed.len, input.ptr, input.len, 1);
    if (zstd.ZSTD_isError(compressed_len) != 0) return error.ZstdCompressFailed;

    var decompressed: [256]u8 = undefined;
    const decompressed_len = zstd.ZSTD_decompress(&decompressed, decompressed.len, &compressed, compressed_len);
    if (zstd.ZSTD_isError(decompressed_len) != 0) return error.ZstdDecompressFailed;
    if (decompressed_len != input.len) return error.ZstdRoundtripFailed;
    if (!std.mem.eql(u8, decompressed[0..decompressed_len], input)) return error.ZstdRoundtripMismatch;

    const zlib_version = zlib.zlibVersion();
    if (zlib_version == null or zlib_version[0] == 0) return error.ZlibVersionFailed;
    const zlib_version_str = std.mem.span(zlib_version);

    std.debug.print("zstd version={d}, zlib version={s}\n", .{ zstd_version, zlib_version_str });
}
