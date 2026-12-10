#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h> // IWYU pragma: export
#if __STDC_HOSTED__ && __has_include(<simd/packed.h>)
#include <simd/packed.h> // IWYU pragma: export
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
typedef metal::texture2d<float, metal::access::read> rasm_metal_table_texture;
#else
#if !__STDC_HOSTED__ || !__has_include(<simd/packed.h>)
typedef struct packed_float2 {
    float x;
    float y;
} packed_float2;

typedef struct packed_float4 {
    float x;
    float y;
    float z;
    float w;
} packed_float4;
#endif

typedef struct packed_float3 {
    float x;
    float y;
    float z;
} packed_float3;

typedef struct rasm_metal_table_texture {
    uint64_t handle;
} rasm_metal_table_texture;
#endif

typedef packed_float4 rasm_metal_packed_quaternion;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_metal_packed_float3x2 {
    packed_float2 rows[3];
} rasm_metal_packed_float3x2;

typedef struct rasm_metal_packed_float3x3 {
    packed_float3 c0;
    packed_float3 c1;
    packed_float3 c2;
} rasm_metal_packed_float3x3;

typedef struct rasm_metal_packed_float4x4 {
    packed_float4 rows[4];
} rasm_metal_packed_float4x4;

typedef struct rasm_metal_step_header {
    uint32_t stride;
    uint32_t reserved[3];
} rasm_metal_step_header;

typedef struct rasm_metal_grid_origin {
    uint32_t x;
    uint32_t y;
} rasm_metal_grid_origin;

typedef struct rasm_metal_step_window {
    uint32_t start;
    uint32_t end;
} rasm_metal_step_window;

#ifdef __METAL_VERSION__
template <typename T>
struct Optional {
    T value;
    bool has_value;
};

static_assert(sizeof(rasm_metal_table_texture) == sizeof(uint64_t), "rasm_metal_table_texture size differs from MTLResourceID");
static_assert(sizeof(rasm_metal_step_header) == 16, "rasm_metal_step_header size differs from parameters alignment");
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto transform(const rasm_metal_packed_float4x4 matrix) -> metal::float4x4 {
    return metal::float4x4(float4(matrix.rows[0]), float4(matrix.rows[1]), float4(matrix.rows[2]), float4(matrix.rows[3]));
}

inline auto transform(const rasm_metal_packed_float3x2 matrix) -> metal::float3x2 { return metal::float3x2(float2(matrix.rows[0]), float2(matrix.rows[1]), float2(matrix.rows[2])); }

inline auto transform(const rasm_metal_packed_float3x3 matrix) -> metal::float3x3 { return metal::float3x3(float3(matrix.c0), float3(matrix.c1), float3(matrix.c2)); }

inline auto grid_position(const uint2 within, const rasm_metal_grid_origin origin) -> uint2 { return within + uint2(origin.x, origin.y); }

inline auto pixel_offset(const uint2 position, const float2 extent) -> float2 { return float2(position) + 0.5F - extent / 2.0F; }

inline auto device_point(const uint2 position, const float2 extent) -> float2 { return pixel_offset(position, extent) * (float2(2.0F, -2.0F) / extent); }

inline auto table_size(const rasm_metal_table_texture table) -> uint { return table.get_width() * table.get_height(); }

inline auto table_entry(const rasm_metal_table_texture table, const uint index) -> float4 { return table.read(uint2(index % table.get_width(), index / table.get_width())); }

inline auto unassociated(const float4 stored) -> float4 { return stored.a > 0.0F && stored.a < 1.0F ? float4(stored.rgb / stored.a, stored.a) : stored; }

inline auto associated(const float4 straight) -> float4 { return straight.a > 0.0F && straight.a < 1.0F ? float4(straight.rgb * straight.a, straight.a) : straight; }

template <typename T, typename F>
inline auto shared(threadgroup T& slot, const uint index, const F& made) -> const threadgroup T& {
    if (index == 0U) {
        slot = made();
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    return slot;
}

template <typename Predicate>
inline auto partition_point(const uint first, const uint last, const Predicate before) -> uint {
    uint low = first;
    uint high = last;
    while (low < high) {
        const uint middle = (low + high) / 2U;
        if (before(middle)) {
            low = middle + 1U;
        } else {
            high = middle;
        }
    }
    return low;
}

template <typename Parameters>
inline auto parameters_of(const device uchar* const record) -> Parameters {
    return *reinterpret_cast<const device Parameters*>(record + sizeof(rasm_metal_step_header));
}

template <typename T>
inline auto load_uniforms(const device void* const ptr, const int size) -> T {
    return ptr != nullptr && size >= static_cast<int>(sizeof(T)) ? *reinterpret_cast<const device T*>(ptr) : T{};
}

inline auto next_record(const device uchar* const record) -> const device uchar* { return record + reinterpret_cast<const device rasm_metal_step_header*>(record)->stride; }

template <typename Parameters>
inline auto step_after(const device uchar* const buffer) -> const device uchar* {
    return buffer + (sizeof(Parameters) + sizeof(rasm_metal_step_header) - 1U) / sizeof(rasm_metal_step_header) * sizeof(rasm_metal_step_header);
}

template <typename Parameters>
inline auto payload_after(const device uchar* const record) -> const device uchar* {
    return step_after<Parameters>(record + sizeof(rasm_metal_step_header));
}
#endif
