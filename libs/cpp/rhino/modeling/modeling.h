#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoCurveForm {
    RasmRhinoCurveFormOpen,
    RasmRhinoCurveFormClosed,
} RasmRhinoCurveForm;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoRadiusSplineData {
    double t;
    double distance;
} RasmRhinoRadiusSplineData;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_modeling_radius_spline_make(RasmRhinoInterval domain, const RasmRhinoRadiusSplineData* _Nullable data, size_t count, RasmRhinoCurveForm form, void* _Nullable* _Nonnull spline);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_curve_offset_normal(
    const void* _Nonnull surface, const void* _Nonnull curve, const void* _Nonnull heights, const double* _Nullable parameters, size_t count, void* _Nullable* _Nonnull offset);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_surface_straighten(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull straightened);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_surface_linearize(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull linear);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_brep_straighten(const void* _Nonnull brep, double tolerance, void* _Nullable* _Nonnull straightened);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_modeling_faces_merge(const void* _Nonnull brep, int32_t face0, int32_t face1, double tolerance, double angle_tolerance, void* _Nullable* _Nonnull merged);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_modeling_topology_combine(const void* _Nonnull brep,
                                                                              const int32_t* _Nullable vertex_marks,
                                                                              size_t vertex_count,
                                                                              const int32_t* _Nullable edge_marks,
                                                                              size_t edge_count,
                                                                              double tolerance,
                                                                              void* _Nullable* _Nonnull combined);

#ifdef __cplusplus
}
#endif
