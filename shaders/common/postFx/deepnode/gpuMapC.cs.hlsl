// DeepNode GPU ruts: height atlas #deepnode_gpuMap (layout: gpuCommon.h.hlsl). Compute pass in
// place (its named target keeps its content between frames), every frame: last frame's values
// move to g / a, then this frame's changed 4 x 4 blocks from Lua go in.
//   heights: r = height above the tile's base (mm) x 2 + drawn cell, g = r a frame ago,
//            b = xy jitter (4 + 4 bits), a = b a frame ago
//   squares: r = layer index; header: r = value
#define PFX_COMPUTE 1
#include "shaders/common/postFx/postFx.h.hlsl"
#include "shaders/common/hlsl.h"
#include "gpuCommon.h.hlsl"
// 128 blocks a frame (gpuTiles.lua MAX_BLOCKS): dnI = ids (4 per constant), dnA / dnB = the 16
// values of a block, two 15 bit values packed into each float. Only float4 constants reach a
// post effect (matrices and arrays arrive as 0).
#define DN_ID4(M) M(0) M(1) M(2) M(3) M(4) M(5) M(6) M(7) M(8) M(9) M(10) M(11) M(12) M(13) M(14) M(15) M(16) M(17) M(18) M(19) M(20) M(21) M(22) M(23) M(24) M(25) M(26) M(27) M(28) M(29) M(30) M(31)
#define DN_BLK(M) M(0,0,x) M(1,0,y) M(2,0,z) M(3,0,w) M(4,1,x) M(5,1,y) M(6,1,z) M(7,1,w) \
 M(8,2,x) M(9,2,y) M(10,2,z) M(11,2,w) M(12,3,x) M(13,3,y) M(14,3,z) M(15,3,w) \
 M(16,4,x) M(17,4,y) M(18,4,z) M(19,4,w) M(20,5,x) M(21,5,y) M(22,5,z) M(23,5,w) \
 M(24,6,x) M(25,6,y) M(26,6,z) M(27,6,w) M(28,7,x) M(29,7,y) M(30,7,z) M(31,7,w) \
 M(32,8,x) M(33,8,y) M(34,8,z) M(35,8,w) M(36,9,x) M(37,9,y) M(38,9,z) M(39,9,w) \
 M(40,10,x) M(41,10,y) M(42,10,z) M(43,10,w) M(44,11,x) M(45,11,y) M(46,11,z) M(47,11,w) \
 M(48,12,x) M(49,12,y) M(50,12,z) M(51,12,w) M(52,13,x) M(53,13,y) M(54,13,z) M(55,13,w) \
 M(56,14,x) M(57,14,y) M(58,14,z) M(59,14,w) M(60,15,x) M(61,15,y) M(62,15,z) M(63,15,w) \
 M(64,16,x) M(65,16,y) M(66,16,z) M(67,16,w) M(68,17,x) M(69,17,y) M(70,17,z) M(71,17,w) \
 M(72,18,x) M(73,18,y) M(74,18,z) M(75,18,w) M(76,19,x) M(77,19,y) M(78,19,z) M(79,19,w) \
 M(80,20,x) M(81,20,y) M(82,20,z) M(83,20,w) M(84,21,x) M(85,21,y) M(86,21,z) M(87,21,w) \
 M(88,22,x) M(89,22,y) M(90,22,z) M(91,22,w) M(92,23,x) M(93,23,y) M(94,23,z) M(95,23,w) \
 M(96,24,x) M(97,24,y) M(98,24,z) M(99,24,w) M(100,25,x) M(101,25,y) M(102,25,z) M(103,25,w) \
 M(104,26,x) M(105,26,y) M(106,26,z) M(107,26,w) M(108,27,x) M(109,27,y) M(110,27,z) M(111,27,w) \
 M(112,28,x) M(113,28,y) M(114,28,z) M(115,28,w) M(116,29,x) M(117,29,y) M(118,29,z) M(119,29,w) \
 M(120,30,x) M(121,30,y) M(122,30,z) M(123,30,w) M(124,31,x) M(125,31,y) M(126,31,z) M(127,31,w)

cbuffer perDraw : register(b0)
{
    uniform float3 eyePosWorld;
    uniform float accumTime;
    POSTFX_UNIFORMS
    uniform float4 dnCtl;     // blocks this frame, clear (> 0.5)
    uniform float4 dnH0, dnH1, dnH2, dnH3, dnH4, dnH5, dnH6, dnH7; // header
#define DN_DECL_I(i) uniform float4 dnI##i;
    DN_ID4(DN_DECL_I)
#define DN_DECL_B(i, q, c) uniform float4 dnA##i; uniform float4 dnB##i;
    DN_BLK(DN_DECL_B)
};
#include "shaders/common/postFx/postFx.hlsl"
#include "shaders/common/postFx/postFxCompute.h.hlsl"

// value e of a block; packed by gpuTiles.lua pack(): 30 bits as sign, exponent 64..127, mantissa
float dnUnpack(float4 a, float4 b, uint2 e)
{
    const uint f = asuint((e.y < 2 ? a : b)[(e.y & 1) * 2 + (e.x >> 1)]);
    const uint u = ((f >> 31) << 29) | ((((f >> 23) & 255) - 64) << 23) | (f & 0x7FFFFF);
    return (e.x & 1) ? u & 32767 : u >> 15;
}

PFX_NUMTHREADS
void main(uint3 dispatchThreadID : SV_DispatchThreadID)
{
    uint2 sp;
    if (!postFxComputeThread(dispatchThreadID, sp)) return;
    if (accumTime < -1.0e9 || rtParams0.x < -1.0e9) return;
    if (dnCtl.y > 0.5) { pfxOut[sp] = 0; return; }
    if (sp.y == DN_HEADROW) {
        if (sp.x < DN_HEAD) {
            const float4 h[8] = { dnH0, dnH1, dnH2, dnH3, dnH4, dnH5, dnH6, dnH7 };
            pfxOut[sp] = float4(h[sp.x >> 2][sp.x & 3], 0, 0, 0);
        }
        return;
    }
    if (sp.y > DN_HEADROW) return;
    // block id: heights slot x 64 + block row x 8 + block column, squares 8192 + slot x 4 +
    // quarter, jitter 16384 + the height id
    float id, idJ = -2;
    uint2 e;
    const bool sq = sp.y >= DN_SQROW;
    if (sq) {
        const uint n = (sp.y - DN_SQROW) * DN_ATLAS + sp.x;
        id = 8192 + n / 16;
        e = uint2(n & 3, (n >> 2) & 3);
    } else {
        const uint2 s = sp / DN_STRIDE, t = sp % DN_STRIDE;
        id = (s.y * 8 + s.x) * 64 + (t.y >> 2) * 8 + (t.x >> 2);
        idJ = id + 16384;
        e = t & 3;
    }
    const int n = (int)dnCtl.x;
    bool hit = false, hitJ = false;
    float4 a = 0, b = 0, aJ = 0, bJ = 0;
#define DN_SET(i, q, c) if (i < n) { if (dnI##q.c == id) { a = dnA##i; b = dnB##i; hit = true; } else if (dnI##q.c == idJ) { aJ = dnA##i; bJ = dnB##i; hitJ = true; } }
    DN_BLK(DN_SET)
    const float4 old = pfxOut[sp];
    float4 res = sq ? old : float4(old.r, old.r, old.b, old.b);
    if (hit) res.r = dnUnpack(a, b, e);
    if (hitJ) res.b = dnUnpack(aJ, bJ, e);
    if (any(res != old)) pfxOut[sp] = res;
}
