#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum PairedTransitionField {
    paired_transition_field_direction,
    paired_transition_field_radial,
    paired_transition_field_clock,
    paired_transition_field_blinds,
    paired_transition_field_grid,
    paired_transition_field_noise,
    paired_transition_field_samples,
    paired_transition_field_texture,
    paired_transition_field_luminance,
    paired_transition_field_vector_noise
} PairedTransitionField;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct PairedTransitionUniforms {
    simd_float4 parameters;
    simd_float4 timing;
    simd_float4 fromRect;
    simd_float4 toRect;
    simd_float4 tint;
    simd_float4 ground;
    simd_uint2 fieldSize;
    float progress;
    uint32_t taps;
    PairedTransitionField field;
    uint32_t seed;
    uint32_t invert;
    uint32_t fieldPacking;
} PairedTransitionUniforms;

typedef struct TransitionShard {
    simd_float2 pivot;
    simd_float2 point;
    simd_float2 edge;
    simd_float2 velocity;
    float spin;
    float delay;
    simd_float2 opening;
} TransitionShard;

#ifdef __cplusplus
#define PAIR_LAYOUT_ASSERT static_assert
#else
#define PAIR_LAYOUT_ASSERT _Static_assert
#endif

PAIR_LAYOUT_ASSERT(sizeof(PairedTransitionUniforms) == 128U, "PairedTransitionUniforms size");
PAIR_LAYOUT_ASSERT(__alignof__(PairedTransitionUniforms) == 16U, "PairedTransitionUniforms alignment");
PAIR_LAYOUT_ASSERT(__builtin_offsetof(PairedTransitionUniforms, tint) == 64U, "PairedTransitionUniforms tint");
PAIR_LAYOUT_ASSERT(__builtin_offsetof(PairedTransitionUniforms, progress) == 104U, "PairedTransitionUniforms progress");
PAIR_LAYOUT_ASSERT(sizeof(TransitionShard) == 48U, "TransitionShard size");
PAIR_LAYOUT_ASSERT(__alignof__(TransitionShard) == 8U, "TransitionShard alignment");

#undef PAIR_LAYOUT_ASSERT
