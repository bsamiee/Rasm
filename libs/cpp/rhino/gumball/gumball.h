#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HOST_VALUES]

typedef int32_t RasmRhinoGumballMode;

typedef int32_t RasmRhinoGumballScaleMode;

// --- [APPEARANCE]

typedef enum RasmRhinoGumballControlFlags : uint32_t {
    RasmRhinoGumballControlFlagsNone = 0U,
    RasmRhinoGumballControlFlagsRelocate = 1U << 0U,
    RasmRhinoGumballControlFlagsMenu = 1U << 1U,
    RasmRhinoGumballControlFlagsTranslateX = 1U << 2U,
    RasmRhinoGumballControlFlagsTranslateY = 1U << 3U,
    RasmRhinoGumballControlFlagsTranslateZ = 1U << 4U,
    RasmRhinoGumballControlFlagsTranslateXY = 1U << 5U,
    RasmRhinoGumballControlFlagsTranslateYZ = 1U << 6U,
    RasmRhinoGumballControlFlagsTranslateZX = 1U << 7U,
    RasmRhinoGumballControlFlagsRotateX = 1U << 8U,
    RasmRhinoGumballControlFlagsRotateY = 1U << 9U,
    RasmRhinoGumballControlFlagsRotateZ = 1U << 10U,
    RasmRhinoGumballControlFlagsScaleX = 1U << 11U,
    RasmRhinoGumballControlFlagsScaleY = 1U << 12U,
    RasmRhinoGumballControlFlagsScaleZ = 1U << 13U,
    RasmRhinoGumballControlFlagsExtrudeX = 1U << 14U,
    RasmRhinoGumballControlFlagsExtrudeY = 1U << 15U,
    RasmRhinoGumballControlFlagsExtrudeZ = 1U << 16U,
} RasmRhinoGumballControlFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoGumballSizes {
    int32_t radius;
    int32_t tip_length;
    int32_t tip_width;
    int32_t scale_handle_size;
    int32_t plane_location;
    int32_t plane_size;
    int32_t axis_thickness;
    int32_t arc_thickness;
    int32_t menu_ball_location;
    int32_t menu_ball_size;
    double plane_visibility_angle;
    int32_t extrude_ball_size;
} RasmRhinoGumballSizes;

typedef struct RasmRhinoGumballAppearance {
    RasmRhinoGumballSizes sizes;
    RasmRhinoColor x_axis_color;
    RasmRhinoColor y_axis_color;
    RasmRhinoColor z_axis_color;
    RasmRhinoColor menu_ball_color;
    RasmRhinoGumballControlFlags controls;
    int32_t free_translate;
    uint32_t cut_axes;
    uint32_t extend_axes;
} RasmRhinoGumballAppearance;

typedef struct RasmRhinoGumballFrame {
    RasmRhinoPlane plane;
    RasmRhinoVector scale_grip_distance;
    RasmRhinoGumballScaleMode scale_mode;
} RasmRhinoGumballFrame;

typedef struct RasmRhinoGumballDrag {
    RasmRhinoGumballFrame frame;
    RasmRhinoXform xform;
    RasmRhinoGumballMode mode;
    int32_t direction;
} RasmRhinoGumballDrag;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RasmRhinoStatus
rasm_rhino_gumball_frame_read(uint32_t document, const RasmRhinoUuid* _Nullable objects, size_t object_count, const RasmRhinoPlane* _Nullable plane, RasmRhinoGumballFrame* frame);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_gumball_drag(uint32_t document,
                                                         const RasmRhinoGumballAppearance* appearance,
                                                         const RasmRhinoUuid* _Nullable objects,
                                                         size_t object_count,
                                                         const RasmRhinoVector* _Nullable directions,
                                                         size_t direction_count,
                                                         RasmRhinoGumballDrag* drag);

RASM_RHINO_END
