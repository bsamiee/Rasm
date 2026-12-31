#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "data/parameters/vectors.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_step_table {
    uint32_t stride MEANING("Bytes to the next table of the step");
    uint32_t width;
    uint32_t height;
    uint32_t reserved;
} imaging_step_table;

static_assert(sizeof(imaging_step_table) == sizeof(parameter_step) && alignof(imaging_step_table) == alignof(parameter_step));

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Table_texels {
    const device packed_float4* texels;
    uint2 extent;

    static auto of(const device uchar* const tables, const int index, const device uchar* const end = nullptr) -> Table_texels {
        const auto present = [&](const device uchar* const at) { return end == nullptr || (at < end && size_t(end - at) >= sizeof(imaging_step_table)); };
        const auto at = unrolled<0, 4>(tables, [&](const int table, const device uchar* const held) { return table < index && present(held) ? next_record(held) : held; });
        const auto read = [&] {
            const imaging_step_table table = *reinterpret_cast<const device imaging_step_table*>(at);
            return Table_texels{reinterpret_cast<const device packed_float4*>(at + sizeof(table)), uint2(table.width, table.height)};
        };
        return present(at) ? read() : Table_texels{};
    }

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 { return texels[at.y * extent.x + at.x]; }
};

struct Step_texels {
    shading_texture_table stated;
    Table_texels following;
    bool beside;

    auto get_width() const -> uint { return beside ? stated.get_width() : following.get_width(); }

    auto get_height() const -> uint { return beside ? stated.get_height() : following.get_height(); }

    auto read(const uint2 at) const -> float4 { return beside ? stated.read(at) : following.read(at); }
};

struct Step_payload {
    const device uchar* first;
    const device uchar* end;

    auto table(const int index) const -> Table_texels { return Table_texels::of(first, index, end); }

    auto texels(const shading_texture_table stated, const int index = 0) const -> Step_texels {
        const bool beside = !metal::is_null_texture(stated);
        return {stated, beside ? Table_texels{} : table(index), beside};
    }
};

struct Step_site {
    float2 point MEANING("Place of the pixel on the whole picture");
    float2 extent MEANING("Pixels of the whole picture");
    uint2 texel MEANING("The pixel in the part at hand, by which a step reads a picture as large as that part");

    static auto of(const uint2 position, const uint4 part) -> Step_site { return {graphics::shading::sample_position(position + part.xy), float2(part.zw), position}; }
};

struct Step_numbers {
    template <typename Record>
    [[gnu::always_inline]] auto stated(const Record plain, const uint) const -> Record {
        return plain;
    }
};

struct Step_call {
    template <auto& Only, typename Answers = Step_numbers>
    static auto run(const float4 color, const Step_site site, const device uchar* const step, const thread Answers& answers = Answers{}, const uint place = 0U) -> float4 {
        return stepped<Only>(color, site, step, answers, place, Only);
    }

private:
    template <typename Parameters, typename = void>
    struct Record {
        template <typename Answers>
        [[gnu::always_inline]] static auto of(const device uchar* const step, const thread Answers& answers, const uint place) {
            return answers.stated(parameters_of<metal::remove_cv_t<metal::remove_reference_t<Parameters>>>(step), place + sizeof(parameter_step));
        }
    };

    template <typename Parameters>
    struct Record<const device Parameters&, metal::enable_if_t<!metal::is_same_v<const device Parameters&, const thread Parameters&>>> {
        template <typename Answers>
        static auto of(const device uchar* const step, const thread Answers&, const uint) -> const device Parameters& {
            return *reinterpret_cast<const device Parameters*>(step + sizeof(parameter_step));
        }
    };

    template <auto& Applied, typename Parameters = void, typename... Payload, typename Answers, typename... Input>
    [[gnu::always_inline]] static auto with_arguments(const device uchar* const step, const thread Answers& answers, const uint place, const Input... input) {
        if constexpr (metal::is_same_v<Parameters, void>) {
            return Applied(input...);
        } else {
            return Applied(input..., Record<Parameters>::of(step, answers, place), Payload{payload_after<Parameters>(step), next_record(step)}...);
        }
    }

    template <auto& Applied, typename Answers, typename... Argument>
    [[gnu::always_inline]] static auto stepped(const float4 color, const Step_site, const device uchar* const step, const thread Answers& answers, const uint place, float3 (&)(float3, Argument...))
        -> float4 {
        return float4(with_arguments<Applied, Argument...>(step, answers, place, color.rgb), color.a);
    }

    template <auto& Applied, typename Answers, typename Site, typename... Argument>
    [[gnu::always_inline]] static auto stepped(
        const float4 color, const Step_site site, const device uchar* const step, const thread Answers& answers, const uint place, float4 (&)(float4, Site, Argument...)) -> float4 {
        if constexpr (metal::is_same_v<Site, float2>) {
            return with_arguments<Applied, Argument...>(step, answers, place, color, site.point);
        } else {
            return with_arguments<Applied, Argument...>(step, answers, place, color, site);
        }
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto table_missing(const Table_texels table) -> bool { return table.extent.x == 0U; }

static inline auto table_missing(const shading_texture_table table) -> bool { return metal::is_null_texture(table); }

static inline auto table_entry(const Step_texels table, const uint index) -> float4 {
    const uint width = metal::max(table.get_width(), 1U);
    return table.read(uint2(index % width, index / width));
}

#endif
