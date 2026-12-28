#include "compositing.h"
#include "fire.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/simulation/domain.h"
#include "graphics/simulation/particles/system.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Streak {
    Projected from;
    Projected to;
    float radius;
    float share;

    static constexpr constant float edge = 1.5F;

    static auto of(const Projected from, const Projected to, const float radius) -> Streak {
        constexpr float widest = 0.5F * float(picture_widest_grain);
        constexpr float narrowest = 0.5F * edge;
        constexpr float edge_variance = edge * edge / 20.0F;
        const float drawn = metal::clamp(radius, narrowest, widest);
        const float held = metal::min(radius, widest);
        return {from, to, drawn, M_PI_F * held * held / (2.0F * drawn * metal::distance(from.point, to.point) + M_PI_F * (drawn * drawn + edge_variance))};
    }

    template <typename Shade, typename Mark>
    auto over(const float2 size, const uint strip, const Shade shade, const Mark mark) const -> void {
        const float2 way = metal::abs(to.point - from.point);
        const bool upright = way.y > way.x;
        const auto ordered = [&](const float2 place) { return upright ? place.yx : place; };
        const float2 start = ordered(from.point);
        const float2 travel = ordered(to.point) - start;
        const float2 bounds = ordered(size);
        const float slope = safe_div(travel.y, travel.x);
        const float reach = radius + 0.5F * edge;
        const float beside = reach * metal::sqrt(1.0F + slope * slope);
        const float first = metal::floor(metal::max(metal::min(start.x, start.x + travel.x) - reach, 0.0F)) + float(strip * picture_strip_columns);
        const float last = metal::min(metal::max(start.x, start.x + travel.x) + reach, bounds.x);
        const bool visible = from.depth > 0.0F && to.depth > 0.0F && present(from.point) && present(to.point) && present(share) && share > 0.0F;
        const Steps<picture_strip_columns> columns(visible ? metal::ceil(last - first) : 0.0F);
        const float3 light = columns.count > 0U ? shade() : float3(0.0F);
        each(columns, [&](const uint along) {
            const float place = first + float(along) + 0.5F;
            const float middle = start.y + slope * metal::clamp(place - start.x, metal::min(travel.x, 0.0F), metal::max(travel.x, 0.0F));
            const float lowest = metal::ceil(metal::max(middle - beside - 0.5F, 0.0F));
            const float highest = metal::min(middle + beside - 0.5F, bounds.y);
            each(Steps<picture_widest_row>(metal::ceil(highest - lowest)), [&](const uint across) {
                const float2 pixel(place, lowest + float(across) + 0.5F);
                const float phase = metal::saturate(safe_div(metal::dot(pixel - start, travel), metal::length_squared(travel), 1.0F));
                const float distance = metal::length((pixel - start) - phase * travel);
                mark(uint2(ordered(pixel)), light, phase, share * metal::smoothstep(-0.5F * edge, 0.5F * edge, radius - distance));
            });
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
    const device particle* const previous [[buffer(5)]],
    constant particle_path& path [[buffer(6)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(0)]],
    const Grid_field quantity [[texture(1)]],
    const metal_table_texture spectrum [[texture(2)]],
    const Grid_field fluence [[texture(3)]],
    const Grid_field depths [[texture(4)]]) {
    constexpr float densest = 1.0F - 0x1p-10F;
    constexpr float probe = 0x1p-10F;
    const uint2 work = grid_position();
    const uint index = alive[work.x];
    const particle grain = particles[index];
    const float3 point = float3(layer.origin) + float3(grain.position);
    const float shutter = metal::min(look.shutter, grain.age);
    const auto travelled = [&] {
        const particle prior = previous[index];
        const float3 displacement = float3(grain.position) - float3(prior.position);
        const float3 estimate = 0.5F * path.interval * (float3(grain.velocity) + float3(prior.velocity));
        const float3 period(path.period);
        const float3 step = displacement + period * metal::rint(safe_div(estimate - displacement, period));
        return metal::saturate(shutter / path.interval) * step + metal::max(shutter - path.interval, 0.0F) * float3(prior.velocity);
    };
    const float3 motion = shutter > 0.0F && path.interval > 0.0F ? travelled() : shutter * float3(grain.velocity);
    const auto camera = transform(layer.view.camera.view_to_world);
    const float3 relative = (float3(layer.origin) - camera[3].xyz) + float3(grain.position);
    const Projected now = camera_pixel(layer.view, float4(relative, 0.0F));
    const Projected then = camera_pixel(layer.view, float4(relative - motion, 0.0F));
    const float3 aside = probe * now.depth * camera[0].xyz;
    const float radius = 0.5F * grain.diameter / (probe * now.depth) * metal::distance(camera_pixel(layer.view, float4(relative + aside, 0.0F)).point, now.point);
    const float2 size = extent_of(layer.view.camera.lens);
    const Streak streak = Streak::of(then, now, radius);
    const auto shade = [&] {
        const Sight sight = Sight::through(layer.view, now.point);
        const Fire fire{layer, quantity, Grid_field(), spectrum};
        const float distance = metal::length(relative - (sight.origin - camera[3].xyz));
        const float3 kept = metal::is_null_texture(quantity) ? float3(1.0F) : metal::exp(-fire.depth(sight.origin, sight.direction, distance, look.samples, 0.5F));
        return kept * Grain_light{fire, fluence, depths, look}(grain, point, sight.direction);
    };
    const metal_depth_coding coded = layer.view.depth;
    streak.over(size, work.y, shade, [&](const uint2 at, const float3 light, const float phase, const float covered) {
        const auto visible = [&] {
            const float meters =
                layer.view.camera.lens.kind == metal_projection_code_orthographic ? metal::mix(then.depth, now.depth, phase) : 1.0F / metal::mix(1.0F / then.depth, 1.0F / now.depth, phase);
            return meters <= coded(depth.read(at).r);
        };
        const bool seen = covered > 0.0F && (metal::is_null_texture(depth) || visible());
        const float opacity = metal::min(covered, densest);
        const float4 mark = (opacity < FLT_EPSILON ? opacity : -metal::log(1.0F - opacity)) * float4(light, 1.0F);
        const uint first = 4U * (at.y * uint(size.x) + at.x);
        each(Steps<4U>(seen ? 4U : 0U), [&](const uint lane) { metal::atomic_fetch_add_explicit(picture + first + lane, mark[lane], metal::memory_order_relaxed); });
    });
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
    const float3 grained = marks.rgb * shading::survival_integral(marks.a, cleared);
    const float veiled = shading::channel_mean(passed) * cleared;
    target.write(float4((behind.rgb * passed) * cleared + lit + grained, metal::mix(1.0F, behind.a, veiled)), at);
}
