const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const host = @import("host");
const ipc = @import("ipc");
const installer_module = @import("installer");
const protocol = @import("protocol");
const service_module = @import("service");
const store_module = @import("store");

const runtime_version_stamp = "runtime-version=" ++ build_options.product_version ++ "\x00";
const profile = "default";

const UnavailablePipeline = struct {
    fn interface(self: *UnavailablePipeline) installer_module.Pipeline {
        return .{
            .context = self,
            .resolveFn = resolve,
            .runPhaseFn = runPhase,
            .revalidateInstalledFn = revalidateInstalled,
        };
    }

    fn resolve(_: *anyopaque, _: store_module.OperationKind, _: []const u8) anyerror!installer_module.Candidate {
        return error.CatalogUnavailable;
    }

    fn runPhase(
        _: *anyopaque,
        _: store_module.OperationPhase,
        _: []const u8,
        _: []const u8,
        _: installer_module.Candidate,
    ) anyerror!void {
        return error.CatalogUnavailable;
    }

    fn revalidateInstalled(_: *anyopaque, _: []const u8, _: []const u8) anyerror!installer_module.Revalidation {
        return error.CatalogUnavailable;
    }
};

pub fn main(init: std.process.Init) !void {
    std.mem.doNotOptimizeAway(runtime_version_stamp);
    try validateProcessContract(init);

    var secret_buffer: [64]u8 = undefined;
    var secret_reader = std.Io.File.stdin().readerStreaming(init.io, &secret_buffer);
    var secret = try ipc.readInheritedSecret(&secret_reader.interface);
    defer std.crypto.secureZero(u8, &secret);

    var data_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data_path = try agentDataPath(init.environ_map, &data_path_buffer);
    var skills_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const skills_path = try std.fmt.bufPrint(&skills_path_buffer, "{s}/skills", .{data_path});
    var skills_dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, skills_path, .{});
    defer skills_dir.close(init.io);

    var durable = try store_module.Store.open(init.gpa, init.io, skills_dir);
    defer durable.deinit();
    var pipeline = UnavailablePipeline{};
    var installer = installer_module.Installer.init(init.gpa, init.io, &durable, pipeline.interface());
    defer installer.deinit();
    var native_service = service_module.NativeSkillService.init(init.gpa, &durable, &installer);
    defer native_service.deinit();
    var agent = host.KecoAgent.init(init.gpa, secret, native_service.interface());
    defer agent.deinit();
    try agent.start();

    if (builtin.os.tag == .windows) {
        try runWindows(init, &agent);
    } else {
        try runUnix(init, data_path, &agent);
    }
}

fn validateProcessContract(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    const argv0 = args.next() orelse return error.InvalidLaunch;
    try ipc.validateLaunch(&.{argv0}, &.{});
    if (args.next()) |argument| try ipc.validateLaunch(&.{ argv0, argument }, &.{});

    var environment = init.environ_map.iterator();
    while (environment.next()) |entry| try ipc.validateEnvironmentName(entry.key_ptr.*);
}

fn runUnix(init: std.process.Init, data_path: []const u8, agent: *host.KecoAgent) !void {
    var runtime_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const runtime_path = try std.fmt.bufPrint(&runtime_path_buffer, "{s}/runtime", .{data_path});
    var runtime_dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, runtime_path, .{});
    defer runtime_dir.close(init.io);
    var listener = try ipc.UnixListener.open(init.io, runtime_dir, runtime_path, profile);
    defer listener.deinit();

    while (true) {
        const stream = try listener.accept();
        processUnixConnection(init, stream, agent) catch {};
        stream.close(init.io);
    }
}

fn processUnixConnection(init: std.process.Init, stream: std.Io.net.Stream, agent: *host.KecoAgent) !void {
    var read_buffer: [16 * 1024]u8 = undefined;
    var write_buffer: [16 * 1024]u8 = undefined;
    var reader = stream.reader(init.io, &read_buffer);
    var writer = stream.writer(init.io, &write_buffer);
    while (true) {
        const request = ipc.readFrame(init.gpa, &reader.interface) catch return;
        defer init.gpa.free(request);
        const now_ns = std.Io.Clock.awake.now(init.io).nanoseconds;
        const response = agent.handle(request, now_ns) catch return;
        defer init.gpa.free(response);
        try ipc.writeFrame(&writer.interface, response);
    }
}

fn runWindows(init: std.process.Init, agent: *host.KecoAgent) !void {
    var listener = try ipc.WindowsListener.open(init.gpa, profile);
    defer listener.deinit();
    while (true) {
        const connection = try listener.accept();
        processWindowsConnection(init, connection, agent) catch {};
        listener.disconnect();
    }
}

fn processWindowsConnection(init: std.process.Init, connection: std.Io.File, agent: *host.KecoAgent) !void {
    var read_buffer: [16 * 1024]u8 = undefined;
    var write_buffer: [16 * 1024]u8 = undefined;
    var reader = connection.readerStreaming(init.io, &read_buffer);
    var writer = connection.writerStreaming(init.io, &write_buffer);
    while (true) {
        const request = ipc.readFrame(init.gpa, &reader.interface) catch return;
        defer init.gpa.free(request);
        const now_ns = std.Io.Clock.awake.now(init.io).nanoseconds;
        const response = agent.handle(request, now_ns) catch return;
        defer init.gpa.free(response);
        try ipc.writeFrame(&writer.interface, response);
    }
}

fn agentDataPath(environment: *const std.process.Environ.Map, output: []u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        const local = environment.get("LOCALAPPDATA") orelse return error.DataDirectoryUnavailable;
        return std.fmt.bufPrint(output, "{s}/Keco Studio/Agent", .{local}) catch error.NameTooLong;
    }
    if (builtin.os.tag == .macos) {
        const home = environment.get("HOME") orelse return error.DataDirectoryUnavailable;
        return std.fmt.bufPrint(output, "{s}/Library/Application Support/Keco Studio/Agent", .{home}) catch error.NameTooLong;
    }
    if (environment.get("XDG_DATA_HOME")) |xdg| {
        return std.fmt.bufPrint(output, "{s}/keco-studio/agent", .{xdg}) catch error.NameTooLong;
    }
    const home = environment.get("HOME") orelse return error.DataDirectoryUnavailable;
    return std.fmt.bufPrint(output, "{s}/.local/share/keco-studio/agent", .{home}) catch error.NameTooLong;
}
