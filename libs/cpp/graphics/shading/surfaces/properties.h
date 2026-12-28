#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_surface_properties {
    simd_float4 base;
    simd_float4 conductor;
    packed_float3 edge;
    float diffuse_roughness;
    simd_float4 specular;
    float roughness;
    float ior;
    simd_float2 anisotropy;
    float haze_roughness;
    float retroreflection;
    simd_float2 haze_anisotropy;
    simd_float4 transmission;
    simd_float4 scattering;
    float transmission_depth;
    float dispersion;
    float thickness;
    float thin_wall;
    simd_float4 subsurface;
    simd_float4 subsurface_radius;
    simd_float4 coat;
    float coat_roughness;
    float coat_ior;
    simd_float2 coat_anisotropy;
    float coat_darkening;
    float coat_thickness;
    float fuzz_roughness;
    float opacity;
    simd_float4 fuzz;
    float film_thickness;
    float film_ior;
    float conductor_weight;
    float film_weight;
    simd_float4 emission;
    simd_float4 haze;
    simd_float4 fluorescence;
    simd_float2 fluorescence_band;
    simd_float2 fuzz_lean;
    simd_float4 metamerism;
    float haze_within;
    float reserved[3];
} metal_surface_properties;

static_assert(sizeof(metal_surface_properties) == 352U && alignof(metal_surface_properties) == 16U);
static_assert(__builtin_offsetof(metal_surface_properties, anisotropy) == 72U && __builtin_offsetof(metal_surface_properties, transmission) == 96U);
static_assert(__builtin_offsetof(metal_surface_properties, coat) == 176U && __builtin_offsetof(metal_surface_properties, emission) == 256U);
static_assert(__builtin_offsetof(metal_surface_properties, haze_anisotropy) == 88U && __builtin_offsetof(metal_surface_properties, fluorescence_band) == 304U
              && __builtin_offsetof(metal_surface_properties, metamerism) == 320U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET metal_surface_properties metal_surface_properties_dielectric = {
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

static inline float surface_index_reflect(const float index) {
    const float amplitude = (index - 1.0F) / (index + 1.0F);
    return amplitude * amplitude;
}

static inline float surface_reflectance_index(const float reflectance) {
    const float amplitude = __builtin_sqrtf(__builtin_fminf(reflectance, 0.999F));
    return (1.0F + amplitude) / (1.0F - amplitude);
}

static inline float surface_index_cover(const float index, const float coat, const float coat_index) {
    const float inward = index / coat_index;
    return index + (__builtin_fmaxf(inward, 1.0F / inward) - index) * coat;
}

// --- [HIGHLIGHT]

static inline float surface_anisotropy_stretch(const float anisotropy) {
    const float narrowing = (1.0F - anisotropy) * (1.0F - anisotropy);
    return (1.0F - narrowing) / (1.0F + narrowing);
}

static inline float surface_stretch_anisotropy(const float stretch) { return 1.0F - __builtin_sqrtf((1.0F - stretch) / (1.0F + stretch)); }

static inline float surface_roughness_narrow(const float roughness, const float stretch) { return roughness * __builtin_powf(1.0F - stretch, 0.25F); }

static inline float surface_roughness_elongate(const float roughness, const float stretch) {
    const float square = roughness * roughness;
    const float along = __builtin_fminf(square * __builtin_sqrtf(1.0F + stretch), 1.0F);
    const float across = square * __builtin_sqrtf(1.0F - stretch);
    return across < 1.0F ? __builtin_sqrtf(__builtin_fmaxf((along - across) / (1.0F - across), 0.0F)) : 0.0F;
}

static inline float surface_elongation_roughness(const float narrow, const float elongation) {
    const float across = narrow * narrow;
    const float along = across + (1.0F - across) * elongation * elongation;
    return __builtin_powf(0.5F * (along * along + across * across), 0.25F);
}

static inline float surface_elongation_stretch(const float narrow, const float elongation) {
    const float across = narrow * narrow;
    const float along = across + (1.0F - across) * elongation * elongation;
    const float whole = along * along + across * across;
    return whole > 0.0F ? (along * along - across * across) / whole : 0.0F;
}

static inline float surface_roughness_spread(const float roughness, const float variance, const float coat, const float coat_roughness) {
    const float square = roughness * roughness;
    const float above = coat_roughness * coat_roughness;
    const float hidden = square * square + variance;
    const float own = __builtin_powf(__builtin_fminf(hidden, 1.0F), 0.25F);
    const float widened = __builtin_powf(__builtin_fminf(hidden + 2.0F * above * above, 1.0F), 0.25F);
    return own + (widened - own) * coat;
}

static inline float surface_roughness_closer(const float own, const float seen, const float coat, const float above) {
    const float cube = own * own * own;
    const float widened = __builtin_powf(cube * own + above, 0.25F);
    const float rise = 1.0F - coat + (widened > 0.0F ? coat * cube / (widened * widened * widened) : coat);
    const float next = rise > 0.0F ? own - (own + (widened - own) * coat - seen) / rise : own;
    return __builtin_fminf(__builtin_fmaxf(next, 0.0F), seen);
}

static inline float surface_roughness_gather(const float roughness, const float coat, const float coat_roughness) {
    const float square = roughness * roughness;
    const float above = 2.0F * (coat_roughness * coat_roughness) * (coat_roughness * coat_roughness);
    const float full = __builtin_powf(__builtin_fmaxf(square * square - above, 0.0F), 0.25F);
    const float second = surface_roughness_closer(surface_roughness_closer(full, roughness, coat, above), roughness, coat, above);
    const float fourth = surface_roughness_closer(surface_roughness_closer(second, roughness, coat, above), roughness, coat, above);
    return surface_roughness_closer(surface_roughness_closer(fourth, roughness, coat, above), roughness, coat, above);
}

static inline float surface_fuzz_sheen(const float roughness) { return __builtin_powf(roughness, 2.5F); }

static inline float surface_sheen_fuzz(const float roughness) { return __builtin_powf(roughness, 0.4F); }

// --- [BODY]

static inline float surface_sheet_pass(const float thin_wall, const float subsurface, const float forward) { return thin_wall * subsurface * (0.5F + 0.5F * forward); }

static inline float surface_body_reflect(const float matte, const float scattered, const float subsurface, const float passed) {
    return passed < 1.0F ? ((1.0F - subsurface) * matte + (subsurface - passed) * scattered) / (1.0F - passed) : scattered;
}

static inline packed_float3 surface_color(const packed_float4 base, const packed_float4 conductor, const float conductor_weight, const packed_float4 haze, const float haze_within) {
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

static inline float surface_coat_trap(const float coat_index) { return 1.0F - (1.0F - surface_index_reflect(coat_index)) / (coat_index * coat_index); }

static inline float surface_coat_veil(const float substrate, const float tint, const float coat, const float darkening, const float trapped) {
    const float share = coat * darkening;
    const float dimmed = 1.0F - share + share * (1.0F - trapped) / (1.0F - trapped * __builtin_fminf(substrate, 1.0F));
    return dimmed * (1.0F - coat + coat * tint);
}

static inline float surface_coat_unveil(const float seen, const float tint, const float coat, const float darkening, const float trapped) {
    const float share = coat * darkening;
    const float filter = 1.0F - coat + coat * tint;
    const float light = filter > 0.0F ? seen / filter : 0.0F;
    const float linear = 1.0F - share * trapped + light * trapped;
    return 2.0F * light / (linear + __builtin_sqrtf(__builtin_fmaxf(linear * linear - 4.0F * (1.0F - share) * trapped * light, 0.0F)));
}

static inline float surface_coat_cover(const float coat, const float coat_index, const float target_index) {
    const float target = surface_index_reflect(target_index);
    return target > 0.0F ? __builtin_fminf(coat * surface_index_reflect(coat_index) / target, 1.0F) : 0.0F;
}

#ifdef __METAL_VERSION__

constexpr constant float least_lobe_distance = 0x1p-16F;
constexpr constant float half_height_variance = 8.0F * M_LN2_F;

static inline auto surface_color(const thread metal_surface_properties& surface) -> float3 {
    return float3(surface_color(packed_float4(surface.base), packed_float4(surface.conductor), surface.conductor_weight, packed_float4(surface.haze), surface.haze_within));
}

template <typename T>
static inline auto roughness_variance(const T roughness) -> T {
    return roughness * roughness * (roughness * roughness);
}

template <typename T>
static inline auto variance_roughness(const T variance) -> T {
    return metal::sqrt(metal::sqrt(variance));
}

static inline auto mixed_roughness(const float first, const float second, const float share) -> float {
    return variance_roughness(metal::mix(roughness_variance(first), roughness_variance(second), share));
}

static inline auto slope_moment(const float anisotropy, const float angle) -> float2 { return surface_anisotropy_stretch(anisotropy) * bearing(2.0F * angle); }

static inline auto dielectric_surface(const float3 color = metal_surface_properties_dielectric.base.rgb, const float roughness = metal_surface_properties_dielectric.roughness)
    -> metal_surface_properties {
    return with<&metal_surface_properties::base, &metal_surface_properties::roughness>(metal_surface_properties_dielectric, float4(color, metal_surface_properties_dielectric.base.a), roughness);
}

MEANING("A wider highlight on the face, the share of its shine it takes. A surface holds one second highlight, so where a flash from inside the body has it, that share returns as a pale "
        "veil") static inline auto
hazed(const metal_surface_properties surface, const float share, const float spread) -> metal_surface_properties {
    const float veil = share * surface.specular.a * surface_index_reflect(surface.ior);
    const auto veiled = [&] {
        return with<&metal_surface_properties::base, &metal_surface_properties::specular>(
            surface, float4(metal::mix(surface.base.rgb, float3(1.0F), veil), surface.base.a), float4(surface.specular.rgb, surface.specular.a * (1.0F - share)));
    };
    const auto widened = [&] {
        return with<&metal_surface_properties::haze, &metal_surface_properties::haze_roughness, &metal_surface_properties::haze_anisotropy, &metal_surface_properties::haze_within>(
            surface, float4(float3(1.0F), share), metal::mix(surface.roughness, 1.0F, spread), surface.anisotropy, 0.0F);
    };
    return surface.haze.a * surface.haze_within > 0.0F ? veiled() : widened();
}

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

struct Highlight {
    float share;
    float roughness;
    float2 moment;
};

[[gnu::always_inline]] static inline auto phase_mixed(const metal_surface_properties first, const metal_surface_properties second, const float share, const bool matched = false)
    -> metal_surface_properties {
    const auto blended = [&]() -> metal_surface_properties {
        const auto carrying = [&](const auto light) { return Mixture::of(share, {first.opacity * light(first), second.opacity * light(second)}); };
        const auto tint = [](const Mixture weighed, const Mixture reached, const float4 a, const float4 b) { return float4(weighed.mean(a.rgb, b.rgb), reached.mean(a.a, b.a)); };
        const auto dielectric = [](const thread metal_surface_properties& at) { return 1.0F - at.conductor.a; };
        const auto metallic = [](const thread metal_surface_properties& at) { return at.conductor.a; };
        const auto opaque = [&](const thread metal_surface_properties& at) { return dielectric(at) * (1.0F - at.transmission.a); };

        const auto seen = carrying([](const thread metal_surface_properties&) { return 1.0F; });
        const auto insulating = carrying(dielectric);
        const auto based = carrying([&](const thread metal_surface_properties& at) { return (opaque(at) + 0x1p-10F) * at.base.a; });
        const auto fuzzed = carrying([](const thread metal_surface_properties& at) { return at.fuzz.a; });
        const auto emitted = carrying([](const thread metal_surface_properties& at) { return at.emission.a; });
        const auto interface = carrying([&](const thread metal_surface_properties& at) { return dielectric(at) * at.specular.a; });
        const auto diffuse = carrying([&](const thread metal_surface_properties& at) { return opaque(at) * at.base.a * (1.0F - at.subsurface.a); });
        const auto clear = carrying([&](const thread metal_surface_properties& at) { return dielectric(at) * at.transmission.a; });
        const auto diffusing = carrying([&](const thread metal_surface_properties& at) { return opaque(at) * at.subsurface.a; });
        const auto coated = carrying([](const thread metal_surface_properties& at) { return at.coat.a; });
        const auto filmed = carrying([](const thread metal_surface_properties& at) { return at.film_weight; });
        const auto conducting = carrying([&](const thread metal_surface_properties& at) { return metallic(at) * at.conductor_weight; });
        const auto glowing = carrying([&](const thread metal_surface_properties& at) { return dielectric(at) * at.fluorescence.a; });

        const auto reflectance = [](const thread metal_surface_properties& at) {
            return metal::mix(at.specular.rgb * (at.specular.a * surface_index_reflect(at.ior)), at.conductor.rgb * at.conductor_weight, at.conductor.a);
        };
        const auto strength = [](const float3 color) { return metal::dot(color, float3(1.0F / 3.0F)); };
        const auto matte = [&](const thread metal_surface_properties& at) { return dielectric(at) * at.base.a * metal::max(strength(at.base.rgb), 0.0F); };
        const auto colored = carrying(matte);
        const auto edged = carrying([&](const thread metal_surface_properties& at) { return metallic(at) * at.conductor_weight + matte(at) * at.haze.a * at.haze_within; });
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
            const bool4 beyond = offsets * float3(offsets[0][outlier], offsets[1][outlier], offsets[2][outlier]) > least_lobe_distance;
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
            constexpr float2 foremost(0.9659F, 0.2588F);
            const float2 width = metal::max(float2(leading.roughness, following.roughness), least_lobe_distance);
            return metal::log(width.y / width.x) + metal::dot(leading.moment - following.moment, foremost) < 0.0F;
        };
        const bool turned_over = following.share > 0.0F && (leading.share <= 0.0F || (!joined.y && precedes()));
        const Highlight core = turned_over ? following : leading;
        const Highlight broad = turned_over ? leading : following;
        const bool paired = broad.share > 0.0F;
        const float4 outer = float4(joined == bool4(turned_over));
        const metal::float2x3 arriving(returned.weights.x * safe_div(colors[0], float3(bright.x), float3(1.0F)), returned.weights.y * safe_div(colors[1], float3(bright.y), float3(1.0F)));
        const float3 widened = arriving[0] * (outer.x * (1.0F - scattered[0]) + outer.z * scattered[0]) + arriving[1] * (outer.y * (1.0F - scattered[1]) + outer.w * scattered[1]);
        const float3 taken = safe_div(widened, arriving[0] + arriving[1]);
        const float strongest = metal::max3(taken.x, taken.y, taken.z);

        const auto coat_turned = Mixture{coated.weights * roughness_variance(float2(first.coat_roughness, second.coat_roughness))};
        const float coat_power = coat_turned.weights.x + coat_turned.weights.y;
        const float depth = clear.mean(first.transmission_depth, second.transmission_depth);
        const auto extinction = [](const thread metal_surface_properties& at) { return -metal::log(metal::max(at.transmission.rgb, FLT_MIN)) / at.transmission_depth; };
        const bool absorbing = metal::min(first.transmission_depth, second.transmission_depth) > 0.0F;
        const float3 cleared = absorbing ? metal::exp(-depth * clear.mean(extinction(first), extinction(second))) : clear.mean(first.transmission.rgb, second.transmission.rgb);
        const auto facing = [](const thread metal_surface_properties& at) { return metal::copysign(surface_index_reflect(at.ior), at.ior - 1.0F); };
        const float turned = interface.mean(facing(first), facing(second));
        const float amplitude = metal::copysign(metal::sqrt(metal::abs(turned)), turned);
        const auto joined_band = [&] {
            const float apart = first.fluorescence_band.x - second.fluorescence_band.x;
            const float spread = glowing.mean(first.fluorescence_band.y * first.fluorescence_band.y, second.fluorescence_band.y * second.fluorescence_band.y);
            return float2(glowing.mean(first.fluorescence_band.x, second.fluorescence_band.x), metal::sqrt(spread + half_height_variance * glowing.weights.x * glowing.weights.y * apart * apart));
        };

        return {
            .base = tint(based, insulating, first.base, second.base),
            .conductor = tint(conducting, seen, first.conductor, second.conductor),
            .edge = edged.mean(float3(first.edge), float3(second.edge)),
            .diffuse_roughness = diffuse.mean(first.diffuse_roughness, second.diffuse_roughness),
            .specular = tint(interface, insulating, first.specular, second.specular),
            .roughness = core.roughness,
            .ior = (1.0F + amplitude) / (1.0F - amplitude),
            .anisotropy = core.moment,
            .haze_roughness = paired ? broad.roughness : metal::mix(first.haze_roughness, second.haze_roughness, share),
            .retroreflection = mirrored.mean(first.retroreflection, second.retroreflection),
            .haze_anisotropy = paired ? broad.moment : metal::mix(first.haze_anisotropy, second.haze_anisotropy, share),
            .transmission = float4(cleared, insulating.mean(first.transmission.a, second.transmission.a)),
            .scattering = clear.mean(first.scattering, second.scattering),
            .transmission_depth = depth,
            .dispersion = clear.mean(first.dispersion, second.dispersion),
            .thickness = seen.mean(first.thickness, second.thickness),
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
            .emission = tint(emitted, seen, first.emission, second.emission),
            .haze = paired ? float4(safe_div(taken, float3(strongest)), strongest) : float4(metal_surface_properties_dielectric.haze),
            .fluorescence = tint(glowing, insulating, first.fluorescence, second.fluorescence),
            .fluorescence_band = first.fluorescence.a + second.fluorescence.a > 0.0F ? joined_band() : metal::mix(first.fluorescence_band, second.fluorescence_band, share),
            .fuzz_lean = fuzzed.mean(first.fuzz_lean, second.fuzz_lean),
            .metamerism = colored.mean(first.metamerism, second.metamerism),
            .haze_within = safe_div(flash, flash + mirrored.mean(first.haze.a * (1.0F - first.haze_within), second.haze.a * (1.0F - second.haze_within))),
        };
    };
    return share <= 0.0F ? first : share >= 1.0F ? second : blended();
}

#endif
