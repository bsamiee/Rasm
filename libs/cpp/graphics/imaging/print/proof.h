#pragma once

#include <stddef.h>
#include <stdint.h>

#include "copying.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PRINT]

typedef enum __attribute__((enum_extensibility(closed))) print_role : uint32_t {
    print_role_picture MEANING("Linear color to print with coverage in alpha, over the whole printed size"),
    print_role_artwork MEANING("Channels drawn for plates of their own, four to a plane, over the same size"),
    print_role_toner MEANING("Finished copy, as imaging_copy_role_picture holds it, over the same size. What is dark in it lies on the sheet as the toner of the first plate, and no plate prints"),
    print_role_bends MEANING("Shifts the rows of a screen follow, meters across in red and down in green, over the same size"),
    print_role_form MEANING("Directions the rows of a screen follow in place of those these pictures show, as imaging_structure_plan measures them, over the same size"),
    print_role_tooth MEANING("Height of the bare stock over the sheet, meters, or the prepared picture its tooth repeats"),
    print_role_mark MEANING("Picture whose dark parts print first in every cell, in place of the drawn mark"),
    print_role_labels MEANING("Name of each plate, one plane a plate"),
    print_role_films MEANING("Tones of every plate over all colors"),
    print_role_thresholds MEANING("Screens of all plates one below another"),
    print_role_separations MEANING("Gray separations, trapped, grown and curved, with no fault of the press, four plates to a plane"),
    print_role_edges MEANING("Screened plates where each one landed on the sheet as it lies, with their slur, as the distance to the edge of a mark, pixels, below 0 where they print"),
    print_role_bits MEANING("Plates at the setter's dots, eight to a byte with the first in the highest bit, one plane a plate"),
    print_role_impressions
    MEANING("Share of each pixel under each ink, then the mean film in full films. A caller that goes on from it hands in the picture or its separations too, for the ink around the view"),
    print_role_relief MEANING("Height of the print over the bare sheet, meters"),
    print_role_chart MEANING("Color of every combination of solids. The bits of a pixel's number say which plates print"),
    print_role_beneath MEANING("Reflectance of the sheet this one lies on, as print_role_reflectance holds it. None for a pile of the same stock"),
    print_role_beneath_relief MEANING("Relief of the sheet this one lies on, as print_role_surface holds it"),
    print_role_bare_sheet MEANING("Height of the bare sheet, meters, its slope across and down, and its coverage"),
    print_role_place MEANING("Step from a pixel to its place on the sheet laid flat, meters, share of the print lost there, then the share of the sheet's weight left, below 0 where its back is up"),
    print_role_stain MEANING("Browning, tar, char and water in the sheet"),
    print_role_reflectance MEANING("Light the printed sheet turns back with what lies beneath it, its coverage in alpha"),
    print_role_surface MEANING("Height of the printed sheet, meters, its slope across and down, and its coverage"),
    print_role_specular MEANING("Light its face mirrors straight on, then its roughness"),
    print_role_transmission MEANING("Light it passes from behind, then the share of metal in its face"),
    print_role_sheet MEANING("Printed sheet in the light it hangs in, premultiplied"),
    print_role_inks MEANING("Solved inks, a row for each plate, as a halftone drawn in a color step reads them beside films and thresholds"),
    print_role_passed MEANING("Light the inks of a print pass once, without their sheet"),
    print_role_back MEANING("Print on the back of the sheet, as print_role_passed of its own plan holds it for the place seen from behind, whose center lies across from this one"),
    print_role_strokes MEANING("Drawn directions in red and green, 0 where nothing is drawn, over the size of the picture. They lead the rows of a screen, the farther the longer the vectors are"),
    print_role_positions MEANING("Positions of a surface with coverage in alpha, whose bending leads where no stroke does"),
    print_role_normals MEANING("Normal map that leads where neither says anything. The picture leads where none of these does"),
    print_role_outlines MEANING("Red on the near side of an outline and green on its far side, as the outlines kernels write them, and both on a drawn line. No row of a screen passes"),
    print_role_motion MEANING("Motion that carries the rows of the frame before"),
    print_role_emission
    MEANING("Light its fluorescent inks give off under the lamp, which print_role_reflectance holds too, then the mean wavelength of what excites them, um. A renderer with lamps of "
            "its own takes it off that color and adds it by their light at that wavelength"),
    print_role_rows MEANING("Rows of the first solved field. Each of the eight takes two roles, its rows and then their waves. A caller that draws one sheet in windows takes them once "
                            "and holds them. Where slack and interval are above 0 the plan keeps them from frame to frame")
} print_role;

typedef struct Print_head {
    Print_raster marks;
    Plate_diffusion diffusion;
} Print_head;

ROWS(Print_plate);

typedef struct Print_proof {
    Print_process process MEANING("The plan takes the count from the plates, the size of the whole sheet where size is 0, and the scale from the width of the picture asked for where texel_size is 0");
    Print_plate_rows plates MEANING("Plates in print order, first ink lowest");
    uint32_t impression SUPPLIED("Sheets of the run printed before this one. Each sheet has fibers, register and faults of the press of its own, and finds the plates worn by the ones before");
    uint32_t columns SUPPLIED("Pixels of the picture and its separations, over the whole printed size");
    uint32_t rows SUPPLIED("Rows of them");
    uint32_t exposed_rows SUPPLIED("Rows of dots in one image of the setter, 0 for all from its first row on");
    Print_head head MEANING("Print head that sets fixed marks in place of the screens. Plates print where its resolution is 0");
    const Plate_setter* _Nullable setter MEANING("Setter whose dots the plates are exposed at, read where they are asked for");
    Viewing_lamp lamp;
    Whole_sheet sheet MEANING("The plan counts its rows");
    float slack PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance a row of a screen can stray as it moves with the picture before it is laid again. 0 lays every frame from nothing")
        USUAL(0.3F, 0.6F);
    float interval SUPPLIED("Seconds since the frame before");
    motion_field motion SUPPLIED("What the picture of motion holds");
} Print_proof;

static_assert(print_role_rows + 2U * screen_tile_fields <= 64U);

// --- [COPIES]

typedef struct Scanned_picture {
    Imaging_scan scan;
    Scan_key_rows keys MEANING("Ways the sheet was moved while the lamp traveled, down the scan");
    uint32_t columns SUPPLIED("Pixels of the sheet or picture on the glass, over its whole size");
    uint32_t rows SUPPLIED("Rows of them");
} Scanned_picture;

typedef struct Photographed_page {
    Imaging_page_photograph photograph;
    uint32_t columns SUPPLIED("Pixels of the page or spread, over its whole size");
    uint32_t rows SUPPLIED("Rows of them");
} Photographed_page;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_scan_role : uint32_t {
    imaging_scan_role_reflectance MEANING("What the sheet turns back with coverage in alpha, or any finished picture, linear and premultiplied"),
    imaging_scan_role_relief MEANING("Height of the sheet, its slope and coverage, as imaging_sheet_surface writes them. A flat picture has none"),
    imaging_scan_role_picture MEANING("The scan or photograph, linear")
} Imaging_scan_role;

typedef enum __attribute__((enum_extensibility(closed))) Imaging_copy_role : uint32_t {
    imaging_copy_role_original MEANING("Picture on the glass as reflectance with coverage in alpha, linear and premultiplied"),
    imaging_copy_role_charge MEANING("Darkness the drum holds before toner, of the last copy"),
    imaging_copy_role_picture MEANING("The last copy as reflectance, linear. The plan of a print takes it as print_role_toner, so the copy can be folded, torn and wetted")
} Imaging_copy_role;

typedef struct Imaging_copy_run {
    Photocopier machine;
    uint32_t copies PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Copies made one from another. Each advances the draw by one") USUAL(1.0F, 8.0F);
    uint32_t columns SUPPLIED("Pixels of the original, over the whole sheet on the glass");
    uint32_t rows SUPPLIED("Rows of them");
} Imaging_copy_run;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that print a picture. It stops at separations, plates, impressions, relief or any plane of the sheet where the caller asks for it, and goes on from any the caller "
                         "holds. The bare sheet with its places and stains needs no plates") size_t
imaging_print_plan(const Print_proof* proof, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that scan a sheet or any picture") size_t imaging_scan_plan(
    const Scanned_picture* scanned, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that photograph a page or an open book") size_t imaging_page_photograph_plan(
    const Photographed_page* photographed, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that copy a picture, each copy made from the one before") size_t imaging_copy_plan(
    const Imaging_copy_run* run, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
