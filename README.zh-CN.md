# xmake-tools

[English](README.md) | 中文

在 Zig 0.17.1 项目中使用 [xmake/xrepo](https://xmake.io/) 管理 C/C++ 依赖。
`addRequires` 会解析 xmake 包、通过官方
[`translate-c`](https://codeberg.org/ziglang/translate-c) 外部包把 C 头文件翻译为
Zig 模块、自动配置 include/链接参数，并直接返回 `*std.Build.Module` 供 Zig 源码导入。

## 环境要求

- Zig 0.17.1 及以上
- xmake / xrepo 3.x 位于 `PATH`（或通过 `-Dxrepo=/path/to/xrepo` 指定）

## 安装

在 `build.zig.zon` 中添加依赖（将 `v0.0.1` 替换为任意已发布版本标签）：

```zig
.dependencies = .{
    .xmake_tools = .{
        .url = "https://github.com/WangZhongDian/xmake-tools/archive/refs/tags/v0.0.1.tar.gz",
        .hash = "...", // 由 `zig fetch --save` 生成
    },
},
```

开发阶段也可以使用本地路径：

```zig
.xmake_tools = .{ .path = "../xmake-tools" },
```

可用以下命令生成 hash 并自动写入：

```sh
zig fetch --save https://github.com/WangZhongDian/xmake-tools/archive/refs/tags/v0.0.1.tar.gz
```

如果希望使用 `main` 分支的最新开发版本：

```sh
zig fetch --save https://github.com/WangZhongDian/xmake-tools/archive/refs/heads/main.tar.gz
```

## 快速开始

```zig
const std = @import("std");
const xmake = @import("xmake_tools").xmake;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 把 target/optimize 传给依赖，确保导出的模块与当前构建配置一致。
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

在 Zig 源码中直接使用翻译后的 C API：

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

## 工作流程

1. `Xmake.init` 默认使用 xmake 的 `zigcc` 工具链。使用 `zigcc` 时会向
   `.zig-cache/xmake-tools/` 写入临时 rc 文件：
   - 将 `zc` 设为当前 `zig` 可执行文件（`b.graph.zig_exe`）
   - 将 `cross` 设为由 Zig 构建目标推导出的 target triple
2. `addRequires` 根据 Zig target/optimize 推导 `-p`、`-a`、`-m`、`-k` 参数，
   在需要时执行 `xrepo install -y`（默认仅在缺失时安装），然后调用
   `xrepo fetch --json` 查询包信息。
3. `.headers` 中列出的头文件会在包 include 目录下展开（支持 glob），写入生成的
   wrapper 头文件，再交给 `translate-c` 翻译成 Zig 模块。
4. 返回的模块会自动配置：
   - 包 include 目录作为 system include 路径
   - `linkdirs` 作为库搜索路径
   - 静态 `libfiles` 作为链接对象（否则使用 `links` 作为系统库）
   - `syslinks` 作为额外系统库
   - 共享库的 rpath
   - 需要链接库时自动开启 `link_libc = true`

整个过程不会把 C 源文件混入 Zig 构建，只使用翻译后的 Zig 绑定和 xmake 预构建库。

## `RequireOptions` 字段

| 字段 | 类型 | 默认值 | 说明 |
|---|---|---|---|
| `name` | `[]const u8` | 必填 | xrepo 包名 |
| `version` | `?[]const u8` | `null` | 版本约束，例如 `">=1.3"`、`"1.2.x"` |
| `headers` | `[]const []const u8` | 必填 | 要翻译的 C 头文件；支持 glob：`*.h`、`openssl/*.h`、`**/*.h`，必须至少解析出一个头文件 |
| `exclude_headers` | `[]const []const u8` | `&.{}` | 展开后需要排除的 glob 或字面头文件名 |
| `defines` | `[]const []const u8` | `&.{}` | 传给 translate-c 的宏，例如 `"ZSTD_STATIC_LINKING_ONLY"`、`"FOO=1"` |
| `translate_args` | `[]const []const u8` | `&.{}` | 追加给 translate-c 的原始参数 |
| `configs` | `[]const []const u8` | `&.{}` | 额外 xrepo `-f` 配置，例如 `&.{ "shared=true" }` |
| `shared` | `bool` | `false` | 使用 `-k shared`，默认静态库 |
| `system` | `bool` | `false` | 传 `--system` 使用系统包 |
| `debug` | `?bool` | 由 optimize 推导 | `true` → `-m debug`，`false` → `-m release`；仅在 Zig optimize 为 `.debug` 时默认 debug |
| `plat` | `?[]const u8` | 自动推导 | 覆盖 xmake 平台 |
| `arch` | `?[]const u8` | 自动推导 | 覆盖 xmake 架构 |
| `toolchain` | `?[]const u8` | `"zigcc"` | xmake 工具链；`zigcc` 会自动配置 `zc`/`cross` |
| `extra_args` | `[]const []const u8` | `&.{}` | 追加给 xrepo 命令的参数 |

### 头文件通配

通配模式相对于每个包的 include 目录匹配：

- `*` 和 `?` 只在单个路径段内匹配
- `**` 可跨目录匹配
- 字面头文件名按原样使用
- 模式匹配不到任何头文件会报错
- 可用 `exclude_headers` 过滤展开结果

```zig
const mod = try xm.addRequires(.{
    .name = "zstd",
    .headers = &.{ "**/*.h" },
    .exclude_headers = &.{"**/zstd_errors.h"},
    .defines = &.{"ZSTD_STATIC_LINKING_ONLY"},
});
```

## 构建选项

| 选项 | 说明 |
|---|---|
| `-Dxmake-install=always\|missing\|never` | 安装策略，默认 `missing` |
| `-Dxmake-offline=true` | 不执行 `xrepo install`，只查询已安装包 |
| `-Dxmake-verbose=true` | 打印执行的 xrepo 命令 |
| `-Dxrepo=<path>` | 自定义 `xrepo` 可执行文件路径 |

## 测试

单元测试不需要 xmake：

```sh
zig build test
zig build fmt
```

集成测试（需要 xmake/xrepo，缺包时需要网络）：

```sh
cd tests
zig build run
```

## 已知限制

- `addPackages` 在 Zig 配置阶段执行 `xrepo`，可能污染 Zig 配置缓存；CI 中可预先安装依赖后使用
  `-Dxmake-offline=true`。
- 交叉编译依赖 xmake 的平台/架构映射和 `zigcc`；映射之外的目标需要显式指定
  `.plat`/`.arch`。
- `translate-c` 只翻译头文件声明；复杂宏和预处理行为取决于它的能力。
- xmake 包必须提供 C 头文件；纯 C++ 库不适用于该工作流。
