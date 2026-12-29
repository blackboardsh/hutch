const std = @import("std");

comptime {
    if (!@hasDecl(std.crypto.Certificate, "compromised_spki_policy_version") or
        std.crypto.Certificate.compromised_spki_policy_version < 20261021 or
        !@hasDecl(std.crypto.tls.Client, "compromised_spki_policy_version") or
        std.crypto.tls.Client.compromised_spki_policy_version < 20261021 or
        (std.crypto.Certificate.Chain != void and
            (!@hasDecl(std.crypto.Certificate.Chain, "compromised_spki_policy_version") or
                std.crypto.Certificate.Chain.compromised_spki_policy_version < 20261021)))
        @compileError("Hutch requires its native TLS security policy; run bash scripts/setup.sh and use vendors/zig/zig");
}

pub fn build(b: *std.Build) void {
    // Release artifacts must run on baseline hardware. Keep the default
    // conservative as a second line of defense behind the release command's
    // explicit -Dcpu=baseline argument.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_model = .baseline },
    });
    const optimize = b.standardOptimizeOption(.{});
    const windows_arm64 = target.result.os.tag == .windows and target.result.cpu.arch == .aarch64;
    // Retain the Zig 0.16 ARM64 TLS workaround through 0.17 canary validation:
    // optimized code keeps debug information; PDBs are not release payloads.
    const strip: ?bool = if (windows_arm64) false else null;

    const launcher = b.addExecutable(.{
        .name = "hutch",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/launcher.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
    });
    // Zig 0.16's optimized, libc-free ARM64 Windows startup crashes while
    // initializing its allocator. Use the C runtime, as the engine does.
    launcher.root_module.link_libc = windows_arm64;
    const engine = b.addExecutable(.{
        .name = "hutch-engine",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
        }),
    });
    engine.root_module.link_libc = true;
    b.installArtifact(launcher);
    b.installArtifact(engine);

    const run_cmd = b.addRunArtifact(launcher);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Build and run Hutch");
    run_step.dependOn(&run_cmd.step);

    const engine_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const launcher_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/launcher.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    launcher_tests.root_module.link_libc = windows_arm64;
    const windows_icon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/windows_icon.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const windows_architecture_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/windows_architecture.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = windows_arm64,
        }),
    });
    const windows_signing_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/windows_signing.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    // `hutch status` reads the whole store layout, so it is rooted as its own
    // test binary: tests in a file that is only imported by the engine root
    // are not part of the engine test artifact.
    const status_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/status_cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    status_tests.root_module.link_libc = true;
    const electrobun_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/electrobun.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    electrobun_tests.root_module.link_libc = true;
    const electrobun_template_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/electrobun_templates.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    engine_tests.root_module.link_libc = true;

    const cache_tests = b.addTest(.{
        .name = "hutch-package-cache-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/package_manager_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = &.{"locked cache"},
    });
    cache_tests.root_module.link_libc = true;
    const run_cache_tests = b.addRunArtifact(cache_tests);
    const cache_test_step = b.step("test:package-cache", "Test locked package-cache replacement");
    cache_test_step.dependOn(&run_cache_tests.step);

    // Root patch application tests directly so file creation and mode changes
    // also run in the Windows release test job.
    const patch_tests = b.addTest(.{
        .name = "hutch-package-patch-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/package_manager/package_manager_patch.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_patch_tests = b.addRunArtifact(patch_tests);

    const routing_tests = b.addTest(.{
        .name = "hutch-command-path-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{"command path probes"},
    });
    const local_runtime_tests = b.addTest(.{
        .name = "hutch-local-runtime-tests",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/electrobun.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{"bundled Cottontail"},
    });
    const dev_runtime_test_step = b.step("test:dev-runtime", "Test development runtime overrides and command path routing");
    dev_runtime_test_step.dependOn(&b.addRunArtifact(routing_tests).step);
    dev_runtime_test_step.dependOn(&b.addRunArtifact(local_runtime_tests).step);

    const hostname_connect_regression_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/hostname-connect-regression.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    hostname_connect_regression_tests.root_module.link_libc = true;

    const zig_stdlib_regression_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zig_stdlib_regression.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
        }),
    });
    if (target.result.os.tag == .linux) {
        zig_stdlib_regression_tests.root_module.addCSourceFile(.{
            .file = b.path("tests/termios-abi.c"),
            .flags = &.{},
        });
    }

    const run_engine_tests = b.addRunArtifact(engine_tests);
    const run_launcher_tests = b.addRunArtifact(launcher_tests);
    const run_windows_icon_tests = b.addRunArtifact(windows_icon_tests);
    const run_status_tests = b.addRunArtifact(status_tests);
    const run_electrobun_tests = b.addRunArtifact(electrobun_tests);
    const run_electrobun_template_tests = b.addRunArtifact(electrobun_template_tests);
    const run_hostname_connect_regression_tests = b.addRunArtifact(hostname_connect_regression_tests);

    const runtime_command_fixture = b.addExecutable(.{
        .name = "hutch-runtime-command-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/runtime-command-fixture.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    runtime_command_fixture.root_module.link_libc = windows_arm64;
    const runtime_command_regression = b.addExecutable(.{
        .name = "hutch-runtime-command-regression",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/runtime-command-regression.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    runtime_command_regression.root_module.link_libc = windows_arm64;
    const run_runtime_command_regression = b.addRunArtifact(runtime_command_regression);
    run_runtime_command_regression.addArtifactArg2(launcher, .{ .make_absolute = true });
    run_runtime_command_regression.addArtifactArg2(engine, .{ .make_absolute = true });
    run_runtime_command_regression.addArtifactArg2(runtime_command_fixture, .{ .make_absolute = true });
    const runtime_command_test_step = b.step("test:commands", "Test real launcher and engine command routing");
    runtime_command_test_step.dependOn(&run_runtime_command_regression.step);

    const test_step = b.step("test", "Run tests");
    // Exercise the Windows staging algorithm on every host without fetching a toolchain.
    const rust_install_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/toolchain_store.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = &.{"Windows Rust install"},
    });
    const run_rust_install_tests = b.addRunArtifact(rust_install_tests);
    test_step.dependOn(&run_rust_install_tests.step);
    b.step("test:rust-install", "Test staging Rust components on Windows").dependOn(&run_rust_install_tests.step);
    const electrobun_config_test_step = b.step("test:electrobun-config", "Test Electrobun build metadata and managed/static update compatibility");
    electrobun_config_test_step.dependOn(&run_electrobun_tests.step);
    const run_windows_signing_tests = b.addRunArtifact(windows_signing_tests);
    const windows_signing_test_step = b.step("test:windows-signing", "Test Windows release signing configuration and targets");
    windows_signing_test_step.dependOn(&run_windows_signing_tests.step);
    electrobun_config_test_step.dependOn(&run_windows_signing_tests.step);
    const managed_test_step = b.step("test:managed-deploys", "Test native release inventory and bounded upload requests");
    for ([_][]const u8{ "src/electrobun_managed_inventory.zig", "src/electrobun_managed_timeout.zig" }) |source| {
        const managed_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run_managed_tests = b.addRunArtifact(managed_tests);
        managed_test_step.dependOn(&run_managed_tests.step);
        test_step.dependOn(&run_managed_tests.step);
    }
    test_step.dependOn(&run_engine_tests.step);
    test_step.dependOn(&run_cache_tests.step);
    test_step.dependOn(&run_patch_tests.step);
    test_step.dependOn(&run_launcher_tests.step);
    test_step.dependOn(&run_windows_icon_tests.step);
    test_step.dependOn(&run_windows_signing_tests.step);
    test_step.dependOn(&b.addRunArtifact(windows_architecture_tests).step);
    test_step.dependOn(&run_status_tests.step);
    test_step.dependOn(&run_electrobun_tests.step);
    test_step.dependOn(&run_electrobun_template_tests.step);
    test_step.dependOn(&run_hostname_connect_regression_tests.step);
    test_step.dependOn(&b.addRunArtifact(zig_stdlib_regression_tests).step);
    test_step.dependOn(&run_runtime_command_regression.step);
}
