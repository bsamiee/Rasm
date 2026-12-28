#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "media.h"
#include "sources.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { metal_march_most_samples = 256, metal_march_most_octaves = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_march_parameters {
    uint32_t samples PARAMETER("1", 1, metal_march_most_samples, "Steps along a ray. Fewer add noise that averages out over frames") USUAL(8, 128);
    uint32_t octaves PARAMETER("1", 0, metal_march_most_octaves, "Stages over which scattered light spreads. 0 keeps single scattering alone") USUAL(2, 5);
    float growth PARAMETER("1", 0.125F, 8.0F, "Exponent of distance over steps. 1 keeps steps even, 2 lengthens each by the same amount") USUAL(1.0F, 3.0F);
    float cutoff PARAMETER("1", 0.0F, 1.0F, "Transmittance below which a ray stops") USUAL(0.0F, 0.01F);
} metal_march_parameters;

typedef struct metal_distant_light {
    packed_float3 direction MEANING("Unit direction toward the light");
    packed_float3 irradiance PARAMETER("W/m²", 0.0F, INFINITY, "Light on a surface facing the source");
} metal_distant_light;

typedef struct metal_local_light {
    packed_float3 position MEANING("Center in meters");
    float radius PARAMETER("m", 0.0F, INFINITY, "Size of the source, which bounds its glow") USUAL(0.005F, 0.5F);
    packed_float3 intensity PARAMETER("W/sr", 0.0F, INFINITY, "Light sent along the axis");
    float inner_cosine PARAMETER("1", -1.0F, 1.0F, "Cosine off the axis where the cone starts to fade");
    packed_float3 axis MEANING("Unit direction the light faces");
    float outer_cosine PARAMETER("1", -2.0F, 1.0F, "Cosine off the axis where the cone is dark. -2 shines all around");
} metal_local_light;

typedef struct metal_dome_light {
    packed_float3 above PARAMETER("W/(m² sr)", 0.0F, INFINITY, "Mean radiance of the upper hemisphere");
    packed_float3 below PARAMETER("W/(m² sr)", 0.0F, INFINITY, "Mean radiance of the lower hemisphere");
} metal_dome_light;

static_assert(sizeof(metal_march_parameters) == 16U && alignof(metal_march_parameters) == 4U);
static_assert(sizeof(metal_distant_light) == 24U && sizeof(metal_dome_light) == 24U);
static_assert(sizeof(metal_local_light) == 48U && __builtin_offsetof(metal_local_light, axis) == 32U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

template <int N>
static inline auto absorbed_moments(const metal::vec<float, N> depth, const metal::vec<float, N> transmission, const metal::vec<float, N> entering) -> float2 {
    constexpr float shallowest = 0.05F;
    const metal::vec<float, N> survived = exprel(-depth, transmission) - transmission;
    const auto moment = [&](const float order, const metal::vec<float, N> thick) {
        const metal::vec<float, N> shallow = depth * (1.0F / (order + 1.0F) - depth * (1.0F / (order + 2.0F) - 0.5F * depth / (order + 3.0F)));
        return channel_mean(entering * metal::select(thick, shallow, depth < shallowest));
    };
    return float2(moment(1.0F, survived), moment(2.0F, 2.0F * survived / metal::max(depth, FLT_MIN) - transmission));
}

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

    auto attenuated(const metal::vec<float, N> rate = metal::vec<float, N>(1.0F), const metal::vec<float, N> incident = metal::vec<float, N>(0.0F)) const -> metal::vec<float, N> {
        return width * metal::exp(-rate * (before + incident)) * exprel(-rate * depth);
    }

    auto within(const float share) const -> Segment {
        return {.first = metal::fma(share, width, first), .place = metal::fma(share, width, first), .before = metal::fma(depth, share, before), .draw = draw};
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
            const Segment<N> segment{first, width, place, depth, taken, draw};
            const metal::vec<float, N> passed = metal::exp(-taken);
            const float opacity = channel_mean(light.transmission * -expm1(-taken, passed));
            const float2 inside = absorbed_moments(taken, passed, light.transmission) * float2(width, width * width);
            const float2 moments(metal::fma(first, opacity, inside.x), first * metal::fma(first, opacity, 2.0F * inside.x) + inside.y);
            const metal::vec<float, N> arriving = medium.emission * segment.attenuated() + source(medium, segment);
            return Traversal{{light.radiance + arriving, light.transmission * passed, light.moments + moments}, depth + taken};
        };
        return metal::any(taken > 0.0F) || metal::any(medium.emission > 0.0F) ? crossed() : *this;
    }
};

struct Daylight {
    metal_distant_light sun;
    metal_dome_light dome;
    float3 up;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INTERVALS]

static inline auto difference_of_squares(const float greater, const float lesser) -> float { return (greater - lesser) * (greater + lesser); }

static inline auto sphere_interval(const float outside, const float projection) -> Ray_interval {
    const float discriminant = metal::fma(projection, projection, -outside);
    const float delta = metal::precise::sqrt(metal::max(0.0F, discriminant));
    const float farthest = -projection - metal::copysign(delta, projection);
    const float nearest = farthest == 0.0F ? 0.0F : outside / farthest;
    return discriminant >= 0.0F ? Ray_interval{metal::min(farthest, nearest), metal::max(farthest, nearest)} : Ray_interval{INFINITY, -INFINITY};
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
    const float along = camera_pixel(view.camera, float4(sight.direction, 0.0F)).depth;
    return metal::is_null_texture(depth) ? INFINITY : view.depth(float4(depth.read(pixel)).x) / along;
}

// --- [STEP_DISTRIBUTIONS]

static inline auto step_edge(const float share, const float growth, const float focus = 0.0F) -> float {
    const float away = share - focus;
    const float side = metal::max(away < 0.0F ? focus : 1.0F - focus, FLT_MIN);
    const float ratio = metal::abs(away) / side;
    return focus + metal::copysign(side * (growth == 2.0F ? ratio * ratio : metal::powr(ratio, growth)), away);
}

// --- [ATTENUATION]

static inline auto exponential_depth(const float extinction, const float origin, const float slope, const Ray_interval interval) -> float {
#pragma METAL fp math_mode(safe)
    const float length = interval.length();
    const float steepness = metal::abs(slope);
    const float change = steepness > 0.0F ? steepness * length : 0.0F;
    const float densest = steepness > 0.0F ? slope * (slope < 0.0F ? interval.last : interval.first) : 0.0F;
    const float reach = change < INFINITY ? length * exprel(-change) : 1.0F / steepness;
    return extinction > 0.0F && length > 0.0F ? metal::precise::exp(metal::precise::log(extinction) + metal::precise::log(reach) - origin - densest) : 0.0F;
}

// --- [PHASE_SCATTERING]

template <int N = 3>
struct Diffusion {
    metal::vec<float, N> transport;
    metal::vec<float, N> albedo;
    metal::vec<float, N> decay;
    metal::vec<float, N> redirected;

    static auto through(const Medium<N> medium, const metal::vec<float, N> asymmetry) -> Diffusion {
        const metal::vec<float, N> albedo = safe_div(medium.scattering, medium.extinction());
        const metal::vec<float, N> forward = metal::max(asymmetry, 0.0F);
        const metal::vec<float, N> transport = metal::max(1.0F - albedo * forward, FLT_EPSILON);
        return {transport, albedo * (1.0F - forward) / transport, metal::sqrt(3.0F * (1.0F - albedo) / transport), 1.0F - forward};
    }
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

    [[gnu::always_inline]] static auto holding(const Diffusion<N> diffusion, const Optical_depths<N> depths) -> Slab {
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
            return depth * exprel(-2.0F * k * depth, squared) + 0.5F * extrapolation * (1.0F + squared);
        };
        const metal::vec<float, N> round_trip = front_decay * front_decay * back_decay * back_decay;
        const metal::vec<float, N> norm =
            metal::fma(k * k, metal::vec<float, N>(extrapolation * extrapolation), 1.0F) * thickness * exprel(-2.0F * k * thickness, round_trip) + extrapolation * (1.0F + round_trip);
        return {diffusion, front, back, front_decay * escaped(back, back_decay) / norm, back_decay * escaped(front, front_decay) / norm, cosine};
    }

    auto beam() const -> metal::vec<float, N> {
        const float nudge = metal::sqrt(FLT_EPSILON);
        const metal::vec<float, N> resonance = metal::fma(diffusion.decay * diffusion.decay, metal::vec<float, N>(cosine * cosine), -1.0F);
        const metal::vec<float, N> separation = metal::select(resonance, metal::vec<float, N>(nudge), metal::abs(resonance) < nudge);
        const metal::vec<float, N> leaving = (1.0F + extrapolation / cosine) * above + (1.0F - extrapolation / cosine) * metal::exp(-(front + back) / cosine) * below;
        return metal::max(3.0F * cosine * cosine * diffusion.albedo / separation * (metal::exp(-front / cosine) - leaving), 0.0F);
    }

    auto lit(const metal_dome_light dome) const -> metal::vec<float, N> { return float3(dome.above) * above + float3(dome.below) * below; }
};

template <int N, typename Asymmetry>
static inline auto diffusion_of(const Medium<N> medium, const Asymmetry asymmetry) -> Diffusion<N> {
    return Diffusion<N>::through(medium, metal::vec<float, N>(asymmetry));
}

template <int N>
[[gnu::always_inline]] static inline auto slab_of(const Diffusion<N> diffusion, const Optical_depths<N> depths) -> Slab<N> {
    return Slab<N>::holding(diffusion, depths);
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
    const Phase phase, const Diffusion<N> diffusion, const Optical_depths<N> depths, const float cosine, const uint octaves, const Glow glow, const Segment<N> segment = Segment<N>{})
    -> metal::vec<float, N> {
    const auto carried = [&](const metal::vec<float, N> rate) { return segment.attenuated(rate, depths.toward); };
    const metal::vec<float, N> direct = carried(metal::vec<float, N>(1.0F));
    const metal::matrix<float, 3, N> once(direct, direct * phase(cosine), metal::vec<float, N>(1.0F));
    const Steps<metal_march_most_octaves> steps(octaves);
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
    return depths.visible > 0.0F ? depths.visible * (steps.count > 0U ? diffused() : once[1]) : metal::vec<float, N>(0.0F);
}

// --- [LIGHTS]

template <typename Phase, typename Shadow>
static inline auto distant_scattering(const metal_distant_light light, const Phase phase, const uint octaves, const float3 origin, const float3 ray, const Shadow shadow) {
    return [=](const Medium<> medium, const Segment<> segment) {
        const float3 toward(light.direction);
        const float3 scattered = medium.scattering * float3(light.irradiance);
        const auto lit = [&] {
            const Optical_depths<> depths = shadow(origin + ray * segment.place, toward, INFINITY);
            const auto diffusion = diffusion_of(medium, phase.asymmetry());
            return scattered_toward(phase, diffusion, depths, metal::dot(ray, toward), octaves, [&] { return slab_of(diffusion, depths).beam(); }, segment);
        };
        return metal::any(scattered > 0.0F) ? scattered * lit() : float3(0.0F);
    };
}

template <typename Phase, typename Shadow>
static inline auto dome_scattering(const metal_dome_light dome, const float3 up, const Phase phase, const float3 origin, const float3 ray, const Shadow shadow) {
    return [=](const Medium<> medium, const Segment<> segment) {
        const auto lit = [&] { return slab_of(diffusion_of(medium, phase.asymmetry()), shadow(origin + ray * segment.place, up, INFINITY)).lit(dome); };
        const bool shining = metal::any(medium.scattering * (float3(dome.above) + float3(dome.below)) > 0.0F);
        return shining ? medium.scattering * lit() * segment.attenuated() : float3(0.0F);
    };
}

template <typename Phase, typename Shadow>
static inline auto in_scattering(const Light light, const Phase phase, const uint octaves, const Ray sight, const float2 random, const Shadow shadow) {
    return [=](const Medium<> medium, const Segment<> segment) {
        const float2 drawn = metal::fract(random + segment.draw);
        const auto arriving = [&](const float3 point, const Segment<> across, const auto glow) {
            const Light_sample found = light.sample(point, drawn);
            const auto lit = [&] {
                const Optical_depths<> depths = shadow(point, found.direction, found.distance);
                const auto diffusion = diffusion_of(medium, phase.asymmetry());
                return found.radiance / found.density
                       * scattered_toward(phase, diffusion, depths, metal::dot(sight.direction, found.direction), octaves, [&] { return glow(diffusion, depths); }, across);
            };
            return found.density > 0.0F && metal::any(found.radiance > 0.0F) ? medium.scattering * lit() : float3(0.0F);
        };
        const auto distant = [&] {
            return arriving(sight.origin + sight.direction * segment.place, segment, [](const auto diffusion, const auto depths) { return slab_of(diffusion, depths).beam(); });
        };
        const auto local = [&] {
            const float across = metal::length(float3(light.held.across));
            const float up = metal::length(float3(light.held.up));
            const float breadth = light.flat() ? across * up : light.held.shape == metal_light_shape_tube ? up * up : across * across;
            const float3 offset = float3(light.held.center) - sight.origin;
            const float nearest = metal::dot(offset, sight.direction);
            const float squared = metal::length_squared(offset - nearest * sight.direction) + metal::max(breadth, FLT_EPSILON);
            const float reach = metal::sqrt(squared);
            const float before = segment.first - nearest;
            const float angle = metal::precise::atan2(reach * segment.width, metal::fma(before, before + segment.width, squared));
            const float mean_depth = channel_mean(segment.depth);
            const float survival = exprel(-mean_depth);
            const float draw = metal::fract(2.0F * segment.draw);
            const float2 turn = bearing(draw * angle);
            const float swept = metal::fma(before, before, squared) * turn.y / (reach * turn.x - before * turn.y);
            const float flown = mean_depth > 0.0F ? -segment.width * log1p(-draw * mean_depth * survival) / mean_depth : draw * segment.width;
            const float inside = metal::clamp(segment.draw < 0.5F ? swept : flown, 0.0F, segment.width);
            const float relative = inside / segment.width;
            const float density = 0.5F * (reach / (angle * metal::fma(before + inside, before + inside, squared)) + metal::exp(-mean_depth * relative) / (segment.width * survival));
            const float3 point = sight.origin + sight.direction * (segment.first + inside);
            return arriving(point, segment.within(relative), [](const auto diffusion, const auto depths) { return point_glow(diffusion, depths); }) / density;
        };
        return metal::any(medium.scattering > 0.0F) ? (light.distant() ? distant() : local()) : float3(0.0F);
    };
}

template <typename... Sources>
static inline auto combined(const Sources... sources) {
    return [=](const auto medium, const auto segment) { return (... + sources(medium, segment)); };
}

template <typename Phase, typename Light, typename Sunward, typename Skyward>
static inline auto daylit(const Ray view, const Phase phase, const uint octaves, const Light light, const Sunward sunward, const Skyward skyward) {
    return [=](const Medium<> medium, const Segment<> segment) {
        const Daylight here = light(view.origin + view.direction * segment.place);
        return combined(distant_scattering(here.sun, phase, octaves, view.origin, view.direction, sunward), dome_scattering(here.dome, here.up, phase, view.origin, view.direction, skyward))(
            medium, segment);
    };
}

// --- [RAY_MARCHING]

template <uint Most, typename State, typename Step, typename... Continue>
static inline auto marched(const Ray_path path, const Steps<Most> steps, const float growth, const float offset, const State initial, const Step step, const Continue... continuing) -> State {
    struct Reached {
        State held;
        float edge;
    };

    const float length = path.length();
    const auto taken = [&](const uint index, const Reached at) {
        const float next = length * step_edge(float(index + 1U) / float(steps.count), growth, path.focus);
        const float width = next - at.edge;
        return Reached{step(index, at.held, path.at(at.edge), path.at(metal::fma(width, offset, at.edge)), width), next};
    };
    return fold(length > 0.0F ? steps : Steps<Most>(0U), Reached{initial, 0.0F}, taken, [&](const Reached at) { return (... && continuing(at.held)); }).held;
}

template <uint Most, typename Media>
static inline auto optical_depth(const Ray_path path, const Steps<Most> steps, const float growth, const float offset, const Media media) {
    const auto none = decltype(media(0.0F, 0.0F).extinction())(0.0F);
    return marched(path, steps, growth, offset, none, [&](const uint, const auto held, const float, const float place, const float width) { return held + media(place, width).extinction() * width; });
}

static inline auto reaching(const metal_march_parameters march, const float3 transport) -> metal_march_parameters {
    const float slowest = metal::min3(transport.x, transport.y, transport.z);
    return {march.samples, march.octaves, march.growth, march.octaves > 0U ? metal::powr(march.cutoff, 1.0F / slowest) : march.cutoff};
}

static inline auto unfinished(const float cutoff) {
    return [=](const auto held) { return metal::any(held.light.transmission > cutoff); };
}

template <typename Media, typename Source, typename... Record>
static inline auto transported(const Ray_path path, const metal_march_parameters march, const float2 draws, const Media media, const Source source, const Record... record) {
    const auto advance = [&](const uint index, const auto held, const float first, const float place, const float width) {
        const auto passed = held.through(media(place, width), first, place, width, golden_sequence(index, draws.y), source);
        return (record(index, passed.light), ..., passed);
    };
    return marched(path, Steps<metal_march_most_samples>(march.samples), march.growth, draws.x, Traversal<decltype(media(0.0F, 0.0F))::lanes>{}, advance, unfinished(march.cutoff)).light;
}

template <uint Most, typename Field, typename Source>
static inline auto traced(const Field field, const Ray view, const Ray_path path, const Steps<Most> steps, const metal_march_parameters march, const float2 draws, const Source source) {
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
static inline auto shadowing(const Field field, const Steps<Most> steps, const float growth, const float offset, const bool through) {
    return [=](const float3 point, const float3 toward, const float distance) {
        const auto depth = [&](const float3 heading, const float farthest) {
            return optical_depth(field.path(point, heading, farthest), steps, growth, offset, [&](const float place, const float width) { return field(point + heading * place, width); });
        };
        const auto near = depth(toward, distance);
        return Optical_depths{near, through ? depth(-toward, INFINITY) : decltype(depth(toward, distance))(0.0F)};
    };
}

template <typename Field, int N>
static inline auto stored_shadow(const Field field, const metal::texture3d<float> depths, const metal::vec<float, N> extinction, const uint first) {
    return [=, share = safe_div(extinction, metal::vec<float, N>(channel_mean(extinction)))](const float3 point, const float3, const float) {
        constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float4 held = depths.sample(bounded, field.across(point), metal::level(0.0F));
        return Optical_depths{held[first] * share, held[first + 1U] * share};
    };
}

template <typename Field, typename Source, typename... Record>
static inline auto seen(const Field field, const Ray view, const Ray_path path, const metal_march_parameters march, const float2 draws, const Source source, const Record... record) {
    return transported(path, march, draws, [&](const float place, const float width) { return field(view.origin + view.direction * place, width); }, source, record...);
}

}
#endif
