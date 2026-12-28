#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Color_program_limit : uint32_t { color_program_limit_steps = 64U } Color_program_limit;

typedef struct Step_table {
    uint32_t stride MEANING("Bytes to the next table of the step");
    uint32_t width;
    uint32_t height;
    uint32_t reserved;
} Step_table;

static_assert(sizeof(Color_program_limit) == 4U && alignof(Color_program_limit) == 4U);
static_assert(sizeof(Step_table) == sizeof(metal_step_header) && alignof(Step_table) == alignof(metal_step_header));

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"

struct Table_texels {
    const device packed_float4* texels;
    uint2 extent;

    static auto of(const device uchar* const tables, const int index) -> Table_texels {
        const device uchar* const at = unrolled<0, 4>(tables, [&](const int table, const device uchar* const held) { return table < index ? next_record(held) : held; });
        const Step_table table = *reinterpret_cast<const device Step_table*>(at);
        return {reinterpret_cast<const device packed_float4*>(at + sizeof(Step_table)), uint2(table.width, table.height)};
    }

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 { return texels[at.y * extent.x + at.x]; }
};

template <typename... Argument>
struct Step_arguments {};

template <typename Parameters>
struct Step_record {
    [[gnu::always_inline]] static auto of(const device uchar* const step) -> Parameters { return parameters_of<Parameters>(step); }
};

template <typename Parameters>
struct Step_record<const device Parameters&> {
    [[gnu::always_inline]] static auto of(const device uchar* const step) -> const device Parameters& { return *reinterpret_cast<const device Parameters*>(step + sizeof(metal_step_header)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto table_missing(const Table_texels table) -> bool { return table.extent.x == 0U; }

static inline auto table_missing(const metal_table_texture table) -> bool { return metal::is_null_texture(table); }

static inline auto table_entry(const Table_texels table, const uint index) -> float4 { return table.texels[index]; }

template <typename Call>
[[gnu::always_inline]] inline auto with_arguments(const device uchar* const, const Call call, Step_arguments<>) {
    return call();
}

template <typename Call, typename Parameters, typename... Table, int... Index>
[[gnu::always_inline]] inline auto with_tables(const device uchar* const step, const Call call, Step_arguments<Parameters, Table...>, metal::integer_sequence<int, Index...>) {
    return call(Step_record<Parameters>::of(step), Table::of(payload_after<Parameters>(step), Index)...);
}

template <typename Call, typename Parameters, typename... Table>
[[gnu::always_inline]] inline auto with_arguments(const device uchar* const step, const Call call, const Step_arguments<Parameters, Table...> arguments) {
    return with_tables(step, call, arguments, metal::make_integer_sequence<int, int(sizeof...(Table))>{});
}

template <auto& Applied, typename... Argument>
[[gnu::always_inline]] inline auto stepped(const float4 color, const float2, const device uchar* const step, float3 (&)(float3, Argument...)) -> float4 {
    return float4(with_arguments(step, [&](const Argument... held) __attribute__((always_inline)) { return Applied(color.rgb, held...); }, Step_arguments<Argument...>{}), color.a);
}

template <auto& Applied, typename... Argument>
[[gnu::always_inline]] inline auto stepped(const float4 color, const float2 point, const device uchar* const step, float4 (&)(float4, float2, Argument...)) -> float4 {
    return with_arguments(step, [&](const Argument... held) __attribute__((always_inline)) { return Applied(color, point, held...); }, Step_arguments<Argument...>{});
}

template <auto& Only>
[[gnu::always_inline]] inline auto run(const float4 color, const float2 point, const device uchar* const step) -> float4 {
    return stepped<Only>(color, point, step, Only);
}

template <auto& First, auto& Second, auto&... Rest>
[[gnu::always_inline]] inline auto run(const float4 color, const float2 point, const device uchar* const step) -> float4 {
    return run<Second, Rest...>(stepped<First>(color, point, step, First), point, next_record(step));
}
#endif
