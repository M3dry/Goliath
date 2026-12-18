const std = @import("std");
const base = @import("base");
const zprobe = base.zprobe;
const Mesh = @import("../Mesh.zig");
const types = @import("Types.zig");
const resolver = @import("resolver.zig");
const Loader = @import("Loader.zig");
const Gid = types.Gid;

const Skin = @import("../Skin.zig");
const Allocator = std.mem.Allocator;
const ModelRegistry = @This();

const AABBStable = struct {
    data: [6]f32,

    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!AABBStable {
        const stable_ = try std.json.innerParse(?[6]f32, allocator, source, options);

        return AABBStable{
            .data = if (stable_) |s| s else .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) }
        };
    }
};

// gets sent to the gpu in the skinned instances struct
pub const VolumeLocation = struct {
    ready_from: u64, // upload gen from (inclusively) which the location is valid
    range: base.util.Range,

    pub const none: @This() = .{
        .ready_from = std.math.maxInt(u64),
        .range = .{
            .start = 0,
            .end = 0,
        },
    };

    pub inline fn isNone(self: VolumeLocation) bool {
        return std.meta.eql(self, @This().none);
    }
};

// NOTE: `skins` can't move in memory as Scene.zig.AnimatedInstances relies on the slice location
pub const SkeletonData = struct {
    gid: Gid,
    dense: u32,
    skins: []Skin,
    volumes: []VolumeLocation,
};

const Model = struct {
    meshes: std.MultiArrayList(struct {
        gid: Gid,
        dense: u32,
        transform: base.zmath.Mat,
        skin: u32 = std.math.maxInt(u32),
    }) = .empty,

    skeleton: ?SkeletonData = null,
};

const ModelBlob = struct {
    meshes: []struct {
        gid: Gid,
        transform: base.zmath.Mat,
        skin: u32,
    },
    skeleton: ?struct {
        gid: Gid,
        skins_volumes: []struct {
            skin: Skin,
            volumes: []AABBStable,
        },
    },
};

pub const IngestModel = struct {
    pub const MeshData = struct {
        gid: Gid,
        transform: base.zmath.Mat,
        skin: u32,
    };

    pub const SkinsVolumesData = struct {
        skin: base.util.ConstView(Skin),
        volumes: []const base.AABB,
    };

    meshes: []const MeshData,
    skeleton: ?struct {
        gid: Gid,
        skins_volumes: []const SkinsVolumesData,
    },
};

models: std.ArrayList(Model) = .empty,
free_models: std.ArrayList(u32) = .empty,

/// Using `[6]f32` instead of base.AABB because that one has 16B alignment, and the volumes in here won't change so we don't need SIMD
volumes: std.ArrayList([6]f32) = .empty,
free_volumes: base.util.DisjointRanges = .{},

volumes_upload_gen: u64 = 0,
gpu_volumes_dirty: bool = false,
current_volumes_buf: base.Buffer = .empty,
staging_volumes_buf: base.Buffer = .empty,
volumes_ticket: base.Transport.Ticket = .none,

pub fn init() ModelRegistry {
    return .{};
}

pub fn deinit(self: *ModelRegistry, ctx: base.Ctx.Query(&.{ .destroy_queue, .transport }), alloc: Allocator) void {
    for (self.models.items) |*model| {
        model.meshes.deinit(alloc);

        if (model.skeleton) |*skeleton| {
            for (skeleton.skins) |*skin| skin.deinit(alloc);
            alloc.free(skeleton.skins);
            alloc.free(skeleton.volumes);
        }
    }

    self.models.deinit(alloc);
    self.free_models.deinit(alloc);

    self.volumes.deinit(alloc);
    self.free_volumes.deinit(alloc);

    ctx.view.transport.unqueue(self.volumes_ticket, false);
    self.current_volumes_buf.deinit(.from(ctx));
    self.staging_volumes_buf.deinit(.from(ctx));
}

pub fn new(self: *ModelRegistry, alloc: Allocator) !u32 {
    if (self.free_models.pop()) |free| {
        self.models.items[free] = .{};
        return free;
    }

    try self.models.append(alloc, .{});
    return @intCast(self.models.items.len - 1);
}

pub fn acquire(self: *ModelRegistry, alloc: Allocator, io: std.Io, loader: *Loader, resolved: resolver.Resolved, cold: *const Loader.ColdAsset, id: u32) !void {
    const s = zprobe.span("ModelRegistry/acquire", .{ .id = id });
    s.enter();
    defer s.exit();

    const model = &self.models.items[id];
    const data = try loader.load(io, cold);
    defer loader.unload(io, cold);

    const parsed_blob = try std.json.parseFromSlice(ModelBlob, alloc, data, .{});
    defer parsed_blob.deinit();
    const blob = parsed_blob.value;

    try model.meshes.ensureTotalCapacity(alloc, blob.meshes.len);
    model.meshes.shrinkRetainingCapacity(0);

    for (blob.meshes) |mesh| {
        const kind, const dense = resolver.lookup(resolved, mesh.gid) orelse return error.InvalidMeshGid;
        if (kind != .mesh) return error.InvalidMeshKind;

        model.meshes.appendAssumeCapacity(.{
            .gid = mesh.gid,
            .dense = dense,
            .transform = mesh.transform,
            .skin = mesh.skin,
        });
    }

    if (blob.skeleton) |skeleton| {
        const kind, const dense = resolver.lookup(resolved, skeleton.gid) orelse return error.InvalidSkeletonGid;
        if (kind != .skeleton) return error.InvalidSkeletonKind;

        const skins = try alloc.alloc(Skin, skeleton.skins_volumes.len);
        const volumes = try alloc.alloc(VolumeLocation, skeleton.skins_volumes.len);

        var initialized: usize = 0;
        errdefer for (0..initialized) |i| {
            skins[i].deinit(alloc);
            self.free_volume_loc(alloc, volumes[i]) catch {};
        };
        errdefer alloc.free(skins);
        errdefer alloc.free(volumes);

        for (skeleton.skins_volumes, skins, volumes) |source, *dst_skin, *dst_volume| {
            if (source.volumes.len != 0 and source.skin.inverse_bind_matrices.len != source.volumes.len) {
                base.zprobe.event(.err, "Mismatch between volume count and skin joints", .{
                    .volume_count = source.volumes.len,
                    .skin_len = source.skin.inverse_bind_matrices.len,
                });
                return error.VolumeAndSkinMismatch;
            }

            const skeleton_node_indices = try alloc.dupe(u32, source.skin.skeleton_node_indices);
            errdefer alloc.free(skeleton_node_indices);

            const inverse_bind_matrices = try alloc.dupe(base.zmath.Mat, source.skin.inverse_bind_matrices);
            errdefer alloc.free(inverse_bind_matrices);

            dst_skin.* = .{
                .skeleton_node_indices = skeleton_node_indices,
                .inverse_bind_matrices = inverse_bind_matrices,
            };

            dst_volume.* = try self.alloc_volume_loc(alloc, @ptrCast(source.volumes));
            errdefer self.free_volume_loc(alloc, dst_volume.*);
            if (source.volumes.len != 0) self.gpu_volumes_dirty = true;

            initialized += 1;
        }

        model.skeleton = .{
            .gid = skeleton.gid,
            .dense = dense,
            .skins = skins,
            .volumes = volumes,
        };
    }
}

pub fn release(self: *ModelRegistry, alloc: Allocator, id: u32) !void {
    const s = zprobe.span("ModelRegistry/release", .{ .id = id });
    s.enter();
    defer s.exit();

    const model = &self.models.items[id];

    model.meshes.deinit(alloc);
    if (model.skeleton) |*skeleton| {
        for (skeleton.skins) |*skin| skin.deinit(alloc);
        alloc.free(skeleton.skins);

        for (skeleton.volumes) |volume_loc| try self.free_volume_loc(alloc, volume_loc);
        alloc.free(skeleton.volumes);
    }
    model.* = .{};

    try self.free_models.append(alloc, id);
}

pub fn ingest(io: std.Io, alloc: Allocator, location: types.IngestLocation, data: IngestModel) types.IngestError!types.Entry {
    const file = try location.prefix_dir.createFile(io, location.path, .{});
    defer file.close(io);

    var writer_buffer: [1024]u8 = undefined;
    var file_writer = file.writer(io, &writer_buffer);
    var stringify = std.json.Stringify{
        .writer = &file_writer.interface,
        .options = .{
            .whitespace = .indent_2,
        },
    };

    try stringify.write(data);
    try file_writer.flush();

    var entry: types.Entry = .{
        .generation = 0,
        .kind = .model,
        .cold_asset = .{
            .location = location.loc,
            .offset = 0,
            .size = file_writer.logicalPos(),
        },
    };

    const total = data.meshes.len + (if (data.skeleton) |_| @as(usize, 1) else 0);
    try entry.deps.necessary.ensureCapacity(alloc, total);
    try entry.deps.gids.ensureCapacity(alloc, total);

    for (0.., data.meshes) |i, mesh| {
        entry.deps.necessary.setAssumeCapacity(i);
        entry.deps.gids.addOneAssumeCapacity().* = mesh.gid;
    }

    if (data.skeleton) |s| {
        entry.deps.necessary.setAssumeCapacity(data.meshes.len);
        entry.deps.gids.addOneAssumeCapacity().* = s.gid;
    }

    return entry;
}

pub fn tick(self: *ModelRegistry, ctx: base.Ctx.Query(&.{ .transport, .device, .vma_allocator, .graphics_family, .transport_family, .destroy_queue })) !void {
    const s = zprobe.span("ModelRegistry/tick", .{});
    s.enter();
    defer s.exit();

    if (try ctx.view.transport.isReady(self.volumes_ticket)) {
        self.volumes_ticket = .none;

        std.mem.swap(base.Buffer, &self.current_volumes_buf, &self.staging_volumes_buf);

        self.volumes_upload_gen += 1;

        zprobe.event(.debug, "buffer swap", .{ .upload_generation = self.volumes_upload_gen });
    }

    if (!self.gpu_volumes_dirty) return;
    self.gpu_volumes_dirty = false;

    ctx.view.transport.unqueue(self.volumes_ticket, false);

    var first_use = false;
    if (self.staging_volumes_buf.size < self.volumes.items.len*@sizeOf([6]f32)) {
        self.staging_volumes_buf.deinit(.from(ctx));
        self.staging_volumes_buf = try .init(.from(ctx), .graphics, "Model volumes buffer", self.volumes.items.len*@sizeOf([6]f32), .{ .transfer_dst_bit = true, .storage_buffer_bit = true }, .gpu_only);

        first_use = true;
    }

    errdefer self.volumes_ticket = .none;
    self.volumes_ticket = try ctx.view.transport.uploadBufferStaged(false, std.mem.sliceAsBytes(self.volumes.items), self.staging_volumes_buf.handle, 0, .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true }, .{ .memory_read_bit = true }, first_use);
    errdefer ctx.view.transport.unqueue(self.volumes_ticket.*, false);
}

fn alloc_volume_loc(self: *ModelRegistry, alloc: Allocator, volumes: [][6]f32) !VolumeLocation {
    if (volumes.len == 0) return .none;

    const range: base.util.Range = if (self.free_volumes.takeBestFit(@intCast(volumes.len))) |range| range else blk: {
        const start = self.volumes.items.len;
        _ = try self.volumes.addManyAsSlice(alloc, volumes.len);
        break :blk .{ .start = @intCast(start), .end = @intCast(self.volumes.items.len) };
    };

    @memcpy(self.volumes.items[range.start..range.end], volumes);

    return .{
        .ready_from = self.volumes_upload_gen + 1,
        .range = range,
    };
}

inline fn free_volume_loc(self: *ModelRegistry, alloc: Allocator, loc: VolumeLocation) !void {
    if (loc.isNone()) return;

    self.gpu_volumes_dirty = true;
    try self.free_volumes.add(alloc, loc.range);
}

pub inline fn getMeshGids(self: *const ModelRegistry, id: u32) []const Gid {
    return self.models.items[id].meshes.items(.gid);
}

pub inline fn getMeshDenseIds(self: *const ModelRegistry, id: u32) []const u32 {
    return self.models.items[id].meshes.items(.dense);
}

pub inline fn getMeshTransforms(self: *const ModelRegistry, id: u32) []const base.zmath.Mat {
    return self.models.items[id].meshes.items(.transform);
}

pub inline fn getMeshSkins(self: *const ModelRegistry, id: u32) []const u32 {
    return self.models.items[id].meshes.items(.skin);
}

pub inline fn getSkeleton(self: *const ModelRegistry, id: u32) ?base.util.ConstView(SkeletonData) {
    if (self.models.items[id].skeleton) |skeleton| {
        return base.util.toConstView(skeleton);
    }

    return null;
}

pub inline fn getVolumes(self: *const ModelRegistry, vol_loc: VolumeLocation) [][6]f32 {
    return self.volumes.items[vol_loc.range.start..vol_loc.range.end];
}
