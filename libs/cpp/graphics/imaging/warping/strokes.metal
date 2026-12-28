#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"
#include "maps.h"
#include "strokes.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_warp_strokes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> held [[texture(1)]],
    metal::texture2d<float, metal::access::read> frozen [[texture(2)]],
    const constant Warp_brushwork& brushwork [[buffer(0)]],
    const device Warp_stroke* const strokes [[buffer(1)]]) {
    struct Brushed {
        float2 at;
        float2 way;
        float kept;
    };

    const uint2 pixel = grid_position();
    const float2 extent(brushwork.width, brushwork.height);
    const float side = metal::min(extent.x, extent.y);
    const float2 share = shading::sample_position(pixel) / float2(texture_extent(output));
    const float2 start = share * extent;
    const auto free = [&](const float2 at) { return metal::is_null_texture(frozen) ? 1.0F : 1.0F - coverage_read(frozen, at / extent); };
    const Brushed brushed = fold(Steps<uint(warp_most_strokes)>(brushwork.count), Brushed{start, float2(0.0F), 1.0F}, [&](const uint index, const Brushed before) {
        const Warp_stroke stroke = strokes[brushwork.count - 1U - index];
        const float weight = warp_brush_weight(stroke, before.at, extent);
        const auto laid = [&] {
            const float bare = free(before.at);
            const float2 moved = before.kept * bare * warp_brushed(stroke, before.at, extent, weight);
            return Brushed{before.at + moved, before.way + moved, before.kept * (1.0F - bare * weight * metal::saturate(stroke.restored))};
        };
        return weight > 0.0F ? laid() : before;
    });
    const auto earlier = [&] { return clamped_bilinear(held, brushed.at / extent * float2(texture_extent(held))).xy; };
    const float kept = metal::is_null_texture(held) ? 0.0F : brushed.kept * brushwork.kept;
    const float2 way = brushed.way / side + (kept > 0.0F ? kept * earlier() : float2(0.0F));
    output.write(float4(way, 0.0F, 1.0F), pixel);
}
