#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "strokes.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool warp_freezing [[function_constant(imaging_warp_constant_freezing)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Strokes {
    const device imaging_warp_stroke* rows;
    uint count;
    bool backward;
    float2 shape;

    auto operator[](const uint order) const -> imaging_warp_stroke { return rows[backward ? count - 1U - order : order]; }

    template <typename State, typename Place, typename Step>
    [[gnu::always_inline]] auto laid(const State start, const Place place, const Step step) const -> State {
        constexpr uint word = uint(sizeof(uint) * CHAR_BIT);
        const uint rank = metal::simd_prefix_exclusive_sum(1U);
        const uint width = metal::min(metal::simd_sum(1U), word);
        return fold(Steps<uint(imaging_warp_most_strokes)>((count + width - 1U) / width), start, [&](const uint round, const State held) __attribute__((always_inline)) {
            struct Cursor {
                State state;
                uint left;
            };

            const float2 low = metal::simd_min(place(held));
            const float2 high = metal::simd_max(place(held));
            const uint first = round * width;
            const bool mine = rank < width && first + rank < count;
            const imaging_warp_stroke stroke = (*this)[metal::min(first + rank, count - 1U)];
            const float2 middle = float2(stroke.center) * shape;
            const float2 around = 0.5F * metal::abs(float2(stroke.travel)) + stroke.radius;
            const float farthest = mine && backward ? metal::length(float2(imaging_warp_stroke_farthest(stroke))) : 0.0F;
            const auto touches = [&](const float slack) { return mine && metal::all(middle + around + slack >= low && middle - around - slack <= high); };
            const float slack = metal::simd_sum(touches(metal::simd_sum(farthest)) ? farthest : 0.0F);
            const uint near = metal::simd_or(touches(slack) ? 1U << rank : 0U);
            return fold(Steps<word>(metal::popcount(near)), Cursor{held, near}, [&](const uint, const Cursor at) __attribute__((always_inline)) {
                return Cursor{step((*this)[first + metal::ctz(at.left)], at.state), at.left & (at.left - 1U)};
            }).state;
        });
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_warp_strokes(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> earlier [[texture(1)]],
    metal::texture2d<float, metal::access::read> shield [[texture(2)]],
    const constant imaging_warp_brushwork& brushwork [[buffer(0)]],
    const device imaging_warp_stroke* const rows [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = brushwork.width > 0U ? float2(brushwork.width, brushwork.height) : float2(texture_extent(output));
    const float2 shape = extent / metal::min(extent.x, extent.y);
    const float2 start = graphics::shading::sample_position(pixel) / float2(texture_extent(output)) * shape;
    const Strokes strokes{rows, brushwork.count, !warp_freezing, shape};
    const auto still = [&](const float2 at) { return metal::is_null_texture(shield) ? 0.0F : coverage_read(shield, at / shape); };
    const auto frozen = [&] {
        const float held = strokes.laid(still(start), [&](const float) { return start; }, [&](const imaging_warp_stroke stroke, const float before) { return stroke.stilled(before, start, shape); });
        return float4(held, 0.0F, 0.0F, 1.0F);
    };
    const auto moved = [&] {
        const Warp_brushed brushed = strokes.laid(
            Warp_brushed{start, float2(0.0F), 1.0F},
            [](const Warp_brushed held) { return held.at; },
            [&](const imaging_warp_stroke stroke, const Warp_brushed held) { return stroke.undone(held, shape, 1.0F - still(held.at)); });
        const float kept = brushwork.kept * brushed.kept;
        const auto below = [&] {
            const Texture_filter even{shading_texture_filter_cubic, 2, shading_texture_wrap_clamp, shading_texture_wrap_clamp, false, catmull_rom_bend};
            return kept * sampled(earlier, brushed.at / shape * float2(texture_extent(earlier)), even).xy;
        };
        return float4(brushed.way + (kept > 0.0F && !metal::is_null_texture(earlier) ? below() : float2(0.0F)), 0.0F, 1.0F);
    };
    output.write(warp_freezing ? frozen() : moved(), pixel);
}
