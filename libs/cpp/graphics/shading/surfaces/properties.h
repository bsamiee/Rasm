#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shading_surface_properties {
    simd_float4 base PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color light leaves the body with, linear Rec.709, and its weight");
    simd_float4 conductor PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Reflectance of the metal at normal incidence, linear Rec.709, where gold and copper pass 1 in red, and its share of the surface");
    packed_float3 edge PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Color at 82 degrees over that head on, linear Rec.709, of the metal and of haze from within");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the diffuse falloff");
    simd_float4 specular PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tint of the dielectric highlight, linear Rec.709, and its weight");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the highlight, stating all relief finer than 0.1 mm, without the coarser relief a texel hides");
    float ior PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the body");
    simd_float2 anisotropy PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes, its length the strength and half its angle the direction, y down");
    float haze_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the second highlight");
    float retroreflection PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the highlight sent back to the light");
    simd_float2 haze_anisotropy PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes of the second highlight, its length the strength and half its angle the direction, y down");
    simd_float4 transmission PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of light through the clear body at its transmission depth, linear Rec.709, and its weight");
    simd_float4 scattering PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Cloudiness of the clear body, linear Rec.709, and the direction it scatters light in, from backward to forward");
    float transmission_depth PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth at which the clear body reaches its color");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number, the spread of the refractive index between wavelengths");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the body behind the surface, 0 for a deep one");
    float thin_wall PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "1 for a sheet seen from both sides, as a window modeled as one open mesh. 0 for a body with a face on either side, as a pane of glass with both its faces");
    simd_float4 subsurface PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of light leaving beside where it entered, linear Rec.709, and its weight");
    simd_float4 subsurface_radius PARAMETER(parameter_unit_meter, -1.0F, __FLT_MAX__, "Mean free path for each band, and the direction the body scatters light in, from backward to forward");
    simd_float4 coat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the coat, linear Rec.709, and the share it covers");
    float coat_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the coat");
    float coat_ior PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the coat");
    simd_float2 coat_anisotropy PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes of the coat, its length the strength and half its angle the direction, y down");
    float coat_darkening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the coat traps over the body");
    float coat_thickness PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the coat that sets its color");
    float fuzz_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the fibers or dust");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel matter covers");
    simd_float4 fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of upright fibers or dust, linear Rec.709, and their weight");
    float film_thickness PARAMETER(parameter_unit_micrometer, 0.0F, __FLT_MAX__, "Thickness of the interference film");
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of that film");
    float conductor_weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of the light the metal reflects");
    float film_weight PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the interference film covers");
    simd_float4 emission PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, __FLT_MAX__, "Color of emitted light, linear Rec.709, and its luminance");
    simd_float4 haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the second highlight over that of the whole, linear Rec.709, and its share of it. The first highlight keeps what it leaves");
    simd_float4 fluorescence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the light given off, linear Rec.709, and the share it gives back of what its fluorescence band absorbs");
    simd_float2 fluorescence_band PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Center of the band that excites it, and its width at half height");
    simd_float2 fuzz_lean PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Mean direction the fibers lean to the right and down, its length the sine of their lean");
    simd_float4 metamerism PARAMETER(parameter_unit_one,
        -__FLT_MAX__,
        __FLT_MAX__,
        "What the spectrum of the body holds beyond the one its color gives, as four amounts of metameric black over the mean of that color. By day it changes nothing");
    float haze_within PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the haze that comes back from inside the body, taken from the light the body returns. It stays under a coat, as the flash of figured wood, satin or nacre does. The rest stands on "
        "the face");
    float film_on_coat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the interference film on the coat, the rest on the body");
    simd_float2 haze_lean PARAMETER(parameter_unit_one,
        -1.0F,
        1.0F,
        "Mean direction the layers or fibers behind the haze from within lean to the right and down inside the body, taken across them, its length the sine of their lean. The flash turns about it");
} shading_surface_properties;

static_assert(sizeof(shading_surface_properties) == 352U && alignof(shading_surface_properties) == 16U);
static_assert(__builtin_offsetof(shading_surface_properties, anisotropy) == 72U && __builtin_offsetof(shading_surface_properties, transmission) == 96U);
static_assert(__builtin_offsetof(shading_surface_properties, coat) == 176U && __builtin_offsetof(shading_surface_properties, emission) == 256U);
static_assert(__builtin_offsetof(shading_surface_properties, haze_anisotropy) == 88U && __builtin_offsetof(shading_surface_properties, fluorescence_band) == 304U
              && __builtin_offsetof(shading_surface_properties, metamerism) == 320U && __builtin_offsetof(shading_surface_properties, haze_lean) == 344U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(shading_surface_properties, dielectric) = {
    .base = {1.0F, 1.0F, 1.0F, 1.0F},
    .conductor = {1.0F, 1.0F, 1.0F, 0.0F},
    .edge = {1.0F, 1.0F, 1.0F},
    .specular = {1.0F, 1.0F, 1.0F, 1.0F},
    .roughness = 0.3F,
    .ior = 1.5F,
    .haze_roughness = 0.5F,
    .transmission = {1.0F, 1.0F, 1.0F, 0.0F},
    .subsurface = {1.0F, 1.0F, 1.0F, 0.0F},
    .subsurface_radius = {0.001F, 0.0005F, 0.00025F, 0.0F},
    .coat = {1.0F, 1.0F, 1.0F, 0.0F},
    .coat_ior = 1.6F,
    .coat_darkening = 1.0F,
    .fuzz_roughness = 0.5F,
    .opacity = 1.0F,
    .fuzz = {1.0F, 1.0F, 1.0F, 0.0F},
    .film_ior = 1.4F,
    .conductor_weight = 1.0F,
    .emission = {1.0F, 1.0F, 1.0F, 0.0F},
    .haze = {1.0F, 1.0F, 1.0F, 0.0F},
    .fluorescence = {1.0F, 1.0F, 1.0F, 0.0F},
    .fluorescence_band = {0.37F, 0.06F},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFLECTANCE]

static inline float shading_surface_index_reflect(const float index) {
    const float amplitude = (index - 1.0F) / (index + 1.0F);
    return amplitude * amplitude;
}

static inline float shading_surface_reflectance_index(const float reflectance) {
    const float amplitude = __builtin_sqrtf(__builtin_fminf(reflectance, 0.999F));
    return (1.0F + amplitude) / (1.0F - amplitude);
}

static inline float shading_surface_index_cover(const float index, const float coat, const float coat_index) {
    const float inward = index / coat_index;
    return index + (__builtin_fmaxf(inward, 1.0F / inward) - index) * coat;
}

// --- [HIGHLIGHT]

static inline float shading_surface_anisotropy_stretch(const float anisotropy) {
    const float narrowing = (1.0F - anisotropy) * (1.0F - anisotropy);
    return (1.0F - narrowing) / (1.0F + narrowing);
}

static inline float shading_surface_stretch_anisotropy(const float stretch) { return 1.0F - __builtin_sqrtf((1.0F - stretch) / (1.0F + stretch)); }

static inline float shading_surface_roughness_narrow(const float roughness, const float stretch) { return roughness * __builtin_sqrtf(__builtin_sqrtf(1.0F - stretch)); }

static inline float shading_surface_roughness_elongate(const float roughness, const float stretch) {
    const float square = roughness * roughness;
    const float along = __builtin_fminf(square * __builtin_sqrtf(1.0F + stretch), 1.0F);
    const float across = square * __builtin_sqrtf(1.0F - stretch);
    return across < 1.0F ? __builtin_sqrtf(__builtin_fmaxf((along - across) / (1.0F - across), 0.0F)) : 0.0F;
}

static inline float shading_surface_elongation_roughness(const float narrow, const float elongation) {
    const float across = narrow * narrow;
    const float along = across + (1.0F - across) * elongation * elongation;
    return __builtin_sqrtf(__builtin_sqrtf(0.5F * (along * along + across * across)));
}

static inline float shading_surface_elongation_stretch(const float narrow, const float elongation) {
    const float across = narrow * narrow;
    const float along = across + (1.0F - across) * elongation * elongation;
    const float whole = along * along + across * across;
    return whole > 0.0F ? (along * along - across * across) / whole : 0.0F;
}

static inline float shading_surface_roughness_spread(const float roughness, const float variance, const float coat, const float coat_roughness) {
    const float square = roughness * roughness;
    const float above = coat_roughness * coat_roughness;
    const float hidden = square * square + variance;
    const float own = __builtin_sqrtf(__builtin_sqrtf(__builtin_fminf(hidden, 1.0F)));
    const float widened = __builtin_sqrtf(__builtin_sqrtf(__builtin_fminf(hidden + 2.0F * above * above, 1.0F)));
    return own + (widened - own) * coat;
}

static inline float shading_surface_roughness_gather(const float roughness, const float coat, const float coat_roughness) {
    const float square = roughness * roughness;
    const float above = 2.0F * (coat_roughness * coat_roughness) * (coat_roughness * coat_roughness);
    float own = __builtin_sqrtf(__builtin_sqrtf(__builtin_fmaxf(square * square - above, 0.0F)));
    for (int32_t round = 0; round < 6; round++) {
        const float cube = own * own * own;
        const float widened = __builtin_sqrtf(__builtin_sqrtf(cube * own + above));
        const float rise = 1.0F - coat + (widened > 0.0F ? coat * cube / (widened * widened * widened) : coat);
        const float next = rise > 0.0F ? own - (own + (widened - own) * coat - roughness) / rise : own;
        own = __builtin_fminf(__builtin_fmaxf(next, 0.0F), roughness);
    }
    return own;
}

static inline float shading_surface_fuzz_sheen(const float roughness) { return __builtin_powf(roughness, 2.5F); }

static inline float shading_surface_sheen_fuzz(const float roughness) { return __builtin_powf(roughness, 0.4F); }

// --- [BODY]

static inline float shading_surface_sheet_pass(const float thin_wall, const float subsurface, const float forward) { return thin_wall * subsurface * (0.5F + 0.5F * forward); }

static inline float shading_surface_body_reflect(const float matte, const float scattered, const float subsurface, const float passed) {
    return passed < 1.0F ? ((1.0F - subsurface) * matte + (subsurface - passed) * scattered) / (1.0F - passed) : scattered;
}

static inline packed_float3 shading_surface_color(const packed_float4 base, const packed_float4 conductor, const float conductor_weight, const packed_float4 haze, const float haze_within) {
    const float body = (1.0F - conductor.w) * base.w;
    const float metal = conductor.w * conductor_weight;
    const float flash = haze.w * haze_within;
    const packed_float3 color = {
        body * base.x * (1.0F - flash + flash * haze.x) + metal * conductor.x,
        body * base.y * (1.0F - flash + flash * haze.y) + metal * conductor.y,
        body * base.z * (1.0F - flash + flash * haze.z) + metal * conductor.z
    };
    return color;
}

// --- [COAT]

static inline float shading_surface_coat_trap(const float coat_index) { return 1.0F - (1.0F - shading_surface_index_reflect(coat_index)) / (coat_index * coat_index); }

static inline float shading_surface_coat_veil(const float substrate, const float tint, const float coat, const float darkening, const float trapped) {
    const float share = coat * darkening;
    const float dimmed = 1.0F - share + share * (1.0F - trapped) / (1.0F - trapped * __builtin_fminf(substrate, 1.0F));
    return dimmed * (1.0F - coat + coat * tint);
}

static inline float shading_surface_coat_unveil(const float seen, const float tint, const float coat, const float darkening, const float trapped) {
    const float share = coat * darkening;
    const float filter = 1.0F - coat + coat * tint;
    const float light = filter > 0.0F ? seen / filter : 0.0F;
    const float linear = 1.0F - share * trapped + light * trapped;
    return 2.0F * light / (linear + __builtin_sqrtf(__builtin_fmaxf(linear * linear - 4.0F * (1.0F - share) * trapped * light, 0.0F)));
}

static inline float shading_surface_coat_cover(const float coat, const float coat_index, const float target_index) {
    const float target = shading_surface_index_reflect(target_index);
    return target > 0.0F ? __builtin_fminf(coat * shading_surface_index_reflect(coat_index) / target, 1.0F) : 0.0F;
}

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float half_height_variance = 8.0F * M_LN2_F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Mixture {
    float2 weights;

    static auto of(const float share, const float2 carried) -> Mixture {
        const float2 split(1.0F - share, share);
        const float2 received = split * carried;
        const bool earlier = received.x < received.y;
        const float lesser = safe_div(metal::min(received.x, received.y), received.x + received.y, earlier ? split.x : split.y);
        const float2 shares(lesser, 1.0F - lesser);
        return {earlier ? shares : shares.yx};
    }

    template <typename T>
    auto mean(const T first, const T second) const -> T {
        return weights.x * first + weights.y * second;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shading_surface_color(const shading_surface_properties& surface) -> float3 {
    return float3(shading_surface_color(packed_float4(surface.base), packed_float4(surface.conductor), surface.conductor_weight, packed_float4(surface.haze), surface.haze_within));
}

template <typename T>
static inline auto roughness_variance(const T roughness) -> T {
    return roughness * roughness * (roughness * roughness);
}

template <typename T>
static inline auto variance_roughness(const T variance) -> T {
    return metal::sqrt(metal::sqrt(variance));
}

template <typename T>
static inline auto mixed_roughness(const T first, const T second, const T share) -> T {
    return variance_roughness(metal::mix(roughness_variance(first), roughness_variance(second), share));
}

[[gnu::always_inline]] static inline auto dulled(const shading_surface_properties& surface, const float added, const float share = 1.0F, const float kept = 1.0F) -> shading_surface_properties {
    const float bare = share * (1.0F - surface.coat.a);
    const float3 own(surface.roughness, surface.haze_roughness, surface.coat_roughness);
    const float3 rougher = metal::min(own * kept + added, 1.0F);
    const float3 mixed = mixed_roughness(own, rougher, float3(bare, bare, share * surface.coat.a));
    return with<&shading_surface_properties::roughness, &shading_surface_properties::haze_roughness, &shading_surface_properties::coat_roughness>(surface, mixed.x, mixed.y, mixed.z);
}

static inline auto slope_moment(const float anisotropy, const float angle) -> float2 { return shading_surface_anisotropy_stretch(anisotropy) * bearing(2.0F * angle); }

[[gnu::always_inline]] static inline auto dielectric_surface(
    const float3 color = shading_surface_properties_dielectric.base.rgb, const float roughness = shading_surface_properties_dielectric.roughness) -> shading_surface_properties {
    return with<&shading_surface_properties::base, &shading_surface_properties::roughness>(
        shading_surface_properties_dielectric, float4(color, shading_surface_properties_dielectric.base.a), roughness);
}

MEANING("A wider highlight on the face, the share of its shine it takes. A surface holds one second highlight, so where a flash from inside the body has it, that share returns as a pale "
        "veil") [[gnu::always_inline]] static inline auto
hazed(const shading_surface_properties& surface, const float share, const float spread) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) {
        const auto veiled = [&]() __attribute__((always_inline)) {
            const float veil = share * surface.specular.a * shading_surface_index_reflect(surface.ior);
            return with<&shading_surface_properties::base, &shading_surface_properties::specular>(
                surface, float4(metal::mix(surface.base.rgb, float3(1.0F), veil), surface.base.a), float4(surface.specular.rgb, surface.specular.a * (1.0F - share)));
        };
        const auto widened = [&]() __attribute__((always_inline)) {
            return with<&shading_surface_properties::haze, &shading_surface_properties::haze_roughness, &shading_surface_properties::haze_anisotropy, &shading_surface_properties::haze_within>(
                surface, float4(float3(1.0F), share), metal::mix(surface.roughness, 1.0F, spread), surface.anisotropy, 0.0F);
        };
        return surface.haze.a * surface.haze_within > 0.0F ? veiled() : widened();
    });
}

template <typename T>
static inline auto mean_depth(const T depths, const T weights) -> float {
    return metal::any(metal::select(T(0.0F), weights, depths <= 0.0F) > 0.0F) ? 0.0F : metal::dot(weights, depths);
}

[[gnu::always_inline]] static inline auto phase_mixed(const shading_surface_properties& first, const shading_surface_properties& second, const float share, const bool matched = false)
    -> shading_surface_properties {
    const auto blended = [&]() __attribute__((always_inline)) -> shading_surface_properties {
        struct Highlight {
            float share;
            float roughness;
            float2 moment;
        };

        constexpr float nearest = 0x1p-16F;
        const auto carrying = [&](const auto light) { return Mixture::of(share, {first.opacity * light(first), second.opacity * light(second)}); };
        const auto tint = [](const Mixture weighed, const Mixture reached, const float4 a, const float4 b) { return float4(weighed.mean(a.rgb, b.rgb), reached.mean(a.a, b.a)); };
        const auto dielectric = [](const shading_surface_properties& at) { return 1.0F - at.conductor.a; };
        const auto metallic = [](const shading_surface_properties& at) { return at.conductor.a; };
        const auto opaque = [&](const shading_surface_properties& at) { return dielectric(at) * (1.0F - at.transmission.a); };

        const auto seen = carrying([](const shading_surface_properties&) { return 1.0F; });
        const auto insulating = carrying(dielectric);
        const auto fuzzed = carrying([](const shading_surface_properties& at) { return at.fuzz.a; });
        const auto interface = carrying([&](const shading_surface_properties& at) { return dielectric(at) * at.specular.a; });
        const auto clear = carrying([&](const shading_surface_properties& at) { return dielectric(at) * at.transmission.a; });
        const auto diffusing = carrying([&](const shading_surface_properties& at) { return opaque(at) * at.subsurface.a; });
        const auto coated = carrying([](const shading_surface_properties& at) { return at.coat.a; });
        const auto filmed = carrying([](const shading_surface_properties& at) { return at.film_weight; });
        const auto glowing = carrying([&](const shading_surface_properties& at) { return dielectric(at) * at.fluorescence.a; });

        const auto reflectance = [](const shading_surface_properties& at) {
            return metal::mix(at.specular.rgb * (at.specular.a * shading_surface_index_reflect(at.ior)), at.conductor.rgb * at.conductor_weight, at.conductor.a);
        };
        const auto strength = [](const float3 color) { return metal::dot(color, float3(1.0F / 3.0F)); };
        const auto matte = [&](const shading_surface_properties& at) { return dielectric(at) * at.base.a * metal::max(strength(at.base.rgb), 0.0F); };
        const auto colored = carrying(matte);
        const auto flashing = [&](const shading_surface_properties& at) { return matte(at) * at.haze.a * at.haze_within; };
        const float flash = colored.mean(first.haze.a * first.haze_within, second.haze.a * second.haze_within);
        const metal::float2x3 colors(reflectance(first), reflectance(second));
        const metal::float2x3 scattered(first.haze.rgb * first.haze.a, second.haze.rgb * second.haze.a);
        const float2 bright(strength(colors[0]), strength(colors[1]));
        const auto mirrored = Mixture::of(share, float2(first.opacity, second.opacity) * bright);
        const float2 haze = safe_div(float2(strength(colors[0] * scattered[0]), strength(colors[1] * scattered[1])), bright, float2(strength(scattered[0]), strength(scattered[1])));
        const Mixture returned = matched ? seen : mirrored;
        const float4 widths(first.roughness, second.roughness, first.haze_roughness, second.haze_roughness);
        const metal::float2x4 moments = metal::transpose(metal::float4x2(first.anisotropy, second.anisotropy, first.haze_anisotropy, second.haze_anisotropy));
        const float4 own(1.0F - haze, haze);
        const auto crossed = [&](const uint lobe) {
            constexpr float slightest = 1.0F / 16.0F;
            constexpr float farthest = 0.5F;
            const float2 width(widths[lobe], widths[lobe + 1U]);
            const float2 turned = width.x * float2(moments[0][lobe], moments[1][lobe]) - width.y * float2(moments[0][lobe + 1U], moments[1][lobe + 1U]);
            return metal::min(own[lobe], own[lobe + 1U]) > slightest && metal::length_squared(turned) > farthest * metal::length_squared(width);
        };
        const bool slotted = matched && !crossed(0U) && !crossed(2U);
        const float4 lobes(returned.weights * (slotted ? float2(1.0F) : 1.0F - haze), returned.weights * haze);
        const auto alike = [&] {
            const metal::float3x4 shapes(widths, widths * moments[0], widths * moments[1]);
            const float3 center = lobes * shapes;
            const metal::float3x4 offsets(shapes[0] - center.x, shapes[1] - center.y, shapes[2] - center.z);
            const float4 distances = lobes * (offsets[0] * offsets[0] + offsets[1] * offsets[1] + offsets[2] * offsets[2]);
            const float2 farther = metal::max(distances.xy, distances.zw);
            const uint side = farther.x >= farther.y ? 0U : 1U;
            const uint outlier = distances[side] >= distances[side + 2U] ? side : side + 2U;
            const bool4 beyond = offsets * float3(offsets[0][outlier], offsets[1][outlier], offsets[2][outlier]) > nearest;
            return beyond == bool4(beyond.x);
        };
        const bool4 joined = slotted ? bool4(true, true, false, false) : alike();
        const auto gathered = [&](const float4 by) -> Highlight {
            const float held = metal::dot(by, float4(1.0F));
            const float3 variance = (by * roughness_variance(widths)) * metal::float3x4(float4(1.0F), moments[0], moments[1]);
            return {held, variance_roughness(safe_div(variance.x, held)), safe_div(variance.yz, float2(variance.x))};
        };
        const Highlight leading = gathered(metal::select(float4(0.0F), lobes, joined));
        const Highlight following = gathered(metal::select(lobes, float4(0.0F), joined));
        const auto precedes = [&] {
            const float2 width = metal::max(float2(leading.roughness, following.roughness), nearest);
            return metal::log(width.y / width.x) + metal::dot(leading.moment - following.moment, float2(0.9659F, 0.2588F)) < 0.0F;
        };
        const bool turned_over = following.share > 0.0F && (leading.share <= 0.0F || (!joined.y && precedes()));
        const Highlight core = turned_over ? following : leading;
        const Highlight broad = turned_over ? leading : following;
        const bool paired = broad.share > 0.0F;
        const float4 outer = float4(joined == bool4(turned_over));
        const metal::float2x3 arriving(returned.weights.x * safe_div(colors[0], float3(bright.x), float3(1.0F)), returned.weights.y * safe_div(colors[1], float3(bright.y), float3(1.0F)));
        const float3 taken =
            safe_div(arriving[0] * (outer.x * (1.0F - scattered[0]) + outer.z * scattered[0]) + arriving[1] * (outer.y * (1.0F - scattered[1]) + outer.w * scattered[1]), arriving[0] + arriving[1]);
        const float strongest = metal::max3(taken.x, taken.y, taken.z);
        const auto leaning = carrying(flashing);
        const float within = safe_div(flash, flash + mirrored.mean(first.haze.a * (1.0F - first.haze_within), second.haze.a * (1.0F - second.haze_within)));
        const auto slope = [](const float2 lean) { return lean * metal::rsqrt(metal::max(1.0F - metal::length_squared(lean), FLT_EPSILON)); };
        const float2 apart = slope(first.haze_lean) - slope(second.haze_lean);
        const float spread = within * leaning.weights.x * leaning.weights.y;
        const float lone = roughness_variance(paired ? broad.roughness : metal::mix(first.haze_roughness, second.haze_roughness, share));
        const float2 base_moment = paired ? broad.moment : metal::mix(first.haze_anisotropy, second.haze_anisotropy, share);
        const float whole = lone + spread * metal::length_squared(apart);

        const auto coat_turned = Mixture{coated.weights * roughness_variance(float2(first.coat_roughness, second.coat_roughness))};
        const float coat_power = coat_turned.weights.x + coat_turned.weights.y;
        const float depth = mean_depth(float2(first.transmission_depth, second.transmission_depth), clear.weights);
        const auto extinction = [](const shading_surface_properties& at) { return -metal::log(metal::max(at.transmission.rgb, FLT_MIN)) / at.transmission_depth; };
        const float3 cleared = metal::min(first.transmission_depth, second.transmission_depth) > 0.0F ? metal::exp(-depth * clear.mean(extinction(first), extinction(second)))
                                                                                                      : clear.mean(first.transmission.rgb, second.transmission.rgb);
        const auto facing = [](const shading_surface_properties& at) { return metal::copysign(shading_surface_index_reflect(at.ior), at.ior - 1.0F); };
        const float turned = interface.mean(facing(first), facing(second));
        const float amplitude = metal::copysign(metal::sqrt(metal::abs(turned)), turned);
        const auto joined_band = [&] {
            const float separation = first.fluorescence_band.x - second.fluorescence_band.x;
            const float width_squared = glowing.mean(first.fluorescence_band.y * first.fluorescence_band.y, second.fluorescence_band.y * second.fluorescence_band.y);
            return float2(glowing.mean(first.fluorescence_band.x, second.fluorescence_band.x),
                metal::sqrt(width_squared + half_height_variance * glowing.weights.x * glowing.weights.y * separation * separation));
        };

        return {
            .base = tint(carrying([&](const shading_surface_properties& at) { return (opaque(at) + 0x1p-10F) * at.base.a; }), insulating, first.base, second.base),
            .conductor = tint(carrying([&](const shading_surface_properties& at) { return metallic(at) * at.conductor_weight; }), seen, first.conductor, second.conductor),
            .edge = carrying([&](const shading_surface_properties& at) { return metallic(at) * at.conductor_weight + flashing(at); }).mean(float3(first.edge), float3(second.edge)),
            .diffuse_roughness =
                carrying([&](const shading_surface_properties& at) { return opaque(at) * at.base.a * (1.0F - at.subsurface.a); }).mean(first.diffuse_roughness, second.diffuse_roughness),
            .specular = tint(interface, insulating, first.specular, second.specular),
            .roughness = core.roughness,
            .ior = (1.0F + amplitude) / (1.0F - amplitude),
            .anisotropy = core.moment,
            .haze_roughness = variance_roughness(metal::min(whole, 1.0F)),
            .retroreflection = mirrored.mean(first.retroreflection, second.retroreflection),
            .haze_anisotropy = safe_div(lone * base_moment + spread * float2(apart.x * apart.x - apart.y * apart.y, 2.0F * apart.x * apart.y), float2(whole)),
            .transmission = float4(cleared, insulating.mean(first.transmission.a, second.transmission.a)),
            .scattering = clear.mean(first.scattering, second.scattering),
            .transmission_depth = depth,
            .dispersion = clear.mean(first.dispersion, second.dispersion),
            .thickness = mean_depth(float2(first.thickness, second.thickness), seen.weights),
            .thin_wall = seen.mean(first.thin_wall, second.thin_wall),
            .subsurface = tint(diffusing, carrying(opaque), first.subsurface, second.subsurface),
            .subsurface_radius = diffusing.mean(first.subsurface_radius, second.subsurface_radius),
            .coat = tint(coated, seen, first.coat, second.coat),
            .coat_roughness = variance_roughness(coat_power),
            .coat_ior = coated.mean(first.coat_ior, second.coat_ior),
            .coat_anisotropy = safe_div(coat_turned.mean(first.coat_anisotropy, second.coat_anisotropy), float2(coat_power)),
            .coat_darkening = coated.mean(first.coat_darkening, second.coat_darkening),
            .coat_thickness = coated.mean(first.coat_thickness, second.coat_thickness),
            .fuzz_roughness = fuzzed.mean(first.fuzz_roughness, second.fuzz_roughness),
            .opacity = metal::mix(first.opacity, second.opacity, share),
            .fuzz = tint(fuzzed, seen, first.fuzz, second.fuzz),
            .film_thickness = filmed.mean(first.film_thickness, second.film_thickness),
            .film_ior = filmed.mean(first.film_ior, second.film_ior),
            .conductor_weight = carrying(metallic).mean(first.conductor_weight, second.conductor_weight),
            .film_weight = seen.mean(first.film_weight, second.film_weight),
            .emission = tint(carrying([](const shading_surface_properties& at) { return at.emission.a; }), seen, first.emission, second.emission),
            .haze = paired ? float4(safe_div(taken, float3(strongest)), strongest) : float4(shading_surface_properties_dielectric.haze),
            .fluorescence = tint(glowing, insulating, first.fluorescence, second.fluorescence),
            .fluorescence_band = first.fluorescence.a + second.fluorescence.a > 0.0F ? joined_band() : metal::mix(first.fluorescence_band, second.fluorescence_band, share),
            .fuzz_lean = fuzzed.mean(first.fuzz_lean, second.fuzz_lean),
            .metamerism = colored.mean(first.metamerism, second.metamerism),
            .haze_within = within,
            .film_on_coat = filmed.mean(first.film_on_coat, second.film_on_coat),
            .haze_lean = leaning.mean(first.haze_lean, second.haze_lean),
        };
    };
    return share <= 0.0F ? first : share >= 1.0F ? second : by_reference(blended);
}

#endif
