const std = @import("std");
const base = @import("base");

const Allocator = std.mem.Allocator;
const PosePool = @This();

const AssetSystem = @import("AssetSystem.zig");
const TRS = base.util.TRS;
const zm = base.zmath;
const Animation = @import("Animation.zig");

const cs = base.util.const_view;

pub const Pose = struct {
    local: []TRS,
    skeleton: u32,

    pub fn resetPose(self: *const Pose, sr: *const AssetSystem.SkeletonRegistry) void {
        const skeleton = sr.getSkeleton(self.skeleton);
        std.debug.assert(skeleton.bind_local_transforms.len == self.local.len);

        @memcpy(self.local, skeleton.bind_local_transforms);
    }
};

pub const ConstPose = cs.ConstView(Pose);

pub const SkeletonPool = struct {
    pub const StableId = packed struct(u32) {
        gen: u8,
        slot: u24,
    };

    skeleton: u32,
    joint_count: u32,

    // TODO: merge local and model via MultiArrayList
    local: std.ArrayList(TRS) = .empty,
    model: std.ArrayList(zm.Mat) = .empty,

    // TODO: merge revisions with slots via MultiArrayList
    revisions: std.ArrayList(u64) = .empty,

    generations: std.ArrayList(u8) = .empty,
    ref_counts: std.ArrayList(u32) = .empty,
    attachments_count: std.ArrayList(u32) = .empty,
    free_slots: std.ArrayList(u32) = .empty,

    pub const uninitialized: SkeletonPool = .{
        .skeleton = std.math.maxInt(u32),
        .joint_count = std.math.maxInt(u32),
    };

    pub inline fn isUninitialized(self: SkeletonPool) bool {
        return std.meta.eql(self, SkeletonPool.uninitialized);
    }

    pub fn deinit(self: *SkeletonPool, alloc: Allocator) void {
        self.local.deinit(alloc);
        self.model.deinit(alloc);

        self.revisions.deinit(alloc);

        self.generations.deinit(alloc);
        self.ref_counts.deinit(alloc);
        self.attachments_count.deinit(alloc);
        self.free_slots.deinit(alloc);
    }

    pub fn newPose(self: *SkeletonPool, alloc: Allocator) !StableId {
        if (self.free_slots.pop()) |slot_ix| {
            const gen = &self.generations.items[slot_ix];
            gen.* +%= 1;

            return .{
                .gen = gen.*,
                .slot = @intCast(slot_ix),
            };
        } else {
            try self.local.ensureUnusedCapacity(alloc, self.joint_count);
            try self.model.ensureUnusedCapacity(alloc, self.joint_count);
            try self.revisions.ensureUnusedCapacity(alloc, 1);
            try self.generations.ensureUnusedCapacity(alloc, 1);
            try self.attachments_count.ensureUnusedCapacity(alloc, 1);
            try self.ref_counts.ensureUnusedCapacity(alloc, 1);

            _ = self.local.addManyAsSliceAssumeCapacity(self.joint_count);
            _ = self.model.addManyAsSliceAssumeCapacity(self.joint_count);

            self.revisions.appendAssumeCapacity(0);
            self.generations.appendAssumeCapacity(0);
            self.attachments_count.appendAssumeCapacity(0);
            self.ref_counts.appendAssumeCapacity(0);

            return .{
                .gen = 0,
                .slot = @intCast(self.generations.items.len - 1),
            };
        }
    }

    pub fn acquirePose(self: *SkeletonPool, id: StableId) !void {
        try self.checkId(id);

        self.ref_counts.items[id.slot] += 1;
    }

    pub fn releasePose(self: *SkeletonPool, alloc: Allocator, id: StableId) !void {
        try self.checkId(id);

        self.ref_counts.items[id.slot] -|= 1;
        if (self.ref_counts.items[id.slot] == 0) {
            try self.removePose(alloc, id);
        }
    }

    pub fn getAttachmentCount(self: *SkeletonPool, id: StableId) !u32 {
        try self.checkId(id);

        return self.attachments_count.items[id.slot];
    }

    pub fn addAttachment(self: *SkeletonPool, id: StableId) !void {
        try self.checkId(id);

        self.attachments_count.items[id.slot] += 1;
    }

    pub fn removeAttachment(self: *SkeletonPool, id: StableId) !void {
        try self.checkId(id);

        self.attachments_count.items[id.slot] -|= 1;
    }

    fn removePose(self: *SkeletonPool, alloc: Allocator, id: StableId) !void {
        try self.checkId(id);
        try self.free_slots.ensureUnusedCapacity(alloc, 1);

        self.revisions.items[id.slot] = 0;
        self.generations.items[id.slot] +%= 1;
        self.attachments_count.items[id.slot] = 0;
        self.ref_counts.items[id.slot] = 0;

        self.free_slots.appendAssumeCapacity(id.slot);
    }

    fn checkId(self: *SkeletonPool, id: StableId) !void {
        if (self.generations.items.len <= id.slot) return error.SlotOutOfRange;

        const gen = self.generations.items[id.slot];
        if (gen != id.gen) return error.GenerationMismatch;
    }

    inline fn getIx(self: *SkeletonPool, id: StableId) usize {
        return id.slot * self.joint_count;
    }

    fn getPose(self: *SkeletonPool, id: StableId) !Pose {
        try self.checkId(id);
        const ix = self.getIx(id);

        return .{
            .local = self.local.items[ix..][0..self.joint_count],
            .skeleton = self.skeleton,
        };
    }

    pub fn getConstPose(self: *SkeletonPool, id: StableId) !ConstPose {
        return cs.toConstView(try self.getPose(id));
    }

    pub fn getModelPose(self: *SkeletonPool, id: StableId) ![]const zm.Mat {
        try self.checkId(id);
        const ix = self.getIx(id);

        return self.model.items[ix..][0..self.joint_count];
    }

    pub fn editPose(self: *SkeletonPool, id: StableId) !Pose {
        return self.getPose(id);
    }

    pub fn finalizeEdit(self: *SkeletonPool, sr: *const AssetSystem.SkeletonRegistry, id: StableId) !void {
        _ = try self.checkId(id);

        const skeleton = sr.getSkeleton(self.skeleton);
        const ix = self.getIx(id);
        const local_pose = self.local.items[ix..][0..self.joint_count];
        const model_pose = self.model.items[ix..][0..self.joint_count];
        std.debug.assert(skeleton.bind_local_transforms.len == local_pose.len);

        Animation.buildModelPose(skeleton, local_pose, model_pose) catch unreachable;

        self.revisions.items[id.slot] += 1;
    }

    pub fn getRevision(self: *SkeletonPool, id: StableId) !u64 {
        try self.checkId(id);

        return self.revisions.items[id.slot];
    }
};

pub const PoseId = packed struct(u64) {
    skeleton: u32,
    gen: u8,
    slot: u24,
};

pools: std.ArrayList(SkeletonPool) = .empty,

// Instead of passing in the joint count via args we could pass in the skeleton registry and look it up there, but that seems unnecessarily complex
/// skeleton needs to stay acquired (`skeleton_dense` needs to stay valid) until `removeSkeletonPool` or `deinit` are called
pub fn newSkeletonPool(self: *PosePool, alloc: Allocator, skeleton_dense: u32, joint_count: u32) !void {
    if (self.pools.items.len > skeleton_dense) {
        if (!self.pools.items[skeleton_dense].isUninitialized()) return error.SkeletonPoolAlreadyInitialized;

        self.pools.items[skeleton_dense] = .{
            .skeleton = skeleton_dense,
            .joint_count = joint_count,
        };

        return;
    }

    @memset(try self.pools.addManyAsSlice(alloc, skeleton_dense - self.pools.items.len + 1), SkeletonPool.uninitialized);

    self.pools.items[skeleton_dense] = .{
        .skeleton = skeleton_dense,
        .joint_count = joint_count,
    };
}

pub fn removeSkeletonPool(self: *PosePool, alloc: Allocator, skeleton: u32) void {
    if (self.pools.items.len <= skeleton) return;

    const pool = &self.pools.items[skeleton];
    if (pool.isUninitialized()) return;

    pool.deinit(alloc);
}

pub fn newPose(self: *PosePool, alloc: Allocator, skeleton: u32) !PoseId {
    if (self.pools.items.len <= skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[skeleton];
    const stable_id = try pool.newPose(alloc);

    return .{
        .gen = stable_id.gen,
        .slot = stable_id.slot,
        .skeleton = skeleton,
    };
}

pub fn acquirePose(self: *PosePool, pose: PoseId) !void {
    if (self.pools.items.len <= pose.skeleton) return;

    const pool = &self.pools.items[pose.skeleton];
    try pool.acquirePose(.{
        .gen = pose.gen,
        .slot = pose.slot,
    });
}

pub fn releasePose(self: *PosePool, alloc: Allocator, pose: PoseId) !void {
    if (self.pools.items.len <= pose.skeleton) return;

    const pool = &self.pools.items[pose.skeleton];
    try pool.releasePose(alloc, .{
        .gen = pose.gen,
        .slot = pose.slot,
    });
}

pub fn getConstPose(self: *const PosePool, pose: PoseId) !ConstPose {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    return pool.getConstPose(.{
        .gen = pose.gen,
        .slot = pose.slot,
    });
}

pub fn getModelPose(self: *const PosePool, pose: PoseId) ![]const zm.Mat {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    return pool.getModelPose(.{
        .gen = pose.gen,
        .slot = pose.slot,
    });
}

pub fn finalize(self: *PosePool, pose: PoseId, sr: *const AssetSystem.SkeletonRegistry) void {
    if (self.pools.items.len <= pose.skeleton) return;

    const skeleton_pool = &self.pools.items[pose.skeleton];
    skeleton_pool.finalizeEdit(sr, .{
        .gen = pose.gen,
        .slot = pose.slot,
    }) catch {};
}

pub fn editPose(self: *PosePool, pose: PoseId) !Pose {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    return try pool.editPose(.{
        .gen = pose.gen,
        .slot = pose.slot,
    });
}

pub fn getRevision(self: *const PosePool, pose: PoseId) !u64 {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    return pool.getRevision(.{ .gen = pose.gen, .slot = pose.slot });
}

pub fn getAttachmentCount(self: *const PosePool, pose: PoseId) !u32 {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    return pool.getAttachmentCount(.{ .gen = pose.gen, .slot = pose.slot });
}

pub fn addAttachment(self: *const PosePool, pose: PoseId) !void {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    try pool.addAttachment(.{ .gen = pose.gen, .slot = pose.slot });
}

pub fn removeAttachment(self: *const PosePool, pose: PoseId) !void {
    if (self.pools.items.len <= pose.skeleton) return error.NoSkeletonPool;

    const pool = &self.pools.items[pose.skeleton];
    try pool.removeAttachment(.{ .gen = pose.gen, .slot = pose.slot });
}

pub fn deinit(self: *PosePool, alloc: Allocator) void {
    for (self.pools.items) |*pool| {
        pool.deinit(alloc);
    }

    self.pools.deinit(alloc);
}

test "finalizeEdit rebuilds only the selected pose in a multi-pose pool" {
    const allocator = std.testing.allocator;
    const bind_local_transforms = [_]TRS{
        .{ .translation = .{ 0, 0, 0 }, .rotation = .{ 0, 0, 0, 1 }, .scale = .{ 1, 1, 1 } },
        .{ .translation = .{ 0, 1, 0 }, .rotation = .{ 0, 0, 0, 1 }, .scale = .{ 1, 1, 1 } },
    };
    const parents = [_]u32{ std.math.maxInt(u32), 0 };

    var skeleton_registry = AssetSystem.SkeletonRegistry.init();
    defer skeleton_registry.deinit(allocator);
    const skeleton_id = try skeleton_registry.new(allocator);
    skeleton_registry.data.items(.skeleton)[skeleton_id] = .{
        .bind_local_transforms = @constCast(&bind_local_transforms),
        .parents = @constCast(&parents),
    };

    var pool: SkeletonPool = .{ .skeleton = skeleton_id, .joint_count = bind_local_transforms.len };
    defer pool.deinit(allocator);
    _ = try pool.newPose(allocator);
    const second_pose = try pool.newPose(allocator);
    const pose = try pool.editPose(second_pose);
    @memcpy(pose.local, &bind_local_transforms);

    try pool.finalizeEdit(&skeleton_registry, second_pose);
    try std.testing.expectEqual(@as(u64, 1), try pool.getRevision(second_pose));
}

test {
    std.testing.refAllDecls(@This());
}
