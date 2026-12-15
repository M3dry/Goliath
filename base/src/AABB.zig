const std = @import("std");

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
