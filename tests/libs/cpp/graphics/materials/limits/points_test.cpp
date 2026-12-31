#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <ranges>
#include <set>
#include <string_view>
#include <vector>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "data/parameters/vectors.h"
#include "graphics/materials/bake.h"
#include "graphics/materials/design.h"
#include "graphics/materials/limits/answers.hxx"
#include "graphics/materials/rain.hxx"
#include "graphics/materials/sampler.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/textures.h"
#include "materials/answers.hxx"

using material::compiled;
using material::design_of;

namespace {

using material::finished;
using material::made_by;

// --- [VALUES] --------------------------------------------------------------------------

constexpr scheduling_pace alone{.share = 1.0F};
constexpr float step = 0.004F;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto baked(material_program& program, const material_domain& domain, material_plane plane) -> std::vector<packed_float4> {
    const auto bake = made_by<material_bake, material_bake_destroy>(material_bake_create, &program, nullptr, &domain, nullptr, 0.0F, alone);
    std::vector<packed_float4> pixels(std::size_t{domain.width} * domain.height);
    shading_texture_memory memory{.first = pixels.data(), .width = domain.width, .height = domain.height, .lanes = 4U, .scalar = shading_texture_scalar_float32};
    plane.texture = &memory;
    const material_window window{.planes = &plane, .plane_count = 1U};
    finished(test::material::answer(material_bake_write, bake.get(), &window, nullptr, 0U, nullptr, nullptr));
    return pixels;
}

auto heights(material_program& program, const material_domain& domain, std::vector<packed_float4> places) -> std::vector<float> {
    std::vector steps(places.size(), packed_float4{step, 0.0F, 0.0F, step});
    std::vector<packed_float4> texels(places.size());
    const auto memory_of = [](std::vector<packed_float4>& held) static {
        return shading_texture_memory{.first = held.data(), .width = static_cast<std::uint32_t>(held.size()), .height = 1U, .lanes = 4U, .scalar = shading_texture_scalar_float32};
    };
    auto place_memory = memory_of(places);
    auto step_memory = memory_of(steps);
    auto memory = memory_of(texels);
    const material_plane plane{.texture = &memory, .lanes = {{.property = material_property_coat_height}}, .lane_count = 1U};
    const material_points points{.places = &place_memory, .steps = &step_memory};
    const auto sampler = made_by<material_sampler, material_sampler_destroy>(material_sampler_create, &program, nullptr, &domain, nullptr, 0U, alone);
    finished(test::material::answer(material_sampler_write, sampler.get(), &points, &plane, 1U, nullptr, 0U, 0U, nullptr, nullptr, nullptr, nullptr));
    return texels | std::views::transform([](const packed_float4& texel) static { return texel.x; }) | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("ripples over bricks whose length follows a field lie as true at 90 m as at 1 m", "[materials]") {
    constexpr std::size_t columns = 125U;
    constexpr auto close = 5.0e-4F;
    constexpr auto tall = 0.01F;
    constexpr material_domain courtyard{.placement = {.texel = 0x1p-7F}, .width = 12800U, .height = 12800U, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};
    const auto line = [&](float from) {
        return std::views::indices(columns) | std::views::transform([from](std::size_t column) { return packed_float4{from + static_cast<float>(column) * step, from, 0.0F, 1.0F}; });
    };
    const auto places = std::views::concat(line(1.0F), line(90.0F)) | std::ranges::to<std::vector>();
    const auto rippled = [&](std::string_view length) {
        const auto program = compiled(*design_of(std::format(
            R"({{"fields": {{"along": {{"stage": "field_ramp", "start": [-150, 0, 0], "end": [250, 0, 0]}}}}, "formed": [{{"stage": "material_fired_clay", "base": "handmade"}}, {{"stage": "material_bed", "base": "sand"}}, {{"stage": "material_crests", "base": "raked_gravel", "wavelength": {}}}]}})",
            length)));
        return heights(*program, courtyard, places);
    };
    const auto stated = rippled("0.0625");
    const auto followed = rippled(R"({"field": "along", "lane": "y", "knots": [[0, 0.046875], [1, 0.078125]], "blend": "linear"})");
    const auto [lowest, highest] = std::ranges::minmax(stated | std::views::take(columns));
    CHECK(highest - lowest > tall);
    CHECK(std::ranges::max(std::views::zip_transform([](float one, float other) static { return std::abs(one - other); }, stated, followed)) < close);
}

TEST_CASE("A compiled field keeps its two texels after the caller reuses the picture descriptor", "[materials]") {
    std::array values{0.25F, 0.75F};
    shading_texture_memory memory{.first = values.data(), .width = 2U, .height = 1U, .lanes = 1U, .scalar = shading_texture_scalar_float32};
    const auto program = compiled(
        *design_of(
            R"({"fields":{"halves":{"stage":"field_picture","picture":{"path":"halves","content":"data"},"sampling":"nearest"}},"formed":[{"stage":"material_texture","base":"photograph","roughness":{"field":"halves","lane":"x","blend":"linear","knots":[[0,0.25],[1,0.75]]}}]})"),
        std::array<void*, 1U>{&memory});
    memory.width = 1U;
    constexpr material_domain tile{.placement = {.texel = 0.001F}, .width = 32U, .height = 16U, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};
    const auto pixels = baked(*program, tile, {.lanes = {{.property = material_property_specular_roughness}}, .lane_count = 1U});
    CHECK(std::abs(pixels[2U * tile.width + 5U].x - 0.375F) < 1e-5F);
    CHECK(std::abs(pixels[13U * tile.width + 27U].x - 0.625F) < 1e-5F);
}

TEST_CASE("Rain on brick keeps the same light deposits across the finest flowing level", "[materials]") {
    const auto program = compiled(*design_of(material::pointed_wall));
    material::rain_on_brick([&](std::uint32_t side, float pitch) {
        const material_domain tile{.placement = {.texel = pitch}, .width = side, .height = side, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};
        return baked(*program,
            tile,
            {.lanes = {{.property = material_property_worn}, {.property = material_property_loose}, {.property = material_property_deposit}, {.property = material_property_moisture}},
                .lane_count = 4U});
    });
}

TEST_CASE("the width a texel shows reads the roughness and the hidden slope of its own layer alone", "[materials]") {
    const auto [property, roughness, variance, rough, hidden, power] = GENERATE(table<std::uint32_t, std::uint32_t, std::uint32_t, float, float, float>(
        {{material_property_resolved_roughness, material_property_specular_roughness, material_property_slope_variance, 0.5F, 1.0F / 16.0F, 1.0F / 8.0F},
            {material_property_coat_resolved_roughness, material_property_coat_roughness, material_property_coat_slope_variance, 0.75F, 1.0F / 256.0F, 82.0F / 256.0F},
            {material_property_haze_resolved_roughness, material_property_haze_roughness, material_property_slope_variance, 0.25F, 1.0F / 16.0F, 17.0F / 256.0F}}));
    CAPTURE(property);
    std::set<std::uint32_t> reads{};
    const auto held = [&](std::uint32_t named) -> packed_float4 {
        reads.insert(named);
        return {named == roughness ? rough : named == variance ? hidden : 0.0F, 0.0F, 0.0F, 0.0F};
    };
    CHECK_THAT(derived_value(held, property).x, Catch::Matchers::WithinULP(std::pow(power, 0.25F), 2));
    CHECK(reads == std::set{roughness, variance});
}
