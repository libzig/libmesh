const std = @import("std");
const MeshError = @import("error.zig").MeshError;

/// Per-key rate limiter using a token bucket.
/// Keys are fixed-size byte arrays (e.g., NodeId bytes).
pub fn RateLimiter(comptime key_len: usize) type {
    return struct {
        const Self = @This();
        const Key = [key_len]u8;

        const Bucket = struct {
            tokens: u32,
            last_refill_ms: u64,
        };

        buckets: std.AutoHashMap(Key, Bucket),
        max_tokens: u32,
        refill_interval_ms: u64,
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, max_tokens: u32, refill_interval_ms: u64) Self {
            return .{
                .buckets = std.AutoHashMap(Key, Bucket).init(allocator),
                .max_tokens = max_tokens,
                .refill_interval_ms = refill_interval_ms,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.buckets.deinit();
        }

        pub fn check(self: *Self, key: Key, now_ms: u64) MeshError!void {
            const entry = self.buckets.getPtr(key);
            if (entry) |bucket| {
                const elapsed = now_ms -| bucket.last_refill_ms;
                if (elapsed >= self.refill_interval_ms) {
                    bucket.tokens = self.max_tokens;
                    bucket.last_refill_ms = now_ms;
                }

                if (bucket.tokens == 0) {
                    return MeshError.RateLimited;
                }
                bucket.tokens -= 1;
            } else {
                self.buckets.put(key, .{
                    .tokens = self.max_tokens - 1,
                    .last_refill_ms = now_ms,
                }) catch return MeshError.BufferTooSmall;
            }
        }
    };
}

test "rate limiter allows burst up to max tokens" {
    const Limiter = RateLimiter(4);
    var limiter = Limiter.init(std.testing.allocator, 3, 1000);
    defer limiter.deinit();

    const key = [_]u8{ 1, 2, 3, 4 };
    try limiter.check(key, 100);
    try limiter.check(key, 100);
    try limiter.check(key, 100);
    try std.testing.expectError(MeshError.RateLimited, limiter.check(key, 100));
}

test "rate limiter refills after interval" {
    const Limiter = RateLimiter(4);
    var limiter = Limiter.init(std.testing.allocator, 2, 1000);
    defer limiter.deinit();

    const key = [_]u8{ 5, 6, 7, 8 };
    try limiter.check(key, 100);
    try limiter.check(key, 100);
    try std.testing.expectError(MeshError.RateLimited, limiter.check(key, 500));

    // After refill interval
    try limiter.check(key, 1200);
    try limiter.check(key, 1200);
    try std.testing.expectError(MeshError.RateLimited, limiter.check(key, 1200));
}

test "rate limiter tracks keys independently" {
    const Limiter = RateLimiter(4);
    var limiter = Limiter.init(std.testing.allocator, 1, 1000);
    defer limiter.deinit();

    const key_a = [_]u8{ 1, 0, 0, 0 };
    const key_b = [_]u8{ 2, 0, 0, 0 };

    try limiter.check(key_a, 100);
    try std.testing.expectError(MeshError.RateLimited, limiter.check(key_a, 100));

    // key_b should still have tokens
    try limiter.check(key_b, 100);
    try std.testing.expectError(MeshError.RateLimited, limiter.check(key_b, 100));
}
