#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/kernel.h"

#include "burn.h"
#include "damage.h"
#include "emulsions.h"
#include "frame.h"
#include "light_leaks.h"
#include "stocks.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_role : uint32_t {
    imaging_film_role_scene MEANING("Linear light with coverage in alpha, or the exposure of each layer where the exposure says so"),
    imaging_film_role_spectrum MEANING("Array of pictures, one for each wavelength, in place of the scene's color"),
    imaging_film_role_exposed MEANING("Exposure the layers hold beside the scene, 1 for the metered middle gray. Held by the caller for the first half of a double exposure, else what the leaks give"),
    imaging_film_role_drawings MEANING("Array of the pictures that marks of the maker take, as light that passes, with their mip levels"),
    imaging_film_role_guide MEANING("Share of the scattered marks that stay at each place of the picture"),
    imaging_film_role_dodging MEANING("Stops of red, green and blue printer light added to each place, and stops of contrast in the fourth lane"),
    imaging_film_role_table MEANING("Response, curves and dyes of the process"),
    imaging_film_role_light MEANING("Exposure of each layer of the camera film, 1 for the metered middle gray"),
    imaging_film_role_negative MEANING("Dye density of the camera film with its grain and wear, neutral density in the fourth lane"),
    imaging_film_role_print MEANING("Dye density of the print with its grain and wear, neutral density in the fourth lane"),
    imaging_film_role_transmitted MEANING("Light the last film lets through, 1 for no film, with the share of film in alpha. A caller can lay a picture under a hole in it and go on"),
    imaging_film_role_projected MEANING("Light on the screen, before the lens softens it"),
    imaging_film_role_picture MEANING("Finished picture, premultiplied with the coverage of the scene"),
    imaging_film_role_heat MEANING("Heat, gelatin and hole of the burn over the whole frame. A small picture of the frame gives it, and the windows of a large one go on from it"),
    imaging_film_role_returned
    MEANING("Light the base of the camera film returns to its layers, over the whole frame and of any size. A small picture of the frame gives it, and each window of a large one "
            "then reads what is near to it alone"),
    imaging_film_role_print_returned MEANING("The same light in the print")
} imaging_film_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_burn_role : uint32_t {
    imaging_film_burn_role_picture MEANING("Linear light of a picture that never was film, premultiplied. Its empty places are clear film"),
    imaging_film_burn_role_dyes MEANING("Dye density of the strip, neutral density in the fourth lane. With no table it is density in red, green and blue"),
    imaging_film_burn_role_table MEANING("Response, curves and dyes of the process"),
    imaging_film_burn_role_transmitted
    MEANING("Light the film lets through, 1 for no film, with the share of film in alpha. Another picture shows through the hole where its light is laid under by that share"),
    imaging_film_burn_role_heat MEANING("Heat, gelatin and hole of the burn over the whole frame, as in a photograph")
} imaging_film_burn_role;

typedef struct imaging_film_wear {
    const imaging_film_marks* _Nullable marks MEANING("Marks of the strip and of the gate alike. Each pass draws its own");
    size_t mark_count;
    const imaging_film_event* _Nullable events MEANING("Runs of frames on which every scattered mark comes more or less often");
    size_t event_count;
    const imaging_film_point* _Nullable points MEANING("Points of the paths a maker drew, one path after the other");
    size_t point_count;
} imaging_film_wear;

typedef struct imaging_film_strip {
    packed_float3 grain MEANING("Grain of the fast, medium and slow crystals against a diffuse densitometer, 0 for none") USUAL(0.0F, 2.0F);
    uint32_t reel MEANING("Strip the frame belongs to. Another number gives other marks, grain and motion");
    const imaging_film_damage* _Nullable damage MEANING("Age and dirt of the strip, null for a clean one. The plan fills in where the frame lies and what follows");
    imaging_film_wear wear;
} imaging_film_strip;

typedef struct imaging_film_passage {
    const imaging_film_gate* _Nullable gate MEANING("Gate the film runs through, null for a picture that stands still and whole");
    imaging_film_wear wear;
} imaging_film_passage;

typedef struct SUBJECT(tone) imaging_film_photograph {
    imaging_film_process process;
    imaging_film_gauge gauge;
    imaging_film_gauge print_gauge MEANING("Film the print is made on, which gives its pitch and direction. A pitch of 0 is a print on the gauge of the camera, enlarged with it");
    imaging_film_exposure exposure;
    double seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time of the shot at which the frame is seen");
    int32_t first MEANING("Number the first frame of the shot has on the strip");
    float starting PARAMETER(parameter_unit_stop, -4.0F, 4.0F, "Exposure of the first frame of the shot over the others, as the camera comes up to speed") USUAL(0.0F, 1.0F);
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames in which that falls to a quarter, 0 for one") USUAL(1.0F, 6.0F);
    uint32_t length PARAMETER(parameter_unit_one, 0, 0x7FFFFFFF, "Frames of the shot to the cut, 0 where its end is not known");
    float ending PARAMETER(parameter_unit_stop, -4.0F, 4.0F, "Exposure of its last frame over the others, as the camera runs down before the cut") USUAL(0.0F, 1.0F);
    float slowing PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames before the cut over which the light climbs to that, 0 for the last one alone") USUAL(2.0F, 12.0F);
    const imaging_film_stop* _Nullable stop MEANING("Film that sticks in the projector, null for film that runs through. The frame stands there and creeps on");
    const imaging_film_burn* _Nullable burn MEANING("What the lamp does to the film that sticks there, null for a frame that only stands still");
    double before PARAMETER(
        parameter_unit_second, 0.0F, 1.0e+5F, "Time of the shot in the picture drawn before this one, whose burn goes on here. A time after this one makes the burn from its start");
    shading_kernel_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    uint32_t straight PARAMETER(parameter_unit_one,
        0,
        1,
        "Where the exposure, dodging, negative and print lie that a caller gives or takes. 0 as the showing gate holds this frame, so grain is drawn once where it is seen, and a negative given back "
        "makes the "
        "picture of the whole run. 1 straight in their frame, as a scan does, so the gate moves the light they let through, by a filter that takes at most a seventh of the finest grain");
    shading_kernel_origin whole MEANING("Pixels of the whole frame, 0 where the picture is all of it");
    imaging_film_finish finish;
    imaging_film_strip camera;
    imaging_film_strip print MEANING("Strip of the print, read where the process names a stock to print on");
    imaging_film_passage taking MEANING("Gate of the camera. A hair in it keeps its place in the scene through every later stage");
    imaging_film_passage showing MEANING("Gate of the projector or scanner");
    const imaging_light_leak* _Nullable leaks MEANING("Light that reached the camera film past the lens");
    size_t leak_count;
} imaging_film_photograph;

typedef struct SUBJECT(age) imaging_film_burning {
    double seconds PARAMETER(parameter_unit_second, 0.0F, __FLT_MAX__, "Time of the shot at which the picture is seen") USUAL(0.0F, 1.0e+5F);
    double before PARAMETER(
        parameter_unit_second, 0.0F, 1.0e+5F, "Time of the shot in the picture drawn before this one, whose burn goes on here. A time after this one makes the burn from its start");
    imaging_film_burn burn;
    imaging_film_stop stop;
    imaging_film_frame frame MEANING("Frame in the gate at that time. The burn stays with the one that stood there once the film runs on");
} imaging_film_burning;

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_wear_role : uint32_t {
    imaging_film_wear_role_picture MEANING("Finished picture, linear and premultiplied. It can be left out where the record states leaks alone"),
    imaging_film_wear_role_drawings MEANING("Array of the pictures that marks of the maker take, as light that passes, with their mip levels"),
    imaging_film_wear_role_guide MEANING("Share of the scattered marks that stay at each place of the picture"),
    imaging_film_wear_role_shown MEANING("The picture as worn film shows it, or without one the bare exposure the leaks give red, green, blue and a fourth layer, to be laid over something else")
} imaging_film_wear_role;

typedef struct SUBJECT(age) imaging_film_wearing {
    imaging_film_frame frame MEANING("Where the frame that shows lies on its strip, for its marks, its leaks and the gate alike");
    const imaging_film_stock* _Nullable stock MEANING("Stock whose layers the marks cut into, null where the damage states the depths of its dyes");
    const imaging_light_leak* _Nullable leaks MEANING("Light that reached the film past the lens, which lies under its dirt");
    size_t leak_count;
    const imaging_film_damage* _Nullable damage MEANING("Age and dirt of the strip, null for a clean one. The plan fills in where the frame lies and what follows");
    const imaging_film_gate* _Nullable gate MEANING("Gate the film shows through, null for a picture that stands still and whole");
    imaging_film_wear wear;
} imaging_film_wearing;

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Burn of a picture that fills a frame of the gauge, from its start. before goes on from a picture drawn earlier")
MEMBER(imaging_film_burn, burning(self:stop:gauge:width:height:at:)) static inline imaging_film_burning
imaging_film_burning_shown(const imaging_film_burn burn, const imaging_film_stop stop, const imaging_film_gauge gauge, const uint32_t width, const uint32_t height, const double seconds) {
    const imaging_film_burning shown = {
        .seconds = seconds, .before = 0.0, .burn = burn, .stop = stop, .frame = imaging_film_frame_shown(gauge, width, height, seconds - imaging_film_stood(stop, seconds))
    };
    return shown;
}

[[gnu::nothrow]] MEANING("Passes that photograph a scene on film. It starts from the scene, a spectrum, or any later role the caller holds") size_t imaging_film_plan(
    const imaging_film_photograph* photograph, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that burn a frame of film, or a picture as though it were one") size_t imaging_film_burn_plan(
    const imaging_film_burning* burning, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that show a finished picture as worn film: light that leaked in, then age and dirt, then the gate, each left out where the record states none") size_t
imaging_film_wear_plan(const imaging_film_wearing* wearing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that makes the table of a process, which every photograph on it reads") RECORD(imaging_film_role) size_t
    imaging_film_table_plan(const imaging_film_process* process, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
