const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Rule 65: supported platforms are macOS, Linux, and Windows only.
    // target.result is std.Target (std/Build.zig:2699); .os.tag is Os.Tag
    // (std/Target.zig:15).
    switch (target.result.os.tag) {
        .macos, .linux, .windows => {},
        else => std.process.fatal(
            "unsupported target OS '{s}' (rule 65); supported: macos, linux, windows",
            .{@tagName(target.result.os.tag)},
        ),
    }
    const optimize = b.standardOptimizeOption(.{});

    // The sim core as the `game` module; src/root.zig is its public surface.
    const mod = b.addModule("game", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    // Static game data: .zon files imported at comptime by the sim core
    // (e.g. `@import("chassis_zon")` in src/domain/chassis.zig).
    //
    // Mods: `zig build -Ddata=<dir>` overlays any of these files from <dir>
    // (same relative path: <dir>/chassis.zon, <dir>/tables/tuning.zon …).
    // Missing files fall back to data/. The typed structs the tables import
    // into are the schema: a malformed mod fails the build, not the
    // campaign. See docs/modding.md.
    const data_dir = b.option([]const u8, "data", "Directory overlaying data/*.zon and data/tables/*.zon (mod support)");
    const DataFile = struct { import_name: []const u8, rel: []const u8 };
    const data_files = [_]DataFile{
        .{ .import_name = "chassis_zon", .rel = "chassis.zon" },
        .{ .import_name = "planets_zon", .rel = "planets.zon" },
        .{ .import_name = "parts_zon", .rel = "parts.zon" },
        .{ .import_name = "artillery_zon", .rel = "artillery.zon" },
        // Tables: tuning knobs, MekLab construction tables, names …
        .{ .import_name = "tuning_zon", .rel = "tables/tuning.zon" },
        .{ .import_name = "meklab_zon", .rel = "tables/meklab.zon" },
        .{ .import_name = "names_zon", .rel = "tables/names.zon" },
        .{ .import_name = "ranks_zon", .rel = "tables/ranks.zon" },
        .{ .import_name = "awards_zon", .rel = "tables/awards.zon" },
        .{ .import_name = "abilities_zon", .rel = "tables/abilities.zon" },
        .{ .import_name = "rat_zon", .rel = "tables/rat.zon" },
        .{ .import_name = "factions_zon", .rel = "tables/factions.zon" },
        .{ .import_name = "scenarios_zon", .rel = "tables/scenarios.zon" },
        .{ .import_name = "terrain_zon", .rel = "tables/terrain.zon" },
        .{ .import_name = "difficulty_zon", .rel = "tables/difficulty.zon" },
        .{ .import_name = "opfor_zon", .rel = "tables/opfor.zon" },
        .{ .import_name = "skulls_zon", .rel = "tables/skulls.zon" },
        .{ .import_name = "arcs_zon", .rel = "tables/arcs.zon" },
        .{ .import_name = "operations_zon", .rel = "tables/operations.zon" },
        .{ .import_name = "actor_archetypes_zon", .rel = "tables/actor_archetypes.zon" },
        .{ .import_name = "situations_zon", .rel = "tables/situations.zon" },
        .{ .import_name = "rival_archetypes_zon", .rel = "tables/rival_archetypes.zon" },
        .{ .import_name = "merc_bands_zon", .rel = "tables/merc_bands.zon" },
        .{ .import_name = "personages_zon", .rel = "tables/personages.zon" },
        .{ .import_name = "political_events_zon", .rel = "tables/political_events.zon" },
    };
    // A mod directory that is missing, or that overlays nothing, is a
    // mistake, not a request for stock data: it fails here. A .zon file in
    // it that the build does not read (a misspelled name) is a warning.
    if (data_dir) |dir| {
        var root = (if (std.fs.path.isAbsolute(dir))
            std.Io.Dir.openDirAbsolute(b.graph.io, dir, .{ .iterate = true })
        else
            b.build_root.handle.openDir(b.graph.io, dir, .{ .iterate = true })) catch |err|
            std.process.fatal("-Ddata={s}: not a readable directory ({s}); see docs/modding.md", .{ dir, @errorName(err) });
        defer root.close(b.graph.io);
        for ([_][]const u8{ "", "tables" }) |sub| {
            var d = if (sub.len == 0) root else root.openDir(b.graph.io, sub, .{ .iterate = true }) catch continue;
            defer if (sub.len != 0) d.close(b.graph.io);
            var it = d.iterate();
            while (it.next(b.graph.io) catch null) |e| {
                if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".zon")) continue;
                const rel = if (sub.len == 0) e.name else b.fmt("{s}/{s}", .{ sub, e.name });
                const known = for (data_files) |f| {
                    if (std.mem.eql(u8, f.rel, rel)) break true;
                } else false;
                if (!known) std.log.warn("-Ddata={s}: {s} is not a data file the build reads; it is ignored", .{ dir, rel });
            }
        }
    }
    var overlaid = std.ArrayList([]const u8).empty;
    for (data_files) |f| {
        var path: std.Build.LazyPath = b.path(b.fmt("data/{s}", .{f.rel}));
        if (data_dir) |dir| {
            const candidate = b.pathJoin(&.{ dir, f.rel });
            const exists = if (std.fs.path.isAbsolute(candidate))
                std.Io.Dir.accessAbsolute(b.graph.io, candidate, .{})
            else
                b.build_root.handle.access(b.graph.io, candidate, .{});
            if (exists) |_| {
                path = if (std.fs.path.isAbsolute(candidate)) .{ .cwd_relative = candidate } else b.path(candidate);
                overlaid.append(b.allocator, f.rel) catch @panic("OOM");
            } else |_| {}
        }
        mod.addAnonymousImport(f.import_name, .{ .root_source_file = path });
    }
    if (data_dir) |dir| if (overlaid.items.len == 0)
        std.process.fatal("-Ddata={s}: overlays no data file (expected chassis.zon, parts.zon, planets.zon or tables/<name>.zon); see docs/modding.md", .{dir});

    // Logo catalog: scan data/logos/ at configure time, sort basenames ascending,
    // build a ZON array literal, and expose it as the anonymous import "logos_zon".
    // The module (src/domain/logo.zig) imports it at comptime — pure, no I/O in the
    // sim core (ARCH rule 2). Sort order is required for determinism: seedMercCompanies
    // draws logos randomly without replacement from this sorted pool.
    {
        var logos_dir = b.build_root.handle.openDir(b.graph.io, "data/logos", .{ .iterate = true }) catch |err|
            std.process.fatal("data/logos: not a readable directory ({s}); the logo catalog requires the 35 PNGs to be present", .{@errorName(err)});
        defer logos_dir.close(b.graph.io);

        var logo_names: std.ArrayList([]const u8) = .empty;
        var logo_it = logos_dir.iterate();
        while (logo_it.next(b.graph.io) catch null) |e| {
            if (e.kind != .file) continue;
            if (!std.mem.endsWith(u8, e.name, ".png")) continue;
            const stem = e.name[0 .. e.name.len - 4]; // strip ".png"
            logo_names.append(b.allocator, b.dupe(stem)) catch @panic("OOM");
        }
        std.mem.sort([]const u8, logo_names.items, {}, struct {
            fn lt(_: void, a: []const u8, bb: []const u8) bool {
                return std.mem.lessThan(u8, a, bb);
            }
        }.lt);
        std.log.info("data/logos: {d} logo(s) found", .{logo_names.items.len});

        // Build the ZON array literal: .{ "key0", "key1", ... }
        var zon_buf: std.ArrayList(u8) = .empty;
        zon_buf.appendSlice(b.allocator, ".{ ") catch @panic("OOM");
        for (logo_names.items, 0..) |name, i| {
            const piece = std.fmt.allocPrint(b.allocator, "\"{s}\"", .{name}) catch @panic("OOM");
            zon_buf.appendSlice(b.allocator, piece) catch @panic("OOM");
            if (i + 1 < logo_names.items.len) zon_buf.appendSlice(b.allocator, ", ") catch @panic("OOM");
        }
        zon_buf.appendSlice(b.allocator, " }") catch @panic("OOM");

        const gen = b.addWriteFiles();
        const lp = gen.add("logos.zon", zon_buf.items);
        mod.addAnonymousImport("logos_zon", .{ .root_source_file = lp });
    }
    // What the binary can say about its data (settings screen, REPL banner).
    const build_options = b.addOptions();
    build_options.addOption(?[]const u8, "data_dir", data_dir);
    build_options.addOption([]const []const u8, "data_overlays", overlaid.items);
    mod.addImport("build_options", build_options.createModule());

    // Persistence: the system SQLite library, bound by hand in
    // src/persist/sqlite.zig (no translate-c dependency).
    const windows_sqlite_lib_dir = b.option([]const u8, "windows-sqlite-lib-dir", "Directory containing the verified Windows SQLite import library");
    const windows_sqlite_dll = b.option([]const u8, "windows-sqlite-dll", "Verified Windows sqlite3.dll to install beside game.exe");
    mod.link_libc = true;
    if (target.result.os.tag == .windows) {
        if (windows_sqlite_lib_dir) |dir| mod.addLibraryPath(if (std.fs.path.isAbsolute(dir)) .{ .cwd_relative = dir } else b.path(dir));
        if (windows_sqlite_dll) |dll| {
            const source: std.Build.LazyPath = if (std.fs.path.isAbsolute(dll)) .{ .cwd_relative = dll } else b.path(dll);
            b.getInstallStep().dependOn(&b.addInstallBinFile(source, "sqlite3.dll").step);
        }
    }
    mod.linkSystemLibrary("sqlite3", .{});

    // The executable: src/main.zig (demo, REPL, `--tui` client) importing `game`.
    const exe = b.addExecutable(.{
        .name = "game",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "game", .module = mod },
            },
        }),
    });

    // A release-optimized prefix holds exactly the package layout in
    // docs/releasing.md, which ships no debug symbols, so it installs no
    // Windows PDB; a Debug install keeps the PDB beside the executable.
    // pdb_dir = .default installs it whenever the artifact produces one
    // (std/Build/Step/InstallArtifact.zig, Options.pdb_dir).
    b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{
        .pdb_dir = if (optimize == .Debug) .default else .disabled,
    }).step);

    // Packaging: the loose runtime files the binary reads at run time (the
    // .zon tables above are compiled in, these are not). The installed
    // layout is what src/tui/paths.zig looks for second:
    //
    //   zig build -Doptimize=ReleaseFast -Dbundle-music --prefix dist
    //     dist/bin/game
    //     dist/share/iron-ledger/music/<soundtrack>/…
    //     dist/share/iron-ledger/logos/*.png
    //
    // The soundtrack is opt-in: it is a few hundred megabytes, so copying it
    // on every build would make the edit/build loop crawl. Ship it as a
    // separate archive that unpacks into share/iron-ledger/music, or pass
    // -Dbundle-music for a single self-contained tree.
    const bundle_music = b.option(bool, "bundle-music", "Copy data/music into the install prefix (large)") orelse false;
    if (bundle_music) b.installDirectory(.{
        .source_dir = b.path("data/music"),
        .install_dir = .prefix,
        .install_subdir = "share/iron-ledger/music",
    });
    b.installDirectory(.{
        .source_dir = b.path("data/logos"),
        .install_dir = .prefix,
        .install_subdir = "share/iron-ledger/logos",
        .include_extensions = &.{".png"},
    });

    // `zig build run [-- args]` runs the installed binary.
    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Tests: the `game` module and the executable's root module each run
    // their own test blocks, in parallel.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    // Data validation: the tests named "data: …" check the tables against
    // each other (every RAT entry is a catalogue mek, every loadout part
    // exists, every string is markup-safe, every tuning knob is in range).
    // `zig build validate-data` runs them alone, and every install waits on
    // them, so broken data (a mod's or the stock tables) fails the build
    // instead of the first game.
    const data_tests = b.addTest(.{
        .root_module = mod,
        .filters = &.{"data: "},
    });
    const run_data_tests = b.addRunArtifact(data_tests);
    const validate_step = b.step("validate-data", "Check the data tables (and any -Ddata mod) against each other");
    validate_step.dependOn(&run_data_tests.step);
    b.getInstallStep().dependOn(&run_data_tests.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    // A green test run also means the client builds: the tests compile the
    // TUI only as tests, so installing the binary here keeps an exe-only
    // compile error from hiding behind a passing suite.
    test_step.dependOn(b.getInstallStep());

    // The commit gate's build (docs/scoped-gate.py, contract rule 72): the
    // install, so the client and the `data: ` tests, plus only the tests a
    // scope file names. Each scope line is `game<TAB><filter>` or
    // `client<TAB><filter>`, choosing the `game` module's tests or the
    // executable root's; blank lines and `#` lines are skipped and any other
    // line is fatal. A test runs when its qualified name contains one of its
    // root's filters; a filtered build finds a file's tests only when it
    // analyses the file, so the gate adds each root's discovery test
    // (src/root.zig, src/main.zig) to its filters. A root with no filters
    // adds no test artifact, because a test artifact with an empty filter
    // list runs every test. The scoped
    // runs have side effects so a repeated gate run reports its test counts
    // instead of a cached result, which the gate's count check needs.
    const scoped_step = b.step("test-scoped", "Build the client and run only the tests a scope file names (docs/scoped-gate.py)");
    scoped_step.dependOn(b.getInstallStep());
    if (b.option([]const u8, "test-scope", "Absolute path of the scope file docs/scoped-gate.py writes for test-scoped")) |scope_path| {
        if (!std.fs.path.isAbsolute(scope_path))
            std.process.fatal("-Dtest-scope={s}: not an absolute path", .{scope_path});
        const scope_text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, scope_path, b.allocator, .limited(16 * 1024 * 1024)) catch |err|
            std.process.fatal("-Dtest-scope={s}: not a readable file ({s})", .{ scope_path, @errorName(err) });
        var game_filters: std.ArrayList([]const u8) = .empty;
        var client_filters: std.ArrayList([]const u8) = .empty;
        var scope_lines = std.mem.splitScalar(u8, scope_text, '\n');
        var line_no: usize = 0;
        while (scope_lines.next()) |line| {
            line_no += 1;
            if (line.len == 0 or line[0] == '#') continue;
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse
                std.process.fatal("-Dtest-scope={s}:{d}: expected game<TAB><filter> or client<TAB><filter>", .{ scope_path, line_no });
            const root_name = line[0..tab];
            const filter = line[tab + 1 ..];
            if (filter.len == 0)
                std.process.fatal("-Dtest-scope={s}:{d}: empty filter", .{ scope_path, line_no });
            if (std.mem.eql(u8, root_name, "game")) {
                game_filters.append(b.allocator, filter) catch @panic("OOM");
            } else if (std.mem.eql(u8, root_name, "client")) {
                client_filters.append(b.allocator, filter) catch @panic("OOM");
            } else {
                std.process.fatal("-Dtest-scope={s}:{d}: unknown root '{s}' (expected game or client)", .{ scope_path, line_no, root_name });
            }
        }
        if (game_filters.items.len != 0) {
            const scoped_game = b.addRunArtifact(b.addTest(.{
                .name = "scoped-game",
                .root_module = mod,
                .filters = game_filters.items,
            }));
            scoped_game.has_side_effects = true;
            scoped_step.dependOn(&scoped_game.step);
        }
        if (client_filters.items.len != 0) {
            const scoped_client = b.addRunArtifact(b.addTest(.{
                .name = "scoped-client",
                .root_module = exe.root_module,
                .filters = client_filters.items,
            }));
            scoped_client.has_side_effects = true;
            scoped_step.dependOn(&scoped_client.step);
        }
    } else {
        scoped_step.dependOn(&b.addFail("test-scoped needs -Dtest-scope=<absolute path of a scope file>; docs/scoped-gate.py writes one").step);
    }
}
