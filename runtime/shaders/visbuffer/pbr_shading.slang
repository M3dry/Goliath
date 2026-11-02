import data;

public struct PBRInstance {
    public uint albedo_map;
    public uint metallic_roughness_map;
    public uint normal_map;
    public uint occlusion_map;
    public uint emissive_map;

    public uint albedo_texcoord;
    public uint metallic_roughness_texcoord;
    public uint normal_texcoord;
    public uint occlusion_texcoord;
    public uint emissive_texcoord;

    public float4 albedo;
    public float metallic_factor;
    public float roughness_factor;
    public float normal_factor;
    public float occlusion_factor;
    public float3 emissive_factor;
};

struct PBRPC {
    uint2 screen;
    DispatchEntry* dispatch;
    uint* frag_ids;
    RenderableBuffer* renderables;
    PBRInstance* instances;
};

[[vk::push_constant]] ConstantBuffer<PBRPC> pc;

[[vk::binding(0, 0)]] RWTexture2D<uint> visbuffer;
[[vk::binding(1, 0)]] RWTexture2D<float4> target;

[[vk::binding(0, 1)]] Sampler2D textures[];

struct ShadingData {
    float3 cam_pos;
    float4x4 view_proj_matrix;
    PointLightBuffer* point_lights;
    uint point_light_count;
    SpotLightBuffer* spot_lights;
    uint spot_light_count;
    DirectionalLightBuffer* directional_lights;
    uint directional_light_count;
};

[[vk::binding(0, 2)]] ConstantBuffer<ShadingData> shading_data;

static const float PI = 3.14159265359;

Sampler2D get_texture(uint id) {
    return textures[NonUniformResourceIndex(id)];
}

struct TangentFrame {
    float3 tangent;
    float3 bitangent;
    float3 normal;
};

TangentFrame reconstruct_TBN(float3 N, Interpolated3 pos, Interpolated2 uv) {
    float3 dp1 = pos.ddx;
    float3 dp2 = pos.ddy;
    float2 duv1 = uv.ddx;
    float2 duv2 = uv.ddy;

    float3 dp2perp = cross(dp2, N);
    float3 dp1perp = cross(N, dp1);

    float3 T = dp2perp * duv1.x + dp1perp * duv2.x;
    float3 B = dp2perp * duv1.y + dp1perp * duv2.y;

    float invmax = rsqrt(max(dot(T, T), dot(B, B)));

    TangentFrame frame;
    frame.tangent = T * invmax;
    frame.bitangent = B * invmax;
    frame.normal = N;
    return frame;
}

float DistributionGGX(float3 N, float3 H, float roughness) {
    float a = roughness * roughness;
    float a2 = a * a;
    float NdotH = max(dot(N, H), 0.0);
    float NdotH2 = NdotH * NdotH;
    float nom = a2;
    float denom = (NdotH2 * (a2 - 1.0) + 1.0);
    denom = PI * denom * denom;

    return nom / denom;
}

float GeometrySchlickGGX(float NdotV, float roughness) {
    float r = (roughness + 1.0);
    float k = (r * r) / 8.0;

    float nom = NdotV;
    float denom = NdotV * (1.0 - k) + k;

    return nom / denom;
}

float GeometrySmith(float3 N, float3 V, float3 L, float roughness) {
    float NdotV = max(dot(N, V), 0.0);
    float NdotL = max(dot(N, L), 0.0);
    float ggx2 = GeometrySchlickGGX(NdotV, roughness);
    float ggx1 = GeometrySchlickGGX(NdotL, roughness);

    return ggx1 * ggx2;
}

float3 fresnelSchlick(float cosTheta, float3 F0) {
    return F0 + (1.0 - F0) * pow(clamp(1.0 - cosTheta, 0.0, 1.0), 5.0);
}

float3 evaluateDirectLight(float3 N, float3 V, float3 L, float3 albedo, float metallic, float roughness, float3 F0, float3 radiance) {
    float3 H = normalize(V + L);
    float NDF = DistributionGGX(N, H, roughness);
    float G = GeometrySmith(N, V, L, roughness);
    float3 F = fresnelSchlick(max(dot(H, V), 0.0), F0);

    float3 numerator = NDF * G * F;
    float denominator = 4.0 * max(dot(N, V), 0.0) * max(dot(N, L), 0.0) + 0.0001;
    float3 specular = numerator / denominator;

    float3 kS = F;
    float3 kD = float3(1.0) - kS;
    kD *= 1.0 - metallic;
    float NdotL = max(dot(N, L), 0.0);
    return (kD * albedo / PI + specular) * radiance * NdotL;
}

float evaluateAttenuation(LightAttenuation attenuation, float distance) {
    float denominator = attenuation.constant + attenuation.linear * distance + attenuation.quadratic * distance * distance;
    return rcp(max(denominator, 0.001));
}

float evaluateRangeFade(float distance, float range) {
    return 1.0 - smoothstep(range * 0.9, range, distance);
}

float3 aces_tonemap(float3 color) {
    float3x3 m1 = float3x3(
        0.59719, 0.07600, 0.02840,
        0.35458, 0.90834, 0.13383,
        0.04823, 0.01566, 0.83777
    );
    float3x3 m2 = float3x3(
        1.60475, -0.10208, -0.00327,
        -0.53108,  1.10813, -0.07276,
        -0.07367, -0.00605,  1.07602
    );

    float3 v = mul(m1, color);
    float3 a = v * (v + 0.0245786) - 0.000090537;
    float3 b = v * (0.983729 * v + 0.4329510) + 0.238081;

    return pow(clamp(mul(m2, (a / b)), 0.0, 1.0), float3(1.0 / 2.2));
}

[shader("compute")]
[numthreads(256, 1, 1)]
void compute(uint3 tid : SV_DispatchThreadID) {
    uint gid = tid.x;
    if (gid >= pc.dispatch[0].count) return;

    uint frag_id = pc.frag_ids[pc.dispatch[0].offset + gid];
    uint2 frag = uint2(frag_id % pc.screen.x, frag_id / pc.screen.x);
    if (frag.x >= pc.screen.x || frag.y >= pc.screen.y) return;

    VisFragment vis = read_vis_fragment(visbuffer[frag]);
    if (vis.draw_id == 0) return;

    Renderable rend = pc.renderables.data[vis.draw_id - 1];
    uint primitive_id = vis.primitive_id;

    PBRInstance inst = pc.instances[rend.material_instance];

    Vertex v1 = load_vertex(rend.geometry, primitive_id * 3 + 0);
    Vertex v2 = load_vertex(rend.geometry, primitive_id * 3 + 1);
    Vertex v3 = load_vertex(rend.geometry, primitive_id * 3 + 2);

    InterpolatedVertex interp = interpolate_vertex(pc.screen, frag, rend.transform, shading_data.view_proj_matrix, v1, v2, v3);
    // The cofactor matrix is det(M) * inverse-transpose(M), so normalization
    // gives the correctly transformed normal without relying on matrix inverse.
    float3x3 model_linear = (float3x3)rend.transform;
    float3 c0 = float3(model_linear[0][0], model_linear[1][0], model_linear[2][0]);
    float3 c1 = float3(model_linear[0][1], model_linear[1][1], model_linear[2][1]);
    float3 c2 = float3(model_linear[0][2], model_linear[1][2], model_linear[2][2]);
    float3 object_normal = interp.normal.value;
    float3 world_normal = normalize(
        cross(c1, c2) * object_normal.x +
        cross(c2, c0) * object_normal.y +
        cross(c0, c1) * object_normal.z
    );

    float3 world_pos = interp.pos.value;

    float2 uv0 = interp.texcoord0.value;
    float2 uv0_ddx = interp.texcoord0.ddx;
    float2 uv0_ddy = interp.texcoord0.ddy;

    float3 albedo = (inst.albedo * get_texture(inst.albedo_map).SampleGrad(uv0, uv0_ddx, uv0_ddy)).rgb;
    float4 metallic_roughness_sample = get_texture(inst.metallic_roughness_map).SampleGrad(uv0, uv0_ddx, uv0_ddy);
    float metallic = inst.metallic_factor * metallic_roughness_sample.b;
    float roughness = inst.roughness_factor * metallic_roughness_sample.g;
    Interpolated2 normal_uv = interp.texcoord0;
    if (inst.normal_texcoord == 1) normal_uv = interp.texcoord1;
    else if (inst.normal_texcoord == 2) normal_uv = interp.texcoord2;
    else if (inst.normal_texcoord == 3) normal_uv = interp.texcoord3;
    float3 normal_map_value = get_texture(inst.normal_map).SampleGrad(normal_uv.value, normal_uv.ddx, normal_uv.ddy).rgb;
    normal_map_value = normal_map_value * 2.0 - 1.0;
    normal_map_value.xy *= inst.normal_factor;
    float occlusion = inst.occlusion_factor * get_texture(inst.occlusion_map).SampleGrad(uv0, uv0_ddx, uv0_ddy).r;
    float3 emissive = inst.emissive_factor * get_texture(inst.emissive_map).SampleGrad(uv0, uv0_ddx, uv0_ddy).rgb;

    TangentFrame TBN_normal = reconstruct_TBN(world_normal, interp.pos, normal_uv);
    float3 normal = normalize(
        TBN_normal.tangent * normal_map_value.x +
        TBN_normal.bitangent * normal_map_value.y +
        TBN_normal.normal * normal_map_value.z
    );

    float3 view = normalize(shading_data.cam_pos - world_pos);
    float3 F0 = float3(0.04);
    F0 = lerp(F0, albedo, metallic);

    float3 Lo = float3(0.0);
    for (uint i = 0; i < shading_data.point_light_count; i++) {
        PointLight light = shading_data.point_lights.light[i];
        float3 to_light = light.position - world_pos;
        float distance = length(to_light);
        if (distance >= light.radius) continue;

        float3 L = to_light / max(distance, 0.0001);
        float attenuation = evaluateAttenuation(light.common.attenuation, distance) * evaluateRangeFade(distance, light.radius);
        float3 radiance = light.common.color * light.common.intensity * attenuation;
        Lo += evaluateDirectLight(normal, view, L, albedo, metallic, roughness, F0, radiance);
    }

    for (uint i = 0; i < shading_data.spot_light_count; i++) {
        SpotLight light = shading_data.spot_lights.light[i];
        float3 to_light = light.position - world_pos;
        float distance = length(to_light);
        if (distance >= light.range) continue;

        float3 L = to_light / max(distance, 0.0001);
        float cone_cos = dot(-L, normalize(light.forward));
        float inner_cos = cos(light.inner_angle);
        float outer_cos = cos(light.outer_angle);
        float cone_attenuation = smoothstep(outer_cos, inner_cos, cone_cos);
        float attenuation = evaluateAttenuation(light.common.attenuation, distance) * evaluateRangeFade(distance, light.range) * cone_attenuation;
        float3 radiance = light.common.color * light.common.intensity * attenuation;
        Lo += evaluateDirectLight(normal, view, L, albedo, metallic, roughness, F0, radiance);
    }

    for (uint i = 0; i < shading_data.directional_light_count; i++) {
        DirectionalLight light = shading_data.directional_lights.light[i];
        float3 L = normalize(-light.forward);
        float3 radiance = light.common.color * light.common.intensity;
        Lo += evaluateDirectLight(normal, view, L, albedo, metallic, roughness, F0, radiance);
    }

    float3 ambient = float3(0.03) * albedo * occlusion;
    float3 color = ambient + Lo + emissive;
    color = aces_tonemap(color);

    target[frag] = float4(color, 1.0);
}
