#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [IMAGE_DENOISING]

typedef enum __attribute__((enum_extensibility(closed))) metal_pixel_format : uint32_t { metal_pixel_format_float4 = 0U, metal_pixel_format_half4 = 1U } metal_pixel_format;

typedef enum __attribute__((enum_extensibility(closed))) metal_denoise_kind : uint32_t { metal_denoise_kind_beauty, metal_denoise_kind_lightmap, metal_denoise_kind_albedo, metal_denoise_kind_normal } metal_denoise_kind;

typedef enum __attribute__((enum_extensibility(closed))) metal_denoise_quality : uint32_t { metal_denoise_quality_fast, metal_denoise_quality_balanced, metal_denoise_quality_high } metal_denoise_quality;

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
    metal_light_layer diffuse;
    metal_light_layer specular;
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

typedef enum __attribute__((enum_extensibility(closed))) metal_status : uint32_t { metal_status_done, metal_status_failed, metal_status_invalid, metal_status_unsupported, metal_status_out_of_memory, metal_status_endless } metal_status;

typedef struct metal_error metal_error;

typedef struct metal_denoiser metal_denoiser;

typedef struct metal_illumination_filter metal_illumination_filter;

typedef void (*metal_denoiser_completion)(void* _Nullable context);

// --- [OPERATIONS] ----------------------------------------------------------------------

#define METAL_DENOISER_OPERATIONS(OPERATION) \
    OPERATION(metal_, error_message_read, const char* _Nonnull, const metal_error* _Nullable error) \
    OPERATION(metal_, error_destroy, void, const metal_error* _Nullable error) \
    OPERATION( \
        metal_denoiser_, create, metal_status, uint64_t interface_digest, void* _Nullable command_queue, metal_denoiser* _Nullable* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_denoiser_, destroy, void, metal_denoiser* _Nullable denoiser) \
    OPERATION(metal_denoiser_, execute, metal_status, metal_denoiser* _Nullable denoiser, const metal_denoise_request* _Nullable request, const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_denoiser_, sync, metal_status, metal_denoiser* _Nullable denoiser, const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_, illumination_filter_create, metal_status, void* _Nullable device, metal_illumination_filter* _Nullable* _Nullable filter, const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_, illumination_filter_destroy, void, metal_illumination_filter* _Nullable filter) \
    OPERATION(metal_, \
        illumination_filter_encode, \
        metal_status, \
        metal_illumination_filter* _Nullable filter, \
        const metal_illumination_request* _Nullable request, \
        const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_, fx_spatial_descriptor_create, metal_status, void* _Nullable* _Nullable descriptor, const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_, fx_temporal_descriptor_create, metal_status, void* _Nullable* _Nullable descriptor, const metal_error* _Nullable* _Nullable error) \
    OPERATION(metal_denoiser_, retire, void, metal_denoiser* _Nullable denoiser, void* _Nullable context, metal_denoiser_completion completion)

#define METAL_DENOISER_DECLARATION(prefix, name, result, ...) [[gnu::nothrow]] result prefix##name(__VA_ARGS__);

METAL_DENOISER_OPERATIONS(METAL_DENOISER_DECLARATION)

#undef METAL_DENOISER_DECLARATION

#define METAL_DENOISER_MEMBER(prefix, name, result, ...) result (*_Nonnull name)(__VA_ARGS__);

typedef struct metal_denoiser_interface {
    METAL_DENOISER_OPERATIONS(METAL_DENOISER_MEMBER)
} metal_denoiser_interface;

#undef METAL_DENOISER_MEMBER

[[gnu::nothrow]] const metal_denoiser_interface* _Nullable metal_denoiser_interface_resolve(uint64_t expected_digest);

typedef __typeof__(&metal_denoiser_interface_resolve) metal_denoiser_interface_resolver;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
