#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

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

#include "functions.hpp"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr float infinity = std::numeric_limits<float>::infinity();
constexpr float nothing = std::numeric_limits<float>::quiet_NaN();
constexpr auto last_count = std::numeric_limits<std::uint32_t>::max();
constexpr std::size_t roughness = 16;
constexpr std::size_t specular_weight = 15;
constexpr std::size_t haze = 71;
constexpr std::size_t strongest_haze = 68;
constexpr std::size_t haze_roughness = 20;
constexpr std::array indices_of_refraction{17UZ, 49UZ, 61UZ};
constexpr std::array moments{18UZ, 19UZ, 22UZ, 23UZ, 50UZ, 51UZ};

auto surface(const std::uint32_t seed) -> functions::Surface {
    std::minstd_rand draws{seed};
    const auto drawn = [&](const float least, const float most) { return std::uniform_real_distribution<float>{least, most}(draws); };
    functions::Surface held{};
    std::ranges::generate(std::span{held.lanes}.first(offsetof(metal_surface_properties, reserved) / sizeof(float)), [&] { return drawn(0.05F, 1.0F); });
    std::ranges::for_each(indices_of_refraction, [&](const std::size_t lane) { held.lanes[lane] = drawn(1.2F, 2.5F); });
    std::ranges::for_each(moments, [&](const std::size_t lane) { held.lanes[lane] = drawn(-0.6F, 0.6F); });
    held.lanes[roughness] = drawn(0.05F, 0.7F);
    held.lanes[haze_roughness] = std::lerp(held.lanes[roughness], 1.0F, drawn(0.1F, 1.0F));
    held.lanes[strongest_haze] = 1.0F;
    return held;
}

auto struck(const functions::Marks& marks, const float texel) -> functions::Pressed {
    constexpr std::size_t side = 192;
    constexpr float width = 96.0F;
    const auto at = [](const std::size_t place) { return (static_cast<float>(place) + 0.5F) * (width / static_cast<float>(side)); };
    const auto taken = std::views::indices(side * side) | std::views::transform([&](const std::size_t index) { return functions::pressed(marks, {at(index % side), at(index / side)}, texel); });
    const auto sum = std::ranges::fold_left(taken, functions::Pressed{}, [](const functions::Pressed& held, const functions::Pressed& next) static {
        return functions::Pressed{held.depth + next.depth, held.steepness + next.steepness};
    });
    constexpr auto count = static_cast<float>(side * side);
    return {.depth = sum.depth / count, .steepness = sum.steepness / count};
}

auto farthest(const functions::Surface& left, const functions::Surface& right) -> float {
    return std::ranges::max(std::views::zip_transform(
        [](const float one, const float other) { return std::isfinite(one) && std::isfinite(other) ? std::abs(one - other) / std::max(1.0F, std::abs(other)) : infinity; }, left.lanes, right.lanes));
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
    const auto last = functions::octave_limit();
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
            {-1.0F, 0U}}));
    CAPTURE(detail);
    CHECK(functions::octaves({.detail = detail, .roughness = 0.5F, .lacunarity = 2.0F}) == want);
}

TEST_CASE("a mixture gives back a surface mixed with itself, and one side whole at a share of none or all", "[limits]") {
    const auto seed = GENERATE(range(1U, 65U));
    const auto one = surface(seed);
    const auto other = surface(seed + 100U);
    CHECK(farthest(functions::mixed(one, one, 0.3F), one) < 1e-3F);
    CHECK(farthest(functions::mixed(one, other, 0.0F), one) < 1e-3F);
    CHECK(farthest(functions::mixed(one, other, 1.0F), other) < 1e-3F);
}

TEST_CASE("a mixture is never smoother than the smoother of its sides", "[limits]") {
    const auto dark = GENERATE(0U, 1U, 2U, 3U);
    const auto share = GENERATE(0.001F, 0.5F, 0.999F);
    const auto seed = GENERATE(range(1U, 9U));
    auto one = surface(seed);
    auto other = surface(seed + 100U);
    one.lanes[haze] = 0.0F;
    other.lanes[haze] = 0.0F;
    one.lanes[specular_weight] = (dark & 1U) != 0U ? 0.0F : 1.0F;
    other.lanes[specular_weight] = (dark & 2U) != 0U ? 0.0F : 1.0F;
    CAPTURE(dark, share, one.lanes[roughness], other.lanes[roughness]);
    CHECK(functions::mixed(one, other, share).lanes[roughness] >= std::min(one.lanes[roughness], other.lanes[roughness]) - 1e-3F);
}

TEST_CASE("a ground face shows the same share of stone near and far, however little of the form it took off", "[limits]") {
    constexpr std::size_t side = 256;
    constexpr float width = 128.0F;
    const auto cut = GENERATE(0.2F, 0.45F, 3.0F);
    const auto shown = std::views::indices(side * side) | std::views::transform([&](const std::size_t index) {
        const auto at = [](const std::size_t place) { return (static_cast<float>(place) + 0.5F) * (width / static_cast<float>(side)); };
        return functions::stony(cut, {at(index % side), at(index / side)}, 0.02F);
    });
    const float near = std::ranges::fold_left(shown, 0.0F, std::plus{}) / static_cast<float>(side * side);
    const float far = functions::stony(cut, {0.0F, 0.0F}, 40.0F);
    CAPTURE(cut, near, far);
    CHECK(std::abs(far / near - 1.0F) < 0.12F);
}

TEST_CASE("lays brushed across each other keep their places wherever one is worn a little smoother", "[limits]") {
    constexpr std::size_t moment = 18;
    const auto [along, across] = GENERATE(table<float, float>({{0.33F, 0.35F}, {0.34F, 0.34F}, {0.35F, 0.33F}}));
    const auto share = GENERATE(0.2F, 0.5F, 0.8F);
    auto one = surface(1U);
    auto other = one;
    one.lanes[haze] = other.lanes[haze] = 0.0F;
    one.lanes[roughness] = along;
    other.lanes[roughness] = across;
    one.lanes[moment] = 0.9F;
    other.lanes[moment] = -0.9F;
    one.lanes[moment + 1] = other.lanes[moment + 1] = 0.0F;
    CAPTURE(along, across, share);
    CHECK(std::abs(functions::mixed(one, other, share).lanes[moment] - 0.9F) < 1e-3F);
    CHECK(std::abs(functions::mixed(other, one, share).lanes[moment] - 0.9F) < 1e-3F);
}

TEST_CASE("marks press the same mean depth into a face whatever share of one a texel spans", "[limits]") {
    const auto [name, marks] = GENERATE(table<std::string_view, functions::Marks>(
        {{"sparse", {.share = 0.2F, .easing = 1.0F, .stretch = 0.0F, .contrast = 0.0F, .halvings = 0U, .evenness = 0.0F}},
            {"crowded", {.share = 4.0F, .easing = 0.6F, .stretch = 0.0F, .contrast = 0.0F, .halvings = 2U, .evenness = 0.0F}},
            {"crowded and clustered", {.share = 4.0F, .easing = 1.0F, .stretch = 1.0F, .contrast = 2.5F, .halvings = 0U, .evenness = 0.0F}},
            {"blow beside blow", {.share = 4.0F, .easing = 1.0F, .stretch = 0.0F, .contrast = 0.0F, .halvings = 0U, .evenness = 0.05F}}}));
    const float fine = struck(marks, 0.05F).depth;
    std::ranges::for_each(std::array{0.3F, 0.7F, 1.5F, 48.0F}, [&](const float texel) {
        CAPTURE(name, texel, fine);
        CHECK(std::abs(struck(marks, texel).depth / fine - 1.0F) < 0.12F);
    });
}

TEST_CASE("scratches too narrow to see bare the share of a film they cross and reach the ground there, over even wear too", "[limits]") {
    constexpr float film = 64.0e-9F;
    constexpr float scratch = 2.0e-6F;
    constexpr float crossed = 0.05F;
    const float even = GENERATE(0.0F, 30.0e-9F);
    const std::array events{functions::Loss{.mean = even, .variance = 0.0F}, functions::Loss{.mean = crossed * scratch, .variance = crossed * (1.0F - crossed) * scratch * scratch}};
    const auto found = functions::worn(events, film);
    CHECK_THAT(found.bared, Catch::Matchers::WithinRel(crossed + (1.0F - crossed) * even / film, 1.0e-4F));
    CHECK_THAT(found.pierced, Catch::Matchers::WithinRel(crossed, 1.0e-4F));
    CHECK_THAT(found.below, Catch::Matchers::WithinRel(crossed * (even + scratch - film), 1.0e-4F));
}

TEST_CASE("a hammered face spreads its shine as wide from across the street as in the hand", "[limits]") {
    const auto evenness = GENERATE(0.0F, 0.05F);
    const functions::Marks marks{.share = 4.0F, .easing = 1.0F, .stretch = 0.0F, .contrast = 0.0F, .halvings = 0U, .evenness = evenness};
    const float near = struck(marks, 0.05F).steepness;
    const float far = struck(marks, 48.0F).steepness;
    CAPTURE(evenness, near, far);
    CHECK(std::abs(far / near - 1.0F) < 0.3F);
}

TEST_CASE("marks come round with their tile, however many of them it holds", "[limits]") {
    const auto evenness = GENERATE(0.0F, 0.05F, 1.0F);
    const auto tile = GENERATE(1.7F, 5.3F, 40.0F);
    const functions::Marks marks{.share = 2.0F, .easing = 1.0F, .stretch = 0.5F, .contrast = 0.0F, .halvings = 2U, .evenness = evenness};
    const auto farthest_step = std::ranges::max(std::views::indices(64UZ) | std::views::transform([&](const std::size_t index) {
        const float along = (static_cast<float>(index) + 0.5F) * tile / 64.0F;
        const auto pressed = [&](const float across, const float down) { return functions::pressed(marks, {across, down}, 0.05F, tile).depth; };
        return std::max(std::abs(pressed(0.0F, along) - pressed(tile, along)), std::abs(pressed(along, 0.0F) - pressed(along, tile)));
    }));
    CAPTURE(evenness, tile);
    CHECK(farthest_step < 1e-3F);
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

TEST_CASE("a matched board is turned over or spun, and never the mirror image of wood that did not grow", "[limits]") {
    const functions::Board board{.match = GENERATE(0U, 1U, 2U, 3U, 4U), .place = {GENERATE(0, 1), GENERATE(0, 1, 2, 3)}, .feed = 0.03F, .kerf = 0.004F};
    const auto from = functions::sawn(board, {0.0F, 0.0F, 0.0F});
    const auto way = [&](const std::array<float, 3> step) {
        const auto to = functions::sawn(board, step);
        return std::array{(to[0] - from[0]) / 0.1F, (to[1] - from[1]) / 0.1F, (to[2] - from[2]) / 0.1F};
    };
    const auto along = way({0.1F, 0.0F, 0.0F});
    const auto up = way({0.0F, 0.1F, 0.0F});
    const auto outward = way({0.0F, 0.0F, 0.1F});
    const float volume = along[0] * (up[1] * outward[2] - up[2] * outward[1]) - along[1] * (up[0] * outward[2] - up[2] * outward[0]) + along[2] * (up[0] * outward[1] - up[1] * outward[0]);
    CAPTURE(board.match, board.place[0], board.place[1]);
    CHECK(std::abs(volume - 1.0F) < 1e-4F);
}

TEST_CASE("the joint inside a book or a box shows the two faces of one cut, a kerf apart in the log", "[limits]") {
    constexpr std::array half{0.3F, 0.05F};
    const auto kerf = GENERATE(0.0F, 0.004F);
    const auto [match, first, second, axis] = GENERATE(table<std::uint32_t, std::array<std::int32_t, 2>, std::array<std::int32_t, 2>, std::size_t>(
        {{2U, {0, 0}, {0, 1}, 1UZ}, {2U, {0, 2}, {0, 3}, 1UZ}, {3U, {0, 0}, {1, 0}, 0UZ}, {3U, {0, 1}, {1, 1}, 0UZ}}));
    const auto met = [&](const std::array<std::int32_t, 2> place, const float side) {
        std::array at{0.11F, 0.02F, 0.0F};
        at.at(axis) = side * half.at(axis);
        return functions::sawn({.match = match, .place = place, .feed = 0.03F, .kerf = kerf}, at);
    };
    const auto one = met(first, 1.0F);
    const auto other = met(second, -1.0F);
    CAPTURE(match, kerf, axis);
    CHECK(std::abs(std::hypot(one[0] - other[0], one[1] - other[1], one[2] - other[2]) - kerf) < 1e-5F);
}

TEST_CASE("damp climbs a wall as high as Hall and Hoff's theory and two walls of Rirsch and Zhang say", "[limits]") {
    struct Row {
        const char* wall;
        functions::Wall built;
        float years;
        float height;
        float tolerance;
    };

    const auto [name, built, years, height, tolerance] = GENERATE(values<Row>({
        {.wall = "limestone, 150 mm, steady", .built = {0.15F, 0.001F, 0.2F, 0.526F}, .years = 100.0F, .height = 0.61F, .tolerance = 0.03F},
        {.wall = "the same after 31 days", .built = {0.15F, 0.001F, 0.2F, 0.526F}, .years = 31.0F / 365.25F, .height = 0.95F * 0.61F, .tolerance = 0.03F},
        {.wall = "gravity against 1000 mm", .built = {0.056F, 0.001F, 0.2F, 0.07363F}, .years = 100.0F, .height = 0.951F, .tolerance = 0.005F},
        {.wall = "gravity against 500 mm", .built = {0.056F, 0.001F, 0.2F, 0.29453F}, .years = 100.0F, .height = 0.488F, .tolerance = 0.005F},
        {.wall = "brick in lean mortar", .built = {0.11F, 0.0012F, 0.34F, 0.526F}, .years = 1.0F, .height = 0.48F, .tolerance = 0.03F},
        {.wall = "brick in cement mortar", .built = {0.11F, 0.00025F, 0.34F, 0.526F}, .years = 1.0F, .height = 0.09F, .tolerance = 0.15F},
        {.wall = "no drying at all", .built = {0.15F, 0.001F, 0.2F, 0.0F}, .years = 1e4F, .height = 10.0F, .tolerance = 0.05F},
        {.wall = "dry ground", .built = {0.15F, 0.001F, 0.2F, 0.526F}, .years = 0.0F, .height = 0.0F, .tolerance = 0.0F},
    }));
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

TEST_CASE("a fold draws the sheet in by the length its slopes take up", "[folding]") {
    constexpr float texel = 1.0e-5F;
    constexpr float reach = 0.1F;
    constexpr std::array fold{functions::Crease{.from = {0.0F, 0.0F}, .to = {0.0F, 1.0F}, .angle = 0.4F}};
    const auto at = [&](const float across) { return functions::folded(fold, 0.01F, {across, 0.3F}, texel); };
    const auto taken = std::ranges::fold_left(std::views::iota(-10000, 10000), 0.0, [&](const double sum, const int step) {
        const auto slope = static_cast<double>(at((static_cast<float>(step) + 0.5F) * texel).slope[0]);
        return sum + 0.5 * slope * slope * static_cast<double>(texel);
    });
    CHECK_THAT(taken, Catch::Matchers::WithinRel(2.0e-4, 0.02));
    CHECK_THAT(static_cast<double>(at(reach).drawn[0] - at(-reach).drawn[0]), Catch::Matchers::WithinRel(taken, 0.02));
}

TEST_CASE("a fold pressed through a folded sheet turns from mountain to valley, and one drawn on it or zigzagging keeps its side", "[folding]") {
    const auto [crossing, side] = GENERATE(table<std::uint32_t, float>({{0U, 1.0F}, {1U, -1.0F}, {2U, 1.0F}}));
    CAPTURE(crossing);
    const std::array folds{
        functions::Crease{.from = {0.0F, 0.0F}, .to = {0.0F, 1.0F}, .crossing = 2U}, functions::Crease{.from = {0.0F, 0.0F}, .to = {1.0F, 0.0F}, .angle = 0.4F, .crossing = crossing}
    };
    const float near = functions::folded(folds, 0.01F, {0.05F, 0.0F}, 1.0e-5F).height;
    CHECK(near > 1.0e-3F);
    CHECK_THAT(functions::folded(folds, 0.01F, {-0.05F, 0.0F}, 1.0e-5F).height, Catch::Matchers::WithinRel(side * near, 0.01F));
}

TEST_CASE("a crease that ends inside the sheet rises along its length and leaves the sheet flat past its end", "[folding]") {
    constexpr std::array fold{functions::Crease{.from = {0.0F, 0.0F}, .to = {0.1F, 0.0F}, .angle = 0.4F, .taper = 0.03F}};
    const auto height = [&](const float along) { return functions::folded(fold, 0.01F, {along, 0.0F}, 1.0e-5F).height; };
    CHECK(height(0.05F) > 1.0e-3F);
    CHECK(height(0.002F) < 0.25F * height(0.05F));
    CHECK(height(-0.001F) == 0.0F);
    CHECK(height(0.101F) == 0.0F);
}
