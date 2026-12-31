#include <metal_stdlib>
using namespace metal;

// MARK: - Fullscreen Ray-Slab Room Shell with Continuous Physical Thin-Lens Vogel DoF

struct StageRoomUniforms {
    float4x4 invMatrix;
    float4   roomMin;            // xyz = min corner, w = floorAbsorption
    float4   roomMax;            // xyz = max corner, w = wallAbsorption
    float4   stageCenter;        // xyz = stage layout center, w = ceilingAbsorption
    float4   eyeAndFocusDist;    // xyz = camera eye, w = focusDist
    float4   camRightAndLens;    // xyz = camRight, w = lensRadius (0 in orthographic Plan mode)
    float4   camUpAndFwdZ;       // xyz = camUp, w = camFwd.z
    float4   camFwdXYAndFocalPx; // xy = camFwd.xy, z = focalPx, w = 0
};

struct StageRoomOut {
    float4 position [[position]];
    [[center_no_perspective]] float4 nearH;
    [[center_no_perspective]] float4 farH;
    [[center_no_perspective]] float2 uv;
};

// 16-tap golden-angle Vogel disk (x, y) with normalized cosine-bell apodization weights (z, sum == 1.0).
constant float3 stageVogel16[16] = {
    float3(+0.1767767f, +0.0000000f, 0.1586697f),
    float3(-0.2257722f, +0.2068258f, 0.1373988f),
    float3(+0.0345581f, -0.3937712f, 0.1183394f),
    float3(+0.2845712f, +0.3711728f, 0.1013543f),
    float3(-0.5222232f, -0.0923739f, 0.0863125f),
    float3(+0.4946954f, -0.3146847f, 0.0730889f),
    float3(-0.1654659f, +0.6155250f, 0.0615640f),
    float3(-0.3155615f, -0.6075944f, 0.0516237f),
    float3(+0.6846422f, +0.2500302f, 0.0431592f),
    float3(-0.7122561f, +0.2940090f, 0.0360668f),
    float3(+0.3433545f, -0.7337286f, 0.0302476f),
    float3(+0.2537302f, +0.8089320f, 0.0256076f),
    float3(-0.7647459f, -0.4431859f, 0.0220570f),
    float3(+0.8971340f, -0.1972324f, 0.0195108f),
    float3(-0.5475069f, +0.7787722f, 0.0178880f),
    float3(-0.1264868f, -0.9760897f, 0.0171116f),
};

static inline float stageCrease(float dist, float radius, float strength) {
    float s = smoothstep(0.0f, radius, max(0.0f, dist));
    return mix(1.0f - strength, 1.0f, s);
}

static inline float3 stageBackdropColor(float2 uv) {
    float3 botCol = float3(0.032f, 0.036f, 0.048f);
    float3 topCol = float3(0.075f, 0.086f, 0.115f);
    float3 bg = mix(botCol, topCol, smoothstep(0.0f, 1.0f, uv.y));
    float2 dv = uv - float2(0.5f, 0.58f);
    float vig = saturate(1.0f - 1.25f * length(dv));
    bg += float3(0.035f, 0.028f, 0.018f) * (vig * vig * sqrt(vig));
    return bg;
}

static inline float3 shadeRoomSurface(float3 p, uint faceID, constant StageRoomUniforms &uni) {
    float3 rMin = uni.roomMin.xyz;
    float3 rMax = uni.roomMax.xyz;
    float3 span = max(rMax - rMin, float3(0.5f));
    float aoRadius = clamp(0.12f * min(span.x, span.y), 0.36f, 1.45f);

    float2 dStage = p.xy - uni.stageCenter.xy;
    float rStage2 = dot(dStage, dStage);

    if (faceID == 0u) {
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
        return (baseFloor * horizonAtten + spot) * ao;
    }

    if (faceID == 1u) {
        float ceilAbs = saturate(uni.stageCenter.w);
        float3 ceilBase = float3(0.036f, 0.040f, 0.052f) * (1.05f - 0.15f * ceilAbs);
        float dx = min(p.x - rMin.x, rMax.x - p.x);
        float dy = min(p.y - rMin.y, rMax.y - p.y);
        float ao = stageCrease(dx, aoRadius, 0.30f) * stageCrease(dy, aoRadius, 0.30f);
        return ceilBase * ao;
    }

    float wallAbs = saturate(uni.roomMax.w);
    float3 wallBase;
    float3 wallN;
    switch (faceID) {
    case 2u:
        wallBase = float3(0.136f, 0.136f, 0.154f);
        wallN    = float3(+1.0f, 0.0f, 0.0f);
        break;
    case 3u:
        wallBase = float3(0.116f, 0.120f, 0.140f);
        wallN    = float3(-1.0f, 0.0f, 0.0f);
        break;
    case 4u:
        wallBase = float3(0.045f, 0.049f, 0.064f);
        wallN    = float3(0.0f, +1.0f, 0.0f);
        break;
    default:
        wallBase = float3(0.052f, 0.056f, 0.072f);
        wallN    = float3(0.0f, -1.0f, 0.0f);
        break;
    }
    wallBase *= (1.05f - 0.16f * wallAbs);

    float3 lampPos = float3(uni.stageCenter.xy, min(rMax.z - 0.25f, uni.stageCenter.z + 3.4f));
    float3 toLamp = lampPos - p;
    float dLamp2 = dot(toLamp, toLamp);
    float cosInc = saturate(dot(wallN, toLamp * rsqrt(max(1.0e-4f, dLamp2))));
    float lambert = 0.30f + 0.70f * cosInc;
    float spill = 1.0f / (1.0f + 0.065f * dLamp2);
    float3 wallSpill = float3(0.145f, 0.132f, 0.112f) * (spill * spill) * lambert;

    float hAboveFloor = max(0.0f, p.z - rMin.z);
    float hFrac = saturate(hAboveFloor / max(1.5f, span.z));
    float vGrad = mix(1.06f, 0.78f, smoothstep(0.05f, 0.85f, hFrac));
    float3 bounce = float3(0.016f, 0.013f, 0.009f)
                  * (1.0f / (1.0f + 1.8f * hAboveFloor))
                  * (1.0f / (1.0f + 0.003f * rStage2));

    float dSide = (faceID == 2u || faceID == 3u)
        ? min(p.y - rMin.y, rMax.y - p.y)
        : min(p.x - rMin.x, rMax.x - p.x);
    float ao = stageCrease(hAboveFloor, aoRadius * 0.85f, 0.28f)
             * stageCrease(rMax.z - p.z, aoRadius, 0.26f)
             * stageCrease(dSide, aoRadius, 0.32f);

    float wallDistAtten = mix(0.74f, 1.0f, 1.0f / (1.0f + 0.0012f * rStage2));
    return (wallBase * (vGrad * wallDistAtten) + wallSpill + bounce) * ao;
}

static inline float3 shadeRoomRay(
    float3 O,
    float3 D,
    float2 uv,
    constant StageRoomUniforms &uni,
    thread bool &hitOut,
    thread float3 &pHitOut
) {
    float3 safeD = select(D, copysign(float3(1.0e-7f), D), abs(D) < 1.0e-7f);
    float3 invD = 1.0f / safeD;
    float3 t0 = (uni.roomMin.xyz - O) * invD;
    float3 t1 = (uni.roomMax.xyz - O) * invD;
    float3 tNear = min(t0, t1);
    float3 tFar  = max(t0, t1);
    float tIn  = max(0.0f, max(tNear.x, max(tNear.y, tNear.z)));
    float tOut = min(tFar.x, min(tFar.y, tFar.z));

    if (tOut <= 0.0f || tIn > tOut) {
        hitOut = false;
        pHitOut = O;
        return stageBackdropColor(uv);
    }

    hitOut = true;
    float3 p = O + tOut * D;
    pHitOut = p;

    uint faceID;
    if (tOut == tFar.z) {
        faceID = (D.z < 0.0f) ? 0u : 1u;
    } else if (tOut == tFar.x) {
        faceID = (D.x < 0.0f) ? 2u : 3u;
    } else {
        faceID = (D.y < 0.0f) ? 4u : 5u;
    }
    return shadeRoomSurface(p, faceID, uni);
}

vertex StageRoomOut stageRoomVertex(
    uint vid [[vertex_id]],
    constant StageRoomUniforms &uni [[buffer(0)]]
) {
    float2 ndc = (vid == 0u) ? float2(-1.0f, -1.0f)
               : (vid == 1u) ? float2( 3.0f, -1.0f)
                             : float2(-1.0f,  3.0f);
    StageRoomOut out;
    out.position = float4(ndc, 0.9998f, 1.0f);
    out.nearH = uni.invMatrix * float4(ndc, 0.0f, 1.0f);
    out.farH  = uni.invMatrix * float4(ndc, 1.0f, 1.0f);
    out.uv    = 0.5f * (ndc + 1.0f);
    return out;
}

fragment half4 stageRoomFragment(
    StageRoomOut in [[stage_in]],
    constant StageRoomUniforms &uni [[buffer(0)]]
) {
    float nw = select(in.nearH.w, copysign(1.0e-7f, in.nearH.w), abs(in.nearH.w) < 1.0e-7f);
    float fw = select(in.farH.w,  copysign(1.0e-7f, in.farH.w),  abs(in.farH.w)  < 1.0e-7f);
    float3 pNear = in.nearH.xyz / nw;
    float3 pFar  = in.farH.xyz  / fw;
    float3 centerDir = normalize(pFar - pNear);

    float lensRadius = uni.camRightAndLens.w;
    bool isPersp = (lensRadius > 1.0e-4f);
    float3 eye = uni.eyeAndFocusDist.xyz;
    float3 centerOrigin = isPersp ? eye : pNear;

    bool centerHit = false;
    float3 pHit = centerOrigin;
    float3 centerCol = shadeRoomRay(centerOrigin, centerDir, in.uv, uni, centerHit, pHit);

    if (!isPersp) {
        return half4(half3(saturate(centerCol)), 1.0h);
    }

    // Conservative expanded AABB test across the pupil skirt (`4 * lensRadius`) so silhouette halos are C0-continuous.
    float skirt = 4.0f * lensRadius;
    float3 safeC = select(centerDir, copysign(float3(1.0e-7f), centerDir), abs(centerDir) < 1.0e-7f);
    float3 invC = 1.0f / safeC;
    float3 e0 = ((uni.roomMin.xyz - skirt) - eye) * invC;
    float3 e1 = ((uni.roomMax.xyz + skirt) - eye) * invC;
    float3 eNear = min(e0, e1);
    float3 eFar  = max(e0, e1);
    float eIn  = max(0.0f, max(eNear.x, max(eNear.y, eNear.z)));
    float eOut = min(eFar.x, min(eFar.y, eFar.z));
    if (!centerHit && (eOut <= 0.0f || eIn > eOut)) {
        return half4(half3(saturate(centerCol)), 1.0h);
    }

    // Exact physical Thin-Lens pixel Circle-of-Confusion: c_px = f_px * A * |z - z_f| / (z * z_f)
    float3 camFwd = float3(uni.camFwdXYAndFocalPx.xy, uni.camUpAndFwdZ.w);
    float focusDist = max(0.50f, uni.eyeAndFocusDist.w);
    float3 refPt = centerHit ? pHit : (eye + eOut * centerDir);
    float zFwd = max(0.35f, dot(refPt - eye, camFwd));
    float focalPx = max(1.0f, uni.camFwdXYAndFocalPx.z);
    float cocPx = focalPx * lensRadius * abs(zFwd - focusDist) / (zFwd * focusDist);

    // Skip 16-tap lens gather only when true optical CoC radius is sub-pixel (< 0.5 px).
    if (cocPx < 0.5f) {
        return half4(half3(saturate(centerCol)), 1.0h);
    }

    float fwdProj = max(0.15f, dot(centerDir, camFwd));
    float3 focalPoint = eye + (focusDist / fwdProj) * centerDir;
    float aperture = min(lensRadius, 0.25f * zFwd);

    float ign = fract(52.9829189f * fract(dot(in.position.xy, float2(0.06711056f, 0.00583715f))));
    float phi0 = ign * 6.2831853f;
    float cos0 = cos(phi0);
    float sin0 = sin(phi0);
    float3 rightSpan = uni.camRightAndLens.xyz * aperture;
    float3 upSpan    = uni.camUpAndFwdZ.xyz * aperture;

    float3 acc = float3(0.0f);
    for (uint k = 0u; k < 16u; ++k) {
        float3 tap = stageVogel16[k];
        float rx = tap.x * cos0 - tap.y * sin0;
        float ry = tap.x * sin0 + tap.y * cos0;
        float3 ok = eye + rightSpan * rx + upSpan * ry;
        bool dummyHit = false;
        float3 dummyP = ok;
        acc += tap.z * shadeRoomRay(ok, focalPoint - ok, in.uv, uni, dummyHit, dummyP);
    }

    float blend = saturate((cocPx - 0.5f) * 2.0f);
    float3 outCol = mix(centerCol, acc, blend);
    return half4(half3(saturate(outCol)), 1.0h);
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

// MARK: - Closed Watertight 3D Multi-Microphone Array Axis Gizmo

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
