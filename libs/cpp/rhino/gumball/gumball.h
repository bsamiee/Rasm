#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HOST_VALUES]

typedef int32_t RasmRhinoGumballMode;

typedef int32_t RasmRhinoGumballScaleMode;

// --- [APPEARANCE]

typedef enum RasmRhinoGumballControlBits {
    RasmRhinoGumballControlBitsRelocate = 1U << 0U,
    RasmRhinoGumballControlBitsMenu = 1U << 1U,
    RasmRhinoGumballControlBitsTranslateX = 1U << 2U,
    RasmRhinoGumballControlBitsTranslateY = 1U << 3U,
    RasmRhinoGumballControlBitsTranslateZ = 1U << 4U,
    RasmRhinoGumballControlBitsTranslateXY = 1U << 5U,
    RasmRhinoGumballControlBitsTranslateYZ = 1U << 6U,
    RasmRhinoGumballControlBitsTranslateZX = 1U << 7U,
    RasmRhinoGumballControlBitsRotateX = 1U << 8U,
    RasmRhinoGumballControlBitsRotateY = 1U << 9U,
    RasmRhinoGumballControlBitsRotateZ = 1U << 10U,
    RasmRhinoGumballControlBitsScaleX = 1U << 11U,
    RasmRhinoGumballControlBitsScaleY = 1U << 12U,
    RasmRhinoGumballControlBitsScaleZ = 1U << 13U,
    RasmRhinoGumballControlBitsExtrudeX = 1U << 14U,
    RasmRhinoGumballControlBitsExtrudeY = 1U << 15U,
    RasmRhinoGumballControlBitsExtrudeZ = 1U << 16U,
    RasmRhinoGumballControlBitsUvn = 1U << 17U,
} RasmRhinoGumballControlBits;

typedef uint32_t RasmRhinoGumballControls;

typedef enum RasmRhinoGumballFieldBits {
    RasmRhinoGumballFieldBitsCutAxis = 1U << 0U,
    RasmRhinoGumballFieldBitsExtendAxis = 1U << 1U,
    RasmRhinoGumballFieldBitsFreeTranslate = 1U << 2U,
    RasmRhinoGumballFieldBitsXAxisColor = 1U << 3U,
    RasmRhinoGumballFieldBitsYAxisColor = 1U << 4U,
    RasmRhinoGumballFieldBitsZAxisColor = 1U << 5U,
    RasmRhinoGumballFieldBitsMenuBallColor = 1U << 6U,
    RasmRhinoGumballFieldBitsRadius = 1U << 7U,
    RasmRhinoGumballFieldBitsTipLength = 1U << 8U,
    RasmRhinoGumballFieldBitsTipWidth = 1U << 9U,
    RasmRhinoGumballFieldBitsScaleHandleSize = 1U << 10U,
    RasmRhinoGumballFieldBitsPlaneLocation = 1U << 11U,
    RasmRhinoGumballFieldBitsPlaneSize = 1U << 12U,
    RasmRhinoGumballFieldBitsAxisThickness = 1U << 13U,
    RasmRhinoGumballFieldBitsArcThickness = 1U << 14U,
    RasmRhinoGumballFieldBitsMenuBallLocation = 1U << 15U,
    RasmRhinoGumballFieldBitsMenuBallSize = 1U << 16U,
    RasmRhinoGumballFieldBitsPlaneVisibilityAngle = 1U << 17U,
    RasmRhinoGumballFieldBitsExtrudeBallSize = 1U << 18U,
} RasmRhinoGumballFieldBits;

typedef uint32_t RasmRhinoGumballFields;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoGumballAppearance {
    RasmRhinoGumballControls shown;
    RasmRhinoGumballControls hidden;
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
    RasmRhinoGumballFields stated;
} RasmRhinoGumballAppearance;

typedef struct RasmRhinoGumballFrame {
    RasmRhinoPlane plane;
    RasmRhinoVector scale_grip_distance;
    RasmRhinoVector uvn[5];
    const RasmRhinoVector* _Nullable extraordinary;
    size_t extraordinary_count;
    int32_t active_extraordinary;
    RasmRhinoGumballScaleMode scale_mode;
    int8_t extend_axis;
} RasmRhinoGumballFrame;

typedef struct RasmRhinoGumballDrag {
    RasmRhinoGumballFrame frame;
    RasmRhinoXform xform;
    RasmRhinoGumballMode mode;
} RasmRhinoGumballDrag;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_gumball_frame_of(uint32_t document, const RasmRhinoUuid* _Nullable objects, size_t object_count, const RasmRhinoPlane* _Nullable plane, RasmRhinoGumballFrame* _Nonnull frame);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_gumball_drag(uint32_t document, const RasmRhinoGumballAppearance* _Nonnull appearance, const RasmRhinoUuid* _Nullable objects, size_t object_count, RasmRhinoGumballDrag* _Nonnull drag);

#ifdef __cplusplus
}
#endif
