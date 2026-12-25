#pragma once

#include "spectra.h"
#ifdef __METAL_VERSION__
#include "fields.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float3 channel_wavelengths(0.62F, 0.54F, 0.45F);
constexpr constant float conductor_edge_cosine = 1.0F / 7.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_lens_glass {
    metal_refractive_index curve MEANING("Refractive index by wavelength");
    float index PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Index at the helium d line in place of the curve's own, 0 to keep that") USUAL(1.3F, 2.5F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Factor on the dispersion of the curve, 1 as measured and 0 for none") USUAL(0.0F, 5.0F);
#ifdef __METAL_VERSION__
    auto reference() const -> float;
#endif
    SPECTRUM
} metal_lens_glass;

static_assert(sizeof(metal_lens_glass) == 48U && alignof(metal_lens_glass) == 4U);

#ifdef __METAL_VERSION__
struct Rounded_lens {
    float2 half_size;
    float corner_radius;
    float thickness;
    bool continuous;

    auto contour(const float2 point) const -> Field_contour { return sdf_shape_contour(point, half_size, corner_radius, continuous); }
};

struct Lens_surface {
    float3 normal;
    float height;

    auto crossing(const float index) const -> float3 {
        const float3 ray = metal::refract(float3(0.0F, 0.0F, -1.0F), normal, 1.0F / index);
        return ray * (height / -ray.z);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRESNEL]

template <typename T>
static inline auto fresnel_schlick(const float cos_theta, const T f0) -> T {
    const float one_minus = metal::saturate(1.0F - cos_theta);
    const float sq = one_minus * one_minus;
    return metal::mix(f0, T(1.0F), sq * sq * one_minus);
}

static inline auto dielectric_fresnel(const float cos_theta, const float refractive_index, const float incident_index = 1.0F) -> float {
    const float cosine = metal::saturate(cos_theta);
    const float ratio = incident_index / refractive_index;
    const float scaled = ratio * cosine;
    const float transmitted_squared = metal::fma(scaled, scaled, (1.0F - ratio) * (1.0F + ratio));
    const float transmitted = metal::sqrt(metal::max(transmitted_squared, 0.0F));
    const float2 incident = cosine * float2(incident_index, refractive_index);
    const float2 exit = transmitted * float2(refractive_index, incident_index);
    const float2 amplitude = safe_div(incident - exit, incident + exit);
    return refractive_index == incident_index ? 0.0F : transmitted_squared <= 0.0F ? 1.0F : 0.5F * metal::dot(amplitude, amplitude);
}

static inline auto mean_dielectric_fresnel(const float refractive_index) -> float {
#pragma METAL fp math_mode(safe)
    const float n = metal::max(refractive_index, 1.0F / refractive_index);
    const float rise = n - 1.0F;
    const float span = n + 1.0F;
    const float squared = n * n;
    const float sum = squared + 1.0F;
    const float difference = rise * span;
    const float level = 0.5F + rise * (3.0F * n + 1.0F) / (6.0F * span * span) - 2.0F * n * squared * (squared + 2.0F * n - 1.0F) / (sum * sum * difference);
    const float across = squared * difference * difference * metal::precise::log(rise / span);
    const float along = 8.0F * squared * squared * (squared * squared + 1.0F) / (difference * difference) * metal::precise::log(n);
    const float entering = rise > 0.0F ? metal::saturate(level + (across + along) / (sum * sum * sum)) : 0.0F;
    return refractive_index >= 1.0F ? entering : 1.0F - refractive_index * refractive_index * (1.0F - entering);
}

static inline auto refraction_cosine(const float cosine, const float refractive_index) -> float {
    return metal::sqrt(metal::max(1.0F - (1.0F - cosine * cosine) / (refractive_index * refractive_index), 0.0F));
}

static inline auto refracted(const float3 direction, const float3 normal, const float refractive_index) -> float3 {
    const float cosine = metal::dot(direction, normal);
    return metal::fma(normal, float3(metal::copysign(refraction_cosine(cosine, refractive_index), cosine) - cosine / refractive_index), direction / refractive_index);
}

// --- [THIN_FILMS]

struct Film {
    float weight;
    metal_film_layer layer;

    auto operator()(const float cosine, const float ambient, const Phasor beneath, const Seen_bundle light, const float3 bare) const -> float3 {
        const auto coated = [&] {
            const auto seen = [&](const metal_film_layer film) { return light(film_light(cosine, light.at, film, beneath, ambient).reflected); };
            const float3 uncoated = seen({.index = ambient});
            const float3 change = seen(layer) - uncoated;
            const auto room = [&](const float3 share) { return metal::select(share, 1.0F - share, change >= 0.0F); };
            return metal::saturate(bare + weight * room(bare) * metal::clamp(safe_div(change, room(uncoated)), -1.0F, 1.0F));
        };
        return weight > 0.0F && layer.thickness > 0.0F ? coated() : bare;
    }
};

// --- [CONDUCTORS]

struct Conductor {
    float3 reflectance;
    float3 edge;

    template <typename Index, typename Extinction>
    static auto measured(const Index index, const Extinction extinction, const metal_working_gamut gamut = rec709_gamut) -> Conductor {
        const auto bare = [](const uint) { return metal_film_layer{.index = 1.0F}; };
        const auto exact = [&](const float cosine) {
            return observed(visible_light, illuminant_d65, [&](const Wavelengths at) { return film_light(cosine, at, bare, 0U, Phasor(index(at), extinction(at))).reflected; }).reflectance(gamut);
        };
        const float3 facing = exact(1.0F);
        return {facing, exact(conductor_edge_cosine) / fresnel_schlick(conductor_edge_cosine, facing)};
    }

    auto grazing() const -> float3 { return fresnel_schlick(conductor_edge_cosine, reflectance); }

    auto dip() const -> float3 {
        constexpr float away = 1.0F - conductor_edge_cosine;
        constexpr float depth = conductor_edge_cosine * (away * away * away) * (away * away * away);
        return grazing() * (1.0F - edge) / depth;
    }

    auto operator()(const float cosine) const -> float3 {
        const float away = metal::saturate(1.0F - cosine);
        const float cubed = away * away * away;
        return metal::saturate(fresnel_schlick(cosine, reflectance) - dip() * (cosine * cubed * cubed));
    }

    auto mean() const -> float3 { return metal::saturate((20.0F * reflectance + 1.0F) / 21.0F - dip() / 126.0F); }

    auto refractive_index(const Wavelengths at) const -> Phasor {
        constexpr float brightest = 1.0F - 0x1p-12F;
        constexpr float cosine = conductor_edge_cosine;
        constexpr float across = 1.0F - cosine * cosine;
        const float3 facing = metal::min(reflectance, brightest);
        const float3 contrast = (1.0F + facing) / (1.0F - facing);
        const float3 perpendicular = contrast + cosine;
        const float3 parallel = cosine * (contrast * cosine + 1.0F);
        const float3 passed = 2.0F * (1.0F - metal::min(edge * grazing(), brightest));
        const float3 quadratic = passed * perpendicular * parallel - 2.0F * cosine * (perpendicular + parallel);
        const float3 linear = passed * across * (perpendicular - parallel);
        const float3 root = metal::sqrt(metal::max(linear * linear + 4.0F * quadratic * passed * (across * across), 0.0F));
        const float3 amplitude = metal::sqrt(facing);
        const float3 index = metal::clamp(-(linear + root) / (4.0F * quadratic), (1.0F - amplitude) / (1.0F + amplitude), (1.0F + amplitude) / (1.0F - amplitude));
        const float3 rise = index + 1.0F;
        const float3 fall = index - 1.0F;
        const float3 extinction = metal::sqrt(metal::max((facing * rise * rise - fall * fall) / (1.0F - facing), 0.0F));
        const float4 toward_green = metal::saturate((at.length - channel_wavelengths.b) / (channel_wavelengths.g - channel_wavelengths.b));
        const float4 toward_red = metal::saturate((at.length - channel_wavelengths.g) / (channel_wavelengths.r - channel_wavelengths.g));
        const auto spread = [&](const float3 channels) { return metal::mix(metal::mix(float4(channels.b), float4(channels.g), toward_green), float4(channels.r), toward_red); };
        return {spread(index), spread(extinction)};
    }
};

// --- [LENSES]

inline auto metal_lens_glass::reference() const -> float { return index > 0.0F ? index : curve({float4(fraunhofer_wavelengths.y), 0.0F}).x; }

inline auto metal_lens_glass::operator()(const Wavelengths at) const -> float4 {
    return reference() + spread * (curve(at) - curve({float4(fraunhofer_wavelengths.y), 0.0F}));
}

static inline auto relative_illumination(const float axial_squared, const float transverse_squared) -> float {
    const float cosine_squared = safe_div(axial_squared, axial_squared + transverse_squared);
    return cosine_squared * cosine_squared;
}

static inline auto convex_lens_surface(const Rounded_lens lens, const Field_contour contour, const float pixel_width) -> Lens_surface {
    const float bezel = metal::max(lens.corner_radius, pixel_width);
    const float rise = metal::saturate(1.0F + contour.distance / bezel);
    const float edge = rise * rise * (3.0F - 2.0F * rise);
    const float shoulder = metal::sqrt((1.0F + 2.0F * rise) * (1.0F + edge));
    const float slope = contour.distance < 0.0F ? 6.0F * lens.thickness * rise * edge / (bezel * shoulder) : 0.0F;
    return {metal::normalize(float3(slope * contour.slope, 1.0F)), lens.thickness * (1.0F - rise) * shoulder};
}

template <typename Tap, typename Place>
static inline auto lens_light(const Tap tap, const Place place, const metal_lens_glass glass, const float pixel) -> float4 {
    const auto bent = [&](const float length) { return place(glass({float4(length), 0.0F}).x); };
    const float taps = metal::ceil(metal::length(bent(visible_light.shortest) - bent(visible_light.longest)) / pixel);
    const auto spread = [&] { return dispersed(uint(metal::min(taps, float(visible_light.count))), [&](const float length) { return float4(tap(bent(length))); }); };
    return taps > 0.0F ? spread() : float4(tap(place(glass.reference())));
}

template <typename Sampler>
static inline auto optical_frost(const Sampler sample, const float2 position, const float radius) -> float4 {
    constexpr int deviations = 2;
    constexpr int side = 2 * deviations + 1;
    const auto gathered = [&](const uint index, const metal::float2x4 sum) {
        const float2 step = float2(int2(int(index) % side, int(index) / side) - deviations);
        const float weight = metal::exp(-0.5F * metal::length_squared(step));
        return sum + weight * weighed(float4(sample(position + step * (radius / float(deviations)))));
    };
    const auto spread = [&] {
        const metal::float2x4 sum = fold(Steps<uint(side * side)>(), metal::float2x4(0.0F), gathered);
        return sum[0] / sum[1];
    };
    return radius > 0.0F ? spread() : float4(sample(position));
}

// --- [HIGHLIGHTS]

template <typename T>
static inline auto foil_interference(const T phase, const T shift) -> metal::vec<T, 3> {
    constexpr int channels = 3;
    const metal::vec<T, channels> wave = metal::cospi(phase + shift + metal::vec<T, channels>(T(0), T(1), T(2)) / T(channels));
    return wave * wave;
}

static inline auto highlight_band(const float distance, const float width) -> float { return 1.0F - metal::smoothstep(0.0F, metal::max(width, FLT_MIN), metal::abs(distance)); }

static inline auto specular_sweep_band(const float2 uv, const float2 direction, const float progress, const float width) -> float {
    return highlight_band(metal::dot(uv - 0.5F, safe_normalize(direction)) - (2.0F * progress - 1.0F), width);
}

static inline auto optical_diagonal_band(const float2 local, const float2 half_size, const float3 angle_width_radius) -> float {
    const float side = metal::min(half_size.x, half_size.y);
    const float2 spine = half_size - side;
    const float2 beyond = metal::abs(local) - spine;
    const float branch = metal::clamp(0.5F * (beyond.x + beyond.y), 0.0F, metal::max(side - metal::max(angle_width_radius.z, 0.0F), 0.0F));
    const float2 across = local - metal::clamp(local, -spine, spine);
    const float2 toward_corner = local - metal::copysign(spine + branch, local);
    const float2 offset = metal::length_squared(across) <= metal::length_squared(toward_corner) ? across : toward_corner;
    return highlight_band(safe_div(metal::dot(offset, bearing(angle_width_radius.x)), 2.0F * side), angle_width_radius.y);
}

#endif
