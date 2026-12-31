#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/kernel.h"

#include "displays.h"
#include "signals.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_video_role : uint32_t {
    imaging_video_role_picture MEANING("Linear light the camera sees, premultiplied"),
    imaging_video_role_later MEANING("Light it sees a field later, for interlaced scan"),
    imaging_video_role_first_drive MEANING("Picture that drives links naming the first one"),
    imaging_video_role_second_drive,
    imaging_video_role_third_drive,
    imaging_video_role_fourth_drive,
    imaging_video_role_source MEANING("Component signal as the camera sends it, whole lines with their sync"),
    imaging_video_role_wire MEANING("Signal behind the last link, on the wires into the set"),
    imaging_video_role_received MEANING("Component signal behind the decoder of the set, for wires that carry color on a carrier"),
    imaging_video_role_shown MEANING("Linear light the set sends to the display, a row for each line of the picture. The caller supplies it where no path leads to the display"),
    imaging_video_role_tile MEANING("Picture of one tile of the mask with its mip levels, the share of each color it passes, in place of the openings of the record"),
    imaging_video_role_wall MEANING("Picture of the wall a projector shines on, seen as the view sees it"),
    imaging_video_role_seen MEANING("Finished picture: light of the display and its room in the view, premultiplied, or that of the set where there is no display")
} imaging_video_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_video_pair : uint32_t {
    imaging_video_pair_timing
    MEANING("Oscillators of the set. Without it the set stands where one that watched this frame since the clip began would: on its field pulse, or as far along as it ran free by then"),
    imaging_video_pair_source MEANING("Signal of the camera, which a pickup tube holds on to"),
    imaging_video_pair_shown MEANING("Light the set drew, which drives the links that feed it back"),
    imaging_video_pair_light MEANING("Beam of a tube or state of the cells of a panel, which the next frame starts from"),
    imaging_video_pair_dose MEANING("Years of white light each place of the face has given")
} imaging_video_pair;

typedef struct imaging_video {
    double seconds SUPPLIED("Seconds since the clip began and the display was switched on. A stream takes one picture for each frame of the path, and a picture without a stream can be of any time");
    imaging_video_path path MEANING("Camera, links and set. With no lines in its raster the picture goes to the display as it is given");
    imaging_display display MEANING("Display that shows it. With no height the light of the set is the finished picture");
    imaging_display_viewing view MEANING("Eye or camera before the display. With no distance it is the view imaging_display_view gives");
    float interval SUPPLIED("Seconds since the frame before, 0 for cells that follow at once");
    float wear PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time this frame stands on the face, which wears it") USUAL(0.0F, 1.0F);
    uint32_t width SUPPLIED("Pixels of a picture given to the display, 0 where it has the size of the view");
    uint32_t height SUPPLIED("Rows of them");
    shading_kernel_origin origin SUPPLIED("First pixel of the finished picture in the whole one, for a part of it");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole one, 0 where the finished picture is all of it");
} imaging_video;

static_assert(sizeof(imaging_video) == 3952U && alignof(imaging_video) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that send a picture through a camera, wires, tapes and a set, show it on a tube, a panel, an LED wall or through a projector, and look at it") size_t
imaging_video_plan(const imaging_video* video, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
