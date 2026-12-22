// DeepNode GPU ruts: the ground tiles, drawn by the own material shader slot
// (ParallaxInteriorShaderData, see gpuTiles.lua). One flat grid mesh for every tile; the vertex
// shader takes the heights from the light buffer alpha (gpuSunP.hlsl):
//  * G-buffer pass: the scene slots hold the last frame's light buffers,
//  * colour pass: this frame's, with the heights of a frame ago beside the new ones, so both
//    passes draw the same surface.
// Which of t1 / t8 holds the first buffer changes from draw to draw (ground lit by a lamp has them
// the other way round): the one with the magic number is taken.
// The G-buffer pass marks the pixels (gpuPreP.hlsl); the colour pass draws the reflections only,
// gpuLitP.hlsl adds the textured ground's diffuse light. Other passes draw nothing.
#define SHADERGEN_CUSTOM_MATERIAL_CBUFFER
#define MFT_MATERIAL_LAYER_COUNT 1
#include "shaders/common/material/shadergen/shadergen.h.hlsl"
#if defined(MFT_Bindless)
    #include "shaders/common/material/shadergen/bindlessArena.h.hlsl"
#else
    cspPrimitiveBuffer_t getPrimData() { return cspPrimBuffer; }
#endif
MaterialUniforms getMaterialData() { return (MaterialUniforms)0; }
#include "shaders/common/material/shadergen/materialDrawId.h.hlsl"
#include "shaders/common/postFx/deepnode/gpuCommon.h.hlsl"

struct V2P {
    float4 pos : SV_POSITION;
    float3 n : TEXCOORD0;
    float3 ws : TEXCOORD1;
    nointerpolation float3 mat : TEXCOORD2; // layer index + 1, roughness, material AO
    nointerpolation uint2 id : TEXCOORD3;
};

#ifdef SHADER_STAGE_VS
#if defined(MFT_PrePassConditioner)
    #define DN_PAGE 0
#else
    #define DN_PAGE 1
#endif
static uint dnW_, dnH_;
static bool dnT8 = false;
uint dnRaw(int2 p) { return f32tof16(dnT8 ? lightInfoBuffer1.Load(int3(p, 0)).a : lightInfoBuffer.Load(int3(p, 0)).a); }
// stored value, -1: not there (no sun pass). Lamps only add: the lower copy is the right one.
int dnRead(uint i)
{
    const uint a = dnRaw(dnCodePos(i, dnW_, dnH_, 0));
    const uint b = dnRaw(dnCodePos(i, dnW_, dnH_, 1));
    const uint c = a >= DN_CODE0 && b >= DN_CODE0 ? min(a, b) : max(a, b);
    return c >= DN_CODE0 && c <= 0x7BFFu ? int(c - DN_CODE0) : -1;
}

V2P main(vertexIARAW vtxRaw_, svInstanceData instanceData, uint vertexID : SV_VertexID)
{
    V2P o = (V2P)0;
    o.id = getInstanceMeshId(instanceData);
    o.pos = float4(0, 0, -1, 1); // outside the frustum
#if defined(MFT_PrePassConditioner) || (defined(MFT_OutputFinalColor) && !defined(MFT_ForwardShading))
    const VertexIa v = getVertexIA(vtxRaw_, vertexID);
    lightInfoBuffer.GetDimensions(dnW_, dnH_);
    // uv: cell i + 32 j + 1024 W, corner + 4 slot + 512 square; negative: bounds helper
    if (v.texCoords.x < 0) return o;
    if (dnRead(0) != int(DN_MAGIC)) dnT8 = true;
    if (dnRead(0) != int(DN_MAGIC)) return o;
    const uint a = (uint)round(v.texCoords.x), b = (uint)round(v.texCoords.y);
    const uint ci = a & 31, cj = (a >> 5) & 31, W = a >> 10;
    const uint k = b & 3, slot = (b >> 2) & 127, sq = b >> 9;
    const uint S = (uint)max(dnRead(5), 0);
    if (dnRead(1) != int(W)) return o;
#define DN_LO(x, y) dnRead(dnVertIndex(slot, DN_PAGE, 0, x, y, W, S))
#define DN_HI(x, y) dnRead(dnVertIndex(slot, DN_PAGE, 1, x, y, W, S))
    const int cellCode = DN_LO(ci, cj);
    if (cellCode < 0 || (cellCode & 1) == 0) return o; // cell not drawn
    const uint i = ci + (k & 1), j = cj + (k >> 1);
    const float cell = dnRead(2) * 2e-4;
#define DN_H(x, y) (float((DN_LO(x, y) | ((DN_HI(x, y) & 7) << 11)) >> 1) * 1e-3)
    const float h = DN_H(i, j);
    const uint i0 = i > 0 ? i - 1 : i, i1 = min(i + 1, W - 1), j0 = j > 0 ? j - 1 : j, j1 = min(j + 1, W - 1);
    const float2 g = float2((DN_H(i1, j) - DN_H(i0, j)) / ((i1 - i0) * cell), (DN_H(i, j1) - DN_H(i, j0)) / ((j1 - j0) * cell));
    const int jit = max(DN_HI(i, j), 0) >> 3;
    // 4 bits each, 7 = none (gpuTiles.lua)
    const float2 d = (float2(jit & 15, jit >> 4) - 7.0) * (dnRead(4) * 1e-5);
    const float3 p = float3(float2(i, j) * cell + (jit > 0 ? d : 0), h);
    const uint L = (uint)max(dnRead(dnSqIndex(slot, sq)), 0);
    o.mat = float3(L + 1, dnRead(8 + L) / 2047.0, dnRead(20 + L) / 2047.0);
    const float4x4 inst = getInstanceTransform(o.id.x);
    const float4 lp = mul(getPrimData().localTrans, float4(p, 1));
    o.ws = mul(inst, lp).xyz;
    o.pos = mul(mul(worldToScreenPos0, subMatrixPosition(subMatrixPosition(inst, eyePosWorld), cameraRemainder)), lp);
    o.n = normalize(float3(-g, 1));
#endif
    return o;
}
#else
Fragout main(V2P i)
{
    Material m = (Material)0;
    m.roughness = i.mat.y;
    m.ambientOclussion = i.mat.z;
    m.opacity = 1;
    m.visibility = 1;
    m.normalsWS = normalize(i.n);
    m.geomNormalWS = m.normalsWS;
    m.clearCoat2ndNormalWS = m.normalsWS;
    m.specColor = 0.04;
    m.positionWS = i.ws;
    m.positionLastWS = i.ws;
    m.positionSS = mul(worldToScreenPos0, float4(i.ws - eyePosWorld, 1));
    m.vpos = i.pos;
    m.instanceId = i.id.x;
    m.lightIds = getInstanceLightIds(i.id.x);
    m.layerCount = 1;
    Fragout o = processMaterial(m);
#if defined(MFT_PrePassConditioner) && MFT_RTLighting1_5
    o.target0.a = (DN_MARK + i.mat.x) / 65535.0; // DeepNode ground of this layer (gpuPreP.hlsl)
#elif defined(MFT_OutputFinalColor) && !defined(MFT_ForwardShading)
    o.target0.a = DN_SHOWS;
#endif
    return o;
}
#endif
