#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "signals.h"
#include "tapes.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum { video_link_limit = 8, video_copy_limit = 64 };

typedef enum __attribute__((enum_extensibility(closed))) Video_role : uint32_t {
    video_role_picture MEANING("Linear light the camera sees, premultiplied"),
    video_role_later MEANING("Light it sees a field later, for interlaced scan"),
    video_role_first_drive MEANING("Picture that drives links naming the first one"),
    video_role_second_drive,
    video_role_third_drive,
    video_role_fourth_drive,
    video_role_source MEANING("Component signal as the camera sends it, whole lines with their sync"),
    video_role_wire MEANING("Signal behind the last link, on the wires into the set"),
    video_role_received MEANING("Component signal behind the decoder of the set, for wires that carry color on a carrier"),
    video_role_shown MEANING("Light the set draws, a row for each line of the picture")
} Video_role;

typedef enum __attribute__((enum_extensibility(closed))) Video_pair : uint32_t {
    video_pair_timing MEANING("Oscillators of the set"),
    video_pair_source MEANING("Signal of the camera, which a pickup tube holds on to"),
    video_pair_shown MEANING("Light the set drew, which drives the links that feed it back")
} Video_pair;

typedef enum __attribute__((enum_extensibility(closed))) Video_drive : uint32_t {
    video_drive_none,
    video_drive_first,
    video_drive_second,
    video_drive_third,
    video_drive_fourth,
    video_drive_shown MEANING("The picture the set drew a frame before")
} Video_drive;

typedef struct Video_link {
    Video_patch patch MEANING("Bend of the signal before it leaves");
    Video_channel channel MEANING("Wires or air it crosses");
    Video_tape tape MEANING("Tape it is copied to at their end, played into the wires of the next link, or of this one where it is the last");
    Video_drive drive MEANING("Picture that drives the patch and the tape");
    uint32_t copies PARAMETER(parameter_unit_one, 0U, video_copy_limit, "Times the signal goes through the link, each on the result of the one before. 0 leaves the link out");
} Video_link;

typedef struct Video_path {
    double seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time of the clip at which the frame is seen");
    Video_standard standard;
    Video_camera camera;
    Video_link links[video_link_limit];
    Video_receiver receiver;
    float samples PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Samples in one cycle of the color carrier, 0 for 4") USUAL(3.0F, 8.0F);
    uint32_t seed MEANING("Draw of noise and dropouts");
} Video_path;

static_assert(sizeof(Video_link) == 276U && alignof(Video_link) == 4U);
static_assert(sizeof(Video_path) == 2432U && alignof(Video_path) == 8U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Video_path video_path_ntsc = {.standard = video_standard_ntsc, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_comb = {.standard = video_standard_ntsc, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_comb};
PRESET Video_path video_path_console = {.standard = video_standard_nes, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_pal = {.standard = video_standard_pal, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_pal};
PRESET Video_path video_path_secam = {.standard = video_standard_secam, .links = {{.channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_pal};
PRESET Video_path video_path_antenna = {
    .standard = video_standard_ntsc, .camera = video_camera_studio, .links = {{.channel = video_channel_antenna, .copies = 1U}}, .receiver = video_receiver_portable
};
PRESET Video_path video_path_fringe = {.standard = video_standard_ntsc, .camera = video_camera_studio, .links = {{.channel = video_channel_fringe, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_empty = {.standard = video_standard_ntsc, .links = {{.channel = video_channel_empty, .copies = 1U}}, .receiver = video_receiver_portable};
PRESET Video_path video_path_vhs = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_vhs, .copies = 1U}, {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_vhs_long_play = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_vhs_long_play, .copies = 1U}, {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_super_vhs = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_super_vhs, .copies = 1U}, {.channel = {.wiring = video_wiring_separate, .noise = 0.002F}, .copies = 1U}},
    .receiver = video_receiver_comb
};
PRESET Video_path video_path_betacam_sp = {
    .standard = video_standard_ntsc,
    .links = {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_betacam_sp, .copies = 1U}, {.channel = {.wiring = video_wiring_component, .noise = 0.002F}, .copies = 1U}},
    .receiver = video_receiver_monitor
};
PRESET Video_path video_path_taped_broadcast = {
    .standard = video_standard_ntsc,
    .camera = video_camera_studio,
    .links = {{.channel = video_channel_antenna, .tape = video_tape_vhs, .copies = 1U}, {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_third_generation = {
    .standard = video_standard_ntsc,
    .camera = video_camera_camcorder,
    .links =
        {{.channel = {.wiring = video_wiring_component}, .tape = video_tape_vhs, .copies = 1U},
            {.channel = video_channel_cable, .tape = video_tape_vhs_long_play, .copies = 2U},
            {.channel = video_channel_cable, .copies = 1U}},
    .receiver = video_receiver_portable
};
PRESET Video_path video_path_inverted_sync = {
    .standard = video_standard_ntsc, .links = {{.patch = video_patch_inverted, .channel = video_channel_cable, .copies = 1U}}, .receiver = video_receiver_portable
};
PRESET Video_path video_path_feedback = {
    .standard = video_standard_ntsc,
    .camera = video_camera_vidicon,
    .links = {{.patch = video_patch_feedback, .channel = video_channel_cable, .drive = video_drive_shown, .copies = 1U}},
    .receiver = video_receiver_portable
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that send a picture through a camera, wires, tapes and a set") size_t
    imaging_video_plan(const Video_path* path, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
