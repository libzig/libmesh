const std = @import("std");

pub const ProtocolVersion = struct {
    major: u16,
    minor: u16,
    patch: u16 = 0,

    pub fn compare(a: ProtocolVersion, b: ProtocolVersion) std.math.Order {
        if (a.major < b.major) return .lt;
        if (a.major > b.major) return .gt;
        if (a.minor < b.minor) return .lt;
        if (a.minor > b.minor) return .gt;
        if (a.patch < b.patch) return .lt;
        if (a.patch > b.patch) return .gt;
        return .eq;
    }
};

pub const current = ProtocolVersion{ .major = 0, .minor = 1, .patch = 0 };

/// Encode version as 6 bytes (3x u16 big-endian).
pub fn encode(self: ProtocolVersion, buf: *[6]u8) void {
    std.mem.writeInt(u16, buf[0..2], self.major, .big);
    std.mem.writeInt(u16, buf[2..4], self.minor, .big);
    std.mem.writeInt(u16, buf[4..6], self.patch, .big);
}

/// Decode version from 6 bytes.
pub fn decode(buf: *const [6]u8) ProtocolVersion {
    return .{
        .major = std.mem.readInt(u16, buf[0..2], .big),
        .minor = std.mem.readInt(u16, buf[2..4], .big),
        .patch = std.mem.readInt(u16, buf[4..6], .big),
    };
}

/// Check if a remote version is compatible with the local version.
/// Compatible means same major version.
pub fn isCompatible(local: ProtocolVersion, remote: ProtocolVersion) bool {
    return local.major == remote.major;
}

test "version comparison is lexicographic over semantic fields" {
    const older = ProtocolVersion{ .major = 0, .minor = 0, .patch = 9 };
    const newer = ProtocolVersion{ .major = 0, .minor = 1, .patch = 0 };
    try std.testing.expectEqual(std.math.Order.lt, ProtocolVersion.compare(older, newer));
    try std.testing.expectEqual(std.math.Order.eq, ProtocolVersion.compare(current, newer));
}

test "version encode decode roundtrip" {
    var buf: [6]u8 = undefined;
    const v = ProtocolVersion{ .major = 1, .minor = 23, .patch = 456 };
    encode(v, &buf);
    const decoded = decode(&buf);
    try std.testing.expectEqual(v.major, decoded.major);
    try std.testing.expectEqual(v.minor, decoded.minor);
    try std.testing.expectEqual(v.patch, decoded.patch);
}

test "version compatibility checks major version" {
    const v0_1 = ProtocolVersion{ .major = 0, .minor = 1, .patch = 0 };
    const v0_2 = ProtocolVersion{ .major = 0, .minor = 2, .patch = 0 };
    const v1_0 = ProtocolVersion{ .major = 1, .minor = 0, .patch = 0 };

    try std.testing.expect(isCompatible(v0_1, v0_2));
    try std.testing.expect(!isCompatible(v0_1, v1_0));
    try std.testing.expect(isCompatible(v1_0, v1_0));
}
