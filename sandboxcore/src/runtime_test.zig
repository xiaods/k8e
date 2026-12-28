//! Tests for the standalone Worker runtime (runtime.zig).
//!
//! The tests never touch a real gVisor: they drive a fake `runsc` shell
//! script the runtime invokes like the real binary (argv recorded to a
//! log, exit code scriptable). That proves the exact runsc command
//! surface Spike A/C verified — create/start/checkpoint/restore/kill/
//! delete/exec — plus the bundle skeleton and id validation, on any
//! POSIX host.

const std = @import("std");
const builtin = @import("builtin");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
const runtime = @import("runtime.zig");
const fixtures = @import("test_fixtures.zig");

const allocator = std.testing.allocator;
const Fake = fixtures.Fake;
const ioForTests = fixtures.ioForTests;
const testBase = fixtures.testBase;

test "start invokes runsc create and start in the bundle directory" {
    const base = try testBase(allocator, "start");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000001", "/opt/k8e-sandbox/images/default");
    try rt.start("ac-000001");

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqualSlices(u8, "create ac-000001", calls[0]);
    try std.testing.expectEqualSlices(u8, "start ac-000001", calls[1]);

    // The bundle skeleton exists with the config the create needed.
    const config_path = try std.fmt.allocPrint(allocator, "{s}/ac-000001/bundle/config.json", .{sb_root});
    defer allocator.free(config_path);
    const config = try fixtures.readFile(allocator, config_path, 8192);
    defer allocator.free(config);
    try std.testing.expect(std.mem.indexOf(u8, config, "ociVersion") != null);
    try std.testing.expect(std.mem.indexOf(u8, config, "/usr/local/bin/sandboxd") != null);
}

test "createBundle embeds the workbench token in the process env" {
    const base = try testBase(allocator, "wbenv");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();

    const env_name = "K8E_SANDBOX_WORKBENCH_TOKEN";
    const saved = std.c.getenv(env_name);
    // NUL-terminated copy of the predecessor value: the restore below must
    // pass setenv a stable C string, not the bytes of a frame-local optional.
    var saved_copy: ?[:0]u8 = null;
    if (saved) |sv| saved_copy = try allocator.dupeSentinel(u8, std.mem.sliceTo(sv, 0), 0);
    // Declared before the restore defer so the copy frees after its last use.
    defer if (saved_copy) |sc| allocator.free(sc);
    _ = setenv(env_name, "{{SECRET_p0vteyjn}}", 1);
    defer {
        if (saved_copy) |sc| {
            _ = setenv(env_name, sc.ptr, 1);
        } else {
            _ = unsetenv(env_name);
        }
    }

    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000001", "/opt/k8e-sandbox/images/default");
    const config_path = try std.fmt.allocPrint(allocator, "{s}/ac-000001/bundle/config.json", .{sb_root});
    defer allocator.free(config_path);
    const config = try fixtures.readFile(allocator, config_path, 8192);
    defer allocator.free(config);
    // The token rides the OCI process env — sandboxd's /proc scan finds
    // it and forwards it to the workbench; the image config carries no
    // credential at all.
    try std.testing.expect(std.mem.indexOf(u8, config, "\"env\":[\"LOOPX_WORKBENCH_TOKEN={{SECRET_p0vteyjn}}\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, config, "\"HOME=/home/node\"") != null);
    // The config carries the credential: owner-only mode, never world-readable.
    try std.testing.expectEqual(@as(u32, 0o600), (try configMode(config_path)) & 0o777);
}

/// The permission bits of `path`. std.c.Stat/fstat are void on Linux (see
/// images.zig isRegularFile): Linux goes through the statx syscall, other
/// targets through libc fstat.
fn configMode(path: []const u8) !u32 {
    var p_buf: [512]u8 = undefined;
    const p_c = runtime.cstr(&p_buf, path) orelse return error.BundleWriteFailed;
    if (builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(std.c.AT.FDCWD, p_c, 0, .{ .MODE = true }, &stx);
        if (rc != 0) return error.BundleWriteFailed;
        return @intCast(stx.mode);
    }
    const ffd = std.c.open(p_c, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (ffd < 0) return error.BundleWriteFailed;
    defer _ = std.c.close(@intCast(ffd));
    var st: std.c.Stat = undefined;
    if (std.c.fstat(@intCast(ffd), &st) != 0) return error.BundleWriteFailed;
    return @intCast(st.mode);
}

test "createBundle forces 0o600 on an existing config.json" {
    const base = try testBase(allocator, "wbenv-existing");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();

    // The token env is process-global: set it before init, restore after —
    // an allocated NUL-terminated copy of the inherited token, so a
    // predecessor of any length restores exactly (the bundle test's shape).
    const env_name = "K8E_SANDBOX_WORKBENCH_TOKEN";
    const saved = std.c.getenv(env_name);
    var saved_copy: ?[:0]u8 = null;
    if (saved) |sv| saved_copy = try allocator.dupeSentinel(u8, std.mem.sliceTo(sv, 0), 0);
    defer if (saved_copy) |sc| allocator.free(sc);
    _ = setenv(env_name, "test-workbench-token-0123456789", 1);
    defer {
        if (saved_copy) |sc| {
            _ = setenv(env_name, sc.ptr, 1);
        } else {
            _ = unsetenv(env_name);
        }
    }

    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000001", "/opt/k8e-sandbox/images/default");
    const config_path = try std.fmt.allocPrint(allocator, "{s}/ac-000001/bundle/config.json", .{sb_root});
    defer allocator.free(config_path);
    // Simulate a bundle left by the pre-fix build (open mode 0o644, which
    // open only applies at creation): rewrite must tighten it before the
    // token lands, not just on freshly created files.
    var p_buf: [512]u8 = undefined;
    const p_c = runtime.cstr(&p_buf, config_path) orelse return error.BundleWriteFailed;
    _ = std.c.chmod(p_c, @as(std.c.mode_t, 0o644));
    try rt.createBundle("ac-000001", "/opt/k8e-sandbox/images/default");
    try std.testing.expectEqual(@as(u32, 0o600), (try configMode(config_path)) & 0o777);
}

test "checkpoint passes the image path" {
    const base = try testBase(allocator, "checkpoint");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.checkpoint("ac-000042");

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    const expected = try std.fmt.allocPrint(allocator, "checkpoint -image-path={s}/ac-000042/checkpoint ac-000042", .{sb_root});
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, calls[0]);
}

test "restore reuses the Actor id after a checkpoint" {
    const base = try testBase(allocator, "restore");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    // restore re-runs from the schedule-time bundle directory.
    try rt.createBundle("ac-000007", "/opt/k8e-sandbox/images/default");
    try rt.restore("ac-000007");

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    // The stopped container is cleared first (tolerant), then the restore
    // into the Actor's own id from its checkpoint image.
    try std.testing.expectEqualSlices(u8, "delete --force ac-000007", calls[0]);
    const expected = try std.fmt.allocPrint(allocator, "restore -detach -image-path={s}/ac-000007/checkpoint -bundle={s}/ac-000007/bundle ac-000007", .{ sb_root, sb_root });
    defer allocator.free(expected);
    try std.testing.expectEqualSlices(u8, expected, calls[1]);
}

test "exec captures stdout and exit code" {
    const base = try testBase(allocator, "exec");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    var result = try rt.exec("ac-000009", &.{ "/bin/echo", "hello" });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 0), result.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, result.stdout, "fake-stdout") != null);
    // The invocation log records how the subprocess ended (exited with a
    // code), not a failure kind.
    try std.testing.expectEqual(@as(usize, 1), rt.calls.items.len);
    try std.testing.expectEqual(runtime.Call.Result{ .exited = 0 }, rt.calls.items[0].result);

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqualSlices(u8, "exec ac-000009 /bin/echo hello", calls[0]);
}

test "nonzero runsc exit surfaces as RunscFailed" {
    const base = try testBase(allocator, "failure");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    try fake.setExitCode(3);

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000010", "/opt/k8e-sandbox/images/default");
    try std.testing.expectError(error.RunscFailed, rt.start("ac-000010"));
    // The invocation is still recorded for diagnostics.
    try std.testing.expect(rt.calls.items.len == 1);

    // stop() stays tolerant of a failing runsc (kill and delete both
    // fail here) — Actor deletion must not wedge on a broken sandbox.
    fake.clearExitCode();
    try fake.setExitCode(5);
    // With every invocation failing, `runsc list` cannot confirm the
    // container is gone: stop fails closed (RunscFailed) rather than
    // answering .gone on missing evidence — no record is dropped.
    try std.testing.expectError(error.RunscFailed, rt.stop("ac-000010"));

    try std.testing.expect(rt.calls.items.len >= 2);
}

test "start failure deletes the created container" {
    const base = try testBase(allocator, "start-compensate");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000011", "/opt/k8e-sandbox/images/default");
    // create succeeds, start fails: the created container is deleted so
    // no runtime resource outlives its Actor, and the caller sees the
    // original start error.
    try fake.failOn("start");
    try std.testing.expectError(error.RunscFailed, rt.start("ac-000011"));

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 3), calls.len);
    try std.testing.expectEqualSlices(u8, "create ac-000011", calls[0]);
    try std.testing.expectEqualSlices(u8, "start ac-000011", calls[1]);
    try std.testing.expectEqualSlices(u8, "delete ac-000011", calls[2]);
}

test "stop answers gone when runsc list confirms and drops sandbox files" {
    const base = try testBase(allocator, "stop-gone");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000012", "/opt/k8e-sandbox/images/default");
    const dir = try rt.sandboxDir("ac-000012");
    defer allocator.free(dir);
    // No `containers` marker: runsc list prints nothing, so kill +
    // delete are confirmed gone and the Actor-owned files are removed.
    try std.testing.expectEqual(runtime.StopOutcome.gone, try rt.stop("ac-000012"));

    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expectEqualSlices(u8, "kill ac-000012", calls[0]);
    try std.testing.expectEqualSlices(u8, "delete ac-000012", calls[1]);
    try std.testing.expectEqualSlices(u8, "list", calls[2]);

    var buf: [512]u8 = undefined;
    const dir_c = runtime.cstr(&buf, dir) orelse return error.BundleWriteFailed;
    try std.testing.expect(std.c.access(dir_c, 0) != 0);
}

test "stop answers present when the container still lists" {
    const base = try testBase(allocator, "stop-present");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000013", "/opt/k8e-sandbox/images/default");
    const dir = try rt.sandboxDir("ac-000013");
    defer allocator.free(dir);
    try fake.setContainers("ac-000013 4321 RUNNING\n");
    // kill fails (the sandbox refuses to die — the case that motivated
    // fail-closed deletion): the container still shows in runsc list, so
    // the record-keeping caller must keep the Actor. stop answers
    // .present and leaves the Actor-owned files in place.
    try fake.failOn("kill");
    try std.testing.expectEqual(runtime.StopOutcome.present, try rt.stop("ac-000013"));

    var buf: [512]u8 = undefined;
    const dir_c = runtime.cstr(&buf, dir) orelse return error.BundleWriteFailed;
    try std.testing.expect(std.c.access(dir_c, 0) == 0);
}

test "listSandboxes skips the runsc list header row" {
    const base = try testBase(allocator, "list-header");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    // Real runsc list output opens with an "ID PID STATUS" header;
    // only the container row may come back.
    try fake.setContainers("ID PID STATUS\nac-000015 4321 running\n");
    const containers = try rt.listSandboxes();
    defer rt.freeContainers(containers);
    try std.testing.expectEqual(@as(usize, 1), containers.len);
    try std.testing.expectEqualStrings("ac-000015", containers[0].id);
    try std.testing.expectEqualStrings("running", containers[0].state);
}

test "listSandboxesAlloc honors the caller's allocator" {
    const base = try testBase(allocator, "list-caller-alloc");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, fake.script, 10_000_000_000);
    defer rt.deinit();

    try fake.setContainers("ac-000016 4321 running\nac-000017 4322 stopped\n");
    // A caller allocator distinct from the Runtime's: every row byte —
    // the backing array and both strings — must come from it (the
    // Backend vtable's inventory contract), and the release must use
    // the same one. Mixing allocators here is allocation mismatch (UB),
    // which the testing allocator catches as an invalid free/resize.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rows = try rt.listSandboxesAlloc(arena.allocator());
    defer runtime.Runtime.freeContainersAlloc(arena.allocator(), rows);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqualStrings("ac-000016", rows[0].id);
    try std.testing.expectEqualStrings("running", rows[0].state);
    try std.testing.expectEqualStrings("ac-000017", rows[1].id);
    try std.testing.expectEqualStrings("stopped", rows[1].state);
}

test "spawn failure is recorded with its own kind, not an exit code" {
    const base = try testBase(allocator, "spawn-failed");
    defer allocator.free(base);
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    // No binary at this path: the spawn itself fails.
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, "/nonexistent/k8e-runsc", 10_000_000_000);
    defer rt.deinit();

    try rt.createBundle("ac-000014", "/opt/k8e-sandbox/images/default");
    try std.testing.expectError(error.RunscMissing, rt.start("ac-000014"));
    // The invocation log records what actually happened: the subprocess
    // never exited, so it has no exit code.
    try std.testing.expectEqual(@as(usize, 1), rt.calls.items.len);
    try std.testing.expectEqual(runtime.Call.Result.spawn_failed, rt.calls.items[0].result);
}

test "mkdirp fails when a path component is a regular file" {
    const base = try testBase(allocator, "mkdirp-fail");
    defer allocator.free(base);
    try runtime.mkdirp(base);
    // A regular file on the path: mkdirp must fail at that component
    // rather than returning success and breaking inside createBundle.
    const file = try std.fmt.allocPrint(allocator, "{s}/regular-file", .{base});
    defer allocator.free(file);
    try fixtures.writeFile(file, "x");
    const below = try std.fmt.allocPrint(allocator, "{s}/regular-file/sub", .{base});
    defer allocator.free(below);
    try std.testing.expectError(error.BundleWriteFailed, runtime.mkdirp(below));
}

test "removeTree leaves an un-unlinkable rootfs symlink in place, never follows it" {
    // The data-destruction case: a rootfs symlink whose unlink fails
    // (read-only Actor directory) must be left in place and reported
    // incomplete — opendir follows symlinks, so descending it would
    // unlink the staged image's files outside the sandbox root. root
    // bypasses filesystem permissions, so the gate is not exercisable
    // there.
    if (std.c.geteuid() == 0) return;

    const base = try testBase(allocator, "symlink-nofollow");
    defer allocator.free(base);
    try runtime.mkdirp(base);

    // The staged image, OUTSIDE the Actor-owned directory, with a file.
    const image = try std.fmt.allocPrint(allocator, "{s}/image", .{base});
    defer allocator.free(image);
    try runtime.mkdirp(image);
    const image_file = try std.fmt.allocPrint(allocator, "{s}/image-file", .{image});
    defer allocator.free(image_file);
    try fixtures.writeFile(image_file, "image-content");

    // <sandbox_root>/<id>: the Actor-owned directory; createBundle puts
    // a rootfs symlink into the image inside it.
    const sb_root = try std.fmt.allocPrint(allocator, "{s}/sandboxes", .{base});
    defer allocator.free(sb_root);
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), sb_root, "/nonexistent-runsc", 1_000_000_000);
    defer rt.deinit();
    try rt.createBundle("ac-000015", image);
    const actor_dir = try rt.sandboxDir("ac-000015");
    defer allocator.free(actor_dir);

    // Read-only Actor directory: unlink of the rootfs symlink fails.
    var dbuf: [512]u8 = undefined;
    const dir_c = runtime.cstr(&dbuf, actor_dir) orelse return error.BundleWriteFailed;
    if (std.c.chmod(dir_c, @as(u16, 0o555)) != 0) return;
    defer _ = std.c.chmod(dir_c, @as(u16, 0o755));

    // Cleanup stops at the un-unlinkable symlink: the Actor directory
    // and the image file all remain — incomplete cleanup, honestly
    // reported — and the image was never traversed.
    rt.removeSandboxFiles("ac-000015");
    try std.testing.expect(std.c.access(dir_c, 0) == 0);
    const intact = try fixtures.readFile(allocator, image_file, 64);
    defer allocator.free(intact);
    try std.testing.expectEqualSlices(u8, "image-content", intact);

    // Writable again: the symlink unlinks as a link and the whole
    // Actor directory cleans up. The image file is untouched in both
    // passes.
    _ = std.c.chmod(dir_c, @as(u16, 0o755));
    rt.removeSandboxFiles("ac-000015");
    try std.testing.expect(std.c.access(dir_c, 0) != 0);
    const intact2 = try fixtures.readFile(allocator, image_file, 64);
    defer allocator.free(intact2);
    try std.testing.expectEqualSlices(u8, "image-content", intact2);
}

test "explicit override wins for the runsc binary" {
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), "/tmp/k8e-rt-override", "/opt/bin/runsc-custom", 1_000_000_000);
    defer rt.deinit();
    try std.testing.expectEqualSlices(u8, "/opt/bin/runsc-custom", rt.runsc);
}

test "sandbox ids must be filesystem- and runsc-safe" {
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), "/tmp/k8e-rt-ids", "runsc", 1_000_000_000);
    defer rt.deinit();
    try std.testing.expectError(error.InvalidSandboxId, rt.sandboxDir(""));
    try std.testing.expectError(error.InvalidSandboxId, rt.sandboxDir("ac 1"));
    try std.testing.expectError(error.InvalidSandboxId, rt.sandboxDir("ac/1"));
    // The store's own format is accepted.
    const ok = try rt.sandboxDir("ac-000001");
    defer allocator.free(ok);
    try std.testing.expectEqualSlices(u8, "/tmp/k8e-rt-ids/ac-000001", ok);
}

test "workbenchRequest splits curl's status suffix from the body" {
    const base = try testBase(allocator, "workbench");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    // The fake prints fake-stdout for exec; append a curl-style output:
    // body, newline, 3-digit status (curl -w '\n%{http_code}').
    try fake.setContainers("ac-000001 4321 running\n");
    const wb = try rt.workbenchRequest("ac-000001", "GET", "/", "");
    defer wb.deinit(allocator);
    // The fake's stdout is "fake-stdout\n" — no 3-digit suffix, so the
    // status stays the transport default and the body passes through.
    try std.testing.expectEqualStrings("502 Bad Gateway", wb.status);
    try std.testing.expect(std.mem.indexOf(u8, wb.body, "fake-stdout") != null);

    // The argv shape: exec id curl ... http://127.0.0.1:8796/
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    try std.testing.expect(std.mem.indexOf(u8, calls[0], "exec ac-000001 /usr/bin/curl") != null);
    // The write-out arg carries a real newline, so the fake's log line
    // for this call is split: the URL lands on a later fragment.
    var saw_url = false;
    for (calls) |line| {
        if (std.mem.indexOf(u8, line, "http://127.0.0.1:8796/") != null) saw_url = true;
    }
    try std.testing.expect(saw_url);
    // The recorded call history redacts the request target.
    try std.testing.expect(rt.calls.items.len >= 1);
    for (rt.calls.items[0].argv) |arg| {
        try std.testing.expect(std.mem.indexOf(u8, arg, "8796") == null);
    }
}

test "workbenchRequest preserves upstream status, content type, and body newline" {
    const base = try testBase(allocator, "workbench-status");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    // Empty 204 body: only the separator newline precedes the suffix.
    try fake.setExecStdout("\n204 text/plain");
    const empty = try rt.workbenchRequest("ac-000001", "GET", "/", "");
    defer empty.deinit(allocator);
    try std.testing.expectEqualStrings("204 No Content", empty.status);
    try std.testing.expectEqualStrings("", empty.body);
    try std.testing.expectEqualStrings("text/plain", empty.content_type);

    // A body ending in its own newline keeps it; 401 is preserved.
    try fake.setExecStdout("denied\n\n401 text/html; charset=utf-8");
    const denied = try rt.workbenchRequest("ac-000001", "POST", "/x?a=1", "secret-body");
    defer denied.deinit(allocator);
    try std.testing.expectEqualStrings("401 Unauthorized", denied.status);
    try std.testing.expectEqualStrings("denied\n", denied.body);
    try std.testing.expectEqualStrings("text/html; charset=utf-8", denied.content_type);

    // Neither the query nor the body reaches the recorded history.
    for (rt.calls.items) |call| {
        for (call.argv) |arg| {
            try std.testing.expect(std.mem.indexOf(u8, arg, "secret-body") == null);
            try std.testing.expect(std.mem.indexOf(u8, arg, "?a=1") == null);
        }
    }
}

test "workbenchRequest treats a nonzero curl exit as transport failure" {
    const base = try testBase(allocator, "workbench-exit");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    // Partial body with a success-looking suffix, but curl exits 7
    // (connection failed): the suffix must not become a 200.
    try fake.setExecStdout("partial\n200 text/plain");
    try fake.setExitCode(7);
    const wb = try rt.workbenchRequest("ac-000001", "GET", "/", "");
    defer wb.deinit(allocator);
    try std.testing.expectEqualStrings("502 Bad Gateway", wb.status);
}

test "workbenchRequestObserved reports 200 even when curl exits nonzero" {
    const base = try testBase(allocator, "wb-exit-observed");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();
    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();

    // Curl wrote a 200 status line but exited 18 (truncated body).
    try fake.setExecStdout("partial\n200 text/plain");
    try fake.setExitCode(18);
    var observed: u16 = 0;
    const wb = try rt.backend().workbenchRequestObserved(allocator, "ac-000001", "POST", "/api/loopx/goal-draft", "{}", &observed);
    defer wb.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 200), observed);
    try std.testing.expectEqualStrings("502 Bad Gateway", wb.status);
}

test "workbenchRequestObserved keeps a parsed 200 when response buffering fails" {
    const base = try testBase(allocator, "wb-observed");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();
    try fake.setExecStdout("accepted\n200 text/plain");
    var threaded = try ioForTests(allocator);
    defer threaded.deinit();

    var saw_post_parse_failure = false;
    for (0..30) |fail_index| {
        var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = fail_index });
        const failing_alloc = failing.allocator();
        var rt = runtime.Runtime.init(failing_alloc, threaded.io(), base, fake.script, 10_000_000_000) catch continue;
        var observed: u16 = 0;
        if (rt.backend().workbenchRequestObserved(failing_alloc, "ac-000001", "POST", "/api/loopx/goal-draft", "{}", &observed)) |wb| {
            wb.deinit(failing_alloc);
        } else |_| {
            if (observed == 200) saw_post_parse_failure = true;
        }
        rt.deinit();
    }
    try std.testing.expect(saw_post_parse_failure);
}

test "workbenchRequest presents the workbench token as the Bearer credential" {
    const base = try testBase(allocator, "wbtoken");
    defer allocator.free(base);
    var fake = try Fake.create(allocator, base);
    defer fake.deinit();

    var threaded = try ioForTests(allocator);
    defer threaded.deinit();

    // The token env is process-global: set it before init, restore after
    // (the same shape the env-dependent tests in other files use).
    const env_name = "K8E_SANDBOX_WORKBENCH_TOKEN";
    const saved = std.c.getenv(env_name);
    // NUL-terminated copy of the predecessor value: the restore below must
    // pass setenv a stable C string and must work for a predecessor of any
    // length (a fixed buffer would silently skip the restore beyond its
    // bound). Declared before the restore defer so the copy frees after its
    // last use.
    var saved_copy: ?[:0]u8 = null;
    if (saved) |sv| saved_copy = try allocator.dupeSentinel(u8, std.mem.sliceTo(sv, 0), 0);
    defer if (saved_copy) |sc| allocator.free(sc);
    _ = setenv(env_name, "test-workbench-token-0123456789", 1);
    defer {
        if (saved_copy) |sc| {
            _ = setenv(env_name, sc.ptr, 1);
        } else {
            _ = unsetenv(env_name);
        }
    }

    var rt = try runtime.Runtime.init(allocator, threaded.io(), base, fake.script, 10_000_000_000);
    defer rt.deinit();
    try std.testing.expect(rt.workbench_token != null);

    try fake.setContainers("ac-000001 4321 running\n");
    const wb = try rt.workbenchRequest("ac-000001", "GET", "/", "");
    defer wb.deinit(allocator);

    // The curl argv carries the Authorization header. The recorded
    // history redacts the whole curl argument list, so assert against
    // the fake runsc's full argv log instead.
    const calls = try fake.calls();
    defer {
        for (calls) |line| allocator.free(line);
        allocator.free(calls);
    }
    var saw_header = false;
    for (calls) |line| {
        if (std.mem.indexOf(u8, line, "Authorization: Bearer test-workbench-token-0123456789") != null) saw_header = true;
    }
    try std.testing.expect(saw_header);
}
