#pragma once

#include "rhino/runtime/runtime.h"

#ifdef __cplusplus
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmRhinoUserInterfaceKind {
    RasmRhinoUserInterfaceKindObject,
    RasmRhinoUserInterfaceKindGrip,
    RasmRhinoUserInterfaceKindDirectionGrip,
    RasmRhinoUserInterfaceKindRotationGrip,
    RasmRhinoUserInterfaceKindTextDot,
    RasmRhinoUserInterfaceKindTextBox,
} RasmRhinoUserInterfaceKind;

typedef enum RasmRhinoUserInterfaceEventKind {
    RasmRhinoUserInterfaceEventKindMouseEnter,
    RasmRhinoUserInterfaceEventKindMouseLeave,
    RasmRhinoUserInterfaceEventKindMouseDown,
    RasmRhinoUserInterfaceEventKindMouseMove,
    RasmRhinoUserInterfaceEventKindMouseUp,
    RasmRhinoUserInterfaceEventKindMouseClick,
    RasmRhinoUserInterfaceEventKindMouseDoubleClick,
    RasmRhinoUserInterfaceEventKindMouseWheel,
    RasmRhinoUserInterfaceEventKindTrackpadScroll,
    RasmRhinoUserInterfaceEventKindDrag,
    RasmRhinoUserInterfaceEventKindRotationDrag,
    RasmRhinoUserInterfaceEventKindKeyDown,
    RasmRhinoUserInterfaceEventKindCharacter,
    RasmRhinoUserInterfaceEventKindKeyboardFocusGained,
    RasmRhinoUserInterfaceEventKindKeyboardFocusLost,
    RasmRhinoUserInterfaceEventKindRunCommand,
    RasmRhinoUserInterfaceEventKindTextChanged,
    RasmRhinoUserInterfaceEventKindTextCommitted,
    RasmRhinoUserInterfaceEventKindEditCanceled,
} RasmRhinoUserInterfaceEventKind;

typedef enum RasmRhinoMouseButton {
    RasmRhinoMouseButtonNone,
    RasmRhinoMouseButtonLeft,
    RasmRhinoMouseButtonRight,
    RasmRhinoMouseButtonMiddle,
    RasmRhinoMouseButtonX,
} RasmRhinoMouseButton;

typedef enum RasmRhinoCommandStyle {
    RasmRhinoCommandStyleInteractive,
    RasmRhinoCommandStyleScript,
    RasmRhinoCommandStyleBatch,
} RasmRhinoCommandStyle;

typedef enum RasmRhinoCommandResult {
    RasmRhinoCommandResultSuccess = 0,
    RasmRhinoCommandResultCancel = 1,
    RasmRhinoCommandResultNothing = 2,
    RasmRhinoCommandResultFailure = 3,
    RasmRhinoCommandResultUnknownCommand = 4,
    RasmRhinoCommandResultCancelModelessDialog = 5,
    RasmRhinoCommandResultExitRhino = 0x0FFFFFFF,
} RasmRhinoCommandResult;

typedef enum RasmRhinoAnimationStyle {
    RasmRhinoAnimationStyleLinear,
    RasmRhinoAnimationStyleEaseIn,
    RasmRhinoAnimationStyleEaseOut,
    RasmRhinoAnimationStyleEaseInOut,
} RasmRhinoAnimationStyle;

typedef enum RasmRhinoFocusReason {
    RasmRhinoFocusReasonUnknown,
    RasmRhinoFocusReasonPointer,
    RasmRhinoFocusReasonNavigation,
} RasmRhinoFocusReason;

typedef enum RasmRhinoFocusChange {
    RasmRhinoFocusChangeTake,
    RasmRhinoFocusChangeRelease,
    RasmRhinoFocusChangeNext,
    RasmRhinoFocusChangePrevious,
} RasmRhinoFocusChange;

typedef enum RasmRhinoViewportBinding {
    RasmRhinoViewportBindingNone,
    RasmRhinoViewportBindingActiveViewport,
    RasmRhinoViewportBindingViewport,
} RasmRhinoViewportBinding;

typedef enum RasmRhinoGripShape {
    RasmRhinoGripShapeCircle,
    RasmRhinoGripShapeSquare,
    RasmRhinoGripShapeTriangle,
    RasmRhinoGripShapeX,
} RasmRhinoGripShape;

typedef enum RasmRhinoControlHorizontalAlignment {
    RasmRhinoControlHorizontalAlignmentLeft,
    RasmRhinoControlHorizontalAlignmentCenter,
    RasmRhinoControlHorizontalAlignmentRight,
    RasmRhinoControlHorizontalAlignmentStretch,
} RasmRhinoControlHorizontalAlignment;

typedef enum RasmRhinoControlVerticalAlignment {
    RasmRhinoControlVerticalAlignmentTop,
    RasmRhinoControlVerticalAlignmentCenter,
    RasmRhinoControlVerticalAlignmentBottom,
    RasmRhinoControlVerticalAlignmentStretch,
} RasmRhinoControlVerticalAlignment;

typedef enum RasmRhinoClipboardEdit {
    RasmRhinoClipboardEditCopy,
    RasmRhinoClipboardEditCut,
    RasmRhinoClipboardEditPaste,
} RasmRhinoClipboardEdit;

typedef enum RasmRhinoGripFlagBits {
    RasmRhinoGripFlagBitsObjectSnap = 1U << 0U,
    RasmRhinoGripFlagBitsObjectSnapCursors = 1U << 1U,
    RasmRhinoGripFlagBitsOnObjectCursors = 1U << 2U,
} RasmRhinoGripFlagBits;

typedef uint32_t RasmRhinoGripFlags;

typedef enum RasmRhinoDirectionGripFlagBits {
    RasmRhinoDirectionGripFlagBitsOneWay = 1U << 0U,
    RasmRhinoDirectionGripFlagBitsGripPointVisible = 1U << 1U,
} RasmRhinoDirectionGripFlagBits;

typedef uint32_t RasmRhinoDirectionGripFlags;

typedef enum RasmRhinoRotationGripFlagBits {
    RasmRhinoRotationGripFlagBitsGripPointVisible = 1U << 0U,
} RasmRhinoRotationGripFlagBits;

typedef uint32_t RasmRhinoRotationGripFlags;

typedef enum RasmRhinoTextBoxFlagBits {
    RasmRhinoTextBoxFlagBitsReadOnly = 1U << 0U,
} RasmRhinoTextBoxFlagBits;

typedef uint32_t RasmRhinoTextBoxFlags;

typedef enum RasmRhinoUserInterfaceFlagBits {
    RasmRhinoUserInterfaceFlagBitsVisible = 1U << 0U,
} RasmRhinoUserInterfaceFlagBits;

typedef uint32_t RasmRhinoUserInterfaceFlags;

typedef enum RasmRhinoUserInterfaceStateFlagBits {
    RasmRhinoUserInterfaceStateFlagBitsMouseCapture = 1U << 0U,
    RasmRhinoUserInterfaceStateFlagBitsKeyboardFocus = 1U << 1U,
    RasmRhinoUserInterfaceStateFlagBitsMouseWheel = 1U << 2U,
    RasmRhinoUserInterfaceStateFlagBitsTrackpadScroll = 1U << 3U,
} RasmRhinoUserInterfaceStateFlagBits;

typedef uint32_t RasmRhinoUserInterfaceStateFlags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoUserInterfaceObjectHandle {
    RasmRhinoHandle handle;
} RasmRhinoUserInterfaceObjectHandle;

typedef struct RasmRhinoPoint2f {
    float x;
    float y;
} RasmRhinoPoint2f;

typedef struct RasmRhinoSize2f {
    float width;
    float height;
} RasmRhinoSize2f;

typedef struct RasmRhinoControlAlignment {
    RasmRhinoControlHorizontalAlignment horizontal;
    RasmRhinoControlVerticalAlignment vertical;
} RasmRhinoControlAlignment;

typedef struct RasmRhinoUserInterfaceCurve {
    const void* _Nonnull curve;
    RasmRhinoColor color;
    uint32_t thickness_value;
} RasmRhinoUserInterfaceCurve;

typedef struct RasmRhinoGrip {
    RasmRhinoConstraint constraint;
    RasmRhinoPoint location;
    const RasmRhinoPoint* _Nullable snap_points;
    size_t snap_point_count;
    RasmRhinoColor color;
    RasmRhinoColor fill;
    float radius;
    float stroke_width;
    float rotation;
    RasmRhinoGripShape shape;
    RasmRhinoGripFlags flags;
} RasmRhinoGrip;

typedef struct RasmRhinoDirectionGrip {
    RasmRhinoGrip grip;
    RasmRhinoVector direction;
    float line_length;
    float arrow_radius;
    RasmRhinoGripShape arrow_shape;
    RasmRhinoDirectionGripFlags flags;
} RasmRhinoDirectionGrip;

typedef struct RasmRhinoRotationGrip {
    RasmRhinoGrip grip;
    RasmRhinoPlane plane;
    double radius;
    RasmRhinoRotationGripFlags flags;
} RasmRhinoRotationGrip;

typedef struct RasmRhinoTextDot {
    const void* _Nonnull text;
    RasmRhinoPoint location;
    RasmRhinoColor background;
    RasmRhinoColor border;
    RasmRhinoColor text_color;
    int32_t height;
    int32_t hover_height;
} RasmRhinoTextDot;

typedef struct RasmRhinoControl {
    RasmRhinoPoint tracking;
    RasmRhinoPoint2f location;
    RasmRhinoSize2f size;
    RasmRhinoControlAlignment alignment;
    RasmRhinoControlAlignment text_alignment;
    RasmRhinoColor text_color;
    RasmRhinoColor background;
    float text_height;
} RasmRhinoControl;

typedef struct RasmRhinoTextBox {
    RasmRhinoControl control;
    const void* _Nonnull text;
    const void* _Nonnull placeholder;
    RasmRhinoColor border;
    RasmRhinoColor selection;
    int32_t maximum_length;
    RasmRhinoTextBoxFlags flags;
} RasmRhinoTextBox;

typedef union RasmRhinoUserInterfaceProperties {
    RasmRhinoGrip grip;
    RasmRhinoDirectionGrip direction_grip;
    RasmRhinoRotationGrip rotation_grip;
    RasmRhinoTextDot text_dot;
    RasmRhinoTextBox text_box;
} RasmRhinoUserInterfaceProperties;

typedef struct RasmRhinoUserInterfaceDefinition {
    RasmRhinoUserInterfaceProperties properties;
    const RasmRhinoUserInterfaceCurve* _Nullable curves;
    size_t curve_count;
    const void* _Nonnull tooltip;
    void* _Nullable cursor;
    RasmRhinoUuid viewport;
    RasmRhinoUserInterfaceKind kind;
    RasmRhinoViewportBinding binding;
    uint32_t events;
    int32_t order;
    RasmRhinoUserInterfaceFlags flags;
} RasmRhinoUserInterfaceDefinition;

typedef struct RasmRhinoUserInterfaceState {
    RasmRhinoUuid viewport;
    int32_t order;
    RasmRhinoUserInterfaceStateFlags flags;
} RasmRhinoUserInterfaceState;

typedef struct RasmRhinoTextSelection {
    int32_t start;
    int32_t length;
} RasmRhinoTextSelection;

typedef struct RasmRhinoMouse {
    const void* _Nonnull arguments;
    RasmRhinoLine frustum;
    RasmRhinoPoint point;
    RasmRhinoUuid viewport;
    uint32_t document;
    uint32_t view;
    RasmRhinoMouseButton button;
    RasmRhinoPoint2f position;
    RasmRhinoPoint2f device;
    RasmRhinoPoint2f client;
    float dpi_scale;
} RasmRhinoMouse;

typedef struct RasmRhinoMouseWheel {
    RasmRhinoMouse mouse;
    int32_t delta;
} RasmRhinoMouseWheel;

typedef struct RasmRhinoTrackpadScroll {
    RasmRhinoMouse mouse;
    float horizontal;
    float vertical;
} RasmRhinoTrackpadScroll;

typedef struct RasmRhinoDrag {
    RasmRhinoMouse mouse;
    RasmRhinoPoint point;
} RasmRhinoDrag;

typedef struct RasmRhinoRotationDrag {
    RasmRhinoMouse mouse;
    double angle;
} RasmRhinoRotationDrag;

typedef struct RasmRhinoKey {
    uint32_t key;
    uint32_t flags;
} RasmRhinoKey;

typedef struct RasmRhinoCommand {
    RasmRhinoMouse mouse;
    uint32_t document;
    RasmRhinoCommandStyle style;
} RasmRhinoCommand;

typedef struct RasmRhinoText {
    const void* _Nonnull text;
} RasmRhinoText;

typedef union RasmRhinoUserInterfaceInput {
    RasmRhinoMouse mouse;
    RasmRhinoMouseWheel mouse_wheel;
    RasmRhinoTrackpadScroll trackpad_scroll;
    RasmRhinoDrag drag;
    RasmRhinoRotationDrag rotation_drag;
    RasmRhinoKey key;
    RasmRhinoFocusReason focus;
    RasmRhinoCommand command;
    RasmRhinoText text;
} RasmRhinoUserInterfaceInput;

typedef union RasmRhinoUserInterfaceAnswer {
    RasmRhinoPoint point;
    double angle;
    RasmRhinoCommandResult result;
} RasmRhinoUserInterfaceAnswer;

typedef struct RasmRhinoUserInterfaceEvent {
    RasmRhinoUserInterfaceInput input;
    RasmRhinoUserInterfaceAnswer* _Nonnull answer;
    RasmRhinoUserInterfaceObjectHandle object;
    RasmRhinoUserInterfaceEventKind kind;
} RasmRhinoUserInterfaceEvent;

typedef struct RasmRhinoUserInterfaceCallbacks {
    RasmRhinoStatus (*_Nonnull on)(void* _Nonnull context, const RasmRhinoUserInterfaceEvent* _Nonnull event);
    void (*_Nonnull released)(void* _Nonnull context);
    void* _Nonnull context;
} RasmRhinoUserInterfaceCallbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_add(RasmRhinoSession* _Nonnull session,
                                                                  uint32_t document,
                                                                  RasmRhinoUuid group,
                                                                  const RasmRhinoUserInterfaceDefinition* _Nonnull definition,
                                                                  const double* _Nullable values,
                                                                  size_t value_count,
                                                                  RasmRhinoUserInterfaceCallbacks callbacks,
                                                                  RasmRhinoUserInterfaceObjectHandle* _Nonnull object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_define(RasmRhinoSession* _Nonnull session,
                                                                     RasmRhinoUserInterfaceObjectHandle object,
                                                                     const RasmRhinoUserInterfaceDefinition* _Nonnull definition);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_remove(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_state_read(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoUserInterfaceState* _Nonnull state);

__attribute__((nothrow)) RasmRhinoStatus
rasm_rhino_ui_object_animate(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double target, double duration, RasmRhinoAnimationStyle style);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_value_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double to);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_focus(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoFocusChange change);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_mouse_capture_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_object_command_run(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, const void* _Nonnull arguments);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_text_box_selection_read(RasmRhinoSession* _Nonnull session,
                                                                               RasmRhinoUserInterfaceObjectHandle object,
                                                                               RasmRhinoTextSelection* _Nonnull selection,
                                                                               void* _Nonnull text);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_text_box_selection_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoTextSelection selection);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_text_box_selection_clear(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_ui_text_box_clipboard_edit(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoClipboardEdit edit);

#ifdef __cplusplus
}
#endif
