# xmake-tools

[中文](README.zh-CN.md) | English

Use [xmake/xrepo](https://xmake.io/) as the C/C++ package manager for a Zig
0.17.1 project. `addRequires` resolves an xmake package, translates its C headers
into a Zig module with the official
[`translate-c`](https://codeberg.org/ziglang/translate-c) package, wires up the
include/link flags, and returns a `*std.Build.Module` that can be imported
directly from Zig.

## Requirements

- Zig 0.17.1 or newer
- xmake / xrepo 3.x available on `PATH` (or pass `-Dxrepo=/path/to/xrepo`)

## Installation

Add the package to `build.zig.zon` (replace `v0.0.1` with any released tag):

```zig
.dependencies = .{
    .xmake_tools = .{
        .url = "https://github.com/WangZhongDian/xmake-tools/archive/refs/tags/v0.0.1.tar.gz",
        .hash = "...", // printed by `zig fetch --save`
    },
},
```

Or with a local path during development:

```zig
.xmake_tools = .{ .path = "../xmake-tools" },
```

Fetch the hash once with:

```sh
zig fetch --save https://github.com/WangZhongDian/xmake-tools/archive/refs/tags/v0.0.1.tar.gz
```

To use the latest development version from `main` instead:

```sh
zig fetch --save https://github.com/WangZhongDian/xmake-tools/archive/refs/heads/main.tar.gz
```

## Quick start

```zig
const std = @import("std");
const xmake = @import("xmake_tools").xmake;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Pass target/optimize to the dependency so its exported module matches.
    const xmake_tools = b.dependency("xmake_tools", .{
        .target = target,
        .optimize = optimize,
    });
    _ = xmake_tools;

    var xm = xmake.Xmake.init(b, &target, &optimize);

    const zstd_mod = try xm.addRequires(.{
        .name = "zstd",
        .headers = &.{"zstd.h"},
    });
    const zlib_mod = try xm.addRequires(.{
        .name = "zlib",
        .headers = &.{"zlib.h"},
    });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("zstd", zstd_mod);
    mod.addImport("zlib", zlib_mod);

    const exe = b.addExecutable(.{ .name = "app", .root_module = mod });
    b.installArtifact(exe);
}
```

Then use the translated C API from Zig:

```zig
const std = @import("std");
const zstd = @import("zstd");
const zlib = @import("zlib");

pub fn main() !void {
    const version = zstd.ZSTD_versionNumber();
    const zlib_version = std.mem.span(zlib.zlibVersion());
    std.debug.print("zstd={d} zlib={s}\n", .{ version, zlib_version });
}
```

## How it works

1. `Xmake.init` defaults to xmake's `zigcc` toolchain. When `zigcc` is used, a
   temporary rc file is written to `.zig-cache/xmake-tools/` that sets:
   - `zc` to the current `zig` executable (`b.graph.zig_exe`)
   - `cross` to the Zig target triple derived from the build target
2. `addRequires` derives `-p`, `-a`, `-m`, `-k` from the Zig target/optimize,
   runs `xrepo install -y` when needed (default: only if missing), then queries
   `xrepo fetch --json`.
3. Headers listed in `.headers` are expanded (including globs) relative to the
   package include directories, written into a generated wrapper header, and
   translated with `translate-c`.
4. The returned module is configured with:
   - package include directories as system include paths
   - `linkdirs` as library search paths
   - static `libfiles` as link objects (or `links` as system libraries)
   - `syslinks` as additional system libraries
   - rpaths for shared libraries
   - `link_libc = true` when libraries are needed

No C sources are compiled into the Zig build; only the translated Zig bindings
and the prebuilt xmake libraries are used.

## `RequireOptions`

| Field | Type | Default | Description |
|---|---|---|---|
| `name` | `[]const u8` | required | xrepo package name |
| `version` | `?[]const u8` | `null` | Version constraint, e.g. `">=1.3"`, `"1.2.x"` |
| `headers` | `[]const []const u8` | required | C headers to translate; supports glob patterns such as `"*.h"`, `"openssl/*.h"`, `"**/*.h"`. Must resolve to at least one header. |
| `exclude_headers` | `[]const []const u8` | `&.{}` | Glob patterns or literal header names to skip after expansion |
| `defines` | `[]const []const u8` | `&.{}` | Macros passed to translate-c, e.g. `"ZSTD_STATIC_LINKING_ONLY"` or `"FOO=1"` |
| `translate_args` | `[]const []const u8` | `&.{}` | Extra raw arguments appended to the translate-c invocation |
| `configs` | `[]const []const u8` | `&.{}` | Extra xrepo `-f` configs, e.g. `&.{ "shared=true" }` |
| `shared` | `bool` | `false` | Use `-k shared` instead of static |
| `system` | `bool` | `false` | Pass `--system` to use system packages |
| `debug` | `?bool` | from optimize | `true` → `-m debug`, `false` → `-m release`; defaults to `.debug` only when Zig optimize is `.debug` |
| `plat` | `?[]const u8` | derived | Override xmake platform |
| `arch` | `?[]const u8` | derived | Override xmake architecture |
| `toolchain` | `?[]const u8` | `"zigcc"` | xmake toolchain; `zigcc` also configures `zc`/`cross` |
| `extra_args` | `[]const []const u8` | `&.{}` | Extra arguments appended to xrepo commands |

### Header globs

Patterns are matched relative to each package include directory:

- `*` and `?` match within one path component
- `**` matches across directories
- Literal names are used as-is
- Patterns that match nothing are an error
- Use `exclude_headers` to filter expanded results

```zig
const mod = try xm.addRequires(.{
    .name = "zstd",
    .headers = &.{ "**/*.h" },
    .exclude_headers = &.{"**/zstd_errors.h"},
    .defines = &.{"ZSTD_STATIC_LINKING_ONLY"},
});
```

## Build options

| Option | Description |
|---|---|
| `-Dxmake-install=always\|missing\|never` | Install policy, default `missing` |
| `-Dxmake-offline=true` | Do not run `xrepo install`; only query installed packages |
| `-Dxmake-verbose=true` | Print xrepo commands |
| `-Dxrepo=<path>` | Path to the `xrepo` executable |

## Testing

Unit tests do not require xmake:

```sh
zig build test
zig build fmt
```

Integration tests (need xmake/xrepo and network access if packages are missing):

```sh
cd tests
zig build run
```

## Known limitations

- `addPackages` runs `xrepo` during the Zig configure phase, which can poison the
  Zig configure cache; pass `-Dxmake-offline=true` in CI after pre-installing
  packages if needed.
- Cross-compilation relies on xmake's platform/arch mapping and `zigcc`; targets
  outside the mapping need explicit `.plat`/`.arch`.
- `translate-c` only translates header declarations; complex macros and
  preprocessor behavior depend on its capabilities.
- The xmake package must provide C headers; C++-only libraries are not supported
  by this workflow.
