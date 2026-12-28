const std = @import("std");

/// What a project that depends on morse builds: the `morse` module, Zig and
/// aegis, nothing to link. The tests, examples, conformance and gate are
/// `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("morse", .{
        .root_source_file = b.path("src/morse.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("aegis", b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis"));
}

/// morse's development: its tests, examples, conformance and benchmarks under
/// preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency("morse", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const module = package.module("morse");
    const aegis_dependency = p.dependency("aegis", .{ .target = target, .optimize = optimize });
    const aegis = aegis_dependency.module("aegis");

    //=====================================================================
    // Tests. The suite lives beside the code it tests, so the root module's
    // test block is what pulls every file in.
    //=====================================================================

    const tests = b.addTest(.{
        .name = "morse-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addImport("aegis", aegis);
    const test_step = b.step("test", "Run the morse tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Compiling without running is what a target this host cannot execute can
    // still be held to, and it is also the default step: a module on its own
    // installs nothing, so `zig build -Dtarget=...` would otherwise compile
    // nothing at all and report a pass it did not earn.
    const check_step = b.step("check", "Compile the tests and the examples without running them");
    check_step.dependOn(&tests.step);
    b.getInstallStep().dependOn(check_step);

    // A literal that is no colour or no shortcut does not compile, and says
    // why.
    if (test_filter == null or std.mem.find(u8, "literal", test_filter.?) != null) {
        for (literal_rejections, 0..) |message, case| {
            const rejection_options = b.addOptions();
            rejection_options.addOption(usize, "case", case);
            const rejected = b.addObject(.{
                .name = b.fmt("literal-rejected-{d}", .{case}),
                .root_module = b.createModule(.{
                    .root_source_file = p.path("src/testing/literal_rejected.zig"),
                    .target = target,
                    .optimize = optimize,
                    .imports = &.{.{ .name = "morse", .module = module }},
                }),
            });
            rejected.root_module.addOptions("rejection_options", rejection_options);
            rejected.expect_errors = .{ .contains = message };
            test_step.dependOn(&rejected.step);
            check_step.dependOn(&rejected.step);
        }
    }

    //=====================================================================
    // Examples
    //
    // Built AND run, against the module a consumer gets. An example that is
    // only compiled proves the names still resolve; running it is what
    // proves the bytes are still the bytes. examples/quickstart.zig is also where
    // README.md's Usage block comes from -- see zig build docs -- usage -- so the
    // snippet a reader copies cannot drift from code CI executes.
    //=====================================================================

    const examples_step = b.step("examples", "Build and run the examples");
    for (example_sources) |source| {
        const example = b.addExecutable(.{
            .name = std.Io.Dir.path.stem(source),
            .root_module = b.createModule(.{
                .root_source_file = p.path(source),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "morse", .module = module }},
            }),
        });
        examples_step.dependOn(&b.addRunArtifact(example).step);
        check_step.dependOn(&example.step);
    }
    test_step.dependOn(examples_step);

    //=====================================================================
    // Conformance
    //
    // The suite above pins every writer to its exact bytes, which says morse
    // writes what the specifications say. It cannot say a terminal agrees.
    // The build under conformance/ builds a terminal emulator from source,
    // feeds it what the writers produce, and asserts on the state the
    // emulator ends up in -- then reads its replies back through this
    // package's parsers. It is a build of its own, with the emulator in its
    // own manifest: see conformance/build.zig for why. That manifest is
    // written before the run, naming morse by path and the emulator, which
    // only this build names.
    //=====================================================================

    const conformance_step = b.step("conformance", "Run the writers through a terminal emulator");
    const conformance = tools.preflight.addNestedBuild(b, p, .{
        .directory = "conformance",
        .name = "morse_conformance",
        .fingerprint = 0xf96a1a84acde5b1b,
        .paths = &.{ "build.zig", "build.zig.zon", "main.zig" },
        .path_dependencies = &.{.{ .name = "morse", .path = ".." }},
        // Pinned to a commit rather than to a tag, because the step is a
        // claim about the bytes one revision of one emulator accepted: a
        // commit of ghostty's main. visor's conformance pins the same.
        .pins = &.{.{
            .name = "emulator",
            .url = "git+https://github.com/ghostty-org/ghostty#f54340ad77814fe319d136e5e915d6a48de8dd23",
            .hash = "ghostty-1.3.2-dev-5UdBCwB2hQVxHcUiN4kYlsRDu1qcBPAbNJb35Kkyx752",
        }},
        .args = if (test_filter) |filter| &.{ "test", b.fmt("-Doptimize={s}", .{@tagName(optimize)}), b.fmt("-Dtest-filter={s}", .{filter}) } else &.{ "test", b.fmt("-Doptimize={s}", .{@tagName(optimize)}) },
    });
    conformance_step.dependOn(conformance);

    // Test support and measuring stay outside the consumer module.
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize });
    tests.root_module.addImport("shakedown", shakedown.module("shakedown"));
    const measurement_options = b.addOptions();
    measurement_options.addOption([]const u8, "commit", "test");
    measurement_options.addOption([]const u8, "cpu", b.graph.host.result.cpu.model.name);
    measurement_options.addOption([]const u8, "os", @tagName(b.graph.host.result.os.tag));
    const measurement_tests = b.addTest(.{
        .name = "measurement-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = p.path("bench/budgets_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "morse", .module = module },
                .{ .name = "shakedown", .module = shakedown.module("shakedown") },
            },
        }),
    });
    measurement_tests.root_module.addOptions("preflight_bench_options", measurement_options);
    test_step.dependOn(&b.addRunArtifact(measurement_tests).step);
    check_step.dependOn(&measurement_tests.step);
    // The build a consumer gets: nothing morse fetches for itself.
    tools.preflight.addConsumerCheck(b, p, .{ .package = "morse", .program = p.path("ci/consumer.zig") });
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        // The release tier fuzzes the parsers' properties and runs the suite
        // under ThreadSanitizer.
        .hardened = .{ .fuzz_step = "test", .tsan_step = "test" },
        // Workloads only; shakedown measures and preflight wires the steps.
        .bench = .{
            .programs = &.{.{ .name = "budgets", .source = "bench/budgets.zig" }},
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
}

/// morse in the mode a benchmark builds in: an imported module keeps its own
/// mode, so a ReleaseFast benchmark over the Debug module would time the
/// Debug module. `b` is the development build.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const p = b.dependency("morse", .{ .target = target, .optimize = optimize }).builder;
    const aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis");
    const morse = b.createModule(.{ .root_source_file = p.path("src/morse.zig"), .target = target, .optimize = optimize });
    morse.addImport("aegis", aegis);
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "morse", .module = morse },
    }) catch @panic("OOM");
}

/// What each case of src/testing/literal_rejected.zig is refused with.
const literal_rejections = [_][]const u8{
    "not a colour: \"mauve\" (UnknownColor)",
    "not a shortcut: \"ctl+c\" (UnknownModifier)",
};

/// Every example, listed rather than globbed: a build graph that scans a
/// directory is not reproducible from the manifest alone.
const example_sources = [_][]const u8{
    "examples/usage.zig",
    "examples/quickstart.zig",
};
