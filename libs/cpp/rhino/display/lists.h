#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

// --- [HOST_VALUES]

typedef int32_t RasmRhinoArrowType;

typedef uint8_t RasmRhinoAngleFormat;

typedef int32_t RasmRhinoPointStyle;

typedef int32_t RasmRhinoGradientType;

typedef uint8_t RasmRhinoFontWeight;

typedef uint8_t RasmRhinoFontStyle;

typedef uint8_t RasmRhinoFontStretch;

typedef uint8_t RasmRhinoTextHorizontalAlignment;

typedef uint8_t RasmRhinoTextVerticalAlignment;

typedef int32_t RasmRhinoControlHorizontalAlignment;

typedef int32_t RasmRhinoControlVerticalAlignment;

typedef int32_t RasmRhinoLightingSchema;

typedef int32_t RasmRhinoActiveSpace;

typedef uint32_t RasmRhinoObjectType;

// --- [PARAMETERS]

typedef enum RasmRhinoOperationKind : uint32_t {
    RasmRhinoOperationKindConstant,
    RasmRhinoOperationKindComponent,
    RasmRhinoOperationKindInitial,
    RasmRhinoOperationKindRequested,
    RasmRhinoOperationKindPlaced,
    RasmRhinoOperationKindState,
    RasmRhinoOperationKindModifier,
    RasmRhinoOperationKindPointSize,
    RasmRhinoOperationKindAdd,
    RasmRhinoOperationKindSubtract,
    RasmRhinoOperationKindMultiply,
    RasmRhinoOperationKindDivide,
    RasmRhinoOperationKindPower,
    RasmRhinoOperationKindLogarithm,
    RasmRhinoOperationKindMinimum,
    RasmRhinoOperationKindMaximum,
    RasmRhinoOperationKindLess,
    RasmRhinoOperationKindEqual,
    RasmRhinoOperationKindCosine,
    RasmRhinoOperationKindSine,
    RasmRhinoOperationKindArctangent,
} RasmRhinoOperationKind;

typedef enum RasmRhinoComponentFlags : uint32_t {
    RasmRhinoComponentFlagsNone = 0U,
    RasmRhinoComponentFlagsLogarithmic = 1U << 0U,
    RasmRhinoComponentFlagsAdaptive = 1U << 1U,
    RasmRhinoComponentFlagsLocked = 1U << 2U,
} RasmRhinoComponentFlags;

typedef enum RasmRhinoFormatKind : uint32_t {
    RasmRhinoFormatKindLength,
    RasmRhinoFormatKindAngle,
    RasmRhinoFormatKindNumber,
    RasmRhinoFormatKindSplit,
    RasmRhinoFormatKindItem,
} RasmRhinoFormatKind;

// --- [DRAGS]

typedef enum RasmRhinoMotionKind : uint32_t {
    RasmRhinoMotionKindTranslate,
    RasmRhinoMotionKindRotate,
    RasmRhinoMotionKindScale,
    RasmRhinoMotionKindAlong,
} RasmRhinoMotionKind;

typedef enum RasmRhinoRailFlags : uint32_t {
    RasmRhinoRailFlagsNone = 0U,
    RasmRhinoRailFlagsByLength = 1U << 0U,
    RasmRhinoRailFlagsLogarithmic = 1U << 1U,
} RasmRhinoRailFlags;

typedef enum RasmRhinoMotionFlags : uint32_t {
    RasmRhinoMotionFlagsNone = 0U,
    RasmRhinoMotionFlagsFollowsTangent = 1U << 0U,
} RasmRhinoMotionFlags;

typedef enum RasmRhinoConstraintKind : uint32_t {
    RasmRhinoConstraintKindNone,
    RasmRhinoConstraintKindLine,
    RasmRhinoConstraintKindArc,
    RasmRhinoConstraintKindCircle,
    RasmRhinoConstraintKindPlane,
    RasmRhinoConstraintKindSphere,
    RasmRhinoConstraintKindCylinder,
    RasmRhinoConstraintKindGeometry,
    RasmRhinoConstraintKindConstructionPlane,
    RasmRhinoConstraintKindTargetPlane,
    RasmRhinoConstraintKindVirtualPlane,
} RasmRhinoConstraintKind;

typedef enum RasmRhinoInputKind : uint32_t {
    RasmRhinoInputKindPassive,
    RasmRhinoInputKindPress,
    RasmRhinoInputKindChoose,
    RasmRhinoInputKindHold,
    RasmRhinoInputKindEnclose,
    RasmRhinoInputKindCarry,
} RasmRhinoInputKind;

typedef enum RasmRhinoDragFlags : uint32_t {
    RasmRhinoDragFlagsNone = 0U,
    RasmRhinoDragFlagsObjectSnap = 1U << 0U,
    RasmRhinoDragFlagsOrtho = 1U << 1U,
    RasmRhinoDragFlagsTrackingLine = 1U << 2U,
    RasmRhinoDragFlagsFrom = 1U << 3U,
    RasmRhinoDragFlagsTab = 1U << 4U,
    RasmRhinoDragFlagsCurveMarks = 1U << 5U,
    RasmRhinoDragFlagsThroughBase = 1U << 6U,
    RasmRhinoDragFlagsProjectsSnaps = 1U << 7U,
    RasmRhinoDragFlagsOffObject = 1U << 8U,
} RasmRhinoDragFlags;

// --- [STYLES]

typedef enum RasmRhinoStyleState : uint32_t {
    RasmRhinoStyleStateIdle,
    RasmRhinoStyleStateHover,
    RasmRhinoStyleStatePressed,
    RasmRhinoStyleStateSelected,
    RasmRhinoStyleStateFocused,
    RasmRhinoStyleStateDisabled,
    RasmRhinoStyleStateFaulted,
} RasmRhinoStyleState;

typedef enum RasmRhinoStyleFlags : uint32_t {
    RasmRhinoStyleFlagsNone = 0U,
    RasmRhinoStyleFlagsUppercase = 1U << 0U,
} RasmRhinoStyleFlags;

// --- [PRIMITIVES]

typedef enum RasmRhinoPrimitiveKind : uint32_t {
    RasmRhinoPrimitiveKindGeometry,
    RasmRhinoPrimitiveKindPoint,
    RasmRhinoPrimitiveKindSector,
    RasmRhinoPrimitiveKindPath,
    RasmRhinoPrimitiveKindRuler,
    RasmRhinoPrimitiveKindShape,
    RasmRhinoPrimitiveKindLabel,
    RasmRhinoPrimitiveKindImage,
    RasmRhinoPrimitiveKindObject,
} RasmRhinoPrimitiveKind;

typedef enum RasmRhinoReadoutKind : uint32_t {
    RasmRhinoReadoutKindText,
    RasmRhinoReadoutKindValue,
    RasmRhinoReadoutKindDisplacement,
} RasmRhinoReadoutKind;

typedef enum RasmRhinoShapeKind : uint32_t {
    RasmRhinoShapeKindBox,
    RasmRhinoShapeKindPlane,
    RasmRhinoShapeKindEllipsoid,
    RasmRhinoShapeKindCylinder,
} RasmRhinoShapeKind;

typedef enum RasmRhinoShapeFlags : uint32_t {
    RasmRhinoShapeFlagsNone = 0U,
    RasmRhinoShapeFlagsCapped = 1U << 0U,
    RasmRhinoShapeFlagsNormalForward = 1U << 1U,
    RasmRhinoShapeFlagsNormalBackward = 1U << 2U,
} RasmRhinoShapeFlags;

typedef enum RasmRhinoPathFlags : uint32_t {
    RasmRhinoPathFlagsNone = 0U,
    RasmRhinoPathFlagsInterpolated = 1U << 0U,
    RasmRhinoPathFlagsClosed = 1U << 1U,
} RasmRhinoPathFlags;

typedef enum RasmRhinoRulerFlags : uint32_t {
    RasmRhinoRulerFlagsNone = 0U,
    RasmRhinoRulerFlagsLabels = 1U << 0U,
    RasmRhinoRulerFlagsLeft = 1U << 1U,
    RasmRhinoRulerFlagsRight = 1U << 2U,
    RasmRhinoRulerFlagsFacesNormal = 1U << 3U,
    RasmRhinoRulerFlagsFacesPlane = 1U << 4U,
    RasmRhinoRulerFlagsAlignedLabels = 1U << 5U,
    RasmRhinoRulerFlagsSnaps = 1U << 6U,
} RasmRhinoRulerFlags;

// --- [PARTS]

typedef enum RasmRhinoFrameKind : uint32_t {
    RasmRhinoFrameKindModel,
    RasmRhinoFrameKindSized,
    RasmRhinoFrameKindFacing,
    RasmRhinoFrameKindScreen,
} RasmRhinoFrameKind;

typedef enum RasmRhinoPartFlags : uint32_t {
    RasmRhinoPartFlagsNone = 0U,
    RasmRhinoPartFlagsDisabled = 1U << 0U,
} RasmRhinoPartFlags;

typedef enum RasmRhinoPanelFlags : uint32_t {
    RasmRhinoPanelFlagsNone = 0U,
    RasmRhinoPanelFlagsFillsWidth = 1U << 0U,
    RasmRhinoPanelFlagsAtPointer = 1U << 1U,
} RasmRhinoPanelFlags;

typedef enum RasmRhinoCellKind : uint32_t {
    RasmRhinoCellKindRow,
    RasmRhinoCellKindDrawn,
    RasmRhinoCellKindEntry,
    RasmRhinoCellKindList,
} RasmRhinoCellKind;

// --- [LISTS]

typedef enum RasmRhinoPresenceFlags : uint32_t {
    RasmRhinoPresenceFlagsNone = 0U,
    RasmRhinoPresenceFlagsHidden = 1U << 0U,
    RasmRhinoPresenceFlagsDisabled = 1U << 1U,
    RasmRhinoPresenceFlagsFollows = 1U << 2U,
    RasmRhinoPresenceFlagsDark = 1U << 3U,
} RasmRhinoPresenceFlags;

typedef enum RasmRhinoConduitFlags : uint32_t {
    RasmRhinoConduitFlagsNone = 0U,
    RasmRhinoConduitFlagsExclusive = 1U << 0U,
    RasmRhinoConduitFlagsExtents = 1U << 1U,
} RasmRhinoConduitFlags;

typedef enum RasmRhinoDisplayEventKind : uint32_t {
    RasmRhinoDisplayEventKindMoved,
    RasmRhinoDisplayEventKindDropped,
    RasmRhinoDisplayEventKindRan,
    RasmRhinoDisplayEventKindCanceled,
    RasmRhinoDisplayEventKindTransformed,
    RasmRhinoDisplayEventKindRemoved,
    RasmRhinoDisplayEventKindDetached,
} RasmRhinoDisplayEventKind;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

// --- [PARAMETERS]

typedef struct RasmRhinoOperation {
    double constant;
    uint32_t component;
    uint32_t axis;
    RasmRhinoOperationKind kind;
    uint32_t reserved;
} RasmRhinoOperation;

typedef struct RasmRhinoScalar {
    double constant;
    RasmRhinoRange program;
} RasmRhinoScalar;

typedef struct RasmRhinoPlace {
    RasmRhinoScalar x;
    RasmRhinoScalar y;
    RasmRhinoScalar z;
} RasmRhinoPlace;

typedef struct RasmRhinoPiece {
    double radix;
    RasmRhinoRange separator;
    int32_t padding;
    uint32_t reserved;
} RasmRhinoPiece;

typedef struct RasmRhinoFormat {
    double factor;
    RasmRhinoRange items;
    RasmRhinoRange pieces;
    RasmRhinoRange suffix;
    RasmRhinoRange unset;
    int32_t digits;
    int32_t dimension;
    RasmRhinoFormatKind kind;
    RasmRhinoAngleFormat angle;
    uint8_t reserved[3];
} RasmRhinoFormat;

typedef struct RasmRhinoComponent {
    RasmRhinoInterval range;
    RasmRhinoInterval soft;
    double increment;
    double origin;
    RasmRhinoRange rest;
    uint32_t format;
    RasmRhinoComponentFlags flags;
} RasmRhinoComponent;

// --- [DRAGS]

typedef struct RasmRhinoRail {
    RasmRhinoScalar from;
    RasmRhinoScalar to;
    RasmRhinoRange places;
    uint32_t geometry;
    int32_t degree;
    RasmRhinoRailFlags flags;
    uint32_t reserved;
} RasmRhinoRail;

typedef struct RasmRhinoMotion {
    RasmRhinoPlane plane;
    RasmRhinoPlace origin;
    RasmRhinoRange spans;
    RasmRhinoRange components;
    uint32_t rail;
    uint32_t axes;
    RasmRhinoMotionKind kind;
    RasmRhinoMotionFlags flags;
} RasmRhinoMotion;

typedef union RasmRhinoConstraintData {
    RasmRhinoLine line;
    RasmRhinoArc arc;
    RasmRhinoCircle circle;
    RasmRhinoPlane plane;
    RasmRhinoSphere sphere;
    RasmRhinoCylinder cylinder;
    uint32_t geometry;
} RasmRhinoConstraintData;

typedef struct RasmRhinoConstraint {
    RasmRhinoConstraintData data;
    double offset;
    int32_t wire_density;
    int32_t face;
    RasmRhinoConstraintKind kind;
    uint32_t reserved;
} RasmRhinoConstraint;

typedef struct RasmRhinoJoin {
    RasmRhinoScalar when;
    uint32_t component;
    uint32_t reserved;
} RasmRhinoJoin;

typedef struct RasmRhinoDrag {
    RasmRhinoConstraint constraint;
    RasmRhinoObject base_object;
    RasmRhinoRange base;
    RasmRhinoRange distance;
    RasmRhinoRange motions;
    RasmRhinoRange limits;
    RasmRhinoRange joins;
    RasmRhinoRange snaps;
    RasmRhinoRange snap_points;
    RasmRhinoRange construction_points;
    RasmRhinoRange previews;
    RasmRhinoRange pressure;
    int32_t elevator;
    RasmRhinoDragFlags flags;
    uint32_t reserved;
} RasmRhinoDrag;

typedef struct RasmRhinoInput {
    double choice;
    RasmRhinoRange joins;
    RasmRhinoRange places;
    uint32_t drag;
    uint32_t component;
    uint32_t edit;
    uint32_t candidate_style;
    RasmRhinoObjectType onto;
    RasmRhinoInputKind kind;
} RasmRhinoInput;

// --- [STYLES]

typedef struct RasmRhinoStop {
    RasmRhinoScalar position;
    RasmRhinoRange color_components;
    RasmRhinoColor color;
    uint32_t reserved;
} RasmRhinoStop;

typedef struct RasmRhinoPaint {
    RasmRhinoScalar at;
    RasmRhinoRange stops;
    RasmRhinoRange color_components;
    RasmRhinoColor color;
    uint32_t reserved;
} RasmRhinoPaint;

typedef struct RasmRhinoTransition {
    double seconds;
    double x1;
    double y1;
    double x2;
    double y2;
} RasmRhinoTransition;

typedef struct RasmRhinoStateStyle {
    RasmRhinoPaint fill;
    RasmRhinoPaint stroke;
    RasmRhinoPaint ink;
    RasmRhinoPaint halo;
    RasmRhinoScalar width;
    RasmRhinoScalar opacity;
    RasmRhinoScalar extent;
    RasmRhinoScalar inner;
    RasmRhinoScalar corner;
    RasmRhinoScalar font_size;
    RasmRhinoTransition transition;
    double halo_width;
    double dash_on;
    double dash_off;
} RasmRhinoStateStyle;

typedef struct RasmRhinoShadow {
    RasmRhinoVector2d offset;
    double blur;
    RasmRhinoHandle image;
    uint32_t reserved;
} RasmRhinoShadow;

typedef struct RasmRhinoStyle {
    RasmRhinoStateStyle states[RasmRhinoStyleStateFaulted + 1];
    RasmRhinoPaint preview;
    RasmRhinoShadow shadow;
    RasmRhinoVector2d inset;
    RasmRhinoInterval fade;
    double gap;
    double pickbox_radius;
    double occluded_opacity;
    double inactive_opacity;
    double inactive_width;
    double ghosted_opacity;
    double tracking;
    uint32_t font;
    RasmRhinoPointStyle point_style;
    RasmRhinoStyleFlags flags;
    uint32_t reserved;
} RasmRhinoStyle;

typedef struct RasmRhinoFont {
    RasmRhinoRange family;
    RasmRhinoFontWeight weight;
    RasmRhinoFontStyle style;
    RasmRhinoFontStretch stretch;
    uint8_t reserved;
} RasmRhinoFont;

typedef struct RasmRhinoGradient {
    RasmRhinoPlace from;
    RasmRhinoPlace to;
    RasmRhinoScalar repeat;
    RasmRhinoRange stops;
    RasmRhinoGradientType type;
    uint32_t reserved;
} RasmRhinoGradient;

// --- [PRIMITIVES]

typedef struct RasmRhinoGraduation {
    double step;
    RasmRhinoRange marks;
    uint32_t divisions;
    uint32_t format;
} RasmRhinoGraduation;

typedef struct RasmRhinoReadoutRun {
    RasmRhinoScalar value;
    RasmRhinoRange text;
    uint32_t format;
    RasmRhinoReadoutKind kind;
} RasmRhinoReadoutRun;

typedef struct RasmRhinoSweep {
    RasmRhinoInterval horizontal;
    RasmRhinoInterval vertical;
    int32_t latitudes;
    int32_t longitudes;
    int32_t latitude_highlight;
    int32_t longitude_highlight;
} RasmRhinoSweep;

typedef struct RasmRhinoGeometryPrimitive {
    RasmRhinoRange texture;
    uint32_t geometry;
} RasmRhinoGeometryPrimitive;

typedef struct RasmRhinoSector {
    RasmRhinoPlane plane;
    RasmRhinoPlace origin;
    RasmRhinoScalar inner;
    RasmRhinoScalar outer;
    RasmRhinoScalar from;
    RasmRhinoScalar to;
    RasmRhinoArrowType start_arrow;
    RasmRhinoArrowType end_arrow;
} RasmRhinoSector;

typedef struct RasmRhinoPath {
    RasmRhinoRange places;
    RasmRhinoRange samples;
    RasmRhinoRange spans;
    int32_t degree;
    RasmRhinoArrowType start_arrow;
    RasmRhinoArrowType end_arrow;
    RasmRhinoPathFlags flags;
} RasmRhinoPath;

typedef struct RasmRhinoRuler {
    RasmRhinoPlane plane;
    RasmRhinoScalar drawn_from;
    RasmRhinoScalar drawn_to;
    RasmRhinoRange graduations;
    double spacing;
    double major;
    double medium;
    double minor;
    uint32_t rail;
    uint32_t label_style;
    RasmRhinoRulerFlags flags;
    uint32_t reserved;
} RasmRhinoRuler;

typedef struct RasmRhinoShape {
    RasmRhinoXform unit;
    RasmRhinoSweep sweep;
    RasmRhinoShapeKind kind;
    RasmRhinoShapeFlags flags;
} RasmRhinoShape;

typedef struct RasmRhinoLabel {
    RasmRhinoPlace at;
    RasmRhinoRange readout;
    RasmRhinoRange along;
    RasmRhinoVector2d offset;
    int32_t priority;
    RasmRhinoTextHorizontalAlignment horizontal;
    RasmRhinoTextVerticalAlignment vertical;
    uint8_t reserved[2];
} RasmRhinoLabel;

typedef struct RasmRhinoImage {
    RasmRhinoPlace at;
    RasmRhinoScalar width;
    RasmRhinoScalar height;
    RasmRhinoRange svg;
    RasmRhinoHandle image;
    uint32_t reserved;
} RasmRhinoImage;

typedef union RasmRhinoPrimitiveData {
    RasmRhinoGeometryPrimitive geometry;
    RasmRhinoPlace point;
    RasmRhinoSector sector;
    RasmRhinoPath path;
    RasmRhinoRuler ruler;
    RasmRhinoShape shape;
    RasmRhinoLabel label;
    RasmRhinoImage image;
    RasmRhinoUuid object;
} RasmRhinoPrimitiveData;

typedef struct RasmRhinoPrimitive {
    RasmRhinoPrimitiveData data;
    RasmRhinoRange fill;
    RasmRhinoPrimitiveKind kind;
    uint32_t reserved;
} RasmRhinoPrimitive;

// --- [PARTS]

typedef struct RasmRhinoPart {
    RasmRhinoPlane frame;
    RasmRhinoPlace origin;
    RasmRhinoPlace repeat_offset;
    RasmRhinoScalar shown;
    RasmRhinoScalar repeat;
    RasmRhinoScalar repeat_rotation;
    RasmRhinoInput input;
    RasmRhinoRange primitives;
    RasmRhinoRange motions;
    RasmRhinoRange readout;
    RasmRhinoRange tooltip;
    RasmRhinoRange step;
    RasmRhinoRange secondary;
    RasmRhinoRange projection;
    uint32_t group;
    uint32_t style;
    uint32_t readout_style;
    RasmRhinoFrameKind frame_kind;
    RasmRhinoPartFlags flags;
    uint32_t reserved;
} RasmRhinoPart;

typedef struct RasmRhinoCell {
    RasmRhinoScalar shown;
    RasmRhinoScalar extent;
    RasmRhinoRange parts;
    RasmRhinoRange text;
    RasmRhinoRange caption;
    RasmRhinoRange placeholder;
    uint32_t panel;
    uint32_t row;
    uint32_t column;
    uint32_t component;
    uint32_t edit;
    uint32_t style;
    RasmRhinoCellKind kind;
    uint32_t reserved;
} RasmRhinoCell;

typedef struct RasmRhinoSize2f {
    float width;
    float height;
} RasmRhinoSize2f;

typedef struct RasmRhinoPanel {
    RasmRhinoRange tracked;
    RasmRhinoRange dismissed;
    uint32_t style;
    float width;
    RasmRhinoSize2f inset;
    RasmRhinoControlHorizontalAlignment horizontal;
    RasmRhinoControlVerticalAlignment vertical;
    RasmRhinoPanelFlags flags;
} RasmRhinoPanel;

typedef struct RasmRhinoKeyEdit {
    uint32_t key;
    uint32_t modifiers;
    uint32_t edit;
} RasmRhinoKeyEdit;

// --- [LISTS]

typedef struct RasmRhinoDisplayList {
    const RasmRhinoComponent* _Nullable components;
    size_t component_count;
    const double* _Nullable values;
    size_t value_count;
    const RasmRhinoOperation* _Nullable operations;
    size_t operation_count;
    const RasmRhinoScalar* _Nullable scalars;
    size_t scalar_count;
    const RasmRhinoPiece* _Nullable pieces;
    size_t piece_count;
    const RasmRhinoFormat* _Nullable formats;
    size_t format_count;
    const RasmRhinoGraduation* _Nullable graduations;
    size_t graduation_count;
    const RasmRhinoStop* _Nullable stops;
    size_t stop_count;
    const RasmRhinoGradient* _Nullable gradients;
    size_t gradient_count;
    const RasmRhinoStyle* _Nullable styles;
    size_t style_count;
    const RasmRhinoFont* _Nullable fonts;
    size_t font_count;
    const RasmRhinoReadoutRun* _Nullable readout_runs;
    size_t readout_run_count;
    const RasmRhinoRail* _Nullable rails;
    size_t rail_count;
    const RasmRhinoMotion* _Nullable motions;
    size_t motion_count;
    const RasmRhinoJoin* _Nullable joins;
    size_t join_count;
    const RasmRhinoDrag* _Nullable drags;
    size_t drag_count;
    const RasmRhinoPrimitive* _Nullable primitives;
    size_t primitive_count;
    const RasmRhinoPart* _Nullable parts;
    size_t part_count;
    const RasmRhinoCell* _Nullable cells;
    size_t cell_count;
    const RasmRhinoPanel* _Nullable panels;
    size_t panel_count;
    const RasmRhinoKeyEdit* _Nullable keys;
    size_t key_count;
    const RasmRhinoUuid* _Nullable objects;
    size_t object_count;
    const RasmRhinoRange* _Nullable texts;
    size_t text_count;
    const uint16_t* _Nullable characters;
    size_t character_count;
    const void* _Nullable const* _Nullable geometries;
    size_t geometry_count;
    double refresh;
    double scale;
    RasmRhinoRange singular;
    RasmRhinoRange plural;
    RasmRhinoRange frame;
    RasmRhinoPresenceFlags presence;
    uint32_t alternate;
} RasmRhinoDisplayList;

typedef struct RasmRhinoConduit {
    RasmRhinoUuid viewport;
    const void* _Nullable lights;
    uint32_t document;
    RasmRhinoLightingSchema lighting;
    RasmRhinoActiveSpace space;
    RasmRhinoConduitFlags flags;
} RasmRhinoConduit;

#pragma clang diagnostic pop

typedef struct RasmRhinoDisplayEvent {
    const double* _Nullable values;
    const uint16_t* _Nullable text;
    void* _Nullable* _Nullable replacement;
    size_t value_count;
    size_t text_count;
    RasmRhinoXform xform;
    RasmRhinoPoint point;
    RasmRhinoObject object;
    uint32_t edit;
    RasmRhinoDisplayEventKind kind;
} RasmRhinoDisplayEvent;

typedef struct RasmRhinoDisplayCallbacks {
    RasmRhinoStatus (*on)(void* context, const RasmRhinoDisplayEvent* event);
    void (*released)(void* context);
    void* context;
} RasmRhinoDisplayCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_list_add(RasmRhinoSession* session, const RasmRhinoDisplayList* list, RasmRhinoDisplayCallbacks callbacks, RasmRhinoHandle* handle);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_list_define(RasmRhinoSession* session, RasmRhinoHandle handle, const RasmRhinoDisplayList* list);

[[gnu::nothrow]] RasmRhinoStatus
rasm_rhino_display_list_values_set(RasmRhinoSession* session, RasmRhinoHandle handle, uint32_t first, const double* _Nullable values, size_t count, RasmRhinoTransition transition);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_list_bounds_read(RasmRhinoSession* session, RasmRhinoHandle handle, RasmRhinoBoundingBox* bounds);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_list_draw(RasmRhinoSession* session, RasmRhinoHandle handle, void* pipeline);

[[gnu::nothrow]] RasmRhinoStatus rasm_rhino_display_conduit_add(RasmRhinoSession* session, RasmRhinoHandle list, const RasmRhinoConduit* conduit, RasmRhinoHandle* host);

RASM_RHINO_END
