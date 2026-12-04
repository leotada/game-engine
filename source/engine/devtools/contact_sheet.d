/// Pure-D RGBA8 image downscaling and 2×2 contact sheet PNG stitching.
module engine.devtools.contact_sheet;

import std.algorithm : max, min;
import std.file : mkdirRecurse;
import std.path : dirName;

import engine.assets.png : saveRgbaPng;

@safe:

/// Downscale (or resize) an RGBA8 pixel buffer (`srcW * srcH * 4` bytes, top-left origin)
/// to `(dstW, dstH)`. Uses area/box filtering for >=2x reductions when `bilinear` is true,
/// bilinear interpolation for smaller ratios, or nearest-neighbor when `bilinear` is false.
ubyte[] downscaleRgba(
    const(ubyte)[] src,
    uint srcW,
    uint srcH,
    uint dstW,
    uint dstH,
    bool bilinear = true
) pure {
    if (srcW == 0 || srcH == 0 || dstW == 0 || dstH == 0)
        return null;
    immutable size_t needSrc = cast(size_t) srcW * cast(size_t) srcH * 4;
    if (src.length < needSrc)
        return null;

    immutable size_t outSize = cast(size_t) dstW * cast(size_t) dstH * 4;
    auto dst = new ubyte[outSize];

    if (srcW == dstW && srcH == dstH) {
        dst[] = src[0 .. outSize];
        return dst;
    }

    if (!bilinear) {
        foreach (dy; 0 .. dstH) {
            immutable uint sy = cast(uint)((cast(ulong) dy * srcH) / dstH);
            foreach (dx; 0 .. dstW) {
                immutable uint sx = cast(uint)((cast(ulong) dx * srcW) / dstW);
                immutable size_t si = (cast(size_t) sy * srcW + sx) * 4;
                immutable size_t di = (cast(size_t) dy * dstW + dx) * 4;
                dst[di .. di + 4] = src[si .. si + 4];
            }
        }
        return dst;
    }

    // Area/box average for >=2x downscale on either axis to prevent shimmering/aliasing.
    if (srcW >= dstW * 2 || srcH >= dstH * 2) {
        immutable double scaleX = cast(double) srcW / cast(double) dstW;
        immutable double scaleY = cast(double) srcH / cast(double) dstH;

        foreach (dy; 0 .. dstH) {
            immutable uint sy0 = cast(uint)(dy * scaleY);
            uint sy1 = cast(uint)((dy + 1) * scaleY);
            if (sy1 <= sy0) sy1 = sy0 + 1;
            if (sy1 > srcH) sy1 = srcH;

            foreach (dx; 0 .. dstW) {
                immutable uint sx0 = cast(uint)(dx * scaleX);
                uint sx1 = cast(uint)((dx + 1) * scaleX);
                if (sx1 <= sx0) sx1 = sx0 + 1;
                if (sx1 > srcW) sx1 = srcW;

                uint rSum = 0, gSum = 0, bSum = 0, aSum = 0;
                uint count = 0;
                foreach (sy; sy0 .. sy1) {
                    immutable size_t rowBase = cast(size_t) sy * srcW;
                    foreach (sx; sx0 .. sx1) {
                        immutable size_t si = (rowBase + sx) * 4;
                        rSum += src[si];
                        gSum += src[si + 1];
                        bSum += src[si + 2];
                        aSum += src[si + 3];
                        count++;
                    }
                }

                immutable size_t di = (cast(size_t) dy * dstW + dx) * 4;
                if (count > 0) {
                    immutable uint half = count >> 1;
                    dst[di]     = cast(ubyte)((rSum + half) / count);
                    dst[di + 1] = cast(ubyte)((gSum + half) / count);
                    dst[di + 2] = cast(ubyte)((bSum + half) / count);
                    dst[di + 3] = cast(ubyte)((aSum + half) / count);
                }
            }
        }
        return dst;
    }

    // Bilinear interpolation for <2x resize.
    foreach (dy; 0 .. dstH) {
        immutable float fy = ((cast(float) dy + 0.5f) * srcH / dstH) - 0.5f;
        immutable float cy = max(0.0f, min(cast(float)(srcH - 1), fy));
        immutable uint y0 = cast(uint) cy;
        immutable uint y1 = min(y0 + 1, srcH - 1);
        immutable float wy = cy - cast(float) y0;
        immutable float iwy = 1.0f - wy;

        foreach (dx; 0 .. dstW) {
            immutable float fx = ((cast(float) dx + 0.5f) * srcW / dstW) - 0.5f;
            immutable float cx = max(0.0f, min(cast(float)(srcW - 1), fx));
            immutable uint x0 = cast(uint) cx;
            immutable uint x1 = min(x0 + 1, srcW - 1);
            immutable float wx = cx - cast(float) x0;
            immutable float iwx = 1.0f - wx;

            immutable size_t i00 = (cast(size_t) y0 * srcW + x0) * 4;
            immutable size_t i10 = (cast(size_t) y0 * srcW + x1) * 4;
            immutable size_t i01 = (cast(size_t) y1 * srcW + x0) * 4;
            immutable size_t i11 = (cast(size_t) y1 * srcW + x1) * 4;
            immutable size_t di = (cast(size_t) dy * dstW + dx) * 4;

            immutable float w00 = iwx * iwy;
            immutable float w10 = wx * iwy;
            immutable float w01 = iwx * wy;
            immutable float w11 = wx * wy;

            foreach (c; 0 .. 4) {
                immutable float val = src[i00 + c] * w00
                    + src[i10 + c] * w10
                    + src[i01 + c] * w01
                    + src[i11 + c] * w11;
                dst[di + c] = cast(ubyte) max(0, min(255, cast(int)(val + 0.5f)));
            }
        }
    }
    return dst;
}

/// Stitch up to 4 RGBA8 tiles of size `(tileW, tileH)` into a 2×2 grid
/// (`[0]=top-left, [1]=top-right, [2]=bottom-left, [3]=bottom-right`) with a 1px crosshair divider.
ubyte[] stitchGrid2x2(
    const(ubyte)[][4] tiles,
    uint tileW,
    uint tileH,
    ubyte[4] bgColor = [24, 24, 28, 255],
    ubyte[4] borderColor = [64, 68, 76, 255]
) pure {
    if (tileW == 0 || tileH == 0)
        return null;

    immutable uint outW = tileW * 2;
    immutable uint outH = tileH * 2;
    immutable size_t tileBytes = cast(size_t) tileW * cast(size_t) tileH * 4;
    immutable size_t rowBytes = cast(size_t) tileW * 4;
    auto outBuf = new ubyte[cast(size_t) outW * cast(size_t) outH * 4];

    // Fill background first so unused quadrants are clean.
    for (size_t i = 0; i < outBuf.length; i += 4) {
        outBuf[i .. i + 4] = bgColor[];
    }

    foreach (idx; 0 .. 4) {
        const(ubyte)[] tile = tiles[idx];
        if (tile.length < tileBytes)
            continue;
        immutable uint ox = (idx & 1) ? tileW : 0;
        immutable uint oy = (idx & 2) ? tileH : 0;
        foreach (y; 0 .. tileH) {
            immutable size_t srcOff = cast(size_t) y * rowBytes;
            immutable size_t dstOff = (cast(size_t)(oy + y) * outW + ox) * 4;
            outBuf[dstOff .. dstOff + rowBytes] = tile[srcOff .. srcOff + rowBytes];
        }
    }

    // 1px crosshair divider between quadrants.
    foreach (y; 0 .. outH) {
        immutable size_t off = (cast(size_t) y * outW + tileW) * 4;
        outBuf[off .. off + 4] = borderColor[];
    }
    foreach (x; 0 .. outW) {
        immutable size_t off = (cast(size_t) tileH * outW + x) * 4;
        outBuf[off .. off + 4] = borderColor[];
    }

    return outBuf;
}

/// Downscale `views` (1 view → full target size; 2..4 views → 2×2 grid of `targetW/2 × targetH/2` tiles)
/// and save as a PNG file via `engine.assets.png.saveRgbaPng`.
bool saveContactSheetPng(
    scope const(char)[] path,
    const(ubyte)[][] views,
    uint srcW,
    uint srcH,
    uint targetW,
    uint targetH,
    bool bilinear = true
) @trusted {
    if (path.length == 0 || views.length == 0 || srcW == 0 || srcH == 0 || targetW == 0 || targetH == 0)
        return false;

    immutable parent = dirName(path.idup);
    if (parent.length > 0 && parent != ".")
        mkdirRecurse(parent);

    if (views.length == 1) {
        auto scaled = downscaleRgba(views[0], srcW, srcH, targetW, targetH, bilinear);
        if (scaled.length == 0)
            return false;
        return saveRgbaPng(path, scaled, targetW, targetH);
    }

    immutable uint tileW = max(1u, targetW / 2);
    immutable uint tileH = max(1u, targetH / 2);
    const(ubyte)[][4] tiles;
    immutable size_t count = min(views.length, size_t(4));
    foreach (i; 0 .. count) {
        auto scaled = downscaleRgba(views[i], srcW, srcH, tileW, tileH, bilinear);
        if (scaled.length == 0)
            return false;
        tiles[i] = scaled;
    }
    auto grid = stitchGrid2x2(tiles, tileW, tileH);
    if (grid.length == 0)
        return false;
    return saveRgbaPng(path, grid, tileW * 2, tileH * 2);
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

@("contact_sheet: downscaleRgba nearest, box, and bilinear")
@safe unittest {
    // 4x4 image: top half red, bottom half blue
    auto src = new ubyte[4 * 4 * 4];
    foreach (y; 0 .. 4) {
        foreach (x; 0 .. 4) {
            immutable size_t i = (y * 4 + x) * 4;
            if (y < 2) {
                src[i .. i + 4] = [200, 20, 20, 255];
            } else {
                src[i .. i + 4] = [20, 20, 200, 255];
            }
        }
    }

    auto box = downscaleRgba(src, 4, 4, 2, 2, true);
    assert(box.length == 2 * 2 * 4);
    assert(box[0 .. 4] == [200, 20, 20, 255]);
    assert(box[8 .. 12] == [20, 20, 200, 255]);

    auto near = downscaleRgba(src, 4, 4, 2, 2, false);
    assert(near.length == 2 * 2 * 4);
    assert(near[0 .. 4] == [200, 20, 20, 255]);
    assert(near[8 .. 12] == [20, 20, 200, 255]);

    // 4x4 -> 3x3 exercises bilinear path (<2x ratio).
    auto bil = downscaleRgba(src, 4, 4, 3, 3, true);
    assert(bil.length == 3 * 3 * 4);
    // Middle row blends top red and bottom blue.
    immutable size_t mid = (1 * 3 + 1) * 4;
    assert(bil[mid] > 80 && bil[mid] < 140);
    assert(bil[mid + 2] > 80 && bil[mid + 2] < 140);
}

@("contact_sheet: stitchGrid2x2 and PNG roundtrip")
@safe unittest {
    import engine.graphics.texture : Texture;
    import std.file : exists, read, remove;

    ubyte[] makeSolid(uint w, uint h, ubyte[4] c) {
        auto buf = new ubyte[w * h * 4];
        for (size_t i = 0; i < buf.length; i += 4)
            buf[i .. i + 4] = c[];
        return buf;
    }

    immutable uint srcW = 16;
    immutable uint srcH = 16;
    const(ubyte)[][] views = [
        makeSolid(srcW, srcH, [255, 0, 0, 255]),
        makeSolid(srcW, srcH, [0, 255, 0, 255]),
        makeSolid(srcW, srcH, [0, 0, 255, 255]),
        makeSolid(srcW, srcH, [255, 255, 0, 255]),
    ];

    enum tmpPng = "/tmp/df_contact_sheet_test.png";
    scope (exit) {
        if (exists(tmpPng))
            () @trusted { remove(tmpPng); }();
    }

    assert(saveContactSheetPng(tmpPng, views, srcW, srcH, 768, 432));
    assert(exists(tmpPng));

    auto bytes = () @trusted { return cast(const(ubyte)[]) read(tmpPng); }();
    ubyte[] decoded;
    uint dw = 0, dh = 0;
    assert(Texture.decodeImageBytes(bytes, decoded, dw, dh));
    assert(dw == 768 && dh == 432);

    // Sample quadrant centers: TL red, TR green, BL blue, BR yellow.
    size_t pxOffset(uint x, uint y) { return (cast(size_t) y * dw + x) * 4; }
    assert(decoded[pxOffset(100, 100) .. pxOffset(100, 100) + 4] == [255, 0, 0, 255]);
    assert(decoded[pxOffset(500, 100) .. pxOffset(500, 100) + 4] == [0, 255, 0, 255]);
    assert(decoded[pxOffset(100, 300) .. pxOffset(100, 300) + 4] == [0, 0, 255, 255]);
    assert(decoded[pxOffset(500, 300) .. pxOffset(500, 300) + 4] == [255, 255, 0, 255]);
}
