/**
 ******************************************************************************
 * Xenia : Xbox 360 Emulator Research Project                                 *
 ******************************************************************************
 * Copyright 2025 Ben Vanik. All rights reserved.                             *
 * Released under the BSD license - see LICENSE in the root for more details. *
 ******************************************************************************
 */

// Compute shader to downscale scaled resolve buffer data back to 1x resolution.
// Operates on 32x32 tiled data format used by Xbox 360.
// Each thread handles one output pixel (one 32x32 tile = 1024 threads).
//
// By default, picks the top-left pixel of each scale_x * scale_y block.
// When xe_downscale_half_pixel_offset is set, samples from (scale/2, scale/2)
// within each block to compensate for the half-pixel offset becoming a
// full-pixel offset at higher resolutions.

cbuffer XeResolveDownscaleConstants : register(b0) {
  uint xe_downscale_scale_x;         // 1 to kMaxDrawResolutionScaleAlongAxis
  uint xe_downscale_scale_y;         // 1 to kMaxDrawResolutionScaleAlongAxis
  uint xe_downscale_pixel_size_log2; // 0=8bit, 1=16bit, 2=32bit, 3=64bit
  uint xe_downscale_tile_count;      // Number of 32x32 tiles to process
  // When non-zero, apply half-pixel offset correction by sampling from
  // (scale/2, scale/2) within each scaled block instead of (0, 0).
  // This compensates for the D3D9-style half-pixel offset used by Xbox 360
  // games, which at Nx resolution scaling shifts rendered content by
  // (N/2, N/2) host pixels.
  uint xe_downscale_half_pixel_offset;
  // Non-zero for 32bpp data of four 8-bit channels: along an even scale axis the 1x texel centre
  // lies between the two middle samples, so they are averaged per byte (exact where the guest
  // stretched a smaller source with linear filtering, as Black Ops' colour-grading LUT at 2x).
  uint xe_downscale_average_8bit_channels;
};

ByteAddressBuffer xe_resolve_source : register(t0);
RWByteAddressBuffer xe_resolve_dest : register(u0);

// Groupshared memory for coalescing sub-32-bit writes
// Max tile size at 1x is 32*32*8 bytes = 8KB for 64-bit pixels
// We only need this for 8-bit and 16-bit where we coalesce to 32-bit stores
groupshared uint gs_tile_data[32 * 32];

// Byte offset in the scaled resolve data of host sample (sample_x, sample_y) of the 1x pixel at
// byte_in_tile of tile tile_index (see the layout comment in main).
uint XeDownscaleSourceOffset(uint tile_index, uint byte_in_tile, uint sample_x, uint sample_y) {
  uint pixel_size_log2 = xe_downscale_pixel_size_log2;
  uint scale_xy = xe_downscale_scale_x * xe_downscale_scale_y;
  uint pixels_per_chunk = 16u >> pixel_size_log2;
  uint chunk_pixel = (byte_in_tile & 15u) >> pixel_size_log2;
  uint host_x = chunk_pixel * xe_downscale_scale_x + sample_x;
  uint host_index = (host_x / pixels_per_chunk) * (xe_downscale_scale_y * pixels_per_chunk) +
                    sample_y * pixels_per_chunk + (host_x % pixels_per_chunk);
  return tile_index * (32u * 32u << pixel_size_log2) * scale_xy +
         (byte_in_tile >> 4u) * 16u * scale_xy + (host_index << pixel_size_log2);
}

// Offset of 1x pixel (x, y) of a 32x32 block in a 32bpp tiled 4 KB tile (Xenos 2D tiling).
uint XeTiledOffset32bpp(uint x, uint y) {
  uint micro = ((x & 7u) + ((y & 0xEu) << 2u)) << 2u;
  uint offset = ((micro & ~0xFu) << 1u) + (micro & 0xFu) + ((y & 1u) << 4u);
  return ((offset & ~0x1FFu) << 3u) + ((y & 16u) << 7u) + ((offset & 0x1C0u) << 2u) +
         (((((y & 8u) >> 2u) + (x >> 3u)) & 3u) << 6u) + (offset & 0x3Fu);
}

float4 XeUnpack8888(uint v) {
  return float4(v & 0xFFu, (v >> 8u) & 0xFFu, (v >> 16u) & 0xFFu, v >> 24u);
}

// 2x host sample (i, j) of 1x pixel (x, y) of the tile, as 8-bit channels.
float4 XeSample2x(uint tile_index, uint x, uint y, uint i, uint j) {
  return XeUnpack8888(xe_resolve_source.Load(
      XeDownscaleSourceOffset(tile_index, XeTiledOffset32bpp(x, y), i, j)));
}

// The 1x value along x from host row j of pixel row y: the two samples lie a quarter texel
// either side of the centre, so they are averaged; at the block's first / last column the
// outer one may have wrapped, so the inner one and the next inner sample are extrapolated.
float4 XeReconstructX2x(uint tile_index, uint x, uint y, uint j) {
  float4 v;
  [branch] if (x == 0u) {
    v = 1.5f * XeSample2x(tile_index, 0u, y, 1u, j) - 0.5f * XeSample2x(tile_index, 1u, y, 0u, j);
  } else if (x == 31u) {
    v = 1.5f * XeSample2x(tile_index, 31u, y, 0u, j) -
        0.5f * XeSample2x(tile_index, 30u, y, 1u, j);
  } else {
    v = 0.5f * (XeSample2x(tile_index, x, y, 0u, j) + XeSample2x(tile_index, x, y, 1u, j));
  }
  return v;
}

// Thread group processes one 32x32 tile worth of output
[numthreads(32, 32, 1)]
void main(uint3 xe_group_id : SV_GroupID,
          uint3 xe_thread_id_in_group : SV_GroupThreadID,
          uint xe_group_thread_index : SV_GroupIndex) {
  uint tile_index = xe_group_id.x;

  // Early out if beyond tile count
  [branch] if (tile_index >= xe_downscale_tile_count) {
    return;
  }

  uint row = xe_thread_id_in_group.y;
  uint column = xe_thread_id_in_group.x;
  uint pixel_index = row * 32 + column;  // 0-1023

  uint pixel_size = 1u << xe_downscale_pixel_size_log2;
  uint tile_size_1x = 32 * 32 * pixel_size;
  uint scale_xy = xe_downscale_scale_x * xe_downscale_scale_y;
  uint tile_size_scaled = tile_size_1x * scale_xy;

  // Scaled resolve layout: every 16-byte chunk of the 1x tiled data (16 / pixel_size pixels of
  // one row) becomes a block of (16 / pixel_size * scale_x) x scale_y host pixels, stored as
  // 16-byte pieces ordered by piece column, then host row (measured on a 32bpp 3x resolve:
  // chunk pixel c's host pixels are at piece (c * 3 + i) / 4, row j, (c * 3 + i) % 4). The 1x
  // pixel is the sample at (scale / 2, scale / 2) of its block with the half-pixel correction
  // (the centre, where a stretched source lands on its texel), else at (0, 0).
  uint sample_x = 0u;
  uint sample_y = 0u;
  [branch] if (xe_downscale_half_pixel_offset != 0u && scale_xy > 1u) {
    sample_x = xe_downscale_scale_x >> 1u;
    sample_y = xe_downscale_scale_y >> 1u;
  }
  uint byte_in_tile = pixel_index * pixel_size;
  uint src_offset = XeDownscaleSourceOffset(tile_index, byte_in_tile, sample_x, sample_y);

  // Destination offset in 1x buffer
  uint dst_offset = tile_index * tile_size_1x +
                    pixel_index * pixel_size;

  // Copy pixel based on size
  [branch] switch (xe_downscale_pixel_size_log2) {
    case 0: {  // 8-bit - use groupshared to coalesce 4 bytes into 32-bit writes
      // Load the byte value
      uint byte_val = (xe_resolve_source.Load(src_offset & ~3u) >>
                       ((src_offset & 3u) * 8u)) & 0xFFu;

      // Each group of 4 threads packs into one uint
      uint pack_index = pixel_index >> 2;   // Which uint (0-255)
      uint byte_pos = pixel_index & 3u;     // Which byte in uint (0-3)

      // Pack byte into shared memory uint using atomics within group
      uint contribution = byte_val << (byte_pos * 8u);
      if (byte_pos == 0u) {
        gs_tile_data[pack_index] = contribution;
      }
      GroupMemoryBarrierWithGroupSync();
      if (byte_pos != 0u) {
        InterlockedOr(gs_tile_data[pack_index], contribution);
      }
      GroupMemoryBarrierWithGroupSync();

      // First thread of each 4 writes the packed uint
      if (byte_pos == 0u) {
        xe_resolve_dest.Store(tile_index * (32 * 32) + pack_index * 4,
                              gs_tile_data[pack_index]);
      }
      break;
    }
    case 1: {  // 16-bit - use groupshared to coalesce 2 shorts into 32-bit writes
      // Load the short value
      uint short_val = (xe_resolve_source.Load(src_offset & ~3u) >>
                        ((src_offset & 2u) * 8u)) & 0xFFFFu;

      // Each group of 2 threads packs into one uint
      uint pack_index = pixel_index >> 1;   // Which uint (0-511)
      uint short_pos = pixel_index & 1u;    // Which short in uint (0-1)

      // Pack short into shared memory
      uint contribution = short_val << (short_pos * 16u);
      if (short_pos == 0u) {
        gs_tile_data[pack_index] = contribution;
      }
      GroupMemoryBarrierWithGroupSync();
      if (short_pos != 0u) {
        InterlockedOr(gs_tile_data[pack_index], contribution);
      }
      GroupMemoryBarrierWithGroupSync();

      // First thread of each 2 writes the packed uint
      if (short_pos == 0u) {
        xe_resolve_dest.Store(tile_index * (32 * 32 * 2) + pack_index * 4,
                              gs_tile_data[pack_index]);
      }
      break;
    }
    case 2: {  // 32-bit - direct copy, or the average of the middle samples of 8-bit channels
      [branch] if (xe_downscale_average_8bit_channels != 0u && xe_downscale_scale_x == 2u &&
                   xe_downscale_scale_y == 2u) {
        // 2x along both axes: reconstruct the 1x texel centre of each pixel (row, column) of the
        // block. Rows at the 8-row band edges (where a 3D texture drawn as 2D, as Black Ops'
        // colour-grading LUT, puts unrelated rows next to each other and the 2x samples blend
        // them) are extrapolated from the inner samples instead of averaged across the edge;
        // both are exact where the guest stretched a smaller source with linear filtering.
        uint x = column;
        uint y = row;
        float4 v;
        [branch] if ((y & 7u) == 0u) {
          v = 1.5f * XeReconstructX2x(tile_index, x, y, 1u) -
              0.5f * XeReconstructX2x(tile_index, x, y + 1u, 0u);
        } else if ((y & 7u) == 7u) {
          v = 1.5f * XeReconstructX2x(tile_index, x, y, 0u) -
              0.5f * XeReconstructX2x(tile_index, x, y - 1u, 1u);
        } else {
          v = 0.5f * (XeReconstructX2x(tile_index, x, y, 0u) +
                      XeReconstructX2x(tile_index, x, y, 1u));
        }
        uint4 b = uint4(clamp(round(v), 0.0f, 255.0f));
        xe_resolve_dest.Store(tile_index * 4096u + XeTiledOffset32bpp(x, y),
                              b.x | (b.y << 8u) | (b.z << 16u) | (b.w << 24u));
        break;
      }
      uint value = xe_resolve_source.Load(src_offset);
      uint even_x = (xe_downscale_scale_x & 1u) == 0u && sample_x != 0u ? 1u : 0u;
      uint even_y = (xe_downscale_scale_y & 1u) == 0u && sample_y != 0u ? 1u : 0u;
      [branch] if (xe_downscale_average_8bit_channels != 0u && (even_x | even_y) != 0u) {
        uint4 sum = uint4(0u, 0u, 0u, 0u);
        uint count = 0u;
        for (uint dy = 0u; dy <= even_y; ++dy) {
          for (uint dx = 0u; dx <= even_x; ++dx) {
            uint v = xe_resolve_source.Load(XeDownscaleSourceOffset(
                tile_index, byte_in_tile, sample_x - dx, sample_y - dy));
            sum += uint4(v & 0xFFu, (v >> 8u) & 0xFFu, (v >> 16u) & 0xFFu, v >> 24u);
            ++count;
          }
        }
        sum = (sum + (count >> 1u)) / count;
        value = sum.x | (sum.y << 8u) | (sum.z << 16u) | (sum.w << 24u);
      }
      xe_resolve_dest.Store(dst_offset, value);
      break;
    }
    case 3: {  // 64-bit - direct copy
      xe_resolve_dest.Store2(dst_offset, xe_resolve_source.Load2(src_offset));
      break;
    }
  }
}
