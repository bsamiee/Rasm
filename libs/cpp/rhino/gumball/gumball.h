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

typedef enum RasmRhinoGumballControlFlagBits {
    RasmRhinoGumballControlFlagBitsRelocate = 1U << 0U,
    RasmRhinoGumballControlFlagBitsMenu = 1U << 1U,
    RasmRhinoGumballControlFlagBitsTranslateX = 1U << 2U,
    RasmRhinoGumballControlFlagBitsTranslateY = 1U << 3U,
    RasmRhinoGumballControlFlagBitsTranslateZ = 1U << 4U,
    RasmRhinoGumballControlFlagBitsTranslateXY = 1U << 5U,
    RasmRhinoGumballControlFlagBitsTranslateYZ = 1U << 6U,
    RasmRhinoGumballControlFlagBitsTranslateZX = 1U << 7U,
    RasmRhinoGumballControlFlagBitsRotateX = 1U << 8U,
    RasmRhinoGumballControlFlagBitsRotateY = 1U << 9U,
    RasmRhinoGumballControlFlagBitsRotateZ = 1U << 10U,
    RasmRhinoGumballControlFlagBitsScaleX = 1U << 11U,
    RasmRhinoGumballControlFlagBitsScaleY = 1U << 12U,
    RasmRhinoGumballControlFlagBitsScaleZ = 1U << 13U,
    RasmRhinoGumballControlFlagBitsExtrudeX = 1U << 14U,
    RasmRhinoGumballControlFlagBitsExtrudeY = 1U << 15U,
    RasmRhinoGumballControlFlagBitsExtrudeZ = 1U << 16U,
    RasmRhinoGumballControlFlagBitsUvn = 1U << 17U,
} RasmRhinoGumballControlFlagBits;

typedef uint32_t RasmRhinoGumballControlFlags;

typedef enum RasmRhinoGumballFieldFlagBits {
    RasmRhinoGumballFieldFlagBitsCutAxis = 1U << 0U,
    RasmRhinoGumballFieldFlagBitsExtendAxis = 1U << 1U,
    RasmRhinoGumballFieldFlagBitsFreeTranslate = 1U << 2U,
    RasmRhinoGumballFieldFlagBitsXAxisColor = 1U << 3U,
    RasmRhinoGumballFieldFlagBitsYAxisColor = 1U << 4U,
    RasmRhinoGumballFieldFlagBitsZAxisColor = 1U << 5U,
    RasmRhinoGumballFieldFlagBitsMenuBallColor = 1U << 6U,
    RasmRhinoGumballFieldFlagBitsRadius = 1U << 7U,
    RasmRhinoGumballFieldFlagBitsTipLength = 1U << 8U,
    RasmRhinoGumballFieldFlagBitsTipWidth = 1U << 9U,
    RasmRhinoGumballFieldFlagBitsScaleHandleSize = 1U << 10U,
    RasmRhinoGumballFieldFlagBitsPlaneLocation = 1U << 11U,
    RasmRhinoGumballFieldFlagBitsPlaneSize = 1U << 12U,
    RasmRhinoGumballFieldFlagBitsAxisThickness = 1U << 13U,
    RasmRhinoGumballFieldFlagBitsArcThickness = 1U << 14U,
    RasmRhinoGumballFieldFlagBitsMenuBallLocation = 1U << 15U,
    RasmRhinoGumballFieldFlagBitsMenuBallSize = 1U << 16U,
    RasmRhinoGumballFieldFlagBitsPlaneVisibilityAngle = 1U << 17U,
    RasmRhinoGumballFieldFlagBitsExtrudeBallSize = 1U << 18U,
} RasmRhinoGumballFieldFlagBits;

typedef uint32_t RasmRhinoGumballFieldFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoGumballAppearance {
    RasmRhinoGumballControlFlags shown;
    RasmRhinoGumballControlFlags hidden;
    int8_t cut_axis;
    int8_t extend_axis;
    int32_t free_translate;
    RasmRhinoColor x_axis_color;
    RasmRhinoColor y_axis_color;
    RasmRhinoColor z_axis_color;
    RasmRhinoColor menu_ball_color;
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
    RasmRhinoGumballFieldFlags stated;
} RasmRhinoGumballAppearance;

typedef struct RasmRhinoGumballFrame {
    RasmRhinoPlane plane;
    RasmRhinoVector scale_grip_distance;
    RasmRhinoVector uvn[5];
    int32_t active_extraordinary;
    RasmRhinoGumballScaleMode scale_mode;
} RasmRhinoGumballFrame;

typedef struct RasmRhinoGumballDrag {
    RasmRhinoGumballFrame frame;
    RasmRhinoXform xform;
    RasmRhinoGumballMode mode;
} RasmRhinoGumballDrag;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_gumball_frame_read(uint32_t document, const RasmRhinoUuid* _Nullable objects, size_t object_count, const RasmRhinoPlane* _Nullable plane, RasmRhinoGumballFrame* frame);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_gumball_drag(uint32_t document,
                                                                 const RasmRhinoGumballAppearance* appearance,
                                                                 const RasmRhinoUuid* _Nullable objects,
                                                                 size_t object_count,
                                                                 const RasmRhinoVector* _Nullable extraordinary,
                                                                 size_t extraordinary_count,
                                                                 RasmRhinoGumballDrag* drag);

RASM_RHINO_END
