#pragma once

#include <stddef.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/plan.h"

#include "lines.h"
#include "marks.h"
#include "measures.h"
#include "model.h"
#include "terrain.h"
#include "textures.h"
#include "tones.h"
#include "visibility.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Draws that show the bodies of a model, cut open where a section has planes. They write the four pictures every operation on a surface reads") size_t viewport_model_plan(
    const viewport_model* model, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that read one number from each pixel of a surface, with its coverage") size_t viewport_measure_plan(
    const viewport_measuring* measuring, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that give every pixel of a surface a normal, kept where it has one and fitted to the positions around it where it has none") size_t viewport_normal_plan(
    const viewport_normal_fit* fit, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that shade a surface by a table of tones, or by the color of its material alone") size_t viewport_tone_plan(
    const viewport_toning* toning, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that lay a lit picture over the surfaces it shows, from wherever its camera stood, so a view turns at once while light is still being drawn") size_t viewport_lit_plan(
    const viewport_lighting* lighting, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that lay a repeating picture over surfaces from the planes they face, as a color for their tones or as a relief for their normals") size_t viewport_texture_plan(
    const viewport_texturing* texturing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that show a picture on a board that stands in the scene, behind what lies before it") size_t viewport_board_plan(
    const viewport_board* board, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that lighten ridges, darken creases and part near from far over a picture") size_t viewport_relief_plan(
    const viewport_relief* relief, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that lay hatches, dots and strokes on a surface, on paper, or on a plane that stands among the surfaces") size_t viewport_mark_plan(
    const viewport_marking* marking, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Finds how much light surfaces hide from each other, smooths it, and gives the open direction and the light that bounces where they are asked for") size_t
viewport_occlusion_plan(const viewport_occlusion* occlusion, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t viewport_shadow_plan(const viewport_shadow* shadow, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t viewport_reflection_plan(const viewport_reflection* reflection, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Numbers the lines of water by their growing distance from the shore") RECORD(viewport_water_role) size_t
    viewport_water_lines_plan(const viewport_water_lines* water, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Draws strokes from level lines or ledges across the contours and down the slope, ending at the requested fall") RECORD(viewport_hachure_role) size_t
    viewport_hachures_plan(const viewport_hachures* strokes, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Turns a height picture into a surface seen from a camera or as a map, and adds up the sun and sky that reach it or anything that stands on it") size_t viewport_terrain_plan(
    const viewport_terrain_view* view, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Finds the lines of a model by kind, joins those of one pen into paths and parts each path into ribbons in view and hidden. The order of the model decides "
                         "the order of the lines, so a line keeps its dashes in place from frame to frame") size_t
viewport_drawing_plan(const viewport_drawing* drawing, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
