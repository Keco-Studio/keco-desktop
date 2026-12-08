const std = @import("std");

pub const max_file_bytes: u64 = 64 * 1024 * 1024;
pub const max_chunk_bytes: usize = 256 * 1024;
const transfer_id_bytes: usize = 16;
const transfer_id_chars: usize = transfer_id_bytes * 2;

pub const BeginResult = union(enum) {
    cancelled,
    started: struct {
        transfer_id: []const u8,
    },
};

const ActiveTransfer = struct {
    atomic: std.Io.File.Atomic,
    total_bytes: u64,
    written_bytes: u64 = 0,
};

pub const TransferManager = struct {
    io: std.Io,
    active: ?ActiveTransfer = null,
    destination_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    destination_len: usize = 0,
    transfer_id: [transfer_id_chars]u8 = undefined,

    pub fn init(io: std.Io) TransferManager {
        return .{ .io = io };
    }

    pub fn hasActiveTransfer(self: *const TransferManager) bool {
        return self.active != null;
    }

    pub fn begin(
        self: *TransferManager,
        selected_path: ?[]const u8,
        suggested_name: []const u8,
        mime_type: []const u8,
        total_bytes: u64,
    ) !BeginResult {
        try validateMetadata(suggested_name, mime_type, total_bytes);
        if (self.active != null) return error.TransferBusy;
        const destination = selected_path orelse return .cancelled;
        if (destination.len == 0 or destination.len > self.destination_buffer.len) return error.InvalidDestination;

        @memcpy(self.destination_buffer[0..destination.len], destination);
        self.destination_len = destination.len;
        var random_bytes: [transfer_id_bytes]u8 = undefined;
        try self.io.randomSecure(&random_bytes);
        self.transfer_id = std.fmt.bytesToHex(random_bytes, .lower);

        self.active = .{
            .atomic = try std.Io.Dir.cwd().createFileAtomic(
                self.io,
                self.destination_buffer[0..self.destination_len],
                .{ .replace = true },
            ),
            .total_bytes = total_bytes,
        };
        return .{ .started = .{ .transfer_id = &self.transfer_id } };
    }

    pub fn appendChunk(self: *TransferManager, transfer_id: []const u8, offset: u64, encoded: []const u8) !void {
        errdefer self.abort();
        const active = if (self.active) |*value| value else return error.NoActiveTransfer;
        if (!std.mem.eql(u8, transfer_id, &self.transfer_id)) return error.InvalidTransferId;
        if (offset != active.written_bytes) return error.OffsetMismatch;

        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.InvalidChunk;
        if (decoded_len > max_chunk_bytes) return error.ChunkTooLarge;
        const decoded_len_u64: u64 = @intCast(decoded_len);
        if (active.written_bytes + decoded_len_u64 > active.total_bytes) return error.SizeOverflow;
        var decoded: [max_chunk_bytes]u8 = undefined;
        std.base64.standard.Decoder.decode(decoded[0..decoded_len], encoded) catch return error.InvalidChunk;
        try active.atomic.file.writePositionalAll(self.io, decoded[0..decoded_len], active.written_bytes);
        active.written_bytes += decoded_len_u64;
    }

    pub fn finish(self: *TransferManager, transfer_id: []const u8) !void {
        errdefer self.abort();
        const active = if (self.active) |*value| value else return error.NoActiveTransfer;
        if (!std.mem.eql(u8, transfer_id, &self.transfer_id)) return error.InvalidTransferId;
        if (active.written_bytes != active.total_bytes) return error.IncompleteTransfer;

        var completed = self.active.?;
        self.active = null;
        defer completed.atomic.deinit(self.io);
        try completed.atomic.file.sync(self.io);
        try completed.atomic.replace(self.io);
        self.clearSensitiveState();
    }

    pub fn cancel(self: *TransferManager, transfer_id: []const u8) !void {
        if (self.active == null) return error.NoActiveTransfer;
        if (!std.mem.eql(u8, transfer_id, &self.transfer_id)) {
            self.abort();
            return error.InvalidTransferId;
        }
        self.abort();
    }

    pub fn deinit(self: *TransferManager) void {
        self.abort();
    }

    pub fn abortActive(self: *TransferManager) void {
        self.abort();
    }

    fn abort(self: *TransferManager) void {
        if (self.active) |*active| active.atomic.deinit(self.io);
        self.active = null;
        self.clearSensitiveState();
    }

    fn clearSensitiveState(self: *TransferManager) void {
        @memset(&self.destination_buffer, 0);
        @memset(&self.transfer_id, 0);
        self.destination_len = 0;
    }
};

pub fn validateMetadata(suggested_name: []const u8, mime_type: []const u8, total_bytes: u64) !void {
    if (suggested_name.len == 0 or suggested_name.len > 255) return error.InvalidFilename;
    for (suggested_name) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '/' or byte == '\\') return error.InvalidFilename;
    }
    if (mime_type.len > 128) return error.InvalidMimeType;
    for (mime_type) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidMimeType;
    if (total_bytes > max_file_bytes) return error.FileTooLarge;
}
