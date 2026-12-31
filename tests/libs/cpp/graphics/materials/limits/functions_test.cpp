#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numeric>
#include <random>
#include <ranges>
#include <span>
#include <string_view>

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/weathering/damp.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/properties.h"

#include "functions.hxx"

using functions::mixed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr float infinity = std::numeric_limits<float>::infinity();
constexpr float nothing = std::numeric_limits<float>::quiet_NaN();
constexpr auto last_count = std::numeric_limits<std::uint32_t>::max();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto surface(const std::uint32_t seed) -> shading_surface_properties {
    std::minstd_rand draws{seed};
    const auto drawn = [&](const float least, const float most) { return std::uniform_real_distribution<float>{least, most}(draws); };
    std::array<float, sizeof(shading_surface_properties) / sizeof(float)> raw{};
    std::ranges::generate(std::span{raw}.first(offsetof(shading_surface_properties, haze_lean) / sizeof(float)), [&] { return drawn(0.05F, 1.0F); });
    auto held = std::bit_cast<shading_surface_properties>(raw);
    std::ranges::for_each(std::array{&held.ior, &held.coat_ior, &held.film_ior}, [&](auto* index) { *index = drawn(1.2F, 2.5F); });
    std::ranges::for_each(std::array{&held.anisotropy, &held.haze_anisotropy, &held.coat_anisotropy}, [&](auto* moment) { *moment = {drawn(-0.6F, 0.6F), drawn(-0.6F, 0.6F)}; });
    held.roughness = drawn(0.05F, 0.7F);
    held.haze_roughness = std::lerp(held.roughness, 1.0F, drawn(0.1F, 1.0F));
    held.haze.x = 1.0F;
    return held;
}

auto farthest(const shading_surface_properties& left, const shading_surface_properties& right) -> float {
    const auto distance = [](float one, float other) static { return std::isfinite(one) && std::isfinite(other) ? std::abs(one - other) / std::max(1.0F, std::abs(other)) : infinity; };
    const auto lanes = [](const shading_surface_properties& value) static { return std::bit_cast<std::array<float, sizeof(value) / sizeof(float)>>(value); };
    return std::ranges::max(std::views::zip_transform(distance, lanes(left), lanes(right)));
}

auto centers(std::size_t side, float width) {
    const auto at = [pitch = width / static_cast<float>(side)](std::size_t place) { return (static_cast<float>(place) + 0.5F) * pitch; };
    return std::views::indices(side * side) | std::views::transform([=](std::size_t index) { return std::array{at(index % side), at(index / side)}; });
}

auto struck(material_marks marks, const float texel) -> functions::Pressed {
    marks.clustering.reach = {.x = 2.5F, .y = 2.5F};
    marks.size = 1.0F;
    marks.least = 0.5F;
    marks.abundance = 1.0F;
    marks.depth = 0.25F;
    marks.turn = 0.5F;
    marks.seed = 7U;
    const auto taken = centers(192U, 96.0F) | std::views::transform([&](auto at) { return functions::pressed(marks, at, texel); });
    const auto sum = std::ranges::fold_left(taken, functions::Pressed{}, [](const functions::Pressed& held, const functions::Pressed& next) static {
        return functions::Pressed{.depth = held.depth + next.depth, .steepness = held.steepness + next.steepness};
    });
    const auto count = static_cast<float>(taken.size());
    return {.depth = sum.depth / count, .steepness = sum.steepness / count};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a fold runs the rounds its count asks for, never more than its limit, and none where the count wrapped below zero", "[limits]") {
    const auto [wanted, want] = GENERATE(table<std::uint32_t, std::uint32_t>(
        {{0U, 0U}, {1U, 1U}, {11U, 11U}, {12U, 12U}, {13U, 12U}, {std::bit_cast<std::uint32_t>(0.6F), 12U}, {std::bit_cast<std::uint32_t>(-1), 0U}, {last_count, 0U}}));
    CAPTURE(wanted);
    CHECK(functions::rounds(wanted) == want);
}

TEST_CASE("a fold over a computed count runs its whole rounds, and none for a count below one", "[limits]") {
    const auto [wanted, want] = GENERATE(table<float, std::uint32_t>(
        {{0.0F, 0U}, {-0.0F, 0U}, {0.999F, 0U}, {1.0F, 1U}, {11.5F, 11U}, {12.0F, 12U}, {12.5F, 12U}, {4294967296.0F, 12U}, {infinity, 12U}, {-1.0F, 0U}, {-infinity, 0U}, {nothing, 0U}}));
    CAPTURE(wanted);
    CHECK(functions::rounds(wanted) == want);
}

TEST_CASE("octaves run one more than the whole part of a detail, end at the limit a host is told, and never start for a detail that is no number of them", "[limits]") {
    constexpr std::uint32_t last = shading_octaves_limit_count;
    const auto [detail, want] = GENERATE_COPY(table<float, std::uint32_t>(
        {{0.0F, 1U},
            {0.25F, 2U},
            {1.0F, 2U},
            {5.5F, 7U},
            {static_cast<float>(last - 1U), last},
            {static_cast<float>(last), last},
            {4294967296.0F, last},
            {std::numeric_limits<float>::max(), last},
            {infinity, 0U},
            {nothing, 0U},
            {-1.0F, 0U},
            {-infinity, 0U}}));
    const auto gain = GENERATE(1.0F, 2.0F, infinity, nothing);
    CAPTURE(detail, gain);
    CHECK(functions::octaves({.detail = detail, .roughness = 0.5F, .lacunarity = 2.0F}) == want);
    CHECK(functions::octaves({.detail = detail, .roughness = gain, .lacunarity = 2.0F}) <= last);
}

TEST_CASE("a mixture gives back a surface mixed with itself, and one side whole at a share of none or all", "[limits]") {
    const auto seed = GENERATE(range(1U, 65U));
    const auto share = GENERATE(0.0F, 0.3F, 0.5F, 1.0F);
    const auto one = surface(seed);
    const auto other = surface(seed + 100U);
    CAPTURE(share);
    CHECK(farthest(mixed(one, one, share), one) < 1e-3F);
    CHECK(farthest(mixed(one, other, 0.0F), one) < 1e-3F);
    CHECK(farthest(mixed(one, other, 1.0F), other) < 1e-3F);
}

TEST_CASE("a mixture is never smoother than the smoother of its sides", "[limits]") {
    const auto first = GENERATE(1.0F, 0.0F);
    const auto second = GENERATE(1.0F, 0.0F);
    const auto share = GENERATE(0.001F, 0.5F, 0.999F);
    const auto seed = GENERATE(range(1U, 9U));
    const auto weighted = [](shading_surface_properties side, float specular) static {
        side.haze.w = 0.0F;
        side.specular.w = specular;
        return side;
    };
    const auto one = weighted(surface(seed), first);
    const auto other = weighted(surface(seed + 100U), second);
    CAPTURE(first, second, share, one.roughness, other.roughness);
    CHECK(mixed(one, other, share).roughness >= std::min(one.roughness, other.roughness) - 1e-3F);
}

TEST_CASE("lays brushed across each other keep their places wherever one is worn a little smoother", "[limits]") {
    const auto [along, across] = GENERATE(table<float, float>({{0.33F, 0.35F}, {0.34F, 0.34F}, {0.35F, 0.33F}}));
    const auto share = GENERATE(0.2F, 0.5F, 0.8F);
    auto one = surface(1U);
    auto other = one;
    one.haze.w = other.haze.w = 0.0F;
    one.roughness = along;
    other.roughness = across;
    one.anisotropy = {0.9F, 0.0F};
    other.anisotropy = {-0.9F, 0.0F};
    CAPTURE(along, across, share);
    CHECK(std::abs(mixed(one, other, share).anisotropy.x - 0.9F) < 1e-3F);
    CHECK(std::abs(mixed(other, one, share).anisotropy.x - 0.9F) < 1e-3F);
}

TEST_CASE("marks press the same mean depth into a face whatever share of one a texel spans", "[limits]") {
    const auto [name, marks] = GENERATE(table<std::string_view, material_marks>(
        {{"sparse", {.share = 0.2F, .easing = 1.0F}},
            {"crowded", {.share = 4.0F, .easing = 0.6F, .halvings = 2U}},
            {"crowded and clustered", {.clustering = {.contrast = 2.5F}, .share = 4.0F, .easing = 1.0F, .stretch = 1.0F}},
            {"blow beside blow", {.share = 4.0F, .easing = 1.0F, .evenness = 0.05F}}}));
    const float fine = struck(marks, 0.05F).depth;
    std::ranges::for_each(std::array{0.3F, 0.7F, 1.5F, 48.0F}, [&](const float texel) {
        const float depth = struck(marks, texel).depth;
        CAPTURE(name, texel, depth, fine);
        CHECK(std::abs(depth / fine - 1.0F) < 0.12F);
    });
}

TEST_CASE("a hammered face spreads its shine as wide from across the street as in the hand", "[limits]") {
    const auto evenness = GENERATE(0.0F, 0.05F);
    const material_marks marks{.share = 4.0F, .easing = 1.0F, .evenness = evenness};
    const float near = struck(marks, 0.05F).steepness;
    const float far = struck(marks, 48.0F).steepness;
    CAPTURE(evenness, near, far);
    CHECK(std::abs(far / near - 1.0F) < 0.3F);
}

TEST_CASE("a ground face shows the same share of stone near and far, however little of the form it took off", "[limits]") {
    const auto cut = GENERATE(0.2F, 0.45F, 3.0F);
    const auto shown = centers(256U, 128.0F) | std::views::transform([&](auto at) { return functions::stony(cut, at, 0.02F); });
    const float near = std::ranges::fold_left(shown, 0.0F, std::plus{}) / static_cast<float>(shown.size());
    const float far = functions::stony(cut, {0.0F, 0.0F}, 40.0F);
    CAPTURE(cut, near, far);
    CHECK(std::abs(far / near - 1.0F) < 0.12F);
}

TEST_CASE("a tilted texel keeps facing out of its plane and stands on both of its edges, whichever hand their frame is", "[limits]") {
    const auto hand = GENERATE(1.0F, -1.0F);
    const auto [right, rise] = GENERATE(table<float, float>({{0.0F, 0.0F}, {0.6F, -0.2F}, {-3.0F, 5.0F}, {1e-4F, 0.0F}}));
    const functions::Plane plane{.across = {0.8F, 0.0F, -0.6F}, .down = {0.0F, -hand, 0.0F}, .outward = {0.6F, 0.0F, 0.8F}};
    const auto along = [](const std::array<float, 3>& left, const std::array<float, 3>& other) { return std::inner_product(left.begin(), left.end(), other.begin(), 0.0F); };
    const auto climbed = [&](const std::array<float, 3>& edge, const float slope) {
        return std::array{edge[0] + slope * plane.outward[0], edge[1] + slope * plane.outward[1], edge[2] + slope * plane.outward[2]};
    };
    const auto normal = functions::tilted(plane, {right, rise});
    CAPTURE(hand, right, rise, normal);
    CHECK(along(normal, plane.outward) > 0.0F);
    CHECK(std::abs(along(normal, climbed(plane.across, right))) < 1e-5F);
    CHECK(std::abs(along(normal, climbed(plane.down, rise))) < 1e-5F);
}

TEST_CASE("damp climbs a wall as high as Hall and Hoff's theory and two walls of Rirsch and Zhang say", "[limits]") {
    const auto [name, thickness, suction, content, evaporation, years, height, tolerance] = GENERATE(table<std::string_view, float, float, float, float, float, float, float>({
        {"limestone, 150 mm, steady", 0.15F, 0.001F, 0.2F, 0.526F, 100.0F, 0.61F, 0.03F},
        {"the same after 31 days", 0.15F, 0.001F, 0.2F, 0.526F, 31.0F / 365.25F, 0.95F * 0.61F, 0.03F},
        {"gravity against 1000 mm", 0.056F, 0.001F, 0.2F, 0.07363F, 100.0F, 0.951F, 0.005F},
        {"gravity against 500 mm", 0.056F, 0.001F, 0.2F, 0.29453F, 100.0F, 0.488F, 0.005F},
        {"brick in lean mortar", 0.11F, 0.0012F, 0.34F, 0.526F, 1.0F, 0.48F, 0.03F},
        {"brick in cement mortar", 0.11F, 0.00025F, 0.34F, 0.526F, 1.0F, 0.09F, 0.15F},
    }));
    const material_capillary_rise built{.thickness = thickness, .suction = suction, .water_content = content, .evaporation = {evaporation, 0.0F}, .open = {1.0F, 0.0F}};
    CAPTURE(name, years);
    CHECK(std::abs(functions::damp_height(built, years) - height) <= tolerance * height);
}

TEST_CASE("each Blue Wool class pales at the dose the Canadian Conservation Institute lists, with ultraviolet and without", "[limits]") {
    const auto [lightfastness, open, filtered] = GENERATE(table<float, float, float>(
        {{1.0F, 0.22F, 0.3F}, {2.0F, 0.6F, 1.0F}, {3.0F, 1.5F, 3.0F}, {4.0F, 3.5F, 10.0F}, {5.0F, 8.0F, 30.0F}, {6.0F, 20.0F, 100.0F}, {7.0F, 50.0F, 300.0F}, {8.0F, 120.0F, 1000.0F}}));
    constexpr float listed = 0.12F;
    CAPTURE(lightfastness);
    CHECK(std::abs(functions::fading_dose(lightfastness, 0.0F) / open - 1.0F) < listed);
    CHECK(std::abs(functions::fading_dose(lightfastness, 1.0F) / filtered - 1.0F) < listed);
}
