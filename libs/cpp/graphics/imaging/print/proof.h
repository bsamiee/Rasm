#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "plates.h"
#include "processes.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) print_role : uint32_t {
    print_role_picture MEANING("Linear color to print with coverage in alpha, over the whole printed size"),
    print_role_artwork MEANING("Channels drawn for plates of their own, four to a plane, over the same size"),
    print_role_bends MEANING("Shifts the rows of a screen follow, meters across in red and down in green, over the same size"),
    print_role_form MEANING("Directions the rows of a screen follow in place of those the picture shows, as `form` measures them from normals, positions or drawn strokes, over the same size"),
    print_role_tooth MEANING("Height of the bare stock, meters"),
    print_role_mark MEANING("Picture whose dark parts print first in every cell, in place of the drawn mark"),
    print_role_labels MEANING("Name of each plate, one plane a plate"),
    print_role_films MEANING("Tones of every plate over all colors"),
    print_role_thresholds MEANING("Screens of all plates one below another"),
    print_role_separations MEANING("Gray separations, trapped, grown and curved, with no fault of the press, four plates to a plane"),
    print_role_edges MEANING("Screened plates as the distance to the edge of a mark, pixels, below 0 where they print"),
    print_role_bits MEANING("Plates at the setter's dots, eight to a byte with the first in the highest bit, one plane a plate"),
    print_role_impressions MEANING("Share of each pixel under each ink, then the mean film in full films"),
    print_role_relief MEANING("Height of the print over the bare sheet, meters"),
    print_role_chart MEANING("Color of every combination of solids. The bits of a pixel's number say which plates print"),
    print_role_sheet MEANING("Printed sheet in the light it hangs in, premultiplied")
} print_role;

typedef struct Print_head {
    Print_raster marks;
    Plate_diffusion diffusion;
} Print_head;

typedef struct Print_proof {
    Print_process process MEANING("The plan takes the count from the plates, and the scale from the width of the picture asked for where texel_size is 0");
    const Print_plate* plates MEANING("Plates in print order, first ink lowest");
    size_t plate_count;
    uint32_t columns MEANING("Pixels of the picture and its separations, over the whole printed size");
    uint32_t rows;
    uint32_t rounds PARAMETER(parameter_unit_one, 1, 32, "Times the grains of a screen push each other apart");
    uint32_t exposed_rows MEANING("Rows of dots in one image of the setter, 0 for all from its first row on");
    const Print_head* _Nullable head MEANING("Print head that sets fixed marks in place of the screens, null for plates");
    const Plate_setter* _Nullable setter MEANING("Setter whose dots the plates are exposed at, read where they are asked for");
    Viewing_lamp lamp;
    Paper_sheet sheet;
} Print_proof;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that print a picture. It stops at separations, plates, impressions or relief where the caller asks for them, and goes on from any the caller holds") size_t
    imaging_print_plan(const Print_proof* proof, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
