const std = @import("std");
const protocol = @import("protocol");

pub const Method = enum {
    skills_list,
    skills_refresh,
    skills_prepare_install,
    skills_prepare_upgrade,
    skills_approve,
    skills_cancel,
    skills_set_enabled,
    skills_uninstall,
    mcp_probe,
    mcp_status,
    mcp_disconnect,

    pub fn parse(name: []const u8) ?Method {
        const names = .{
            .{ "skills.list", Method.skills_list },
            .{ "skills.refresh", Method.skills_refresh },
            .{ "skills.prepare_install", Method.skills_prepare_install },
            .{ "skills.prepare_upgrade", Method.skills_prepare_upgrade },
            .{ "skills.approve", Method.skills_approve },
            .{ "skills.cancel", Method.skills_cancel },
            .{ "skills.set_enabled", Method.skills_set_enabled },
            .{ "skills.uninstall", Method.skills_uninstall },
            .{ "mcp.probe", Method.mcp_probe },
            .{ "mcp.status", Method.mcp_status },
            .{ "mcp.disconnect", Method.mcp_disconnect },
        };
        inline for (names) |entry| {
            if (std.mem.eql(u8, name, entry[0])) return entry[1];
        }
        return null;
    }
};

pub const SkillService = struct {
    context: *anyopaque,
    recoverFn: *const fn (*anyopaque) anyerror!void,
    dispatchFn: *const fn (*anyopaque, Method, []const u8) anyerror![]const u8,

    fn recover(self: SkillService) !void {
        return self.recoverFn(self.context);
    }

    fn dispatch(self: SkillService, method: Method, body: []const u8) ![]const u8 {
        return self.dispatchFn(self.context, method, body);
    }
};

pub const KecoAgent = struct {
    allocator: std.mem.Allocator,
    session: protocol.Session,
    service: SkillService,
    started: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        secret: [protocol.secret_length]u8,
        service: SkillService,
    ) KecoAgent {
        return .{
            .allocator = allocator,
            .session = protocol.Session.init(secret),
            .service = service,
        };
    }

    pub fn deinit(self: *KecoAgent) void {
        std.crypto.secureZero(u8, &self.session.secret);
        self.* = undefined;
    }

    pub fn start(self: *KecoAgent) !void {
        if (self.started) return;
        try self.service.recover();
        self.started = true;
    }

    pub fn handle(self: *KecoAgent, frame: []const u8, now_ns: i128) ![]u8 {
        if (!self.started) return error.AgentUnavailable;
        var decoded = try self.session.decodeAndAccept(self.allocator, frame);
        defer decoded.deinit();
        const method = Method.parse(decoded.method) orelse return error.UnknownMethod;
        if (method == .skills_approve) {
            validateApproval(decoded.body, now_ns) catch |err| {
                return self.encodeFailure(decoded.request_id, err);
            };
        }
        const response_body = self.service.dispatch(method, decoded.body) catch |err| {
            return self.encodeFailure(decoded.request_id, err);
        };
        if (!validJsonObject(response_body)) return error.InvalidServiceResponse;
        const success = try std.fmt.allocPrint(
            self.allocator,
            "{{\"requestId\":{d},\"ok\":true,\"body\":{s}}}",
            .{ decoded.request_id, response_body },
        );
        defer self.allocator.free(success);
        return protocol.encode(
            self.allocator,
            self.session.secret,
            decoded.request_id,
            "response",
            success,
        );
    }

    fn encodeFailure(self: *KecoAgent, request_id: u64, err: anyerror) ![]u8 {
        const failure = try std.fmt.allocPrint(
            self.allocator,
            "{{\"requestId\":{d},\"ok\":false,\"error\":\"{s}\"}}",
            .{ request_id, stableErrorCode(err) },
        );
        defer self.allocator.free(failure);
        return protocol.encode(
            self.allocator,
            self.session.secret,
            request_id,
            "response",
            failure,
        );
    }
};

const approval_lifetime_ns: i128 = 2 * std.time.ns_per_min;

fn validateApproval(body: []const u8, now_ns: i128) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, body, .{
        .max_value_len = 4096,
    }) catch return error.InvalidApproval;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidApproval;
    const object = parsed.value.object;
    if (object.count() != 3 or !object.contains("operationId") or
        !object.contains("manifestDigest") or !object.contains("expiresAtNs")) return error.InvalidApproval;
    const operation_id = stringField(object, "operationId") catch return error.InvalidApproval;
    if (operation_id.len != 32 or !lowerHex(operation_id)) return error.InvalidApproval;
    const digest = stringField(object, "manifestDigest") catch return error.InvalidApproval;
    if (digest.len != 71 or !std.mem.startsWith(u8, digest, "sha256:") or !lowerHex(digest[7..]))
        return error.InvalidApproval;
    const expiry = object.get("expiresAtNs").?;
    if (expiry != .integer or expiry.integer < 0) return error.InvalidApproval;
    const expires_at: i128 = expiry.integer;
    if (expires_at < now_ns) return error.ApprovalExpired;
    if (expires_at > now_ns + approval_lifetime_ns) return error.InvalidApproval;
}

fn lowerHex(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (!(std.ascii.isDigit(byte) or byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.InvalidApproval;
    if (value != .string or !std.unicode.utf8ValidateSlice(value.string))
        return error.InvalidApproval;
    return value.string;
}

fn stableErrorCode(err: anyerror) []const u8 {
    return switch (err) {
        error.CatalogUnavailable, error.HttpStatusRejected, error.ResponseTooLarge => "catalog_unavailable",
        error.CatalogReplayed, error.CatalogEquivocation => "catalog_replayed",
        error.UnknownSkill => "unknown_skill",
        error.InvalidSignature, error.InvalidCatalogSignature, error.InvalidPackageSignature => "invalid_signature",
        error.HashMismatch => "hash_mismatch",
        error.InvalidPackage,
        error.InvalidRequest,
        error.FileDigestMismatch,
        error.MissingManifest,
        error.ManifestTooLarge,
        error.PackageIdentityMismatch,
        error.UndeclaredFile,
        error.MissingFile,
        error.InvalidManifest,
        error.InvalidSkillMarkdown,
        error.SkillNameMismatch,
        => "invalid_package",
        error.IncompatibleRuntime => "incompatible_runtime",
        error.MissingDependency => "missing_dependency",
        error.PermissionDenied, error.ApprovalExpired, error.InvalidApproval => "permission_denied",
        error.DiskFull => "disk_full",
        error.OperationBusy => "operation_busy",
        error.Cancelled => "cancelled",
        error.RecoveryRequired => "recovery_required",
        else => "agent_unavailable",
    };
}

fn validJsonObject(bytes: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, bytes, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object;
}
