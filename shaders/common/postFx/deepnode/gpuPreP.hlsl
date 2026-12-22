// DeepNode GPU ruts: finds the ground tiles' pixels (gpuSlot.hlsl) in the G-buffer before the
// lights run: #deepnode_gpuPre = layer index + 1 (0: not ours), depth (roughness where not ours),
// oct normal.
#include "shaders/common/postFx/postFx.h.hlsl"
#include "shaders/common/hlsl.h"
uniform_sampler2D(rt0Tex, 0);
#include "gpuCommon.h.hlsl"
uniform_sampler2D(depthTex, 1);
cbuffer perDraw : register(b0)
{
    uniform float3 eyePosWorld;
    uniform float accumTime;
    POSTFX_UNIFORMS
};
#include "shaders/common/postFx/postFx.hlsl"
#ifdef SHADER_STAGE_VS
PFXVertToPix main(PFXVert IN) { return processPostFxVert(IN); }
#else
float4 main(PFXVertToPix IN) : SV_Target
{
    if (accumTime < -1.0e9 || rtParams0.x < -1.0e9) discard;
    const float4 r0 = tex2Dlod(rt0Tex, float4(IN.uv0, 0, 0));
    const float k = round(r0.a * 65535.0) - DN_MARK;
    if (k < 1 || k > 12) return float4(0, r0.z, r0.xy);
    return float4(k, tex2Dlod(depthTex, float4(IN.uv1, 0, 0)).r, r0.xy);
}
#endif
