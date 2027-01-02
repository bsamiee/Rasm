#pragma once

#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/queue.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_print_job {
    const char* press MEANING("Name of an imaging_print_proof preset");
    packed_float2 size MEANING("Width and height of the picture in meters");
    packed_float2 place MEANING("Middle of the picture from the middle of the sheet in meters");
    packed_float2 paper MEANING("Width and height of the sheet in meters");
    packed_float2 center MEANING("Middle of the window from the middle of the sheet in meters");
    float texel MEANING("Meters per output pixel");
    uint32_t impression;
    uint32_t columns;
    uint32_t rows;
    uint32_t width;
    uint32_t height;
    float* picture MEANING("Columns by rows of premultiplied linear Rec.709 pixels in red, green, blue, alpha order");
    float* reflectance MEANING("Width by height of printed color and coverage in that order");
    float* stock MEANING("Color and coverage before printing");
    float* relief MEANING("Height, slopes and coverage");
    float* specular MEANING("Mirror color and roughness");
    float* transmission MEANING("Light passed and metal share");
    float* emission MEANING("Fluorescent light and its excitation wavelength");
} material_print_job;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Print a sheet and its bare paper on the processor into six four-channel planes") scheduling_status material_print_sheet(
    const material_print_job* _Nullable job, void* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
