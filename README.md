# xmake-tools

在 Zig 0.17.1 构建系统中使用 xmake / xrepo 管理 C/C++ 依赖，并通过 Zig 官方
`translate-c` 外部包把 C 头文件直接翻译为 Zig 模块。

## 使用

```zig
const std = @import("std");
const xmake = @import("xmake_tools").xmake;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    var xm = xmake.Xmake.init(b, &target, &optimize);
    const zstd_mod = try xm.addRequires(.{
        .name = "zstd",
        .headers = &.{ "zstd.h", "zdict.h" },
        .defines = &.{"ZSTD_STATIC_LINKING_ONLY"},
    });
    const zlib_mod = try xm.addRequires(.{ .name = "zlib", .headers = &.{"zlib.h"} });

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

`addRequires` 返回 `*std.Build.Module`，在 Zig 源码中直接使用：

```zig
const std = @import("std");
const zstd = @import("zstd");
const zlib = @import("zlib");

const v = zstd.ZSTD_versionNumber();
const zv = std.mem.span(zlib.zlibVersion());
```

## 工作流程

1. `Xmake.init` 默认使用 xmake 的 `zigcc` 工具链；调用时会生成临时 rc 文件，
   将 `zc` 指向当前 `zig` 可执行文件，并把 `cross` 设为当前 Zig target triple。
2. `addRequires` 根据 Zig target/optimize 推导 `-p/-a/-m/-k` 参数，调用
   `xrepo install -y`（默认仅缺失时安装）和 `xrepo fetch --json`。
3. 使用 `.headers` 中显式列出的头文件（或 glob 匹配结果）生成 wrapper，交给
   `translate-c` 翻译成 Zig 模块；未指定 `.headers` 或 glob 无匹配会直接报错，
   不会自动扫描整个 include 目录。可用 `.exclude_headers`、`.defines`、
   `.translate_args` 进一步控制。
4. 自动为返回的模块配置 include、`linkdirs`、`libfiles`/`links`、`syslinks`、
   rpath 和 `link_libc`。

## RequireOptions

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `name` | `[]const u8` | 必填 | xrepo 包名 |
| `version` | `?[]const u8` | `null` | 版本约束，如 `">=1.3"`、`"1.2.x"` |
| `headers` | `[]const []const u8` | 必填 | 要翻译的 C 头文件；支持 glob：`*.h`、`openssl/*.h`、`**/*.h`，支持多个模式 |
| `exclude_headers` | `[]const []const u8` | `&.{}` | 排除已匹配头文件的 glob 或字面名 |
| `defines` | `[]const []const u8` | `&.{}` | 传给 translate-c 的宏，如 `"ZSTD_STATIC_LINKING_ONLY"`、`"FOO=1"` |
| `translate_args` | `[]const []const u8` | `&.{}` | 追加给 translate-c 的原始参数 |
| `configs` | `[]const []const u8` | `&.{}` | 透传 `-f` 配置 |
| `shared` | `bool` | `false` | `-k shared`，默认静态库 |
| `system` | `bool` | `false` | 使用 `--system` |
| `debug` | `?bool` | 由 optimize 推导 | `.debug` → debug，其余 → release |
| `plat` | `?[]const u8` | 自动推导 | 覆盖 xmake 平台 |
| `arch` | `?[]const u8` | 自动推导 | 覆盖 xmake 架构 |
| `toolchain` | `?[]const u8` | `"zigcc"` | xmake 工具链 |
| `extra_args` | `[]const []const u8` | `&.{}` | 追加 xrepo 参数 |

## 构建选项

- `-Dxmake-install=always|missing|never`：安装策略，默认 `missing`
- `-Dxmake-offline=true`：仅查询已安装包
- `-Dxmake-verbose=true`：打印 xrepo 命令
- `-Dxrepo=<path>`：自定义 xrepo 路径

## 测试

```sh
zig build test
zig build fmt
cd tests && zig build run
```
