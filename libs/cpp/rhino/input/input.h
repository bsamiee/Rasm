#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoPickStyle {
    RasmRhinoPickStyleNone,
    RasmRhinoPickStylePointPick,
    RasmRhinoPickStyleWindowPick,
    RasmRhinoPickStyleCrossingPick,
} RasmRhinoPickStyle;

typedef enum RasmRhinoPickMode {
    RasmRhinoPickModeWireframe = 1,
    RasmRhinoPickModeShaded = 2,
} RasmRhinoPickMode;

typedef enum RasmRhinoSlideDirection {
    RasmRhinoSlideDirectionAcross,
    RasmRhinoSlideDirectionAlong,
} RasmRhinoSlideDirection;

typedef enum RasmRhinoSlideMeasure {
    RasmRhinoSlideMeasureAbsolute,
    RasmRhinoSlideMeasureProportional,
} RasmRhinoSlideMeasure;

typedef enum RasmRhinoSlideSide {
    RasmRhinoSlideSidePositive,
    RasmRhinoSlideSideNegative,
} RasmRhinoSlideSide;

typedef enum RasmRhinoPickFlagBits {
    RasmRhinoPickFlagBitsSubobjectSelection = 1U << 0U,
    RasmRhinoPickFlagBitsGroupSelection = 1U << 1U,
    RasmRhinoPickFlagBitsIgnoreSelectionState = 1U << 2U,
    RasmRhinoPickFlagBitsIgnoreLocking = 1U << 3U,
    RasmRhinoPickFlagBitsIgnoreVisibility = 1U << 4U,
} RasmRhinoPickFlagBits;

typedef uint32_t RasmRhinoPickFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoPickFilterHandle {
    RasmRhinoHandle handle;
} RasmRhinoPickFilterHandle;

typedef struct RasmRhinoEdgeSliderHandle {
    RasmRhinoHandle handle;
} RasmRhinoEdgeSliderHandle;

typedef struct RasmRhinoPickRules {
    uint32_t object_types;
    uint32_t geometry_attributes;
} RasmRhinoPickRules;

typedef struct RasmRhinoPickFilterEvent {
    RasmRhinoObject object;
    RasmRhinoPickFilterHandle filter;
    uint32_t view;
    RasmRhinoPickStyle style;
    RasmRhinoPickMode mode;
    RasmRhinoPickFlags flags;
} RasmRhinoPickFilterEvent;

typedef struct RasmRhinoPickFilterCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoPickFilterEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoPickFilterCallbacks;

typedef struct RasmRhinoEdgeSlide {
    double amount;
    double smoothness;
    RasmRhinoSlideDirection direction;
    RasmRhinoSlideMeasure measure;
} RasmRhinoEdgeSlide;

typedef struct RasmRhinoEdgeSliderPick {
    RasmRhinoPoint point;
    double edge_length;
    double offset;
    RasmRhinoSlideSide side;
} RasmRhinoEdgeSliderPick;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                                          RasmRhinoPickRules rules,
                                                                          const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                                          RasmRhinoPickFilterHandle* _Nonnull filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_edge_slider_add(RasmRhinoSession* _Nonnull session,
                                                                          const void* _Nonnull geometry,
                                                                          const int32_t* _Nullable edges,
                                                                          size_t edge_count,
                                                                          const int32_t* _Nullable vertices,
                                                                          size_t vertex_count,
                                                                          double minimum_edge_length,
                                                                          RasmRhinoEdgeSliderHandle* _Nonnull slider);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_edge_slider_pick(
    RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoPoint point, RasmRhinoSlideDirection direction, RasmRhinoEdgeSliderPick* _Nonnull pick);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_edge_slider_slide(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoEdgeSlide slide, void* _Nonnull geometry);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_input_edge_slider_remove(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider);

#ifdef __cplusplus
}
#endif
