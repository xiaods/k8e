const std = @import("std");
const builtin = @import("builtin");

// This step stays local so loading grpc-lite's build script does not import the
// optional zig-protobuf build package.
//
// Zig 0.17 removed custom build steps (Step.makeFn and friends), so the old
// RunProtocStep became a thin wrapper over std.Build.Step.Run. When the
// optional protoc binary package is not declared in build.zig.zon, the step
// fails at make time with a clear message — the same behavior the old
// make-time getProtocPath lookup had (error.FailedToConvertProtobuf).
/// A protoc invocation backed by zig-protobuf's bootstrapped generator.
pub const RunProtocStep = struct {
    step: *std.Build.Step,

    pub const Options = struct {
        source_files: []const std.Build.LazyPath,
        include_directories: []const std.Build.LazyPath = &.{},
        destination_directory: std.Build.LazyPath,
        generator: ?*std.Build.Step.Compile = null,
        protoc: ?std.Build.LazyPath = null,
        preserve_unknown_fields: bool = false,
    };

    pub fn create(
        owner: *std.Build,
        target: std.Build.ResolvedTarget,
        options: Options,
    ) *RunProtocStep {
        const self = owner.allocator.create(RunProtocStep) catch @panic("OOM");
        const generator = options.generator orelse buildGenerator(owner, target);

        const protoc_path: ?std.Build.LazyPath = options.protoc orelse protocDependencyPath(owner);

        if (protoc_path) |protoc| {
            const run = std.Build.Step.Run.create(owner, "run protoc");
            // argv[0]: the protoc binary (resolved lazily at make time).
            run.addFileArg(protoc);
            run.addPrefixedFileArg("--plugin=protoc-gen-zig=", generator.getEmittedBin());
            if (options.preserve_unknown_fields) {
                run.addPrefixedDirectoryArg("--zig_out=preserve_unknown_fields=true:", options.destination_directory);
            } else {
                run.addPrefixedDirectoryArg("--zig_out=", options.destination_directory);
            }
            for (options.include_directories) |directory| {
                run.addPrefixedDirectoryArg("-I", directory);
            }
            for (options.source_files) |source| {
                run.addFileArg(source);
            }
            run.step.dependOn(&generator.step);
            // Format the generated sources after protoc finishes.
            const fmt = owner.addSystemCommand(&.{ owner.graph.zig_exe, "fmt" });
            fmt.addDirectoryArg(options.destination_directory);
            fmt.step.dependOn(&run.step);
            self.* = .{ .step = &run.step };
        } else {
            const fail = owner.addFail(
                "protoc binary package not declared in build.zig.zon; cannot generate protobuf sources",
            );
            fail.step.dependOn(&generator.step);
            self.* = .{ .step = &fail.step };
        }
        return self;
    }

    pub fn setName(self: *RunProtocStep, name: []const u8) void {
        self.step.name = self.step.owner.graph.dupeString(name);
    }
};

fn buildGenerator(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
) *std.Build.Step.Compile {
    const protobuf = b.addModule("protobuf", .{
        .root_source_file = b.path("src/protobuf.zig"),
    });
    const generator = b.addExecutable(.{
        .name = "protoc-gen-zig",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bootstrapped-generator/main.zig"),
            .target = target,
            .optimize = .Debug,
            .imports = &.{.{ .name = "protobuf", .module = protobuf }},
        }),
    });
    return generator;
}

/// protocDependencyPath resolves the protoc binary from the optional
/// per-platform binary package, or null when it is not declared (the
/// packages are absent from build.zig.zon by default).
fn protocDependencyPath(owner: *std.Build) ?std.Build.LazyPath {
    const name = comptime protocDependencyName();
    for (owner.available_deps) |available| {
        if (std.mem.eql(u8, available[0], name)) {
            const dependency = owner.lazyDependency(name, .{}) orelse return null;
            return dependency.path(if (builtin.os.tag == .windows) "bin/protoc.exe" else "bin/protoc");
        }
    }
    return null;
}

fn protocDependencyName() []const u8 {
    if (builtin.os.tag == .windows) return "protoc-win64";
    const os: []const u8 = switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "osx",
        else => @panic("protoc is unavailable for this host OS"),
    };
    const arch: []const u8 = switch (builtin.cpu.arch) {
        .powerpcle, .powerpc64le => "ppcle",
        .x86_64 => "x86_64",
        .x86 => "x86_32",
        .aarch64, .aarch64_be => "aarch_64",
        .s390x => "s390",
        else => @panic("protoc is unavailable for this host architecture"),
    };
    return std.fmt.comptimePrint("protoc-{s}-{s}", .{ os, arch });
}
