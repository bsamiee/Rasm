#pragma once

#if !defined(__cplusplus) && __STDC_VERSION__ < 202311L
#include <assert.h>
#include <stdalign.h>
#endif
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_metal_pixel_format : uint32_t {
    rasm_metal_pixel_format_float4 = 0U,
    rasm_metal_pixel_format_half4 = 1U,
} rasm_metal_pixel_format;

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
    rasm_metal_denoise_flags_none = 0U,
    rasm_metal_denoise_flags_clean_aux = 1U << 0U,
    rasm_metal_denoise_flags_directional = 1U << 1U,
    rasm_metal_denoise_flags_ldr_srgb = 1U << 2U,
} rasm_metal_denoise_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_denoise_request {
    void* _Nullable image_buffer;
    void* _Nullable output_buffer;
    void* _Nullable albedo_buffer;
    void* _Nullable normal_buffer;
    uint32_t width;
    uint32_t height;
    float input_scale;
    rasm_metal_pixel_format format;
    rasm_metal_denoise_kind kind;
    rasm_metal_denoise_quality quality;
    rasm_metal_denoise_flags flags;
    uint32_t reserved;
} rasm_metal_denoise_request;

static_assert(sizeof(rasm_metal_denoise_request) == 64U);
static_assert(alignof(rasm_metal_denoise_request) == 8U);
static_assert(offsetof(rasm_metal_denoise_request, image_buffer) == 0U);
static_assert(offsetof(rasm_metal_denoise_request, output_buffer) == 8U);
static_assert(offsetof(rasm_metal_denoise_request, albedo_buffer) == 16U);
static_assert(offsetof(rasm_metal_denoise_request, normal_buffer) == 24U);
static_assert(offsetof(rasm_metal_denoise_request, width) == 32U);
static_assert(offsetof(rasm_metal_denoise_request, height) == 36U);
static_assert(offsetof(rasm_metal_denoise_request, input_scale) == 40U);
static_assert(offsetof(rasm_metal_denoise_request, format) == 44U);
static_assert(offsetof(rasm_metal_denoise_request, kind) == 48U);
static_assert(offsetof(rasm_metal_denoise_request, quality) == 52U);
static_assert(offsetof(rasm_metal_denoise_request, flags) == 56U);
static_assert(offsetof(rasm_metal_denoise_request, reserved) == 60U);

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

[[gnu::nothrow]] uint64_t rasm_metal_denoiser_interface_digest();

[[gnu::nothrow]] const char* rasm_metal_error_message_read(const rasm_metal_error* _Nullable error);

[[gnu::nothrow]] void rasm_metal_error_destroy(const rasm_metal_error* _Nullable error);

[[gnu::nothrow]] rasm_metal_status rasm_metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, rasm_metal_denoiser* _Nullable* _Nullable denoiser, const rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void rasm_metal_denoiser_destroy(rasm_metal_denoiser* _Nullable denoiser);

[[gnu::nothrow]] rasm_metal_status rasm_metal_denoiser_execute(
    rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_denoise_request* _Nullable request, const rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] rasm_metal_status rasm_metal_denoiser_sync(rasm_metal_denoiser* _Nullable denoiser, const rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void* _Nullable rasm_metal_fx_spatial_descriptor_create(const rasm_metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void* _Nullable rasm_metal_fx_temporal_descriptor_create(const rasm_metal_error* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
