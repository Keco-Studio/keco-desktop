const std = @import("std");
const portable_path = @import("portable_path");

test "portable collisions are platform independent" {
    var set = portable_path.CollisionSet.init(std.testing.allocator);
    defer set.deinit();
    try set.add(try portable_path.PortablePath.parse("references/Readme.md"));
    try std.testing.expectError(error.PortablePathCollision,
        set.add(try portable_path.PortablePath.parse("references/README.md")));
}

test "portable paths reject traversal and Windows alternate streams" {
    try std.testing.expectError(error.InvalidPackagePath, portable_path.PortablePath.parse("../escape"));
    try std.testing.expectError(error.InvalidPackagePath, portable_path.PortablePath.parse("docs/readme.md:secret"));
}

test "portable paths reject reserved names trailing punctuation and invalid UTF-8" {
    try std.testing.expectError(error.InvalidPackagePath, portable_path.PortablePath.parse("assets/CON.txt"));
    try std.testing.expectError(error.InvalidPackagePath, portable_path.PortablePath.parse("docs/name."));
    try std.testing.expectError(error.InvalidPackagePath, portable_path.PortablePath.parse("docs/name "));
    try std.testing.expectError(error.InvalidPackagePath, portable_path.PortablePath.parse("bad\xffname"));
}

test "portable collisions normalize canonical Unicode forms" {
    var set = portable_path.CollisionSet.init(std.testing.allocator);
    defer set.deinit();
    try set.add(try portable_path.PortablePath.parse("references/é.md"));
    try std.testing.expectError(error.PortablePathCollision,
        set.add(try portable_path.PortablePath.parse("references/é.md")));
}
