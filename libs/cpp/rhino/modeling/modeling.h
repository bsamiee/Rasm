#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoCurveForm {
    RasmRhinoCurveFormOpen,
    RasmRhinoCurveFormClosed,
} RasmRhinoCurveForm;

typedef enum RasmRhinoSlideDirection {
    RasmRhinoSlideDirectionAcross,
    RasmRhinoSlideDirectionAlong,
} RasmRhinoSlideDirection;

typedef enum RasmRhinoSlideOffsetMode {
    RasmRhinoSlideOffsetModeProportional,
    RasmRhinoSlideOffsetModeAbsolute,
} RasmRhinoSlideOffsetMode;

typedef enum RasmRhinoSlideSide {
    RasmRhinoSlideSidePositive,
    RasmRhinoSlideSideNegative,
} RasmRhinoSlideSide;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoRadiusSplineData {
    double t;
    double distance;
} RasmRhinoRadiusSplineData;

typedef struct RasmRhinoEdgeSliderPick {
    RasmRhinoPoint point;
    double edge_length;
    double offset;
    RasmRhinoSlideSide side;
} RasmRhinoEdgeSliderPick;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct RasmRhinoEdgeSlider RasmRhinoEdgeSlider;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CURVES]

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_modeling_radius_spline_make(RasmRhinoInterval domain, const RasmRhinoRadiusSplineData* _Nullable data, size_t count, RasmRhinoCurveForm form, void* _Nullable* _Nonnull spline);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_curve_offset_normal(const void* _Nonnull surface,
                                                                                 const void* _Nonnull curve,
                                                                                 const void* _Nonnull heights,
                                                                                 void* _Nullable* _Nonnull offset);

// --- [SURFACES]

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_surface_straighten(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull straightened);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_surface_linearize(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull linear);

// --- [BREPS]

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_brep_straighten(const void* _Nonnull brep, double tolerance, void* _Nullable* _Nonnull straightened);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_modeling_cylindrical_faces_merge(const void* _Nonnull brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_topology_combine(const void* _Nonnull brep,
                                                                              const int32_t* _Nullable vertex_marks,
                                                                              size_t vertex_count,
                                                                              const int32_t* _Nullable edge_marks,
                                                                              size_t edge_count,
                                                                              double tolerance,
                                                                              void* _Nullable* _Nonnull combined);

// --- [EDGE_SLIDERS]

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_edge_slider_create(const void* _Nonnull geometry,
                                                                                const int32_t* _Nullable edges,
                                                                                size_t edge_count,
                                                                                const int32_t* _Nullable vertices,
                                                                                size_t vertex_count,
                                                                                double minimum_edge_length,
                                                                                RasmRhinoEdgeSlider* _Nullable* _Nonnull slider);

__attribute__((nothrow)) void rasm_rhino_modeling_edge_slider_destroy(RasmRhinoEdgeSlider* _Nonnull slider);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_edge_slider_pick_read(const RasmRhinoEdgeSlider* _Nonnull slider,
                                                                                   RasmRhinoPoint point,
                                                                                   RasmRhinoSlideDirection direction,
                                                                                   RasmRhinoEdgeSliderPick* _Nonnull pick);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_edge_slider_slide(
    RasmRhinoEdgeSlider* _Nonnull slider, RasmRhinoSlideDirection direction, RasmRhinoSlideOffsetMode offset_mode, double amount, double smoothness, void* _Nullable* _Nonnull slid);

#ifdef __cplusplus
}
#endif
