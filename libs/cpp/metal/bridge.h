#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
#define RASM_METAL_BEGIN \
    extern "C" { \
    _Pragma("clang assume_nonnull begin")
#define RASM_METAL_END \
    _Pragma("clang assume_nonnull end") \
    }
#else
#define RASM_METAL_BEGIN _Pragma("clang assume_nonnull begin")
#define RASM_METAL_END _Pragma("clang assume_nonnull end")
#endif

RASM_METAL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum RasmMetalDenoiseKind {
    RasmMetalDenoiseKindBeauty,
    RasmMetalDenoiseKindLightmap,
    RasmMetalDenoiseKindAlbedo,
    RasmMetalDenoiseKindNormal,
} RasmMetalDenoiseKind;

typedef enum RasmMetalDenoiseQuality {
    RasmMetalDenoiseQualityDefault,
    RasmMetalDenoiseQualityFast,
    RasmMetalDenoiseQualityBalanced,
    RasmMetalDenoiseQualityHigh,
} RasmMetalDenoiseQuality;

typedef enum RasmMetalDenoiseFlagBits {
    RasmMetalDenoiseFlagBitsHdr = 1U << 0U,
    RasmMetalDenoiseFlagBitsCleanAux = 1U << 1U,
    RasmMetalDenoiseFlagBitsDirectional = 1U << 2U,
} RasmMetalDenoiseFlagBits;

typedef uint32_t RasmMetalDenoiseFlags;

typedef uint8_t (*RasmMetalProgressCallback)(void* _Nullable context, double progress);

// --- [MODELS] --------------------------------------------------------------------------

typedef struct RasmMetalDenoiseRequest {
    void* color_buffer;
    void* _Nullable albedo_buffer;
    void* _Nullable normal_buffer;
    void* output_buffer;
    RasmMetalProgressCallback _Nullable progress;
    void* _Nullable progress_context;
    uint32_t width;
    uint32_t height;
    RasmMetalDenoiseKind kind;
    RasmMetalDenoiseQuality quality;
    RasmMetalDenoiseFlags flags;
    uint32_t reserved;
} RasmMetalDenoiseRequest;

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum RasmMetalStatus {
    RasmMetalStatusDone,
    RasmMetalStatusDeclined,
    RasmMetalStatusMissing,
    RasmMetalStatusInvalid,
    RasmMetalStatusUnsupported,
    RasmMetalStatusOutOfMemory,
    RasmMetalStatusCancelled,
} RasmMetalStatus;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct RasmMetalDenoiser RasmMetalDenoiser;

// --- [OPERATIONS] ----------------------------------------------------------------------

__attribute__((nothrow)) RasmMetalStatus rasm_metal_denoiser_create(uint64_t interface_digest, void* command_queue, RasmMetalDenoiser* _Nullable* _Nonnull denoiser);

__attribute__((nothrow)) void rasm_metal_denoiser_destroy(RasmMetalDenoiser* denoiser);

__attribute__((nothrow)) RasmMetalStatus rasm_metal_denoiser_execute(RasmMetalDenoiser* denoiser, const RasmMetalDenoiseRequest* request);

__attribute__((nothrow)) RasmMetalStatus rasm_metal_ci_context_create(void* device, void* _Nullable* _Nonnull context);

__attribute__((nothrow)) RasmMetalStatus rasm_metal_ci_image_from_texture(void* texture, void* _Nullable* _Nonnull image);

__attribute__((nothrow)) RasmMetalStatus rasm_metal_mps_convolution_create(void* device, uint32_t width, uint32_t height, const float* weights, size_t count, void* _Nullable* _Nonnull kernel);

__attribute__((nothrow)) RasmMetalStatus rasm_metal_fx_spatial_descriptor_create(void* _Nullable* _Nonnull descriptor);

__attribute__((nothrow)) RasmMetalStatus rasm_metal_fx_temporal_descriptor_create(void* _Nullable* _Nonnull descriptor);

RASM_METAL_END
