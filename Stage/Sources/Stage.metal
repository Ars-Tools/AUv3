#include <metal_stdlib>
using namespace metal;

// MARK: - Procedural Opaque Room Shell (Tonal Shading + Spotlight Spill + Dihedral Crease AO)

struct StageRoomUniforms {
    float4x4 matrix;
    float4   roomMin;     // xyz = min corner, w = floorAbsorption
    float4   roomMax;     // xyz = max corner, w = wallAbsorption
    float4   stageCenter; // xyz = stage layout center, w = ceilingAbsorption
    float4   eye;         // xyz = camera eye, w = 1.0
};

struct StageRoomOut {
    float4 position [[position]];
    float3 worldPos;
    uint   faceID [[flat]];
};

static inline float stageCrease(float dist, float radius, float strength) {
    float s = smoothstep(0.0f, radius, max(0.0f, dist));
    return mix(1.0f - strength, 1.0f, s);
}

vertex StageRoomOut stageRoomVertex(
    uint vid [[vertex_id]],
    constant StageRoomUniforms &uni [[buffer(0)]]
) {
    uint face = min(5u, vid / 6u);
    uint triVert = vid % 6u;
    uint q = (triVert == 0u || triVert == 3u) ? 0u
           : (triVert == 1u) ? 1u
           : (triVert == 2u || triVert == 4u) ? 2u : 3u;

    float x0 = uni.roomMin.x, y0 = uni.roomMin.y, z0 = uni.roomMin.z;
    float x1 = uni.roomMax.x, y1 = uni.roomMax.y, z1 = uni.roomMax.z;

    float3 p;
    switch (face) {
    case 0u: // Floor (z = z0, inward N = +Z)
        p = (q == 0u) ? float3(x0, y0, z0)
          : (q == 1u) ? float3(x1, y0, z0)
          : (q == 2u) ? float3(x1, y1, z0)
                      : float3(x0, y1, z0);
        break;
    case 1u: // Ceiling (z = z1, inward N = -Z)
        p = (q == 0u) ? float3(x0, y1, z1)
          : (q == 1u) ? float3(x1, y1, z1)
          : (q == 2u) ? float3(x1, y0, z1)
                      : float3(x0, y0, z1);
        break;
    case 2u: // Left Wall (x = x0, inward N = +X)
        p = (q == 0u) ? float3(x0, y0, z0)
          : (q == 1u) ? float3(x0, y1, z0)
          : (q == 2u) ? float3(x0, y1, z1)
                      : float3(x0, y0, z1);
        break;
    case 3u: // Right Wall (x = x1, inward N = -X)
        p = (q == 0u) ? float3(x1, y1, z0)
          : (q == 1u) ? float3(x1, y0, z0)
          : (q == 2u) ? float3(x1, y0, z1)
                      : float3(x1, y1, z1);
        break;
    case 4u: // Front Wall (y = y0, inward N = +Y)
        p = (q == 0u) ? float3(x1, y0, z0)
          : (q == 1u) ? float3(x0, y0, z0)
          : (q == 2u) ? float3(x0, y0, z1)
                      : float3(x1, y0, z1);
        break;
    default: // Back Wall (y = y1, inward N = -Y)
        p = (q == 0u) ? float3(x0, y1, z0)
          : (q == 1u) ? float3(x1, y1, z0)
          : (q == 2u) ? float3(x1, y1, z1)
                      : float3(x0, y1, z1);
        break;
    }

    StageRoomOut out;
    out.position = uni.matrix * float4(p, 1.0f);
    out.worldPos = p;
    out.faceID = face;
    return out;
}

fragment half4 stageRoomFragment(
    StageRoomOut in [[stage_in]],
    constant StageRoomUniforms &uni [[buffer(0)]]
) {
    float3 p = in.worldPos;
    float3 rMin = uni.roomMin.xyz;
    float3 rMax = uni.roomMax.xyz;
    float3 span = max(rMax - rMin, float3(0.5f));
    float aoRadius = clamp(0.12f * min(span.x, span.y), 0.36f, 1.45f);

    float2 dStage = p.xy - uni.stageCenter.xy;
    float rStage2 = dot(dStage, dStage);
    float3 col;

    if (in.faceID == 0u) {
        float floorAbs = saturate(uni.roomMin.w);
        float3 baseFloor = float3(0.086f, 0.088f, 0.105f) * (1.06f - 0.16f * floorAbs);

        float2 q1 = (p.xy - (uni.stageCenter.xy + float2(-0.65f, 1.15f))) / float2(3.45f, 2.60f);
        float2 q2 = (p.xy - (uni.stageCenter.xy + float2(1.25f, -0.30f))) / float2(2.30f, 1.70f);
        float e1 = 1.0f / (1.0f + dot(q1, q1));
        float e2 = 1.0f / (1.0f + 1.6f * dot(q2, q2));
        float3 spot = float3(0.250f, 0.276f, 0.305f) * (e1 * e1)
                    + float3(0.102f, 0.068f, 0.032f) * e2;

        float horizonAtten = mix(0.66f, 1.0f, 1.0f / (1.0f + 0.0022f * rStage2));
        float dx = min(p.x - rMin.x, rMax.x - p.x);
        float dy = min(p.y - rMin.y, rMax.y - p.y);
        float ao = stageCrease(dx, aoRadius, 0.34f) * stageCrease(dy, aoRadius, 0.34f);
        col = (baseFloor * horizonAtten + spot) * ao;
    } else if (in.faceID == 1u) {
        float ceilAbs = saturate(uni.stageCenter.w);
        float3 ceilBase = float3(0.036f, 0.040f, 0.052f) * (1.05f - 0.15f * ceilAbs);
        float dx = min(p.x - rMin.x, rMax.x - p.x);
        float dy = min(p.y - rMin.y, rMax.y - p.y);
        float ao = stageCrease(dx, aoRadius, 0.30f) * stageCrease(dy, aoRadius, 0.30f);
        col = ceilBase * ao;
    } else {
        float wallAbs = saturate(uni.roomMax.w);
        float3 wallBase;
        switch (in.faceID) {
        case 2u: wallBase = float3(0.136f, 0.136f, 0.154f); break; // Left (+X inward)
        case 3u: wallBase = float3(0.116f, 0.120f, 0.140f); break; // Right (-X inward)
        case 4u: wallBase = float3(0.045f, 0.049f, 0.064f); break; // Front (+Y inward)
        default: wallBase = float3(0.052f, 0.056f, 0.072f); break; // Back (-Y inward)
        }
        wallBase *= (1.05f - 0.16f * wallAbs);

        float3 lampPos = float3(uni.stageCenter.xy, min(rMax.z - 0.25f, uni.stageCenter.z + 3.4f));
        float3 dLamp = p - lampPos;
        float spill = 1.0f / (1.0f + 0.065f * dot(dLamp, dLamp));
        float3 wallSpill = float3(0.145f, 0.132f, 0.112f) * (spill * spill);

        float hAboveFloor = max(0.0f, p.z - rMin.z);
        float hFrac = saturate(hAboveFloor / max(1.5f, span.z));
        float vGrad = mix(1.06f, 0.78f, smoothstep(0.05f, 0.85f, hFrac));
        float3 bounce = float3(0.016f, 0.013f, 0.009f)
                      * (1.0f / (1.0f + 1.8f * hAboveFloor))
                      * (1.0f / (1.0f + 0.003f * rStage2));

        float dSide = (in.faceID == 2u || in.faceID == 3u)
            ? min(p.y - rMin.y, rMax.y - p.y)
            : min(p.x - rMin.x, rMax.x - p.x);
        float ao = stageCrease(hAboveFloor, aoRadius * 0.85f, 0.28f)
                 * stageCrease(rMax.z - p.z, aoRadius, 0.26f)
                 * stageCrease(dSide, aoRadius, 0.32f);

        float wallDistAtten = mix(0.74f, 1.0f, 1.0f / (1.0f + 0.0012f * rStage2));
        col = (wallBase * (vGrad * wallDistAtten) + wallSpill + bounce) * ao;
    }

    return half4(half3(saturate(col)), 1.0h);
}

// MARK: - Crisp Anti-Aliased Screen-Space Ribbon for Microphones & Plane Spokes

struct StageLineUniforms {
    float4x4 matrix;
    float4   viewportAndStart; // xy = viewport size, z = startSegment, w = unused
    float4   tint;
};

struct StageRibbonOut {
    float4 position [[position]];
    [[center_no_perspective]] half edgeCoord;
    half4 color;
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
    out.coreScale = 1.2h;

    uint segIndex = uint(uni.viewportAndStart.z + 0.5f) + iid;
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
    }
    if (cB.z < 0.0f) {
        float t = cB.z / (cB.z - cA.z);
        cB = mix(cB, cA, t);
    }

    float2 viewport = max(uni.viewportAndStart.xy, float2(1.0f, 1.0f));
    float wA = max(cA.w, 1.0e-5f);
    float wB = max(cB.w, 1.0e-5f);
    float2 screenA = (cA.xy / wA) * (0.5f * viewport);
    float2 screenB = (cB.xy / wB) * (0.5f * viewport);
    float2 delta = screenB - screenA;
    float segLenPx = length(delta);
    if (segLenPx < 1.0e-3f) {
        return out;
    }

    float2 dir = delta / segLenPx;
    float2 perp = float2(-dir.y, dir.x);

    uint cornerX = (vid == 1u || vid == 3u || vid == 4u) ? 1u : 0u;
    uint cornerY = (vid == 2u || vid == 4u || vid == 5u) ? 1u : 0u;
    float side = (cornerY == 0u) ? -1.0f : 1.0f;
    float4 c = (cornerX == 0u) ? cA : cB;

    float dpiScale = clamp(viewport.y / 900.0f, 0.75f, 2.25f);
    float rSharp = 1.15f * dpiScale;
    c.xy += perp * (side * rSharp) * (2.0f / viewport) * c.w;

    out.position = c;
    out.edgeCoord = half(side);
    out.color = half4(uni.tint);
    out.coreScale = half(max(1.2f, rSharp));
    return out;
}

fragment half4 stageRibbonFragment(StageRibbonOut in [[stage_in]]) {
    half d = saturate(1.0h - abs(in.edgeCoord));
    half c = saturate(d * in.coreScale);
    half sharp = c * c * (3.0h - 2.0h * c);
    return half4(in.color.rgb, in.color.a * sharp);
}

// MARK: - 3D Multi-Microphone Array Axis Gizmo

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
