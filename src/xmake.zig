const std = @import("std");
const Build = std.Build;
const Io = std.Io;

pub const RequireOptions = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    /// C headers to translate, e.g. `&.{ "zstd.h" }`. Supports glob patterns
    /// such as `"*.h"`, `"openssl/*.h"` and `"**/*.h"` matched relative to the
    /// package include directories. Must be non-empty.
    headers: []const []const u8,
    /// Glob patterns of expanded headers to skip (literal names also work).
    exclude_headers: []const []const u8 = &.{},
    /// Compiler macros passed to translate-c, e.g. `&.{ "FOO=1", "BAR" }`.
    defines: []const []const u8 = &.{},
    /// Extra raw arguments appended to the translate-c invocation.
    translate_args: []const []const u8 = &.{},
    configs: []const []const u8 = &.{},
    shared: bool = false,
    system: bool = false,
    debug: ?bool = null,
    plat: ?[]const u8 = null,
    arch: ?[]const u8 = null,
    /// Defaults to xmake's `zigcc` toolchain using the current Zig executable.
    toolchain: ?[]const u8 = null,
    extra_args: []const []const u8 = &.{},
};

pub const PackageInfo = struct {
    name: []const u8 = "",
    version: ?[]const u8 = null,
    includedirs: []const []const u8 = &.{},
    linkdirs: []const []const u8 = &.{},
    links: []const []const u8 = &.{},
    libfiles: []const []const u8 = &.{},
    syslinks: []const []const u8 = &.{},
    static: ?bool = null,
    license: ?[]const u8 = null,
};

pub const InstallMode = enum {
    always,
    missing,
    never,
};

pub const CommandResult = struct {
    term: std.process.Child.Term,
    stdout: []const u8,
    stderr: []const u8,
};

pub const CommandRunner = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, argv: []const []const u8) anyerror!CommandResult,

    pub fn run(self: CommandRunner, argv: []const []const u8) !CommandResult {
        return self.runFn(self.ctx, argv);
    }
};

const SystemRunner = struct {
    gpa: std.mem.Allocator,
    io: Io,

    fn run(ctx: *anyopaque, argv: []const []const u8) anyerror!CommandResult {
        const self: *SystemRunner = @ptrCast(@alignCast(ctx));
        const result = try std.process.run(self.gpa, self.io, .{ .argv = argv });
        const term: std.process.Child.Term = result.term;
        return .{
            .term = term,
            .stdout = result.stdout,
            .stderr = result.stderr,
        };
    }
};

const TranslationSpec = struct {
    headers: []const []const u8,
    includedirs: []const []const u8,
    links: []const []const u8,
    libfiles: []const []const u8,
    linkdirs: []const []const u8,
    syslinks: []const []const u8,
    static: ?bool,
    defines: []const []const u8 = &.{},
    translate_args: []const []const u8 = &.{},
};

pub const Xmake = struct {
    b: *Build,
    target: *const Build.ResolvedTarget,
    optimize: *const std.lang.Optimize,
    io: Io,
    gpa: std.mem.Allocator,
    install_mode: InstallMode,
    verbose: bool,
    offline: bool,
    xrepo_bin: []const u8,
    runner: ?CommandRunner = null,
    modules: std.StringHashMap(*Build.Module),
    command_cache: std.StringHashMap(CommandResult) = undefined,
    rcfile_path: ?[]const u8 = null,
    translate_c_dep: ?*Build.Dependency = null,

    const Self = @This();

    pub fn init(
        b: *Build,
        target: *const Build.ResolvedTarget,
        optimize: *const std.lang.Optimize,
    ) Self {
        const install_mode: InstallMode = blk: {
            if (b.option([]const u8, "xmake-install", "xrepo install mode: always|missing|never")) |s| {
                if (std.mem.eql(u8, s, "always")) break :blk .always;
                if (std.mem.eql(u8, s, "missing")) break :blk .missing;
                if (std.mem.eql(u8, s, "never")) break :blk .never;
                @panic("invalid -Dxmake-install value, expected always, missing, or never");
            }
            break :blk .missing;
        };
        const offline = b.option(bool, "xmake-offline", "Do not invoke xrepo install; query installed packages only") orelse false;
        const verbose = b.option(bool, "xmake-verbose", "Print xrepo commands") orelse false;
        const xrepo_bin = b.option([]const u8, "xrepo", "Path to xrepo executable") orelse "xrepo";

        return .{
            .b = b,
            .target = target,
            .optimize = optimize,
            .io = b.graph.io,
            .gpa = b.graph.arena,
            .install_mode = install_mode,
            .verbose = verbose,
            .offline = offline,
            .xrepo_bin = xrepo_bin,
            .modules = std.StringHashMap(*Build.Module).init(b.graph.arena),
            .command_cache = std.StringHashMap(CommandResult).init(b.graph.arena),
        };
    }

    /// Replaces the default xrepo runner (useful for tests).
    pub fn setRunner(self: *Self, runner: CommandRunner) void {
        self.runner = runner;
    }

    /// Resolves an xmake package, translates its C headers to Zig via
    /// translate-c, wires up its include/link flags, and returns the resulting
    /// module. Use it with `mod.addImport("name", returned)`.
    pub fn addRequires(self: *Self, options: RequireOptions) !*Build.Module {
        if (options.name.len == 0) return error.EmptyPackageName;

        const key = try self.cacheKey(options);
        if (self.modules.get(key)) |mod| return mod;

        const info = try self.resolvePackage(options);
        const spec = try self.buildTranslationSpec(options, info);

        const mod = try self.translateModule(options, spec);
        try self.modules.put(key, mod);
        return mod;
    }

    fn cacheKey(self: *Self, options: RequireOptions) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(self.gpa, options.name);
        try buf.append(self.gpa, '|');
        if (options.version) |v| try buf.appendSlice(self.gpa, v);
        try buf.append(self.gpa, '|');
        if (options.plat) |v| try buf.appendSlice(self.gpa, v);
        try buf.append(self.gpa, '|');
        if (options.arch) |v| try buf.appendSlice(self.gpa, v);
        try buf.append(self.gpa, '|');
        if (options.toolchain) |v| try buf.appendSlice(self.gpa, v);
        try buf.append(self.gpa, '|');
        try buf.appendSlice(self.gpa, if (options.shared) "shared" else "static");
        try buf.append(self.gpa, '|');
        try buf.appendSlice(self.gpa, if (options.system) "system" else "pkg");
        try buf.append(self.gpa, '|');
        try buf.appendSlice(self.gpa, if (options.debug orelse (self.optimize.* == .debug)) "debug" else "release");
        for (options.configs) |c| {
            try buf.append(self.gpa, '|');
            try buf.appendSlice(self.gpa, c);
        }
        return buf.items;
    }

    fn resolvePackage(self: *Self, req: RequireOptions) !PackageInfo {
        if (!self.offline and self.install_mode != .never) {
            const installed = self.isInstalled(req) catch |err| switch (err) {
                error.XrepoFetchFailed => false,
                else => return err,
            };
            if (self.install_mode == .always or !installed) {
                try self.installPackage(req);
            }
        }

        const info = self.fetchPackageInfoRaw(req) catch |err| {
            self.printPackageError(req, err);
            return err;
        };

        if (req.version) |requested| {
            if (info.version) |actual| {
                if (!versionSatisfies(requested, actual)) {
                    std.debug.print(
                        "xmake-tools: warning: requested '{s} {s}' but xrepo resolved '{s} {s}'\n",
                        .{ req.name, requested, req.name, actual },
                    );
                }
            }
        }

        if (!self.offline and self.install_mode != .never) {
            if (info.includedirs.len == 0 and info.linkdirs.len == 0 and info.libfiles.len == 0 and info.links.len > 0) {
                std.debug.print(
                    "xmake-tools: package '{s}' appears not installed after install (got only declaration data); " ++
                        "check the xrepo configuration and try -Dxmake-verbose=true\n",
                    .{req.name},
                );
                return error.PackageNotInstalled;
            }
        }
        return info;
    }

    fn printPackageError(self: *Self, req: RequireOptions, err: anyerror) void {
        _ = self;
        std.debug.print("xmake-tools: failed to configure package '{s}': {t}\n", .{ req.name, err });
        switch (err) {
            error.PackageNotFound => std.debug.print(
                "  hint: check the package name or use `xrepo search {s}`; ensure xmake-repo is available\n",
                .{req.name},
            ),
            error.PackageNotInstalled, error.XrepoInstallFailed => std.debug.print(
                "  hint: run `xrepo install {s}` manually and inspect its output, or try -Dxmake-verbose=true\n",
                .{req.name},
            ),
            error.XrepoFetchFailed => std.debug.print(
                "  hint: run `xrepo fetch --json {s}` manually to inspect the error (cross toolchain/SDK may be required)\n",
                .{req.name},
            ),
            else => {},
        }
    }

    fn isInstalled(self: *Self, req: RequireOptions) !bool {
        const info = self.fetchPackageInfoRaw(req) catch |err| switch (err) {
            error.PackageNotFound, error.XrepoFetchFailed => return false,
            else => return err,
        };
        return info.includedirs.len > 0 or info.linkdirs.len > 0 or info.libfiles.len > 0 or info.links.len == 0;
    }

    fn packageSpec(self: *Self, req: RequireOptions) ![]const u8 {
        if (req.version) |v| {
            if (std.mem.trim(u8, v, " \t").len == 0) return req.name;
            return std.fmt.allocPrint(self.gpa, "{s} {s}", .{ req.name, v });
        }
        return req.name;
    }

    fn effectiveToolchain(req: RequireOptions) []const u8 {
        return req.toolchain orelse "zigcc";
    }

    fn appendXrepoOptions(self: *Self, argv: *std.ArrayList([]const u8), req: RequireOptions) !void {
        const a = self.gpa;
        const toolchain = effectiveToolchain(req);
        try argv.append(a, try std.fmt.allocPrint(a, "--toolchain={s}", .{toolchain}));

        if (std.mem.eql(u8, toolchain, "zigcc")) {
            const rc = try self.ensureZigccRcFile();
            try argv.append(a, try std.fmt.allocPrint(a, "--includes={s}", .{rc}));
        }

        if (req.plat) |plat| {
            try argv.append(a, "-p");
            try argv.append(a, plat);
        } else if (platformForTarget(self.target.result)) |plat| {
            try argv.append(a, "-p");
            try argv.append(a, plat);
        } else {
            std.debug.print(
                "xmake-tools: unsupported target OS '{s}' for xrepo; pass `.plat` explicitly\n",
                .{@tagName(self.target.result.os.tag)},
            );
            return error.UnsupportedTarget;
        }

        if (req.arch) |arch| {
            try argv.append(a, "-a");
            try argv.append(a, arch);
        } else if (archForXmake(self.target.result)) |arch| {
            try argv.append(a, "-a");
            try argv.append(a, arch);
        } else {
            std.debug.print(
                "xmake-tools: unsupported target arch '{s}' for xrepo; pass `.arch` explicitly\n",
                .{@tagName(self.target.result.cpu.arch)},
            );
            return error.UnsupportedTarget;
        }

        const use_debug = req.debug orelse (self.optimize.* == .debug);
        try argv.append(a, "-m");
        try argv.append(a, if (use_debug) "debug" else "release");

        try argv.append(a, "-k");
        try argv.append(a, if (req.shared) "shared" else "static");

        if (req.configs.len > 0) {
            var cfg: std.ArrayList(u8) = .empty;
            for (req.configs, 0..) |c, i| {
                if (i > 0) try cfg.append(a, ',');
                try cfg.appendSlice(a, c);
            }
            try argv.append(a, "-f");
            try argv.append(a, cfg.items);
        }

        for (req.extra_args) |arg| try argv.append(a, arg);
    }

    /// Writes a temporary xmake rc file configuring the `zigcc` toolchain to
    /// use the current Zig executable and target triple.
    fn ensureZigccRcFile(self: *Self) ![]const u8 {
        if (self.rcfile_path) |p| return p;

        const a = self.gpa;
        const triple = try zigTargetTriple(self.target.result, a);

        var content: std.ArrayList(u8) = .empty;
        try content.appendSlice(a, "set_config(\"zc\", \"");
        try appendLuaEscaped(&content, a, self.b.graph.zig_exe);
        try content.appendSlice(a, "\")\nset_config(\"cross\", \"");
        try appendLuaEscaped(&content, a, triple);
        try content.appendSlice(a, "\")\n");

        const triple_hash = std.hash.Wyhash.hash(0, triple);
        const filename = try std.fmt.allocPrint(a, "zigcc-{x}.lua", .{triple_hash});
        const rel_dir = ".zig-cache/xmake-tools";

        self.b.root.createDirPath(self.io, rel_dir) catch |err| {
            std.debug.print("xmake-tools: cannot create rc directory: {t}\n", .{err});
            return error.RcFileWriteFailed;
        };
        var dir = self.b.root.openDir(self.io, rel_dir, .{}) catch |err| {
            std.debug.print("xmake-tools: cannot open rc directory: {t}\n", .{err});
            return error.RcFileWriteFailed;
        };
        defer dir.close(self.io);
        dir.writeFile(self.io, .{ .sub_path = filename, .data = content.items }) catch |err| {
            std.debug.print("xmake-tools: cannot write xmake rc file: {t}\n", .{err});
            return error.RcFileWriteFailed;
        };

        const root_str = try self.b.root.toString(a);
        const abs = try std.fs.path.resolve(a, &.{ root_str, rel_dir, filename });
        self.rcfile_path = abs;
        return abs;
    }

    fn installPackage(self: *Self, req: RequireOptions) !void {
        const a = self.gpa;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.xrepo_bin);
        try argv.append(a, "install");
        try argv.append(a, "-y");
        if (req.system) try argv.append(a, "--system");
        try self.appendXrepoOptions(&argv, req);
        try argv.append(a, try self.packageSpec(req));

        const result = self.exec(argv.items) catch |err| {
            std.debug.print("xmake-tools: cannot execute xrepo for '{s}': {t}\n", .{ req.name, err });
            return error.XrepoInstallFailed;
        };
        if (!result.term.success()) {
            std.debug.print(
                "xmake-tools: xrepo install failed for '{s}' ({t})\n{s}\n",
                .{ req.name, result.term, result.stderr },
            );
            return error.XrepoInstallFailed;
        }
        self.command_cache.clearRetainingCapacity();
    }

    fn fetchPackageInfoRaw(self: *Self, req: RequireOptions) !PackageInfo {
        const a = self.gpa;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, self.xrepo_bin);
        try argv.append(a, "fetch");
        try argv.append(a, "--json");
        if (req.system) try argv.append(a, "--system");
        try self.appendXrepoOptions(&argv, req);
        try argv.append(a, try self.packageSpec(req));

        const result = self.exec(argv.items) catch |err| {
            std.debug.print(
                "xmake-tools: cannot execute xrepo for '{s}': {t} (is xmake installed and on PATH?)\n",
                .{ req.name, err },
            );
            return error.XrepoFetchFailed;
        };
        if (!result.term.success()) {
            std.debug.print(
                "xmake-tools: xrepo fetch failed for '{s}' ({t})\n{s}\n",
                .{ req.name, result.term, result.stderr },
            );
            return error.XrepoFetchFailed;
        }

        const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (trimmed.len == 0) {
            std.debug.print("xmake-tools: package '{s}' not found (empty xrepo response)\n", .{req.name});
            return error.PackageNotFound;
        }

        var arena_state = std.heap.ArenaAllocator.init(self.b.allocator);
        defer arena_state.deinit();
        const parsed = try parsePackageInfoJson(arena_state.allocator(), trimmed, req.name);
        return self.dupePackageInfo(parsed);
    }

    fn dupePackageInfo(self: *Self, info: PackageInfo) !PackageInfo {
        const a = self.gpa;
        var out = info;
        out.includedirs = try dupeStrings(a, info.includedirs);
        out.linkdirs = try dupeStrings(a, info.linkdirs);
        out.links = try dupeStrings(a, info.links);
        out.libfiles = try dupeStrings(a, info.libfiles);
        out.syslinks = try dupeStrings(a, info.syslinks);
        if (info.version) |v| out.version = try a.dupe(u8, v);
        if (info.license) |v| out.license = try a.dupe(u8, v);
        return out;
    }

    pub fn exec(self: *Self, argv: []const []const u8) !CommandResult {
        if (self.runner == null) {
            const sr = try self.b.allocator.create(SystemRunner);
            sr.* = .{ .gpa = self.gpa, .io = self.io };
            self.runner = .{ .ctx = sr, .runFn = SystemRunner.run };
        }

        const is_query = argv.len > 1 and std.mem.eql(u8, argv[1], "fetch");
        var cache_key: ?[]const u8 = null;
        if (is_query) {
            cache_key = try std.mem.join(self.gpa, "\x00", argv);
            if (self.command_cache.get(cache_key.?)) |cached| return cached;
        }

        if (self.verbose) {
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(self.gpa, "xmake-tools:");
            for (argv) |arg| {
                try buf.append(self.gpa, ' ');
                try buf.appendSlice(self.gpa, arg);
            }
            std.debug.print("{s}\n", .{buf.items});
        }

        const result = try self.runner.?.run(argv);
        if (cache_key) |k| {
            try self.command_cache.put(k, result);
        }
        return result;
    }

    fn buildTranslationSpec(self: *Self, req: RequireOptions, info: PackageInfo) !TranslationSpec {
        if (req.headers.len == 0) {
            std.debug.print(
                "xmake-tools: package '{s}' requires explicit `.headers`, e.g. `.headers = &.{{ \"{s}.h\" }}`\n",
                .{ req.name, req.name },
            );
            return error.MissingHeaders;
        }
        const headers = try self.collectHeaders(req, info);
        return .{
            .headers = headers,
            .includedirs = info.includedirs,
            .links = info.links,
            .libfiles = info.libfiles,
            .linkdirs = info.linkdirs,
            .syslinks = info.syslinks,
            .static = info.static,
            .defines = req.defines,
            .translate_args = req.translate_args,
        };
    }

    fn getTranslateCDep(self: *Self) *Build.Dependency {
        if (self.translate_c_dep) |d| return d;
        // translate-c is a build-time tool: keep it on the host/default
        // configuration regardless of the target being built.
        const self_dep = self.b.dependency("xmake_tools", .{});
        const tc = self_dep.builder.dependency("translate_c", .{});
        self.translate_c_dep = tc;
        return tc;
    }

    fn translateModule(self: *Self, req: RequireOptions, spec: TranslationSpec) !*Build.Module {
        const a = self.gpa;
        const b = self.b;

        var wrapper: std.ArrayList(u8) = .empty;
        for (spec.headers) |h| {
            try wrapper.appendSlice(a, "#include <");
            try wrapper.appendSlice(a, h);
            try wrapper.appendSlice(a, ">\n");
        }

        const wf = b.addWriteFiles();
        const wrapper_path = wf.add(try std.fmt.allocPrint(a, "{s}_wrap.h", .{req.name}), wrapper.items);

        const tc_dep = self.getTranslateCDep();
        const Translator = @import("translate_c").Translator;
        const translator: Translator = .init(tc_dep, .{
            .name = req.name,
            .c_source_file = wrapper_path,
            .target = self.target.*,
            .optimize = self.optimize.*,
        });

        for (spec.includedirs) |dir| {
            translator.addSystemIncludePath(self.absolutePath(dir));
        }

        for (spec.defines) |macro| {
            if (std.mem.indexOfScalar(u8, macro, '=')) |eq| {
                translator.defineCMacro(macro[0..eq], macro[eq + 1 ..]);
            } else {
                translator.defineCMacro(macro, null);
            }
        }
        for (spec.translate_args) |arg| {
            translator.run.addArg(arg);
        }

        const mod = translator.mod;
        self.configureLink(mod, spec);
        return mod;
    }

    fn configureLink(self: *Self, mod: *Build.Module, spec: TranslationSpec) void {
        if (spec.libfiles.len > 0 or spec.links.len > 0 or spec.syslinks.len > 0) {
            mod.link_libc = true;
        }

        for (spec.linkdirs) |dir| {
            mod.addLibraryPath(self.absolutePath(dir));
        }

        const use_libfiles = spec.static != false and hasAnyStaticArchive(spec.libfiles);
        if (use_libfiles) {
            for (spec.libfiles) |file| {
                mod.addObjectFile(self.absolutePath(file));
            }
            for (spec.links) |link| {
                if (!hasMatchingLibFile(spec.libfiles, link)) {
                    mod.linkSystemLibrary(link, .{});
                }
            }
        } else {
            for (spec.links) |link| {
                mod.linkSystemLibrary(link, .{});
            }
        }

        for (spec.syslinks) |link| {
            mod.linkSystemLibrary(link, .{});
        }

        if (spec.static) |is_static| {
            if (!is_static) {
                for (spec.linkdirs) |dir| {
                    mod.addRPath(self.absolutePath(dir));
                }
            }
        }
    }

    fn collectHeaders(self: *Self, req: RequireOptions, info: PackageInfo) ![]const []const u8 {
        const a = self.gpa;
        var list: std.ArrayList([]const u8) = .empty;
        var seen = std.StringHashMap(void).init(a);

        for (req.headers) |pattern| {
            const has_glob = isGlobPattern(pattern);
            if (!has_glob) {
                try appendUnique(a, &list, &seen, pattern);
                continue;
            }
            const matches = try self.expandHeaderPattern(pattern, info.includedirs);
            if (matches.len == 0) {
                std.debug.print(
                    "xmake-tools: header pattern '{s}' for package '{s}' matched no headers\n",
                    .{ pattern, req.name },
                );
                return error.HeaderPatternNotMatched;
            }
            for (matches) |m| {
                if (isExcluded(m, req.exclude_headers)) continue;
                try appendUnique(a, &list, &seen, m);
            }
        }

        if (list.items.len == 0) {
            std.debug.print("xmake-tools: `.headers` must resolve to at least one header name\n", .{});
            return error.MissingHeaders;
        }
        return list.items;
    }

    fn expandHeaderPattern(
        self: *Self,
        pattern: []const u8,
        includedirs: []const []const u8,
    ) ![]const []const u8 {
        const a = self.gpa;
        var out: std.ArrayList([]const u8) = .empty;
        var seen = std.StringHashMap(void).init(a);

        for (includedirs) |dir| {
            const matches = try globDir(a, self.io, dir, pattern);
            for (matches.items) |m| try appendUnique(a, &out, &seen, m);
        }
        std.mem.sort([]const u8, out.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);
        return out.items;
    }

    fn absolutePath(self: *Self, path: []const u8) Build.LazyPath {
        if (std.fs.path.isAbsolute(path)) {
            return self.b.graph.cwdRelativePath(path);
        }
        return self.b.path(path);
    }
};

fn appendUnique(
    a: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    seen: *std.StringHashMap(void),
    value: []const u8,
) !void {
    if (value.len == 0) return;
    if (seen.contains(value)) return;
    const copy = try a.dupe(u8, value);
    try seen.put(copy, {});
    try list.append(a, copy);
}

fn isGlobPattern(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?[") != null;
}

fn isExcluded(header: []const u8, excludes: []const []const u8) bool {
    for (excludes) |ex| {
        if (isGlobPattern(ex)) {
            if (globMatch(ex, header)) return true;
        } else if (std.mem.eql(u8, ex, header)) {
            return true;
        }
    }
    return false;
}

/// Matches a glob pattern supporting `*`, `?` and `**` against a path.
/// `*` and `?` do not cross `/`, while `**` crosses path separators.
pub fn globMatch(pattern: []const u8, path: []const u8) bool {
    return globMatchAt(pattern, 0, path, 0);
}

fn globMatchAt(pattern: []const u8, pi: usize, path: []const u8, si: usize) bool {
    var p = pi;
    var s = si;
    while (p < pattern.len) {
        if (pattern[p] == '*') {
            var stars: usize = 1;
            while (p + stars < pattern.len and pattern[p + stars] == '*') : (stars += 1) {}
            const double = stars >= 2;
            // Collapse any path separators directly after `**`.
            var next = p + stars;
            if (double) {
                while (next < pattern.len and pattern[next] == '/') : (next += 1) {}
            }
            if (next == pattern.len) return true;
            if (double) {
                var i = s;
                while (true) {
                    if (globMatchAt(pattern, next, path, i)) return true;
                    if (i >= path.len) break;
                    i += 1;
                }
                return false;
            }
            var i = s;
            while (true) {
                if (globMatchAt(pattern, next, path, i)) return true;
                if (i >= path.len or path[i] == '/') break;
                i += 1;
            }
            return false;
        } else if (pattern[p] == '?') {
            if (s >= path.len or path[s] == '/') return false;
            p += 1;
            s += 1;
        } else {
            if (s >= path.len or pattern[p] != path[s]) return false;
            p += 1;
            s += 1;
        }
    }
    return s == path.len;
}

/// Expands a glob relative to `dir`. Returned paths use `/` separators.
fn globDir(
    a: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    pattern: []const u8,
) !std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    // Normalize pattern separators and leading "./".
    var norm: std.ArrayList(u8) = .empty;
    for (pattern) |c| try norm.append(a, if (c == '\\') '/' else c);
    var pat = norm.items;
    while (std.mem.startsWith(u8, pat, "./")) pat = pat[2..];

    const recursive = std.mem.indexOf(u8, pat, "**") != null;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return out;
    defer dir.close(io);

    if (!recursive) {
        var it = dir.iterate();
        while (it.next(io) catch return out) |entry| {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            const name = try a.dupe(u8, entry.name);
            if (globMatch(pat, name)) try out.append(a, name);
        }
        return out;
    }

    var walker = dir.walk(a) catch return out;
    defer walker.deinit();
    while (walker.next(io) catch return out) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const rel = try a.dupe(u8, entry.path);
        for (rel) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        if (globMatch(pat, rel)) try out.append(a, rel);
    }
    return out;
}

fn appendLuaEscaped(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            else => try buf.append(allocator, c),
        }
    }
}

fn hasAnyStaticArchive(libfiles: []const []const u8) bool {
    for (libfiles) |file| {
        if (std.mem.endsWith(u8, file, ".a") or std.mem.endsWith(u8, file, ".lib")) return true;
    }
    return false;
}

fn hasMatchingLibFile(libfiles: []const []const u8, link: []const u8) bool {
    for (libfiles) |file| {
        const base = std.fs.path.basename(file);
        var buf: [256]u8 = undefined;
        const a_name = std.fmt.bufPrint(&buf, "lib{s}.a", .{link}) catch continue;
        if (std.mem.eql(u8, base, a_name)) return true;
        var buf2: [256]u8 = undefined;
        const b_name = std.fmt.bufPrint(&buf2, "lib{s}.lib", .{link}) catch continue;
        if (std.mem.eql(u8, base, b_name)) return true;
        var buf3: [256]u8 = undefined;
        const c_name = std.fmt.bufPrint(&buf3, "lib{s}.so", .{link}) catch continue;
        if (std.mem.eql(u8, base, c_name)) return true;
    }
    return false;
}

fn dupeStrings(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    if (items.len == 0) return &.{};
    const out = try a.alloc([]const u8, items.len);
    for (items, 0..) |s, i| out[i] = try a.dupe(u8, s);
    return out;
}

pub fn platformForTarget(target: std.Target) ?[]const u8 {
    if (target.os.tag == .linux and target.abi == .android) return "android";
    return switch (target.os.tag) {
        .linux => "linux",
        .windows => if (target.abi == .gnu or target.abi == .gnueabi or target.abi == .gnueabihf) "mingw" else "windows",
        .macos => "macosx",
        .ios => "iphoneos",
        .tvos => "appletvos",
        .watchos => "watchos",
        .freebsd => "freebsd",
        .openbsd => "openbsd",
        .netbsd => "netbsd",
        .haiku => "haiku",
        else => null,
    };
}

pub fn archForXmake(target: std.Target) ?[]const u8 {
    return switch (target.cpu.arch) {
        .x86_64 => "x86_64",
        .x86 => "x86",
        .aarch64 => "arm64",
        .aarch64_be => "arm64be",
        .arm, .armeb, .thumb, .thumbeb => "arm",
        .riscv32 => "riscv32",
        .riscv64 => "riscv64",
        .mips => "mips",
        .mipsel => "mipsel",
        .mips64 => "mips64",
        .mips64el => "mips64el",
        .powerpc => "ppc",
        .powerpcle => "ppc",
        .powerpc64 => "ppc64",
        .powerpc64le => "ppc64le",
        .s390x => "s390x",
        .loongarch32 => "loongarch32",
        .loongarch64 => "loong64",
        .wasm32 => "wasm32",
        .wasm64 => "wasm64",
        else => null,
    };
}

/// Returns a Zig target triple suitable for `zig cc -target` / xmake's
/// `set_config("cross", ...)`, without OS version suffixes.
pub fn zigTargetTriple(target: std.Target, allocator: std.mem.Allocator) ![]u8 {
    const query: std.Target.Query = .{
        .cpu_arch = target.cpu.arch,
        .os_tag = target.os.tag,
        .abi = target.abi,
    };
    return query.zigTriple(allocator);
}

/// Parses the JSON array emitted by `xrepo fetch --json <pkg>`.
/// Accepts both installed (full) and simplified (remote declaration) shapes.
pub fn parsePackageInfoJson(
    allocator: std.mem.Allocator,
    json_text: []const u8,
    expected_name: []const u8,
) !PackageInfo {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_text, .{}) catch {
        return error.InvalidPackageJson;
    };

    const root = parsed.value;
    const item = switch (root) {
        .array => |arr| blk: {
            if (arr.items.len == 0) return error.PackageNotFound;
            break :blk arr.items[0];
        },
        .object => root,
        else => return error.InvalidPackageJson,
    };

    if (item != .object) return error.InvalidPackageJson;
    const obj = item.object;

    var info: PackageInfo = .{
        .name = try allocator.dupe(u8, expected_name),
    };
    if (getString(obj, "version")) |v| info.version = try allocator.dupe(u8, v);
    if (getString(obj, "license")) |v| info.license = try allocator.dupe(u8, v);
    info.includedirs = try getStringListOrScalar(allocator, obj, "includedirs");
    info.linkdirs = try getStringListOrScalar(allocator, obj, "linkdirs");
    info.links = try getStringListOrScalar(allocator, obj, "links");
    info.libfiles = try getStringListOrScalar(allocator, obj, "libfiles");
    info.syslinks = try getStringListOrScalar(allocator, obj, "syslinks");
    if (obj.get("static")) |sv| {
        switch (sv) {
            .bool => |v| info.static = v,
            .string => |s| info.static = std.mem.eql(u8, s, "true"),
            else => {},
        }
    }
    return info;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn getStringListOrScalar(
    allocator: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
) ![]const []const u8 {
    const v = obj.get(key) orelse return &.{};
    switch (v) {
        .null => return &.{},
        .string => |s| {
            const out = try allocator.alloc([]const u8, 1);
            out[0] = try allocator.dupe(u8, s);
            return out;
        },
        .array => |arr| {
            var list: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                switch (item) {
                    .string => |s| try list.append(allocator, try allocator.dupe(u8, s)),
                    else => {},
                }
            }
            return list.items;
        },
        else => return &.{},
    }
}

fn versionSatisfies(requested: []const u8, actual: []const u8) bool {
    const req = std.mem.trim(u8, requested, " \t");
    if (req.len == 0) return true;

    var ops: []const u8 = &.{};
    var rest = req;
    const op_candidates = [_][]const u8{ ">=", "<=", "~>", "==", "!=", ">", "<", "=" };
    for (op_candidates) |op| {
        if (std.mem.startsWith(u8, req, op)) {
            ops = op;
            rest = std.mem.trim(u8, req[op.len..], " \t");
            break;
        }
    }

    const actual_num = parseVersionParts(actual) orelse return true;
    const req_parsed = parseRequestedParts(rest) orelse return true;
    const req_num = req_parsed.parts;

    if (ops.len == 0 and req_parsed.prefix_only) {
        return versionPrefixMatches(req_num, actual_num);
    }

    const cmp = compareVersionParts(req_num, actual_num);
    if (ops.len == 0) return cmp == .eq;
    if (std.mem.eql(u8, ops, ">=")) return cmp != .gt;
    if (std.mem.eql(u8, ops, "<=")) return cmp != .lt;
    if (std.mem.eql(u8, ops, ">")) return cmp == .lt;
    if (std.mem.eql(u8, ops, "<")) return cmp == .gt;
    if (std.mem.eql(u8, ops, "=") or std.mem.eql(u8, ops, "==")) return cmp == .eq;
    if (std.mem.eql(u8, ops, "!=")) return cmp != .eq;
    if (std.mem.eql(u8, ops, "~>")) return cmp != .lt;
    return true;
}

const RequestedParts = struct {
    parts: VersionParts,
    prefix_only: bool,
};

fn parseRequestedParts(input: []const u8) ?RequestedParts {
    var s = std.mem.trim(u8, input, " \t");
    if (s.len == 0) return null;
    if (s[0] == 'v' or s[0] == 'V') s = s[1..];
    var parts: VersionParts = .{};
    var it = std.mem.splitScalar(u8, s, '.');
    var idx: usize = 0;
    var prefix_only = false;
    while (it.next()) |chunk| {
        if (std.mem.eql(u8, chunk, "x") or std.mem.eql(u8, chunk, "X") or std.mem.eql(u8, chunk, "*")) {
            prefix_only = true;
            break;
        }
        var digits_end: usize = 0;
        while (digits_end < chunk.len and std.ascii.isDigit(chunk[digits_end])) : (digits_end += 1) {}
        if (digits_end == 0) break;
        const val = std.fmt.parseInt(u64, chunk[0..digits_end], 10) catch break;
        switch (idx) {
            0 => parts.major = val,
            1 => parts.minor = val,
            2 => parts.patch = val,
            else => break,
        }
        idx += 1;
        parts.count = idx;
        if (digits_end < chunk.len) break;
    }
    if (parts.count == 0 and !prefix_only) return null;
    const has_x = prefix_only;
    const fewer_than_three = parts.count < 3;
    return .{ .parts = parts, .prefix_only = has_x or fewer_than_three };
}

fn versionPrefixMatches(req: VersionParts, actual: VersionParts) bool {
    if (req.count >= 1 and req.major != actual.major) return false;
    if (req.count >= 2 and req.minor != actual.minor) return false;
    if (req.count >= 3 and req.patch != actual.patch) return false;
    return true;
}

const VersionParts = struct {
    major: u64 = 0,
    minor: u64 = 0,
    patch: u64 = 0,
    count: usize = 0,
};

fn parseVersionParts(input: []const u8) ?VersionParts {
    var s = std.mem.trim(u8, input, " \t");
    if (s.len == 0) return null;
    if (s[0] == 'v' or s[0] == 'V') s = s[1..];
    var parts: VersionParts = .{};
    var it = std.mem.splitScalar(u8, s, '.');
    var idx: usize = 0;
    while (it.next()) |chunk| {
        var digits_end: usize = 0;
        while (digits_end < chunk.len and std.ascii.isDigit(chunk[digits_end])) : (digits_end += 1) {}
        if (digits_end == 0) break;
        const val = std.fmt.parseInt(u64, chunk[0..digits_end], 10) catch break;
        switch (idx) {
            0 => parts.major = val,
            1 => parts.minor = val,
            2 => parts.patch = val,
            else => break,
        }
        idx += 1;
        parts.count = idx;
        if (digits_end < chunk.len) break;
    }
    if (parts.count == 0) return null;
    return parts;
}

fn compareVersionParts(a: VersionParts, b: VersionParts) std.math.Order {
    const fields = [_]struct { a: u64, b: u64 }{
        .{ .a = a.major, .b = b.major },
        .{ .a = a.minor, .b = b.minor },
        .{ .a = a.patch, .b = b.patch },
    };
    for (fields) |f| {
        const o = std.math.order(f.a, f.b);
        if (o != .eq) return o;
    }
    return .eq;
}

test "parse installed zlib json" {
    const json_text =
        \\[{"license":"zlib","version":"v1.3.1","static":true,"links":["z"],"libfiles":["/p/lib/libz.a"],"linkdirs":["/p/lib"],"includedirs":["/p/include"]}]
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const info = try parsePackageInfoJson(arena.allocator(), json_text, "zlib");
    try std.testing.expectEqualStrings("zlib", info.name);
    try std.testing.expectEqualStrings("v1.3.1", info.version.?);
    try std.testing.expectEqualStrings("zlib", info.license.?);
    try std.testing.expectEqual(true, info.static.?);
    try std.testing.expectEqual(@as(usize, 1), info.links.len);
    try std.testing.expectEqualStrings("z", info.links[0]);
    try std.testing.expectEqualStrings("libz.a", std.fs.path.basename(info.libfiles[0]));
    try std.testing.expectEqualStrings("/p/include", info.includedirs[0]);
}

test "parse simplified json with scalar links" {
    const json_text =
        \\[{"links":"z"}]
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const info = try parsePackageInfoJson(arena.allocator(), json_text, "zlib");
    try std.testing.expectEqual(@as(usize, 1), info.links.len);
    try std.testing.expectEqualStrings("z", info.links[0]);
    try std.testing.expectEqual(@as(usize, 0), info.includedirs.len);
}

test "parse header-only package" {
    const json_text =
        \\[{"includedirs":["/p/include"],"version":"v3.12.0","license":"MIT"}]
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const info = try parsePackageInfoJson(arena.allocator(), json_text, "nlohmann_json");
    try std.testing.expectEqual(@as(usize, 1), info.includedirs.len);
    try std.testing.expectEqual(@as(usize, 0), info.links.len);
}

test "parse syslinks scalar" {
    const json_text =
        \\[{"syslinks":"pthread","links":["zstd"],"static":true}]
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const info = try parsePackageInfoJson(arena.allocator(), json_text, "zstd");
    try std.testing.expectEqual(@as(usize, 1), info.syslinks.len);
    try std.testing.expectEqualStrings("pthread", info.syslinks[0]);
}

test "glob match" {
    try std.testing.expect(globMatch("*.h", "zstd.h"));
    try std.testing.expect(!globMatch("*.h", "zstd.hpp"));
    try std.testing.expect(!globMatch("*.h", "sub/zstd.h"));
    try std.testing.expect(globMatch("sub/*.h", "sub/zstd.h"));
    try std.testing.expect(!globMatch("sub/*.h", "sub/deep/zstd.h"));
    try std.testing.expect(globMatch("**/*.h", "sub/deep/zstd.h"));
    try std.testing.expect(globMatch("**/*.h", "zstd.h"));
    try std.testing.expect(globMatch("z?td.h", "zstd.h"));
    try std.testing.expect(!globMatch("z?td.h", "zsd.h"));
}

test "header exclusion" {
    const excludes = [_][]const u8{ "internal/*.h", "zstd_errors.h" };
    try std.testing.expect(isExcluded("internal/core.h", &excludes));
    try std.testing.expect(isExcluded("zstd_errors.h", &excludes));
    try std.testing.expect(!isExcluded("zstd.h", &excludes));
}

test "empty response is not found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.PackageNotFound, parsePackageInfoJson(arena.allocator(), "[]", "nope"));
}

test "invalid json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidPackageJson, parsePackageInfoJson(arena.allocator(), "{not json", "x"));
}

test "platform and arch mapping" {
    var linux: std.Target = undefined;
    linux.os.tag = .linux;
    linux.abi = .gnu;
    linux.cpu.arch = .x86_64;
    try std.testing.expectEqualStrings("linux", platformForTarget(linux).?);
    try std.testing.expectEqualStrings("x86_64", archForXmake(linux).?);

    var android: std.Target = undefined;
    android.os.tag = .linux;
    android.abi = .android;
    android.cpu.arch = .aarch64;
    try std.testing.expectEqualStrings("android", platformForTarget(android).?);
    try std.testing.expectEqualStrings("arm64", archForXmake(android).?);

    var wasm: std.Target = undefined;
    wasm.os.tag = .freestanding;
    wasm.cpu.arch = .wasm32;
    try std.testing.expect(platformForTarget(wasm) == null);

    var mingw: std.Target = undefined;
    mingw.os.tag = .windows;
    mingw.abi = .gnu;
    mingw.cpu.arch = .x86_64;
    try std.testing.expectEqualStrings("mingw", platformForTarget(mingw).?);
}

test "zig target triple" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var linux: std.Target = undefined;
    linux.os.tag = .linux;
    linux.abi = .gnu;
    linux.cpu.arch = .x86_64;
    try std.testing.expectEqualStrings("x86_64-linux-gnu", try zigTargetTriple(linux, a));

    var windows: std.Target = undefined;
    windows.os.tag = .windows;
    windows.abi = .gnu;
    windows.cpu.arch = .x86_64;
    try std.testing.expectEqualStrings("x86_64-windows-gnu", try zigTargetTriple(windows, a));

    var macos: std.Target = undefined;
    macos.os.tag = .macos;
    macos.abi = .none;
    macos.cpu.arch = .aarch64;
    try std.testing.expectEqualStrings("aarch64-macos-none", try zigTargetTriple(macos, a));
}

test "hasMatchingLibFile" {
    const files = [_][]const u8{ "/p/lib/libz.a", "/p/lib/libzstd.so" };
    try std.testing.expect(hasMatchingLibFile(&files, "z"));
    try std.testing.expect(hasMatchingLibFile(&files, "zstd"));
    try std.testing.expect(!hasMatchingLibFile(&files, "png"));
    try std.testing.expect(hasAnyStaticArchive(&files));
}

test "version constraint checks" {
    try std.testing.expect(versionSatisfies("v1.4", "v1.4"));
    try std.testing.expect(versionSatisfies("1.2.x", "1.2.13"));
    try std.testing.expect(!versionSatisfies("1.2.x", "1.3.0"));
    try std.testing.expect(versionSatisfies(">=1.2", "v1.4"));
    try std.testing.expect(!versionSatisfies(">=2.0", "v1.4"));
    try std.testing.expect(versionSatisfies("<=2.0", "v1.4"));
    try std.testing.expect(versionSatisfies(">1.2.0", "1.2.13"));
    try std.testing.expect(versionSatisfies("unknown-range", "1.0"));
}
