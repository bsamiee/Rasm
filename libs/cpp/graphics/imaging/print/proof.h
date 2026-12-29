#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "graphics/imaging/color/dither.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "halftones.h"
#include "paper.h"
#include "processes.h"
#include "sheet_light.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PRINT]

typedef enum __attribute__((enum_extensibility(open))) imaging_print_role : uint32_t {
    imaging_print_role_picture MEANING("Linear Rec.709 color to print, premultiplied with coverage in alpha, over the whole printed size") = 0U,
    imaging_print_role_artwork MEANING("Channels drawn for plates of their own, four to a plane, over the same size") = 1U,
    imaging_print_role_toner
    MEANING("Finished copy, as imaging_scan_role_picture holds it, over the same size. What is dark in it lies on the sheet as the toner of the first plate, and no plate prints") = 2U,
    imaging_print_role_bends MEANING("Shifts the rows of a screen follow, meters across in red and down in green, over the same size") = 3U,
    imaging_print_role_tooth MEANING("Height of the bare stock over the sheet, meters, or the prepared picture its tooth repeats") = 4U,
    imaging_print_role_stock
    MEANING("Face of a stock formed elsewhere, as material_property_base bakes it for a sheet laid flat, around the middle of the view at its pixels. With imaging_print_role_stock_light it stands in "
            "place of the color, grade and flecks of the process, and with imaging_print_role_tooth for its height the press prints on that very sheet") = 5U,
    imaging_print_role_stock_light MEANING("Light within that stock, as material_property_subsurface bakes it, over the same place") = 6U,
    imaging_print_role_mark MEANING("Picture whose dark parts print first in every cell, in place of the drawn mark") = 7U,
    imaging_print_role_labels MEANING("Name of each plate, one plane a plate") = 8U,
    imaging_print_role_films MEANING("Tones of every plate over all colors") = 9U,
    imaging_print_role_thresholds MEANING("Screens of all plates one below another, then the other screens in their order") = 10U,
    imaging_print_role_separations MEANING("Gray separations, trapped, grown and curved, with no fault of the press, four plates to a plane") = 11U,
    imaging_print_role_edges MEANING("Screened plates where each one landed on the sheet as it lies, with their slur, as the distance to the edge of a mark, pixels, below 0 where they print") = 12U,
    imaging_print_role_bits MEANING("Plates at the setter's dots, eight to a byte with the first in the highest bit, one plane a plate") = 13U,
    imaging_print_role_impressions
    MEANING("Share of each pixel under each ink, then the mean film in full films. A caller that goes on from it hands in the picture or its separations too, for the ink around the view") = 14U,
    imaging_print_role_relief MEANING("Height of the print over the bare sheet, meters") = 15U,
    imaging_print_role_chart MEANING("Color of every combination of solids. The bits of a pixel's number say which plates print") = 16U,
    imaging_print_role_beneath MEANING("Reflectance of the sheet this one lies on, as imaging_print_role_reflectance holds it. None for a pile of the same stock") = 17U,
    imaging_print_role_beneath_relief MEANING("Relief of the sheet this one lies on, as imaging_print_role_surface holds it") = 18U,
    imaging_print_role_bare_sheet MEANING("Height of the bare sheet, meters, its slope across and down, and its coverage") = 19U,
    imaging_print_role_place
    MEANING("Step from a pixel to its place on the sheet laid flat, meters, share of the print lost there, then the share of the sheet's weight left, below 0 where its back is up") = 20U,
    imaging_print_role_stain MEANING("Browning, tar, char and water in the sheet") = 21U,
    imaging_print_role_reflectance MEANING("Light the printed sheet turns back with what lies beneath it, linear Rec.709 and premultiplied with its coverage in alpha") = 22U,
    imaging_print_role_surface MEANING("Height of the printed sheet, meters, its slope across and down, and its coverage") = 23U,
    imaging_print_role_specular MEANING("Light its face mirrors straight on, then its roughness") = 24U,
    imaging_print_role_transmission MEANING("Light it passes from behind as far as it hangs free, then the share of metal in its face") = 25U,
    imaging_print_role_sheet MEANING("Printed sheet in the light it hangs in, premultiplied") = 26U,
    imaging_print_role_inks MEANING("Solved inks, a row for each plate, as a halftone drawn in a color step reads them beside films and thresholds") = 27U,
    imaging_print_role_passed MEANING("Light the inks of a print pass once, without their sheet") = 28U,
    imaging_print_role_back MEANING("Print on the back of the sheet, as imaging_print_role_passed of its own plan holds it for the place seen from behind, whose center lies across from this one") =
        29U,
    imaging_print_role_strokes MEANING("Brush offsets in short sides, red across and green down. They guide rows and supply displacement when bends is absent") = 30U,
    imaging_print_role_positions MEANING("Positions of a surface with coverage in alpha, whose bending leads where no stroke does") = 31U,
    imaging_print_role_normals MEANING("Normal map that leads where neither says anything. The picture leads where none of these does") = 32U,
    imaging_print_role_outlines MEANING("Red on the near side of an outline and green on its far side, as the outlines kernels write them, and both on a drawn line. No row of a screen passes") = 33U,
    imaging_print_role_motion MEANING("Motion that carries the rows of the frame before") = 34U,
    imaging_print_role_form MEANING("Directions the rows of a screen follow in place of those these pictures show, as imaging_structure_plan measures them, over the same size") = 35U,
    imaging_print_role_emission
    MEANING("Light its fluorescent inks give off under the lamp, which imaging_print_role_reflectance holds too, then the mean wavelength of what excites them, um. A renderer with lamps of "
            "its own takes it off that color and adds it by their light at that wavelength") = 36U,
    imaging_print_role_swells MEANING("Waves counted along the rows of a screen that swings, which the plan keeps from frame to frame") = 37U,
    imaging_print_role_rows MEANING("Rows of the first solved field. Each of the eight takes two roles, its rows and then their waves. A caller that draws one sheet in windows takes them once "
                                    "and holds them. Where slack and interval are above 0 the plan keeps them from frame to frame") = 38U,
    imaging_print_role_followed MEANING("First picture the plate fields read, in the order they occur in the chain") = imaging_print_role_rows + 2U * imaging_screen_tile_fields
} imaging_print_role;

typedef struct imaging_print_head {
    imaging_print_raster marks;
    imaging_error_diffusion errors MEANING("How the head passes the error of one dot on to those after it");
    uint32_t sizes PARAMETER(parameter_unit_one, 1U, 15U, "Sizes of dot the head lays down");
} imaging_print_head;

ROWS(imaging_print_plate);
ROWS(imaging_print_screen);

typedef struct imaging_print_proof {
    imaging_print_process process
        MEANING("The plan takes the count from the plates, the size of the whole sheet where size is 0, and the scale from the width of the picture asked for where texel_size is 0");
    imaging_print_plate_rows plates MEANING("Plates in print order, first ink lowest");
    imaging_print_screen_rows screens MEANING("Other screens any plate can take by number, starting at 1. Their threshold tiles follow those of the plates");
    uint32_t impression SUPPLIED("Sheets of the run printed before this one. Each sheet has fibers, register and faults of the press of its own, and finds the plates worn by the ones before");
    uint32_t columns SUPPLIED("Pixels of the picture and its separations, over the whole printed size");
    uint32_t rows SUPPLIED("Rows of them");
    uint32_t exposed_rows SUPPLIED("Rows of dots in one image of the setter, 0 for all from its first row on");
    imaging_print_head head MEANING("Print head that sets fixed marks in place of the screens. Plates print where its resolution is 0");
    const imaging_plate_setter* _Nullable setter MEANING("Setter whose dots the plates are exposed at, read where they are asked for");
    shading_viewing_lamp lamp MEANING("Lamp its colors are matched in");
    imaging_sheet_light light MEANING("Lamp the finished sheet hangs in");
    imaging_whole_sheet sheet;
    float slack PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance a row of a screen can stray as it moves with the picture before it is laid again. 0 lays every frame from nothing")
        USUAL(0.3F, 0.6F);
    float interval SUPPLIED("Seconds since the frame before");
    shading_motion_field motion SUPPLIED("What the picture of motion holds");
    const void* _Nullable fields MEANING("Chain lowered for the contiguous array of plates. A control starts at the plate index times the plate size plus its member offset. Screen center in meters "
                                         "and angle in radians apply after choice. The frame covers the picture in meters. Solved rows and waves are read whole wherever the anchor moves them");
    float time SUPPLIED("Seconds at which the plate fields are read");
} imaging_print_proof;

static_assert(imaging_print_role_followed < 64U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that print a picture. It stops at separations, plates, impressions, relief or any plane of the sheet where the caller asks for it, and goes on from any the caller "
                         "holds. The bare sheet with its places and stains needs no plates") size_t
imaging_print_plan(const imaging_print_proof* proof, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
