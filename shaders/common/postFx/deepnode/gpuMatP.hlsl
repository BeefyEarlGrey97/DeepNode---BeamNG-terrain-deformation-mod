// DeepNode GPU ruts: one kind of terrain layer map (colour, normal, roughness or AO) on the
// ground tiles' pixels, with the terrain shader's own formula (terrain/terrain.h.hlsl,
// terrainImpl.hlsl): base + macro + detail, strengths by distance. A post effect has six texture
// slots and a render target of its own, so every kind is its own pass; one pass serves up to
// four layers sharing four textures, more layers take a further pass that goes on from the
// result of the one before (prevTex). Passes: gpuTiles.lua buildPasses().
//   mode 0: colour, 1: normal -> rg (oct, world), 2: roughness -> b beside the normal of
//   prevTex, off our tiles the G-buffer's own (overlay.lua reads it instead of the G-buffer), 3: AO
#include "shaders/common/postFx/postFx.h.hlsl"
#include "shaders/common/hlsl.h"
uniform_sampler2D(preTex, 0);
uniform_sampler2D(map0, 1);
uniform_sampler2D(map1, 2);
uniform_sampler2D(map2, 3);
uniform_sampler2D(map3, 4);
uniform_sampler2D(prevTex, 5);
#define DN_LAYERS(M) M(0) M(1) M(2) M(3)
cbuffer perDraw : register(b0)
{
    uniform float3 eyePosWorld;
    uniform float accumTime;
    POSTFX_UNIFORMS
    uniform float4 dnTer;     // terrain origin xy, 1 / square size, mode
    uniform float4 dnOpt;     // layers, prevTex bound (> 0.5)
    // per layer: k = layer index + 1, slot of the base, macro and detail map (-1: none);
    // size = their texture sizes (heightmap squares), value without a base map; str = macro
    // near, far, detail near, far strength; md / dd = macro / detail distances; att = macro
    // near, far, detail near, far attenuation; tint = colour factor, base map is sRGB data (> 0.5)
#define DN_DECL(i) uniform float4 dnK##i; uniform float4 dnSize##i; uniform float4 dnStr##i; uniform float4 dnMd##i; uniform float4 dnDd##i; uniform float4 dnAtt##i; uniform float4 dnTint##i;
    DN_LAYERS(DN_DECL)
};
#include "shaders/common/postFx/postFx.hlsl"
#ifdef SHADER_STAGE_VS
PFXVertToPix main(PFXVert IN) { return processPostFxVert(IN); }
#else
// terrain.h.hlsl blendDetailMacro + calculateStrenth
float strengthAt(float4 dist, float2 att, float2 s, float d)
{
    const float n = saturate((d - dist.x) / (dist.y - dist.x));
    const float f = saturate((d - dist.z) / (dist.w - dist.z));
    const float m = saturate((d - dist.y) / (dist.z - dist.y));
    att = 1.0 - att;
    return lerp(lerp(att.x * s.x, s.x, n), lerp(s.y, att.y * s.y, f), m);
}
// terrain.h.hlsl decodeNormalBC5 (z from the undecoded xy, green flipped)
float3 decodeN(float2 t)
{
    float3 n = float3(t * 2 - 1, sqrt(1.0 - saturate(dot(t, t))));
    n = normalize(n);
    n.g = -n.g;
    return n;
}
float3 toLinear(float3 c) { return lerp(pow((c + 0.055) / 1.055, 2.4), c / 12.92, step(c, 0.04045)); }

// every map through the first map's sampler: the engine gives slots 4 and 5 a poor one
float3 mapGrad(float slot, float2 uv, float2 gx, float2 gy)
{
    if (slot < 0.5) return map0Tex.SampleGrad(map0_sampler_, uv, gx, gy).rgb;
    if (slot < 1.5) return map1Tex.SampleGrad(map0_sampler_, uv, gx, gy).rgb;
    if (slot < 2.5) return map2Tex.SampleGrad(map0_sampler_, uv, gx, gy).rgb;
    return map3Tex.SampleGrad(map0_sampler_, uv, gx, gy).rgb;
}

float4 main(PFXVertToPix IN) : SV_Target
{
    if (accumTime < -1.0e9 || rtParams0.x < -1.0e9) discard;
    const float3 rx = ddx(IN.wsEyeRay), ry = ddy(IN.wsEyeRay);
    const float4 pre = tex2Dlod(preTex, float4(IN.uv0, 0, 0));
    const float mode = dnTer.w;
    if (pre.r < 0.5) return mode == 2 ? float4(pre.ba, pre.g, 0) : 0;
    const float4 prev = dnOpt.y > 0.5 ? prevTexTex.Load(int3(IN.hpos.xy, 0)) : 0;
    bool hit = false;
    float4 K = 0, size = 0, str = 0, md = 0, dd = 0, att = 0, tint = 0;
#define DN_PICK(i) if (i < dnOpt.x && abs(dnK##i.x - pre.r) < 0.25) { hit = true; K = dnK##i; size = dnSize##i; str = dnStr##i; md = dnMd##i; dd = dnDd##i; att = dnAtt##i; tint = dnTint##i; }
    DN_LAYERS(DN_PICK)
    if (!hit) return prev;
    const float lin = realToEyeLinearDepth(ndcToRealDepth(pre.g, projParams.zw), projParams);
    const float3 v = IN.wsEyeRay * lin;
    const float3 N = decodeNormalOct(pre.ba);
    const float dist = length(v);
    // footprint of the pixel on the surface's plane
    const float nd = dot(N, v);
    const float3 vx = IN.wsEyeRay + rx, vy = IN.wsEyeRay + ry;
    float nx = dot(N, vx), ny = dot(N, vy);
    const float lim = -0.05 * length(IN.wsEyeRay);
    nx = min(nx, lim); ny = min(ny, lim);
    const float2 gx = (vx * (min(nd, lim * lin) / nx) - v).xy * dnTer.z;
    const float2 gy = (vy * (min(nd, lim * lin) / ny) - v).xy * dnTer.z;
    const float2 uv = (eyePosWorld.xy + v.xy - dnTer.xy) * dnTer.z;

    const float fM = K.z >= 0 && dist < min(1000, md.w) ? strengthAt(md, att.xy, str.xy, dist) : 0;
    const float fD = K.w >= 0 && dist < min(250, dd.w) ? strengthAt(dd, att.zw, str.zw, dist) : 0;
    float3 b = size.w, m = 0.5, d = 0.5;
    if (K.y >= 0) b = mapGrad(K.y, float2(uv.x, -uv.y) / size.x, float2(gx.x, -gx.y) / size.x, float2(gy.x, -gy.y) / size.x);
    if (fM > 0) m = mapGrad(K.z, uv / size.y, gx / size.y, gy / size.y);
    if (fD > 0) d = mapGrad(K.w, uv / size.z, gx / size.z, gy / size.z);
    if (mode == 1) {
        float3 n = K.y >= 0 ? decodeN(b.xy) : float3(0, 0, 1);
        if (fM > 0) n = normalize(lerp(n, decodeN(m.xy), fM));
        if (fD > 0) n = normalize(lerp(n, decodeN(d.xy), fD));
        // terrainMat.hlsl tangent frame
        const float3 T = normalize(cross(float3(0, 1, 0), N));
        const float3 B = cross(N, T);
        return float4(encodeNormalOct(normalize(T * n.x + B * n.y + N * n.z)), 0, 1);
    }
    if (mode == 0) {
        if (tint.w > 0.5) b = toLinear(b);
        return float4(saturate(saturate(b + (m * 2 - 1) * fM) + (d * 2 - 1) * fD) * tint.rgb, 1);
    }
    const float r = saturate(saturate(b.r + (m.r * 2 - 1) * fM) + (d.r * 2 - 1) * fD);
    return mode == 2 ? float4(prev.xy, r, 1) : r;
}
#endif
