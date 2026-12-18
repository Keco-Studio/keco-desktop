const std = @import("std");

pub const max_agent_response_bytes = 256 * 1024;
pub const max_skill_field_bytes = 256;

pub const UnavailableReason = enum {
    agent_unavailable,
    invalid_agent_response,
};

const Skill = struct {
    id: []const u8,
    activeVersion: []const u8,
    enabled: bool,
    status: []const u8,
};

const AgentReply = struct {
    skills: []const Skill,
};

const ConnectedResponse = struct {
    status: []const u8 = "connected",
    skillsRuntime: []const u8 = "available",
    skills: []const Skill,
};

pub fn mapAgentReply(allocator: std.mem.Allocator, reply: []const u8) ![]u8 {
    if (reply.len > max_agent_response_bytes) return error.AgentResponseTooLarge;
    if (!std.unicode.utf8ValidateSlice(reply)) return error.InvalidAgentResponse;

    var parsed = std.json.parseFromSlice(AgentReply, allocator, reply, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .max_value_len = max_agent_response_bytes,
    }) catch return error.InvalidAgentResponse;
    defer parsed.deinit();

    try validateSkills(parsed.value.skills);
    return std.json.Stringify.valueAlloc(allocator, ConnectedResponse{
        .skills = parsed.value.skills,
    }, .{});
}

pub fn unavailable(reason: UnavailableReason) []const u8 {
    return switch (reason) {
        .agent_unavailable => "{\"status\":\"unavailable\",\"skillsRuntime\":\"unavailable\",\"reason\":\"agent_unavailable\"}",
        .invalid_agent_response => "{\"status\":\"unavailable\",\"skillsRuntime\":\"unavailable\",\"reason\":\"invalid_agent_response\"}",
    };
}

fn validateSkills(skills: []const Skill) !void {
    for (skills, 0..) |skill, index| {
        try validateField(skill.id);
        try validateField(skill.activeVersion);
        try validateField(skill.status);

        for (skills[0..index]) |previous| {
            if (std.mem.eql(u8, previous.id, skill.id)) return error.InvalidAgentResponse;
        }
    }
}

fn validateField(value: []const u8) !void {
    if (value.len == 0 or value.len > max_skill_field_bytes or !std.unicode.utf8ValidateSlice(value)) {
        return error.InvalidAgentResponse;
    }
}
