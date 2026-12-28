#pragma once

#include "graphics/shading/primitives.h"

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
