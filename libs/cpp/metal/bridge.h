#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_metal_denoise_kind : uint32_t {
    rasm_metal_denoise_kind_beauty,
    rasm_metal_denoise_kind_lightmap,
    rasm_metal_denoise_kind_albedo,
    rasm_metal_denoise_kind_normal,
} rasm_metal_denoise_kind;

typedef enum rasm_metal_denoise_quality : uint32_t {
    rasm_metal_denoise_quality_fast,
    rasm_metal_denoise_quality_balanced,
    rasm_metal_denoise_quality_high,
} rasm_metal_denoise_quality;

typedef enum __attribute__((flag_enum)) rasm_metal_denoise_flags : uint32_t {
    rasm_metal_denoise_flags_clean_aux = 1U << 0U,
    rasm_metal_denoise_flags_directional = 1U << 1U,
} rasm_metal_denoise_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_denoise_request {
    void* _Nullable image_buffer;
    void* _Nullable albedo_buffer;
    void* _Nullable normal_buffer;
    uint32_t width;
    uint32_t height;
    rasm_metal_denoise_kind kind;
    rasm_metal_denoise_quality quality;
    rasm_metal_denoise_flags flags;
#ifdef __cplusplus
    uint32_t reserved = 0;
#else
    uint32_t reserved;
#endif
} rasm_metal_denoise_request;

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum rasm_metal_status : uint32_t {
    rasm_metal_status_done,
    rasm_metal_status_failed,
    rasm_metal_status_invalid,
    rasm_metal_status_unsupported,
    rasm_metal_status_out_of_memory,
} rasm_metal_status;

typedef struct rasm_metal_error rasm_metal_error;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_metal_denoiser rasm_metal_denoiser;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const char* rasm_metal_error_message_read(const rasm_metal_error* _Nullable error);

[[gnu::nothrow]] void rasm_metal_error_destroy(rasm_metal_error* _Nullable error);

[[gnu::nothrow]] rasm_metal_status
rasm_metal_denoiser_create(uint64_t interface_digest, void* _Nullable command_queue, rasm_metal_denoiser* _Nullable* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void rasm_metal_denoiser_destroy(rasm_metal_denoiser* _Nullable denoiser);

[[gnu::nothrow]] rasm_metal_status
rasm_metal_denoiser_execute(rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_denoise_request* _Nullable request, rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] rasm_metal_status rasm_metal_denoiser_sync(rasm_metal_denoiser* _Nullable denoiser, rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void* _Nullable rasm_metal_fx_spatial_descriptor_create(rasm_metal_error* _Nullable* _Nonnull error);

[[gnu::nothrow]] void* _Nullable rasm_metal_fx_temporal_descriptor_create(rasm_metal_error* _Nullable* _Nonnull error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
