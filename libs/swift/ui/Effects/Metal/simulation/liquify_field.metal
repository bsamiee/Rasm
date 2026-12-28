#include <metal_stdlib>

#include "graphics/imaging/warping/displacements.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void field_zero(metal::texture2d<float, metal::access::write> output [[texture(0)]], const uint2 gid [[thread_position_in_grid]]) { output.write(float4(0.0F), gid); }

[[kernel]] void field_copy(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(input.read(gid), gid);
}

[[kernel]] void field_liquify_render(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> held [[texture(1)]],
    metal::texture2d<float, metal::access::read> displacement [[texture(2)]],
    metal::texture2d<float, metal::access::sample> source [[texture(3)]],
    const device Brush_stroke* const strokes [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const auto mirrored = [&](const float2 point) {
        const auto fold = [&] { return float2(folded(metal_wrap_mode_code_mirror, point.x, extent.x, 0.0F).x, folded(metal_wrap_mode_code_mirror, point.y, extent.y, 0.0F).x); };
        return metal::all(point >= 0.5F) && metal::all(point <= extent - 0.5F) ? point : metal::clamp(fold(), 0.5F, extent - 0.5F);
    };
    const float2 p = shading::sample_position(gid);
    const auto origin = [&](const float2 at, const Brush_stroke stroke) __attribute__((always_inline)) {
        const auto warped = [&] {
            const float2 previous = displaced(at, stroke);
            return metal::all(metal::isfinite(previous)) ? mirrored(previous) : at;
        };
        return metal::all(metal::abs(at - float2(stroke.center)) < stroke.radius) ? warped() : at;
    };
    const float2 start = fold(Steps<liquify_most_strokes>(count), p, [&](const uint index, const float2 at) { return origin(at, strokes[count - 1U - index]); });
    const float2 history = metal::all(start == p) ? displacement.read(gid).xy : clamped_bilinear(displacement, start).xy;
    held.write(float4(start - p + history, 0.0F, 1.0F), gid);
    output.write(source.sample(linear, mirrored(start + history)), gid);
}
