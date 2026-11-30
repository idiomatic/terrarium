//! The guest helper for Linux and macOS: listens on vsock and runs commands for `terrarium`.
//!
//! The frames are described in `protocol.zig`.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const posix = std.posix;

const protocol = @import("protocol.zig");

extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;

const af_vsock = 40;
const sock_stream = 1;

/// Linux has `sockaddr.vm` in the standard library; Darwin's `sockaddr_vm` leads with a length byte.
const VsockAddress = switch (builtin.os.tag) {
    .linux => std.os.linux.sockaddr.vm,
    else => extern struct {
        len: u8 = 12,
        family: u8 = af_vsock,
        reserved1: u16 = 0,
        port: u32,
        cid: u32,
    },
};

fn listenAddress() VsockAddress {
    return switch (builtin.os.tag) {
        .linux => .{ .port = protocol.port, .cid = protocol.any_cid, .flags = 0 },
        else => .{ .port = protocol.port, .cid = protocol.any_cid },
    };
}

/// Chosen at startup; a guest that restarted answers a hello with another. It names partial files, so it is defined
/// before then too (in tests).
var instance: [16]u8 = "0000000000000000".*;

pub fn main(init: std.process.Init) !void {
    var random_bytes: [8]u8 = undefined;
    init.io.random(&random_bytes);
    instance = protocol.newInstance(random_bytes);
    // A host that disconnects mid-command must not kill the helper with SIGPIPE. A handler that does nothing, not SIG_IGN:
    // an ignored signal stays ignored across exec, and commands should get the default.
    posix.sigaction(.PIPE, &.{ .handler = .{ .handler = ignoreSignal }, .mask = posix.sigemptyset(), .flags = 0 }, null);

    const listener = socket(af_vsock, sock_stream, 0);
    if (listener < 0) fatal(init.io, "cannot create a vsock socket (is the vsock driver loaded?)");
    closeOnExec(listener);
    const address = listenAddress();
    if (c.bind(listener, @ptrCast(&address), @sizeOf(VsockAddress)) != 0) fatal(init.io, "cannot bind the vsock port");
    if (c.listen(listener, 16) != 0) fatal(init.io, "cannot listen on the vsock port");

    // Each connection is a task of its own, for as long as the helper runs. The vsock socket itself is raw: `std.Io.net`
    // has no vsock addresses.
    var connections: std.Io.Group = .init;
    while (true) {
        // Close-on-exec from the start where the OS can, so a command spawned meanwhile cannot hold the connection open
        // and hide a host's hang-up.
        var peer: VsockAddress = undefined;
        var peer_length: c.socklen_t = @sizeOf(VsockAddress);
        const connection = switch (builtin.os.tag) {
            .linux => c.accept4(listener, @ptrCast(&peer), &peer_length, c.SOCK.CLOEXEC),
            else => c.accept(listener, @ptrCast(&peer), &peer_length),
        };
        if (connection < 0) {
            // A lasting failure (out of descriptors) would otherwise spin.
            const errno = std.c._errno().*;
            if (errno != @intFromEnum(posix.E.INTR) and errno != @intFromEnum(posix.E.CONNABORTED)) backOff(init.io);
            continue;
        }
        closeOnExec(connection);
        if (peer_length < @offsetOf(VsockAddress, "cid") + 4 or peer.cid != protocol.host_cid) {
            _ = c.close(connection);
            continue;
        }
        connections.concurrent(init.io, serve, .{ init.io, connection }) catch {
            _ = c.close(connection);
            backOff(init.io);
            continue;
        };
    }
}

/// A command the helper runs must not inherit its sockets: one that outlives the helper (a daemon started by `exec`) would
/// otherwise keep the listening port bound.
fn closeOnExec(fd: c.fd_t) void {
    const flags = c.fcntl(fd, c.F.GETFD, @as(c_int, 0));
    if (flags >= 0) _ = c.fcntl(fd, c.F.SETFD, flags | c.FD_CLOEXEC);
}

fn ignoreSignal(_: posix.SIG) callconv(.c) void {}

fn backOff(io: std.Io) void {
    io.sleep(.fromMilliseconds(100), .awake) catch {};
}

/// Numbers the puts, so concurrent ones to one path write partial files of their own.
var puts: std.atomic.Value(u32) = .init(0);

fn fatal(io: std.Io, message: []const u8) noreturn {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buffer);
    writer.interface.print("terrarium-helper: {s}\n", .{message}) catch {};
    writer.interface.flush() catch {};
    std.process.exit(1);
}

const Frame = struct { kind: u8, payload: []u8 };

fn readExact(fd: c.fd_t, buffer: []u8) !void {
    var done: usize = 0;
    while (done < buffer.len) {
        const n = c.read(fd, buffer[done..].ptr, buffer.len - done);
        if (n <= 0) return error.ConnectionClosed;
        done += @intCast(n);
    }
}

fn writeAll(fd: c.fd_t, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (n <= 0) return error.ConnectionClosed;
        done += @intCast(n);
    }
}

fn writeFrame(fd: c.fd_t, kind: u8, payload: []const u8) !void {
    try writeAll(fd, &protocol.header(kind, payload.len));
    try writeAll(fd, payload);
}

fn readFrame(arena: std.mem.Allocator, fd: c.fd_t) !Frame {
    var header: [5]u8 = undefined;
    try readExact(fd, &header);
    const length = std.mem.readInt(u32, header[1..5], .big);
    if (length > protocol.max_frame) return error.FrameTooLarge;
    const payload = try arena.alloc(u8, length);
    try readExact(fd, payload);
    return .{ .kind = header[0], .payload = payload };
}

fn serve(io: std.Io, fd: c.fd_t) void {
    defer _ = c.close(fd);
    var state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer state.deinit();
    const arena = state.allocator();

    const request = readFrame(arena, fd) catch |err| {
        if (err == error.FrameTooLarge) writeFrame(fd, protocol.error_kind, "request is too large") catch {};
        return;
    };
    switch (request.kind) {
        protocol.hello_kind => {
            var buffer: [96]u8 = undefined;
            writeFrame(fd, protocol.hello_kind, protocol.helloText(&buffer, @tagName(builtin.os.tag), &instance)) catch {};
        },
        protocol.exec_kind => run(io, arena, fd, request.payload) catch |err| {
            const text = std.fmt.allocPrint(arena, "{s}", .{@errorName(err)}) catch "error";
            writeFrame(fd, protocol.error_kind, text) catch {};
        },
        protocol.clipboard_get_kind => clipboardGet(io, arena, fd),
        protocol.clipboard_set_kind => clipboardSet(io, arena, fd, request.payload),
        protocol.put_kind => put(io, arena, fd, request.payload),
        protocol.get_kind => get(io, arena, fd, request.payload),
        else => writeFrame(fd, protocol.error_kind, "unknown request") catch {},
    }
}

/// Writes `what path: reason` as an error frame.
fn failWith(arena: std.mem.Allocator, fd: c.fd_t, what: []const u8, path: []const u8, err: anyerror) void {
    const text = std.fmt.allocPrint(arena, "{s} {s}: {s}", .{ what, path, protocol.describe(err) }) catch "file error";
    writeFrame(fd, protocol.error_kind, text) catch {};
}

/// Receives a file: data frames into a partial file of its own beside `path`, renamed over it once the empty frame ends
/// them, so of concurrent puts to one path the last to finish wins whole.
fn put(io: std.Io, arena: std.mem.Allocator, fd: c.fd_t, payload: []const u8) void {
    const request = std.json.parseFromSliceLeaky(protocol.PutRequest, arena, payload, .{ .ignore_unknown_fields = true }) catch
        return writeFrame(fd, protocol.error_kind, "malformed put request") catch {};
    if (request.path.len == 0 or request.path[0] != '/') return writeFrame(fd, protocol.error_kind, "the path must be absolute") catch {};
    if (std.fs.path.dirname(request.path)) |parent| std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    const number = puts.fetchAdd(1, .monotonic);
    const partial = std.fmt.allocPrint(arena, "{s}.terrarium-partial.{s}.{d}", .{ request.path, &instance, number }) catch return;
    const mode: posix.mode_t = @intCast(request.mode & 0o7777);
    // Only the helper's user can open the partial file; the mode is applied once the data is in.
    const file = std.Io.Dir.createFileAbsolute(io, partial, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err|
        return failWith(arena, fd, "cannot write", request.path, err);
    var finished = false;
    defer if (!finished) {
        file.close(io);
        std.Io.Dir.deleteFileAbsolute(io, partial) catch {};
    };
    const buffer = arena.alloc(u8, protocol.data_limit) catch return writeFrame(fd, protocol.error_kind, "out of memory") catch {};
    while (true) {
        var header: [5]u8 = undefined;
        readExact(fd, &header) catch return;
        const length = std.mem.readInt(u32, header[1..5], .big);
        if (header[0] != protocol.data_kind or length > protocol.data_limit) {
            return writeFrame(fd, protocol.error_kind, "expected a data frame of at most 1 MiB") catch {};
        }
        if (length == 0) break;
        readExact(fd, buffer[0..length]) catch return;
        file.writeStreamingAll(io, buffer[0..length]) catch |err| return failWith(arena, fd, "cannot write", request.path, err);
    }
    // The mode is applied as given, not through the umask.
    file.setPermissions(io, .fromMode(mode)) catch |err| return failWith(arena, fd, "cannot set the mode of", request.path, err);
    finished = true;
    file.close(io);
    std.Io.Dir.renameAbsolute(partial, request.path, io) catch |err| {
        std.Io.Dir.deleteFileAbsolute(io, partial) catch {};
        return failWith(arena, fd, "cannot replace", request.path, err);
    };
    writeFrame(fd, protocol.exit_kind, &protocol.exitPayload(0)) catch {};
}

/// Sends a file: data frames, then an exit frame of 0.
fn get(io: std.Io, arena: std.mem.Allocator, fd: c.fd_t, payload: []const u8) void {
    const request = std.json.parseFromSliceLeaky(protocol.GetRequest, arena, payload, .{ .ignore_unknown_fields = true }) catch
        return writeFrame(fd, protocol.error_kind, "malformed get request") catch {};
    if (request.path.len == 0 or request.path[0] != '/') return writeFrame(fd, protocol.error_kind, "the path must be absolute") catch {};
    const file = std.Io.Dir.openFileAbsolute(io, request.path, .{}) catch |err| return failWith(arena, fd, "cannot read", request.path, err);
    defer file.close(io);
    const buffer = arena.alloc(u8, protocol.data_limit) catch return writeFrame(fd, protocol.error_kind, "out of memory") catch {};
    while (true) {
        const got = file.readStreaming(io, &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return failWith(arena, fd, "cannot read", request.path, err),
        };
        writeFrame(fd, protocol.data_kind, buffer[0..got]) catch return;
    }
    writeFrame(fd, protocol.exit_kind, &protocol.exitPayload(0)) catch {};
}

/// The most clipboard text moved at once.
const clipboard_limit = 1 << 20;

const ClipboardTool = struct { get: []const []const u8, set: []const []const u8 };

/// The programs that reach the session's clipboard, tried in order. The macOS helper is a LaunchAgent, so it is in the
/// account's session; on Linux the tools need a graphical session (X11 on display :0 is assumed when none is set).
const clipboard_tools = switch (builtin.os.tag) {
    .macos => [_]ClipboardTool{
        .{ .get = &.{ "/usr/bin/env", "LANG=en_US.UTF-8", "pbpaste" }, .set = &.{ "/usr/bin/env", "LANG=en_US.UTF-8", "pbcopy" } },
    },
    else => [_]ClipboardTool{
        .{ .get = &.{ "wl-paste", "-n" }, .set = &.{"wl-copy"} },
        .{
            .get = &.{ "/usr/bin/env", "DISPLAY=:0", "xclip", "-selection", "clipboard", "-o" },
            .set = &.{ "/usr/bin/env", "DISPLAY=:0", "xclip", "-selection", "clipboard", "-i" },
        },
    },
};

/// Runs one clipboard program: with `input` it is fed that and its output is dropped; without, its output is returned.
/// Null when the program is missing or fails.
fn clipboardTool(io: std.Io, arena: std.mem.Allocator, argv: []const []const u8, input: ?[]const u8) error{TooLarge}!?[]u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = if (input != null) .pipe else .ignore,
        .stdout = if (input == null) .pipe else .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch return null;
    var output: std.ArrayList(u8) = .empty;
    var too_large = false;
    if (input) |text| {
        child.stdin.?.writeStreamingAll(io, text) catch {};
        child.stdin.?.close(io);
        child.stdin = null;
    } else {
        var buffer: [64 * 1024]u8 = undefined;
        while (true) {
            const n = child.stdout.?.readStreaming(io, &.{&buffer}) catch break;
            output.appendSlice(arena, buffer[0..n]) catch break;
            if (output.items.len > clipboard_limit) {
                too_large = true;
                break;
            }
        }
        child.stdout.?.close(io);
        child.stdout = null;
    }
    // A program left running (one that fills more than the limit) is ended before it is waited for.
    if (too_large) child.kill(io) else {
        const term = child.wait(io) catch return null;
        if (term != .exited or term.exited != 0) return null;
    }
    if (too_large) return error.TooLarge;
    return output.items;
}

fn clipboardGet(io: std.Io, arena: std.mem.Allocator, fd: c.fd_t) void {
    for (clipboard_tools) |tool| {
        const text = clipboardTool(io, arena, tool.get, null) catch
            return writeFrame(fd, protocol.error_kind, "clipboard text is too large") catch {};
        if (text) |bytes| return writeFrame(fd, protocol.clipboard_kind, bytes) catch {};
    }
    writeFrame(fd, protocol.error_kind, protocol.no_clipboard) catch {};
}

fn clipboardSet(io: std.Io, arena: std.mem.Allocator, fd: c.fd_t, text: []const u8) void {
    if (text.len > clipboard_limit) return writeFrame(fd, protocol.error_kind, "clipboard text is too large") catch {};
    for (clipboard_tools) |tool| {
        const done = clipboardTool(io, arena, tool.set, text) catch null;
        if (done != null) return writeFrame(fd, protocol.exit_kind, &protocol.exitPayload(0)) catch {};
    }
    writeFrame(fd, protocol.error_kind, protocol.no_clipboard) catch {};
}

fn run(io: std.Io, arena: std.mem.Allocator, fd: c.fd_t, payload: []const u8) !void {
    const request = std.json.parseFromSliceLeaky(protocol.ExecRequest, arena, payload, .{ .ignore_unknown_fields = true }) catch
        return writeFrame(fd, protocol.error_kind, "malformed exec request");
    if (request.argv.len == 0) return writeFrame(fd, protocol.error_kind, "no command given");

    // Its own process group, so a host that hangs up kills everything the command started.
    const child = std.process.spawn(io, .{
        .argv = request.argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| {
        const text = switch (err) {
            error.FileNotFound => try std.fmt.allocPrint(arena, "command not found: {s}", .{request.argv[0]}),
            else => try std.fmt.allocPrint(arena, "cannot run {s}: {s}", .{ request.argv[0], @errorName(err) }),
        };
        return writeFrame(fd, protocol.error_kind, text);
    };
    // The child is reaped here, not by `child.wait`: its exit must be noticed while something it started still holds its
    // output open (`sh -c 'daemon &'`), which would otherwise keep the output from ending.
    const pid = child.id.?;
    const out_fd = child.stdout.?.handle;
    const err_fd = child.stderr.?.handle;
    defer {
        _ = c.close(out_fd);
        _ = c.close(err_fd);
    }

    var fds = [3]posix.pollfd{
        .{ .fd = out_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = err_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
    };
    const kinds = [2]u8{ protocol.stdout_kind, protocol.stderr_kind };
    var open: usize = 2;
    var buffer: [64 * 1024]u8 = undefined;
    const ready = posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR;
    var status: ?c_int = null;
    // Once the command has exited, what is still coming is read for at most this many more polls.
    var drain: u32 = 10;
    // Until the command exits the host is watched, even after its output has ended (a command that closed it).
    while (true) {
        if (status == null) {
            var raw: c_int = 0;
            if (c.waitpid(pid, &raw, c.W.NOHANG) == pid) status = raw;
        }
        if (status != null) {
            if (open == 0 or drain == 0) break;
            drain -= 1;
        }
        const n = posix.poll(&fds, if (status != null) 100 else 250) catch return killGroup(pid, status);
        if (n == 0) {
            if (status != null) break;
            continue;
        }
        for (0..2) |i| {
            if (fds[i].fd < 0 or fds[i].revents & ready == 0) continue;
            const got = c.read(fds[i].fd, &buffer, buffer.len);
            if (got <= 0) {
                fds[i].fd = -1;
                open -= 1;
            } else {
                writeFrame(fd, kinds[i], buffer[0..@intCast(got)]) catch return killGroup(pid, status);
            }
        }
        if (fds[2].revents & ready != 0) {
            // The host sends nothing after the request, so readable means it hung up.
            const got = c.read(fd, &buffer, buffer.len);
            if (got <= 0) return killGroup(pid, status);
        }
    }

    const raw: u32 = @bitCast(status.?);
    var code: i32 = -1;
    if (c.W.IFEXITED(raw)) {
        code = c.W.EXITSTATUS(raw);
    } else if (c.W.IFSIGNALED(raw)) {
        code = -@as(i32, @intCast(@intFromEnum(c.W.TERMSIG(raw))));
    }
    try writeFrame(fd, protocol.exit_kind, &protocol.exitPayload(code));
}

/// Kills the command's whole process group, for a host that hung up, and reaps the command unless it already was.
fn killGroup(pid: posix.pid_t, status: ?c_int) void {
    _ = c.kill(-pid, .KILL);
    if (status == null) _ = waitFor(pid);
}

fn waitFor(pid: posix.pid_t) c_int {
    var raw: c_int = 0;
    while (c.waitpid(pid, &raw, 0) < 0) {
        if (std.c._errno().* != @intFromEnum(posix.E.INTR)) return 0;
    }
    return raw;
}

fn testExchange(request_kind: u8, request: []const u8, data: []const []const u8, replies: *std.ArrayList(Frame), arena: std.mem.Allocator) !void {
    var fds: [2]c_int = undefined;
    try std.testing.expect(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) == 0);
    var task = try std.testing.io.concurrent(serve, .{ std.testing.io, fds[1] });
    defer task.await(std.testing.io);
    defer _ = c.close(fds[0]);
    try writeFrame(fds[0], request_kind, request);
    for (data) |chunk| try writeFrame(fds[0], protocol.data_kind, chunk);
    if (request_kind == protocol.put_kind) try writeFrame(fds[0], protocol.data_kind, "");
    while (true) {
        const frame = readFrame(arena, fds[0]) catch break;
        try replies.append(arena, frame);
        if (frame.kind == protocol.exit_kind or frame.kind == protocol.error_kind) break;
    }
}

test "put makes directories and sets the mode, and get returns the bytes" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try std.fmt.allocPrint(arena, "/tmp/terrarium-helper-test-{d}", .{c.getpid()});
    defer for ([_][]const u8{ "/a/b/tool.sh", "/a/b", "/a", "" }, 0..) |tail, i| {
        const target = std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ root, tail }, 0) catch continue;
        _ = if (i == 0) c.unlink(target) else c.rmdir(target);
    };
    const path = try std.fmt.allocPrint(arena, "{s}/a/b/tool.sh", .{root});
    const json = try std.fmt.allocPrint(arena, "{{\"path\": \"{s}\", \"mode\": 493}}", .{path});

    var put_replies: std.ArrayList(Frame) = .empty;
    try testExchange(protocol.put_kind, json, &.{ "hello, ", "world" }, &put_replies, arena);
    try std.testing.expectEqual(1, put_replies.items.len);
    try std.testing.expectEqual(protocol.exit_kind, put_replies.items[0].kind);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, put_replies.items[0].payload);

    var info: c.Stat = undefined;
    try std.testing.expect(c.stat(try std.fmt.allocPrintSentinel(arena, "{s}", .{path}, 0), &info) == 0);
    try std.testing.expectEqual(0o755, info.mode & 0o777);

    var get_replies: std.ArrayList(Frame) = .empty;
    try testExchange(protocol.get_kind, json, &.{}, &get_replies, arena);
    try std.testing.expectEqual(2, get_replies.items.len);
    try std.testing.expectEqual(protocol.data_kind, get_replies.items[0].kind);
    try std.testing.expectEqualStrings("hello, world", get_replies.items[0].payload);
    try std.testing.expectEqual(protocol.exit_kind, get_replies.items[1].kind);
}

test "concurrent puts to one path leave one of the files whole" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const path = try std.fmt.allocPrint(arena, "/tmp/terrarium-helper-puts-{d}", .{c.getpid()});
    const path_z = try std.fmt.allocPrintSentinel(arena, "{s}", .{path}, 0);
    defer _ = c.unlink(path_z);
    const json = try std.fmt.allocPrint(arena, "{{\"path\": \"{s}\"}}", .{path});
    // As `main` chooses it, since it names the partial files.
    instance = protocol.newInstance(.{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef });
    var hosts: [2]c_int = undefined;
    var tasks: [2]std.Io.Future(void) = undefined;
    for (&hosts, &tasks) |*host, *task| {
        var fds: [2]c_int = undefined;
        try std.testing.expect(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) == 0);
        host.* = fds[0];
        task.* = try std.testing.io.concurrent(serve, .{ std.testing.io, fds[1] });
        try writeFrame(host.*, protocol.put_kind, json);
    }
    // Their data interleaves: each sends a first part, then each the rest.
    const parts = [2][2][]const u8{ .{ "aaaa", "aaaa" }, .{ "bbbbbbbbbbbb", "bbbbbbbbbbbb" } };
    for (0..2) |part| for (hosts, parts) |host, file| try writeFrame(host, protocol.data_kind, file[part]);
    for (hosts, &tasks) |host, *task| {
        try writeFrame(host, protocol.data_kind, "");
        const answer = try readFrame(arena, host);
        try std.testing.expectEqual(protocol.exit_kind, answer.kind);
        _ = c.close(host);
        task.await(std.testing.io);
    }
    const file = c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(c.mode_t, 0));
    try std.testing.expect(file >= 0);
    defer _ = c.close(file);
    var buffer: [64]u8 = undefined;
    const got = c.read(file, &buffer, buffer.len);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbb", buffer[0..@intCast(got)]);
}

test "a host that hangs up kills a command that closed its output" {
    var fds: [2]c_int = undefined;
    try std.testing.expect(c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) == 0);
    // As the helper does for its connections, so the command does not hold the host's end open.
    for (fds) |end| closeOnExec(end);
    var task = try std.testing.io.concurrent(serve, .{ std.testing.io, fds[1] });
    try writeFrame(fds[0], protocol.exec_kind, "{\"argv\": [\"sh\", \"-c\", \"exec >&- 2>&-; sleep 20\"]}");
    const started = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.io.sleep(.fromMilliseconds(500), .awake);
    _ = c.close(fds[0]);
    task.await(std.testing.io);
    const took = started.durationTo(std.Io.Clock.awake.now(std.testing.io));
    try std.testing.expect(took.toMilliseconds() < 5000);
}

test "get of a missing file is an error frame naming the path" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var replies: std.ArrayList(Frame) = .empty;
    try testExchange(protocol.get_kind, "{\"path\": \"/tmp/terrarium-no-such-file\"}", &.{}, &replies, arena);
    try std.testing.expectEqual(1, replies.items.len);
    try std.testing.expectEqual(protocol.error_kind, replies.items[0].kind);
    try std.testing.expect(std.mem.indexOf(u8, replies.items[0].payload, "/tmp/terrarium-no-such-file") != null);
}
