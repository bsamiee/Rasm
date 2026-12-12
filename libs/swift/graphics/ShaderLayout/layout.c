#include "../../../cpp/graphics/vector/vector.h"
#include "effects.h"
#include "luma.h"
#include "overlays.h"
#include "ripple.h"
#include "theme.h"
#include "transitions.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

static constexpr unsigned rasm_metal_inline_buffer_limit = 4096U;

static_assert(sizeof(rasm_vector_tile_uniforms) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_vector_tile_uniforms) <= rasm_metal_inline_buffer_limit");
static_assert(sizeof(rasm_effect_uniforms) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_effect_uniforms) <= rasm_metal_inline_buffer_limit");
static_assert(sizeof(rasm_luma_reduce_result) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_luma_reduce_result) <= rasm_metal_inline_buffer_limit");
static_assert(sizeof(rasm_radial_menu_uniforms) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_radial_menu_uniforms) <= rasm_metal_inline_buffer_limit");
static_assert(sizeof(rasm_ripple_uniforms) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_ripple_uniforms) <= rasm_metal_inline_buffer_limit");
static_assert(sizeof(rasm_theme_uniforms) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_theme_uniforms) <= rasm_metal_inline_buffer_limit");
static_assert(sizeof(rasm_transition_uniforms) <= rasm_metal_inline_buffer_limit, "sizeof(rasm_transition_uniforms) <= rasm_metal_inline_buffer_limit");
