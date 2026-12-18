const std = @import("std");
const runtime = @import("runtime");
const shaders = @import("shaders");
const build_options = @import("build_options");

const DebugDraws = @import("debug_draws.zig");
const pose_bounds = @import("pose_bounds.zig");

const rebuild_assets = build_options.asset_system_rebuild;

const base = runtime.base;
const zgui = base.zgui;
const zm = base.zmath;

const zmesh = runtime.zmesh;
const zcgltf = zmesh.io.zcgltf;

const Culling = runtime.Culling;

fn waitForTick(ctx: base.Ctx.Query(&.{ .transport, .device, .graphics_queue }), tick: base.Transport.Ticket) !void {
    while (!try ctx.view.transport.isReady(tick)) {
        try ctx.view.transport.drain();
        std.Thread.yield() catch {};
    }
}

const Slot = enum { albedo, metallic_roughness, normal, occlusion, emissive };

/// name of the sampled texture backing a material slot; missing slots fall back
/// to the white / flat-normal entries
fn slotName(slot: Slot, texture_index: u32, buf: *[64]u8) []const u8 {
    if (texture_index == runtime.PbrShading.no_texture) {
        return switch (slot) {
            .normal => "sampled_flat_normal",
            else => "sampled_white",
        };
    }
    const color_space = slot == .albedo or slot == .emissive;
    return std.fmt.bufPrint(buf, "sampled_gltf_texture_{d}_{s}", .{ texture_index, if (color_space) "srgb" else "linear" }) catch unreachable;
}

/// ingest an asset into the asset system and finalize it as a named entry;
/// the underlying file is kept on disk for the manifest
fn ingestAndFinalize(asset_system: *runtime.AssetSystem, data: runtime.AssetSystem.KindData, name: []const u8) !runtime.AssetSystem.Gid {
    var future = try asset_system.ingestAsset(data, name);
    var entry = try future.await(asset_system.io());
    entry.name = name;
    return asset_system.finalizeAsset(entry, true);
}

/// build a geometry ingest payload from a parsed mesh lod
fn geometryIngest(lod: runtime.Mesh.Lod) runtime.AssetSystem.GeometryRegistry.IngestGeometry {
    const g = lod.geometry.geo;
    return .{
        .indexed_tangents = (g.stride & runtime.Mesh.Geometry.indexed_tangents_bit) != 0,
        .stride = @intCast(g.stride & runtime.Mesh.Geometry.stride_mask),
        .position_offset = g.position_offset,
        .normal_offset = g.normal_offset,
        .tangent_offset = g.tangent_offset,
        .color0_offset = g.color0_offset,
        .texcoord0_offset = g.texcoord0_offset,
        .texcoord1_offset = g.texcoord1_offset,
        .texcoord2_offset = g.texcoord2_offset,
        .texcoord3_offset = g.texcoord3_offset,
        .joints0_offset = g.joints0_offset,
        .weights0_offset = g.weights0_offset,
        .data = lod.geometry.data,
    };
}

/// Adds meshoptimizer-generated per-corner tangents to a glTF primitive when
/// its normal-mapped material needs them and the source does not provide them.
fn generatePrimitiveTangents(
    alloc: std.mem.Allocator,
    data: *zcgltf.Data,
    mesh_index: u32,
    prim_index: u32,
    result: *runtime.MeshIO.GltfPrimitiveResult,
) !void {
    const meshes = data.meshes orelse return;
    const mesh = &meshes[mesh_index];
    const prim = &mesh.primitives[prim_index];

    var position_accessor: ?*zcgltf.Accessor = null;
    var normal_accessor: ?*zcgltf.Accessor = null;
    var authored_tangents = false;
    for (prim.attributes[0..prim.attributes_count]) |attribute| {
        switch (attribute.type) {
            .position => position_accessor = attribute.data,
            .normal => normal_accessor = attribute.data,
            .tangent => authored_tangents = true,
            else => {},
        }
    }
    if (authored_tangents) return;

    if (result.material_index < 0) return;
    const material_index: usize = @intCast(result.material_index);
    const materials = data.materials orelse return;
    if (material_index >= data.materials_count) return;
    const normal_view = runtime.Texture.parseTextureView(data, materials[material_index].normal_texture);
    if (normal_view.texture_index == null) return;

    const normal_texcoord = if (normal_view.transform) |transform|
        transform.texcoord_override orelse normal_view.texcoord
    else
        normal_view.texcoord;
    if (normal_texcoord >= 4) return error.UnsupportedNormalMapTexcoord;

    var uv_accessor: ?*zcgltf.Accessor = null;
    for (prim.attributes[0..prim.attributes_count]) |attribute| {
        if (attribute.type == .texcoord and attribute.index == @as(i32, @intCast(normal_texcoord))) {
            uv_accessor = attribute.data;
            break;
        }
    }
    const position = position_accessor orelse return;
    const normal = normal_accessor orelse return;
    const uv = uv_accessor orelse return;
    if (position.type.numComponents() != 3 or normal.type.numComponents() != 3 or uv.type.numComponents() != 2) return error.InvalidTangentAttributes;

    const vertex_count = position.count;
    if (normal.count != vertex_count or uv.count != vertex_count) return error.InvalidTangentAttributes;

    const position_values = try alloc.alloc(f32, vertex_count * 3);
    defer alloc.free(position_values);
    const normal_values = try alloc.alloc(f32, vertex_count * 3);
    defer alloc.free(normal_values);
    const uv_values = try alloc.alloc(f32, vertex_count * 2);
    defer alloc.free(uv_values);
    _ = position.unpackFloats(position_values);
    _ = normal.unpackFloats(normal_values);
    _ = uv.unpackFloats(uv_values);

    const positions = try alloc.alloc([3]f32, vertex_count);
    defer alloc.free(positions);
    const normals = try alloc.alloc([3]f32, vertex_count);
    defer alloc.free(normals);
    const uvs = try alloc.alloc([2]f32, vertex_count);
    defer alloc.free(uvs);
    for (0..vertex_count) |i| {
        positions[i] = .{ position_values[i * 3], position_values[i * 3 + 1], position_values[i * 3 + 2] };
        normals[i] = .{ normal_values[i * 3], normal_values[i * 3 + 1], normal_values[i * 3 + 2] };
        uvs[i] = .{ uv_values[i * 2], uv_values[i * 2 + 1] };
    }

    var indices: ?[]u32 = null;
    defer if (indices) |slice| alloc.free(slice);
    if (prim.indices) |index_accessor| {
        indices = try alloc.alloc(u32, index_accessor.unpackIndicesCount());
        _ = index_accessor.unpackIndices(indices.?);
    }
    const draw_count = if (indices) |slice| slice.len else vertex_count;
    const tangents = try alloc.alloc(f32, draw_count * 4);
    defer alloc.free(tangents);
    const indices_const: ?[]const u32 = if (indices) |slice| slice else null;
    zmesh.opt.generateTangents(
        tangents,
        indices_const,
        [3]f32,
        positions,
        [3]f32,
        normals,
        [2]f32,
        uvs,
        .{ .compatible = true },
    );

    // MeshIO stores the index buffer (when present) and packed vertices in
    // geometry data. Append the per-corner float4 tangent stream after them.
    const old_source = result.mesh_io.source;
    var source_reader = std.Io.Reader.fixed(old_source);
    _ = try source_reader.takeStruct(runtime.Mesh.Header, .little);
    const lod_entry = try source_reader.takeStruct(runtime.Mesh.LODEntry, .little);
    const geometry_offset: usize = @intCast(lod_entry.geometry_offset);
    var meta_reader = std.Io.Reader.fixed(old_source[geometry_offset..]);
    var meta = try meta_reader.takeStruct(runtime.Mesh.GeometryMeta, .little);
    const tangent_bytes = std.mem.sliceAsBytes(tangents);

    const new_source = try alloc.alloc(u8, old_source.len + tangent_bytes.len);
    errdefer alloc.free(new_source);
    @memcpy(new_source[0..old_source.len], old_source);
    @memcpy(new_source[old_source.len..], tangent_bytes);

    meta.tangent_offset = @intCast(meta.vertex_size / @sizeOf(u32));
    meta.vertex_size += @intCast(tangent_bytes.len);
    meta.stride &= runtime.Mesh.Geometry.stride_mask;
    var meta_writer = std.Io.Writer.fixed(new_source[geometry_offset .. geometry_offset + @sizeOf(runtime.Mesh.GeometryMeta)]);
    try meta_writer.writeStruct(meta, .little);

    result.mesh_io.source = new_source;
    alloc.free(old_source);
}

/// single-lod mesh blob pointing at an ingested geometry; material gids are
/// placeholder 0,0 until material handling exists. `lods_storage` backs the
/// returned slice; the caller awaits the ingestion before it goes out of scope.
fn meshBlob(mesh: *const runtime.Mesh, geometry_gid: runtime.AssetSystem.Gid, schema_gid: runtime.AssetSystem.Gid, instance_gid: runtime.AssetSystem.Gid, lods_storage: *[1]runtime.AssetSystem.MeshRegistry.LodEntryBlob) runtime.AssetSystem.MeshRegistry.MeshDescBlob {
    const lod = mesh.lods[0];
    lods_storage.* = .{.{
        .geometry = geometry_gid,
        .vertex_count = lod.vertex_count,
        .draw_count = lod.draw_count,
        .material_schema = schema_gid,
        .material_instance = instance_gid,
        .error_metric = lod.error_metric,
    }};
    return .{
        .lods = lods_storage,
        .aabb = mesh.aabb.toStableLayout(),
    };
}

pub fn main(init: std.process.Init) !void {
    std.debug.print("", .{}); // zig quirk: need to initialize the stderr (and probably other stuff) before window creation, otherwise we get a error in the panic handler lol (on sway atleast, effin wayland smh)

    var file_subscriber: base.zprobe.FileSubscriber = undefined;
    base.zprobe.FileSubscriber.init(&file_subscriber, init.io, std.Io.File.stdout(), &.{}, "Stdout");
    defer file_subscriber.writer.flush() catch {};
    file_subscriber.subscriber.register();

    const gpa = init.gpa;
    const render_extent: base.vk.Extent2D = .{ .width = 1920, .height = 1080 };
    const render_format: base.vk.Format = .r32g32b32a32_sfloat;
    var ctx: base.Ctx = undefined;
    try ctx.init(gpa, init.io, "Demo", .{
        .name = "Demo",
        .resizable = false,
        .size = .fullscreen,
        .render_extent = render_extent,
        .blit_strategy = .letterbox,
        .render_format = render_format,
    });
    defer ctx.deinit(gpa);

    zmesh.init(gpa);
    defer zmesh.deinit();

    var input = base.Input{};
    input.init(.from(&ctx));
    defer input.deinit(.from(&ctx));

    var imgui = try base.Imgui.init(gpa, .from(&ctx));
    defer imgui.deinit(.from(&ctx));

    const asset_dir = "testing_asset_system";
    if (rebuild_assets) {
        std.Io.Dir.deleteTree(.cwd(), init.io, asset_dir) catch {};
        try std.Io.Dir.createDir(.cwd(), init.io, asset_dir, .default_dir);
    }

    var manifest_file: ?std.Io.File = null;
    if (!rebuild_assets) {
        manifest_file = try std.Io.Dir.openFile(.cwd(), init.io, asset_dir ++ "/manifest.json", .{});
    }
    defer if (manifest_file) |*f| f.close(init.io);

    var asset_system: runtime.AssetSystem = undefined;
    if (rebuild_assets) {
        asset_system = try runtime.AssetSystem.init(.from(&ctx), gpa, gpa, .{ .default = .{ .path_prefix = asset_dir } });
    } else {
        var file_reader_buffer: [512]u8 = undefined;
        var file_reader = manifest_file.?.readerStreaming(init.io, &file_reader_buffer);
        asset_system = try runtime.AssetSystem.init(.from(&ctx), gpa, gpa, .{ .reader = &file_reader.interface });
    }
    defer asset_system.deinit(.from(&ctx));

    if (rebuild_assets) {
        const gltf_data = try zmesh.io.parseAndLoadFile("Paladin.glb");
        defer zmesh.io.freeData(gltf_data);

        // Discover texture color-space use before ingestion. Base-color and
        // emissive are color data; the remaining PBR maps are linear data.
        var texture_uses = [_]struct { srgb: bool = false, linear: bool = false }{.{}} ** 3;
        for (0..gltf_data.materials_count) |material_index| {
            const material = try runtime.PbrShading.GltfPBRInstance.fromGltf(gltf_data, @intCast(material_index));
            const color_slots = [_]u32{ material.albedo_map, material.emissive_map };
            const linear_slots = [_]u32{ material.metallic_roughness_map, material.normal_map, material.occlusion_map };
            for (color_slots) |texture_index| {
                if (texture_index != runtime.PbrShading.no_texture) texture_uses[texture_index].srgb = true;
            }
            for (linear_slots) |texture_index| {
                if (texture_index != runtime.PbrShading.no_texture) texture_uses[texture_index].linear = true;
            }
        }
        const inst = try runtime.PbrShading.GltfPBRInstance.fromGltf(gltf_data, 0);

        // fallback 1x1 textures: white + flat normal
        const white = [4]u8{ 255, 255, 255, 255 };
        const flat_normal = [4]u8{ 128, 128, 255, 255 };
        const white_gid = try ingestAndFinalize(&asset_system, .{
            .texture = .{
                .default_image = .white,
                .data = .{ .decoded_blob = .{ .format = .r8g8b8a8_srgb, .width = 1, .height = 1, .blob = &white } },
            },
        }, "white");
        const flat_normal_gid = try ingestAndFinalize(&asset_system, .{
            .texture = .{
                .default_image = .flat_normal,
                .data = .{ .decoded_blob = .{ .format = .r8g8b8a8_unorm, .width = 1, .height = 1, .blob = &flat_normal } },
            },
        }, "flat_normal");

        // Paladin textures, decoded from the gltf
        var gltf_textures: [3]runtime.Texture = undefined;
        for (0..gltf_textures.len) |i| {
            gltf_textures[i] = (try runtime.Texture.fromGltf(gpa, init.io, gltf_data, @intCast(i), null)) orelse return error.GltfTextureMissing;
        }
        defer for (&gltf_textures) |*t| t.deinit(gpa);

        var gltf_srgb_gids: [3]?runtime.AssetSystem.Gid = .{ null, null, null };
        var gltf_linear_gids: [3]?runtime.AssetSystem.Gid = .{ null, null, null };
        for (0..gltf_textures.len) |i| {
            const uses = texture_uses[i];
            if (uses.srgb or !uses.linear) {
                var texture_name_buf: [64]u8 = undefined;
                const texture_name = try std.fmt.bufPrint(&texture_name_buf, "gltf_texture_{d}_srgb", .{i});
                gltf_srgb_gids[i] = try ingestAndFinalize(&asset_system, .{ .texture = .{
                    .default_image = .white,
                    .data = .{ .decoded_blob = .{ .format = .r8g8b8a8_srgb, .width = gltf_textures[i].width, .height = gltf_textures[i].height, .blob = gltf_textures[i].pixels } },
                } }, texture_name);
            }
            if (uses.linear) {
                var texture_name_buf: [64]u8 = undefined;
                const texture_name = try std.fmt.bufPrint(&texture_name_buf, "gltf_texture_{d}_linear", .{i});
                gltf_linear_gids[i] = try ingestAndFinalize(&asset_system, .{ .texture = .{
                    .default_image = .white,
                    .data = .{ .decoded_blob = .{ .format = .r8g8b8a8_unorm, .width = gltf_textures[i].width, .height = gltf_textures[i].height, .blob = gltf_textures[i].pixels } },
                } }, texture_name);
            }
        }

        // one sampled texture per raw texture, carrying its gltf sampler
        _ = try ingestAndFinalize(&asset_system, .{ .sampled_texture = .{ .texture = white_gid, .sampler = .{} } }, "sampled_white");
        _ = try ingestAndFinalize(&asset_system, .{ .sampled_texture = .{ .texture = flat_normal_gid, .sampler = .{} } }, "sampled_flat_normal");
        for (0..gltf_textures.len) |i| {
            if (gltf_srgb_gids[i]) |gid| {
                var name_buf: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "sampled_gltf_texture_{d}_srgb", .{i});
                _ = try ingestAndFinalize(&asset_system, .{ .sampled_texture = .{ .texture = gid, .sampler = gltf_textures[i].sampler } }, name);
            }
            if (gltf_linear_gids[i]) |gid| {
                var name_buf: [64]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "sampled_gltf_texture_{d}_linear", .{i});
                _ = try ingestAndFinalize(&asset_system, .{ .sampled_texture = .{ .texture = gid, .sampler = gltf_textures[i].sampler } }, name);
            }
        }

        // geometry + mesh assets for the two rendered gltf primitives; meshes
        // get soft deps on their geometries via MeshRegistry.ingest
        var gltf_result0 = try runtime.MeshIO.fromGltfPrimitive(gpa, gltf_data, 0, 0);
        defer gpa.free(gltf_result0.name);
        defer gltf_result0.mesh_io.deinit(gpa);
        try generatePrimitiveTangents(gpa, gltf_data, 0, 0, &gltf_result0);

        var gltf_result1 = try runtime.MeshIO.fromGltfPrimitive(gpa, gltf_data, 1, 0);
        defer gpa.free(gltf_result1.name);
        defer gltf_result1.mesh_io.deinit(gpa);
        try generatePrimitiveTangents(gpa, gltf_data, 1, 0, &gltf_result1);

        const body_mesh = try runtime.Mesh.init(gpa, gltf_result1.mesh_io.source);
        defer body_mesh.deinit(gpa);

        const helmet_mesh = try runtime.Mesh.init(gpa, gltf_result0.mesh_io.source);
        defer helmet_mesh.deinit(gpa);

        const body_geo_gid = try ingestAndFinalize(&asset_system, .{ .geometry = geometryIngest(body_mesh.lods[0]) }, "body_geometry");
        const helmet_geo_gid = try ingestAndFinalize(&asset_system, .{ .geometry = geometryIngest(helmet_mesh.lods[0]) }, "helmet_geometry");

        const schema_gid = try ingestAndFinalize(&asset_system, .{
            .material_schema = .{
                .blob_size = @sizeOf(runtime.PbrShading.GPUPBRInstance),
                .texture_offsets = runtime.PbrShading.PBRInstance.texture_offsets,
            },
        }, "pbr_schema");

        // PBR material instance: gltf texture indices → texture pool indices, resolved
        // against the asset system's sampled textures.
        var asset_inst: runtime.PbrShading.PBRInstance = undefined;

        // Map the material's 5 texture slots to sampled textures in the manifest.
        const slot_fields = [5]u32{ inst.albedo_map, inst.metallic_roughness_map, inst.normal_map, inst.occlusion_map, inst.emissive_map };
        const slot_tags = [_]Slot{ .albedo, .metallic_roughness, .normal, .occlusion, .emissive };
        var slot_bufs: [5][64]u8 = undefined;
        var slot_gids = [_]*runtime.AssetSystem.Gid{ &asset_inst.albedo_map, &asset_inst.metallic_roughness_map, &asset_inst.normal_map, &asset_inst.occlusion_map, &asset_inst.emissive_map };
        for (&slot_gids, slot_tags, slot_fields, &slot_bufs) |gid, slot, field, *buf| {
            gid.* = (asset_system.findEntry(.sampled_texture, slotName(slot, field, buf))) orelse return error.SampledTextureNotFound;
        }

        asset_inst.albedo_texcoord = inst.albedo_texcoord;
        asset_inst.metallic_roughness_texcoord = inst.metallic_roughness_texcoord;
        asset_inst.normal_texcoord = inst.normal_texcoord;
        asset_inst.occlusion_texcoord = inst.occlusion_texcoord;
        asset_inst.emissive_texcoord = inst.emissive_texcoord;
        asset_inst.albedo = inst.albedo;
        asset_inst.metallic_factor = inst.metallic_factor;
        asset_inst.roughness_factor = inst.roughness_factor;
        asset_inst.normal_factor = inst.normal_factor;
        asset_inst.occlusion_factor = inst.occlusion_factor;
        asset_inst.emissive_factor = inst.emissive_factor;

        var material_deps: [5]runtime.AssetSystem.MaterialRegistry.IngestInstance.Dep = undefined;
        var dep_count: usize = 0;
        for (slot_gids) |gid| {
            var duplicate = false;
            for (material_deps[0..dep_count]) |dep| {
                if (dep.gid == gid.*) {
                    duplicate = true;
                    break;
                }
            }

            if (!duplicate) {
                material_deps[dep_count] = .{
                    .gid = gid.*,
                    .necessary = true,
                };
                dep_count += 1;
            }
        }

        const material_gid = try ingestAndFinalize(&asset_system, .{ .material_instance = .{
            .schema = schema_gid,
            .blob = std.mem.asBytes(&asset_inst),
            .deps = material_deps[0..dep_count],
        } }, "paladin_material");

        var body_lods: [1]runtime.AssetSystem.MeshRegistry.LodEntryBlob = undefined;
        const body_gid = try ingestAndFinalize(&asset_system, .{ .mesh = meshBlob(&body_mesh, body_geo_gid, schema_gid, material_gid, &body_lods) }, "body_mesh");
        var helmet_lods: [1]runtime.AssetSystem.MeshRegistry.LodEntryBlob = undefined;
        const helmet_gid = try ingestAndFinalize(&asset_system, .{ .mesh = meshBlob(&helmet_mesh, helmet_geo_gid, schema_gid, material_gid, &helmet_lods) }, "helmet_mesh");

        var paladin_skeleton, const paladin_node_map = try runtime.Skeleton.fromGltf(gpa, gltf_data, 66);
        defer gpa.free(paladin_node_map);
        defer paladin_skeleton.deinit(gpa);

        var paladin_anims: [3]runtime.Animation = undefined;
        defer for (&paladin_anims) |*a| a.deinit(gpa);
        for (&paladin_anims, 0..) |*a, i| a.* = try runtime.Animation.fromGltf(gpa, gltf_data, @intCast(i), paladin_node_map);

        const skeleton_gid = try ingestAndFinalize(&asset_system, .{ .skeleton = .{
            .animation_names = &.{},
            .joint_names = &.{},
            .skeleton = paladin_skeleton,
            .animations = &paladin_anims,
        } }, "paladin_skeleton");

        const paladin_skin = try runtime.Skin.fromGltf(gpa, gltf_data, 0, paladin_node_map);
        defer paladin_skin.deinit(gpa);

        const body_volumes = try gpa.alloc(base.AABB, paladin_skin.inverse_bind_matrices.len);
        defer gpa.free(body_volumes);
        const helmet_volumes = try gpa.alloc(base.AABB, paladin_skin.inverse_bind_matrices.len);
        defer gpa.free(helmet_volumes);

        for (body_volumes, helmet_volumes) |*bv, *hv| {
            bv.* = .{
                .min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
                .max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
            };
            hv.* = bv.*;
        }

        pose_bounds.makeBounds(body_mesh.lods[0], body_volumes);
        pose_bounds.makeBounds(helmet_mesh.lods[0], helmet_volumes);

        _ = try ingestAndFinalize(&asset_system, .{
            .model = .{
                .meshes = &([2]runtime.AssetSystem.ModelRegistry.IngestModel.MeshData{ .{
                    .gid = body_gid,
                    .transform = zm.identity(),
                    .skin = 0,
                }, .{
                    .gid = helmet_gid,
                    .transform = zm.identity(),
                    .skin = 1,
                } }),
                .skeleton = .{
                    .gid = skeleton_gid,
                    .skins_volumes = &([2]runtime.AssetSystem.ModelRegistry.IngestModel.SkinsVolumesData{.{
                        .skin = base.util.toConstView(paladin_skin),
                        .volumes = body_volumes,
                    },
                    .{
                        .skin = base.util.toConstView(paladin_skin),
                        .volumes = helmet_volumes,
                    }}),
                },
            },
        }, "paladin");

        // write the manifest
        var manifest_writer_buf: [1024]u8 = undefined;
        var manifest_file_w = try std.Io.Dir.createFile(.cwd(), init.io, asset_dir ++ "/manifest.json", .{});
        defer manifest_file_w.close(init.io);
        var manifest_writer = manifest_file_w.writer(init.io, &manifest_writer_buf);
        var stringify: std.json.Stringify = .{ .writer = &manifest_writer.interface, .options = .{ .whitespace = .indent_2 } };
        try asset_system.save_manifest(&stringify);
        try manifest_writer.flush();
        return;
    }

    const pbr_schema_gid = asset_system.findEntry(.material_schema, "pbr_schema") orelse return error.AssetEntryNotFound;
    const paladin_gid = asset_system.findEntry(.model, "paladin") orelse return error.AssetEntryNotFound;

    var ts_nalloc = std.heap.ArenaAllocator.init(gpa);
    defer ts_nalloc.deinit();
    const ts_nalloc_alloc = ts_nalloc.allocator();

    var ts = runtime.TemplateScene.init(gpa, ts_nalloc_alloc);
    defer ts.deinit();
    const animated_paladin_group = ts.newExposeGroup();

    const n1 = try ts.addNode();
    n1.setPayload(.{ .model = .{
        .gid = paladin_gid,
    } });
    n1.setScale(.{ 0.005, 0.005, 0.005 });
    n1.setRotation(zm.quatFromMat(zm.rotationX(std.math.pi / 2.0)));
    n1.expose(.{ .pose = animated_paladin_group });

    const n2 = try ts.addNode();
    n2.setPayload(.{ .model = .{
        .gid = paladin_gid,
    } });
    n2.setScale(.{ 0.05, 0.05, 0.05 });
    n2.setTranslation(.{ 0, 0, -3 });
    n2.expose(.{ .node = animated_paladin_group, .pose = animated_paladin_group });

    n1.addChild(n2);

    const n3 = try ts.addNode();
    // n3.setPayload(.{ .light = .{ .intensity = 10, .kind = .{ .point = .{ .radius = 100 } } } });
    n3.setPayload(.{ .light = .{ .intensity = 10, .kind = .directional } });
    n3.setTranslation(.{ -100, 100, 100 });

    n1.addChild(n3);

    var asset_cmd_buf = asset_system.newCommandBuffer(gpa);
    defer asset_cmd_buf.deinit();
    try n1.acquireAll(&asset_cmd_buf);
    try asset_system.submit(.from(&ctx), &asset_cmd_buf);

    var n1_pb = try n1.prepareBuild(gpa, &asset_system);
    defer n1_pb.deinit(gpa);

    var n1_scene: runtime.Scene = .{};
    defer n1_scene.deinit(gpa);

    const n1_scene_root = try n1_scene.initRoot(gpa);
    try n1_scene.addTemplateScene(n1_scene_root, &n1_pb, &asset_system, gpa, ts_nalloc_alloc);

    const paladins = n1_pb.exposed_groups.poses(animated_paladin_group);
    const ap_nodes = n1_pb.exposed_groups.nodes(animated_paladin_group);
    std.debug.assert(paladins.len == 2);
    std.debug.assert(ap_nodes.len == 1);

    const paladin_poseid = paladins[0];
    const paladin_anims = asset_system.skeleton_reg.getAnimations(paladin_poseid.skeleton);

    {
        try n1_scene.pose_pool.acquirePose(paladin_poseid);
        try n1_scene.pose_pool.addAttachment(paladin_poseid);
        const id = try n1_scene.attachments.addAttachment(gpa, 37, zm.identity(), paladin_poseid, ap_nodes[0]);
        const node = n1_scene.exposed.getNodeId(ap_nodes[0]).?;

        n1_scene.nodes.items(.node)[node].parent_transform_relation = .{ .attachment = id };
    }

    var scene_gpu: runtime.Scene.GPUBuffers = .{};
    defer scene_gpu.deinit(.from(&ctx));

    for (paladins) |pose_id| {
        const paladin_pose = try n1_scene.editPose(pose_id);
        defer n1_scene.finalizePose(gpa, &asset_system.skeleton_reg, pose_id);

        paladin_pose.resetPose(&asset_system.skeleton_reg);
    }

    try runtime.animator.animate(n1_scene.prepareForAnimation());

    try n1_scene.rebuildDirtyTransforms();

    try n1_scene.collectIntoGPUBuffers(.from(&ctx), 0, &asset_system, &scene_gpu);
    try n1_scene.collectIntoGPUBuffers(.from(&ctx), 1, &asset_system, &scene_gpu);

    const pbr_schema_id = asset_system.denseIndex(pbr_schema_gid);

    // wait for the first mesh desc / lod upload so the render graph can bind
    // non-empty registry buffers; geometry patches may land a few ticks later,
    // lods with address 0 just don't draw until then
    while (asset_system.mesh_reg.upload_generation == 0 or asset_system.pending_patches.items.len != 0) {
        try ctx.transport.interface().drain();
        try asset_system.tick(.from(&ctx));
        std.Thread.yield() catch {};
    }

    // Give the graph a bindable id for the asset system's texture pool set, on every frame.
    var texture_pool_sets: [base.Ctx.frames_in_flight]u64 = undefined;
    for (0..base.Ctx.frames_in_flight) |i| {
        texture_pool_sets[i] = try ctx.descriptor_pools[i].registerExternalSet(gpa, asset_system.texture_reg.texture_pool.set);
    }

    var vis = try runtime.Visbuffer.init(.from(&ctx), render_extent);
    defer vis.deinit(.from(&ctx));

    var pbr = try runtime.PbrShading.init(.from(&ctx), vis.set_layout, asset_system.texture_reg.texture_pool.set_layout);
    defer pbr.deinit(.from(&ctx));

    const max_instances = 64;
    var renderables_buf = try base.Buffer.init(.from(&ctx), .graphics, "renderables_buf", @sizeOf(u32) + max_instances * @sizeOf(Culling.RenderableEntry), .{ .storage_buffer_bit = true, .indirect_buffer_bit = true, .transfer_dst_bit = true }, .gpu_only);
    defer renderables_buf.deinit(.from(&ctx));

    var draw_cmds_buf = try base.Buffer.init(.from(&ctx), .graphics, "draw_cmds_buf", max_instances * 5 * @sizeOf(u32), .{ .storage_buffer_bit = true, .indirect_buffer_bit = true, .transfer_dst_bit = true }, .gpu_only);
    defer draw_cmds_buf.deinit(.from(&ctx));

    // Per-frame arena for skinned vertex cache
    const arena_elements: u32 = 64 * 1024 * 32;
    const arena_buf_size = @sizeOf(u32) * 2 + arena_elements * @sizeOf(u32);
    var arena_buf = try base.Buffer.init(.from(&ctx), .graphics, "skinning_arena", arena_buf_size, .{ .storage_buffer_bit = true, .transfer_dst_bit = true }, .gpu_only);
    defer arena_buf.deinit(.from(&ctx));

    // Skinned draw cmds (indirect with extra fields), includes u32 count header
    var skinned_draw_cmds_buf = try base.Buffer.init(.from(&ctx), .graphics, "skinned_draw_cmds_buf", @sizeOf(u32) + max_instances * 32, .{ .storage_buffer_bit = true, .indirect_buffer_bit = true, .transfer_dst_bit = true }, .gpu_only);
    defer skinned_draw_cmds_buf.deinit(.from(&ctx));

    var culling = try Culling.init(.from(&ctx));
    defer culling.deinit(.from(&ctx));

    // GRID drawing pipeline
    const fullscreen_vert_spirv = shaders.get(.fullscreen_triangle);
    var fullscreen_vert_mod = try base.ShaderModule.init(.from(&ctx), fullscreen_vert_spirv);
    defer fullscreen_vert_mod.deinit(.from(&ctx));

    const grid_spirv = shaders.get(.grid);
    var grid_mod = try base.ShaderModule.init(.from(&ctx), grid_spirv);
    defer grid_mod.deinit(.from(&ctx));

    const GridPC = struct {
        inv_vp: zm.Mat,
        vp: zm.Mat,
        cam_pos: [3]f32,
        screen: [2]f32,
    };

    var grid_pipeline = try base.GraphicsPipeline.init(.from(&ctx), .{
        .fragment = grid_mod,
        .vertex = fullscreen_vert_mod,
        .push_constant_size = @sizeOf(GridPC),
        .color_attachments = &.{
            base.GraphicsPipeline.ColorAttachment{
                .format = render_format,
                .blend = .{ .blend_enable = .true, .src_color_blend_factor = .one, .src_alpha_blend_factor = .one, .dst_color_blend_factor = .one_minus_src_alpha, .dst_alpha_blend_factor = .one_minus_src_alpha, .color_blend_op = .add, .alpha_blend_op = .add, .color_write_mask = .{
                    .r_bit = true,
                    .g_bit = true,
                    .b_bit = true,
                    .a_bit = true,
                } },
            },
        },
        .depth_format = base.Ctx.depth_texture,
    });
    defer grid_pipeline.deinit(.from(&ctx));
    grid_pipeline.depth_test_enable = .true;
    grid_pipeline.depth_compare_op = .less;
    grid_pipeline.depth_write_enable = .true;
    grid_pipeline.cull_mode = .{};

    var debug_draws = try DebugDraws.init(.from(&ctx));
    defer debug_draws.deinit(.from(&ctx));

    var dd_arena = std.heap.ArenaAllocator.init(gpa);
    defer dd_arena.deinit();

    const aspect = @as(f32, @floatFromInt(ctx.render_extent.width)) / @as(f32, @floatFromInt(ctx.render_extent.height));
    var cam = base.Camera.initLookAt(
        zm.f32x4(0, 0, 2, 1),
        zm.f32x4(0, 0, 0, 1),
        std.math.pi / 4.0,
        aspect,
        0.01,
        100.0,
    );

    var mouse_captured = false;
    var camera_speed: f32 = 2.0;

    // Wheel notches arrive as one large delta (1.5 here), touchpads as a stream
    // of small deltas. Damp the smooth deltas so a swipe doesn't change speed
    // much faster than a few wheel notches.
    const wheel_notch: f32 = 1.5;
    const wheel_speed_gain: f32 = 1.15;
    const touchpad_speed_gain: f32 = 1.04;

    defer {
        // Keep the worker from submitting after deviceWaitIdle and during resource teardown.
        ctx.transport.interface().stopWorker();
        ctx.device_queue_lock.lockUncancelable(ctx.io);
        defer ctx.device_queue_lock.unlock(ctx.io);
        ctx.graphics.dev.deviceWaitIdle() catch {};
    }
    var timer = base.timing.FrameTimer.init(1.0 / 60.0);
    while (!ctx.window.shouldClose()) {
        timer.tick();
        base.zglfw.pollEvents();

        if (try ctx.prepare_frame() == .success) {
            try ctx.prepare_draw();

            imgui.newFrame(@floatCast(timer.frame_dt), ctx.swapchain.extent.width, ctx.swapchain.extent.height);

            while (timer.shouldUpdate()) {
                timer.consume();
                input.update(.{
                    .keyboard = !mouse_captured and imgui.wantCaptureKeyboard(),
                    .mouse = !mouse_captured and imgui.wantCaptureMouse(),
                });

                if (input.mouseJustPressed(.right)) {
                    mouse_captured = true;
                    imgui.enable(false);
                    try ctx.window.setInputMode(.cursor, .disabled);
                    if (base.zglfw.rawMouseMotionSupported()) {
                        try ctx.window.setInputMode(.raw_mouse_motion, true);
                    }
                }
                if (input.justPressed(.escape)) {
                    mouse_captured = false;
                    imgui.enable(true);
                    ctx.window.setInputMode(.cursor, .normal) catch {};
                    const pos = ctx.window.getCursorPos();
                    input.setMousePos(pos[0], pos[1]);
                }

                if (mouse_captured) {
                    const m = input.mouseDelta();
                    cam.rotate(@floatCast(m.x * 0.001), @floatCast(-m.y * 0.001));

                    const dy: f32 = @floatCast(input.scrollDelta().y);
                    if (dy != 0.0) {
                        const gain = if (@abs(dy) >= 1.0) wheel_speed_gain else touchpad_speed_gain;
                        camera_speed *= std.math.pow(f32, gain, dy / wheel_notch);
                        camera_speed = std.math.clamp(camera_speed, 0.1, 100.0);
                    }
                }

                const dt: f32 = @floatCast(timer.frame_dt);
                const speed = camera_speed * dt;
                if (input.isDown(.w)) cam.translate(cam.forward() * @as(zm.Vec, @splat(speed)));
                if (input.isDown(.s)) cam.translate(cam.forward() * @as(zm.Vec, @splat(-speed)));
                if (input.isDown(.a)) cam.translate(cam.right() * @as(zm.Vec, @splat(-speed)));
                if (input.isDown(.d)) cam.translate(cam.right() * @as(zm.Vec, @splat(speed)));
                if (input.isDown(.q)) cam.translate(cam.up() * @as(zm.Vec, @splat(-speed)));
                if (input.isDown(.e)) cam.translate(cam.up() * @as(zm.Vec, @splat(speed)));

                cam.update();
            }

            zgui.showDemoWindow(null);

            if (zgui.begin("Capture Status", .{ .popen = null })) {
                zgui.text("capture_keyboard: {any}", .{imgui.wantCaptureKeyboard()});
                zgui.text("capture_mouse: {any}", .{imgui.wantCaptureMouse()});

                zgui.text("x: {any}, y: {any}, z: {any}", .{ cam.position[0], cam.position[1], cam.position[2] });
            }
            zgui.end();

            try ctx.transport.interface().drain();
            try asset_system.tick(.from(&ctx));
            try scene_gpu.tick(.from(&ctx));

            const frame = ctx.frames[ctx.current_frame];
            const rt = ctx.renderTarget();
            const dt = ctx.depthTarget();

            const anim_time = if (paladin_anims[1].duration > 0)
                @mod(@as(f32, @floatCast(base.zglfw.getTime())) / 4.0, paladin_anims[1].duration)
            else
                0;
            for (paladins) |pose_id| {
                const pose = try n1_scene.editPose(pose_id);
                defer n1_scene.finalizePose(gpa, &asset_system.skeleton_reg, pose_id);

                try paladin_anims[1].sample(asset_system.skeleton_reg.getSkeleton(pose.skeleton), anim_time, pose.local);
            }
            try n1_scene.rebuildDirtyTransforms();

            try runtime.animator.animate(n1_scene.prepareForAnimation());
            try n1_scene.collectIntoGPUBuffers(.from(&ctx), ctx.current_frame, &asset_system, &scene_gpu);

            var rg = base.RenderGraph.init(gpa);
            defer rg.deinit();

            const rt_ref = try rg.addImage(.{
                .image = rt.image,
                .start_usage = .{
                    .stage = .{ .color_attachment_output_bit = true },
                    .access = .{ .color_attachment_write_bit = true, .color_attachment_read_bit = true },
                    .layout = .color_attachment_optimal,
                },
                .end_usage = .{
                    .stage = .{ .all_transfer_bit = true },
                    .access = .{ .transfer_read_bit = true },
                    .layout = .transfer_src_optimal,
                },
            });

            const depth_ref = try rg.addImage(.{
                .image = dt.image,
                .aspect = .{ .depth_bit = true },
                .start_usage = .{
                    .stage = .{ .early_fragment_tests_bit = true, .late_fragment_tests_bit = true },
                    .access = .{ .depth_stencil_attachment_read_bit = true, .depth_stencil_attachment_write_bit = true },
                    .layout = .depth_stencil_attachment_optimal,
                },
                .end_usage = .{
                    .stage = .{ .early_fragment_tests_bit = true, .late_fragment_tests_bit = true },
                    .access = .{ .depth_stencil_attachment_read_bit = true, .depth_stencil_attachment_write_bit = true },
                    .layout = .depth_stencil_attachment_optimal,
                },
            });

            const mesh_descs_ref = try rg.addBuffer(.{
                .buffer = asset_system.mesh_reg.current_meshes,
                .offset = 0,
                .size = asset_system.mesh_reg.current_meshes.size,
                .start_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
            });

            const lod_entries_ref = try rg.addBuffer(.{
                .buffer = asset_system.mesh_reg.current_lods,
                .offset = 0,
                .size = asset_system.mesh_reg.current_lods.size,
                .start_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
            });

            const volumes_ref = try rg.addBuffer(.{
                .buffer = asset_system.model_reg.current_volumes_buf,
                .offset = 0,
                .size = asset_system.model_reg.current_volumes_buf.size,
                .start_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true, .fragment_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
            });

            const static_drawlist = scene_gpu.staticDrawlist(ctx.current_frame);
            const world_instances_ref = try rg.addBuffer(.{
                .buffer = static_drawlist,
                .offset = 0,
                .size = static_drawlist.size,
                .start_usage = .{
                    .stage = .{ .compute_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .compute_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
            });

            const renderables_ref = try rg.addBuffer(.{
                .buffer = renderables_buf,
                .offset = 0,
                .size = renderables_buf.size,
                .start_usage = .{
                    .stage = .{ .all_commands_bit = true },
                    .access = .{ .memory_write_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .draw_indirect_bit = true, .vertex_shader_bit = true },
                    .access = .{ .indirect_command_read_bit = true, .shader_read_bit = true },
                },
            });

            const draw_cmds_ref = try rg.addBuffer(.{
                .buffer = draw_cmds_buf,
                .offset = 0,
                .size = draw_cmds_buf.size,
                .start_usage = .{
                    .stage = .{ .all_commands_bit = true },
                    .access = .{ .memory_write_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .draw_indirect_bit = true },
                    .access = .{ .indirect_command_read_bit = true },
                },
            });

            const skinned_drawlist = scene_gpu.skinnedDrawlist(ctx.current_frame);
            const skinned_world_instances_ref = try rg.addBuffer(.{
                .buffer = skinned_drawlist,
                .offset = 0,
                .size = skinned_drawlist.size,
                .start_usage = .{
                    .stage = .{ .compute_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .compute_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
            });

            const arena_ref = try rg.addBuffer(.{
                .buffer = arena_buf,
                .offset = 0,
                .size = arena_buf.size,
                .start_usage = .{
                    .stage = .{ .all_commands_bit = true },
                    .access = .{ .memory_write_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .vertex_shader_bit = true },
                    .access = .{ .shader_storage_write_bit = true, .shader_storage_read_bit = true },
                },
            });

            const skinned_draw_cmds_ref = try rg.addBuffer(.{
                .buffer = skinned_draw_cmds_buf,
                .offset = 0,
                .size = skinned_draw_cmds_buf.size,
                .start_usage = .{
                    .stage = .{ .all_commands_bit = true },
                    .access = .{ .memory_write_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .draw_indirect_bit = true, .vertex_shader_bit = true },
                    .access = .{ .indirect_command_read_bit = true, .shader_read_bit = true },
                },
            });

            const counters_ref = try rg.addBuffer(.{
                .buffer = vis.counters_buf,
                .offset = 0,
                .size = vis.counters_buf.size,
                .start_usage = .{ .stage = .{ .all_commands_bit = true }, .access = .{ .memory_write_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });
            const offsets_ref = try rg.addBuffer(.{
                .buffer = vis.offsets_buf,
                .offset = 0,
                .size = vis.offsets_buf.size,
                .start_usage = .{ .stage = .{ .all_commands_bit = true }, .access = .{ .memory_write_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });
            const dispatch_ref = try rg.addBuffer(.{
                .buffer = vis.dispatch_buf,
                .offset = 0,
                .size = vis.dispatch_buf.size,
                .start_usage = .{ .stage = .{ .all_commands_bit = true }, .access = .{ .memory_write_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true, .draw_indirect_bit = true }, .access = .{ .shader_storage_read_bit = true, .indirect_command_read_bit = true } },
            });
            const frag_ids_ref = try rg.addBuffer(.{
                .buffer = vis.frag_ids_buf,
                .offset = 0,
                .size = vis.frag_ids_buf.size,
                .start_usage = .{ .stage = .{ .all_commands_bit = true }, .access = .{ .memory_write_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });

            const instances_buf = asset_system.material_reg.getInstancesBuffer(pbr_schema_id);
            const instances_ref = try rg.addBuffer(.{
                .buffer = instances_buf,
                .offset = 0,
                .size = instances_buf.size,
                .start_usage = .{ .stage = .{ .all_commands_bit = true }, .access = .{ .memory_write_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });

            const zero_pass = try rg.addTransferPass(.{});
            try zero_pass.clearImage(.{
                .image = rt_ref,
                .color = .{ .float_32 = .{ 36.0 / 255.0, 36.0 / 255.0, 36.0 / 255.0, 1.0 } },
            });
            try zero_pass.fillBuffer(.{ .buffer = renderables_ref, .size = renderables_buf.size });
            try zero_pass.fillBuffer(.{ .buffer = draw_cmds_ref, .size = draw_cmds_buf.size });
            try zero_pass.fillBuffer(.{ .buffer = arena_ref, .size = @sizeOf(u32) }); // reset arena write_offset
            try zero_pass.fillBuffer(.{ .buffer = skinned_draw_cmds_ref, .size = @sizeOf(u32) }); // reset skinned count
            try zero_pass.fillBuffer(.{ .buffer = counters_ref, .size = vis.counters_buf.size });
            try zero_pass.fillBuffer(.{ .buffer = offsets_ref, .size = vis.offsets_buf.size });
            try zero_pass.fillBuffer(.{ .buffer = dispatch_ref, .size = vis.dispatch_buf.size });
            try zero_pass.fillBuffer(.{ .buffer = frag_ids_ref, .size = vis.frag_ids_buf.size });

            var cull_pc_buf: [Culling.CullPC.size]u8 = undefined;
            try culling.cull(&rg, .{
                .vp = cam.view_projection,
                .world_instances_ref = world_instances_ref,
                .mesh_descs_ref = mesh_descs_ref,
                .lod_entries_ref = lod_entries_ref,
                .renderables_ref = renderables_ref,
                .draw_cmds_ref = draw_cmds_ref,
                .instance_count = @intCast(static_drawlist.size / @sizeOf(Culling.StaticWorldInstance)),
                .max_draw_count = max_instances,
                .screen_width = @floatFromInt(render_extent.width),
                .screen_height = @floatFromInt(render_extent.height),
                .fov_y = std.math.pi / 4.0,
                .camera_pos = .{ cam.position[0], cam.position[1], cam.position[2] },
                .pc_buf = &cull_pc_buf,
            });

            const joint_matrices = scene_gpu.jointMatrices(.from(&ctx));
            const joints_ref = try rg.addBuffer(.{
                .buffer = joint_matrices,
                .offset = 0,
                .size = joint_matrices.size,
                .start_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
                .end_usage = .{
                    .stage = .{ .compute_shader_bit = true, .vertex_shader_bit = true },
                    .access = .{ .shader_storage_read_bit = true },
                },
            });

            const point_light_count = n1_scene.pointLightCount();
            const point_lights = scene_gpu.pointLights();
            const point_lights_ref = try rg.addBuffer(.{
                .buffer = point_lights,
                .offset = 0,
                .size = point_lights.size,
                .start_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });

            const spot_light_count = n1_scene.spotLightCount();
            const spot_lights = scene_gpu.spotLights();
            const spot_lights_ref = try rg.addBuffer(.{
                .buffer = spot_lights,
                .offset = 0,
                .size = spot_lights.size,
                .start_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });

            const directional_light_count = n1_scene.directionalLightCount();
            const directional_lights = scene_gpu.directionalLights();
            const directional_lights_ref = try rg.addBuffer(.{
                .buffer = directional_lights,
                .offset = 0,
                .size = directional_lights.size,
                .start_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
                .end_usage = .{ .stage = .{ .compute_shader_bit = true }, .access = .{ .shader_storage_read_bit = true } },
            });

            var anim_cull_pc_buf: [Culling.AnimatedCullPC.size]u8 = undefined;
            try culling.cullAnimated(&rg, .{
                .vp = cam.view_projection,
                .world_instances_ref = skinned_world_instances_ref,
                .mesh_descs_ref = mesh_descs_ref,
                .lod_entries_ref = lod_entries_ref,
                .volumes_ref = volumes_ref,
                .renderables_ref = renderables_ref,
                .draw_cmds_ref = skinned_draw_cmds_ref,
                .arena_ref = arena_ref,
                .joints_ref = joints_ref,
                .arena_capacity = arena_elements,
                .instance_count = @intCast(skinned_drawlist.size / @sizeOf(Culling.SkinnedWorldInstance)),
                .max_draw_count = max_instances,
                .screen_width = @floatFromInt(render_extent.width),
                .screen_height = @floatFromInt(render_extent.height),
                .fov_y = std.math.pi / 4.0,
                .camera_pos = .{ cam.position[0], cam.position[1], cam.position[2] },
                .pc_buf = &anim_cull_pc_buf,
            });

            const vis_ref, _ = try vis.visbuffer_ref(ctx.current_frame, &rg);
            var vb_pc_buf: [runtime.Visbuffer.pc_size]u8 = undefined;
            try vis.raster(&rg, .{
                .current_frame = ctx.current_frame,
                .vis_ref = vis_ref,
                .vp = cam.view_projection,
                .depth_attachment = .{
                    .image = depth_ref,
                    .view = dt.view,
                },
                .renderables_buf_ref = renderables_ref,
                .draw_cmds_buf_ref = draw_cmds_ref,
                .max_draw_count = max_instances,
                .pc_buf = &vb_pc_buf,
            });

            var skinned_vb_pc_buf: [runtime.Visbuffer.skinned_pc_size]u8 = undefined;
            try vis.rasterSkinned(&rg, .{
                .current_frame = ctx.current_frame,
                .vis_ref = vis_ref,
                .vp = cam.view_projection,
                .depth_attachment = .{
                    .image = depth_ref,
                    .view = dt.view,
                    .load_op = .load,
                },
                .renderables_buf_ref = renderables_ref,
                .draw_cmds_buf_ref = skinned_draw_cmds_ref,
                .joints_ref = joints_ref,
                .arena_ref = arena_ref,
                .max_draw_count = max_instances,
                .pc_buf = &skinned_vb_pc_buf,
            });

            const shading_set = try vis.shadingSet(gpa, .from(&ctx), rt.view);

            var count_pc_buf: [runtime.Visbuffer.count_pc_size]u8 = undefined;
            var offsets_pc_buf: [runtime.Visbuffer.offsets_pc_size]u8 = undefined;
            var fragments_pc_buf: [runtime.Visbuffer.fragments_pc_size]u8 = undefined;
            try vis.process(&rg, .{
                .vis_ref = vis_ref,
                .set_id = shading_set,
                .renderables_buf_ref = renderables_ref,
                .counters_ref = counters_ref,
                .offsets_ref = offsets_ref,
                .dispatch_ref = dispatch_ref,
                .frag_ids_ref = frag_ids_ref,
                .count_pc_buf = &count_pc_buf,
                .offsets_pc_buf = &offsets_pc_buf,
                .fragments_pc_buf = &fragments_pc_buf,
            });

            var pbr_pc_buf: [runtime.PbrShading.pbr_pc_size]u8 = undefined;
            try pbr.shade(&rg, gpa, .from(&ctx), texture_pool_sets[ctx.current_frame], .{
                .screen = .{ render_extent.width, render_extent.height },
                .vis_ref = vis_ref,
                .target_ref = rt_ref,
                .vis_set_id = shading_set,
                .dispatch_ref = dispatch_ref,
                .frag_ids_ref = frag_ids_ref,
                .renderables_ref = renderables_ref,
                .instances_ref = instances_ref,
                .arena_ref = arena_ref,
                .point_lights_ref = point_lights_ref,
                .spot_lights_ref = spot_lights_ref,
                .directional_lights_ref = directional_lights_ref,
                .cam_pos = .{ cam.position[0], cam.position[1], cam.position[2] },
                .view_proj = cam.view_projection,
                .point_lights_address = point_lights.address,
                .point_light_count = point_light_count,
                .spot_lights_address = spot_lights.address,
                .spot_light_count = spot_light_count,
                .directional_lights_address = directional_lights.address,
                .directional_light_count = directional_light_count,
                .pc_buf = &pbr_pc_buf,
            });

            var grid_pc_buf: [base.push_constant.size(GridPC, base.layout.scalar)]u8 = undefined;
            base.push_constant.write(GridPC, &grid_pc_buf, .{
                .inv_vp = zm.inverse(cam.view_projection),
                .vp = cam.view_projection,
                .cam_pos = .{ cam.position[0], cam.position[1], cam.position[2] },
                .screen = .{ render_extent.width, render_extent.height },
            }, base.layout.scalar);

            const grid_pass = try rg.addGraphicsPass(.{
                .pipeline = &grid_pipeline,
                .color_attachments = &.{.{
                    .image = rt_ref,
                    .view = rt.view,
                    .load_op = .load,
                    .store_op = .store,
                }},
                .depth_attachment = .{
                    .image = depth_ref,
                    .view = dt.view,
                    .load_op = .load,
                },
                .render_area = .{
                    .offset = .{ .x = 0, .y = 0 },
                    .extent = render_extent,
                },
            });
            try grid_pass.draw(.{
                .push_constant = &grid_pc_buf,
                .vertex_count = 3,
            });

            _ = dd_arena.reset(.retain_capacity);
            var debug_draws_rg_drawer = try DebugDraws.RenderGraphDrawer.init(dd_arena.allocator(), &debug_draws, &rg, rt_ref, rt.view, render_extent, depth_ref, dt.view);
            {
                const scene_nodes = n1_scene.nodes.slice();
                const meshes = asset_system.mesh_reg.meshes.items(.desc);
                for (scene_nodes.items(.node), scene_nodes.items(.world_transform)) |node, transform| {
                    if (switch (node.payload) {
                        .mesh => |m| m.dense,
                        .model_mesh => |m| m.dense,
                        else => null,
                    }) |dense| {
                        const aabb = base.AABB.initFromStable(meshes[dense].aabb);
                        try debug_draws_rg_drawer.drawAABB(aabb, .{ 0, 0, 1.0, 1.0 }, transform, cam.view_projection);
                    }

                    switch (node.payload) {
                        .model_anchor => |ma| {
                            const vol_locs = asset_system.model_reg.getSkeleton(ma.model_dense).?.volumes;

                            var joint_start = n1_scene.animated_instances.instances.get(ma.animation.?.slot).joint_range.start;

                            for (vol_locs) |vol_loc| {
                                for (asset_system.model_reg.getVolumes(vol_loc), 0..) |aabb_stable, j_ix| {
                                    const aabb = base.AABB.initFromStable(aabb_stable);
                                    if (std.meta.eql(aabb, .{
                                        .min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) },
                                        .max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) },
                                    })) continue;

                                    try debug_draws_rg_drawer.drawAABB(aabb, .{ 0, 1.0, 0, 1.0 }, zm.mul(n1_scene.animated_instances.joints.items[joint_start + j_ix], transform), cam.view_projection);
                                }
                                joint_start += vol_loc.range.end - vol_loc.range.start;
                            }
                        },
                        else => {},
                    }
                }
            }

            try rg.run(.from(&ctx), frame.cmd_buf);

            ctx.end_drawing();

            imgui.render(.from(&ctx), frame.cmd_buf);
        }

        if (try ctx.end_frame(gpa) == .recreated) {}
    }
}
