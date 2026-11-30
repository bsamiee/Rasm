#pragma once

#include <rasm/rhino/scripting.h>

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
    RasmRhinoCommandResultSuccess,
    RasmRhinoCommandResultCancel,
    RasmRhinoCommandResultNothing,
    RasmRhinoCommandResultFailure,
    RasmRhinoCommandResultUnknownCommand,
    RasmRhinoCommandResultCancelModelessDialog,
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

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmRhinoUserInterfaceObjectHandle {
    RasmRhinoHandle handle;
} RasmRhinoUserInterfaceObjectHandle;

typedef struct RasmRhinoPickFilterHandle {
    RasmRhinoHandle handle;
} RasmRhinoPickFilterHandle;

typedef struct RasmRhinoEdgeSliderHandle {
    RasmRhinoHandle handle;
} RasmRhinoEdgeSliderHandle;

typedef struct RasmRhinoUserInterfaceCurve {
    const void* _Nonnull curve;
    RasmRhinoColor color;
    uint32_t thickness;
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
    uint32_t object_snap;
    uint32_t object_snap_cursors;
    uint32_t on_object_cursors;
} RasmRhinoGrip;

typedef struct RasmRhinoDirectionGrip {
    RasmRhinoGrip grip;
    RasmRhinoVector direction;
    float line_length;
    float arrow_radius;
    RasmRhinoGripShape arrow_shape;
    uint32_t one_way;
    uint32_t grip_point_visible;
} RasmRhinoDirectionGrip;

typedef struct RasmRhinoRotationGrip {
    RasmRhinoGrip grip;
    RasmRhinoPlane plane;
    double radius;
    uint32_t grip_point_visible;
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
    float x;
    float y;
    float width;
    float height;
    float text_height;
    RasmRhinoColor text_color;
    RasmRhinoColor background;
    RasmRhinoControlHorizontalAlignment horizontal;
    RasmRhinoControlVerticalAlignment vertical;
    RasmRhinoControlHorizontalAlignment text_horizontal;
    RasmRhinoControlVerticalAlignment text_vertical;
} RasmRhinoControl;

typedef struct RasmRhinoTextBox {
    RasmRhinoControl control;
    const void* _Nonnull text;
    const void* _Nonnull placeholder;
    RasmRhinoColor border;
    RasmRhinoColor selection;
    int32_t maximum_length;
    uint32_t read_only;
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
    uint32_t visible;
} RasmRhinoUserInterfaceDefinition;

typedef struct RasmRhinoUserInterfaceState {
    RasmRhinoUuid viewport;
    int32_t order;
    uint32_t mouse_capture;
    uint32_t keyboard_focus;
    uint32_t mouse_wheel;
    uint32_t trackpad_scroll;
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
    float x;
    float y;
    float device_x;
    float device_y;
    float client_x;
    float client_y;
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
    uint32_t subobject_selection;
    uint32_t group_selection;
    uint32_t ignore_selection_state;
    uint32_t ignore_locking;
    uint32_t ignore_visibility;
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

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_add(RasmRhinoSession* _Nonnull session,
                                                                                        uint32_t document,
                                                                                        RasmRhinoUuid group,
                                                                                        const RasmRhinoUserInterfaceDefinition* _Nonnull definition,
                                                                                        const double* _Nullable values,
                                                                                        size_t value_count,
                                                                                        RasmRhinoUserInterfaceCallbacks callbacks,
                                                                                        RasmRhinoUserInterfaceObjectHandle* _Nonnull object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_define(RasmRhinoSession* _Nonnull session,
                                                                                           RasmRhinoUserInterfaceObjectHandle object,
                                                                                           const RasmRhinoUserInterfaceDefinition* _Nonnull definition);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_remove(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_state(RasmRhinoSession* _Nonnull session,
                                                                                          RasmRhinoUserInterfaceObjectHandle object,
                                                                                          RasmRhinoUserInterfaceState* _Nonnull state);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_animate(
    RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double target, double duration, RasmRhinoAnimationStyle style);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_value_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double to);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_focus(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoFocusChange change);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_capture_mouse(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_user_interface_object_run_command(RasmRhinoSession* _Nonnull session,
                                                                                                RasmRhinoUserInterfaceObjectHandle object,
                                                                                                const void* _Nonnull arguments);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_text_box_selection(RasmRhinoSession* _Nonnull session,
                                                                                 RasmRhinoUserInterfaceObjectHandle object,
                                                                                 RasmRhinoTextSelection* _Nonnull selection,
                                                                                 void* _Nonnull text);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_text_box_select(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoTextSelection selection);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_text_box_selection_clear(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_text_box_clipboard_edit(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoClipboardEdit edit);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_pick_filter_add(RasmRhinoSession* _Nonnull session,
                                                                              RasmRhinoPickRules rules,
                                                                              const RasmRhinoPickFilterCallbacks* _Nullable callbacks,
                                                                              RasmRhinoPickFilterHandle* _Nonnull filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_pick_filter_remove(RasmRhinoSession* _Nonnull session, RasmRhinoPickFilterHandle filter);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_edge_slider_add(RasmRhinoSession* _Nonnull session,
                                                                              const void* _Nonnull geometry,
                                                                              const int32_t* _Nullable edges,
                                                                              size_t edge_count,
                                                                              const int32_t* _Nullable vertices,
                                                                              size_t vertex_count,
                                                                              double minimum_edge_length,
                                                                              RasmRhinoEdgeSliderHandle* _Nonnull slider);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_edge_slider_pick(
    RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider, RasmRhinoPoint point, RasmRhinoSlideDirection direction, RasmRhinoEdgeSliderPick* _Nonnull pick);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_edge_slider_slide(RasmRhinoSession* _Nonnull session,
                                                                                RasmRhinoEdgeSliderHandle slider,
                                                                                RasmRhinoEdgeSlide slide,
                                                                                void* _Nonnull geometry);

__attribute__((nothrow)) RasmRhinoStatus rasm_rhino_workspace_edge_slider_remove(RasmRhinoSession* _Nonnull session, RasmRhinoEdgeSliderHandle slider);

#ifdef __cplusplus
}
#endif
