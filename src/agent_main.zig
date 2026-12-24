const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const data_path_module = @import("data_path");
const host = @import("host");
const http_transport_module = @import("http_transport");
const ipc = @import("ipc");
const installer_module = @import("installer");
const mcp_client_module = @import("mcp_client");
const official_pipeline_module = @import("official_pipeline");
const protocol = @import("protocol");
const service_module = @import("service");
const store_module = @import("store");
const trusted_key = @import("trusted_key");

const runtime_version_stamp = "runtime-version=" ++ build_options.product_version ++ "\x00";
const profile = "default";

const AgentMcpRuntime = struct {
    client: *mcp_client_module.Client,
    pipeline: ?*official_pipeline_module.OfficialPipeline,

    fn probeInterface(self: *AgentMcpRuntime) service_module.McpProbe {
        return .{ .context = self, .probeFn = probe };
    }

    fn availabilityInterface(self: *AgentMcpRuntime) service_module.McpAvailability {
        return .{ .context = self, .setFn = setAvailable };
    }

    fn probe(context: *anyopaque, access_token: []const u8) anyerror!mcp_client_module.ProbeResult {
        const self: *AgentMcpRuntime = @ptrCast(@alignCast(context));
        return self.client.probe(access_token);
    }

    fn setAvailable(context: *anyopaque, available: bool) void {
        const self: *AgentMcpRuntime = @ptrCast(@alignCast(context));
        if (self.pipeline) |pipeline| pipeline.setKecoMcpAvailable(available);
    }
};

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
    var secret = try ipc.readInheritedSecretFile(init.io, std.Io.File.stdin(), &secret_buffer);
    defer std.crypto.secureZero(u8, &secret);

    const data_path = if (build_options.agent_test_data_path) blk: {
        const injected = init.environ_map.get("KECO_AGENT_TEST_DATA_PATH") orelse
            return error.DataDirectoryUnavailable;
        if (injected.len == 0 or std.mem.indexOfScalar(u8, injected, 0) != null)
            return error.DataDirectoryUnavailable;
        break :blk try init.gpa.dupe(u8, injected);
    } else try data_path_module.resolve(init.gpa);
    defer init.gpa.free(data_path);
    var skills_path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const skills_path = try std.fmt.bufPrint(&skills_path_buffer, "{s}/skills", .{data_path});
    var skills_dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, skills_path, .{});
    defer skills_dir.close(init.io);

    var durable = try store_module.Store.open(init.gpa, init.io, skills_dir);
    defer durable.deinit();

    const configured_public_key = try trusted_key.parseHex(build_options.skill_public_key_hex);
    var http_exchange = http_transport_module.StdHttpExchange.init(init.gpa, init.io);
    defer http_exchange.deinit();
    var official_transport = http_transport_module.HttpTransport.init(
        init.gpa,
        http_exchange.interface(),
    );
    defer official_transport.deinit();
    var official_pipeline: ?official_pipeline_module.OfficialPipeline = if (configured_public_key) |public_key|
        official_pipeline_module.OfficialPipeline.init(
            init.gpa,
            init.io,
            skills_dir,
            official_transport.interface(),
            public_key,
            build_options.skill_runtime_version,
            false,
        )
    else
        null;
    defer if (official_pipeline) |*pipeline| pipeline.deinit();
    var unavailable_pipeline = UnavailablePipeline{};
    const pipeline = if (official_pipeline) |*value|
        value.interface()
    else
        unavailable_pipeline.interface();
    var installer = installer_module.Installer.init(init.gpa, init.io, &durable, pipeline);
    defer installer.deinit();
    var native_service = service_module.NativeSkillService.init(init.gpa, &durable, &installer);
    defer native_service.deinit();
    if (official_pipeline) |*value| native_service.setCatalogRefresher(.{
        .context = value,
        .refreshFn = refreshOfficialCatalog,
    });
    var mcp_http_exchange = mcp_client_module.StdHttpExchange.init(init.gpa, init.io);
    defer mcp_http_exchange.deinit();
    var mcp_client = mcp_client_module.Client.init(init.gpa, mcp_http_exchange.interface());
    var mcp_runtime = AgentMcpRuntime{
        .client = &mcp_client,
        .pipeline = if (official_pipeline) |*value| value else null,
    };
    native_service.setMcpProbe(
        mcp_runtime.probeInterface(),
        mcp_runtime.availabilityInterface(),
    );
    var agent = host.KecoAgent.init(init.gpa, secret, native_service.interface());
    defer agent.deinit();
    try agent.start();

    if (builtin.os.tag == .windows) {
        try runWindows(init, &agent);
    } else {
        try runUnix(init, data_path, &agent);
    }
}

fn refreshOfficialCatalog(context: *anyopaque) anyerror!void {
    const pipeline: *official_pipeline_module.OfficialPipeline = @ptrCast(@alignCast(context));
    try pipeline.refresh();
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
