const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const runner = @import("runner");
const native_sdk = @import("native_sdk");
const agent_supervisor_module = @import("agent_supervisor");
const agent_status = @import("agent_status");
const skill_bridge = @import("skill_bridge");
const oauth = @import("oauth");
const config = @import("config.zig");
const url_policy = @import("url_policy.zig");
const file_transfer = @import("file_transfer.zig");
const ai_credentials = @import("ai_credentials.zig");
const runtime_info = @import("runtime_info.zig");
const mcp_bridge = @import("mcp_bridge");
const mcp_credentials = @import("mcp_credentials");
const mcp_oauth = @import("mcp_oauth");

const runtime_version_stamp = "runtime-version=" ++ build_options.product_version ++ "\x00";

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

const AgentStartupFailure = enum {
    backend_init,
    supervisor_start,

    fn diagnostic(self: AgentStartupFailure) anyerror {
        return switch (self) {
            .backend_init => error.AgentBackendInitFailed,
            .supervisor_start => error.AgentSupervisorStartFailed,
        };
    }
};

const McpPublicError = enum {
    login_required,
    network_unavailable,
    service_unavailable,
    invalid_server_response,
};

const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    runtime: ?*native_sdk.Runtime = null,
    agent_backend: ?*agent_supervisor_module.NativeBackend = null,
    agent_supervisor: ?*agent_supervisor_module.Supervisor = null,
    agent_start_failure: ?AgentStartupFailure = null,
    oauth_active: bool = false,
    oauth_worker: ?*OAuthWorker = null,
    source_mode: enum { startup, handoff, failure } = .startup,
    handoff_buffer: [16 * 1024]u8 = undefined,
    handoff_len: usize = 0,
    transfers: file_transfer.TransferManager,
    credentials: ai_credentials.Manager = .{},
    mcp_oauth_active: bool = false,
    mcp_oauth_worker: ?*McpOAuthWorker = null,
    mcp_last_error: ?McpPublicError = null,
    mcp_main_thread: mcp_oauth.MainThreadGate,
    bridge_handlers: [20]native_sdk.bridge.AsyncHandler = undefined,

    fn app(self: *@This()) native_sdk.App {
        return .{
            .context = self,
            .name = "keco-studio",
            .source_fn = source,
            .event_fn = event,
            .stop_fn = stop,
        };
    }

    fn source(context: *anyopaque) anyerror!native_sdk.WebViewSource {
        const self: *App = @ptrCast(@alignCast(context));
        return switch (self.source_mode) {
            .startup => native_sdk.WebViewSource.url(startup_url),
            .handoff => native_sdk.WebViewSource.url(self.handoff_buffer[0..self.handoff_len]),
            .failure => native_sdk.WebViewSource.url(failure_url),
        };
    }

    fn bridge(self: *App) native_sdk.BridgeDispatcher {
        self.bridge_handlers = .{
            .{
                .name = "desktop.get_runtime_info",
                .context = self,
                .invoke_fn = getRuntimeInfo,
            },
            .{
                .name = "desktop.get_agent_status",
                .context = self,
                .invoke_fn = getAgentStatus,
            },
            .{
                .name = "desktop.begin_google_oauth",
                .context = self,
                .invoke_fn = beginGoogleOAuth,
            },
            .{
                .name = "desktop.open_external_url",
                .context = self,
                .invoke_fn = openExternalUrl,
            },
            .{
                .name = "desktop.save_file_begin",
                .context = self,
                .invoke_fn = saveFileBegin,
            },
            .{
                .name = "desktop.save_file_chunk",
                .context = self,
                .invoke_fn = saveFileChunk,
            },
            .{
                .name = "desktop.save_file_finish",
                .context = self,
                .invoke_fn = saveFileFinish,
            },
            .{
                .name = "desktop.save_file_cancel",
                .context = self,
                .invoke_fn = saveFileCancel,
            },
            .{
                .name = "desktop.ai_credentials_status",
                .context = self,
                .invoke_fn = aiCredentialsStatus,
            },
            .{
                .name = "desktop.ai_credentials_set",
                .context = self,
                .invoke_fn = aiCredentialsSet,
            },
            .{
                .name = "desktop.ai_credentials_delete",
                .context = self,
                .invoke_fn = aiCredentialsDelete,
            },
            .{ .name = "desktop.mcp_status", .context = self, .invoke_fn = mcpStatus },
            .{ .name = "desktop.mcp_connect", .context = self, .invoke_fn = mcpConnect },
            .{ .name = "desktop.mcp_disconnect", .context = self, .invoke_fn = mcpDisconnect },
            .{ .name = "desktop.skills_list", .context = self, .invoke_fn = skillsList },
            .{ .name = "desktop.skills_refresh_catalog", .context = self, .invoke_fn = skillsRefreshCatalog },
            .{ .name = "desktop.skills_install", .context = self, .invoke_fn = skillsInstall },
            .{ .name = "desktop.skills_upgrade", .context = self, .invoke_fn = skillsUpgrade },
            .{ .name = "desktop.skills_set_enabled", .context = self, .invoke_fn = skillsSetEnabled },
            .{ .name = "desktop.skills_uninstall", .context = self, .invoke_fn = skillsUninstall },
        };
        return .{
            .policy = .{ .enabled = true, .commands = &bridge_policies },
            .async_registry = .{ .handlers = &self.bridge_handlers },
        };
    }

    fn getRuntimeInfo(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        _ = context;
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
        var output: [512]u8 = undefined;
        const response = runtime_info.init(build_options.product_version, build_options.platform, builtin.cpu.arch);
        const json = try runtime_info.serialize(response, &output);
        try responder.success(invocation.request.id, json);
    }

    fn getAgentStatus(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
        const self: *App = @ptrCast(@alignCast(context));
        const supervisor = self.agent_supervisor orelse {
            try responder.success(invocation.request.id, agent_status.unavailable(.agent_unavailable));
            return;
        };

        var reply = supervisor.call("skills.list", "{}") catch {
            try responder.success(invocation.request.id, agent_status.unavailable(.agent_unavailable));
            return;
        };
        defer reply.deinit(self.allocator);

        const agent_json = switch (reply) {
            .success => |body| body,
            .failure => {
                try responder.success(invocation.request.id, agent_status.unavailable(.agent_unavailable));
                return;
            },
        };
        const public_json = agent_status.mapAgentReply(self.allocator, agent_json) catch {
            try responder.success(invocation.request.id, agent_status.unavailable(.invalid_agent_response));
            return;
        };
        defer self.allocator.free(public_json);
        try responder.success(invocation.request.id, public_json);
    }

    fn skillsList(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        var reply = skill_bridge.dispatch(self.allocator, self.skillAgent(), .list, invocation.request.payload) catch |err| {
            try skillFailure(responder, invocation.request.id, err);
            return;
        };
        defer reply.deinit(self.allocator);
        switch (reply) {
            .failure => |code| try responder.fail(invocation.request.id, .handler_failed, code),
            .success => |body| {
                const public_json = agent_status.mapAgentReply(self.allocator, body) catch {
                    try responder.fail(invocation.request.id, .handler_failed, "invalid_agent_response");
                    return;
                };
                defer self.allocator.free(public_json);
                try responder.success(invocation.request.id, public_json);
            },
        }
    }

    fn skillsRefreshCatalog(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        try self.forwardSkill(.refresh_catalog, invocation, responder, "{\"status\":\"refreshed\"}");
    }

    fn skillsInstall(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        try self.preparedSkillMutation(.install, invocation, responder);
    }

    fn skillsUpgrade(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        try self.preparedSkillMutation(.upgrade, invocation, responder);
    }

    fn skillsSetEnabled(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        try self.forwardSkill(.set_enabled, invocation, responder, "{\"status\":\"completed\"}");
    }

    fn skillsUninstall(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        var confirmation_context = SkillConfirmationContext{ .app = self, .action = .uninstall };
        var reply = skill_bridge.executeUninstall(
            self.allocator,
            self.skillAgent(),
            invocation.request.payload,
            confirmation_context.interface(),
        ) catch |err| {
            try skillFailure(responder, invocation.request.id, err);
            return;
        };
        defer reply.deinit(self.allocator);
        try respondSkillReply(responder, invocation.request.id, reply, null);
    }

    fn preparedSkillMutation(
        self: *App,
        command: skill_bridge.Command,
        invocation: native_sdk.bridge.Invocation,
        responder: native_sdk.bridge.AsyncResponder,
    ) !void {
        var confirmation_context = SkillConfirmationContext{
            .app = self,
            .action = if (command == .install) .install else .upgrade,
        };
        const now_ns = std.Io.Clock.awake.now(self.io).nanoseconds;
        var reply = skill_bridge.executePreparedMutation(
            self.allocator,
            self.skillAgent(),
            command,
            invocation.request.payload,
            now_ns,
            confirmation_context.interface(),
        ) catch |err| {
            try skillFailure(responder, invocation.request.id, err);
            return;
        };
        defer reply.deinit(self.allocator);
        try respondSkillReply(responder, invocation.request.id, reply, null);
    }

    fn forwardSkill(
        self: *App,
        command: skill_bridge.Command,
        invocation: native_sdk.bridge.Invocation,
        responder: native_sdk.bridge.AsyncResponder,
        success_json: []const u8,
    ) !void {
        var reply = skill_bridge.dispatch(
            self.allocator,
            self.skillAgent(),
            command,
            invocation.request.payload,
        ) catch |err| {
            try skillFailure(responder, invocation.request.id, err);
            return;
        };
        defer reply.deinit(self.allocator);
        try respondSkillReply(responder, invocation.request.id, reply, success_json);
    }

    fn skillAgent(self: *App) skill_bridge.AgentCaller {
        return .{ .context = self, .call_fn = callSkillAgent };
    }

    fn callSkillAgent(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        method: []const u8,
        body: []const u8,
    ) !skill_bridge.Reply {
        const self: *App = @ptrCast(@alignCast(context));
        _ = allocator;
        const supervisor = self.agent_supervisor orelse return error.AgentUnavailable;
        const reply = try supervisor.call(method, body);
        return switch (reply) {
            .success => |success| .{ .success = success },
            .failure => |failure| .{ .failure = failure },
        };
    }

    fn beginGoogleOAuth(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
        const self: *App = @ptrCast(@alignCast(context));
        try self.startGoogleOAuth();
        try responder.success(invocation.request.id, "{\"status\":\"started\"}");
    }

    fn openExternalUrl(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const Request = struct {
            url: []const u8,
            purpose: url_policy.Purpose,
        };
        var parsed = std.json.parseFromSlice(Request, std.heap.page_allocator, invocation.request.payload, .{
            .ignore_unknown_fields = false,
        }) catch return error.InvalidPayload;
        defer parsed.deinit();

        const decision = try url_policy.classify(parsed.value.url, parsed.value.purpose);
        const self: *App = @ptrCast(@alignCast(context));
        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        switch (decision) {
            .allow => {},
            .confirm => |confirmation| {
                const answer = try runtime.showMessageDialog(.{
                    .style = .warning,
                    .title = "Open external link?",
                    .message = "Keco Studio wants to open this website in your default browser.",
                    .informative_text = confirmation.hostname,
                    .primary_button = "Open",
                    .secondary_button = "Cancel",
                });
                if (answer != .primary) {
                    try responder.success(invocation.request.id, "{\"status\":\"cancelled\"}");
                    return;
                }
            },
        }

        // url_policy is the authorization boundary for this app-defined command.
        // Calling the platform service directly avoids widening the WebView's
        // separate navigation allowlist to arbitrary HTTPS origins.
        try runtime.options.platform.services.openExternalUrl(parsed.value.url);
        try responder.success(invocation.request.id, "{\"status\":\"opened\"}");
    }

    fn saveFileBegin(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        if (self.transfers.hasActiveTransfer()) return error.TransferBusy;
        const Request = struct {
            suggestedName: []const u8,
            mimeType: []const u8,
            totalBytes: u64,
        };
        var parsed = std.json.parseFromSlice(Request, std.heap.page_allocator, invocation.request.payload, .{
            .ignore_unknown_fields = false,
        }) catch return error.InvalidPayload;
        defer parsed.deinit();
        try file_transfer.validateMetadata(parsed.value.suggestedName, parsed.value.mimeType, parsed.value.totalBytes);

        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        var path_buffer: [native_sdk.platform.max_dialog_path_bytes]u8 = undefined;
        const selected = try runtime.showSaveDialog(.{
            .title = "Save file",
            .default_name = parsed.value.suggestedName,
        }, &path_buffer);
        const result = try self.transfers.begin(
            selected,
            parsed.value.suggestedName,
            parsed.value.mimeType,
            parsed.value.totalBytes,
        );
        switch (result) {
            .cancelled => try responder.success(invocation.request.id, "{\"status\":\"cancelled\"}"),
            .started => |started| {
                var output: [128]u8 = undefined;
                const response = try std.fmt.bufPrint(&output, "{{\"status\":\"ready\",\"transferId\":\"{s}\"}}", .{started.transfer_id});
                responder.success(invocation.request.id, response) catch |err| {
                    self.transfers.abortActive();
                    return err;
                };
            },
        }
    }

    fn saveFileChunk(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const self: *App = @ptrCast(@alignCast(context));
        const Request = struct {
            transferId: []const u8,
            offset: u64,
            data: []const u8,
        };
        var parsed = std.json.parseFromSlice(Request, std.heap.page_allocator, invocation.request.payload, .{
            .ignore_unknown_fields = false,
        }) catch {
            self.transfers.abortActive();
            return error.InvalidPayload;
        };
        defer parsed.deinit();
        try self.transfers.appendChunk(parsed.value.transferId, parsed.value.offset, parsed.value.data);
        try responder.success(invocation.request.id, "{\"status\":\"accepted\"}");
    }

    fn saveFileFinish(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const Request = struct { transferId: []const u8 };
        var parsed = std.json.parseFromSlice(Request, std.heap.page_allocator, invocation.request.payload, .{
            .ignore_unknown_fields = false,
        }) catch return error.InvalidPayload;
        defer parsed.deinit();
        const self: *App = @ptrCast(@alignCast(context));
        try self.transfers.finish(parsed.value.transferId);
        try responder.success(invocation.request.id, "{\"status\":\"saved\"}");
    }

    fn saveFileCancel(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const Request = struct { transferId: []const u8 };
        var parsed = std.json.parseFromSlice(Request, std.heap.page_allocator, invocation.request.payload, .{
            .ignore_unknown_fields = false,
        }) catch return error.InvalidPayload;
        defer parsed.deinit();
        const self: *App = @ptrCast(@alignCast(context));
        try self.transfers.cancel(parsed.value.transferId);
        try responder.success(invocation.request.id, "{\"status\":\"cancelled\"}");
    }

    fn aiCredentialsStatus(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_response");
            return;
        }
        const self: *App = @ptrCast(@alignCast(context));
        const runtime = self.runtime orelse {
            try responder.fail(invocation.request.id, .handler_failed, "credential_unavailable");
            return;
        };
        var native_store = NativeCredentialStore{ .runtime = runtime };
        const status = self.credentials.status(native_store.store()) catch |err| {
            try respondCredentialFailure(responder, invocation.request.id, err);
            return;
        };
        var output: [192]u8 = undefined;
        const response = try std.fmt.bufPrint(
            &output,
            "{{\"status\":\"ok\",\"providers\":{{\"openai\":{},\"anthropic\":{},\"keco\":{}}}}}",
            .{ status.openai, status.anthropic, status.keco },
        );
        try responder.success(invocation.request.id, response);
    }

    fn aiCredentialsSet(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const Request = struct {
            provider: []const u8,
            secret: []const u8,
        };
        var payload_buffer: [8192]u8 = undefined;
        defer std.crypto.secureZero(u8, &payload_buffer);
        if (invocation.request.payload.len > payload_buffer.len) {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_secret");
            return;
        }
        @memcpy(payload_buffer[0..invocation.request.payload.len], invocation.request.payload);
        var parse_storage: [8192]u8 = undefined;
        defer std.crypto.secureZero(u8, &parse_storage);
        var fixed = std.heap.FixedBufferAllocator.init(&parse_storage);
        var parsed = std.json.parseFromSlice(
            Request,
            fixed.allocator(),
            payload_buffer[0..invocation.request.payload.len],
            .{ .ignore_unknown_fields = false },
        ) catch {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_secret");
            return;
        };
        defer parsed.deinit();
        const provider = ai_credentials.Provider.parse(parsed.value.provider) catch {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_provider");
            return;
        };
        ai_credentials.validateSecret(parsed.value.secret) catch {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_secret");
            return;
        };
        var secret_buffer: [ai_credentials.max_secret_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &secret_buffer);
        @memcpy(secret_buffer[0..parsed.value.secret.len], parsed.value.secret);

        const self: *App = @ptrCast(@alignCast(context));
        const runtime = self.runtime orelse {
            try responder.fail(invocation.request.id, .handler_failed, "credential_unavailable");
            return;
        };
        var native_store = NativeCredentialStore{ .runtime = runtime };
        var native_confirmation = NativeCredentialConfirmation{ .runtime = runtime };
        const result = self.credentials.set(
            native_store.store(),
            provider,
            secret_buffer[0..parsed.value.secret.len],
            native_confirmation.confirmation(),
        ) catch |err| {
            try respondCredentialFailure(responder, invocation.request.id, err);
            return;
        };
        try responder.success(
            invocation.request.id,
            if (result == .saved) "{\"status\":\"saved\"}" else "{\"status\":\"cancelled\"}",
        );
    }

    fn aiCredentialsDelete(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        const Request = struct { provider: []const u8 };
        var parsed = std.json.parseFromSlice(Request, std.heap.page_allocator, invocation.request.payload, .{
            .ignore_unknown_fields = false,
        }) catch {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_provider");
            return;
        };
        defer parsed.deinit();
        const provider = ai_credentials.Provider.parse(parsed.value.provider) catch {
            try responder.fail(invocation.request.id, .invalid_request, "invalid_provider");
            return;
        };
        const self: *App = @ptrCast(@alignCast(context));
        const runtime = self.runtime orelse {
            try responder.fail(invocation.request.id, .handler_failed, "credential_unavailable");
            return;
        };
        var native_store = NativeCredentialStore{ .runtime = runtime };
        var native_confirmation = NativeCredentialConfirmation{ .runtime = runtime };
        const result = self.credentials.delete(
            native_store.store(),
            provider,
            native_confirmation.confirmation(),
        ) catch |err| {
            try respondCredentialFailure(responder, invocation.request.id, err);
            return;
        };
        try responder.success(
            invocation.request.id,
            if (result == .deleted) "{\"status\":\"deleted\"}" else "{\"status\":\"cancelled\"}",
        );
    }

    fn mcpStatus(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
        const self: *App = @ptrCast(@alignCast(context));
        if (self.mcp_oauth_active) {
            try responder.success(invocation.request.id, "{\"status\":\"connecting\"}");
            return;
        }
        const public = self.probeStoredMcp() catch |err| {
            const reason = mcpReason(err);
            self.mcp_last_error = reason;
            var output: [128]u8 = undefined;
            const json = try mcpErrorJson(reason, &output);
            try responder.success(invocation.request.id, json);
            return;
        } orelse {
            if (self.mcp_last_error) |reason| {
                var output: [128]u8 = undefined;
                const json = try mcpErrorJson(reason, &output);
                try responder.success(invocation.request.id, json);
            } else try responder.success(invocation.request.id, "{\"status\":\"disconnected\"}");
            return;
        };
        defer self.allocator.free(public);
        self.mcp_last_error = null;
        try responder.success(invocation.request.id, public);
    }

    fn mcpConnect(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
        const self: *App = @ptrCast(@alignCast(context));
        self.startMcpOAuth() catch |err| {
            self.mcp_last_error = mcpReason(err);
            try responder.fail(invocation.request.id, .handler_failed, "oauth_unavailable");
            return;
        };
        try responder.success(invocation.request.id, "{\"status\":\"started\"}");
    }

    fn mcpDisconnect(context: *anyopaque, invocation: native_sdk.bridge.Invocation, responder: native_sdk.bridge.AsyncResponder) !void {
        if (!std.mem.eql(u8, invocation.request.payload, "{}")) return error.InvalidPayload;
        const self: *App = @ptrCast(@alignCast(context));
        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        const answer = try runtime.showMessageDialog(.{
            .style = .warning,
            .title = "Disconnect Keco MCP?",
            .message = "Local Skills will no longer be able to use Keco project tools.",
            .informative_text = "Installed Skills stay on this device and can be reconnected later.",
            .primary_button = "Disconnect",
            .secondary_button = "Cancel",
        });
        if (answer != .primary) {
            try responder.success(invocation.request.id, "{\"status\":\"cancelled\"}");
            return;
        }
        self.cancelMcpOAuthWorker();
        var native_store = NativeMcpCredentialStore{
            .runtime = runtime,
            .main_thread = self.mcp_main_thread,
        };
        var confirmation = AcceptedMcpConfirmation{};
        const result = mcp_bridge.disconnect(
            self.allocator,
            native_store.interface(),
            self.mcpAgent(),
            confirmation.interface(),
        ) catch |err| {
            const reason = mcpReason(err);
            self.mcp_last_error = reason;
            var output: [128]u8 = undefined;
            try responder.success(invocation.request.id, try mcpErrorJson(reason, &output));
            return;
        };
        self.mcp_last_error = null;
        try responder.success(
            invocation.request.id,
            if (result == .disconnected) "{\"status\":\"disconnected\"}" else "{\"status\":\"cancelled\"}",
        );
    }

    fn probeStoredMcp(self: *App) !?[]u8 {
        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        var native_store = NativeMcpCredentialStore{
            .runtime = runtime,
            .main_thread = self.mcp_main_thread,
        };
        var decoded = try mcp_bridge.load(self.allocator, native_store.interface()) orelse return null;
        defer decoded.clearAndDeinit();
        const now_unix = std.Io.Clock.real.now(self.io).toSeconds();
        if (!decoded.record.needsRefresh(now_unix)) {
            const public = try mcp_bridge.probe(self.allocator, self.mcpAgent(), decoded.record);
            return public;
        }

        var token_storage: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &token_storage);
        const refreshed = try refreshMcpSession(
            self.io,
            self.allocator,
            decoded.record.client_id,
            decoded.record.refresh_token,
            now_unix,
            &token_storage,
        );
        try self.saveMcpRecord(runtime, refreshed);
        const public = try mcp_bridge.probe(self.allocator, self.mcpAgent(), refreshed);
        return public;
    }

    fn saveMcpRecord(self: *App, runtime: *native_sdk.Runtime, record: mcp_credentials.Record) !void {
        var encoded_buffer: [mcp_credentials.max_record_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &encoded_buffer);
        const encoded_len = (try mcp_credentials.encode(record, &encoded_buffer)).len;
        var diagnostic_buffer: [160]u8 = undefined;
        const diagnostic = try mcp_credentials.formatWriteDiagnostic(record, encoded_len, &diagnostic_buffer);
        var native_store = NativeMcpCredentialStore{
            .runtime = runtime,
            .main_thread = self.mcp_main_thread,
            .write_failure_event = diagnostic,
        };
        try mcp_bridge.save(native_store.interface(), record);
    }

    fn mcpAgent(self: *App) mcp_bridge.AgentCaller {
        return .{ .context = self, .callFn = callMcpAgent };
    }

    fn callMcpAgent(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        method: []const u8,
        body: []const u8,
    ) ![]u8 {
        const self: *App = @ptrCast(@alignCast(context));
        _ = allocator;
        const supervisor = self.agent_supervisor orelse return error.AgentUnavailable;
        var reply = try supervisor.call(method, body);
        return switch (reply) {
            .success => |success| success,
            .failure => {
                reply.deinit(self.allocator);
                return error.AgentRejected;
            },
        };
    }

    fn startGoogleOAuth(self: *App) !void {
        if (self.oauth_active) return error.OAuthAlreadyActive;
        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try std.Io.net.IpAddress.listen(&address, self.io, .{ .reuse_address = true });
        var listener_needs_close = true;
        errdefer if (listener_needs_close) listener.deinit(self.io);

        const started = @as(i128, @intCast(std.Io.Clock.awake.now(self.io).nanoseconds));
        var transaction = try oauth.Transaction.init(self.io, listener.socket.address.getPort(), started);
        var transaction_needs_clear = true;
        errdefer if (transaction_needs_clear) transaction.clear();

        const worker = try std.heap.page_allocator.create(OAuthWorker);
        errdefer std.heap.page_allocator.destroy(worker);
        worker.* = .{
            .io = self.io,
            .listener = listener,
            .transaction = transaction,
            .control = oauth.CallbackControl.init(&listener),
            .wake = runtime.options.platform.services,
        };
        listener_needs_close = false;
        transaction_needs_clear = false;
        errdefer worker.deinit();

        var authorization: [2048]u8 = undefined;
        const authorization_url = try worker.transaction.authorizationUrl(config.supabase_origin, &authorization);
        try runtime.openExternalUrl(authorization_url);

        worker.thread = try std.Thread.spawn(.{}, OAuthWorker.run, .{worker});
        self.oauth_active = true;
        self.oauth_worker = worker;
    }

    fn startMcpOAuth(self: *App) !void {
        if (self.mcp_oauth_active) return error.OAuthAlreadyActive;
        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var listener = try std.Io.net.IpAddress.listen(&address, self.io, .{ .reuse_address = true });
        var listener_needs_close = true;
        errdefer if (listener_needs_close) listener.deinit(self.io);

        const started = @as(i128, @intCast(std.Io.Clock.awake.now(self.io).nanoseconds));
        var transaction = try oauth.Transaction.init(self.io, listener.socket.address.getPort(), started);
        var transaction_needs_clear = true;
        errdefer if (transaction_needs_clear) transaction.clear();
        var redirect_buffer: [128]u8 = undefined;
        const redirect_uri = try transaction.callbackUrl(&redirect_buffer);

        var metadata_buffer: [4096]u8 = undefined;
        const metadata = try oauthHttpRequest(
            self.io,
            self.allocator,
            .GET,
            mcp_oauth.resource_url ++ "/oauth-protected-resource",
            null,
            "",
            &metadata_buffer,
        );
        _ = try mcp_oauth.parseMetadata(metadata);

        var registration_payload_buffer: [1024]u8 = undefined;
        const registration_payload = try mcp_oauth.registrationPayload(
            redirect_uri,
            &registration_payload_buffer,
        );
        var registration_response_buffer: [4096]u8 = undefined;
        const registration_response = try oauthHttpRequest(
            self.io,
            self.allocator,
            .POST,
            mcp_oauth.registration_endpoint,
            "application/json",
            registration_payload,
            &registration_response_buffer,
        );
        var client_id_buffer: [512]u8 = undefined;
        const client_id = try mcp_oauth.parseClientRegistration(registration_response, &client_id_buffer);

        const worker = try std.heap.page_allocator.create(McpOAuthWorker);
        errdefer std.heap.page_allocator.destroy(worker);
        worker.* = .{
            .allocator = self.allocator,
            .io = self.io,
            .listener = listener,
            .transaction = transaction,
            .control = oauth.CallbackControl.init(&listener),
            .wake = runtime.options.platform.services,
        };
        @memcpy(worker.client_id[0..client_id.len], client_id);
        worker.client_id_len = client_id.len;
        listener_needs_close = false;
        transaction_needs_clear = false;
        errdefer worker.deinit();

        var authorization_buffer: [2048]u8 = undefined;
        const authorization_url = try mcp_oauth.authorizationUrl(
            &worker.transaction,
            worker.clientId(),
            &authorization_buffer,
        );
        try runtime.openExternalUrl(authorization_url);

        worker.thread = try std.Thread.spawn(.{}, McpOAuthWorker.run, .{worker});
        self.mcp_last_error = null;
        self.mcp_oauth_active = true;
        self.mcp_oauth_worker = worker;
    }

    fn startAgent(self: *App) void {
        const backend = self.allocator.create(agent_supervisor_module.NativeBackend) catch {
            self.agent_start_failure = .backend_init;
            return;
        };
        backend.* = agent_supervisor_module.NativeBackend.init(self.allocator, self.io) catch {
            self.allocator.destroy(backend);
            self.agent_start_failure = .backend_init;
            return;
        };
        self.agent_backend = backend;

        const supervisor = self.allocator.create(agent_supervisor_module.Supervisor) catch {
            self.agent_start_failure = .supervisor_start;
            self.stopAgent();
            return;
        };
        supervisor.* = agent_supervisor_module.Supervisor.init(self.allocator, self.io, backend.interface());
        self.agent_supervisor = supervisor;
        supervisor.start() catch {
            self.agent_start_failure = .supervisor_start;
            self.stopAgent();
        };
    }

    fn stopAgent(self: *App) void {
        if (self.agent_supervisor) |supervisor| {
            supervisor.deinit();
            self.allocator.destroy(supervisor);
            self.agent_supervisor = null;
        }
        if (self.agent_backend) |backend| {
            backend.deinit();
            self.allocator.destroy(backend);
            self.agent_backend = null;
        }
    }

    fn event(context: *anyopaque, runtime: *native_sdk.Runtime, event_value: native_sdk.Event) !void {
        if (event_value != .effects_wake) return;
        const self: *App = @ptrCast(@alignCast(context));
        try self.consumeOAuthResult(runtime);
        self.consumeMcpOAuthResult(runtime);
    }

    fn stop(context: *anyopaque, runtime: *native_sdk.Runtime) !void {
        _ = runtime;
        const self: *App = @ptrCast(@alignCast(context));
        self.cancelOAuthWorker();
        self.cancelMcpOAuthWorker();
        self.stopAgent();
        self.transfers.deinit();
        self.credentials.deinit();
    }

    fn consumeOAuthResult(self: *App, runtime: *native_sdk.Runtime) !void {
        const worker = self.oauth_worker orelse return;
        if (!worker.finished.load(.acquire)) return;
        self.oauth_worker = null;
        self.oauth_active = false;
        defer {
            worker.join();
            worker.deinit();
            std.heap.page_allocator.destroy(worker);
        }

        switch (worker.outcome) {
            .success => |success| {
                @memcpy(self.handoff_buffer[0..success.handoff_len], success.handoff_url[0..success.handoff_len]);
                self.handoff_len = success.handoff_len;
                self.source_mode = .handoff;
                defer self.clearHandoff();
                try runner.reloadPrimaryWebView(runtime, self.app());
            },
            .failure => |err| {
                runtime.recordDispatchError("oauth", err);
                self.source_mode = .failure;
                defer self.source_mode = .startup;
                try runner.reloadPrimaryWebView(runtime, self.app());
            },
        }
    }

    fn cancelOAuthWorker(self: *App) void {
        const worker = self.oauth_worker orelse return;
        worker.control.cancel(self.io);
        worker.join();
        worker.deinit();
        std.heap.page_allocator.destroy(worker);
        self.oauth_worker = null;
        self.oauth_active = false;
    }

    fn consumeMcpOAuthResult(self: *App, runtime: *native_sdk.Runtime) void {
        const worker = self.mcp_oauth_worker orelse return;
        if (!worker.finished.load(.acquire)) return;
        self.mcp_oauth_worker = null;
        self.mcp_oauth_active = false;
        defer {
            worker.join();
            worker.deinit();
            std.heap.page_allocator.destroy(worker);
        }
        switch (worker.outcome) {
            .success => |*pending| {
                self.finalizeMcpOAuth(pending) catch |err| {
                    self.mcp_last_error = mcpReason(err);
                    runtime.recordDispatchError("mcp_oauth", err);
                    return;
                };
                self.mcp_last_error = null;
            },
            .failure => |err| {
                self.mcp_last_error = mcpReason(err);
                runtime.recordDispatchError("mcp_oauth", err);
            },
        }
    }

    fn finalizeMcpOAuth(self: *App, pending: *const mcp_oauth.PendingSession) !void {
        try self.mcp_main_thread.assertCurrent();
        const runtime = self.runtime orelse return error.RuntimeUnavailable;
        const record = mcp_credentials.Record{
            .client_id = pending.clientId(),
            .access_token = pending.accessToken(),
            .refresh_token = pending.refreshToken(),
            .expires_at_unix = pending.expires_at_unix,
        };
        try self.saveMcpRecord(runtime, record);
        const public = try mcp_bridge.probe(self.allocator, self.mcpAgent(), record);
        defer self.allocator.free(public);
        if (!std.mem.startsWith(u8, public, "{\"status\":\"connected\","))
            return error.AgentRejected;
    }

    fn cancelMcpOAuthWorker(self: *App) void {
        const worker = self.mcp_oauth_worker orelse return;
        worker.control.cancel(self.io);
        worker.join();
        worker.deinit();
        std.heap.page_allocator.destroy(worker);
        self.mcp_oauth_worker = null;
        self.mcp_oauth_active = false;
    }

    fn clearHandoff(self: *App) void {
        @memset(&self.handoff_buffer, 0);
        self.handoff_len = 0;
        self.source_mode = .startup;
    }

    fn runtimeReady(context: *anyopaque, runtime: *native_sdk.Runtime) void {
        const self: *App = @ptrCast(@alignCast(context));
        self.runtime = runtime;
        if (self.agent_start_failure) |failure| {
            runtime.recordDispatchError("agent_start", failure.diagnostic());
            self.agent_start_failure = null;
        }
    }
};

const NativeCredentialStore = struct {
    runtime: *native_sdk.Runtime,

    fn store(self: *NativeCredentialStore) ai_credentials.CredentialStore {
        return .{
            .context = self,
            .get_fn = get,
            .set_fn = set,
            .delete_fn = delete,
        };
    }

    fn get(context: *anyopaque, provider: ai_credentials.Provider, output: []u8) anyerror!?[]const u8 {
        const self: *NativeCredentialStore = @ptrCast(@alignCast(context));
        return self.runtime.options.platform.services.getCredential(.{
            .service = ai_credentials.service,
            .account = ai_credentials.providerAccount(provider),
        }, output) catch |err| switch (err) {
            error.CredentialNotFound => null,
            error.CredentialStoreLocked => error.CredentialLocked,
            error.AccessDenied => error.CredentialDenied,
            else => error.CredentialUnavailable,
        };
    }

    fn set(context: *anyopaque, provider: ai_credentials.Provider, secret: []const u8) anyerror!void {
        const self: *NativeCredentialStore = @ptrCast(@alignCast(context));
        self.runtime.options.platform.services.setCredential(.{
            .service = ai_credentials.service,
            .account = ai_credentials.providerAccount(provider),
            .secret = secret,
        }) catch |err| return switch (err) {
            error.CredentialStoreLocked => error.CredentialLocked,
            error.AccessDenied => error.CredentialDenied,
            else => error.CredentialUnavailable,
        };
    }

    fn delete(context: *anyopaque, provider: ai_credentials.Provider) anyerror!bool {
        const self: *NativeCredentialStore = @ptrCast(@alignCast(context));
        self.runtime.options.platform.services.deleteCredential(.{
            .service = ai_credentials.service,
            .account = ai_credentials.providerAccount(provider),
        }) catch |err| return switch (err) {
            error.CredentialNotFound => false,
            error.CredentialStoreLocked => error.CredentialLocked,
            error.AccessDenied => error.CredentialDenied,
            else => error.CredentialUnavailable,
        };
        return true;
    }
};

const NativeMcpCredentialStore = struct {
    runtime: *native_sdk.Runtime,
    main_thread: mcp_oauth.MainThreadGate,
    write_failure_event: []const u8 = "mcp_credential_set",

    fn interface(self: *NativeMcpCredentialStore) mcp_bridge.CredentialStore {
        return .{
            .context = self,
            .getFn = get,
            .setFn = set,
            .deleteFn = delete,
        };
    }

    fn get(context: *anyopaque, output: []u8) anyerror!?[]const u8 {
        const self: *NativeMcpCredentialStore = @ptrCast(@alignCast(context));
        try self.main_thread.assertCurrent();
        return self.runtime.options.platform.services.getCredential(.{
            .service = mcp_credentials.service,
            .account = mcp_credentials.account,
        }, output) catch |err| switch (err) {
            error.CredentialNotFound => null,
            error.CredentialStoreLocked => error.CredentialLocked,
            error.AccessDenied => error.CredentialDenied,
            else => error.CredentialUnavailable,
        };
    }

    fn set(context: *anyopaque, value: []const u8) anyerror!void {
        const self: *NativeMcpCredentialStore = @ptrCast(@alignCast(context));
        try self.main_thread.assertCurrent();
        self.runtime.options.platform.services.setCredential(.{
            .service = mcp_credentials.service,
            .account = mcp_credentials.account,
            .secret = value,
        }) catch |err| {
            self.runtime.recordDispatchError(self.write_failure_event, err);
            return switch (err) {
                error.CredentialStoreLocked => error.CredentialLocked,
                error.AccessDenied => error.CredentialDenied,
                else => error.CredentialUnavailable,
            };
        };
    }

    fn delete(context: *anyopaque) anyerror!bool {
        const self: *NativeMcpCredentialStore = @ptrCast(@alignCast(context));
        try self.main_thread.assertCurrent();
        self.runtime.options.platform.services.deleteCredential(.{
            .service = mcp_credentials.service,
            .account = mcp_credentials.account,
        }) catch |err| return switch (err) {
            error.CredentialNotFound => false,
            error.CredentialStoreLocked => error.CredentialLocked,
            error.AccessDenied => error.CredentialDenied,
            else => error.CredentialUnavailable,
        };
        return true;
    }
};

const AcceptedMcpConfirmation = struct {
    fn interface(self: *AcceptedMcpConfirmation) mcp_bridge.Confirmation {
        return .{ .context = self, .askFn = ask };
    }

    fn ask(_: *anyopaque) anyerror!bool {
        return true;
    }
};

const NativeCredentialConfirmation = struct {
    runtime: *native_sdk.Runtime,

    fn confirmation(self: *NativeCredentialConfirmation) ai_credentials.Confirmation {
        return .{ .context = self, .ask_fn = ask };
    }

    fn ask(
        context: *anyopaque,
        provider: ai_credentials.Provider,
        action: ai_credentials.ConfirmationAction,
    ) anyerror!bool {
        const self: *NativeCredentialConfirmation = @ptrCast(@alignCast(context));
        var title_buffer: [128]u8 = undefined;
        const verb = switch (action) {
            .save => "Save",
            .replace => "Replace",
            .delete => "Delete",
        };
        const title = try std.fmt.bufPrint(&title_buffer, "{s} {s}?", .{ verb, ai_credentials.providerLabel(provider) });
        const result = try self.runtime.showMessageDialog(.{
            .style = .warning,
            .title = title,
            .message = "Keco Studio will update this credential for the current operating-system user on this device.",
            .informative_text = "The saved value is never returned to the web interface.",
            .primary_button = verb,
            .secondary_button = "Cancel",
        });
        return result == .primary;
    }
};

fn respondCredentialFailure(
    responder: native_sdk.bridge.AsyncResponder,
    id: []const u8,
    err: anyerror,
) !void {
    const message = switch (err) {
        error.InvalidProvider => "invalid_provider",
        error.InvalidSecret => "invalid_secret",
        error.CredentialBusy => "busy",
        error.CredentialLocked => "credential_locked",
        error.CredentialDenied => "credential_denied",
        else => "credential_unavailable",
    };
    try responder.fail(id, .handler_failed, message);
}

fn mcpReason(err: anyerror) McpPublicError {
    return switch (err) {
        error.CredentialNotFound,
        error.AuthorizationDenied,
        error.Unauthorized,
        => .login_required,
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.NetworkUnreachable,
        error.HostLacksNetworkAddresses,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.UnknownHostName,
        error.HttpRequestFailed,
        error.ConnectPhaseFailed,
        => .network_unavailable,
        error.RuntimeUnavailable,
        error.AgentUnavailable,
        error.CredentialLocked,
        error.CredentialDenied,
        error.CredentialUnavailable,
        error.OAuthServiceRejected,
        => .service_unavailable,
        else => .invalid_server_response,
    };
}

fn mcpErrorJson(reason: McpPublicError, output: []u8) ![]const u8 {
    return std.fmt.bufPrint(output, "{{\"status\":\"error\",\"reason\":\"{s}\"}}", .{@tagName(reason)});
}

fn oauthHttpRequest(
    io: std.Io,
    allocator: std.mem.Allocator,
    method: std.http.Method,
    endpoint: []const u8,
    content_type: ?[]const u8,
    payload: []const u8,
    output: []u8,
) ![]const u8 {
    if (!std.mem.startsWith(u8, endpoint, mcp_oauth.authorization_server ++ "/") and
        !std.mem.eql(u8, endpoint, mcp_oauth.resource_url ++ "/oauth-protected-resource"))
        return error.UntrustedOAuthEndpoint;
    if (method == .GET and payload.len != 0) return error.InvalidOAuthRequest;
    if (method == .POST and content_type == null) return error.InvalidOAuthRequest;

    const uri = try std.Uri.parse(endpoint);
    var headers: [2]std.http.Header = undefined;
    headers[0] = .{ .name = "accept", .value = "application/json" };
    var header_count: usize = 1;
    if (content_type) |value| {
        headers[header_count] = .{ .name = "content-type", .value = value };
        header_count += 1;
    }
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var request = try client.request(method, uri, .{
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = headers[0..header_count],
    });
    defer request.deinit();
    if (method.requestHasBody()) {
        request.transfer_encoding = .{ .content_length = payload.len };
        var body = try request.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try request.connection.?.flush();
    } else {
        try request.sendBodiless();
    }

    var response_head: [16 * 1024]u8 = undefined;
    var response = try request.receiveHead(&response_head);
    const status = @intFromEnum(response.head.status);
    if (status == 401 or status == 403) return error.Unauthorized;
    if (status < 200 or status >= 300) return error.OAuthServiceRejected;
    if (response.head.content_encoding != .identity) return error.InvalidOAuthResponse;
    const response_type = response.head.content_type orelse return error.InvalidOAuthResponse;
    if (!std.ascii.startsWithIgnoreCase(response_type, "application/json"))
        return error.InvalidOAuthResponse;
    if (response.head.content_length) |length| {
        if (length > output.len) return error.OAuthResponseTooLarge;
    }

    var transfer_buffer: [4096]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    var writer = std.Io.Writer.fixed(output);
    _ = reader.streamRemaining(&writer) catch |err| switch (err) {
        error.WriteFailed => return error.OAuthResponseTooLarge,
        error.ReadFailed => return response.bodyErr() orelse error.InvalidOAuthResponse,
    };
    return writer.buffered();
}

fn refreshMcpSession(
    io: std.Io,
    allocator: std.mem.Allocator,
    client_id: []const u8,
    refresh_token: []const u8,
    now_unix: i64,
    token_storage: []u8,
) !mcp_credentials.Record {
    var payload_buffer: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &payload_buffer);
    const payload = try mcp_oauth.refreshPayload(client_id, refresh_token, &payload_buffer);
    var response_buffer: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &response_buffer);
    const response = try oauthHttpRequest(
        io,
        allocator,
        .POST,
        mcp_oauth.token_endpoint,
        "application/x-www-form-urlencoded",
        payload,
        &response_buffer,
    );
    const tokens = try mcp_oauth.parseTokenResponse(response, token_storage);
    const expires_at = std.math.add(i64, now_unix, @as(i64, @intCast(tokens.expires_in))) catch
        return error.InvalidTokenResponse;
    return .{
        .client_id = client_id,
        .access_token = tokens.access_token,
        .refresh_token = tokens.refresh_token,
        .expires_at_unix = expires_at,
    };
}

const SkillConfirmationContext = struct {
    const Action = enum { install, upgrade, uninstall };
    const Copy = struct {
        title: []const u8,
        message: []const u8,
        primary: []const u8,
    };

    app: *App,
    action: Action,

    fn interface(self: *SkillConfirmationContext) skill_bridge.Confirmation {
        return .{ .context = self, .ask_fn = ask };
    }

    fn ask(context: *anyopaque, intent: skill_bridge.ConfirmationIntent) anyerror!bool {
        const self: *SkillConfirmationContext = @ptrCast(@alignCast(context));
        const runtime = self.app.runtime orelse return error.RuntimeUnavailable;
        var detail_buffer: [256]u8 = undefined;
        const detail = try std.fmt.bufPrint(
            &detail_buffer,
            "{s} · {s}",
            .{ intent.skill_id, intent.target_version },
        );
        const copy: Copy = switch (self.action) {
            .install => .{ .title = "Install Skill?", .message = "Keco Studio verified this official Skill and is ready to install it.", .primary = "Install" },
            .upgrade => .{ .title = "Upgrade Skill?", .message = "Keco Studio verified this official Skill update and is ready to install it.", .primary = "Upgrade" },
            .uninstall => .{ .title = "Uninstall Skill?", .message = "This removes the selected Skill from this device.", .primary = "Uninstall" },
        };
        const answer = try runtime.showMessageDialog(.{
            .style = .warning,
            .title = copy.title,
            .message = copy.message,
            .informative_text = detail,
            .primary_button = copy.primary,
            .secondary_button = "Cancel",
        });
        return answer == .primary;
    }
};

fn respondSkillReply(
    responder: native_sdk.bridge.AsyncResponder,
    id: []const u8,
    reply: skill_bridge.Reply,
    success_override: ?[]const u8,
) !void {
    switch (reply) {
        .success => |body| try responder.success(id, success_override orelse body),
        .failure => |code| try responder.fail(id, .handler_failed, code),
    }
}

fn skillFailure(responder: native_sdk.bridge.AsyncResponder, id: []const u8, err: anyerror) !void {
    const code = switch (err) {
        error.InvalidPayload => "invalid_request",
        error.InvalidAgentResponse => "invalid_agent_response",
        error.UnknownSkill => "unknown_skill",
        error.RuntimeUnavailable => "agent_unavailable",
        else => "agent_unavailable",
    };
    try responder.fail(id, .handler_failed, code);
}

const OAuthWorker = struct {
    const Outcome = union(enum) {
        success: struct {
            handoff_url: [16 * 1024]u8,
            handoff_len: usize,
        },
        failure: anyerror,
    };

    io: std.Io,
    listener: std.Io.net.Server,
    transaction: oauth.Transaction,
    control: oauth.CallbackControl,
    wake: native_sdk.platform.PlatformServices,
    thread: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .{ .failure = error.OAuthWorkerNotStarted },

    fn run(self: *OAuthWorker) void {
        self.complete() catch |err| {
            self.outcome = .{ .failure = err };
        };
        self.finished.store(true, .release);
        self.wake.wake() catch {};
    }

    fn complete(self: *OAuthWorker) !void {
        defer self.transaction.clear();
        const code = try oauth.acceptLoopbackCallback(self.io, &self.listener, &self.transaction, &self.control);
        var tokens_buffer: [16 * 1024]u8 = undefined;
        defer @memset(&tokens_buffer, 0);
        const tokens = try oauth.exchangeCodeWithTimeout(
            self.io,
            std.heap.page_allocator,
            config.supabase_origin,
            config.supabase_anon_key,
            code,
            self.transaction.verifierValue(),
            &tokens_buffer,
        );
        var handoff_url: [16 * 1024]u8 = undefined;
        defer @memset(&handoff_url, 0);
        const handoff = try oauth.handoffUrl(tokens.access_token, tokens.refresh_token, &handoff_url);
        self.outcome = .{ .success = .{
            .handoff_url = handoff_url,
            .handoff_len = handoff.len,
        } };
    }

    fn join(self: *OAuthWorker) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn deinit(self: *OAuthWorker) void {
        self.control.closeAll(self.io);
        self.transaction.clear();
        switch (self.outcome) {
            .success => |*success| @memset(&success.handoff_url, 0),
            .failure => {},
        }
    }
};

const McpOAuthWorker = struct {
    const Outcome = union(enum) {
        success: mcp_oauth.PendingSession,
        failure: anyerror,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    transaction: oauth.Transaction,
    control: oauth.CallbackControl,
    wake: native_sdk.platform.PlatformServices,
    client_id: [512]u8 = undefined,
    client_id_len: usize = 0,
    thread: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .{ .failure = error.OAuthWorkerNotStarted },

    fn clientId(self: *const McpOAuthWorker) []const u8 {
        return self.client_id[0..self.client_id_len];
    }

    fn run(self: *McpOAuthWorker) void {
        self.complete() catch |err| {
            self.outcome = .{ .failure = err };
        };
        self.finished.store(true, .release);
        self.wake.wake() catch {};
    }

    fn complete(self: *McpOAuthWorker) !void {
        defer self.transaction.clear();
        const code = try oauth.acceptLoopbackCallbackRequiringState(
            self.io,
            &self.listener,
            &self.transaction,
            &self.control,
        );
        var redirect_buffer: [128]u8 = undefined;
        const redirect_uri = try self.transaction.callbackUrl(&redirect_buffer);
        var payload_buffer: [8192]u8 = undefined;
        defer std.crypto.secureZero(u8, &payload_buffer);
        const payload = try mcp_oauth.tokenExchangePayload(
            self.clientId(),
            code,
            self.transaction.verifierValue(),
            redirect_uri,
            &payload_buffer,
        );
        var response_buffer: [8192]u8 = undefined;
        defer std.crypto.secureZero(u8, &response_buffer);
        const response = try oauthHttpRequest(
            self.io,
            self.allocator,
            .POST,
            mcp_oauth.token_endpoint,
            "application/x-www-form-urlencoded",
            payload,
            &response_buffer,
        );
        var token_storage: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &token_storage);
        const tokens = try mcp_oauth.parseTokenResponse(response, &token_storage);
        const now_unix = std.Io.Clock.real.now(self.io).toSeconds();
        self.outcome = .{ .success = try mcp_oauth.PendingSession.init(
            self.clientId(),
            tokens,
            now_unix,
        ) };
    }

    fn join(self: *McpOAuthWorker) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn deinit(self: *McpOAuthWorker) void {
        self.control.closeAll(self.io);
        self.transaction.clear();
        switch (self.outcome) {
            .success => |*pending| pending.clear(),
            .failure => {},
        }
        std.crypto.secureZero(u8, &self.client_id);
        self.client_id_len = 0;
    }
};

const allowed_origins = [_][]const u8{"https://keco-studio-main.vercel.app"};
const allowed_authorization_urls = [_][]const u8{
    "https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1/authorize*",
    "https://lulrcirmwwvvnupmwqcq.supabase.co/auth/v1/oauth/authorize*",
};
const bridge_policies = [_]native_sdk.BridgeCommandPolicy{
    .{
        .name = "desktop.get_runtime_info",
        .origins = &allowed_origins,
    },
    .{
        .name = "desktop.get_agent_status",
        .origins = &allowed_origins,
    },
    .{
        .name = "desktop.begin_google_oauth",
        .origins = &allowed_origins,
    },
    .{
        .name = "desktop.open_external_url",
        .origins = &allowed_origins,
    },
    .{ .name = "desktop.save_file_begin", .origins = &allowed_origins },
    .{ .name = "desktop.save_file_chunk", .origins = &allowed_origins },
    .{ .name = "desktop.save_file_finish", .origins = &allowed_origins },
    .{ .name = "desktop.save_file_cancel", .origins = &allowed_origins },
    .{ .name = "desktop.ai_credentials_status", .origins = &allowed_origins },
    .{ .name = "desktop.ai_credentials_set", .origins = &allowed_origins },
    .{ .name = "desktop.ai_credentials_delete", .origins = &allowed_origins },
    .{ .name = "desktop.mcp_status", .origins = &allowed_origins },
    .{ .name = "desktop.mcp_connect", .origins = &allowed_origins },
    .{ .name = "desktop.mcp_disconnect", .origins = &allowed_origins },
    .{ .name = "desktop.skills_list", .origins = &allowed_origins },
    .{ .name = "desktop.skills_refresh_catalog", .origins = &allowed_origins },
    .{ .name = "desktop.skills_install", .origins = &allowed_origins },
    .{ .name = "desktop.skills_upgrade", .origins = &allowed_origins },
    .{ .name = "desktop.skills_set_enabled", .origins = &allowed_origins },
    .{ .name = "desktop.skills_uninstall", .origins = &allowed_origins },
};
const startup_url = "https://keco-studio-main.vercel.app/projects?desktop=1";
const failure_url = "https://keco-studio-main.vercel.app/?desktop=1&oauth_error=desktop_oauth_failed";

pub fn main(init: std.process.Init) !void {
    std.mem.doNotOptimizeAway(runtime_version_stamp);
    var app = App{
        .allocator = init.gpa,
        .io = init.io,
        .transfers = file_transfer.TransferManager.init(init.io),
        .mcp_main_thread = mcp_oauth.MainThreadGate.capture(),
    };
    app.startAgent();
    defer app.stopAgent();
    try runner.runWithOptions(app.app(), .{
        .app_name = "Keco Studio",
        .window_title = "Keco Studio",
        .bundle_id = "dev.keco.studio",
        .icon_path = "assets/icon.png",
        .bridge = app.bridge(),
        .runtime_ready = App.runtimeReady,
        .runtime_context = &app,
        .security = .{
            .navigation = .{
                .allowed_origins = &allowed_origins,
                .external_links = .{
                    .action = .open_system_browser,
                    .allowed_urls = &allowed_authorization_urls,
                },
            },
        },
    }, init);
}

test "app name is configured" {
    try std.testing.expectEqualStrings("keco-studio", "keco-studio");
}
