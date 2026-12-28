#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Step_table {
    uint32_t stride MEANING("Bytes to the next table of the step");
    uint32_t width;
    uint32_t height;
    uint32_t reserved;
} Step_table;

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

struct Step_records {
    const device uchar* first;

    static auto of(const device uchar* const payload, const int) -> Step_records { return {payload}; }
};

struct Step_site {
    float2 point;
    float2 extent;
};

template <typename... Argument>
struct Step_arguments {};

struct Step_numbers {
    template <typename Record>
    [[gnu::always_inline]] auto stated(const Record plain, const uint) const -> Record {
        return plain;
    }
};

template <typename Parameters>
struct Step_record {
    template <typename Answers>
    [[gnu::always_inline]] static auto of(const device uchar* const step, const thread Answers& answers, const uint place) -> Parameters {
        return answers.stated(parameters_of<Parameters>(step), place + sizeof(metal_step_header));
    }
};

template <typename Parameters>
struct Step_record<const device Parameters&> {
    template <typename Answers>
    [[gnu::always_inline]] static auto of(const device uchar* const step, const thread Answers&, const uint) -> const device Parameters& {
        return *reinterpret_cast<const device Parameters*>(step + sizeof(metal_step_header));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto table_missing(const Table_texels table) -> bool { return table.extent.x == 0U; }

static inline auto table_missing(const metal_table_texture table) -> bool { return metal::is_null_texture(table); }

static inline auto table_entry(const Table_texels table, const uint index) -> float4 { return table.texels[index]; }

template <typename Answers, typename Call>
[[gnu::always_inline]] inline auto with_arguments(const device uchar* const, const thread Answers&, const uint, const Call call, Step_arguments<>) {
    return call();
}

template <typename Answers, typename Call, typename Parameters, typename... Table>
[[gnu::always_inline]] inline auto with_arguments(const device uchar* const step, const thread Answers& answers, const uint place, const Call call, Step_arguments<Parameters, Table...>) {
    return [&]<int... Index>(metal::integer_sequence<int, Index...>) __attribute__((always_inline)) {
        return call(Step_record<Parameters>::of(step, answers, place), Table::of(payload_after<Parameters>(step), Index)...);
    }(metal::make_integer_sequence<int, int(sizeof...(Table))>{});
}

template <auto& Applied, typename With, typename... Argument>
[[gnu::always_inline]] inline auto stepped(const float4 color, const Step_site, const With with, float3 (&)(float3, Argument...)) -> float4 {
    return float4(with([&](const Argument... held) __attribute__((always_inline)) { return Applied(color.rgb, held...); }, Step_arguments<Argument...>{}), color.a);
}

template <auto& Applied, typename With, typename... Argument>
[[gnu::always_inline]] inline auto stepped(const float4 color, const Step_site site, const With with, float4 (&)(float4, float2, Argument...)) -> float4 {
    return with([&](const Argument... held) __attribute__((always_inline)) { return Applied(color, site.point, held...); }, Step_arguments<Argument...>{});
}

template <auto& Applied, typename With, typename... Argument>
[[gnu::always_inline]] inline auto stepped(const float4 color, const Step_site site, const With with, float4 (&)(float4, Step_site, Argument...)) -> float4 {
    return with([&](const Argument... held) __attribute__((always_inline)) { return Applied(color, site, held...); }, Step_arguments<Argument...>{});
}

template <auto& Only, typename Answers = Step_numbers>
[[gnu::always_inline]] inline auto run(const float4 color, const Step_site site, const device uchar* const step, const thread Answers& answers = Answers{}, const uint place = 0U) -> float4 {
    const auto with = [&](const auto call, const auto arguments) __attribute__((always_inline)) { return with_arguments(step, answers, place, call, arguments); };
    return stepped<Only>(color, site, with, Only);
}

template <auto& First, auto& Second, auto&... Rest>
[[gnu::always_inline]] inline auto run(const float4 color, const Step_site site, const device uchar* const step) -> float4 {
    return run<Second, Rest...>(run<First>(color, site, step), site, next_record(step));
}
#endif
