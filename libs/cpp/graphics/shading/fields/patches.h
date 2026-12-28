#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "placement.h"
#ifdef __METAL_VERSION__
#include "gaussian_field.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "noise.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_patches {
    field_placement place SUBJECT(pattern);
    float reach PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance across the largest patches, in the lengths of its basis") SUBJECT(pattern);
    float finest PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance across the smallest specks. What a pixel hides of them still counts toward the share") SUBJECT(pattern);
    float exponent PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Power of frequency by which their energy falls. 2 gives every size an equal part, more leaves smoother borders") USUAL(1.0F, 5.0F)
        SUBJECT(pattern);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area they cover, met over an area many times their reach") SUBJECT(pattern);
    float rise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 for patches as dense at their border as inside, 1 for patches that begin at nothing and are full where they are thickest") SUBJECT(form);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a patch along the first axis of its place over its width, alike every way up to 1") USUAL(1.0F, 20.0F) SUBJECT(pattern);
    uint32_t seed MEANING("Draw of the patches");
#ifdef __METAL_VERSION__
    auto operator()(Dual_vector<3, 2> at) const -> Dual<2>;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_patches;

static_assert(sizeof(field_patches) == 56U && alignof(field_patches) == 4U && __builtin_offsetof(field_patches, reach) == 28U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto field_patches::operator()(const Dual_vector<3, 2> at) const -> Dual<2> {
    constexpr float highest = 3.5F;
    const auto formed = [&]() __attribute__((always_inline)) {
        const Dual<2> level = self_affine(at, reach * float3(metal::max(stretch, 1.0F), 1.0F, 1.0F), 0.5F * exponent - 1.0F, seed, finest).height;
        const float lifted = normal_quantile(metal::clamp(share, FLT_EPSILON, 1.0F - FLT_EPSILON));
        const auto even = [&] { return patches(level, share); };
        const auto graded = [&] { return min(positive_part(level + lifted) / (highest + metal::max(lifted, 0.5F - highest)), 1.0F); };
        return rise <= 0.0F ? even() : rise >= 1.0F ? graded() : mix(even(), graded(), rise);
    };
    return share > 0.0F && reach > 0.0F ? formed() : Dual<2>(0.0F);
}

template <typename Read>
[[gnu::always_inline]] inline auto field_patches::operator()(const Field_site at, const Read read) const -> Field_sample {
    return (*this)(place_duals(place(read.placed(at, place.basis))));
}

#endif
