#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <memory>
#include <ranges>
#include <string_view>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/limits/answers.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/textures.h"

namespace {

using material::finished;
using material::library;
using material::made_by;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto program_of(std::string_view text) -> std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>> {
    const auto design = made_by<material_design, material_design_destroy>(
        [&](material_design** made, const material_error** error) { return material_design_read(&library(), text.data(), text.size(), made, error); });
    return made_by<material_program, material_program_destroy>(
        [&](material_program** made, const material_error** error) { return material_design_compile(design.get(), nullptr, 0U, nullptr, made, error); });
}

auto heights(material_program& program, const material_domain& domain, std::vector<packed_float4> places) -> std::vector<float> {
    constexpr scheduling_pace alone{.share = 1.0F};
    std::vector steps(places.size(), packed_float4{0.004F, 0.0F, 0.0F, 0.004F});
    std::vector<packed_float4> texels(places.size());
    const auto memory_of = [](std::vector<packed_float4>& held) static {
        return texture_memory{.first = held.data(), .width = static_cast<std::uint32_t>(held.size()), .height = 1U, .lanes = 4U, .scalar = texture_scalar_float32};
    };
    auto place_memory = memory_of(places);
    auto step_memory = memory_of(steps);
    auto memory = memory_of(texels);
    const material_plane plane{.texture = &memory, .lanes = {{.property = material_property_coat_height}}, .lane_count = 1U};
    const material_points points{.places = &place_memory, .steps = &step_memory};
    const auto sampler = made_by<material_sampler, material_sampler_destroy>(
        [&](material_sampler** made, const material_error** error) { return material_sampler_create(&program, nullptr, &domain, nullptr, 0U, alone, made, error); });
    finished([&](const material_error** error) { return material_sampler_write(sampler.get(), &points, &plane, 1U, nullptr, 0U, 0U, nullptr, nullptr, nullptr, nullptr, error); });
    return texels | std::views::transform([](const packed_float4& texel) static { return texel.x; }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ripples over bricks whose length follows a field lie as true at 90 m as at 1 m", "[materials]") {
    constexpr std::size_t columns = 125U;
    constexpr auto close = 5.0e-4F;
    constexpr auto tall = 0.01F;
    constexpr material_domain courtyard{.placement = {.texel = 0x1p-7F}, .width = 12800U, .height = 12800U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
    const auto places = std::views::indices(2UZ * columns) | std::views::transform([](std::size_t index) static {
        const auto from = index < columns ? 1.0F : 90.0F;
        return packed_float4{from + static_cast<float>(index % columns) * 0.004F, from, 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto rippled = [&](std::string_view length) {
        const auto program = program_of(std::format(
            R"({{"fields": {{"along": {{"stage": "field_ramp", "start": [-150, 0, 0], "end": [250, 0, 0]}}}}, "formed": [{{"stage": "material_fired_clay", "base": "handmade"}}, {{"stage": "material_bed", "base": "sand"}}, {{"stage": "material_crests", "base": "raked_gravel", "wavelength": {}}}]}})",
            length));
        return heights(*program, courtyard, places);
    };
    const auto stated = rippled("0.0625");
    const auto followed = rippled(R"({"field": "along", "lane": "y", "knots": [[0, 0.046875], [1, 0.078125]], "blend": "linear"})");
    const auto [lowest, highest] = std::ranges::minmax(stated | std::views::take(columns));
    CHECK(highest - lowest > tall);
    CHECK(std::ranges::max(std::views::zip_transform([](float one, float other) static { return std::abs(one - other); }, stated, followed)) < close);
}

TEST_CASE("a point answers for a program that measures its relief", "[materials]") {
    const auto program = program_of(R"({"formed": [{"stage": "material_fired_clay", "base": "handmade"}], "weathered": [{"stage": "material_weathering", "base": "wall_rain"}]})");
    constexpr std::array points{packed_float3{0.21F, 0.33F, 0.0F}, packed_float3{0.4F, 0.1F, 0.0F}};
    std::array<packed_float4, points.size()> values{};
    finished([&](const material_error** error) { return material_program_sample(program.get(), points.data(), points.size(), 0.01F, material_property_base, values.data(), error); });
    CHECK(std::ranges::all_of(values, [](const packed_float4& value) static { return value.x > 0.0F && value.x < 1.0F && value.w == 1.0F; }));
}
