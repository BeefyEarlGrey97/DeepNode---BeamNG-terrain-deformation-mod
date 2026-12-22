// DeepNode GPU ruts: adds the ground's diffuse light (gpuLitP.hlsl) to the scene. On its own
// because the light buffer can only be read before the scene colour is there to add to. The
// blending multiplies by the scene's alpha (DN_SHOWS less what decals cover) and sets it to 1.
#include "shaders/common/postFx/postFx.h.hlsl"
#include "shaders/common/hlsl.h"
#include "shaders/common/postFx/deepnode/gpuCommon.h.hlsl"
uniform_sampler2D(colTex, 0);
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
    const float4 c = colTexTex.Load(int3(IN.hpos.xy, 0));
    if (c.a < 0.5) discard;
    return float4(c.rgb / DN_SHOWS, 1);
}
#endif
