#pragma once

#include <stddef.h>
#include <stdint.h>

#include "burn.h"
#include "damage.h"
#include "emulsions.h"
#include "frame.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "light_leaks.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) film_role : uint32_t {
    film_role_scene MEANING("Linear light with coverage in alpha, or the exposure of each layer where the exposure says so"),
    film_role_spectrum MEANING("Array of pictures, one for each wavelength, in place of the scene's color"),
    film_role_exposed MEANING("Exposure the layers hold beside the scene, 1 for the metered middle gray. Held by the caller for the first half of a double exposure, else what the leaks give"),
    film_role_drawings MEANING("Array of the pictures that marks of the maker take, as light that passes, with their mip levels"),
    film_role_guide MEANING("Share of the scattered marks that stay at each place of the picture"),
    film_role_dodging MEANING("Stops of red, green and blue printer light added to each place, and stops of contrast in the fourth lane"),
    film_role_table MEANING("Response, curves and dyes of the process"),
    film_role_light MEANING("Exposure of each layer of the camera film, 1 for the metered middle gray"),
    film_role_negative MEANING("Dye density of the camera film with its grain and wear, neutral density in the fourth lane"),
    film_role_print MEANING("Dye density of the print with its grain and wear, neutral density in the fourth lane"),
    film_role_transmitted MEANING("Light the last film lets through, 1 for no film, with the share of film in alpha. A caller can lay a picture under a hole in it and go on"),
    film_role_projected MEANING("Light on the screen, before the lens softens it"),
    film_role_picture MEANING("Finished picture, premultiplied with the coverage of the scene")
} film_role;

typedef struct Film_wear {
    const Film_marks* _Nullable marks MEANING("Marks of the strip and of the gate alike. Each pass draws its own");
    size_t mark_count;
    const Film_event* _Nullable events MEANING("Runs of frames on which every scattered mark comes more or less often");
    size_t event_count;
    const Film_point* _Nullable points MEANING("Points of the paths a maker drew, one path after the other");
    size_t point_count;
} Film_wear;

typedef struct Film_strip {
    packed_float3 grain MEANING("Grain of the fast, medium and slow crystals against a diffuse densitometer, 0 for none") USUAL(0.0F, 2.0F);
    uint32_t reel MEANING("Strip the frame belongs to. Another number gives other marks, grain and motion");
    const Film_damage* _Nullable damage MEANING("Age and dirt of the strip, null for a clean one. The plan fills in where the frame lies and what follows");
    Film_wear wear;
} Film_strip;

typedef struct Film_passage {
    const Film_gate* _Nullable gate MEANING("Gate the film runs through, null for a picture that stands still and whole");
    Film_wear wear;
} Film_passage;

typedef struct SUBJECT(tone) Film_photograph {
    Film_process process;
    Film_gauge gauge;
    Film_exposure exposure;
    double seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time of the shot at which the frame is seen");
    int32_t first MEANING("Number the first frame of the shot has on the strip");
    const imaging_film_stop* _Nullable stop MEANING("Film that sticks in the projector, null for film that runs through. The frame stands, and creeps on where a showing gate holds it");
    const Imaging_film_burn* _Nullable burn MEANING("What the lamp does to the film that sticks there, null for a frame that only stands still");
    double before PARAMETER(
        parameter_unit_second, 0.0F, 1.0e+5F, "Time of the shot in the picture drawn before this one, whose burn goes on here. A time after this one makes the burn from its start");
    metal_grid_origin origin MEANING("Pixel of the frame at the first pixel of the picture");
    uint32_t width MEANING("Pixels of the whole frame where the picture is one part of it, 0 where it is all of it");
    uint32_t height;
    Film_finish finish;
    Film_strip camera;
    Film_strip print MEANING("Strip of the print, read where the process names a stock to print on");
    Film_gauge print_gauge MEANING("Film the print is made on, which gives its pitch and direction. A pitch of 0 is a print on the gauge of the camera, enlarged with it");
    Film_passage taking MEANING("Gate of the camera. A hair in it stays on the picture through every later stage");
    Film_passage showing MEANING("Gate of the projector or scanner");
    const Light_leak* _Nullable leaks MEANING("Light that reached the camera film past the lens");
    size_t leak_count;
} Film_photograph;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that photograph a scene on film. It starts from the scene, a spectrum, or any later role the caller holds") size_t imaging_film_plan(
    const Film_photograph* photograph, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that makes the table of a process, which every photograph on it reads") size_t imaging_film_table_plan(
    const Film_process* process, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
