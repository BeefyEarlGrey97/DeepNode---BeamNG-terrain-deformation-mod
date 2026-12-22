// DeepNode GPU ruts (gpuTiles.lua, tiles.gpu): shared data layout.
// Lua sends the heights of the tiles being dug to a small atlas (gpuMapC.cs.hlsl). The sun light
// pass (gpuSunP.hlsl) copies them into the alpha of the first light buffer, which no material
// reads with lighting 1.5: the only place of ours the ground's vertex shader can read
// (gpuSlot.hlsl, own material shader slot: no material textures there on BeamNG 0.41).
// Local lights add their highlights to that alpha afterwards (cluster_shade.cs.hlsl), so a pixel
// carries 11 bits as a half float between 16384 and 65504: steps of 16 and 32 swallow what a
// lamp adds. (The second buffer's alpha is no use: the same pass sets it to 0 near every lamp.)
#ifndef DN_GPU_COMMON_H_HLSL
#define DN_GPU_COMMON_H_HLSL

#define DN_SLOTS 96          // most tiles the atlas holds (gpuTiles.lua MAX_SLOTS)
#define DN_STRIDE 32         // atlas texels per slot side (a tile has at most 32 x 32 vertices)
#define DN_ATLAS 256         // atlas width (8 slots; 12 slot rows)
#define DN_SQROW 384         // first atlas row of the per-square layer index (64 per slot)
#define DN_HEADROW 408       // atlas row of the header
#define DN_HEAD 32           // header values
#define DN_MAGIC 1365.0
#define DN_MARK 96           // G-buffer mark: RT0 alpha (subsurface, 16 bit unorm) = (DN_MARK + layer) / 65535
// scene alpha of our ground before the engine's decal roads blend over it: each leaves
// (1 - its opacity) of it, so gpuAddP.hlsl knows how much of the ground still shows
#define DN_SHOWS 256.0
#define DN_CODE0 0x7400u     // smallest half-float bit pattern used (0x7400..0x7BFF: 16384..65504)

// header: 0 magic, 1 vertices per tile side, 2 cell size (0.2 mm), 3 squares per tile side,
// 4 xy jitter step (0.01 mm), 5 slots in use S, 8 + k roughness of layer k (1/2047), 20 + k mean material AO (1/2047)

uint dnTotal(uint W, uint S) { return DN_HEAD + S * 64 + S * 4 * W * W; }

// the values lie twice in the buffer: from its bottom row up and from its top row down
int2 dnCodePos(uint i, uint w, uint h, uint copy)
{
    const uint y = i / w;
    return int2(i - y * w, copy == 0 ? int(h) - 1 - int(y) : int(y));
}

// index stored at a pixel; >= total: none
uint dnIndexAt(int2 p, uint w, uint h, uint total)
{
    const uint i = uint(int(h) - 1 - p.y) * w + uint(p.x);
    return i < total ? i : uint(p.y) * w + uint(p.x);
}

// a vertex has two values per page (0 now, 1 a frame ago): c = 2 x height in mm + 1 if the cell
// is drawn (14 bits), j = xy offset (8 bits); part 0 = low 11 bits of c, part 1 = the rest
uint dnVertIndex(uint slot, uint page, uint part, uint i, uint j, uint W, uint S)
{
    return DN_HEAD + S * 64 + ((slot * 4 + page * 2 + part) * W + j) * W + i;
}
uint dnSqIndex(uint slot, uint sq) { return DN_HEAD + slot * 64 + sq; }
#endif
