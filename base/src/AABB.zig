const std = @import("std");
const zm = @import("zmath");

const AABB = @This();
pub const Vec3 = @Vector(3, f32);

min: Vec3,
max: Vec3,

pub inline fn initFromPoint(point: Vec3) AABB {
    return .{
        .min = point,
        .max = point,
    };
}

pub inline fn initFromStable(stable: [6]f32) AABB {
    return .{
        .min = @as(Vec3, stable[0..3].*),
        .max = @as(Vec3, stable[3..6].*),
    };
}

pub inline fn extendByPoint(self: AABB, point: Vec3) AABB {
    return .{
        .min = @min(self.min, point),
        .max = @max(self.max, point),
    };
}

pub fn extendByAABB(self: AABB, other: AABB) AABB {
    return .{
        .min = @min(self.min, other.min),
        .max = @max(self.max, other.max),
    };
}

pub fn transform(self: AABB, mat: zm.Mat) AABB {
    const center = (self.min + self.max) * @as(Vec3, @splat(0.5));
    const extents = (self.max - self.min) * @as(Vec3, @splat(0.5));

    const x_axis: Vec3 = .{ mat[0][0], mat[0][1], mat[0][2] };
    const y_axis: Vec3 = .{ mat[1][0], mat[1][1], mat[1][2] };
    const z_axis: Vec3 = .{ mat[2][0], mat[2][1], mat[2][2] };
    const translation: Vec3 = .{ mat[3][0], mat[3][1], mat[3][2] };

    const new_center =
        x_axis * @as(Vec3, @splat(center[0])) +
        y_axis * @as(Vec3, @splat(center[1])) +
        z_axis * @as(Vec3, @splat(center[2])) +
        translation;

    const new_extents =
        @abs(x_axis) * @as(Vec3, @splat(extents[0])) +
        @abs(y_axis) * @as(Vec3, @splat(extents[1])) +
        @abs(z_axis) * @as(Vec3, @splat(extents[2]));

    return .{
        .min = new_center - new_extents,
        .max = new_center + new_extents,
    };
}

pub fn contains(self: AABB, point: Vec3) bool {
    return @reduce(.And, point >= self.min) and
        @reduce(.And, point <= self.max);
}

pub fn overlap(self: AABB, other: AABB) bool {
    return @reduce(.And, self.min <= other.max) and
        @reduce(.And, self.max >= other.min);
}

/// [0..3] is the min
/// [3..6] is the max
/// component order is xyz
pub inline fn toStableLayout(self: AABB) [6]f32 {
    return vec3ToArr(self.min) ++ vec3ToArr(self.max);
}

inline fn vec3ToArr(self: Vec3) [3]f32 {
    return @as([3]f32, @bitCast(self));
}

pub fn jsonStringify(self: *const AABB, jws: anytype) !void {
    if (std.meta.eql(self.*, .{
        .min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
        .max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
    })) {
        try jws.write(null);
        return;
    }

    try jws.beginArray();
    for (self.toStableLayout()) |v| {
        try jws.write(v);
    }
    try jws.endArray();
}
