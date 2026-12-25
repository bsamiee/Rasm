#include "coverage.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/shading/instantiation.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool filtering [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Covered_pair {
    Picture first;
    Picture second;
    Picture_pair held;
    metal::texture2d<half> mask;
    float2 extent;

    auto map(const float2 uv) const -> float4 { return held.map(uv); }

    auto coverage(const shader_coverage field, const float2 uv) const -> float {
        return !metal::is_null_texture(held.field.image) ? coverage_value(field, map(uv).x) : covered(field, {float4(float2(0.0F), extent), uv * extent, 1.0F, metal_display_encoding_linear_srgb, mask}, [&] { return first(uv); });
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition>
[[kernel]] void covered_transition(
    const Transition_textures textures, const metal::texture2d<half> mask [[texture(6)]], const device Transition& settings [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const Picture_pair pair = textures.pictures(settings.frame, is_function_constant_defined(filtering) && filtering);
    textures.written(pixel, settings.frame, settings, Covered_pair{pair.first, pair.second, pair, mask, textures.extent()});
}

INSTANTIATE_KERNEL("transition_order_covered", covered_transition, shader_order_transition);
INSTANTIATE_KERNEL("transition_prism_covered", covered_transition, shader_prism_transition);
