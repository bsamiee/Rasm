#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_radius_spline_data {
    double t;
    double distance;
} rasm_rhino_radius_spline_data;

typedef struct rasm_rhino_edge_slider_pick {
    rasm_rhino_point point;
    double amount;
} rasm_rhino_edge_slider_pick;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_edge_slider rasm_rhino_edge_slider;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURVES]

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_modeling_curve_offset_normal(const void* surface, const void* curve, const rasm_rhino_radius_spline_data* _Nullable heights, size_t count, void* _Nullable* _Nonnull offset);

// --- [SURFACES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_surface_straighten(const void* surface, double tolerance, void* _Nullable* _Nonnull straightened);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_surface_linearize(const void* surface, double tolerance, void* _Nullable* _Nonnull linear);

// --- [BREPS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_brep_straighten(const void* brep, double tolerance, void* _Nullable* _Nonnull straightened);

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_modeling_cylindrical_faces_merge(const void* brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_topology_combine(
    const void* brep, const int32_t* _Nullable vertex_marks, size_t vertex_count, const int32_t* _Nullable edge_marks, size_t edge_count, double tolerance, void* _Nullable* _Nonnull combined);

// --- [EDGE_SLIDERS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_modeling_edge_slider_create(const void* geometry,
                                                                          const int32_t* _Nullable edges,
                                                                          size_t edge_count,
                                                                          const int32_t* _Nullable vertices,
                                                                          size_t vertex_count,
                                                                          double minimum_edge_length,
                                                                          rasm_rhino_edge_slider* _Nullable* _Nonnull slider);

[[gnu::nothrow]] void rasm_rhino_modeling_edge_slider_destroy(rasm_rhino_edge_slider* slider);

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_modeling_edge_slider_pick_read(const rasm_rhino_edge_slider* slider, rasm_rhino_point point, uint8_t across, uint8_t absolute, rasm_rhino_edge_slider_pick* pick);

[[gnu::nothrow]] rasm_rhino_status
rasm_rhino_modeling_edge_slider_slide(rasm_rhino_edge_slider* slider, uint8_t across, uint8_t absolute, double amount, double smoothness, void* _Nullable* _Nonnull slid);

RASM_RHINO_END
