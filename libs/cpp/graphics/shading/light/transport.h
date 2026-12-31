#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"

#include "media.h"
#include "sources.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_march_most_samples = 256, shading_march_most_octaves = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(light) shading_medium_march {
    uint32_t samples PARAMETER(parameter_unit_one, 1, shading_march_most_samples, "Steps along a ray. Fewer add noise that averages out over frames") USUAL(8, 128);
    uint32_t octaves PARAMETER(parameter_unit_one, 0, shading_march_most_octaves, "Stages over which scattered light spreads. 0 keeps single scattering alone") USUAL(2, 5);
    float growth PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Exponent of distance over steps. 1 keeps steps even, 2 lengthens each by the same amount") USUAL(1.0F, 3.0F);
    float cutoff PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Transmittance below which a ray stops") USUAL(0.0F, 0.01F);
} shading_medium_march;

typedef struct SUBJECT(light) shading_distant_light {
    packed_float3 direction PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit direction toward the light");
    packed_float3 irradiance PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, INFINITY, "Light on a surface facing the source");
} shading_distant_light;

typedef struct SUBJECT(light) shading_dome_light {
    packed_float3 above PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Mean radiance of the upper hemisphere");
    packed_float3 below PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Mean radiance of the lower hemisphere");
} shading_dome_light;

static_assert(sizeof(shading_medium_march) == 16U && alignof(shading_medium_march) == 4U);
static_assert(sizeof(shading_distant_light) == 24U && sizeof(shading_dome_light) == 24U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ray_interval {
    float first;
    float last;

    auto length() const -> float { return last > first ? last - first : 0.0F; }
};

struct Ray_path {
    Ray_interval near;
    Ray_interval far{0.0F, 0.0F};
    float focus = 0.0F;

    auto length() const -> float { return near.length() + far.length(); }

    auto at(const float travelled) const -> float { return travelled < near.length() || far.length() == 0.0F ? near.first + travelled : far.first + (travelled - near.length()); }
};

template <int N = 3>
struct Segment {
    float first = 0.0F;
    float width = 1.0F;
    float place = 0.0F;
    metal::vec<float, N> before = metal::vec<float, N>(0.0F);
    metal::vec<float, N> depth = metal::vec<float, N>(0.0F);
    float draw = 0.0F;
    metal::vec<float, N> integral MEANING("Transmittance integrated over the width, in meters") = metal::vec<float, N>(1.0F);

    auto attenuated(const metal::vec<float, N> rate, const metal::vec<float, N> incident = metal::vec<float, N>(0.0F)) const -> metal::vec<float, N> {
        return width * metal::exp(-rate * (before + incident)) * exprel(-rate * depth);
    }

    auto within(const float share) const -> Segment {
        const float at = metal::fma(share, width, first);
        const auto entered = metal::fma(depth, share, before);
        return {.first = at, .place = at, .before = entered, .draw = draw, .integral = metal::exp(-entered)};
    }
};

template <int N = 3>
struct Transported {
    metal::vec<float, N> radiance;
    metal::vec<float, N> transmission;
    float2 moments;

    static auto clear() -> Transported { return {metal::vec<float, N>(0.0F), metal::vec<float, N>(1.0F), float2(0.0F)}; }

    auto then(const Transported next) const -> Transported { return {radiance + transmission * next.radiance, transmission * next.transmission, moments + channel_mean(transmission) * next.moments}; }

    auto over(const metal::vec<float, N> background) const -> metal::vec<float, N> { return radiance + transmission * background; }

    auto opacity() const -> float { return channel_mean(1.0F - transmission); }

    auto distance() const -> float2 { return safe_div(moments, float2(opacity()), float2(INFINITY)); }
};

template <int N = 3>
struct Optical_depths {
    metal::vec<float, N> toward;
    metal::vec<float, N> beyond = metal::vec<float, N>(0.0F);
    float inclination = 1.0F;
    float visible = 1.0F;

    auto means() const -> float2 { return float2(channel_mean(toward), channel_mean(beyond)); }
};

template <int N, typename... Rest>
Optical_depths(metal::vec<float, N>, Rest...) -> Optical_depths<N>;

template <int N = 3>
struct Traversal {
    Transported<N> light = Transported<N>::clear();
    metal::vec<float, N> depth = metal::vec<float, N>(0.0F);

    template <typename Source>
    auto through(const Medium<N> medium, const float first, const float place, const float width, const float draw, const Source& source) const -> Traversal {
        const metal::vec<float, N> taken = medium.extinction() * width;
        const auto crossed = [&] {
            constexpr float shallowest = 0.05F;
            const metal::vec<float, N> passed = metal::exp(-taken);
            const metal::vec<float, N> average = exprel(-taken, passed);
            const Segment<N> segment{first, width, place, depth, taken, draw, width * light.transmission * average};
            const metal::vec<float, N> survived = average - passed;
            const auto moment = [&](const float order, const metal::vec<float, N> thick) {
                const metal::vec<float, N> shallow = taken * (1.0F / (order + 1.0F) - taken * (1.0F / (order + 2.0F) - 0.5F * taken / (order + 3.0F)));
                return channel_mean(light.transmission * metal::select(thick, shallow, taken < shallowest));
            };
            const float opacity = channel_mean(light.transmission * metal::select(1.0F - passed, taken * average, taken < 0.5F));
            const float2 inside = float2(moment(1.0F, survived), moment(2.0F, 2.0F * survived / metal::max(taken, FLT_MIN) - passed)) * float2(width, width * width);
            const float2 moments(metal::fma(first, opacity, inside.x), first * metal::fma(first, opacity, 2.0F * inside.x) + inside.y);
            const metal::vec<float, N> arriving = medium.emission * segment.integral + source(medium, segment);
            return Traversal{{light.radiance + arriving, light.transmission * passed, light.moments + moments}, depth + taken};
        };
        return metal::any(taken > 0.0F) || metal::any(medium.emission > 0.0F) ? crossed() : *this;
    }
};

template <int N = 3>
struct Diffusion {
    metal::vec<float, N> transport;
    metal::vec<float, N> albedo;
    metal::vec<float, N> decay;
    metal::vec<float, N> redirected;
};

template <int N = 3>
struct Slab {
    Diffusion<N> diffusion;
    metal::vec<float, N> front;
    metal::vec<float, N> back;
    metal::vec<float, N> above;
    metal::vec<float, N> below;
    float cosine;

    static constexpr constant float extrapolation = 2.0F / 3.0F;

    auto beam() const -> metal::vec<float, N> {
        const float nudge = metal::sqrt(FLT_EPSILON);
        const metal::vec<float, N> resonance = metal::fma(diffusion.decay * diffusion.decay, metal::vec<float, N>(cosine * cosine), -1.0F);
        const metal::vec<float, N> separation = metal::select(resonance, metal::vec<float, N>(nudge), metal::abs(resonance) < nudge);
        const metal::vec<float, N> leaving = (1.0F + extrapolation / cosine) * above + (1.0F - extrapolation / cosine) * metal::exp(-(front + back) / cosine) * below;
        return metal::max(3.0F * cosine * cosine * diffusion.albedo / separation * (metal::exp(-front / cosine) - leaving), 0.0F);
    }

    auto lit(const shading_dome_light dome) const -> metal::vec<float, N> { return float3(dome.above) * above + float3(dome.below) * below; }
};

struct Closest_approach {
    float before MEANING("Way from the place on a ray nearest a source to the start of a stretch of it");
    float squared MEANING("Square of the distance there");
    float angle MEANING("Angle the stretch spans, seen from the source");

    static auto of(const float3 source, const float spread, const Ray sight, const Segment<> segment) -> Closest_approach {
        const float3 offset = source - sight.origin;
        const float nearest = metal::dot(offset, sight.direction);
        const float squared = metal::length_squared(offset - nearest * sight.direction) + metal::max(spread, FLT_EPSILON);
        const float before = segment.first - nearest;
        return {before, squared, metal::precise::atan2(metal::sqrt(squared) * segment.width, metal::fma(before, before + segment.width, squared))};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERVALS]

static inline auto difference_of_squares(const float greater, const float lesser) -> float { return (greater - lesser) * (greater + lesser); }

static inline auto sphere_interval(const float outside, const float projection) -> Ray_interval {
    const auto [discriminant, reached] = quadratic_roots(float3(1.0F, projection, outside));
    return discriminant >= 0.0F ? Ray_interval{reached.x, reached.y} : Ray_interval{INFINITY, -INFINITY};
}

static inline auto sphere_interval(const float radius, const float projection, const float boundary) -> Ray_interval { return sphere_interval(difference_of_squares(radius, boundary), projection); }

static inline auto box_interval(const float3 origin, const float3 direction, const float3 lower, const float3 upper) -> Ray_interval {
    const float3 inverse = 1.0F / metal::select(direction, metal::copysign(float3(FLT_MIN), direction), metal::abs(direction) < FLT_MIN);
    const float3 near = (lower - origin) * inverse;
    const float3 far = (upper - origin) * inverse;
    const float3 entry = metal::min(near, far);
    const float3 exit = metal::max(near, far);
    return {metal::max(0.0F, metal::max3(entry.x, entry.y, entry.z)), metal::min3(exit.x, exit.y, exit.z)};
}

template <typename Depth>
[[gnu::always_inline]] static inline auto surface_distance(const shading_camera_view view, const Ray sight, const Depth depth, const uint2 pixel) -> float {
    const float along = view_depth(view.camera.lens, camera_space(view.camera, float4(sight.direction, 0.0F)));
    return metal::is_null_texture(depth) ? INFINITY : view.depth(float4(depth.read(pixel)).x) / along;
}

// --- [STEP_DISTRIBUTIONS]

static inline auto step_edge(const float share, const float growth, const float focus = 0.0F) -> float {
    const float away = share - focus;
    const float side = away < 0.0F ? focus : 1.0F - focus;
    const float ratio = safe_div(metal::abs(away), side);
    return focus + metal::copysign(side * (growth == 2.0F ? ratio * ratio : metal::powr(ratio, growth)), away);
}

// --- [PHASE_SCATTERING]

template <int N, typename Asymmetry>
static inline auto diffusion_of(const Medium<N> medium, const Asymmetry asymmetry) -> Diffusion<N> {
    const metal::vec<float, N> albedo = safe_div(medium.scattering, medium.extinction());
    const metal::vec<float, N> forward = metal::max(metal::vec<float, N>(asymmetry), 0.0F);
    const metal::vec<float, N> transport = metal::max(1.0F - albedo * forward, FLT_EPSILON);
    return {transport, albedo * (1.0F - forward) / transport, metal::sqrt(3.0F * (1.0F - albedo) / transport), 1.0F - forward};
}

template <int N>
[[gnu::always_inline]] static inline auto slab_of(const Diffusion<N> diffusion, const Optical_depths<N> depths) -> Slab<N> {
    return by_reference([&]() __attribute__((always_inline)) -> Slab<N> {
        constexpr float deepest = 1.0F / FLT_EPSILON;
        const float cosine = metal::max(depths.inclination, FLT_EPSILON);
        const metal::vec<float, N> front = metal::min(diffusion.transport * depths.toward * cosine, deepest);
        const metal::vec<float, N> back = metal::min(diffusion.transport * depths.beyond * cosine, deepest);
        const metal::vec<float, N> thickness = front + back;
        const metal::vec<float, N> k = diffusion.decay;
        const metal::vec<float, N> front_decay = metal::exp(-k * front);
        const metal::vec<float, N> back_decay = metal::exp(-k * back);
        const auto escaped = [&](const metal::vec<float, N> depth, const metal::vec<float, N> decay) {
            const metal::vec<float, N> squared = decay * decay;
            return depth * exprel(-2.0F * k * depth, squared) + 0.5F * Slab<N>::extrapolation * (1.0F + squared);
        };
        const metal::vec<float, N> round_trip = front_decay * front_decay * back_decay * back_decay;
        const metal::vec<float, N> norm = metal::fma(k * k, metal::vec<float, N>(Slab<N>::extrapolation * Slab<N>::extrapolation), 1.0F) * thickness * exprel(-2.0F * k * thickness, round_trip)
                                          + Slab<N>::extrapolation * (1.0F + round_trip);
        return {diffusion, front, back, front_decay * escaped(back, back_decay) / norm, back_decay * escaped(front, front_decay) / norm, cosine};
    });
}

template <int N>
static inline auto point_glow(const Diffusion<N> diffusion, const Optical_depths<N> depths) -> metal::vec<float, N> {
    const metal::vec<float, N> spread = 2.0F - diffusion.albedo;
    const metal::vec<float, N> k = metal::sqrt(3.0F * (1.0F - diffusion.albedo) / spread);
    const metal::vec<float, N> near = diffusion.transport * depths.toward;
    const metal::vec<float, N> remaining = diffusion.transport * depths.beyond + Slab<N>::extrapolation;
    const metal::vec<float, N> whole = near + remaining;
    const metal::vec<float, N> escaping = remaining * exprel(-2.0F * k * remaining) / (whole * exprel(-2.0F * k * whole));
    return 3.0F * diffusion.albedo / spread * near * metal::exp(-k * near) * escaping;
}

template <typename Phase, int N, typename Glow>
static inline auto scattered_toward(
    const Phase& phase, const Diffusion<N>& diffusion, const Optical_depths<N> depths, const float cosine, const uint octaves, const Glow& glow, const Segment<N> segment = Segment<N>{})
    -> metal::vec<float, N> {
    const auto lit = [&] {
        const auto carried = [&](const metal::vec<float, N> rate) { return segment.attenuated(rate, depths.toward); };
        const metal::vec<float, N> direct = segment.integral * metal::exp(-depths.toward);
        const metal::matrix<float, 3, N> once(direct, direct * phase(cosine), metal::vec<float, N>(1.0F));
        const Steps<shading_march_most_octaves> steps(octaves);
        const auto diffused = [&] {
            const metal::vec<float, N> asymmetry = metal::max(metal::vec<float, N>(phase.asymmetry()), 0.0F);
            const metal::vec<float, N> ratio = metal::powr(diffusion.transport, metal::vec<float, N>(1.0F / float(steps.count)));
            const metal::matrix<float, 3, N> spread = fold(steps, once, [&](const uint, const metal::matrix<float, 3, N> held) {
                const metal::vec<float, N> rate = held[2] * ratio;
                const metal::vec<float, N> passed = carried(rate);
                return metal::matrix<float, 3, N>(passed, held[1] + (passed - held[0]) * draine(cosine, metal::powr(asymmetry, 1.0F / rate), 0.0F), rate);
            });
            return spread[1] + isotropic_phase * diffusion.redirected * segment.attenuated(diffusion.transport) * glow();
        };
        return depths.visible * (steps.count > 0U ? diffused() : once[1]);
    };
    return depths.visible > 0.0F ? lit() : metal::vec<float, N>(0.0F);
}

// --- [LIGHTS]

template <typename Phase, typename Shadow>
[[gnu::always_inline]] static inline auto dome_scattering(const shading_dome_light dome, const float3 up, const Phase phase, const float3 origin, const float3 ray, const Shadow shadow) {
    return [=](const Medium<> medium, const Segment<> segment) {
        const bool shining = metal::any(medium.scattering * (float3(dome.above) + float3(dome.below)) > 0.0F);
        return shining ? medium.scattering * slab_of(diffusion_of(medium, phase.asymmetry()), shadow(origin + ray * segment.place, up, INFINITY)).lit(dome) * segment.integral : float3(0.0F);
    };
}

template <typename Phase, typename Shadow>
[[gnu::always_inline]] static inline auto in_scattering(const Light light, const Phase phase, const uint octaves, const Ray sight, const float2 random, const Shadow shadow) {
    return [=](const Medium<> medium, const Segment<> segment) {
        const float2 drawn = metal::fract(random + segment.draw);
        const auto arriving = [&](const float3 point, const Light_sample& found, const Segment<> across, const auto glow) {
            const auto lit = [&] {
                const Optical_depths<> depths = shadow(point, found.direction, found.distance);
                const auto diffusion = diffusion_of(medium, phase.asymmetry());
                return found.radiance / found.density
                       * scattered_toward(phase, diffusion, depths, metal::dot(sight.direction, found.direction), octaves, [&] { return glow(diffusion, depths); }, across);
            };
            return found.density > 0.0F && metal::any(found.radiance > 0.0F) ? medium.scattering * lit() : float3(0.0F);
        };
        const auto distant = [&] {
            const float3 point = sight.origin + sight.direction * segment.place;
            const float3 half_run = 0.5F * segment.width * sight.direction;
            const Light_sample found = light.sample(point, drawn, sight.origin + sight.direction * segment.first + half_run, half_run);
            return arriving(point, found, segment, [](const auto diffusion, const auto depths) { return slab_of(diffusion, depths).beam(); });
        };
        const auto local = [&] {
            const float across = metal::length_squared(float3(light.held.across));
            const float up = metal::length_squared(float3(light.held.up));
            const float breadth = light.flat() ? metal::sqrt(across * up) : light.held.shape == shading_light_shape_tube ? up : across;
            const auto closest = Closest_approach::of(float3(light.held.center), breadth, sight, segment);
            const float reach = metal::sqrt(closest.squared);
            const float mean_depth = channel_mean(segment.depth);
            const float survival = exprel(-mean_depth);
            const float draw = metal::fract(2.0F * segment.draw);
            const auto swept = [&] {
                const float2 turn = bearing(draw * closest.angle);
                return metal::fma(closest.before, closest.before, closest.squared) * turn.y / (reach * turn.x - closest.before * turn.y);
            };
            const float inside = metal::clamp(segment.draw < 0.5F ? swept()
                                              : mean_depth > 0.0F ? -segment.width * log1p(-draw * mean_depth * survival) / mean_depth
                                                                  : draw * segment.width,
                0.0F,
                segment.width);
            const float relative = inside / segment.width;
            const float along = closest.before + inside;
            const float density = 0.5F * (reach / (closest.angle * metal::fma(along, along, closest.squared)) + metal::exp(-mean_depth * relative) / (segment.width * survival));
            const float3 point = sight.origin + sight.direction * (segment.first + inside);
            return arriving(point, light.sample(point, drawn), segment.within(relative), [](const auto diffusion, const auto depths) { return point_glow(diffusion, depths); }) / density;
        };
        return metal::any(medium.scattering > 0.0F) ? (light.distant() ? distant() : local()) : float3(0.0F);
    };
}

// --- [RAY_MARCHING]

template <uint Most, typename State, typename Step, typename Path = Ray_path, typename... Continue>
[[gnu::always_inline]] static inline auto marched(
    const Path path, const Steps<Most> steps, const float growth, const float offset, const thread State& initial, const Step& step, const Continue&... continuing) -> State {
    struct Reached {
        State held;
        float edge;
    };

    const float length = path.length();
    const auto taken = [&](const uint index, const Reached& at) __attribute__((always_inline)) {
        const float next = length * step_edge(float(index + 1U) / float(steps.count), growth, path.focus);
        const float width = next - at.edge;
        return Reached{step(index, at.held, path.at(at.edge), path.at(metal::fma(width, offset, at.edge)), width), next};
    };
    return fold(length > 0.0F ? steps : Steps<Most>(0U), Reached{initial, 0.0F}, taken, [&](const Reached& at) { return (... && continuing(at.held)); }).held;
}

template <uint Most, typename Media>
static inline auto optical_depth(const Ray_path path, const Steps<Most> steps, const float growth, const float offset, const Media& media) {
    return marched(path, steps, growth, offset, decltype(media(0.0F, 0.0F).extinction())(0.0F), [&](const uint, const auto held, const float, const float place, const float width) {
        return held + media(place, width).extinction() * width;
    });
}

static inline auto reaching(const shading_medium_march march, const float3 transport) -> shading_medium_march {
    return {march.samples, march.octaves, march.growth, march.octaves > 0U ? metal::powr(march.cutoff, 1.0F / metal::min3(transport.x, transport.y, transport.z)) : march.cutoff};
}

static inline auto unfinished(const float cutoff) {
    return [=](const auto held) { return metal::any(held.light.transmission > cutoff); };
}

template <typename Media, typename Source, typename... Record>
static inline auto transported(const Ray_path path, const shading_medium_march march, const float2 draws, const Media& media, const Source& source, const Record&... record) {
    const auto advance = [&](const uint index, const auto held, const float first, const float place, const float width) {
        const auto passed = held.through(media(place, width), first, place, width, golden_sequence(index, draws.y), source);
        return (record(index, passed.light), ..., passed);
    };
    return marched(path, Steps<shading_march_most_samples>(march.samples), march.growth, draws.x, Traversal<decltype(media(0.0F, 0.0F))::lanes>{}, advance, unfinished(march.cutoff)).light;
}

template <uint Most, typename Field, typename Source>
static inline auto traced(const Field& field, const Ray view, const Ray_path path, const Steps<Most> steps, const shading_medium_march march, const float2 draws, const Source& source) {
    constexpr float least_stride = 0.6F;

    struct Traveller {
        Traversal<decltype(field.strode(float3(0.0F), 0.0F, 0.0F).medium)::lanes> held;
        float travelled;
    };

    const float length = path.length();
    const auto advance = [&](const uint index, const Traveller at) {
        const float place = path.at(at.travelled);
        const auto here = field.strode(view.origin + view.direction * place, place, channel_mean(at.held.depth));
        const auto lit = [&](const auto, const auto segment) { return source(here, segment); };
        const float owed = length * step_edge(float(index + 1U) / float(steps.count), march.growth) - at.travelled;
        const float width = metal::min(metal::max(here.stride * metal::mix(least_stride, 1.0F, golden_sequence(index, draws.x)), owed), length - at.travelled);
        return Traveller{at.held.through(here.medium, place, place, width, golden_sequence(index, draws.y), lit), at.travelled + width};
    };
    const auto continuing = [&, open = unfinished(march.cutoff)](const Traveller at) { return at.travelled < length && open(at.held); };
    return fold(length > 0.0F ? steps : Steps<Most>(0U), Traveller{}, advance, continuing).held.light;
}

// --- [FIELDS]

template <uint Most, typename Field>
[[gnu::always_inline]] static inline auto shadowing(const Field field, const Steps<Most> steps, const float growth, const float offset, const bool through) {
    return [=](const float3 point, const float3 toward, const float distance) {
        const auto depth = [&](const float3 heading, const float farthest) {
            return optical_depth(field.path(point, heading, farthest), steps, growth, offset, [&](const float place, const float width) { return field(point + heading * place, width); });
        };
        const auto near = depth(toward, distance);
        return Optical_depths{near, through ? depth(-toward, INFINITY) : decltype(near)(0.0F)};
    };
}

}

#endif
