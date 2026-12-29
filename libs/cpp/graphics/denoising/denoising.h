#pragma once

#include <stdint.h>

#include "data/parameters/parameter.h"
#include "graphics/scheduling/queue.h"
#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) denoising_kind : uint32_t {
    denoising_kind_beauty MEANING("Light of a finished view"),
    denoising_kind_lightmap MEANING("Light gathered over the surfaces of a scene"),
    denoising_kind_directional_lightmap MEANING("Directions stored beside a lightmap, from -1 to 1"),
    denoising_kind_albedo MEANING("Color of surfaces without their light"),
    denoising_kind_normal MEANING("Normals, from -1 to 1")
} denoising_kind;

typedef enum __attribute__((enum_extensibility(closed))) denoising_quality : uint32_t { denoising_quality_fast, denoising_quality_balanced, denoising_quality_high } denoising_quality;

typedef enum __attribute__((enum_extensibility(closed))) denoising_encoding : uint32_t {
    denoising_encoding_hdr MEANING("Linear light without an upper end"),
    denoising_encoding_linear MEANING("Linear light from 0 to 1"),
    denoising_encoding_srgb MEANING("Values from 0 to 1 on the sRGB curve. A texture in an sRGB format reads as linear")
} denoising_encoding;

typedef enum __attribute__((enum_extensibility(closed))) denoising_guides : uint32_t {
    denoising_guides_noisy MEANING("Read as they are, and trusted less"),
    denoising_guides_filtered MEANING("Cleaned first in memory of the filter, which costs one more filter each"),
    denoising_guides_clean MEANING("Free of noise already")
} denoising_guides;

typedef struct denoising_request {
    METAL_OBJECT(MTLTexture)
    image MEANING("Two-dimensional texture of color that Metal tracks. One of four half or float channels over a buffer is read in place and any other is copied. Packed and normalized formats are "
                  "converted, for which shaders have to be able to read them. The filter keeps it until its next request");
    METAL_OBJECT(MTLTexture)
    _Nullable output MEANING("Texture of the same size, null to write over the image. Its alpha is that of the image. In another format than the image, shaders have to be able to read the one and "
                             "write the other");
    METAL_OBJECT(MTLTexture) _Nullable albedo MEANING("Color of the surfaces in the picture in any of these formats, for beauty alone. It keeps edges and patterns the light hides");
    METAL_OBJECT(MTLTexture) _Nullable normal MEANING("Normals of the surfaces in the picture from -1 to 1, beside an albedo");
    const uint32_t* _Nullable cancelled MEANING("Read between steps. Any thread sets it to other than 0 to leave out the rest, which can leave the output cleaned in part");
    double* _Nullable share MEANING("Set between steps to the share of the work done. With this or cancelled the call returns once the GPU has finished");
    MEANING("Called once, on a thread of the library, when nothing of the request is in use any longer. Requests report in the order they end, each its own outcome, and the callee releases the "
            "NSError. Null makes the call itself wait and answer") void (*_Nullable finished)(void* _Nullable context, scheduling_status status, void* _Nullable error);
    void* _Nullable context;
    uint64_t memory MEANING("Most bytes to take beside the textures, 0 for the choice of the library. Where it is short, guides are copied in half precision and the work takes longer. A refusal "
                            "states the least under "
                            "SCHEDULING_ERROR_LEAST_KEY, and below a mebibyte the filter works in the least it can");
    denoising_kind kind;
    denoising_quality quality;
    denoising_encoding encoding MEANING("How a beauty picture is stored");
    denoising_guides guides;
    float input_scale MEANING("Factor that brings the light near 1, 0 to measure it in every picture");
} denoising_request;

static_assert(sizeof(denoising_request) == 96U && alignof(denoising_request) == 8U);

typedef struct denoising_reach {
    uint32_t pixels MEANING("Pixels on every side of one that its cleaned value depends on");
    uint32_t grid MEANING("Pixels of the picture a window starts on a multiple of");
} denoising_reach;

static_assert(sizeof(denoising_reach) == 8U && alignof(denoising_reach) == 4U);

// --- [INTERFACE]

typedef struct REFERENCE SENDABLE denoising_filter denoising_filter;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Done where the digest is that of the headers this library was built from") scheduling_status denoising_interface_verify(uint64_t digest);

[[gnu::nothrow]] MEANING("Creates a filter that submits each request to the supplied queue") scheduling_status denoising_filter_create(METAL_OBJECT(MTLCommandQueue) queue
    MEANING("Queue every request runs on, in order with the work the caller commits there. Frames on it wait behind a large picture, so a view that goes on drawing keeps another. A picture drawn on "
            "another queue, Metal 4 included, is awaited by a buffer committed here first that waits for its event"),
    denoising_filter* _Nullable* _Nonnull filter,
    void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Puts the request on the queue behind the ones before it, so what the caller commits next sees the finished picture. Any thread may call. The first request of a kind with "
                         "another size, format, quality or memory waits for the ones before it. An answer other than done leaves nothing in use, names the field at fault under "
                         "SCHEDULING_ERROR_CONTROL_KEY, and finished is not called") scheduling_status
denoising_filter_execute(denoising_filter* filter, const denoising_request* request, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Answers how to clean a picture in windows, for the network that reads farthest. A window starts on the grid and goes on for the reach past the part kept of it, or to the "
                         "edge of the picture. With one input_scale for all windows, the kept parts join as if the whole picture were cleaned. The call waits for the requests before it and builds a "
                         "small network, so one answer serves every picture") scheduling_status
denoising_filter_reach_read(
    denoising_filter* filter, denoising_guides guides MEANING("How requests take their guides, as filtered ones read twice as far"), denoising_reach* reach, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Returns at once and frees the filter when its requests have ended. The library has to stay loaded") void denoising_filter_destroy(denoising_filter* _Nullable filter);

// --- [RUNTIME]

#define DENOISING_OPERATIONS(OPERATION) OPERATION(filter_create) OPERATION(filter_execute) OPERATION(filter_reach_read) OPERATION(filter_destroy)

#define DENOISING_MEMBER(name) __typeof__(&denoising_##name) _Nonnull const name;

typedef struct denoising_interface {
    DENOISING_OPERATIONS(DENOISING_MEMBER)
} denoising_interface;

#undef DENOISING_MEMBER

[[gnu::nothrow]] MEANING("Operations of this library, read after verifying its interface. Keep the library loaded until every handle it made is destroyed")
const denoising_interface* denoising_interface_read(void);

typedef __typeof__(&denoising_interface_verify) denoising_interface_verifier;

typedef __typeof__(&denoising_interface_read) denoising_interface_reader;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
