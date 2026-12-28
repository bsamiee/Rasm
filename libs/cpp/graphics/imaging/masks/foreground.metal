#include "foreground.h"
#include "graphics/imaging/filters/guided.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [COVERAGE]

[[kernel]] void imaging_matte_certainty(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> matte [[texture(2)]],
    constant float& reach [[buffer(0)]]) {
    constexpr float width = 1.7320508F;
    constexpr float least = 1e-4F;
    const uint2 position = grid_position();
    const float2 cells = float2(texture_extent(output));
    const float2 uv = graphics::shading::sample_position(position) / cells;
    const float2 pixels = float2(texture_extent(picture));
    const float2 texels = float2(texture_extent(matte));
    const float covered = area_average(matte, uv * texels, metal::max(width * reach * texels / pixels, 1.0F)).r;
    const float certain = metal::smoothstep(0.8F, 0.98F, metal::abs(2.0F * covered - 1.0F));
    const float light = luminance(area_average(picture, uv * pixels, pixels / cells));
    output.write(float4(metal::isfinite(light) ? metal::max(certain, least) / (1.0F + light * light) : 0.0F, certain, 0.0F, 1.0F), position);
}

[[kernel]] void imaging_matte_coverage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float> matte [[texture(2)]],
    metal::texture2d<float> certainty [[texture(3)]],
    metal::texture2d_array<float> sums [[texture(4)]],
    metal::texture2d<float> before [[texture(5)]],
    metal::texture2d<float> motion [[texture(6)]],
    constant imaging_foreground& fit [[buffer(0)]],
    constant float& kept [[buffer(1)]]) {
    constexpr float strayed = 0.25F;
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 point = graphics::shading::sample_position(position);
    const float2 uv = point / extent;
    const float4 pixel = picture.read(position);
    const auto facing = [&](const float share) { return fit.behind != 0U ? 1.0F - share : share; };
    const float given = facing(metal::saturate(matte.sample(smooth, uv).r));
    const float certain = metal::is_null_texture(sums) || !present(pixel) ? 1.0F : certainty.sample(smooth, uv).g;
    const auto fitted = [&] {
        const graphics::imaging::Moments sum = graphics::imaging::Moments::scalar([&](const uint slice) { return sums.sample(smooth, uv, slice); });
        const imaging_guide_measure measure = imaging_guide_measure_light_and_color;
        const float3 step = fit.tolerance * sum.level.xyz / metal::max(sum.level.w, FLT_MIN);
        const float shown = facing((sum.line(metal::length_squared(step) + FLT_MIN) * float4(measure(pixel), 1.0F)).x);
        return 1.0F - linearstep(fit.subject, metal::max(fit.backdrop, fit.subject + FLT_EPSILON), 1.0F - shown);
    };
    const float now = certain < 1.0F ? metal::mix(fitted(), given, certain) : given;
    const auto steadied = [&] {
        const auto movement = graphics::shading::Motion_reader::over(motion, fit.motion, extent);
        const float elapsed = fit.motion.span < 0.0F ? -fit.motion.span : fit.interval;
        const graphics::shading::Motion moved = movement(point, -elapsed);
        const float2 place = point + moved.offset;
        const float held = before.sample(smooth, place / extent).r;
        const bool stays = graphics::shading::inside_extent(place, texture_extent(output)) && !movement.cut(point, -elapsed);
        return stays ? metal::mix(now, held, kept * moved.confidence * gaussian_weight((held - now) * (held - now), strayed)) : now;
    };
    output.write(float4(float3(metal::is_null_texture(before) ? now : steadied()), 1.0F), position);
}

// --- [COLORS]

[[kernel]] void imaging_foreground_estimate(metal::texture2d<float, metal::access::write> subject [[texture(0)]],
    metal::texture2d<float, metal::access::write> backdrop [[texture(1)]],
    metal::texture2d<float, metal::access::write> cutout [[texture(2)]],
    metal::texture2d<float> picture [[texture(3)]],
    metal::texture2d<float> matte [[texture(4)]],
    metal::texture2d<float> front [[texture(5)]],
    metal::texture2d<float> back [[texture(6)]],
    constant imaging_foreground& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 texel = 1.0F / float2(texture_extent(subject));
    const float2 uv = graphics::shading::sample_position(position) * texel;
    const float3 color = unpremultiply(picture.sample(smooth, uv)).rgb;
    const float alpha = metal::saturate(matte.sample(smooth, uv).r);
    const auto solved = [&] {
        const auto beside = [&](const float2 step) {
            const float2 at = uv + step * texel;
            const float weight = metal::fma(settings.edge_weight, metal::abs(matte.sample(smooth, at).r - alpha), settings.smoothness);
            return weight * metal::float2x4(float4(front.sample(smooth, at).rgb, 1.0F), back.sample(smooth, at));
        };
        const metal::float2x4 around = beside(float2(-1.0F, 0.0F)) + beside(float2(1.0F, 0.0F)) + beside(float2(0.0F, -1.0F)) + beside(float2(0.0F, 1.0F));
        const float weight = around[0].a;
        const float2 share(alpha, 1.0F - alpha);
        const metal::float2x3 mean(around[0].rgb / weight, around[1].rgb / weight);
        const float3 step = (color - mean * share) / (weight + metal::length_squared(share));
        return mean + metal::float2x3(share.x * step, share.y * step);
    };
    const metal::float2x3 found = metal::is_null_texture(front) ? metal::float2x3(color, color) : solved();
    const float3 least = metal::min(color, 0.0F);
    const float4 shown(metal::max(found[0], least), 1.0F);
    subject.write(shown, position);
    backdrop.write(float4(metal::max(found[1], least), 1.0F), position);
    write_bound(cutout, shown * alpha, position);
}

// --- [SCENE]

[[kernel]] void imaging_foreground_exchange(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> backdrop [[texture(1)]],
    metal::texture2d<float> cutout [[texture(2)]],
    metal::texture2d<float> scene [[texture(3)]]) {
    const uint2 position = grid_position();
    const float2 uv = graphics::shading::sample_position(position) / float2(texture_extent(output));
    const float3 change = scene.sample(smooth, uv).rgb - backdrop.sample(smooth, uv).rgb;
    output.write(float4((1.0F - cutout.sample(smooth, uv).a) * change, 1.0F), position);
}

[[kernel]] void imaging_foreground_compose(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> cutout [[texture(1)]],
    metal::texture2d<float> scene [[texture(2)]],
    metal::texture2d<float> exchanged [[texture(3)]],
    constant imaging_foreground& settings [[buffer(0)]],
    constant float& level [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 uv = graphics::shading::sample_position(position) / float2(texture_extent(output));
    const float4 front = cutout.sample(smooth, uv);
    const float4 laid = source_over(scene.sample(smooth, uv), front);
    const auto thrown = [&] { return trilinear(exchanged, uv * float2(texture_extent(exchanged)), level, shading_texture_wrap_clamp, shading_texture_wrap_clamp).rgb; };
    const float3 change = metal::is_null_texture(exchanged) ? float3(0.0F) : settings.spill * front.a * thrown();
    output.write(float4(metal::max(laid.rgb + change, metal::min(laid.rgb, 0.0F)), laid.a), position);
}
