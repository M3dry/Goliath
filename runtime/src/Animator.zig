const std = @import("std");

const base = @import("base");
const zm = base.zmath;

const Skin = @import("Skin.zig");
const PosePool = @import("PosePool.zig");
const Range = base.util.Range;
const Animation = @import("Animation.zig");

pub const Params = struct {
    pose_pool: *const PosePool,

    skins: []const []const base.util.ConstView(Skin),
    poses: []const PosePool.PoseId,
    joint_ranges: []const Range,
    revisions: []u64,

    out_joint_mats: []zm.Mat
};

pub fn animate(params: Params) !void {
    for (params.skins, params.poses, params.joint_ranges, params.revisions) |skins, pose, range, *rev| {
        const pose_rev = try params.pose_pool.getRevision(pose);
        const pose_model = try params.pose_pool.getModelPose(pose);

        if (pose_rev == rev.*) continue;

        var off: u64 = range.start;
        for (skins) |skin| {
            const skin_len = skin.inverse_bind_matrices.len;
            try Animation.buildSkinPalette(skin, pose_model, params.out_joint_mats[off..][0..skin_len]);
            off += skin_len;
        }
        std.debug.assert(off == range.end);

        rev.* = pose_rev;
    }
}
