const std = @import("std");
const runtime = @import("runtime");
const base = runtime.base;

pub fn makeBounds(mesh: runtime.Mesh.Lod, out_bounds: []base.AABB) void {
    for (0..mesh.vertex_count) |vertex_ix| {
        const ix: u32 = @intCast(vertex_ix);
        const pos = mesh.getPos(ix);
        const joints = mesh.getJoints(ix);
        const weights = mesh.getWeights(ix);

        for (joints, weights) |joint_ix, weight| {
            if (weight <= 0) continue;

            out_bounds[joint_ix] = out_bounds[joint_ix].extendByPoint(@bitCast(pos));
        }
    }
}
