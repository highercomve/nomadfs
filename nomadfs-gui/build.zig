const std = @import("std");
const oriel = @import("oriel");

pub fn build(b: *std.Build) void {
    // On macOS, a target without a version builds for macOS 13+ (not just
    // the Mac building it); pass this target to every executable you add.
    const target = oriel.resolveTarget(b, b.standardTargetOptions(.{}));
    const optimize = b.standardOptimizeOption(.{});

    // Oriel's built-in modules and plugins. Switch on what the app uses:
    // anything left off is neither compiled nor linked. Say it once for
    // every target: where a module doesn't exist (a tray on phones),
    // `oriel.tray.available` is false, so guard its calls with
    // `if (oriel.tray.available)`.
    const dep = b.dependency("oriel", .{
        .target = target,
        .optimize = optimize,
        .tray = true, // keeps the app (and its mount) running with the window closed
        .menu = false,
        .store = false,
        .dialog = true, // native folder picker for shared folders
        .notification = false,
        // Updates from the GitHub releases (src/updates.zig). On Android it
        // only checks: the browser downloads the new APK.
        .updater = true,
        .sql = false,
        .fs_watch = false,
        .media_server = true, // streams video/audio previews with range requests
        .share = true, // share sheet out, "Save to NomadFS notes" in (notes)
        .deep_link = true, // nomadfs://note/<path> opens a note on any swarm device
        .video = true, // native player for video previews (more formats, GPU)
        .global_shortcut = false,
        .input = false,
        .clipboard = false,
    });

    // Frontend in frontend/ (embeds frontend/ as-is).
    // zig build          production build
    // zig build run      run it
    // zig build check    type-check src/ without building
    // zig build package  installers: deb/rpm/AppImage (Linux), setup.exe (Windows), .app/.dmg (macOS)
    // What About shows: this app's version, the Oriel it is built with (read
    // from the package itself, so a local fork reports its own) and the
    // commit it was built from.
    const version = "0.8.5";
    const about = b.addOptions();
    about.addOption([]const u8, "version", version);
    about.addOption([]const u8, "oriel_version", zonVersion(b, dep) orelse "unknown");
    about.addOption([]const u8, "commit", gitCommit(b) orelse "unknown");
    // -Dplay-store=true: the Google Play build. Play updates it; the app
    // neither checks GitHub nor offers an APK (Play's policy).
    const play_store = b.option(bool, "play-store", "Google Play build: Play updates the Android app") orelse false;
    about.addOption(bool, "play_store", play_store);

    // The NomadFS core, shared with the CLI and mobile bindings.
    const nomadfs_mod = b.createModule(.{
        .root_source_file = b.path("../src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    addCodec(b, nomadfs_mod);
    // The core's heap (src/heap.zig) is Oriel's own zigward: one heap in the
    // process. Not there on Android, nor on the first pass, while Zig still
    // fetches Oriel's lazy dependencies.
    if (dep.module("oriel").import_table.get("zigward")) |zigward| nomadfs_mod.addImport("zigward", zigward);

    const app = oriel.addApp(b, dep, .{
        .name = "nomadfs-gui",
        .imports = &.{
            .{ .name = "nomadfs", .module = nomadfs_mod },
            .{ .name = "about", .module = about.createModule() },
        },
        .root_source_file = b.path("src/main.zig"),
        .icon = b.path("icon.png"), // High-resolution PNG (1024x1024 recommended)
        // Release manifests (latest.json) are signed with the matching
        // private key, kept out of the repository (scripts/release.sh).
        .update_public_key = "fVWa5YivLO9rnCOY27zfM7wBASax5JcA/ZnwAImSSB8=",
        .share_target = .{ .types = &.{ "text/plain", "text/markdown", "text/*" }, .label = "Save to NomadFS notes" },
        .url_schemes = &.{"nomadfs"},
        .frontend = .{
            // A static page: embedded as-is in the app, no npm.
            .dir = "frontend",
            .dist = ".",
            .build_command = null,
            .install_command = null,
            // The development build (`zig build dev`, or `zig build
            // build-dev` with the server started by hand) loads the page
            // from this plain file server instead, so a page edit is a
            // reload, and it answers `oriel agent` (Oriel's dev control
            // socket: snapshot, click, eval, screenshots, logs).
            .dev = .{
                .url = "http://127.0.0.1:5180/",
                .command = &.{ "python3", "-m", "http.server", "5180", "--bind", "127.0.0.1" },
            },
            .types_path = null,
        },
        .package = .{
            .id = "com.foreachdeveloper.nomadfs",
            .name = "NomadFS",
            // .publisher = "Your Name <you@example.com>", // default: from the app id
            .summary = "Share folders across your devices; files download on demand",
            .version = version,
        },
        // The page's camera scans invite QR codes (getUserMedia).
        .permissions = .{
            .camera = "Scan invite QR codes from your other devices",
            // Android 13+: the "NomadFS is running" notification.
            .notifications = "Shows that NomadFS is running in the background",
        },
        .android = .{
            // Running in the background (src/background.zig).
            .keep_running = "Serves this device's shared folders and swarm folder to the user's other devices while the app isn't open",
            // Sharing folders like DCIM/Camera and saving to Download/:
            // "All files access", granted from the system settings page the
            // storage extension opens.
            .permissions = &.{
                .{ .name = "android.permission.MANAGE_EXTERNAL_STORAGE" },
                .{ .name = "android.permission.READ_EXTERNAL_STORAGE", .max_sdk = 32 },
                .{ .name = "android.permission.WRITE_EXTERNAL_STORAGE", .max_sdk = 29 },
            },
        },
        .extensions = &.{.{
            .name = "nomadfs.storage",
            .android = .{
                .class = "com.foreachdeveloper.nomadfs.StorageExtension",
                .sources = &.{b.path("android-src/StorageExtension.kt")},
            },
        }},
        // The isolation pattern: every call from the frontend to Zig goes
        // through isolation/hook.js first, in a frame the page can't reach.
        // .isolation = .{ .hook = b.path("isolation/hook.js") },
    });
    // The Play build keeps its debug info: Gradle packs it into the bundle
    // as native debug symbols (Play shows crashes with function names) and
    // strips the libraries it ships (android/app/build.gradle.kts).
    if (play_store and target.result.abi.isAndroid()) app.exe.root_module.strip = false;

    // zig build test: runs the commands tests with the same imports the
    // app exe gets (nomadfs core + oriel paths). The core module brings its
    // C code (addCodec) into this binary too.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/commands.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "nomadfs", .module = nomadfs_mod },
        },
    });
    const app_test = b.addTest(.{
        .root_module = test_mod,
        // The core links libc (its codec), and Zig's own linker can't read
        // the start files of recent glibc builds (.sframe relocations in
        // crt1.o): LLVM and LLD link the test binary, as they do the app.
        .use_llvm = true,
    });
    const run_test = b.addRunArtifact(app_test);
    const test_step = b.step("test", "Run the GUI command and download tests");
    test_step.dependOn(&run_test.step);
    const rules_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/download_rules.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(rules_test).step);
    const appimage_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/appimage.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(appimage_test).step);

    // zig build test-frontend: the page's own logic (the Markdown renderer,
    // what the notes list decides), in Node. Needs `node` (22 or newer).
    const frontend_test = b.addSystemCommand(&.{ "node", "--test", "frontend-test/webdav.test.mjs", "frontend-test/markdown.test.mjs", "frontend-test/notes-model.test.mjs", "frontend-test/app-fixes.test.mjs", "frontend-test/photos-model.test.mjs", "frontend-test/zoom.test.mjs", "frontend-test/thumb-loader.test.mjs", "frontend-test/backup-model.test.mjs", "frontend-test/offsite-model.test.mjs", "frontend-test/selection.test.mjs", "frontend-test/uploads.test.mjs", "frontend-test/downloads-folder.test.mjs", "frontend-test/integration.test.mjs", "frontend-test/devices-cache.test.mjs", "frontend-test/device-map.test.mjs" });
    frontend_test.setCwd(b.path("."));
    // Plus the full-entry smoke: imports app.js with fake DOM/Oriel and bootes it.
    const smoke_test = b.addSystemCommand(&.{ "node", "frontend-test/smoke-imports.mjs" });
    smoke_test.setCwd(b.path("."));
    frontend_test.step.dependOn(&smoke_test.step);
    const frontend_step = b.step("test-frontend", "Run the page's Node tests (Markdown renderer, notes list logic)");
    frontend_step.dependOn(&frontend_test.step);
}

/// The core's codec layer needs its C side wherever the core is compiled:
/// the vendored stb image headers, and libc. The same helper as in
/// ../build.zig (keep the two alike); only the paths differ.
fn addCodec(b: *std.Build, module: *std.Build.Module) void {
    module.addCSourceFile(.{
        .file = b.path("../src/codec/stb/stb_impl.c"),
        .flags = &.{ "-O2", "-fno-sanitize=undefined", "-fvisibility=hidden" },
    });
    module.addIncludePath(b.path("../src/codec/stb"));
    module.link_libc = true;
}

/// The `.version` in a dependency's build.zig.zon.
fn zonVersion(b: *std.Build, dep: *std.Build.Dependency) ?[]const u8 {
    const text = dep.builder.build_root.handle.readFileAlloc(b.graph.io, "build.zig.zon", b.allocator, .limited(64 << 10)) catch return null;
    const key = ".version = \"";
    const start = (std.mem.indexOf(u8, text, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, text, start, '"') orelse return null;
    return text[start..end];
}

/// The short commit this checkout is at, "+" when it has local changes.
fn gitCommit(b: *std.Build) ?[]const u8 {
    const root = b.build_root.path orelse ".";
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "git", "-C", root, "rev-parse", "--short=10", "HEAD" }, &code, .ignore) catch return null;
    const commit = std.mem.trim(u8, out, " \n\r");
    if (commit.len == 0) return null;
    const status = b.runAllowFail(&.{ "git", "-C", root, "status", "--porcelain", "--untracked-files=no" }, &code, .ignore) catch return commit;
    return if (std.mem.trim(u8, status, " \n\r").len > 0) b.fmt("{s}+", .{commit}) else commit;
}
