#include <metal_stdlib>
using namespace metal;

vertex float4 stageVertex(
    uint id [[vertex_id]],
    device const float3 *v [[buffer(0)]],
    constant float4x4 &matrix [[buffer(1)]]
) {
    return matrix * float4(v[id], 1.0f);
}

fragment float4 stageColor(constant float4 &tint [[buffer(0)]]) {
    return tint;
}

struct GizmoVertexIn {
    float3 position;
    float4 color;
};

struct GizmoVertexOut {
    float4 position [[position]];
    float4 color;
};

vertex GizmoVertexOut stageGizmoVertex(
    uint id [[vertex_id]],
    device const GizmoVertexIn *v [[buffer(0)]],
    constant float4x4 &matrix [[buffer(1)]]
) {
    GizmoVertexOut out;
    out.position = matrix * float4(v[id].position, 1.0f);
    out.color = v[id].color;
    return out;
}

fragment float4 stageGizmoFragment(GizmoVertexOut in [[stage_in]]) {
    return in.color;
}
