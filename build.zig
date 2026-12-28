const std = @import("std");
const builtin = @import("builtin");
const zigatlas = @import("zigatlas");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    // The codec layer's C code needs a libc. On Linux the default is musl, so
    // a plain `zig build` gives the same static binary as the release
    // targets instead of one tied to the build machine's glibc.
    const target = b.standardTargetOptions(.{
        .default_target = if (builtin.os.tag == .linux) .{ .abi = .musl } else .{},
    });
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("nomadfs", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
    });

    addCodec(b, mod);
    addHeap(b, mod, target, optimize);

    if (target.result.os.tag == .windows) {
        // GetAdaptersAddresses: this device's addresses (net/local_addrs.zig).
        mod.linkSystemLibrary("iphlpapi", .{});
    }

    // Define the test_helpers module
    const test_helpers_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "nomadfs", .module = mod },
        },
    });

    if (target.result.os.tag == .windows) {
        test_helpers_mod.link_libc = true;
    }

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "nomadfs",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "nomadfs" is the name you will use in your source code to
                // import this module (e.g. `@import("nomadfs")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "nomadfs", .module = mod },
            },
        }),
    });

    if (target.result.os.tag == .windows) {
        exe.root_module.link_libc = true;
    }
    // `nomadfs --upgrade`: Oriel's self-updater engine (std only, no GUI).
    const oriel = b.dependency("oriel", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("oriel_updater", oriel.module("oriel_updater"));

    // Dynamic C ABI library for mobile bindings (JNI via Android NDK, or any
    // FFI host). Exports live in `src/mobile/api.zig`, referenced from root.
    // Own module so only the library carries the libc dependency.
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    addCodec(b, lib_mod);
    addHeap(b, lib_mod, target, optimize);
    const lib = b.addLibrary(.{
        .name = "nomadfs",
        .root_module = lib_mod,
        .linkage = .dynamic,
    });
    b.installArtifact(lib);

    // Per-ABI installs for Android packaging: zig build lib -Dtarget=... -p
    // <out-dir> drops only libnomadfs.so into <out-dir>/lib-android.
    const lib_install = b.addInstallArtifact(lib, .{
        .dest_dir = .{ .override = .{ .custom = "lib-android" } },
    });
    const lib_step = b.step("lib", "Install only the mobile C ABI library");
    lib_step.dependOn(&lib_install.step);

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
    });

    if (target.result.os.tag == .windows) {
        mod_tests.root_module.link_libc = true;
    }

    // A run step that will run the test executable. Each test run works in
    // its own temporary directory (removed after a successful build): the
    // tests' fixtures use paths relative to the working directory, and two
    // runs at once in the same one would delete each other's files.
    const run_mod_tests = b.addRunArtifact(mod_tests);
    run_mod_tests.setCwd(b.tmpPath());

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });

    if (target.result.os.tag == .windows) {
        exe_tests.root_module.link_libc = true;
    }

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);
    run_exe_tests.setCwd(b.tmpPath());

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");

    // Force sequential execution to avoid potential resource conflicts or timeouts
    // mod -> exe -> integration
    run_exe_tests.step.dependOn(&run_mod_tests.step);

    const integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/runner.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "nomadfs", .module = mod },
                .{ .name = "test_helpers", .module = test_helpers_mod },
            },
        }),
    });

    if (target.result.os.tag == .windows) {
        integration_tests.root_module.link_libc = true;
    }
    const run_integration_tests = b.addRunArtifact(integration_tests);
    run_integration_tests.setCwd(b.tmpPath());

    run_integration_tests.step.dependOn(&run_exe_tests.step);

    test_step.dependOn(&run_integration_tests.step);

    // Offsite core + its fake S3 bucket and scoped config tests.
    const backup_tests = b.addTest(.{ .root_module = mod, .filters = &.{ "offsite:", "config: S3", "backup credentials:" } });
    const run_backup_tests = b.addRunArtifact(backup_tests);
    run_backup_tests.setCwd(b.tmpPath());
    const backup_step = b.step("test-backup", "Run offsite backup and S3 config tests");
    backup_step.dependOn(&run_backup_tests.step);

    const test_mod_step = b.step("test-mod", "Run module tests");
    test_mod_step.dependOn(&run_mod_tests.step);

    const test_exe_step = b.step("test-exe", "Run executable tests");
    test_exe_step.dependOn(&run_exe_tests.step);

    const test_int_step = b.step("test-int", "Run integration tests");
    test_int_step.dependOn(&run_integration_tests.step);

    addLeakCheck(b, mod, exe, target);

    // zig build swarm-sim: 15 real nodes on two Docker networks and a relay;
    // fails when finding each other, or coming back, takes too long.
    const sim = b.addSystemCommand(&.{"bash"});
    sim.addFileArg(b.path("scripts/swarm-sim.sh"));
    sim.addArtifactArg(exe);
    sim.has_side_effects = true;
    const sim_step = b.step("swarm-sim", "Time discovery and reconnection in a swarm of Docker nodes (Linux; needs Docker)");
    sim_step.dependOn(&sim.step);

    // zig build atlas: writes zig-out/atlas (ATLAS.md, api.md, atlas.json,
    // deps.mmd, files.dot). `zig build atlas -- --check` fails on layer breaks.
    _ = zigatlas.addAtlasStep(b, .{
        .roots = &.{ "src", "nomadfs-gui/src" },
        // Arenas that enter where zigatlas sees no caller: the app's commands
        // (Oriel calls them) and a source of off-site copies (a function pointer).
        .arenas = &.{ "nomadfs-gui/src/main.zig:gpa", "src/fs/offsite.zig:a" },
        .layers = &.{
            .{ .name = "frontend", .paths = &.{ "src/main.zig", "src/leak_check.zig", "src/swarm_cli.zig", "src/mobile", "nomadfs-gui/src" }, .thin = true },
            .{ .name = "node", .paths = &.{ "src/root.zig", "src/node.zig", "src/reconnect.zig", "src/settings.zig", "src/key_rotation.zig", "src/node_info.zig", "src/webdav.zig", "src/webdav", "src/webdav_mount.zig", "src/swarm_api.zig" } },
            .{ .name = "fs", .paths = &.{"src/fs"} },
            // Pictures to thumbnails: std and the vendored stb only.
            .{ .name = "codec", .paths = &.{"src/codec"} },
            .{ .name = "cluster", .paths = &.{"src/cluster"} },
            // Pairing flows that talk to peers sit above net; identity, trust
            // and auth (used by the transport handshake) sit below it.
            .{ .name = "device", .paths = &.{ "src/device/invite.zig", "src/device/membership.zig", "src/device/mod.zig" } },
            .{ .name = "net", .paths = &.{"src/net"} },
            .{ .name = "identity", .paths = &.{"src/device"} },
            .{ .name = "storage", .paths = &.{"src/storage"} },
            .{ .name = "base", .paths = &.{ "src/config.zig", "src/config_file.zig", "src/env.zig", "src/heap.zig", "src/sync.zig", "src/errors.zig", "src/metrics.zig", "src/net/id.zig" } },
        },
        .forbid = &.{
            .{ .from = "fs", .to = "net", .reason = "fs reaches the network through cluster" },
            .{ .from = "codec", .to = "fs", .reason = "codec is bytes in, bytes out: it knows no folders" },
            .{ .from = "codec", .to = "cluster", .reason = "codec is bytes in, bytes out: it knows no holders" },
            .{ .from = "codec", .to = "net", .reason = "codec is bytes in, bytes out: it knows no peers" },
        },
    });
}

/// zig build leak-check: the command line node on a heap that remembers where
/// each allocation was made (src/leak_check.zig), put through real work by
/// scripts/leak-check.sh. The program is never installed: it is slow.
fn addLeakCheck(b: *std.Build, mod: *std.Build.Module, exe: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const program = b.addExecutable(.{
        .name = "nomadfs-leak-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/leak_check.zig"),
            .target = target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "nomadfs", .module = mod },
                .{ .name = "oriel_updater", .module = exe.root_module.import_table.get("oriel_updater").? },
            },
        }),
    });
    const run = b.addSystemCommand(&.{"bash"});
    run.addFileArg(b.path("scripts/leak-check.sh"));
    run.addArtifactArg(program);
    // It runs real nodes: a result from before says nothing.
    run.has_side_effects = true;
    const step = b.step("leak-check", "Run real nodes and fail on any leak (Linux, macOS; needs curl)");
    step.dependOn(&run.step);
}

/// The allocator behind src/heap.zig, on the targets where that file picks
/// it: 64-bit, except Android.
fn addHeap(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    if (target.result.abi.isAndroid() or target.result.ptrBitWidth() != 64) return;
    const zigward = b.dependency("zigward", .{ .target = target, .optimize = optimize });
    module.addImport("zigward", zigward.module("zigward"));
}

/// The codec layer's C side (src/codec): the vendored stb image headers,
/// compiled once into every module rooted at src/root.zig. They need libc
/// (malloc, memcpy, math), so the module links it; musl targets stay static.
/// nomadfs-gui/build.zig has the same helper for its copy of the core.
fn addCodec(b: *std.Build, module: *std.Build.Module) void {
    module.addCSourceFile(.{
        .file = b.path("src/codec/stb/stb_impl.c"),
        // Optimised in Debug builds too (decoding is the hot loop), and
        // without UBSan: stb's decoders shift and wrap on purpose.
        // stb's functions stay out of the mobile library's exports.
        .flags = &.{ "-O2", "-fno-sanitize=undefined", "-fvisibility=hidden" },
    });
    module.addIncludePath(b.path("src/codec/stb"));
    module.link_libc = true;
}
