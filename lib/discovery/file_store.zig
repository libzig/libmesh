const std = @import("std");
const libself = @import("libself");
const MeshError = @import("../common/error.zig").MeshError;
const PeerRecord = @import("../peer/peer_record.zig").PeerRecord;
const peer_record_mod = @import("../peer/peer_record.zig");
const mesh_time = @import("../common/time.zig");

const max_record_bytes = 64 * 1024;

/// File-backed discovery store. Each peer record is stored as a separate
/// file in a directory, keyed by the hex-encoded NodeId.
pub const FileStore = struct {
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    cache: std.ArrayList(CacheEntry),
    owns_dir: bool = true,

    const CacheEntry = struct {
        node_id: libself.NodeId,
        record: PeerRecord,
        parsed: ?peer_record_mod.ParsedPeerRecord,
    };

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !FileStore {
        const io = std.Io.Threaded.global_single_threaded.io();
        const dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
            if (err == error.FileNotFound) {
                try std.Io.Dir.cwd().createDirPath(io, path);
                return .{
                    .allocator = allocator,
                    .dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }),
                    .cache = .empty,
                };
            }
            return err;
        };
        return .{ .allocator = allocator, .dir = dir, .cache = .empty };
    }

    pub fn openDir(allocator: std.mem.Allocator, dir: std.Io.Dir) FileStore {
        return .{ .allocator = allocator, .dir = dir, .cache = .empty, .owns_dir = false };
    }

    pub fn deinit(self: *FileStore) void {
        for (self.cache.items) |*entry| {
            if (entry.parsed) |*p| p.deinit();
        }
        self.cache.deinit(self.allocator);
        if (self.owns_dir) self.dir.close(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn publish(self: *FileStore, record: PeerRecord, signer_public_key: libself.identity.PublicKey, now_ms: u64) MeshError!void {
        try record.validate(now_ms);
        if (!(record.verify(self.allocator, signer_public_key) catch false)) return MeshError.InvalidSignature;

        const wire = record.wirePayloadAlloc(self.allocator) catch return MeshError.BufferTooSmall;
        defer self.allocator.free(wire);

        const io = std.Io.Threaded.global_single_threaded.io();
        const filename = nodeIdFilename(record.node_id);
        self.dir.writeFile(io, .{ .sub_path = &filename, .data = wire }) catch return MeshError.BufferTooSmall;

        // Update cache
        self.evictCached(record.node_id);
        var parsed = peer_record_mod.parseWirePayload(self.allocator, wire) catch return MeshError.InvalidPeerRecord;
        self.cache.append(self.allocator, .{
            .node_id = record.node_id,
            .record = parsed.record,
            .parsed = parsed,
        }) catch {
            parsed.deinit();
            return MeshError.BufferTooSmall;
        };
    }

    pub fn lookup(self: *FileStore, node_id: libself.NodeId) MeshError!PeerRecord {
        // Check cache first
        for (self.cache.items) |entry| {
            if (std.mem.eql(u8, &entry.node_id.toBytes(), &node_id.toBytes())) {
                return entry.record;
            }
        }

        // Load from disk
        const io = std.Io.Threaded.global_single_threaded.io();
        const filename = nodeIdFilename(node_id);
        const data = self.dir.readFileAlloc(io, &filename, self.allocator, .limited(max_record_bytes)) catch return MeshError.NotFound;
        defer self.allocator.free(data);

        var parsed = peer_record_mod.parseWirePayload(self.allocator, data) catch return MeshError.InvalidPeerRecord;
        const record = parsed.record;
        self.cache.append(self.allocator, .{
            .node_id = node_id,
            .record = record,
            .parsed = parsed,
        }) catch {
            parsed.deinit();
            return MeshError.BufferTooSmall;
        };
        return record;
    }

    pub fn lookupAt(self: *FileStore, node_id: libself.NodeId, now_ms: mesh_time.TimestampMs) MeshError!PeerRecord {
        const record = try self.lookup(node_id);
        if (mesh_time.expired(now_ms, record.expires_at_ms)) return MeshError.Expired;
        return record;
    }

    /// Scan the directory and load all peer records into cache.
    /// Returns the number of records loaded.
    pub fn loadAll(self: *FileStore) !usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        var count: usize = 0;
        var iter = self.dir.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (entry.name.len != 64) continue; // NodeId hex filenames are 64 chars

            const data = self.dir.readFileAlloc(io, entry.name, self.allocator, .limited(max_record_bytes)) catch continue;
            defer self.allocator.free(data);

            var parsed = peer_record_mod.parseWirePayload(self.allocator, data) catch continue;
            const record = parsed.record;
            const node_id = record.node_id;

            // Skip if already cached
            var already_cached = false;
            for (self.cache.items) |cached| {
                if (std.mem.eql(u8, &cached.node_id.toBytes(), &node_id.toBytes())) {
                    already_cached = true;
                    break;
                }
            }
            if (already_cached) {
                parsed.deinit();
                continue;
            }

            self.cache.append(self.allocator, .{
                .node_id = node_id,
                .record = record,
                .parsed = parsed,
            }) catch {
                parsed.deinit();
                continue;
            };
            count += 1;
        }
        return count;
    }

    pub fn withdraw(self: *FileStore, node_id: libself.NodeId) MeshError!void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const filename = nodeIdFilename(node_id);
        self.dir.deleteFile(io, &filename) catch return MeshError.NotFound;
        self.evictCached(node_id);
    }

    fn evictCached(self: *FileStore, node_id: libself.NodeId) void {
        var idx: usize = 0;
        while (idx < self.cache.items.len) {
            if (std.mem.eql(u8, &self.cache.items[idx].node_id.toBytes(), &node_id.toBytes())) {
                var removed = self.cache.swapRemove(idx);
                if (removed.parsed) |*p| p.deinit();
                continue;
            }
            idx += 1;
        }
    }

    fn nodeIdFilename(node_id: libself.NodeId) [64]u8 {
        return node_id.toHex();
    }
};

test "FileStore publish lookup withdraw roundtrip" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = FileStore.openDir(allocator, tmp.dir);
    defer store.deinit();

    const key_pair = try libself.identity.KeyPair.fromSeed(@splat(0x41));
    const endpoint = @import("../peer/endpoint.zig").PublishedEndpoint{
        .host = "10.0.0.1",
        .port = 4433,
    };
    const hint = @import("../peer/relay_hint.zig").RelayHint{
        .relay_id = "relay-a",
        .relay_address = "relay.example.com:4433",
    };

    var record = PeerRecord{
        .node_id = libself.NodeId.fromPublicKey(key_pair.public_key),
        .published_at_ms = 10,
        .expires_at_ms = 1000,
        .endpoints = &.{endpoint},
        .relay_hints = &.{hint},
    };
    try record.sign(allocator, key_pair);
    try store.publish(record, key_pair.public_key, 20);

    // Lookup from cache
    const loaded = try store.lookup(record.node_id);
    try std.testing.expectEqual(@as(u64, 10), loaded.published_at_ms);
    try std.testing.expectEqual(@as(u64, 1000), loaded.expires_at_ms);

    // Withdraw
    try store.withdraw(record.node_id);
    try std.testing.expectError(MeshError.NotFound, store.lookup(record.node_id));
}

test "FileStore persists records across instances" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const key_pair = try libself.identity.KeyPair.fromSeed(@splat(0x42));
    const endpoint = @import("../peer/endpoint.zig").PublishedEndpoint{
        .host = "10.0.0.2",
        .port = 5000,
    };

    var record = PeerRecord{
        .node_id = libself.NodeId.fromPublicKey(key_pair.public_key),
        .published_at_ms = 100,
        .expires_at_ms = 5000,
        .endpoints = &.{endpoint},
        .relay_hints = &.{},
    };
    try record.sign(allocator, key_pair);

    // First store instance: publish
    {
        var store = FileStore.openDir(allocator, tmp.dir);
        defer store.deinit();
        try store.publish(record, key_pair.public_key, 200);
    }

    // Second store instance: lookup from disk (cache is empty)
    {
        var store2 = FileStore.openDir(allocator, tmp.dir);
        defer store2.deinit();
        const loaded = try store2.lookup(record.node_id);
        try std.testing.expectEqual(@as(u64, 100), loaded.published_at_ms);
        try std.testing.expectEqual(@as(usize, 1), loaded.endpoints.len);
    }
}

test "FileStore rejects unsigned records" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = FileStore.openDir(allocator, tmp.dir);
    defer store.deinit();

    const key_pair = try libself.identity.KeyPair.fromSeed(@splat(0x43));

    const record = PeerRecord{
        .node_id = libself.NodeId.fromPublicKey(key_pair.public_key),
        .published_at_ms = 10,
        .expires_at_ms = 500,
        .endpoints = &.{},
        .relay_hints = &.{},
    };
    try std.testing.expectError(MeshError.InvalidSignature, store.publish(record, key_pair.public_key, 20));
}

test "FileStore lookupAt rejects expired records" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var store = FileStore.openDir(allocator, tmp.dir);
    defer store.deinit();

    const key_pair = try libself.identity.KeyPair.fromSeed(@splat(0x44));

    var record = PeerRecord{
        .node_id = libself.NodeId.fromPublicKey(key_pair.public_key),
        .published_at_ms = 10,
        .expires_at_ms = 50,
        .endpoints = &.{},
        .relay_hints = &.{},
    };
    try record.sign(allocator, key_pair);
    try store.publish(record, key_pair.public_key, 20);

    _ = try store.lookupAt(record.node_id, 49);
    try std.testing.expectError(MeshError.Expired, store.lookupAt(record.node_id, 51));
}

test "FileStore loadAll scans directory and populates cache" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.Io.Threaded.global_single_threaded.io();
    const kp_a = try libself.identity.KeyPair.fromSeed(@splat(0x51));
    const kp_b = try libself.identity.KeyPair.fromSeed(@splat(0x52));
    const ep = @import("../peer/endpoint.zig").PublishedEndpoint{ .host = "10.0.0.1", .port = 4433 };

    // Publish 2 records directly via file writes
    var rec_a = PeerRecord{
        .node_id = libself.NodeId.fromPublicKey(kp_a.public_key),
        .published_at_ms = 100, .expires_at_ms = 5000,
        .endpoints = &.{ep}, .relay_hints = &.{},
    };
    try rec_a.sign(allocator, kp_a);
    const wire_a = try rec_a.wirePayloadAlloc(allocator);
    defer allocator.free(wire_a);
    try tmp.dir.writeFile(io, .{ .sub_path = &FileStore.nodeIdFilename(rec_a.node_id), .data = wire_a });

    var rec_b = PeerRecord{
        .node_id = libself.NodeId.fromPublicKey(kp_b.public_key),
        .published_at_ms = 100, .expires_at_ms = 5000,
        .endpoints = &.{ep}, .relay_hints = &.{},
    };
    try rec_b.sign(allocator, kp_b);
    const wire_b = try rec_b.wirePayloadAlloc(allocator);
    defer allocator.free(wire_b);
    try tmp.dir.writeFile(io, .{ .sub_path = &FileStore.nodeIdFilename(rec_b.node_id), .data = wire_b });

    // loadAll from fresh store — need iterate capability
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_path);
    const iter_dir = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });

    var store = FileStore.openDir(allocator, iter_dir);
    store.owns_dir = true;
    defer store.deinit();

    const loaded = try store.loadAll();
    try std.testing.expectEqual(@as(usize, 2), loaded);
    try std.testing.expectEqual(@as(usize, 2), store.cache.items.len);
}

test "FileStore open creates missing directory and reopens it" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root_path);
    const sub_path = try std.fs.path.join(allocator, &.{ root_path, "nested", "store" });
    defer allocator.free(sub_path);

    var store = try FileStore.open(allocator, sub_path);
    store.deinit();

    var reopened = try FileStore.open(allocator, sub_path);
    reopened.deinit();
}
