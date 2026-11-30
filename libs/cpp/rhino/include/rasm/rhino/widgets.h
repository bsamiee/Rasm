#pragma once

#include <rasm/rhino/scripting.h>

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoWidgetPrimitiveKind {
    RasmRhinoWidgetPrimitiveKindLine,
    RasmRhinoWidgetPrimitiveKindArrow,
    RasmRhinoWidgetPrimitiveKindDottedLine,
    RasmRhinoWidgetPrimitiveKindArc,
    RasmRhinoWidgetPrimitiveKindCircle,
    RasmRhinoWidgetPrimitiveKindEllipse,
    RasmRhinoWidgetPrimitiveKindClippingPlane,
    RasmRhinoWidgetPrimitiveKindText,
    RasmRhinoWidgetPrimitiveKindPlaneTexture,
    RasmRhinoWidgetPrimitiveKindSphereTexture,
    RasmRhinoWidgetPrimitiveKindCylinderTexture,
    RasmRhinoWidgetPrimitiveKindCylinderCapTexture,
    RasmRhinoWidgetPrimitiveKindBox,
    RasmRhinoWidgetPrimitiveKindPlane,
    RasmRhinoWidgetPrimitiveKindCylinder,
    RasmRhinoWidgetPrimitiveKindEllipsoid,
    RasmRhinoWidgetPrimitiveKindAxes,
} RasmRhinoWidgetPrimitiveKind;

typedef enum RasmRhinoWidgetNormal {
    RasmRhinoWidgetNormalNone,
    RasmRhinoWidgetNormalForward,
    RasmRhinoWidgetNormalBackward,
    RasmRhinoWidgetNormalBoth,
} RasmRhinoWidgetNormal;

typedef enum RasmRhinoWidgetCap {
    RasmRhinoWidgetCapOpen,
    RasmRhinoWidgetCapCapped,
} RasmRhinoWidgetCap;

typedef enum RasmRhinoWidgetEnd {
    RasmRhinoWidgetEndBottom,
    RasmRhinoWidgetEndTop,
} RasmRhinoWidgetEnd;

typedef enum RasmRhinoWidgetGripKind {
    RasmRhinoWidgetGripKindStandard,
    RasmRhinoWidgetGripKindAngle,
    RasmRhinoWidgetGripKindSize,
    RasmRhinoWidgetGripKindHeight,
} RasmRhinoWidgetGripKind;

typedef enum RasmRhinoWidgetMotion {
    RasmRhinoWidgetMotionStays,
    RasmRhinoWidgetMotionFollows,
} RasmRhinoWidgetMotion;

typedef enum RasmRhinoWidgetLayout {
    RasmRhinoWidgetLayoutBox,
    RasmRhinoWidgetLayoutSphere,
    RasmRhinoWidgetLayoutCylinder,
    RasmRhinoWidgetLayoutPlaneUv,
    RasmRhinoWidgetLayoutPlaneUvw,
} RasmRhinoWidgetLayout;

typedef enum RasmRhinoWidgetEventKind {
    RasmRhinoWidgetEventKindTransformed,
    RasmRhinoWidgetEventKindDropped,
    RasmRhinoWidgetEventKindDeleted,
    RasmRhinoWidgetEventKindInterest,
} RasmRhinoWidgetEventKind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoWidgetHandle {
    RasmRhinoHandle handle;
} RasmRhinoWidgetHandle;

typedef struct RasmRhinoPhantomObjectHandle {
    RasmRhinoHandle handle;
} RasmRhinoPhantomObjectHandle;

typedef struct RasmRhinoWidgetStyle {
    RasmRhinoColor color;
    int32_t thickness;
    uint32_t pattern;
} RasmRhinoWidgetStyle;

typedef struct RasmRhinoWidgetSweep {
    RasmRhinoInterval horizontal;
    RasmRhinoInterval vertical;
    int32_t latitudes;
    int32_t longitudes;
    int32_t latitude_highlight;
    int32_t longitude_highlight;
} RasmRhinoWidgetSweep;

typedef struct RasmRhinoWidgetCorners {
    RasmRhinoPoint corner_a;
    RasmRhinoPoint corner_b;
    RasmRhinoPoint corner_c;
    RasmRhinoPoint corner_d;
} RasmRhinoWidgetCorners;

typedef struct RasmRhinoWidgetText {
    const void* _Nonnull text;
    RasmRhinoPlane plane;
    double height;
} RasmRhinoWidgetText;

typedef struct RasmRhinoWidgetPlaneTexture {
    RasmRhinoPlane plane;
    RasmRhinoInterval x;
    RasmRhinoInterval y;
    uint32_t texture;
    double transparency;
} RasmRhinoWidgetPlaneTexture;

typedef struct RasmRhinoWidgetSphereTexture {
    RasmRhinoSphere sphere;
    RasmRhinoInterval horizontal;
    RasmRhinoInterval vertical;
    uint32_t texture;
    double transparency;
} RasmRhinoWidgetSphereTexture;

typedef struct RasmRhinoWidgetCylinderTexture {
    RasmRhinoCylinder cylinder;
    RasmRhinoInterval horizontal;
    uint32_t texture;
    double transparency;
} RasmRhinoWidgetCylinderTexture;

typedef struct RasmRhinoWidgetCylinderCapTexture {
    RasmRhinoCylinder cylinder;
    RasmRhinoWidgetEnd end;
    uint32_t texture;
    double transparency;
} RasmRhinoWidgetCylinderCapTexture;

typedef struct RasmRhinoWidgetBox {
    RasmRhinoXform xform;
    const uint32_t* _Nullable textures;
    size_t texture_count;
} RasmRhinoWidgetBox;

typedef struct RasmRhinoWidgetPlane {
    RasmRhinoXform xform;
    RasmRhinoWidgetCap cap;
    RasmRhinoWidgetNormal normal;
    const uint32_t* _Nullable textures;
    size_t texture_count;
} RasmRhinoWidgetPlane;

typedef struct RasmRhinoWidgetCylinder {
    RasmRhinoXform xform;
    RasmRhinoWidgetCap cap;
    const RasmRhinoWidgetSweep* _Nullable sweep;
    const uint32_t* _Nullable textures;
    size_t texture_count;
} RasmRhinoWidgetCylinder;

typedef struct RasmRhinoWidgetEllipsoid {
    RasmRhinoXform xform;
    const RasmRhinoWidgetSweep* _Nullable sweep;
    const uint32_t* _Nullable textures;
    size_t texture_count;
} RasmRhinoWidgetEllipsoid;

typedef union RasmRhinoWidgetShape {
    RasmRhinoLine line;
    RasmRhinoLine arrow;
    RasmRhinoLine dotted_line;
    RasmRhinoArc arc;
    RasmRhinoCircle circle;
    RasmRhinoEllipse ellipse;
    RasmRhinoWidgetCorners clipping_plane;
    RasmRhinoWidgetText text;
    RasmRhinoWidgetPlaneTexture plane_texture;
    RasmRhinoWidgetSphereTexture sphere_texture;
    RasmRhinoWidgetCylinderTexture cylinder_texture;
    RasmRhinoWidgetCylinderCapTexture cylinder_cap_texture;
    RasmRhinoWidgetBox box;
    RasmRhinoWidgetPlane plane;
    RasmRhinoWidgetCylinder cylinder;
    RasmRhinoWidgetEllipsoid ellipsoid;
    RasmRhinoXform axes;
} RasmRhinoWidgetShape;

typedef struct RasmRhinoWidgetPrimitive {
    RasmRhinoWidgetPrimitiveKind kind;
    RasmRhinoWidgetShape shape;
    const RasmRhinoWidgetStyle* _Nullable style;
    RasmRhinoUuid object;
} RasmRhinoWidgetPrimitive;

typedef struct RasmRhinoWidgetGrip {
    RasmRhinoPoint location;
    uint32_t opposite;
    RasmRhinoWidgetGripKind kind;
    RasmRhinoConstraint constraint;
    const RasmRhinoPoint* _Nullable snap_points;
    size_t snap_point_count;
} RasmRhinoWidgetGrip;

typedef struct RasmRhinoWidgetDefinition {
    const RasmRhinoWidgetPrimitive* _Nullable primitives;
    size_t primitive_count;
    const RasmRhinoWidgetGrip* _Nullable grips;
    size_t grip_count;
    uint32_t origin;
    const void* _Nonnull const* _Nullable textures;
    size_t texture_count;
    double transparency;
    const RasmRhinoUuid* _Nullable associated;
    size_t associated_count;
    RasmRhinoWidgetMotion motion;
    const void* _Nonnull singular;
    const void* _Nonnull plural;
} RasmRhinoWidgetDefinition;

typedef struct RasmRhinoWidgetDrop {
    int32_t grip;
    RasmRhinoXform frame;
} RasmRhinoWidgetDrop;

typedef union RasmRhinoWidgetInput {
    RasmRhinoXform transformed;
    RasmRhinoWidgetDrop dropped;
    RasmRhinoUuid interest;
} RasmRhinoWidgetInput;

typedef struct RasmRhinoWidgetEvent {
    RasmRhinoWidgetEventKind kind;
    RasmRhinoObject object;
    RasmRhinoWidgetInput input;
    RasmRhinoXform* _Nonnull answer;
} RasmRhinoWidgetEvent;

typedef struct RasmRhinoWidgetCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoWidgetEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoWidgetCallbacks;

typedef struct RasmRhinoPhantomDefinition {
    const void* _Nonnull const* _Nullable curves;
    size_t curve_count;
    const RasmRhinoPoint* _Nullable points;
    size_t point_count;
    const void* _Nullable singular;
    const void* _Nullable plural;
} RasmRhinoPhantomDefinition;

typedef struct RasmRhinoPhantomCallbacks {
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoPhantomCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_widget_create(RasmRhinoSession* _Nonnull session,
                                                                          uint32_t document,
                                                                          const RasmRhinoWidgetDefinition* _Nonnull definition,
                                                                          RasmRhinoXform frame,
                                                                          RasmRhinoWidgetCallbacks callbacks,
                                                                          RasmRhinoWidgetHandle* _Nonnull widget,
                                                                          RasmRhinoUuid* _Nonnull id);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_widget_define(RasmRhinoSession* _Nonnull session, RasmRhinoWidgetHandle widget, const RasmRhinoWidgetDefinition* _Nonnull definition);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_widget_delete(RasmRhinoSession* _Nonnull session, RasmRhinoWidgetHandle widget);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_widget_find(RasmRhinoObject object, void* _Nonnull widgets);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_widget_frame(RasmRhinoObject widget, RasmRhinoXform* _Nonnull frame);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_grip_layout(RasmRhinoWidgetLayout layout, void* _Nonnull points);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* _Nonnull session,
                                                                               uint32_t document,
                                                                               const RasmRhinoPhantomDefinition* _Nonnull definition,
                                                                               RasmRhinoPhantomCallbacks callbacks,
                                                                               RasmRhinoPhantomObjectHandle* _Nonnull phantom,
                                                                               RasmRhinoUuid* _Nonnull id);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_phantom_object_define(RasmRhinoSession* _Nonnull session,
                                                                                  RasmRhinoPhantomObjectHandle phantom,
                                                                                  const RasmRhinoPhantomDefinition* _Nonnull definition);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_widgets_phantom_object_delete(RasmRhinoSession* _Nonnull session, RasmRhinoPhantomObjectHandle phantom);

#ifdef __cplusplus
}
#endif
