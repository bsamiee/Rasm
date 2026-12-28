#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <format>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/scheduling/pace.h"
#include "graphics/shading/texture_memory.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Program {
    std::unique_ptr<material_design, std::constant_wrapper<material_design_destroy>> design;
    std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>> program;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texel = 0.004F;
constexpr auto columns = 125U;
constexpr auto rows = 100U;
constexpr scheduling_pace pace{.share = 1.0F};
constexpr std::string_view wall = R"({"formed": [{"stage": "material_fired_clay", "base": "handmade"}, {"stage": "material_pointing", "base": "lime"}]})";
constexpr std::string_view wet_wall = R"({"formed": [{"stage": "material_fired_clay", "base": "handmade"}], "weathered": [{"stage": "material_weathering", "base": "wall_rain"}]})";
constexpr std::array lanes{
    material_lane{.property = material_property_coat_height},
    material_lane{.property = material_property_base},
    material_lane{.property = material_property_base, .lane = 1U},
    material_lane{.property = material_property_base, .lane = 2U}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto finished(std::invocable<const material_error**> auto call) -> void {
    const material_error* error{};
    const auto status = call(&error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    INFO((held != nullptr ? held->message : ""));
    REQUIRE(status == material_status_done);
}

template <typename Made, auto Destroy>
auto made_by(std::invocable<Made**, const material_error**> auto call) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* made{};
    finished([&](const material_error** error) { return call(&made, error); });
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{made};
}

auto library() -> const material_library& {
    static const auto opened = made_by<material_library, material_library_destroy>(
        [](material_library** made, const material_error** error) static { return material_library_open(materials_interface_digest, nullptr, nullptr, 0U, nullptr, made, error); });
    return *opened;
}

auto program_of(std::string_view text) -> Program {
    auto design = made_by<material_design, material_design_destroy>(
        [&](material_design** made, const material_error** error) { return material_design_read(&library(), text.data(), text.size(), made, error); });
    auto program = made_by<material_program, material_program_destroy>(
        [&](material_program** made, const material_error** error) { return material_design_compile(design.get(), nullptr, 0U, nullptr, made, error); });
    return {.design = std::move(design), .program = std::move(program)};
}

auto domain_of(float overlap) -> material_domain {
    return {
        .placement = {.texel = texel}, .width = columns, .height = rows, .across = metal_wrap_mode_code_periodic, .down = metal_wrap_mode_code_periodic, .overlap = overlap, .feather = 0.25F * overlap
    };
}

auto memory_of(std::vector<packed_float4>& texels, std::uint32_t width) -> texture_memory {
    return {.first = texels.data(), .width = width, .height = static_cast<std::uint32_t>(texels.size()) / width, .lanes = 4U, .scalar = texture_scalar_float32};
}

auto plane_over(texture_memory& memory) -> material_plane {
    material_plane plane{.texture = &memory, .lane_count = static_cast<std::uint32_t>(lanes.size())};
    std::ranges::copy(lanes, std::span{plane.lanes}.begin());
    return plane;
}

auto baked(material_program& program, const material_domain& domain) -> std::vector<packed_float4> {
    std::vector<packed_float4> texels(std::size_t{domain.width} * domain.height);
    auto memory = memory_of(texels, domain.width);
    const auto plane = plane_over(memory);
    const material_window window{.planes = &plane, .plane_count = 1U};
    const auto bake = made_by<material_bake, material_bake_destroy>(
        [&](material_bake** made, const material_error** error) { return material_bake_create(&program, nullptr, &domain, nullptr, 0.0F, pace, made, error); });
    finished([&](const material_error** error) { return material_bake_write(bake.get(), &window, nullptr, 0U, nullptr, nullptr, error); });
    return texels;
}

auto seen(material_sampler& sampler, std::vector<packed_float4> places, std::uint32_t width, material_texel* mean) -> std::vector<packed_float4> {
    std::vector<packed_float4> steps(places.size(), packed_float4{texel, 0.0F, 0.0F, texel});
    std::vector<packed_float4> texels(places.size());
    auto place_memory = memory_of(places, width);
    auto step_memory = memory_of(steps, width);
    auto memory = memory_of(texels, width);
    const auto plane = plane_over(memory);
    const material_points points{.places = &place_memory, .steps = &step_memory};
    finished([&](const material_error** error) { return material_sampler_write(&sampler, &points, &plane, 1U, nullptr, 0U, 0U, nullptr, nullptr, nullptr, mean, error); });
    return texels;
}

auto differing(std::span<const packed_float4> first, std::span<const packed_float4> second) -> std::ptrdiff_t {
    constexpr auto level = 1.0e-5F;
    constexpr auto shade = 2.0e-3F;
    return std::ranges::count_if(std::views::zip(first, second), [](const auto& pair) static {
        const auto& [a, b] = pair;
        return !(std::abs(a.x - b.x) <= level && std::abs(a.y - b.y) <= shade && std::abs(a.z - b.z) <= shade && std::abs(a.w - b.w) <= shade);
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a view and a picked point hold what the bake of a repeating wall holds, over its cut too", "[materials]") {
    const auto domain = domain_of(0.08F);
    const auto made = program_of(wall);
    const auto closed = baked(*made.program, domain);
    REQUIRE(differing(closed, baked(*made.program, domain_of(0.0F))) > 0);
    const auto sampler = made_by<material_sampler, material_sampler_destroy>(
        [&](material_sampler** opened, const material_error** error) { return material_sampler_create(made.program.get(), nullptr, &domain, nullptr, 0U, pace, opened, error); });
    const auto places = std::views::indices(closed.size()) | std::views::transform([](std::size_t index) static {
        return packed_float4{(static_cast<float>(index % columns) + 0.5F) * texel, (static_cast<float>(index / columns) + 0.5F) * texel, 0.0F, 1.0F};
    }) | std::ranges::to<std::vector>();
    CHECK(differing(seen(*sampler, places, columns, nullptr), closed) == 0);
    material_texel mean{};
    const auto picked = std::size_t{40U} * columns + 3U;
    CHECK(differing(seen(*sampler, {places[picked]}, 1U, &mean), std::span{closed}.subspan(picked, 1U)) == 0);
    CHECK(std::abs(mean.coat_height - closed[picked].x) <= 1.0e-5F);
}

TEST_CASE("ripples whose length follows a field lie as true at 90 m as at 1 m, on sand and on sand over bricks", "[materials]") {
    constexpr auto close = 5.0e-4F;
    constexpr auto tall = 0.01F;
    constexpr material_domain courtyard{.placement = {.texel = 0x1p-7F}, .width = 12800U, .height = 12800U, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
    const auto beneath = GENERATE(values<std::string_view>({"", R"({"stage": "material_fired_clay", "base": "handmade"}, )"}));
    const auto heights = [&](std::string_view length) {
        const auto made = program_of(std::format(
            R"({{"fields": {{"along": {{"stage": "field_ramp", "start": [-150, 0, 0], "end": [250, 0, 0]}}}}, "formed": [{}{{"stage": "material_bed", "base": "sand"}}, {{"stage": "material_crests", "base": "raked_gravel", "wavelength": {}}}]}})",
            beneath,
            length));
        const auto sampler = made_by<material_sampler, material_sampler_destroy>(
            [&](material_sampler** opened, const material_error** error) { return material_sampler_create(made.program.get(), nullptr, &courtyard, nullptr, 0U, pace, opened, error); });
        const auto places = std::views::indices(std::size_t{2U} * columns) | std::views::transform([](std::size_t index) static {
            const auto from = index < columns ? 1.0F : 90.0F;
            return packed_float4{from + static_cast<float>(index % columns) * texel, from, 0.0F, 1.0F};
        }) | std::ranges::to<std::vector>();
        return seen(*sampler, places, columns, nullptr);
    };
    const auto stated = heights("0.0625");
    const auto followed = heights(R"({"field": "along", "lane": "y", "knots": [[0, 0.046875], [1, 0.078125]], "blend": "linear"})");
    const auto [lowest, highest] = std::ranges::minmax(stated | std::views::take(columns) | std::views::transform([](const packed_float4& held) static { return held.x; }));
    CHECK(highest - lowest > tall);
    CHECK(std::ranges::all_of(std::views::zip(stated, followed), [=](const auto& pair) {
        const auto& [a, b] = pair;
        return std::abs(a.x - b.x) < close;
    }));
}

TEST_CASE("a point answers for a program that measures its relief", "[materials]") {
    const auto made = program_of(wet_wall);
    constexpr std::array points{packed_float3{0.21F, 0.33F, 0.0F}, packed_float3{0.4F, 0.1F, 0.0F}};
    std::array<packed_float4, points.size()> values{};
    finished([&](const material_error** error) { return material_program_sample(made.program.get(), points.data(), points.size(), 0.01F, material_property_base, values.data(), error); });
    CHECK(std::ranges::all_of(values, [](const packed_float4& value) static { return value.x > 0.0F && value.x < 1.0F && value.w == 1.0F; }));
}
