#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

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

typedef enum RasmRhinoOperationKind {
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

typedef enum RasmRhinoComponentFlagBits {
    RasmRhinoComponentFlagBitsLogarithmic = 1U << 0U,
    RasmRhinoComponentFlagBitsAdaptive = 1U << 1U,
    RasmRhinoComponentFlagBitsLocked = 1U << 2U,
} RasmRhinoComponentFlagBits;

typedef uint32_t RasmRhinoComponentFlags;

typedef enum RasmRhinoFormatKind {
    RasmRhinoFormatKindLength,
    RasmRhinoFormatKindAngle,
    RasmRhinoFormatKindNumber,
    RasmRhinoFormatKindSplit,
    RasmRhinoFormatKindItem,
} RasmRhinoFormatKind;

// --- [DRAGS]

typedef enum RasmRhinoMotionKind {
    RasmRhinoMotionKindTranslate,
    RasmRhinoMotionKindRotate,
    RasmRhinoMotionKindScale,
    RasmRhinoMotionKindAlong,
} RasmRhinoMotionKind;

typedef enum RasmRhinoRailFlagBits {
    RasmRhinoRailFlagBitsByLength = 1U << 0U,
    RasmRhinoRailFlagBitsLogarithmic = 1U << 1U,
} RasmRhinoRailFlagBits;

typedef uint32_t RasmRhinoRailFlags;

typedef enum RasmRhinoMotionFlagBits {
    RasmRhinoMotionFlagBitsFollowsTangent = 1U << 0U,
} RasmRhinoMotionFlagBits;

typedef uint32_t RasmRhinoMotionFlags;

typedef enum RasmRhinoConstraintKind {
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

typedef enum RasmRhinoInputKind {
    RasmRhinoInputKindPassive,
    RasmRhinoInputKindPress,
    RasmRhinoInputKindChoose,
    RasmRhinoInputKindHold,
    RasmRhinoInputKindEnclose,
    RasmRhinoInputKindCarry,
} RasmRhinoInputKind;

typedef enum RasmRhinoDragFlagBits {
    RasmRhinoDragFlagBitsObjectSnap = 1U << 0U,
    RasmRhinoDragFlagBitsOrtho = 1U << 1U,
    RasmRhinoDragFlagBitsTrackingLine = 1U << 2U,
    RasmRhinoDragFlagBitsFrom = 1U << 3U,
    RasmRhinoDragFlagBitsTab = 1U << 4U,
    RasmRhinoDragFlagBitsCurveMarks = 1U << 5U,
    RasmRhinoDragFlagBitsThroughBase = 1U << 6U,
    RasmRhinoDragFlagBitsProjectsSnaps = 1U << 7U,
    RasmRhinoDragFlagBitsOffObject = 1U << 8U,
} RasmRhinoDragFlagBits;

typedef uint32_t RasmRhinoDragFlags;

// --- [STYLES]

typedef enum RasmRhinoStyleState {
    RasmRhinoStyleStateIdle,
    RasmRhinoStyleStateHover,
    RasmRhinoStyleStatePressed,
    RasmRhinoStyleStateSelected,
    RasmRhinoStyleStateFocused,
    RasmRhinoStyleStateDisabled,
    RasmRhinoStyleStateFaulted,
} RasmRhinoStyleState;

typedef enum RasmRhinoStyleFlagBits {
    RasmRhinoStyleFlagBitsUppercase = 1U << 0U,
} RasmRhinoStyleFlagBits;

typedef uint32_t RasmRhinoStyleFlags;

// --- [PRIMITIVES]

typedef enum RasmRhinoPrimitiveKind {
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

typedef enum RasmRhinoReadoutKind {
    RasmRhinoReadoutKindText,
    RasmRhinoReadoutKindValue,
    RasmRhinoReadoutKindDisplacement,
} RasmRhinoReadoutKind;

typedef enum RasmRhinoShapeKind {
    RasmRhinoShapeKindBox,
    RasmRhinoShapeKindPlane,
    RasmRhinoShapeKindEllipsoid,
    RasmRhinoShapeKindCylinder,
} RasmRhinoShapeKind;

typedef enum RasmRhinoShapeFlagBits {
    RasmRhinoShapeFlagBitsCapped = 1U << 0U,
    RasmRhinoShapeFlagBitsNormalForward = 1U << 1U,
    RasmRhinoShapeFlagBitsNormalBackward = 1U << 2U,
} RasmRhinoShapeFlagBits;

typedef uint32_t RasmRhinoShapeFlags;

typedef enum RasmRhinoPathFlagBits {
    RasmRhinoPathFlagBitsInterpolated = 1U << 0U,
    RasmRhinoPathFlagBitsClosed = 1U << 1U,
} RasmRhinoPathFlagBits;

typedef uint32_t RasmRhinoPathFlags;

typedef enum RasmRhinoRulerFlagBits {
    RasmRhinoRulerFlagBitsLabels = 1U << 0U,
    RasmRhinoRulerFlagBitsLeft = 1U << 1U,
    RasmRhinoRulerFlagBitsRight = 1U << 2U,
    RasmRhinoRulerFlagBitsFacesNormal = 1U << 3U,
    RasmRhinoRulerFlagBitsFacesPlane = 1U << 4U,
    RasmRhinoRulerFlagBitsAlignedLabels = 1U << 5U,
    RasmRhinoRulerFlagBitsSnaps = 1U << 6U,
} RasmRhinoRulerFlagBits;

typedef uint32_t RasmRhinoRulerFlags;

// --- [PARTS]

typedef enum RasmRhinoFrameKind {
    RasmRhinoFrameKindModel,
    RasmRhinoFrameKindSized,
    RasmRhinoFrameKindFacing,
    RasmRhinoFrameKindScreen,
} RasmRhinoFrameKind;

typedef enum RasmRhinoPartFlagBits {
    RasmRhinoPartFlagBitsDisabled = 1U << 0U,
} RasmRhinoPartFlagBits;

typedef uint32_t RasmRhinoPartFlags;

typedef enum RasmRhinoPanelFlagBits {
    RasmRhinoPanelFlagBitsFillsWidth = 1U << 0U,
    RasmRhinoPanelFlagBitsAtPointer = 1U << 1U,
} RasmRhinoPanelFlagBits;

typedef uint32_t RasmRhinoPanelFlags;

typedef enum RasmRhinoCellKind {
    RasmRhinoCellKindRow,
    RasmRhinoCellKindDrawn,
    RasmRhinoCellKindEntry,
    RasmRhinoCellKindList,
} RasmRhinoCellKind;

// --- [LISTS]

typedef enum RasmRhinoPresenceFlagBits {
    RasmRhinoPresenceFlagBitsHidden = 1U << 0U,
    RasmRhinoPresenceFlagBitsDisabled = 1U << 1U,
    RasmRhinoPresenceFlagBitsFollows = 1U << 2U,
    RasmRhinoPresenceFlagBitsDark = 1U << 3U,
} RasmRhinoPresenceFlagBits;

typedef uint32_t RasmRhinoPresenceFlags;

typedef enum RasmRhinoConduitFlagBits {
    RasmRhinoConduitFlagBitsExclusive = 1U << 0U,
    RasmRhinoConduitFlagBitsExtents = 1U << 1U,
} RasmRhinoConduitFlagBits;

typedef uint32_t RasmRhinoConduitFlags;

typedef enum RasmRhinoDisplayEventKind {
    RasmRhinoDisplayEventKindMoved,
    RasmRhinoDisplayEventKindDropped,
    RasmRhinoDisplayEventKindRan,
    RasmRhinoDisplayEventKindCanceled,
    RasmRhinoDisplayEventKindTransformed,
    RasmRhinoDisplayEventKindRemoved,
    RasmRhinoDisplayEventKindDetached,
} RasmRhinoDisplayEventKind;

// --- [CONSTANTS] -----------------------------------------------------------------------

enum {
    RasmRhinoStyleStateCount = 7,
};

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
    RasmRhinoScalar scale;
    RasmRhinoScalar opacity;
    RasmRhinoScalar extent;
    RasmRhinoScalar inner;
    RasmRhinoScalar corner;
    RasmRhinoScalar font_size;
    RasmRhinoTransition transition;
    float halo_width;
    float dash_on;
    float dash_off;
    uint32_t reserved;
} RasmRhinoStateStyle;

typedef struct RasmRhinoSize2f {
    float width;
    float height;
} RasmRhinoSize2f;

typedef struct RasmRhinoShadow {
    RasmRhinoHandle image;
    RasmRhinoSize2f offset;
    float blur;
} RasmRhinoShadow;

typedef struct RasmRhinoStyle {
    RasmRhinoStateStyle states[RasmRhinoStyleStateCount];
    RasmRhinoPaint preview;
    RasmRhinoShadow shadow;
    uint32_t font;
    float inset_x;
    float inset_y;
    float gap;
    float pickbox_radius;
    float occluded_opacity;
    float inactive_opacity;
    float inactive_width;
    float ghosted_opacity;
    float fade_low;
    float fade_high;
    float tracking;
    RasmRhinoPointStyle point_style;
    RasmRhinoStyleFlags flags;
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
    uint32_t rail;
    uint32_t label_style;
    float spacing;
    float major;
    float medium;
    float minor;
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
    RasmRhinoSize2f offset;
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

typedef struct RasmRhinoPanel {
    RasmRhinoRange tracked;
    RasmRhinoRange dismissed;
    uint32_t style;
    float width;
    float inset_x;
    float inset_y;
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
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoDisplayEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoDisplayCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_list_add(RasmRhinoSession* _Nonnull session,
                                                                     const RasmRhinoDisplayList* _Nonnull list,
                                                                     RasmRhinoDisplayCallbacks callbacks,
                                                                     RasmRhinoHandle* _Nonnull handle);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_list_define(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, const RasmRhinoDisplayList* _Nonnull list);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_display_list_values_set(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, uint32_t first, const double* _Nullable values, size_t count, RasmRhinoTransition transition);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_list_bounds_read(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, RasmRhinoBoundingBox* _Nonnull bounds);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_list_drag(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, uint32_t document);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_list_draw(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, void* _Nonnull pipeline);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_display_conduit_add(RasmRhinoSession* _Nonnull session,
                                                                        RasmRhinoHandle list,
                                                                        const RasmRhinoConduit* _Nonnull conduit,
                                                                        RasmRhinoHandle* _Nonnull host);

#ifdef __cplusplus
}
#endif
