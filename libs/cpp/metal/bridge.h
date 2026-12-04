#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmMetalDenoiseKind : uint32_t {
    RasmMetalDenoiseKindBeauty,
    RasmMetalDenoiseKindLightmap,
    RasmMetalDenoiseKindAlbedo,
    RasmMetalDenoiseKindNormal,
} RasmMetalDenoiseKind;

typedef enum RasmMetalDenoiseQuality : uint32_t {
    RasmMetalDenoiseQualityDefault,
    RasmMetalDenoiseQualityFast,
    RasmMetalDenoiseQualityBalanced,
    RasmMetalDenoiseQualityHigh,
} RasmMetalDenoiseQuality;

typedef enum RasmMetalDenoiseFlags : uint32_t {
    RasmMetalDenoiseFlagsNone = 0U,
    RasmMetalDenoiseFlagsHdr = 1U << 0U,
    RasmMetalDenoiseFlagsCleanAux = 1U << 1U,
    RasmMetalDenoiseFlagsDirectional = 1U << 2U,
} RasmMetalDenoiseFlags;

typedef uint8_t (*RasmMetalProgressCallback)(void* _Nullable context, double progress);

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmMetalDenoiseRequest {
    void* image_buffer;
    void* _Nullable albedo_buffer;
    void* _Nullable normal_buffer;
    RasmMetalProgressCallback _Nullable progress;
    void* _Nullable progress_context;
    uint32_t width;
    uint32_t height;
    RasmMetalDenoiseKind kind;
    RasmMetalDenoiseQuality quality;
    RasmMetalDenoiseFlags flags;
} RasmMetalDenoiseRequest;

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum RasmMetalStatus : uint32_t {
    RasmMetalStatusDone,
    RasmMetalStatusDeclined,
    RasmMetalStatusInvalid,
    RasmMetalStatusUnsupported,
    RasmMetalStatusOutOfMemory,
    RasmMetalStatusCancelled,
} RasmMetalStatus;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct RasmMetalDenoiser RasmMetalDenoiser;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] RasmMetalStatus rasm_metal_denoiser_create(uint64_t interface_digest, void* command_queue, RasmMetalDenoiser* _Nullable* _Nonnull denoiser);

[[gnu::nothrow]] void rasm_metal_denoiser_destroy(RasmMetalDenoiser* denoiser);

[[gnu::nothrow]] RasmMetalStatus rasm_metal_denoiser_execute(RasmMetalDenoiser* denoiser, const RasmMetalDenoiseRequest* request);

[[gnu::nothrow]] void* _Nullable rasm_metal_mps_convolution_create(void* device, uint32_t width, uint32_t height, const float* weights);

[[gnu::nothrow]] void* _Nullable rasm_metal_fx_spatial_descriptor_create();

[[gnu::nothrow]] void* _Nullable rasm_metal_fx_temporal_descriptor_create();

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
