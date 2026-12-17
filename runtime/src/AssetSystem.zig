const std = @import("std");
const base = @import("base");
const zprobe = base.zprobe;

const Allocator = std.mem.Allocator;

pub const TextureRegistry = @import("AssetSystem/TextureRegistry.zig");
pub const MeshRegistry = @import("AssetSystem/MeshRegistry.zig");
pub const GeometryRegistry = @import("AssetSystem/GeometryRegistry.zig");
pub const MaterialRegistry = @import("AssetSystem/MaterialRegistry.zig");
pub const SkeletonRegistry = @import("AssetSystem/SkeletonRegistry.zig");
pub const ModelRegistry = @import("AssetSystem/ModelRegistry.zig");
const Loader = @import("AssetSystem/Loader.zig");
const resolver = @import("AssetSystem/resolver.zig");

const types = @import("AssetSystem/Types.zig");
pub const Gid = types.Gid;
pub const Kind = types.Kind;
const Entry = types.Entry;

const AssetSystem = @This();

alloc: Allocator,
loader: Loader,
threaded_io: std.Io.Threaded,

entries: std.MultiArrayList(Entry) = .empty,
free_entries: std.ArrayList(u32) = .empty,

texture_reg: TextureRegistry,
mesh_reg: MeshRegistry,
geometry_reg: GeometryRegistry,
material_reg: MaterialRegistry,
skeleton_reg: SkeletonRegistry,
model_reg: ModelRegistry,

pending_patches: std.ArrayList(types.Patch) = .empty,

pub fn io(self: *AssetSystem) std.Io {
    return self.threaded_io.io();
}

pub const ManifestReader = union(enum) {
    reader: *std.Io.Reader,
    default: struct {
        path_prefix: []const u8,
    },
};

/// allocator needs to be thread safe
pub fn init(ctx: base.Ctx.Query(&.{ .device, .vma_allocator, .transport, .graphics_queue }), alloc: Allocator, tmp_alloc: Allocator, manifest_reader: ManifestReader) !AssetSystem {
    var threaded_io = std.Io.Threaded.init(alloc, .{
        .disable_memory_mapping = false,
        .concurrent_limit = .unlimited,
    });
    errdefer threaded_io.deinit();
    const init_io = threaded_io.io();

    var arena_alloc = std.heap.ArenaAllocator.init(tmp_alloc);
    defer arena_alloc.deinit();
    const tmp_arena_alloc = arena_alloc.allocator();

    const manifest = switch (manifest_reader) {
        .default => |d| Manifest{
            .loader = .{
                .path_prefix = d.path_prefix,
            },
        },
        .reader => |r| blk: {
            var json_reader = std.json.Reader.init(tmp_arena_alloc, r);
            defer json_reader.deinit();

            break :blk try std.json.parseFromTokenSourceLeaky(Manifest, tmp_arena_alloc, &json_reader, .{ .ignore_unknown_fields = true });
        },
    };

    var loader = try Loader.init(init_io, alloc, &manifest.loader);
    errdefer loader.deinit(alloc, init_io);

    var entries: std.MultiArrayList(Entry) = .empty;
    errdefer entries.deinit(alloc);
    errdefer {
        const slice = entries.slice();
        for (slice.items(.dense), slice.items(.name), slice.items(.deps), slice.items(.rdeps)) |dense, name, *deps, *rdeps| {
            if (dense == Entry.none.dense) continue;

            alloc.free(name);
            deps.necessary.deinit(alloc);
            deps.gids.deinit(alloc);
            rdeps.deinit(alloc);
        }
    }
    try entries.ensureTotalCapacity(alloc, manifest.entries.len);

    for (manifest.entries) |manifest_entry| {
        const gid = manifest_entry.gid;
        while (entries.len <= gid.slot) {
            try entries.append(alloc, .none);
        }

        if (entries.get(gid.slot).isNone()) {
            var entry: Entry = .{
                .generation = gid.gen,
                .kind = manifest_entry.kind,
                .cold_asset = manifest_entry.cold_asset,
            };

            entry.name = try alloc.dupe(u8, manifest_entry.name);
            errdefer alloc.free(entry.name);

            try entry.deps.necessary.ensureCapacity(alloc, manifest_entry.deps.len);
            errdefer entry.deps.necessary.deinit(alloc);

            try entry.deps.gids.ensureCapacity(alloc, manifest_entry.deps.len);
            errdefer entry.deps.gids.deinit(alloc);

            for (0.., manifest_entry.deps) |i, dep| {
                entry.deps.gids.addOneAssumeCapacity().* = dep.gid;
                entry.deps.necessary.setAssumeCapacity(i);
            }

            try entry.rdeps.ensureCapacity(alloc, manifest_entry.rdeps.len);
            errdefer entry.rdeps.deinit(alloc);

            for (manifest_entry.rdeps) |rdep| {
                entry.rdeps.addOneAssumeCapacity().* = rdep;
            }

            entries.set(gid.slot, entry);
        } else return error.DuplicateGidEntry;
    }

    var free_entries: std.ArrayList(u32) = .empty;
    errdefer free_entries.deinit(alloc);

    const slice = entries.slice();
    const dense = slice.items(.dense);
    for (dense, 0..) |*d, i| {
        if (d.* == Entry.none.dense) {
            try free_entries.append(alloc, @intCast(i));
        }
    }

    const gens = slice.items(.generation);
    for (slice.items(.deps), slice.items(.rdeps)) |*deps, *rdeps| {
        for (deps.gids.items()) |gid| {
            if (gid.slot >= entries.len) return error.DanglingDependency;
            if (dense[gid.slot] == Entry.none.dense) return error.DanglingDependency;
            if (gens[gid.slot] != gid.gen) return error.DanglingDependency;
        }

        for (rdeps.items()) |gid| {
            if (gid.slot >= entries.len) return error.DanglingDependency;
            if (dense[gid.slot] == Entry.none.dense) return error.DanglingDependency;
            if (gens[gid.slot] != gid.gen) return error.DanglingDependency;
        }
    }

    const valid_entry_count = entries.len - free_entries.items.len;
    zprobe.event(.info, "asset system initialized", .{
        .valid_entries = valid_entry_count,
        .free_entry_slots = free_entries.items.len,
        .locations = loader.locations.items.len,
    });
    if (loader.locations.items.len <= 10) {
        for (loader.locations.items, 0..) |location, i| {
            if (!location.isNone()) {
                zprobe.event(.info, "asset location", .{ .index = i, .path = location.path });
            }
        }
    }

    var texture_reg = try TextureRegistry.init(ctx, alloc);
    errdefer texture_reg.deinitNow(.from(ctx));

    var mesh_reg = MeshRegistry.init();
    errdefer mesh_reg.deinitNow(.from(ctx), alloc);

    var geometry_reg = GeometryRegistry.init();
    errdefer geometry_reg.deinitNow(.from(ctx), alloc);

    var material_reg = MaterialRegistry.init();
    errdefer material_reg.deinitNow(.from(ctx), alloc);

    var skeleton_reg = SkeletonRegistry.init();
    errdefer skeleton_reg.deinit(alloc);

    var model_reg = ModelRegistry.init();
    errdefer model_reg.deinit(alloc);

    return .{
        .alloc = alloc,
        .loader = loader,
        .threaded_io = threaded_io,
        .entries = entries,
        .free_entries = free_entries,
        .texture_reg = texture_reg,
        .mesh_reg = mesh_reg,
        .geometry_reg = geometry_reg,
        .material_reg = material_reg,
        .skeleton_reg = skeleton_reg,
        .model_reg = model_reg,
    };
}

pub fn deinit(self: *AssetSystem, ctx: base.Ctx.Query(&.{ .destroy_queue, .transport })) void {
    self.loader.deinit(self.alloc, self.io());
    self.threaded_io.deinit();

    for (self.entries.items(.name)) |name| {
        self.alloc.free(name);
    }
    self.entries.deinit(self.alloc);
    self.free_entries.deinit(self.alloc);

    self.texture_reg.deinit(.from(ctx));
    self.mesh_reg.deinit(.from(ctx), self.alloc);
    self.geometry_reg.deinit(.from(ctx), self.alloc);
    self.material_reg.deinit(.from(ctx), self.alloc);
    self.skeleton_reg.deinit(self.alloc);
    self.model_reg.deinit(.from(ctx), self.alloc);

    self.pending_patches.deinit(self.alloc);
}

pub const KindData = union(Kind) {
    texture: TextureRegistry.IngestTexture,
    sampled_texture: TextureRegistry.IngestSampledTexture,
    material_schema: MaterialRegistry.IngestSchema,
    material_instance: MaterialRegistry.IngestInstance,
    geometry: GeometryRegistry.IngestGeometry,
    mesh: MeshRegistry.MeshDescBlob,
    model: ModelRegistry.IngestModel,
    skeleton: SkeletonRegistry.IngestData,
};

pub fn finalizeAsset(self: *AssetSystem, entry: Entry, dupe_entry_name: bool) !Gid {
    if (entry.isNone()) return error.EntryIsNone;
    const gens = self.entries.items(.generation);

    var e = entry;
    for (e.deps.gids.items()) |gid| {
        if (gid.slot >= self.entries.len) {
            return error.NonExistentGidReferenced;
        }
        if (gens[gid.slot] != gid.gen) return error.StaleGidReferenced;
    }

    // Reserve every reverse-dependency append before publishing this entry.
    // Count repeated dependencies together because they each need a slot.
    for (e.deps.gids.items(), 0..) |dep_gid, i| {
        if (std.mem.indexOfScalar(Gid, e.deps.gids.items()[0..i], dep_gid) != null) continue;
        var occurrences: usize = 1;
        for (e.deps.gids.items()[i + 1 ..]) |later_gid| {
            if (later_gid == dep_gid) occurrences += 1;
        }
        try self.entries.items(.rdeps)[dep_gid.slot].ensureUnusedCapacity(self.alloc, occurrences);
    }

    const reusing_slot = self.free_entries.items.len != 0;
    if (!reusing_slot) try self.entries.ensureUnusedCapacity(self.alloc, 1);

    if (dupe_entry_name) e.name = try self.alloc.dupe(u8, entry.name);
    errdefer if (dupe_entry_name) self.alloc.free(e.name);

    const gid = if (reusing_slot) blk: {
        const slot = self.free_entries.pop().?;
        e.generation = gens[slot] + 1;
        self.entries.set(slot, e);

        break :blk Gid{ .gen = e.generation, .slot = slot };
    } else blk: {
        e.generation = 0;
        self.entries.appendAssumeCapacity(e);

        break :blk Gid{
            .gen = e.generation,
            .slot = @intCast(self.entries.len - 1),
        };
    };
    const rdepss = self.entries.items(.rdeps);
    for (e.deps.gids.items()) |dep_gid| {
        const rdeps = &rdepss[dep_gid.slot];
        for (rdeps.items()) |rdep_gid| {
            std.debug.assert(rdep_gid != gid);
        }

        rdeps.addOneAssumeCapacity().* = gid;
    }

    zprobe.event(.info, "AssetSystem/finalizeAsset", .{
        .gid_gen = gid.gen,
        .gid_slot = gid.slot,
        .kind = @tagName(e.kind),
        .name = e.name,
    });

    return gid;
}

fn makeTargetPath(self: *AssetSystem, target_path: []const u8) ![]u8 {
    var target_exists = true;
    var increment: usize = 0;
    var path: []const u8 = &.{};
    var buf: []u8 = &.{};
    defer self.alloc.free(buf);

    while (true) {
        path = if (increment == 0) target_path else blk: {
            if (increment == 1) buf = try self.alloc.alloc(u8, target_path.len + 21); // 20 digits in 2^64 + '-'
            break :blk try std.fmt.bufPrint(buf, "{s}-{}", .{ target_path, increment });
        };

        target_exists = true;
        self.loader.locations_path_prefix.access(self.io(), path, .{}) catch |e| switch (e) {
            error.FileNotFound => target_exists = false,
            else => return e,
        };

        if (!target_exists) break;
        increment += 1;
    }

    return self.alloc.dupe(u8, path);
}

/// up to the caller to clean up `data` after awaiting/cancelling the future
/// cleanup after cancelling via `ingest_asset_cleanup`
/// after awaiting asset needs to be finalized via `finalize_asset` to get a Gid
pub fn ingestAsset(self: *AssetSystem, data: KindData, target_path: []const u8) !std.Io.Future(types.IngestError!Entry) {
    const path = try makeTargetPath(self, target_path);
    const loc = self.loader.newLocation(self.alloc, path) catch |e| {
        self.alloc.free(path);
        return e;
    };
    zprobe.event(.info, "AssetSystem/ingestAsset", .{ .kind = @tagName(std.meta.activeTag(data)), .path = path, .location = loc });
    errdefer self.loader.removeLocation(self.alloc, self.io(), loc) catch {};

    const location: types.IngestLocation = .{
        .loc = loc,
        .path = self.loader.locations.items[loc].path,
        .prefix_dir = self.loader.locations_path_prefix,
    };

    const asset_io = self.io();
    const ret = try switch (data) {
        .texture => |d| asset_io.concurrent(TextureRegistry.ingestTexture, .{ asset_io, location, d }),
        .sampled_texture => |d| asset_io.concurrent(TextureRegistry.ingestSampledTexture, .{ self.alloc, asset_io, location, d }),
        .material_schema => |d| asset_io.concurrent(MaterialRegistry.ingestSchema, .{ asset_io, location, d }),
        .material_instance => |d| asset_io.concurrent(MaterialRegistry.ingestInstance, .{ self.alloc, asset_io, location, d }),
        .geometry => |d| asset_io.concurrent(GeometryRegistry.ingest, .{ asset_io, location, d }),
        .mesh => |d| asset_io.concurrent(MeshRegistry.ingest, .{ self.alloc, asset_io, location, d }),
        .model => |d| asset_io.concurrent(ModelRegistry.ingest, .{ asset_io, self.alloc, location, d }),
        .skeleton => |d| asset_io.concurrent(SkeletonRegistry.ingest, .{ asset_io, location, d }),
    };
    return ret;
}

/// only to be called on an entry returned from `ingest_asset` to cancel the ingestion
pub fn ingestAssetCleanup(self: *AssetSystem, e: *Entry) void {
    const loc = e.cold_asset.location;
    self.loader.removeLocation(self.alloc, self.io(), loc) catch {};

    e.deps.gids.deinit(self.alloc);
    e.deps.necessary.deinit(self.alloc);
    e.rdeps.deinit(self.alloc);
}

pub fn removeAsset(self: *AssetSystem, gid: Gid) !void {
    var slice = self.entries.slice();

    if (slice.len <= gid.slot) return error.OutOfBoundsGitSlot;
    if (slice.items(.generation)[gid.slot] != gid.gen) return error.NonExistentGidReferenced;
    if (slice.items(.ref_count)[gid.slot] != 0) return error.RefCountNotZero;

    var e = slice.get(gid.slot);
    if (e.isNone()) return; // NOTE: should imply that it's in `free_entries`

    try self.free_entries.ensureUnusedCapacity(self.alloc, 1);

    const s = zprobe.span("AssetSystem/removeAsset", .{ .gid_gen = gid.gen, .gid_slot = gid.slot, .kind = @tagName(e.kind), .name = e.name });
    s.enter();
    defer s.exit();

    self.ingestAssetCleanup(&e);

    slice.set(gid.slot, Entry.none);
    self.free_entries.appendAssumeCapacity(gid.slot);

    zprobe.event(.info, "completed", .{});
}

/// gid of the first non-none entry with the given kind and name
pub fn findEntry(self: *const AssetSystem, kind: Kind, name: []const u8) ?Gid {
    const slice = self.entries.slice();
    for (0.., slice.items(.name), slice.items(.kind)) |i, entry_name, entry_kind| {
        if (entry_kind == kind and std.mem.eql(u8, entry_name, name)) {
            return .{ .gen = slice.items(.generation)[i], .slot = @intCast(i) };
        }
    }
    return null;
}

/// registry index of a requested (acquired) asset; for sampled textures this is
/// the texture pool slot
pub fn denseIndex(self: *const AssetSystem, gid: Gid) u32 {
    return self.entries.items(.dense)[gid.slot];
}

pub fn tick(self: *AssetSystem, ctx: base.Ctx.Query(&.{ .device, .transport, .vma_allocator, .graphics_family, .transport_family, .destroy_queue })) !void {
    var s = zprobe.span("AssetSystem/tick", .{});
    s.enter();
    defer s.exit();

    const slice = self.entries.slice();
    const dense = slice.items(.dense);
    const kinds = slice.items(.kind);
    const gens = slice.items(.generation);

    var i: usize = 0;
    while (i < self.pending_patches.items.len) {
        const pending = self.pending_patches.items[i];
        {
            const patch_gid, const patch_dense = pending.patch();
            const target_gid = pending.target();
            std.debug.assert(patch_gid.slot < slice.len);
            std.debug.assert(patch_gid.gen == gens[patch_gid.slot]);
            std.debug.assert(patch_dense == dense[patch_gid.slot]);

            std.debug.assert(target_gid.slot < slice.len);
            std.debug.assert(target_gid.gen == gens[target_gid.slot]);
        }

        const remove = switch (pending) {
            .geometry_to_mesh => |patch| blk: {
                std.debug.assert(kinds[patch.patch_gid.slot] == .geometry);
                if (!try self.geometry_reg.isReady(.from(ctx), patch.patch_dense)) break :blk false;

                std.debug.assert(kinds[patch.target_mesh.slot] == .mesh);
                try self.mesh_reg.patch(dense[patch.target_mesh.slot], .{ patch.patch_gid, patch.patch_dense }, &self.geometry_reg, &self.material_reg);

                break :blk true;
            },
            .material_instance_to_mesh => |patch| blk: {
                std.debug.assert(kinds[patch.patch_gid.slot] == .material_instance);

                const schema_dense = self.material_reg.getInstanceSchema(patch.patch_dense);
                const upload_generation = self.material_reg.getUploadGeneration(schema_dense);
                if (upload_generation <= patch.upload_generation) break :blk false;

                std.debug.assert(kinds[patch.target_mesh.slot] == .mesh);
                try self.mesh_reg.patch(dense[patch.target_mesh.slot], .{ patch.patch_gid, patch.patch_dense }, &self.geometry_reg, &self.material_reg);
                try self.mesh_reg.patch(dense[patch.target_mesh.slot], .{ patch.schema_gid, schema_dense }, &self.geometry_reg, &self.material_reg);

                break :blk true;
            },
        };

        if (remove) {
            const patch_gid, _ = pending.patch();
            const target_gid = pending.target();
            zprobe.event(.debug, "patch applied", .{
                .patch_gen = patch_gid.gen,
                .patch_slot = patch_gid.slot,
                .target_gen = target_gid.gen,
                .target_slot = target_gid.slot,
            });
            _ = self.pending_patches.swapRemove(i);
        } else i += 1;
    }

    try self.material_reg.tick(.from(ctx));
    try self.texture_reg.tick(.from(ctx));
    try self.mesh_reg.tick(.from(ctx));
    try self.model_reg.tick(.from(ctx));
}

pub const GidError = error{
    IdOutOfRange,
    GenerationMismatch,
};

pub const CommandBuffer = struct {
    const Op = struct {
        delta: i32,
        dense: u32,
        kind: Kind,
    };

    alloc: Allocator,
    asset_system: *const AssetSystem,

    ops: std.AutoHashMapUnmanaged(Gid, Op) = .empty,
    visited: std.AutoHashMapUnmanaged(Gid, void) = .empty, // per-walk dedup scratch
    order: std.ArrayList(Gid) = .empty, // releases (pre-order) then acquires (post-order), built by buildOrder

    pub fn init(asset_system: *const AssetSystem, alloc: Allocator) CommandBuffer {
        return .{
            .asset_system = asset_system,
            .alloc = alloc,
        };
    }

    pub fn deinit(self: *CommandBuffer) void {
        self.ops.deinit(self.alloc);
        self.visited.deinit(self.alloc);
        self.order.deinit(self.alloc);
    }

    pub fn clear(self: *CommandBuffer) void {
        self.deinit();
        self.ops = .empty;
        self.visited = .empty;
        self.order = .empty;
    }

    pub fn request(self: *CommandBuffer, gid: Gid) (GidError || error{OutOfMemory})!void {
        try self.walk(gid, 1);
    }

    pub fn release(self: *CommandBuffer, gid: Gid) (GidError || error{OutOfMemory})!void {
        try self.walk(gid, -1);
    }

    fn walk(self: *CommandBuffer, gid: Gid, step: i32) (GidError || error{OutOfMemory})!void {
        defer self.visited.clearRetainingCapacity();
        try self.walkRec(self.asset_system.entries.slice(), gid, step);
    }

    fn walkRec(self: *CommandBuffer, slice: std.MultiArrayList(Entry).Slice, gid: Gid, step: i32) (GidError || error{OutOfMemory})!void {
        if (self.visited.contains(gid)) return;

        if (gid.slot >= slice.len) return GidError.IdOutOfRange;
        if (slice.items(.generation)[gid.slot] != gid.gen) return GidError.GenerationMismatch;

        try self.visited.put(self.alloc, gid, {});

        const gop = try self.ops.getOrPut(self.alloc, gid);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .delta = 0,
                .dense = slice.items(.dense)[gid.slot],
                .kind = slice.items(.kind)[gid.slot],
            };
        }
        gop.value_ptr.delta += step;

        var deps = &slice.items(.deps)[gid.slot];
        for (deps.gids.items(), 0..) |dep, ix| {
            if (!deps.necessary.isSet(ix)) continue;

            try self.walkRec(slice, dep, step);
        }
    }

    fn buildOrder(self: *CommandBuffer) !void {
        self.order.clearRetainingCapacity();
        defer self.visited.clearRetainingCapacity();

        const slice = self.asset_system.entries.slice();

        {
            var it = self.ops.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.delta >= 0) continue;
                try self.buildOrderDfsPre(slice, kv.key_ptr.*);
            }
        }

        {
            var it = self.ops.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.delta <= 0) continue;
                try self.buildOrderDfsPost(slice, kv.key_ptr.*);
            }
        }
    }

    fn buildOrderDfsPre(self: *CommandBuffer, slice: std.MultiArrayList(Entry).Slice, gid: Gid) !void {
        if (self.visited.contains(gid) or !self.ops.contains(gid)) return;
        try self.visited.put(self.alloc, gid, {});
        try self.order.append(self.alloc, gid);

        const deps = &slice.items(.deps)[gid.slot];
        for (deps.gids.items(), 0..) |dep, ix| {
            if (!deps.necessary.isSet(ix)) continue;
            try self.buildOrderDfsPre(slice, dep);
        }
    }

    fn buildOrderDfsPost(self: *CommandBuffer, slice: std.MultiArrayList(Entry).Slice, gid: Gid) !void {
        if (self.visited.contains(gid) or !self.ops.contains(gid)) return;
        try self.visited.put(self.alloc, gid, {});

        const deps = &slice.items(.deps)[gid.slot];
        for (deps.gids.items(), 0..) |dep, ix| {
            if (!deps.necessary.isSet(ix)) continue;
            try self.buildOrderDfsPost(slice, dep);
        }
        try self.order.append(self.alloc, gid);
    }
};

pub fn newCommandBuffer(self: *const AssetSystem, cmd_alloc: Allocator) CommandBuffer {
    return CommandBuffer.init(self, cmd_alloc);
}

pub fn submit(self: *AssetSystem, ctx: base.Ctx.Query(&.{ .device, .vma_allocator, .destroy_queue, .transport, .graphics_family, .transport_family }), cmds: *CommandBuffer) !void {
    var s = zprobe.span("AssetSystem/submit", .{});
    s.enter();
    defer s.exit();

    const slice = self.entries.slice();
    const cold_assets = slice.items(.cold_asset);
    const deps = slice.items(.deps);
    const rdeps = slice.items(.rdeps);
    const dense = slice.items(.dense);
    const kind = slice.items(.kind);

    var it = cmds.ops.iterator();
    while (it.next()) |kv| {
        const op = kv.value_ptr;
        if (op.dense != std.math.maxInt(u32)) continue;
        if (op.delta == 0) continue;
        std.debug.assert(op.delta > 0); // implies a double release

        op.dense = try switch (op.kind) {
            .texture => self.texture_reg.newTexture(),
            .sampled_texture => self.texture_reg.newSampledTexture(.from(ctx)),
            .material_schema => self.material_reg.newSchema(self.alloc),
            .material_instance => self.material_reg.newInstance(self.alloc),
            .geometry => self.geometry_reg.new(self.alloc),
            .mesh => self.mesh_reg.new(self.alloc),
            .model => self.model_reg.new(self.alloc),
            .skeleton => self.skeleton_reg.new(self.alloc),
        };

        dense[kv.key_ptr.slot] = op.dense;
    }

    try cmds.buildOrder();

    for (cmds.order.items) |gid| {
        const op = cmds.ops.get(gid).?;
        zprobe.event(.debug, "delta", .{ .gid_gen = gid.gen, .gid_slot = gid.slot, .delta = op.delta });
    }

    var resolve_buf: std.ArrayList(resolver.ResolvedEntry) = .empty;
    defer resolve_buf.deinit(self.alloc);

    var i: usize = 0;
    const len = cmds.order.items.len;

    while (i < len) : (i += 1) {
        const gid = cmds.order.items[i];
        const op = cmds.ops.get(gid).?;
        if (op.delta >= 0) break;
        std.debug.assert(op.dense != std.math.maxInt(u32));

        const delta: u32 = @intCast(-op.delta);
        const ref_count = &slice.items(.ref_count)[gid.slot];
        std.debug.assert(ref_count.* >= delta);
        ref_count.* -= delta;
        if (ref_count.* != 0) continue;

        try switch (op.kind) {
            .texture => self.texture_reg.releaseTexture(.from(ctx), op.dense),
            .sampled_texture => self.texture_reg.releaseSampledTexture(.from(ctx), op.dense),
            .material_schema => {
                try self.material_reg.releaseSchema(.from(ctx), self.alloc, op.dense);
                for (rdeps[gid.slot].items()) |rdep_gid| {
                    const rdep_dense = dense[rdep_gid.slot];
                    if (rdep_dense == std.math.maxInt(u32)) continue;
                    if (kind[rdep_gid.slot] != .mesh) continue;

                    try self.mesh_reg.patch(rdep_dense, .{ gid, std.math.maxInt(u32) }, &self.geometry_reg, &self.material_reg);
                }
            },
            .material_instance => {
                for (rdeps[gid.slot].items()) |rdep_gid| {
                    const rdep_dense = dense[rdep_gid.slot];
                    if (rdep_dense == std.math.maxInt(u32)) continue;
                    if (kind[rdep_gid.slot] != .mesh) continue;

                    try self.mesh_reg.patch(rdep_dense, .{ gid, std.math.maxInt(u32) }, &self.geometry_reg, &self.material_reg);
                }
                try self.material_reg.releaseInstance(self.alloc, op.dense);
            },
            .geometry => {
                for (rdeps[gid.slot].items()) |rdep_gid| {
                    const rdep_dense = dense[rdep_gid.slot];
                    if (rdep_dense == std.math.maxInt(u32)) continue;
                    if (kind[rdep_gid.slot] != .mesh) continue;

                    try self.mesh_reg.patch(rdep_dense, .{ gid, std.math.maxInt(u32) }, &self.geometry_reg, &self.material_reg);
                }
                try self.geometry_reg.release(.from(ctx), self.alloc, op.dense);
            },
            .mesh => self.mesh_reg.release(self.alloc, op.dense),
            .model => self.model_reg.release(self.alloc, op.dense),
            .skeleton => self.skeleton_reg.release(self.alloc, op.dense),
        };

        {
            var j: usize = 0;
            while (j < self.pending_patches.items.len) {
                if (self.pending_patches.items[j].target() == gid or self.pending_patches.items[j].patch().@"0" == gid) {
                    _ = self.pending_patches.swapRemove(j);
                } else j += 1;
            }

            dense[gid.slot] = std.math.maxInt(u32);
        }
    }

    while (i < len) : (i += 1) {
        const gid = cmds.order.items[i];
        const op = cmds.ops.get(gid).?;
        std.debug.assert(op.delta > 0);

        const delta: u32 = @intCast(op.delta);
        const ref_count = &slice.items(.ref_count)[gid.slot];
        if (ref_count.* != 0) {
            ref_count.* += delta;
            continue;
        }
        const cold = &cold_assets[gid.slot];

        resolve_buf.clearRetainingCapacity();
        for (deps[gid.slot].gids.items()) |dep_gid| {
            try resolve_buf.append(self.alloc, .{
                .gid = dep_gid,
                .kind = kind[dep_gid.slot],
                .dense = dense[dep_gid.slot],
            });
        }

        switch (op.kind) {
            .texture => try self.texture_reg.acquireTexture(.from(ctx), self.io(), &self.loader, cold, op.dense),
            .sampled_texture => try self.texture_reg.acquireSampledTexture(.from(ctx), self.io(), &self.loader, resolve_buf.items, cold, op.dense),
            .material_schema => try self.material_reg.acquireSchema(self.alloc, self.io(), &self.loader, cold, op.dense),
            .material_instance => {
                const upload_generation, const schema_gid = try self.material_reg.acquireInstance(self.alloc, self.io(), &self.loader, resolve_buf.items, cold, op.dense);

                for (rdeps[gid.slot].items()) |rdep_gid| {
                    const rdep_dense = dense[rdep_gid.slot];
                    if (rdep_dense == std.math.maxInt(u32)) continue;
                    if (kind[rdep_gid.slot] != .mesh) continue;

                    try self.pending_patches.append(self.alloc, .{
                        .material_instance_to_mesh = .{
                            .upload_generation = upload_generation,
                            .schema_gid = schema_gid,
                            .patch_gid = gid,
                            .patch_dense = op.dense,
                            .target_mesh = rdep_gid,
                        },
                    });
                }
            },
            .geometry => {
                try self.geometry_reg.acquire(.from(ctx), self.alloc, self.io(), &self.loader, cold, op.dense);

                for (rdeps[gid.slot].items()) |rdep_gid| {
                    const rdep_dense = dense[rdep_gid.slot];
                    if (rdep_dense == std.math.maxInt(u32)) continue;
                    if (kind[rdep_gid.slot] != .mesh) continue;

                    try self.pending_patches.append(self.alloc, .{ .geometry_to_mesh = .{
                        .patch_gid = gid,
                        .patch_dense = op.dense,
                        .target_mesh = rdep_gid,
                    } });
                }
            },
            .mesh => try self.mesh_reg.acquire(.from(ctx), self.alloc, self.io(), &self.loader, resolve_buf.items, cold, &self.geometry_reg, &self.material_reg, .{
                .target_mesh = gid,
                .patches = &self.pending_patches,
                .alloc = self.alloc,
            }, op.dense),
            .model => try self.model_reg.acquire(self.alloc, self.io(), &self.loader, resolve_buf.items, cold, op.dense),
            .skeleton => try self.skeleton_reg.acquire(self.alloc, self.io(), &self.loader, cold, op.dense),
        }
        ref_count.* = delta;
    }

    cmds.ops.clearRetainingCapacity();
    cmds.order.clearRetainingCapacity();
}

const ManifestEntry = struct {
    const Dep = struct {
        gid: Gid,
        necessary: bool,
    };

    name: []const u8,

    gid: Gid,
    kind: Kind,

    cold_asset: Loader.ColdAsset,

    deps: []Dep,
    rdeps: []Gid,
};

const Manifest = struct {
    entries: []ManifestEntry = &.{},
    loader: Loader.Manifest,
};

pub fn save_manifest(self: *const AssetSystem, jws: *std.json.Stringify) !void {
    try jws.beginObject();

    try jws.objectFieldRaw("\"entries\"");
    try jws.beginArray();
    const slice = self.entries.slice();
    for (0.., slice.items(.generation), slice.items(.name), slice.items(.kind), slice.items(.cold_asset), slice.items(.deps), slice.items(.rdeps)) |i, gen, name, kind, cold_asset, *deps, *rdeps| {
        if (self.entries.get(i).isNone()) continue;

        try jws.beginObject();
        try jws.objectFieldRaw("\"name\"");
        try jws.write(name);

        try jws.objectFieldRaw("\"gid\"");
        try jws.write(Gid{ .gen = gen, .slot = @intCast(i) });

        try jws.objectFieldRaw("\"kind\"");
        try jws.write(kind);

        try jws.objectFieldRaw("\"cold_asset\"");
        try jws.write(cold_asset);

        try jws.objectFieldRaw("\"deps\"");
        try jws.beginArray();
        for (0.., deps.gids.items()) |necessary_ix, gid| {
            try jws.beginObject();

            try jws.objectFieldRaw("\"gid\"");
            try jws.write(gid);

            try jws.objectFieldRaw("\"necessary\"");
            try jws.write(deps.necessary.isSet(necessary_ix));

            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectFieldRaw("\"rdeps\"");
        try jws.write(rdeps.items());

        try jws.endObject();
    }
    try jws.endArray();

    try jws.objectFieldRaw("\"loader\"");
    try jws.write(self.loader);

    try jws.endObject();
}

test {
    std.testing.refAllDecls(@This());
}
