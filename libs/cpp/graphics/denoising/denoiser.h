#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [IMAGE_DENOISING]

typedef enum metal_pixel_format : uint32_t { metal_pixel_format_float4 = 0U, metal_pixel_format_half4 = 1U } metal_pixel_format;

typedef enum metal_denoise_kind : uint32_t { metal_denoise_kind_beauty, metal_denoise_kind_lightmap, metal_denoise_kind_albedo, metal_denoise_kind_normal } metal_denoise_kind;

typedef enum metal_denoise_quality : uint32_t { metal_denoise_quality_fast, metal_denoise_quality_balanced, metal_denoise_quality_high } metal_denoise_quality;

typedef enum __attribute__((flag_enum)) metal_denoise_flags : uint32_t {
    metal_denoise_flags_none = 0U,
    metal_denoise_flags_clean_aux = 1U << 0U,
    metal_denoise_flags_directional = 1U << 1U,
    metal_denoise_flags_ldr_srgb = 1U << 2U,
    metal_denoise_flags_ldr_linear = 1U << 3U
} metal_denoise_flags;

typedef struct metal_denoise_plane {
    void* _Nullable buffer;
    uint64_t byte_offset;
    uint64_t row_bytes;
    metal_pixel_format format;
    uint32_t reserved;
} metal_denoise_plane;

typedef struct metal_denoise_request {
    metal_denoise_plane image;
    metal_denoise_plane output;
    metal_denoise_plane albedo;
    metal_denoise_plane normal;
    uint32_t width;
    uint32_t height;
    float input_scale;
    metal_denoise_kind kind;
    metal_denoise_quality quality;
    metal_denoise_flags flags;
    uint32_t memory_budget_mib;
    uint32_t reserved;
} metal_denoise_request;

static_assert(sizeof(metal_denoise_plane) == 32U);
static_assert(alignof(metal_denoise_plane) == 8U);
static_assert(sizeof(metal_denoise_request) == 160U);
static_assert(alignof(metal_denoise_request) == 8U);

// --- [ILLUMINATION]

enum { metal_illumination_fewest_rounds = 2, metal_illumination_most_rounds = 16 };

typedef struct metal_light_layer {
    void* _Nullable light;
    void* _Nullable albedo;
} metal_light_layer;

typedef struct metal_illumination_request {
    void* _Nullable commands;
    metal_light_layer layers[2];
    void* _Nullable linear_depth;
    void* _Nullable world_normal;
    void* _Nullable pixels_moved;
    void* _Nullable output;
    float input_scale;
    float depth_tolerance;
    float normal_exponent;
    float luminance_tolerance;
    float renewal;
    uint32_t rounds;
} metal_illumination_request;

static_assert(sizeof(metal_illumination_request) == 96U);
static_assert(alignof(metal_illumination_request) == 8U);

// --- [INTERFACE]

typedef enum metal_status : uint32_t { metal_status_done, metal_status_failed, metal_status_invalid, metal_status_unsupported, metal_status_out_of_memory, metal_status_endless } metal_status;

typedef struct metal_error metal_error;

typedef struct metal_denoiser metal_denoiser;

typedef struct metal_illumination_filter metal_illumination_filter;

typedef void (*metal_denoiser_completion)(void* _Nullable context);

typedef struct metal_denoiser_interface {
    uint64_t digest;
    const char* _Nonnull (*_Nonnull error_message_read)(const metal_error* _Nullable error);
    void (*_Nonnull error_destroy)(const metal_error* _Nullable error);
    metal_status (*_Nonnull create)(uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error);
    void (*_Nonnull destroy)(metal_denoiser* _Nullable denoiser);
    metal_status (*_Nonnull execute)(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error);
    metal_status (*_Nonnull sync)(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error);
    metal_illumination_filter* _Nullable (*_Nonnull illumination_filter_create)(void* _Nullable device, const metal_error* _Nullable* _Nullable error);
    void (*_Nonnull illumination_filter_destroy)(metal_illumination_filter* _Nullable filter);
    metal_status (*_Nonnull illumination_filter_encode)(
        metal_illumination_filter* _Nullable filter, const metal_illumination_request* _Nullable request, const metal_error* _Nullable* _Nullable error);
    void* _Nullable (*_Nonnull fx_spatial_descriptor_create)(const metal_error* _Nullable* _Nullable error);
    void* _Nullable (*_Nonnull fx_temporal_descriptor_create)(const metal_error* _Nullable* _Nullable error);
    void (*_Nonnull retire)(metal_denoiser* _Nullable denoiser, void* _Nullable context, metal_denoiser_completion completion);
} metal_denoiser_interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] const metal_denoiser_interface* metal_denoiser_interface_read();

// --- [ERROR_REPORTING]

[[gnu::nothrow]] const char* metal_error_message_read(const metal_error* _Nullable error);

[[gnu::nothrow]] void metal_error_destroy(const metal_error* _Nullable error);

// --- [IMAGE_DENOISING]

[[gnu::nothrow]] metal_status metal_denoiser_create(
    uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void metal_denoiser_destroy(metal_denoiser* _Nullable denoiser);

[[gnu::nothrow]] void metal_denoiser_retire(metal_denoiser* _Nullable denoiser, void* _Nullable context, metal_denoiser_completion completion);

[[gnu::nothrow]] metal_status metal_denoiser_execute(metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] metal_status metal_denoiser_sync(metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error);

// --- [ILLUMINATION]

[[gnu::nothrow]] metal_illumination_filter* _Nullable metal_illumination_filter_create(void* _Nullable device, const metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void metal_illumination_filter_destroy(metal_illumination_filter* _Nullable filter);

[[gnu::nothrow]] metal_status metal_illumination_filter_encode(
    metal_illumination_filter* _Nullable filter, const metal_illumination_request* _Nullable request, const metal_error* _Nullable* _Nullable error);

// --- [METALFX]

[[gnu::nothrow]] void* _Nullable metal_fx_spatial_descriptor_create(const metal_error* _Nullable* _Nullable error);

[[gnu::nothrow]] void* _Nullable metal_fx_temporal_descriptor_create(const metal_error* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
