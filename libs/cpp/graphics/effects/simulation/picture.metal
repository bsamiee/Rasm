#include "graphics/effects/environment/fire.h"
#include "graphics/effects/simulation/particles.h"
#include "graphics/effects/simulation/picture.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Streak {
    float2 from;
    float2 to;
    float radius;
    float share;

    static constexpr constant float edge = 1.5F;

    static auto of(const float2 from, const float2 to, const float radius) -> Streak {
        constexpr float widest = 0.5F * float(picture_widest_grain);
        constexpr float narrowest = 0.5F * edge;
        constexpr float edge_variance = edge * edge / 20.0F;
        const float drawn = metal::clamp(radius, narrowest, widest);
        const float held = metal::min(radius, widest);
        return {from, to, drawn, M_PI_F * held * held / (2.0F * drawn * metal::distance(from, to) + M_PI_F * (drawn * drawn + edge_variance))};
    }

    auto covered(const float2 pixel) const -> float { return share * metal::smoothstep(-0.5F * edge, 0.5F * edge, radius - metal::length(segment_offset(pixel, from, to))); }

    template <typename Mark>
    auto over(const float2 size, const Mark mark) const -> void {
        const float2 way = metal::abs(to - from);
        const bool upright = way.y > way.x;
        const auto ordered = [&](const float2 place) { return upright ? place.yx : place; };
        const float2 start = ordered(from);
        const float2 travel = ordered(to) - start;
        const float2 bounds = ordered(size);
        const float slope = safe_div(travel.y, travel.x);
        const float reach = radius + 0.5F * edge;
        const float beside = reach * metal::sqrt(1.0F + slope * slope);
        const float first = metal::floor(metal::max(metal::min(start.x, start.x + travel.x) - reach, 0.0F));
        const float last = metal::min(metal::max(start.x, start.x + travel.x) + reach, bounds.x);
        each(Steps<picture_longest_streak>(metal::ceil(last - first)), [&](const uint along) {
            const float place = first + float(along) + 0.5F;
            const float middle = start.y + slope * metal::clamp(place - start.x, metal::min(travel.x, 0.0F), metal::max(travel.x, 0.0F));
            const float lowest = metal::floor(metal::max(middle - beside, 0.0F));
            const float highest = metal::min(middle + beside, bounds.y);
            each(Steps<picture_widest_row>(metal::ceil(highest - lowest)), [&](const uint across) { mark(ordered(float2(place, lowest + float(across) + 0.5F))); });
        });
    }
};

struct Grain_light {
    Fire fire;
    Grid_field fluence;
    Grid_field depths;
    picture_grains look;

    auto sphere(const float cosine) const -> float {
        const float angle = metal::acos(metal::clamp(cosine, -1.0F, 1.0F));
        return 2.0F / 3.0F * M_1_PI_F * M_1_PI_F * (metal::sin(angle) + (M_PI_F - angle) * cosine);
    }

    auto operator()(const particle grain, const float3 point, const float3 toward) const -> float3 {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const bool smoky = !metal::is_null_texture(fluence);
        const float3 across = fire.across(point);
        const float3 share = safe_div(fire.extinction(), float3(shading::channel_mean(fire.extinction())));
        const float3 sunlit = smoky ? metal::exp(-share * depths.sample(bounded, across, metal::level(0.0F)).x) : float3(1.0F);
        const float3 flame = smoky ? shading::isotropic_phase * fluence.sample(bounded, across, metal::level(0.0F)).rgb : float3(0.0F);
        const float3 sun = sunlit * float3(fire.layer.sun.irradiance) * sphere(metal::dot(float3(fire.layer.sun.direction), -toward));
        const float3 sky = 0.5F * (float3(fire.layer.dome.above) + float3(fire.layer.dome.below));
        return look.emissivity * fire.glow(grain.temperature, fire_row_blackbody) + float3(look.albedo) * (sun + sky + flame);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void picture_grain_splat(device metal::atomic_float* const picture [[buffer(0)]],
    const device particle* const particles [[buffer(1)]],
    const device uint* const alive [[buffer(2)]],
    constant fire_layer& layer [[buffer(3)]],
    constant picture_grains& look [[buffer(4)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const metal_table_texture spectrum [[texture(2)]],
    const Grid_field fluence [[texture(3)]],
    const Grid_field depths [[texture(4)]]) {
    constexpr float densest = 1.0F - 0x1p-10F;
    constexpr float probe = 0x1p-10F;
    const particle grain = particles[alive[grid_index().x]];
    const float3 point = float3(layer.origin) + float3(grain.position);
    const float3 before = point - metal::min(look.shutter, grain.age) * float3(grain.velocity);
    const Projected now = camera_pixel(layer.view, float4(point, 1.0F));
    const Projected then = camera_pixel(layer.view, float4(before, 1.0F));
    const float3 aside = probe * now.depth * transform(layer.view.camera.view_to_world)[0].xyz;
    const float radius = 0.5F * grain.diameter / (probe * now.depth) * metal::distance(camera_pixel(layer.view, float4(point + aside, 1.0F)).point, now.point);
    const float2 size = extent_of(layer.view.camera.lens);
    const Streak streak = Streak::of(then.point, now.point, radius);
    const auto drawn = [&] {
        const Sight sight = Sight::through(layer.view, now.point);
        const Fire fire{layer, quantity, Grid_field(), spectrum};
        const metal_depth_coding coded = layer.view.depth;
        const float distance = metal::length(point - sight.origin);
        const float3 kept = metal::is_null_texture(quantity) ? float3(1.0F) : metal::exp(-fire.depth(sight.origin, sight.direction, distance, look.samples, 0.5F));
        const float3 light = kept * Grain_light{fire, fluence, depths, look}(grain, point, sight.direction);
        streak.over(size, [&](const float2 pixel) {
            const float covered = streak.covered(pixel);
            const uint2 at = uint2(pixel);
            const bool seen = covered > 0.0F && now.depth <= (metal::is_null_texture(depth) ? INFINITY : coded(depth.read(at).r));
            const float4 mark = -metal::log(1.0F - metal::min(covered, densest)) * float4(light, 1.0F);
            const uint first = 4U * (at.y * uint(size.x) + at.x);
            each(Steps<4U>(seen ? 4U : 0U), [&](const uint lane) { metal::atomic_fetch_add_explicit(picture + first + lane, mark[lane], metal::memory_order_relaxed); });
        });
    };
    now.depth > 0.0F && then.depth > 0.0F && present(now.point) && present(then.point) && present(streak.share) ? drawn() : void();
}

[[kernel]] void picture_compose(metal::texture2d<float, metal::access::write> target [[texture(0)]],
    const metal::texture2d<float> background [[texture(1)]],
    const metal::texture2d<float, metal::access::read> radiance [[texture(2)]],
    const metal::texture2d<float, metal::access::read> transmission [[texture(3)]],
    const metal::texture2d<float, metal::access::read> deflection [[texture(4)]],
    const device float4* const grains [[buffer(0)]],
    constant picture_layers& layers [[buffer(1)]]) {
    constexpr metal::sampler beyond(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 at = grid_position();
    const float2 pixel = shading::sample_position(at);
    const auto bent = [&] {
        const Sight sight = Sight::through(layers.view, pixel);
        const metal::float4x4 placed = transform(layers.view.camera.view_to_world);
        const float2 turn = deflection.read(at).xy;
        const Projected found = camera_pixel(layers.view, float4(sight.direction + turn.x * placed[0].xyz + turn.y * placed[1].xyz, 0.0F));
        return metal::select(pixel, found.point, present(found.point));
    };
    const float4 behind = metal::is_null_texture(background) ? float4(0.0F) : background.sample(beyond, metal::is_null_texture(deflection) ? pixel : bent(), metal::level(0.0F));
    const float3 passed = metal::is_null_texture(transmission) ? float3(1.0F) : transmission.read(at).rgb;
    const float3 lit = metal::is_null_texture(radiance) ? float3(0.0F) : radiance.read(at).rgb;
    const float4 marks = layers.grains != 0U ? grains[at.y * target.get_width() + at.x] : float4(0.0F);
    const float cleared = metal::exp(-marks.a);
    const float3 grained = safe_div(marks.rgb, float3(marks.a)) * (1.0F - cleared);
    const float veiled = shading::channel_mean(passed) * cleared;
    target.write(float4((behind.rgb * passed) * cleared + lit + grained, metal::mix(1.0F, behind.a, veiled)), at);
}
