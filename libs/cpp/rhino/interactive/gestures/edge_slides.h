#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_edge_slide {
    double amount;
    double smoothness;
    bool across;
    bool absolute;
    uint8_t reserved[6];
} rasm_rhino_edge_slide;

typedef struct rasm_rhino_edge_slide_track {
    rasm_rhino_point point;
    rasm_rhino_edge_slide slide;
    void* _Nullable geometry;
} rasm_rhino_edge_slide_track;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_edge_slider rasm_rhino_edge_slider;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_slider_create(const void* geometry,
    const int32_t* _Nullable edges,
    size_t edge_count,
    const int32_t* _Nullable vertices,
    size_t vertex_count,
    double minimum_edge_length,
    rasm_rhino_edge_slider* _Nullable* _Nonnull slider);

[[gnu::nothrow]] void rasm_rhino_edge_slider_destroy(rasm_rhino_edge_slider* _Nullable slider);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_slider_track(rasm_rhino_edge_slider* slider, rasm_rhino_point point, rasm_rhino_edge_slide slide, rasm_rhino_edge_slide_track* track);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_edge_slider_apply(rasm_rhino_edge_slider* slider, rasm_rhino_edge_slide slide, void* _Nullable* _Nonnull slid);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
