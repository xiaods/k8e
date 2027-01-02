const std = @import("std");

pub fn build(b: *std.Build) void {
    const targets = [_][]const u8{
        "x86_64-linux-musl",
        "aarch64-linux-musl",
    };

    const core_step = b.step("sandboxcore", "Build k8e-sandbox core service");

    for (targets) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch unreachable;
        const target = b.resolveTargetQuery(query);
        const mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            // runtime.zig drives the sandbox through libc (std.c): the
            // repo's Zig 0.17.1 std reworked std.fs (no cwd/portable
            // recursive delete), so libc is the stable surface; the exe
            // reaches it via api.zig.
            .link_libc = true,
        });
        const exe = b.addExecutable(.{
            .name = b.fmt("k8e-sandbox-{s}", .{triple}),
            .root_module = mod,
        });
        const install = b.addInstallArtifact(exe, .{
            .dest_dir = .{ .override = .{ .custom = "../../bin" } },
        });
        core_step.dependOn(&install.step);
    }

    // A native build of the same core service (macOS/Linux hosts): the
    // cluster-mode gate runs it against a fake API server without
    // needing a Linux musl toolchain — sandboxcore is cross-platform,
    // only runsc (the standalone driver) is Linux-only.
    const native_core_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{}),
        .optimize = .ReleaseSafe,
        .link_libc = true,
    });
    const native_core = b.addExecutable(.{
        .name = "k8e-sandbox-native",
        .root_module = native_core_mod,
    });
    const native_install = b.addInstallArtifact(native_core, .{
        .dest_dir = .{ .override = .{ .custom = "../../bin" } },
    });
    b.step("sandboxcore-native", "Build a native k8e-sandbox core service").dependOn(&native_install.step);

    b.default_step = core_step;

    // Tests (native target only)
    const test_step = b.step("test", "Run unit tests");
    const native = b.standardTargetOptions(.{});

    const state_mod = b.createModule(.{ .root_source_file = b.path("src/state_test.zig"), .target = native, .link_libc = true });
    const state_tests = b.addTest(.{ .root_module = state_mod });
    test_step.dependOn(&b.addRunArtifact(state_tests).step);

    const api_mod = b.createModule(.{ .root_source_file = b.path("src/api_test.zig"), .target = native, .link_libc = true });
    const api_tests = b.addTest(.{ .root_module = api_mod });
    test_step.dependOn(&b.addRunArtifact(api_tests).step);

    const httpio_mod = b.createModule(.{ .root_source_file = b.path("src/httpio_test.zig"), .target = native, .link_libc = true });
    const httpio_tests = b.addTest(.{ .root_module = httpio_mod });
    test_step.dependOn(&b.addRunArtifact(httpio_tests).step);

    // Standalone Worker runtime (runsc driver, KIP-35 Phase 1)
    const runtime_mod = b.createModule(.{ .root_source_file = b.path("src/runtime_test.zig"), .target = native, .link_libc = true });
    // Worker reconciliation (Actor store vs runsc list, KIP-35 Phase 1)
    const reconcile_mod = b.createModule(.{ .root_source_file = b.path("src/reconcile_test.zig"), .target = native, .link_libc = true });
    const reconcile_tests = b.addTest(.{ .root_module = reconcile_mod });
    test_step.dependOn(&b.addRunArtifact(reconcile_tests).step);

    // Sandbox image staging (OCI rootfs unpack, KIP-35 Phase 1)
    const images_mod = b.createModule(.{ .root_source_file = b.path("src/images_test.zig"), .target = native, .link_libc = true });
    const images_tests = b.addTest(.{ .root_module = images_mod });
    test_step.dependOn(&b.addRunArtifact(images_tests).step);

    // Warm pool (KIP-25 semantics on the Actor store, KIP-35 Phase 1)
    const warm_pool_mod = b.createModule(.{ .root_source_file = b.path("src/warm_pool_test.zig"), .target = native, .link_libc = true });
    const warm_pool_tests = b.addTest(.{ .root_module = warm_pool_mod });
    test_step.dependOn(&b.addRunArtifact(warm_pool_tests).step);
    const runtime_tests = b.addTest(.{ .root_module = runtime_mod });
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);

    // OCI Distribution registry pull client (image streaming MVP,
    // roadmap Phase 1)
    const registry_mod = b.createModule(.{ .root_source_file = b.path("src/registry_test.zig"), .target = native, .link_libc = true });
    const registry_tests = b.addTest(.{ .root_module = registry_mod });
    test_step.dependOn(&b.addRunArtifact(registry_tests).step);

    // Kubernetes API client for cluster mode (KIP-35 D4)
    const kube_mod = b.createModule(.{ .root_source_file = b.path("src/kube_test.zig"), .target = native, .link_libc = true });
    const kube_tests = b.addTest(.{ .root_module = kube_mod });
    test_step.dependOn(&b.addRunArtifact(kube_tests).step);

    // Cluster-mode node takeover (KIP-35 Phase 2 / Cluster GA)
    const takeover_mod = b.createModule(.{ .root_source_file = b.path("src/node_takeover_test.zig"), .target = native, .link_libc = true });
    const takeover_tests = b.addTest(.{ .root_module = takeover_mod });
    test_step.dependOn(&b.addRunArtifact(takeover_tests).step);

    // Leader election + maintenance loop (Cluster GA)
    const leader_mod = b.createModule(.{ .root_source_file = b.path("src/leader_test.zig"), .target = native, .link_libc = true });
    const leader_tests = b.addTest(.{ .root_module = leader_mod });
    test_step.dependOn(&b.addRunArtifact(leader_tests).step);

    // Cluster-mode Worker backend (KIP-35 D4)
    const cluster_mod = b.createModule(.{ .root_source_file = b.path("src/cluster_runtime_test.zig"), .target = native, .link_libc = true });
    const cluster_tests = b.addTest(.{ .root_module = cluster_mod });
    test_step.dependOn(&b.addRunArtifact(cluster_tests).step);

    // Control-plane stress benchmark (roadmap pillar 3, Phase 0): run with
    // `zig build stress`. ReleaseFast — the numbers are the JSON-state
    // baseline the dedicated control plane is measured against.
    const stress_step = b.step("stress", "Run the control-plane stress benchmark");
    const stress_mod = b.createModule(.{
        .root_source_file = b.path("src/stress.zig"),
        .target = native,
        .optimize = .ReleaseFast,
        .link_libc = true,
    });
    const stress_exe = b.addExecutable(.{ .name = "controlplane-stress", .root_module = stress_mod });
    stress_step.dependOn(&b.addRunArtifact(stress_exe).step);
    // Compile-check the benchmark in the test step: it otherwise only
    // builds on manual `zig build stress` runs, which is how a syntax
    // error in the array-repeat initializer shipped unnoticed.
    test_step.dependOn(&stress_exe.step);
}
