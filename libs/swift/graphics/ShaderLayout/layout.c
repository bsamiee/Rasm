#include "effects.h"
#include "luma.h"
#include "overlays.h"
#include "ripple.h"
#include "theme.h"
#include "transitions.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

static constexpr unsigned shader_metal_inline_buffer_limit = 4096U;

static_assert(sizeof(shader_effect_uniforms) <= shader_metal_inline_buffer_limit);
static_assert(sizeof(shader_luma_reduce_result) <= shader_metal_inline_buffer_limit);
static_assert(sizeof(shader_radial_menu_uniforms) <= shader_metal_inline_buffer_limit);
static_assert(sizeof(shader_ripple_uniforms) <= shader_metal_inline_buffer_limit);
static_assert(sizeof(shader_theme_uniforms) <= shader_metal_inline_buffer_limit);
static_assert(sizeof(shader_transition_uniforms) <= shader_metal_inline_buffer_limit);
