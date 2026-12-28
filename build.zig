const std = @import("std");

/// Every file in `src/guards/`. A test compares this with the directory.
const GUARD_FILES = [_][]const u8{ "guards.zig", "json_depth.zig", "rate_window.zig", "spend_cap.zig", "tool_call.zig" };

/// Where to start reading. `audit-map` prints it, and fails if one is missing.
const ENTRYPOINTS = [_][]const u8{
    "src/root.zig: the `turret` module, for a host",
    "src/main.zig: the `turret` program, which serves the example tools",
    "examples/showcase.zig: the example tools",
    "examples/bench.zig: the measurements in the README",
    "examples/freestanding.zig: the core without an operating system",
    "examples/consumer_smoke/build.zig: a project that depends on this package",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const turret = b.addModule("turret", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const test_step = b.step("test", "Run all tests");
    const stdio_step = b.step("test-mcp", "Run the MCP test against the binary");
    test_step.dependOn(stdio_step);
    const exe = addSuites(b, target, optimize, turret, test_step, stdio_step);

    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Serve the example tools over MCP on stdio").dependOn(&run.step);

    const fast = module(b, "examples/bench.zig", target, .ReleaseFast, rootModule(b, target, .ReleaseFast));
    const bench = b.addExecutable(.{ .name = "bench", .root_module = fast });
    b.step("bench", "Measure latency, gas throughput and snapshot size").dependOn(&b.addRunArtifact(bench).step);

    // The core imports nothing from an operating system. `mcp` does, and is
    // left out because nothing in the example refers to it.
    const wasm = b.addExecutable(.{
        .name = "freestanding",
        .root_module = freestandingModule(b, .{ .cpu_arch = .wasm32, .os_tag = .freestanding }, optimize),
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    const wasm_step = b.step("check-wasm", "Compile the core for wasm32-freestanding");
    wasm_step.dependOn(&wasm.step);

    const native = b.addObject(.{
        .name = "freestanding",
        .root_module = freestandingModule(b, .{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none }, optimize),
    });
    const native_step = b.step("check-freestanding", "Compile the core for x86_64-freestanding-none");
    native_step.dependOn(&native.step);

    const guards_step = b.step("check-guards", "Check that the guards use nothing outside of themselves");
    addLeakControl(b, target, guards_step);
    test_step.dependOn(guards_step);

    // A separate build, so that it sees the package the way a dependent does.
    const consumer = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run", "-j2" });
    consumer.setCwd(b.path("examples/consumer_smoke"));
    consumer.setName("consumer smoke");
    consumer.has_side_effects = true;
    const consumer_step = b.step("test-consumer", "Build and run a project that depends on this package");
    consumer_step.dependOn(&consumer.step);

    const tool = module(b, "tools/audit.zig", b.graph.host, .Debug, null);
    const auditor = b.addExecutable(.{ .name = "audit", .root_module = tool });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "audit tool", .root_module = tool })).step);
    const boundaries_step = b.step("audit-boundaries", "Check that the required files are there, and no private ones");
    boundaries_step.dependOn(&addAuditor(b, auditor, "boundaries").step);
    const map_step = b.step("audit-map", "Print the modules, build steps and entrypoints");

    const audit = b.step("audit", "Run all tests in Debug and ReleaseSafe, and check the boundaries and the freestanding and consumer builds");
    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSafe }) |mode| {
        if (mode == optimize) {
            audit.dependOn(test_step);
        } else {
            _ = addSuites(b, target, mode, rootModule(b, target, mode), audit, audit);
        }
    }
    audit.dependOn(guards_step);
    audit.dependOn(native_step);
    audit.dependOn(wasm_step);
    audit.dependOn(consumer_step);
    audit.dependOn(boundaries_step);

    // Last, so that it knows of every step.
    const map = addAuditor(b, auditor, "map");
    map.addArg(b.fmt("{d}", .{ENTRYPOINTS.len}));
    map.addArgs(&ENTRYPOINTS);
    for (b.top_level_steps.values()) |step| map.addArg(b.fmt("{s}: {s}", .{ step.step.name, step.description }));
    map_step.dependOn(&map.step);
}

/// Runs `tools/audit.zig` on this directory.
fn addAuditor(b: *std.Build, auditor: *std.Build.Step.Compile, command: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(auditor);
    run.addArg(command);
    run.setCwd(b.path("."));
    // It reads files that the cache does not know of.
    run.has_side_effects = true;
    return run;
}

/// Adds every test suite to `test_step`, and the one that drives the real
/// binary over pipes to `stdio_step`. Returns that binary.
fn addSuites(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    turret: *std.Build.Module,
    test_step: *std.Build.Step,
    stdio_step: *std.Build.Step,
) *std.Build.Step.Compile {
    const showcase = module(b, "examples/showcase.zig", target, optimize, turret);
    const exe = b.addExecutable(.{ .name = "turret", .root_module = module(b, "src/main.zig", target, optimize, turret) });
    exe.root_module.addImport("showcase", showcase);

    const suites = [_]*std.Build.Module{
        turret,
        showcase,
        module(b, "tests/language.zig", target, optimize, turret),
        module(b, "tests/sandbox.zig", target, optimize, turret),
        module(b, "tests/snapshot.zig", target, optimize, turret),
        module(b, "tests/fuzz.zig", target, optimize, turret),
        module(b, "tests/guards.zig", target, optimize, turret),
    };
    for (suites) |suite| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = suite })).step);
    }

    const stdio = module(b, "tests/mcp_stdio.zig", target, optimize, turret);
    const options = b.addOptions();
    options.addOptionPath("exe", exe.getEmittedBin());
    stdio.addOptions("options", options);
    stdio_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = stdio })).step);
    return exe;
}

/// Two checks keep the guards free of I/O, clocks and allocation. A gate reads
/// their source and accepts only names on a list. Then they are compiled
/// without an operating system. Each check is itself checked with fixtures.
fn addLeakControl(b: *std.Build, target: std.Build.ResolvedTarget, step: *std.Build.Step) void {
    const tests = b.addRunArtifact(b.addTest(.{ .name = "guards gate", .root_module = gateModule(b, target, "src/guards", &GUARD_FILES) }));
    tests.setCwd(b.path("."));
    // A new file in the directory is not an input that the cache knows of.
    tests.has_side_effects = true;
    step.dependOn(&tests.step);

    const fixtures = "tests/leak_control/fixtures";
    const unlisted = "is not on the list of what may be used from `std`";
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "clean.zig", null },
        .{ "files.zig", "files.zig:6: `Io.Dir` " ++ unlisted },
        .{ "net.zig", "net.zig:6: `Io.net` " ++ unlisted },
        .{ "process.zig", "process.zig:6: `process.getBaseAddress` " ++ unlisted },
        .{ "clock.zig", "clock.zig:7: `Io.Threaded` " ++ unlisted },
        .{ "alias.zig", "alias.zig:4: `std` must be followed by a name from the list" },
        .{ "address.zig", "address.zig:7: `mem.bytesToValue` " ++ unlisted },
        .{ "allocation.zig", "allocation.zig:5: `mem.join` " ++ unlisted },
        .{ "stderr.zig", "stderr.zig:6: `testing.expectEqual` may only be used in a `test` block" },
        .{ "anytype.zig", "anytype.zig:3: `anytype` is not allowed here" },
        .{ "generic.zig", "generic.zig:3: `type` is not allowed here" },
        .{ "volatile.zig", "volatile.zig:3: `volatile` is not allowed here" },
    };
    for (cases) |case| {
        const name, const refusal = case;
        const gate = b.addObject(.{ .name = b.fmt("gate {s}", .{name}), .root_module = gateModule(b, target, fixtures, &.{name}) });
        if (refusal) |message| gate.expect_errors = .{ .contains = message };
        step.dependOn(&gate.step);
    }

    const queries = [_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none },
        .{ .cpu_arch = .wasm32, .os_tag = .freestanding },
    };
    for (queries) |query| {
        const bare = b.resolveTargetQuery(query);
        step.dependOn(&bareGuards(b, bare, "src/guards/guards.zig").step);
        step.dependOn(&bareGuards(b, bare, fixtures ++ "/clean.zig").step);
        const clock = bareGuards(b, bare, fixtures ++ "/clock.zig");
        // The first thing that `std.Io.Threaded` misses on such a target.
        clock.expect_errors = .{ .contains = "has no member named 'getrandom'" };
        step.dependOn(&clock.step);
    }
}

fn gateModule(b: *std.Build, target: std.Build.ResolvedTarget, directory: []const u8, files: []const []const u8) *std.Build.Module {
    const gate = module(b, "tests/leak_control/gate.zig", target, .Debug, null);
    const options = b.addOptions();
    options.addOption([]const u8, "directory", directory);
    options.addOption([]const []const u8, "files", files);
    gate.addOptions("options", options);
    // Lets the gate embed them, although they are outside of its directory.
    for (files) |name| gate.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("{s}/{s}", .{ directory, name })) });
    return gate;
}

fn bareGuards(b: *std.Build, target: std.Build.ResolvedTarget, path: []const u8) *std.Build.Step.Compile {
    const root = module(b, "tests/leak_control/freestanding.zig", target, .Debug, null);
    root.addImport("guards", module(b, path, target, .Debug, null));
    return b.addObject(.{ .name = "bare guards", .root_module = root });
}

fn rootModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return module(b, "src/root.zig", target, optimize, null);
}

fn freestandingModule(b: *std.Build, query: std.Target.Query, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const target = b.resolveTargetQuery(query);
    return module(b, "examples/freestanding.zig", target, optimize, rootModule(b, target, optimize));
}

fn module(
    b: *std.Build,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    turret: ?*std.Build.Module,
) *std.Build.Module {
    const m = b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize });
    if (turret) |dependency| m.addImport("turret", dependency);
    return m;
}
