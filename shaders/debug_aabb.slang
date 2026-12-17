static const uint EDGE_CORNERS[24] = {
    0, 1, 2, 3, 4, 5, 6, 7,
    0, 2, 1, 3, 4, 6, 5, 7,
    0, 4, 1, 5, 2, 6, 3, 7,
};

struct PushConstants {
    float4x4 vp;
    float3 min;
    float3 max;
    float4 color;
};

[[vk::push_constant]] ConstantBuffer<PushConstants> pc;

float3 corner(uint index) {
    return float3(
        (index & 1u) != 0 ? pc.max.x : pc.min.x,
        (index & 2u) != 0 ? pc.max.y : pc.min.y,
        (index & 4u) != 0 ? pc.max.z : pc.min.z
    );
}

[shader("vertex")]
float4 vertex(uint vert_id : SV_VertexID) : SV_Position {
    float3 position = corner(EDGE_CORNERS[vert_id]);
    return mul(pc.vp, float4(position, 1.0));
}

[shader("fragment")]
float4 fragment() : SV_Target0 {
    return pc.color;
}
