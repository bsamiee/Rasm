#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"

#include "camera.h"
#include "textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_occlusion_most_slices = 32, shading_occlusion_most_steps = 256, shading_shadow_most_steps = 512 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) shading_visibility_occlusion {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Farthest surface that hides light") USUAL(0.1F, 3.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Depth given to a surface seen from one side") USUAL(0.05F, 1.0F);
    float power PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Exponent on the light that arrives. 1 is physical") USUAL(1.0F, 3.0F);
    uint32_t slices PARAMETER(parameter_unit_one, 1, shading_occlusion_most_slices, "Directions searched across the screen") USUAL(1, 8);
    uint32_t steps PARAMETER(parameter_unit_one, 1, shading_occlusion_most_steps, "Samples to each side of a direction") USUAL(4, 32);
    uint32_t seed SEED("Moves every sample. A frame index lets frames average");
    uint32_t frame;
} shading_visibility_occlusion;

typedef struct SUBJECT(light) shading_visibility_filter {
    float smoothing PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance over which neighbors share light. 0 ignores distance");
    float normal_power PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Sharpness of the limit at a change of direction") USUAL(2.0F, 64.0F);
    float stride PARAMETER(parameter_unit_drawing, 0.0F, 64.0F, "Points between samples, at least a pixel. 0 passes the input through") USUAL(1.0F, 4.0F);
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the picture, so a finer picture is smoothed alike") USUAL(0.25F, 1.0F);
} shading_visibility_filter;

typedef struct SUBJECT(light) shading_visibility_contact {
    float bias PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Depth behind a surface where its shadow starts");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Depth behind a surface where its shadow ends");
    float growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over the steps. 1 keeps them even") USUAL(1.0F, 3.0F);
    packed_float2 soft LANES("in", "out") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shares of that depth over which a shadow grows in and dies out. 0 gives a sharp edge");
    float clearance PARAMETER(parameter_unit_pixel, 0.0F, 64.0F, "Pixels around the surface where nothing casts a shadow on it") USUAL(0.0F, 2.0F);
    float fade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ray over which its shadow fades out at the far end");
    uint32_t steps PARAMETER(parameter_unit_one, 1, shading_shadow_most_steps, "Samples along the ray") USUAL(8, 64);
} shading_visibility_contact;

static_assert(sizeof(shading_visibility_occlusion) == 28U && alignof(shading_visibility_occlusion) == 4U);
static_assert(__builtin_offsetof(shading_visibility_occlusion, radius) == 0U && __builtin_offsetof(shading_visibility_occlusion, slices) == 12U);
static_assert(sizeof(shading_visibility_filter) == 16U && alignof(shading_visibility_filter) == 4U);
static_assert(sizeof(shading_visibility_contact) == 32U && alignof(shading_visibility_contact) == 4U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Occlusion_texel {
    float occlusion;
    float3 normal;
};

struct Sky_view {
    float occlusion;
    float3 open;
    float3 bounced;
};

struct Sky_slice {
    uint hidden MEANING("Sectors of a half circle that surfaces hide, a bit each") = 0U;

    static auto inclination(const float2 normal) -> float { return metal::any(normal != 0.0F) ? metal::precise::atan2(normal.x, normal.y) : 0.0F; }

    static auto between(const float2 angles) -> Sky_slice {
        const uint2 bins = uint2(metal::clamp(metal::ceil(angles / sector + float(count - 1U) * 0.5F), 0.0F, float(count)));
        return {metal::insert_bits(0U, ~0U, metal::min(bins.x, bins.y), metal::absdiff(bins.x, bins.y))};
    }

    MEANING("Light its hidden sectors would give a face, what the whole half circle gives, then the open light across and ahead") auto flux(const float2 normal, const bool whole = true) const
        -> float4 {
        const float horizon = inclination(normal) - M_PI_2_F;
        const auto primitive = [&](const float at, const float2 turn) {
            return metal::dot(normal, float2(metal::fma(-turn.x, metal::copysign(1.0F, at) * turn.y, metal::abs(at)), metal::copysign(turn.y * turn.y, at)));
        };
        const auto span = [&](const float2 ends, const float2 first, const float2 last) {
            return float3(metal::max(primitive(ends.y, last) - primitive(ends.x, first), 0.0F), first.x - last.x, last.y - first.y);
        };

        struct Covered {
            uint mask;
            float3 flux;
        };

        const auto integrate = [&](const uint, const Covered held) {
            const uint first = metal::ctz(held.mask);
            const uint end = first + metal::ctz(~(held.mask >> first));
            const float2 ends = metal::fma(float2(uint2(first, end)), float2(sector), float2(horizon));
            return Covered{held.mask & (held.mask + (1U << first)), held.flux + span(ends, bearing(ends.x), bearing(ends.y))};
        };
        const float3 covered = fold(Steps<count / 2U>(), Covered{hidden, float3(0.0F)}, integrate, [](const Covered held) { return held.mask != 0U; }).flux;
        const auto all = [&] {
            const float2 first = bearing(horizon);
            return span(float2(horizon, horizon + M_PI_F), first, -first);
        };
        const float3 full = whole ? all() : float3(0.0F);
        return float4(covered.x, full.x, full.yz - covered.yz);
    }

private:
    static constexpr constant uint count = uint(sizeof(uint) * CHAR_BIT);
    static constexpr constant float sector = M_PI_F / float(count);
};

struct Blocker {
    float depth;
    float opacity;
};

struct Dark {};

struct Depth_shade {
    shading_camera_view view;
    metal::texture2d<float, metal::access::read> surfaces;
    float bias;

    auto operator()(const float3 point) const -> float {
        const auto compared = [&] {
            const Projected at = camera_pixel(view, float4(point, 1.0F));
            const auto sampled = [&] {
                const float2 foot = at.point - 0.5F;
                const int2 base = int2(metal::floor(foot));
                const int2 extent = int2(texture_extent(surfaces));
                const float2 phase = metal::fract(foot);
                const float2 rest = 1.0F - phase;
                const auto [nw, ne] = clamped_pair<2, 1>(surfaces, base);
                const auto [sw, se] = clamped_pair<2, 1>(surfaces, base, int2(0, 1));
                const bool2 in_x = int2(base.x, base.x + 1) >= 0 && int2(base.x, base.x + 1) < extent.x;
                const bool2 in_y = int2(base.y, base.y + 1) >= 0 && int2(base.y, base.y + 1) < extent.y;
                return metal::dot(float4(rest.x, phase.x, rest.x, phase.x) * float4(rest.yy, phase.yy),
                    float4(!(in_x.xyxy && in_y.xxyy) || at.depth <= float4(view.depth(nw.r), view.depth(ne.r), view.depth(sw.r), view.depth(se.r)) + bias));
            };
            return present(at.point) ? sampled() : 1.0F;
        };
        return metal::is_null_texture(surfaces) ? 1.0F : compared();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SURFACES]

static inline auto covered(const float4 position) -> bool { return position.w > 0.0F && present(position.xyz); }

// --- [AMBIENT_OCCLUSION]

template <typename Place, typename View, typename Radiance>
static inline auto sky_view(
    const Place& place, const uint2 extent, const uint2 position, const float3 normal, const float3 facing, const shading_visibility_occlusion parameters, const View& view, const Radiance radiance)
    -> Sky_view {
    struct Searched {
        uint hidden;
        float3 light;
    };

    struct Gathered {
        float2 flux;
        float3 open;
        float3 light;
    };

    const float4 center = place(int2(position));
    const auto shade = [&] {
        const auto sequence = sample_sequence(position, parameters.frame, parameters.seed, parameters.slices);
        const float2 pixel = sample_position(position);
        const auto ahead = [&](const float2 at) { return world_point(view, at, 1.0F); };
        const float3 anchor = ahead(pixel);
        const metal::float2x3 screen(ahead(pixel + float2(1.0F, 0.0F)) - anchor, ahead(pixel + float2(0.0F, 1.0F)) - anchor);
        const float3 origin = lifted(center.xyz, normal, 0.0F);
        const float diagonal = metal::length(float2(extent));
        const auto slice = [&](const uint index, const Gathered held) {
            const float angle = sequence(index).square.x;
            const float2 axis = bearing_pi(angle);
            const float3 across = safe_normalize(metal::cross(metal::cross(facing, screen * axis), facing));
            const float2 leaning(metal::dot(normal, across), metal::dot(normal, facing));
            const float upright = Sky_slice::inclination(leaning);
            const auto [dither, offset] = sequence(index, 1U).square;
            const auto march = [&, dither = dither, offset = offset](const float side, const Searched initial) {
                const float projected = metal::length(camera_pixel(view, float4(center.xyz + side * parameters.radius * across, 1.0F)).point - pixel);
                const float reach = metal::isfinite(projected) ? metal::clamp(projected, 1.0F, diagonal) : diagonal;
                const Steps<shading_occlusion_most_steps> steps(metal::ceil(metal::min(reach, float(parameters.steps))));
                const auto blocked = [&](const uint at, const Searched found, const float, const float distance, const float) {
                    const int2 texel = int2(metal::floor(pixel + side * distance * axis));
                    const float4 hit = place(texel);
                    const float3 delta = hit.xyz - origin;
                    const float x = metal::dot(delta, across);
                    const float z = metal::dot(delta, facing);
                    const bool solid = hit.w > golden_sequence(at, dither);
                    const bool front = metal::dot(delta, normal) > 0.0F && metal::length_squared(delta) < parameters.radius * parameters.radius;
                    const uint own = solid && front ? Sky_slice::between(metal::precise::atan2(float2(x), float2(z, z - parameters.thickness)) - upright).hidden & ~found.hidden : 0U;
                    const auto brought = [&]() -> float3 {
                        if constexpr (metal::is_same_v<Radiance, Dark>) {
                            return float3(0.0F);
                        } else {
                            return Sky_slice{own}.flux(leaning, false).x * radiance(texel, -delta);
                        }
                    };
                    return own != 0U ? Searched{found.hidden | own, found.light + brought()} : found;
                };
                return marched({{1.0F, 1.0F + reach}}, steps, float(steps.count) < reach ? 2.0F : 1.0F, offset, initial, blocked, [](const Searched found) { return found.hidden != ~0U; });
            };
            const Searched found = march(1.0F, march(-1.0F, Searched{0U, float3(0.0F)}));
            const float4 flux = Sky_slice{found.hidden}.flux(leaning);
            return Gathered{held.flux + flux.xy, held.open + flux.z * across + flux.w * facing, held.light + found.light};
        };
        const Gathered seen = fold(Steps<shading_occlusion_most_slices>(parameters.slices), Gathered{float2(0.0F), float3(0.0F), float3(0.0F)}, slice);
        const float open = metal::powr(metal::saturate(1.0F - safe_div(seen.flux.x, seen.flux.y)), parameters.power);
        return Sky_view{1.0F - open, safe_normalize(seen.open), seen.light * safe_div(1.0F, seen.flux.y)};
    };
    return covered(center) && metal::min3(parameters.radius, parameters.thickness, parameters.power) > 0.0F ? shade() : Sky_view{0.0F, normal, float3(0.0F)};
}

template <typename Place, typename Read>
static inline auto filtered_occlusion(const Place& place, const uint2 position, const shading_visibility_filter filter, const Read& read) -> float {
    const float4 center = place(int2(position));
    const Occlusion_texel original = read(position);
    const auto filtered = [&] {
        constexpr uint side = 5U;
        const float step = metal::max(filter.stride / filter.pixel, 1.0F);
        const float3 normal = safe_normalize(original.normal);
        const auto weighed = [&](const uint index, const float2 held) {
            const uint cell = 2U * index;
            const int2 offset = int2(cell % side, cell / side) - int(side / 2U);
            const int2 at = int2(position) + int2(metal::rint(step * float2(offset)));
            const float4 neighbor = place(at);
            const auto added = [&] {
                const Occlusion_texel texel = read(uint2(at));
                const float3 other = safe_normalize(texel.normal);
                const float spread = filter.smoothing > 0.0F ? gaussian_weight(metal::length_squared(neighbor.xyz - center.xyz), filter.smoothing) : 1.0F;
                const bool comparable = filter.normal_power > 0.0F && metal::any(normal != 0.0F) && metal::any(other != 0.0F);
                const float similar = comparable ? metal::powr(metal::saturate(metal::dot(other, normal)), filter.normal_power) : 1.0F;
                return held + float2(texel.occlusion, 1.0F) * (metal::saturate(neighbor.w) * gaussian_weight(metal::length_squared(float2(offset)), 1.0F) * spread * similar);
            };
            return covered(neighbor) ? added() : held;
        };
        const float2 total = fold(Steps<(side * side + 1U) / 2U>(), float2(0.0F), weighed);
        return safe_div(total.x, total.y, original.occlusion);
    };
    return !covered(center) ? 0.0F : filter.stride > 0.0F ? filtered() : original.occlusion;
}

// --- [SHADOWS]

template <typename Place, typename View>
[[gnu::always_inline]] static inline auto position_blocker(const Place& place, const View& view) {
    return [=](const uint2 at) {
        const float4 hit = place(int2(at));
        return covered(hit) ? Blocker{camera_pixel(view, float4(hit.xyz, 1.0F)).depth, metal::saturate(hit.w)} : Blocker{};
    };
}

template <uint Most = shading_shadow_most_steps, typename View, typename Read>
static inline auto contact_occlusion(
    const View& view, const uint2 extent, const uint2 origin, const shading_visibility_contact contact, const float offset, const float3 start, const float3 travel, const Read& read) -> float {
    struct Hit {
        uint2 texel;
        Blocker blocker;
        float opacity;
    };

    const auto march = [&](const uint, const Hit held, const float, const float fraction, const float) {
        const Projected ahead = camera_pixel(view, float4(metal::fma(travel, float3(fraction), start), 1.0F));
        const bool clear = metal::distance_squared(ahead.point, sample_position(origin)) >= contact.clearance * contact.clearance;
        const auto sampled = [&] {
            const uint2 texel = uint2(ahead.point);
            const Blocker blocker = metal::all(texel == held.texel) ? held.blocker : read(texel);
            const float bias = metal::max(contact.bias, FLT_EPSILON * metal::abs(ahead.depth));
            const float buried = (ahead.depth - blocker.depth - bias) / (contact.thickness - bias);
            const float2 within = metal::smoothstep(float2(0.0F), metal::max(float2(contact.soft), FLT_EPSILON), float2(buried, 1.0F - buried));
            const float faded = contact.fade > 0.0F ? metal::smoothstep(0.0F, contact.fade, 1.0F - fraction) : 1.0F;
            return Hit{texel, blocker, metal::max(held.opacity, blocker.opacity * within.x * within.y * faded)};
        };
        return clear && inside_extent(ahead.point, extent) ? sampled() : held;
    };
    return marched({{0.0F, float(contact.thickness > contact.bias)}}, Steps<Most>(contact.steps), contact.growth, offset, Hit{origin, {}, 0.0F}, march, [](const Hit held) {
        return held.opacity < 1.0F;
    }).opacity;
}

}

#endif
