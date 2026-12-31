#include <metal_stdlib>
using namespace metal;

struct StageLineUniforms {
    float4x4 matrix;
    float4   eyeAndFocusDist;     // xyz = eye, w = focusDist
    float4   focusCenterAndOrtho; // xyz = focusCenter, w = isOrthographic (1 or 0)
    float4   viewportAndCounts;   // xy = viewport size, z = roomSegmentCount, w = roomSubdivisions
    float4   tint;
};

struct StageRibbonOut {
    float4 position [[position]];
    [[center_no_perspective]] half edgeCoord;
    half4 color;
    half  focusBlend;
    half  coreScale;
};

vertex StageRibbonOut stageRibbonVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    device const float3 *v [[buffer(0)]],
    constant StageLineUniforms &uni [[buffer(1)]]
) {
    StageRibbonOut out;
    out.position = float4(0.0f, 0.0f, 2.0f, 1.0f);
    out.edgeCoord = 0.0h;
    out.color = half4(0.0h);
    out.focusBlend = 1.0h;
    out.coreScale = 1.2h;

    uint roomSegs = uint(uni.viewportAndCounts.z + 0.5f);
    uint roomSub = max(1u, uint(uni.viewportAndCounts.w + 0.5f));
    uint roomInstances = roomSegs * roomSub;

    bool isRoom = (iid < roomInstances);
    uint segIndex = isRoom ? (iid / roomSub) : (roomSegs + (iid - roomInstances));
    uint subIndex = isRoom ? (iid % roomSub) : 0u;
    uint subCount = isRoom ? roomSub : 1u;

    float3 pA = v[segIndex * 2u];
    float3 pB = v[segIndex * 2u + 1u];
    float4 cA = uni.matrix * float4(pA, 1.0f);
    float4 cB = uni.matrix * float4(pB, 1.0f);

    if ((cA.z < 0.0f && cB.z < 0.0f) || (cA.z > cA.w && cB.z > cB.w)) {
        return out;
    }
    if (cA.z < 0.0f) {
        float t = cA.z / (cA.z - cB.z);
        cA = mix(cA, cB, t);
        pA = mix(pA, pB, t);
    }
    if (cB.z < 0.0f) {
        float t = cB.z / (cB.z - cA.z);
        cB = mix(cB, cA, t);
        pB = mix(pB, pA, t);
    }

    float2 viewport = max(uni.viewportAndCounts.xy, float2(1.0f, 1.0f));
    float wA = max(cA.w, 1.0e-5f);
    float wB = max(cB.w, 1.0e-5f);
    float2 screenA = (cA.xy / wA) * (0.5f * viewport);
    float2 screenB = (cB.xy / wB) * (0.5f * viewport);
    float2 delta = screenB - screenA;
    float segLenPx = length(delta);
    if (segLenPx < 1.0e-3f) {
        return out;
    }

    // Shared unit normal across all sub-segments of the clipped edge for watertight stitching.
    float2 dir = delta / segLenPx;
    float2 perp = float2(-dir.y, dir.x);

    uint cornerX = (vid == 1u || vid == 3u || vid == 4u) ? 1u : 0u;
    uint cornerY = (vid == 2u || vid == 4u || vid == 5u) ? 1u : 0u;
    float invSub = 1.0f / float(subCount);
    float t0 = float(subIndex) * invSub;
    float t1 = float(subIndex + 1u) * invSub;
    float t = (cornerX == 0u) ? t0 : t1;
    float side = (cornerY == 0u) ? -1.0f : 1.0f;

    float3 p = mix(pA, pB, t);
    float4 c = mix(cA, cB, t);

    float dpiScale = clamp(viewport.y / 900.0f, 0.75f, 2.25f);
    float rSharp = 1.15f * dpiScale;
    float rPx = rSharp;
    float atten = 1.0f;
    half focusBlend = 1.0h;

    if (isRoom && uni.focusCenterAndOrtho.w < 0.5f) {
        float dEye = length(p - uni.eyeAndFocusDist.xyz);
        float dStage = length(p - uni.focusCenterAndOrtho.xyz);
        float farness = max(0.0f, dEye - (uni.eyeAndFocusDist.w + 1.6f)) * smoothstep(2.4f, 6.2f, dStage);
        float coc = farness / (farness + 10.5f);
        float rMax = 6.4f * dpiScale;
        rPx = mix(rSharp, rMax, coc);
        float ratio = rSharp / rPx;
        atten = ratio * rsqrt(sqrt(ratio)) * mix(1.0f, 0.62f, coc);
        focusBlend = half(1.0f - smoothstep(0.0f, 0.35f, coc));
    }

    c.xy += perp * (side * rPx) * (2.0f / viewport) * c.w;

    out.position = c;
    out.edgeCoord = half(side);
    out.color = half4(half3(uni.tint.rgb), half(uni.tint.a * atten));
    out.focusBlend = focusBlend;
    out.coreScale = half(max(1.2f, rSharp));
    return out;
}

fragment half4 stageRibbonFragment(StageRibbonOut in [[stage_in]]) {
    half d = saturate(1.0h - abs(in.edgeCoord));
    half bokeh = d * d * (3.0h - 2.0h * d);
    half c = saturate(d * in.coreScale);
    half sharp = c * c * (3.0h - 2.0h * c);
    half alpha = in.color.a * mix(bokeh, sharp, in.focusBlend);
    return half4(in.color.rgb, alpha);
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
    constant StageLineUniforms &uni [[buffer(1)]]
) {
    GizmoVertexOut out;
    out.position = uni.matrix * float4(v[id].position, 1.0f);
    out.color = v[id].color;
    return out;
}

fragment float4 stageGizmoFragment(GizmoVertexOut in [[stage_in]]) {
    return in.color;
}
