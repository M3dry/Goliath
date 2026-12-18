import data;

struct PC {
    float4x4 vp;
    SkinnedWorldInstance* world_instances;
    MeshDesc* mesh_descs;
    LODEntry* lod_entries;
    AABB* volumes;
    RenderableBuffer* renderables;
    SkinnedDrawCmdBuffer* draw_cmds;
    SkinningArena* arena;
    float4x4* joints;
    uint arena_capacity;
    uint instance_count;
    uint max_draw_count;
    float screen_width;
    float screen_height;
    float fov_y;
    float3 camera_pos;
};

[[vk::push_constant]] ConstantBuffer<PC> pc;

uint first_set_lane(uint4 mask) {
    if (mask.x != 0) return firstbitlow(mask.x);
    if (mask.y != 0) return 32 + firstbitlow(mask.y);
    if (mask.z != 0) return 64 + firstbitlow(mask.z);
    return 96 + firstbitlow(mask.w);
}

uint last_set_lane(uint4 mask) {
    if (mask.w != 0) return 96 + firstbithigh(mask.w);
    if (mask.z != 0) return 64 + firstbithigh(mask.z);
    if (mask.y != 0) return 32 + firstbithigh(mask.y);
    return firstbithigh(mask.x);
}

bool frustum_test(float4x4 vp, float4x4 model, float3 bmin, float3 bmax) {
    float3 corners[8] = {
        float3(bmin.x, bmin.y, bmin.z),
        float3(bmax.x, bmin.y, bmin.z),
        float3(bmin.x, bmax.y, bmin.z),
        float3(bmax.x, bmax.y, bmin.z),
        float3(bmin.x, bmin.y, bmax.z),
        float3(bmax.x, bmin.y, bmax.z),
        float3(bmin.x, bmax.y, bmax.z),
        float3(bmax.x, bmax.y, bmax.z)
    };

    // Vulkan clip space is -w <= x,y <= w and 0 <= z <= w.
    for (int plane = 0; plane < 6; plane++) {
        int out_count = 0;
        for (int c = 0; c < 8; c++) {
            float4 world = mul(model, float4(corners[c], 1.0));
            float4 clip = mul(vp, world);
            bool outside = false;
            if (plane == 0) outside = clip.x < -clip.w;
            else if (plane == 1) outside = clip.x > clip.w;
            else if (plane == 2) outside = clip.y < -clip.w;
            else if (plane == 3) outside = clip.y > clip.w;
            else if (plane == 4) outside = clip.z < 0.0;
            else outside = clip.z > clip.w;
            if (outside) out_count++;
        }
        if (out_count == 8) return false;
    }
    return true;
}

bool get_pose_bounds(SkinnedWorldInstance inst, out float3 bounds_min, out float3 bounds_max) {
    bool has_bounds = false;
    bounds_min = float3(0.0, 0.0, 0.0);
    bounds_max = float3(0.0, 0.0, 0.0);

    for (uint joint_ix = 0; joint_ix < inst.volume_count; joint_ix++) {
        AABB volume = pc.volumes[inst.volumes_offset + joint_ix];
        if (any(volume.min > volume.max)) continue;

        float3 corners[8] = {
            float3(volume.min.x, volume.min.y, volume.min.z),
            float3(volume.max.x, volume.min.y, volume.min.z),
            float3(volume.min.x, volume.max.y, volume.min.z),
            float3(volume.max.x, volume.max.y, volume.min.z),
            float3(volume.min.x, volume.min.y, volume.max.z),
            float3(volume.max.x, volume.min.y, volume.max.z),
            float3(volume.min.x, volume.max.y, volume.max.z),
            float3(volume.max.x, volume.max.y, volume.max.z)
        };
        uint joint_base = inst.joint_offset / uint(sizeof(float4x4));
        float4x4 joint = pc.joints[joint_base + joint_ix];
        for (uint corner_ix = 0; corner_ix < 8; corner_ix++) {
            float3 point = mul(joint, float4(corners[corner_ix], 1.0)).xyz;
            if (!has_bounds) {
                bounds_min = point;
                bounds_max = point;
                has_bounds = true;
            } else {
                bounds_min = min(bounds_min, point);
                bounds_max = max(bounds_max, point);
            }
        }
    }
    return has_bounds;
}

[shader("compute")]
[numthreads(32, 1, 1)]
void compute(uint3 tid : SV_DispatchThreadID) {
    if (tid.x >= pc.instance_count) return;

    SkinnedWorldInstance inst = pc.world_instances[tid.x];
    if (!skinnedInstanceReady(inst)) return;

    MeshDesc md = pc.mesh_descs[skinnedInstanceMeshDesc(inst)];

    float3 bounds_min = md.aabb.min;
    float3 bounds_max = md.aabb.max;
    bool has_pose_bounds = false;
    if (inst.volume_count != 0) {
        has_pose_bounds = get_pose_bounds(inst, bounds_min, bounds_max);
    }
    if (has_pose_bounds && !frustum_test(pc.vp, inst.transform, bounds_min, bounds_max)) return;

    float3 center = mul(inst.transform, float4(0.5 * (bounds_min + bounds_max), 1.0)).xyz;
    float dist = length(center - pc.camera_pos);
    float ppf = 2.0 * tan(pc.fov_y * 0.5) / pc.screen_height;

    uint selected_lod = md.lod_count;
    for (uint i = 0; i < md.lod_count; i++) {
        LODEntry le = pc.lod_entries[md.lod_offset + i];
        if (uint64_t(le.geometry) == 0) continue;
        if (le.material_instance == 0xFFFFFFFF) continue;

        float pixel_size = le.error_metric / (dist * ppf + 0.001);
        if (pixel_size > 1.0) {
            selected_lod = i;
            break;
        }
    }

    if (selected_lod == md.lod_count) return;

    LODEntry lod = pc.lod_entries[md.lod_offset + selected_lod];

    uint orig_stride = get_stride(lod.geometry);
    uint arena_stride = orig_stride;
    if (lod.geometry.joints0_offset != 0xFFFFFFFF) arena_stride -= 2;
    if (lod.geometry.weights0_offset != 0xFFFFFFFF) arena_stride -= 4;
    uint indexed_flag = lod.geometry.stride_indexed_tangents & 0x80000000u;
    uint arena_stride_packed = indexed_flag | arena_stride;
    bool has_tangents = lod.geometry.tangent_offset != 0xFFFFFFFF;
    uint separate_tangent_words = has_tangents && indexed_flag == 0
        ? lod.draw_count * 4u
        : 0;

    // Per-corner tangents are stored before the packed vertex records.
    // Allocate GeometryBuffer header + tangent data + vertex_count * arena_stride.
    // Round the allocation up to an even number of u32s so every region's geometry
    // starts 8-byte aligned (the header's uint64_t indices field requires it).
    const uint ARENA_HEADER_SIZE = 14;
    uint alloc_size = (ARENA_HEADER_SIZE + separate_tangent_words + lod.vertex_count * arena_stride + 1u) & ~1u;

    uint4 mask = WaveActiveBallot(true);
    uint leader_lane = last_set_lane(mask);
    uint arena_off = WavePrefixSum(alloc_size);

    uint start_off;
    if (WaveGetLaneIndex() == leader_lane) {
        InterlockedAdd(pc.arena.write_offset, arena_off + alloc_size, start_off);
    }

    start_off = WaveReadLaneAt(start_off, leader_lane);
    arena_off += start_off;

    if (arena_off + alloc_size > pc.arena_capacity) return;

    uint pos_off = lod.geometry.position_offset;
    uint64_t orig_indices = uint64_t(lod.geometry.indices);
    pc.arena.data[arena_off + 1 + 0] = uint(orig_indices & 0xFFFFFFFFu); // indices low
    pc.arena.data[arena_off + 1 + 1] = uint(orig_indices >> 32u); // indices high
    pc.arena.data[arena_off + 1 + 2] = arena_stride_packed;
    pc.arena.data[arena_off + 1 + 3] = separate_tangent_words; // position_offset
    pc.arena.data[arena_off + 1 + 4] = lod.geometry.normal_offset != 0xFFFFFFFF ? separate_tangent_words + lod.geometry.normal_offset - pos_off : 0xFFFFFFFF;
    pc.arena.data[arena_off + 1 + 5] = !has_tangents ? 0xFFFFFFFF :
        (indexed_flag != 0 ? separate_tangent_words + lod.geometry.tangent_offset - pos_off : 0);
    pc.arena.data[arena_off + 1 + 6] = lod.geometry.color0_offset != 0xFFFFFFFF ? separate_tangent_words + lod.geometry.color0_offset - pos_off : 0xFFFFFFFF;
    pc.arena.data[arena_off + 1 + 7] = lod.geometry.texcoord0_offset != 0xFFFFFFFF ? separate_tangent_words + lod.geometry.texcoord0_offset - pos_off : 0xFFFFFFFF;
    pc.arena.data[arena_off + 1 + 8] = lod.geometry.texcoord1_offset != 0xFFFFFFFF ? separate_tangent_words + lod.geometry.texcoord1_offset - pos_off : 0xFFFFFFFF;
    pc.arena.data[arena_off + 1 + 9] = lod.geometry.texcoord2_offset != 0xFFFFFFFF ? separate_tangent_words + lod.geometry.texcoord2_offset - pos_off : 0xFFFFFFFF;
    pc.arena.data[arena_off + 1 + 10] = lod.geometry.texcoord3_offset != 0xFFFFFFFF ? separate_tangent_words + lod.geometry.texcoord3_offset - pos_off : 0xFFFFFFFF;
    pc.arena.data[arena_off + 1 + 11] = 0xFFFFFFFF; // joints0_offset = null
    pc.arena.data[arena_off + 1 + 12] = 0xFFFFFFFF; // weights0_offset = null

    uint64_t arena_geo_addr = uint64_t(pc.arena) + 8 + uint64_t(arena_off) * 4;

    mask = WaveActiveBallot(true);
    leader_lane = first_set_lane(mask);

    uint rank = WavePrefixCountBits(true);
    uint initial_slot;
    uint initial_dslot;
    if (WaveGetLaneIndex() == leader_lane) {
        uint count = countbits(mask.x) + countbits(mask.y) + countbits(mask.z) + countbits(mask.w);

        InterlockedAdd(pc.renderables.count, count, initial_slot);
        InterlockedAdd(pc.draw_cmds.count, count, initial_dslot);
    }

    uint slot = WaveReadLaneAt(initial_slot, leader_lane) + rank;
    uint dslot = WaveReadLaneAt(initial_dslot, leader_lane) + rank;

    bool renderable_in_bounds = slot < pc.max_draw_count;
    bool draw_cmd_in_bounds = dslot < pc.max_draw_count;
    if (!renderable_in_bounds) {
        uint min_val = pc.max_draw_count;
        InterlockedMin(pc.renderables.count, min_val);
    }
    if (!draw_cmd_in_bounds) {
        uint min_val = pc.max_draw_count;
        InterlockedMin(pc.draw_cmds.count, min_val);
    }
    if (!renderable_in_bounds || !draw_cmd_in_bounds)
        return;

    pc.renderables.data[slot].transform = inst.transform;
    pc.renderables.data[slot].geometry = (GeometryBuffer*)arena_geo_addr;
    pc.renderables.data[slot].material_schema = lod.material_schema;
    pc.renderables.data[slot].material_instance = lod.material_instance;

    pc.draw_cmds.cmd[dslot].draw_count = lod.draw_count;
    pc.draw_cmds.cmd[dslot].instance_count = 1;
    pc.draw_cmds.cmd[dslot].first_vertex = 0;
    pc.draw_cmds.cmd[dslot].first_instance = 0;
    pc.draw_cmds.cmd[dslot].renderable_ix = slot;
    pc.draw_cmds.cmd[dslot].joint_offset = inst.joint_offset;
    pc.draw_cmds.cmd[dslot].original_geometry = lod.geometry;
}
