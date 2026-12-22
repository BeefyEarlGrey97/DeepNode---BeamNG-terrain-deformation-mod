// DeepNode GPU ruts: diffuse light of the textured ground (-> #deepnode_gpuCol, added to the
// reflections gpuSlot.hlsl draws by gpuAddP.hlsl): the stock sum (material/shadergen/permutations.h.hlsl
// calculateDeferredRTLighting) of the light buffer and the sky's SH9 ambient x AO.
#include "shaders/common/postFx/postFx.h.hlsl"
#include "shaders/common/hlsl.h"
#include "shaders/common/sh.h.hlsl"
uniform_sampler2D(preTex, 0);
uniform_sampler2D(albTex, 1);
uniform_sampler2D(nrmTex, 2);
uniform_sampler2D(lightTex, 3);
uniform_sampler2D(aoTex, 4);
uniform_sampler2D(matAoTex, 5);
cbuffer perDraw : register(b0)
{
    uniform float3 eyePosWorld;
    uniform float accumTime;
    uniform float4 ambientSH9[9];
    POSTFX_UNIFORMS
    uniform float4 dnDbg; // debug view
};
#include "shaders/common/postFx/postFx.hlsl"
#ifdef SHADER_STAGE_VS
PFXVertToPix main(PFXVert IN) { return processPostFxVert(IN); }
#else
// The engine's screen AO (gtao/vaGTAO.hlsl: open share of the half circle over the normal, mean
// over slices through the view ray, squared = the contrast client/postFx/ssao.lua sets) saw the
// plain surface N of our ground. The textured normal n turns the half circle of a slice by the
// angle between them: into the ground on one side, away from what blocks the other side.
float tiltAo(float ao, float3 n, float3 N, float3 V)
{
    const float3 T = normalize(cross(V, abs(V.z) < 0.9 ? float3(0, 0, 1) : float3(1, 0, 0)));
    const float3 B = cross(V, T);
    const float2 vz = float2(dot(n, V), dot(N, V));
    const float blocked = 1 - sqrt(ao);
    float open = 0;
    [unroll] for (int i = 0; i < 4; i++) {
        float2 cs;
        sincos((i + 0.5) * PI / 4, cs.y, cs.x);
        const float3 d = T * cs.x + B * cs.y;
        const float tilt = abs(atan2(dot(n, d), max(vz.x, 1e-3)) - atan2(dot(N, d), max(vz.y, 1e-3))) / PI;
        open += saturate(1 - max(blocked, blocked * 0.5 + tilt)) / 4;
    }
    return open * open;
}

float4 main(PFXVertToPix IN) : SV_Target
{
    if (accumTime < -1.0e9 || rtParams0.x < -1.0e9) discard;
    const float4 pre = tex2Dlod(preTex, float4(IN.uv0, 0, 0));
    if (pre.r < 0.5) return 0;
    const float4 alb = tex2Dlod(albTex, float4(IN.uv1, 0, 0));
    const float4 nr = tex2Dlod(nrmTex, float4(IN.uv2, 0, 0));
    const float3 n = decodeNormalOct(nr.xy);
    const float3 light = tex2Dlod(lightTex, float4(IN.uv3, 0, 0)).rgb;
    const float matAo = matAoTexTex.Load(int3(IN.hpos.xy, 0)).r;
    const float ao = tiltAo(saturate(tex2Dlod(aoTex, float4(IN.uv1, 0, 0)).r), n, decodeNormalOct(pre.ba), -normalize(IN.wsEyeRay)) * matAo;
    if (dnDbg.x == 1) return float4(alb.rgb, 1);
    if (dnDbg.x == 2) return float4(n * 0.5 + 0.5, 1);
    if (dnDbg.x == 3) return float4(nr.zzz, 1);
    if (dnDbg.x == 4) return float4(matAo.xxx, 1);
    if (dnDbg.x == 5) return float4(light, 1);
    if (dnDbg.x == 6) return float4(ao.xxx, 1);
    return float4(alb.rgb / PI * (light + evalSHIrradiance(getColorSH9(ambientSH9), n) * ao), 1);
}
#endif
