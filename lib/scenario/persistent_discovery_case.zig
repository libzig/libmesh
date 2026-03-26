const std = @import("std");
const libself = @import("libself");
const mesh_api = @import("../mesh.zig");
const FileStore = @import("../discovery/file_store.zig").FileStore;
const PeerRecord = @import("../peer/peer_record.zig").PeerRecord;
const ResolvedPeer = @import("../peer/resolved_peer.zig").ResolvedPeer;
const RouteCandidate = @import("../peer/route_candidate.zig").RouteCandidate;

test "persistent discovery: publish survives store restart" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const key_a = try libself.identity.KeyPair.fromSeed([_]u8{0xd1} ** 32);
    const key_b = try libself.identity.KeyPair.fromSeed([_]u8{0xd2} ** 32);

    const ep_a = @import("../peer/endpoint.zig").PublishedEndpoint{ .host = "10.0.0.1", .port = 4433 };
    const ep_b = @import("../peer/endpoint.zig").PublishedEndpoint{ .host = "10.0.0.2", .port = 4433 };

    // Phase 1: publish two peers
    {
        var store = FileStore.openDir(allocator, tmp.dir);
        defer store.deinit();

        var rec_a = PeerRecord{
            .node_id = libself.NodeId.fromPublicKey(key_a.public_key),
            .published_at_ms = 100,
            .expires_at_ms = 5000,
            .endpoints = &.{ep_a},
            .relay_hints = &.{},
        };
        try rec_a.sign(allocator, key_a);
        try store.publish(rec_a, key_a.public_key, 200);

        var rec_b = PeerRecord{
            .node_id = libself.NodeId.fromPublicKey(key_b.public_key),
            .published_at_ms = 100,
            .expires_at_ms = 5000,
            .endpoints = &.{ep_b},
            .relay_hints = &.{},
        };
        try rec_b.sign(allocator, key_b);
        try store.publish(rec_b, key_b.public_key, 200);
    }

    // Phase 2: fresh store instance, verify both peers loadable
    {
        var store2 = FileStore.openDir(allocator, tmp.dir);
        defer store2.deinit();

        const loaded_a = try store2.lookup(libself.NodeId.fromPublicKey(key_a.public_key));
        try std.testing.expectEqual(@as(usize, 1), loaded_a.endpoints.len);

        const loaded_b = try store2.lookup(libself.NodeId.fromPublicKey(key_b.public_key));
        try std.testing.expectEqual(@as(usize, 1), loaded_b.endpoints.len);

        // Verify routing works on loaded records
        const direct = [_]RouteCandidate{.{ .kind = .direct, .priority = 10 }};
        const resolved = ResolvedPeer{
            .record = loaded_a,
            .direct_routes = &direct,
            .relay_routes = &.{},
        };
        const plan = try mesh_api.resolveRoutes(allocator, resolved, .{});
        defer plan.deinit(allocator);
        try std.testing.expect(plan.decision != .none);
    }

    // Phase 3: withdraw peer A, verify B still exists
    {
        var store3 = FileStore.openDir(allocator, tmp.dir);
        defer store3.deinit();

        try store3.withdraw(libself.NodeId.fromPublicKey(key_a.public_key));

        try std.testing.expectError(
            @import("../common/error.zig").MeshError.NotFound,
            store3.lookup(libself.NodeId.fromPublicKey(key_a.public_key)),
        );

        _ = try store3.lookup(libself.NodeId.fromPublicKey(key_b.public_key));
    }
}
