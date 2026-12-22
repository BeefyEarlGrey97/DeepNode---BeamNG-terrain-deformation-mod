// DeepNode GPU ruts: the stock sun light pass, with two additions:
//  * the height atlas goes out in the alpha of the first light buffer (gpuCommon.h.hlsl), sky
//    included: the state block has no stencil test (gpuTiles.lua),
//  * on DeepNode's GPU ground the normal and roughness come from the ground's own maps
//    (gpuMatP.hlsl) instead of the G-buffer, which holds the plain surface there.
#include "shaders/common/lighting/advanced/farFrustumQuad.h.hlsl"
#include "shaders/common/lighting.hlsl"
#include "shaders/common/gbuffer.hlsl"
#include "gpuCommon.h.hlsl"
uniform_sampler2D(dnMap, 14);
uniform_sampler2D(dnPre, 6);
uniform_sampler2D(dnNrm, 7);
static int2 dnPx;
void dnDecode(in GBuffer2 g, in float4 pp, inout GBufferData d)
{
    decodeGBuffer(g, pp, d);
    if (dnPreTex.Load(int3(dnPx, 0)).r > 0.5) {
        const float4 n = dnNrmTex.Load(int3(dnPx, 0));
        d.normal = decodeNormalOct(n.xy);
        d.roughness = max(0.02, n.z);
        d.baseColor = 0.04;
        d.retro = 0;
    }
}
#define decodeGBuffer dnDecode
#define main dn_stock_main
#include "shaders/common/lighting/advanced/vectorLightP.hlsl"
#undef main
#undef decodeGBuffer

LightBufferOutput main(FarFrustumQuadConnectP IN)
{
    dnPx = (int2)IN.hpos.xy;
    LightBufferOutput o = (LightBufferOutput)0;
#ifdef BNG_USE_REVERSED_DEPTH_BUFFER
    const bool sky = tex2Dlod(prePassDepthBuffer, float4(IN.uv0, 0, 0)).r <= 0;
#else
    const bool sky = tex2Dlod(prePassDepthBuffer, float4(IN.uv0, 0, 0)).r >= 1;
#endif
    [branch] if (!sky) o = dn_stock_main(IN);
#ifdef BNG_LIGHTING_1_5
    uint w, h;
    dnPreTex.GetDimensions(w, h);
    const uint W = (uint)dnMapTex.Load(int3(1, DN_HEADROW, 0)).r;
    const uint S = (uint)dnMapTex.Load(int3(5, DN_HEADROW, 0)).r;
    const uint total = dnMapTex.Load(int3(0, DN_HEADROW, 0)).r == DN_MAGIC ? dnTotal(W, S) : 0;
    const uint i = dnIndexAt(dnPx, w, h, total);
    o.outA.a = 0;
    if (i < total) {
        uint v;
        if (i < DN_HEAD) v = (uint)dnMapTex.Load(int3(i, DN_HEADROW, 0)).r;
        else if (i < DN_HEAD + S * 64) {
            const uint q = i - DN_HEAD;
            v = (uint)dnMapTex.Load(int3(q % DN_ATLAS, DN_SQROW + q / DN_ATLAS, 0)).r;
        } else {
            uint q = i - DN_HEAD - S * 64;
            const uint x = q % W; q /= W;
            const uint y = q % W; q /= W;
            const uint part = q & 1, page = (q >> 1) & 1, slot = q >> 2;
            const float4 t = dnMapTex.Load(int3((slot & 7) * DN_STRIDE + x, (slot >> 3) * DN_STRIDE + y, 0));
            const uint c = (uint)t[page];
            v = part == 0 ? c & 2047 : (c >> 11) | ((uint)t[page + 2] << 3);
        }
        o.outA.a = f16tof32(DN_CODE0 + min(v, 2047u));
    }
#endif
    return o;
}
