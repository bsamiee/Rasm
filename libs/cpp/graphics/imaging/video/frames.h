#pragma once

#include <stddef.h>
#include <stdint.h>

#include "displays.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "panels.h"
#include "tubes.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) Display_role : uint32_t {
    display_role_picture MEANING("Linear light sent to the display, as the set draws it or the panel is given it"),
    display_role_tile MEANING("Picture of one tile of the mask with its mip levels, the share of each color it passes, in place of the openings of the record"),
    display_role_wall MEANING("Picture of the wall a projector shines on, seen as the view sees it"),
    display_role_seen MEANING("Light of the display and its room in the view, premultiplied")
} Display_role;

typedef enum __attribute__((enum_extensibility(closed))) Display_pair : uint32_t {
    display_pair_light MEANING("Beam of a tube or state of the cells of a panel, which the next frame starts from"),
    display_pair_dose MEANING("Years of white light each place of the face has given")
} Display_pair;

typedef struct Display_frame {
    double seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time since the display was switched on");
    Display_view view;
    float interval PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time since the frame before, 0 for cells and beam that follow at once") USUAL(0.0F, 0.1F);
    float wear PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time this frame stands on the face, which wears it") USUAL(0.0F, 1.0F);
    uint32_t width MEANING("Pixels of the picture sent to the display, 0 where it has the size of the view");
    uint32_t height;
} Display_frame;

typedef struct Display_tube_showing {
    Display_tube display;
    Display_frame frame;
} Display_tube_showing;

typedef struct Display_panel_showing {
    Display_panel display;
    Display_frame frame;
} Display_panel_showing;

static_assert(sizeof(Display_frame) == 112U && alignof(Display_frame) == 8U);
static_assert(sizeof(Display_tube_showing) == 968U && alignof(Display_tube_showing) == 8U);
static_assert(sizeof(Display_panel_showing) == 1064U && alignof(Display_panel_showing) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline Display_face display_face_fitted(Display_face face, const uint32_t width, const uint32_t height) {
    face.size.x = face.size.y * (float)width / (float)height;
    return face;
}

static inline Display_view display_panel_view(const Display_panel panel) {
    const float returned = __builtin_fmaxf(panel.reflector.x, __builtin_fmaxf(panel.reflector.y, panel.reflector.z));
    Display_view view = display_view_front;
    view.ambient = panel.emission > 0.0F || returned <= 0.0F ? view.ambient : 1.0F / returned;
    return view;
}

#pragma clang diagnostic pop

[[gnu::nothrow]] MEANING("Passes that show a picture on a tube and look at it") size_t
    imaging_tube_plan(const Display_tube_showing* showing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that show a picture on a panel, an LED wall or through a projector and look at it") size_t
    imaging_panel_plan(const Display_panel_showing* showing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
