#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <random>
#include <ranges>
#include <set>
#include <utility>
#include <vector>

#include "graphics/imaging/relief/regions.h"
#include "metal/operation.hxx"

namespace imaging {

using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::array pitch{0.25, 0.5};

auto search(shading_texture_wrap wrap, bool diagonal, std::uint32_t capacity = 0U) -> imaging_region_search {
    return {
        .domain = {.texel_size = {float{pitch[0]}, float{pitch[1]}}, .across = wrap, .down = wrap},
        .rule = {.low = 0.1F, .high = 0.9F, .step = 0.35F, .channel = 1U, .diagonal = diagonal ? 1U : 0U, .capacity = capacity}
    };
}

auto painted(const test::metal::Operation_stage& stage, std::regular_invocable<std::uint32_t, std::uint32_t> auto value) -> Supplied {
    return {.role = imaging_region_role_values, .object = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{7.0F, std::invoke(value, x, y), 7.0F, 1.0F}; })};
}

// --- [FLOOD_FILL]

constexpr int tile_width = 37;
constexpr int tile_height = 29;

struct Field {
    int width;
    int height;
    std::vector<float> values;
    std::vector<std::uint32_t> elements;
};

template <typename Value>
auto drawn(int across, int down, Value value) -> Field {
    return {
        .width = across,
        .height = down,
        .values = std::views::indices(across * down) | std::views::transform([&](int at) { return value(at % across, at / across); }) | std::ranges::to<std::vector<float>>(),
        .elements = std::vector<std::uint32_t>(static_cast<std::size_t>(across * down))
    };
}

auto masked(double phase, double share) -> float { return phase - std::floor(phase) < share ? 0.5F : 0.0F; }

auto noise() -> Field {
    std::mt19937 engine{7U};
    std::uniform_real_distribution<float> draw{0.0F, 1.0F};
    auto field = drawn(tile_width, tile_height, [&](int, int) { return draw(engine); });
    field.elements = std::views::indices(tile_width * tile_height) | std::views::transform([](int at) static { return at / 5 % 3 == 0 ? 1U : 0U; }) | std::ranges::to<std::vector<std::uint32_t>>();
    return field;
}

auto spiral() -> Field {
    return drawn(tile_width, tile_height, [](int column, int row) static {
        const double x = (column + 11) % tile_width - 18.0;
        const double y = (row + 9) % tile_height - 14.0;
        return masked(std::hypot(x, y) / 5.0 + std::atan2(y, x) / (2.0 * std::numbers::pi), 0.5);
    });
}

auto stripes() -> Field {
    return drawn(tile_width, tile_height, [](int x, int y) static { return masked(2.0 * x / tile_width + 3.0 * y / tile_height, 0.5); });
}

auto band() -> Field {
    return drawn(tile_width, tile_height, [](int x, int y) static { return masked(static_cast<double>(y) / tile_height + 0.35 * std::sin(2.0 * std::numbers::pi * x / tile_width), 0.4); });
}

auto ring() -> Field {
    return drawn(3, 3, [](int x, int y) static { return x == 1 && y == 1 ? 0.0F : 0.5F; });
}

auto line() -> Field {
    return drawn(5, 1, [](int x, int) static { return x == 2 ? 0.0F : 0.5F; });
}

auto point() -> Field {
    return drawn(1, 1, [](int, int) static { return 0.5F; });
}

struct Flooded {
    std::vector<std::array<double, 2>> places{};
    std::uint32_t endless{};
    std::uint32_t key{};
};

struct Reached {
    std::array<int, 2> there;
    std::size_t to;
    bool stays;
};

struct Flooding {
    std::vector<std::size_t> labels;
    std::vector<Flooded> regions = std::vector<Flooded>(1U);

    Flooding(const Field& field, const imaging_region_search& asked)
        : labels(field.values.size()) {
        const auto& rule = asked.rule;
        const bool periodic = asked.domain.across == shading_texture_wrap_periodic;
        const auto wrapped = [](int at, int size) static { return (at % size + size) % size; };
        const auto inside = [&](std::size_t at) { return field.values[at] >= rule.low && field.values[at] <= rule.high; };
        const auto joined = [&](std::size_t one, std::size_t other) {
            return inside(one) && inside(other) && std::abs(field.values[one] - field.values[other]) <= rule.step && field.elements[one] == field.elements[other];
        };
        const auto steps = std::views::indices(9) | std::views::transform([](int at) static { return std::array{at % 3 - 1, at / 3 - 1}; }) | std::views::filter([&](const auto& step) {
            return std::abs(step[0]) + std::abs(step[1]) <= (rule.diagonal != 0U ? 2 : 1);
        }) | std::ranges::to<std::vector>();
        std::vector<std::array<int, 2>> places(labels.size());
        std::ranges::for_each(std::views::indices(labels.size()) | std::views::filter([&](std::size_t at) { return inside(at) && labels[at] == 0U; }), [&](std::size_t seed) {
            const auto x0 = static_cast<int>(seed) % field.width;
            const auto y0 = static_cast<int>(seed) / field.width;
            std::vector open{seed};
            std::uint32_t endless = 0U;
            labels[seed] = regions.size();
            places[seed] = {x0, y0};
            const auto beside = [&](std::size_t from) {
                return std::views::transform([&field, &wrapped, at = places[from]](const std::array<int, 2>& step) {
                    const std::array there{at[0] + step[0], at[1] + step[1]};
                    const std::array on{wrapped(there[0], field.width), wrapped(there[1], field.height)};
                    const auto place = on[1] * field.width + on[0];
                    return Reached{.there = there, .to = static_cast<std::size_t>(place), .stays = on == there};
                }) | std::views::filter([&joined, periodic, from](const Reached& reached) { return (periodic || reached.stays) && joined(from, reached.to); });
            };
            std::ranges::for_each(std::views::iota(0UZ) | std::views::take_while([&](std::size_t next) { return next < open.size(); }), [&](std::size_t next) {
                std::ranges::for_each(steps | beside(open[next]), [&](const Reached& reached) {
                    const auto& [there, to, _] = reached;
                    const bool fresh = std::exchange(labels[to], regions.size()) == 0U;
                    const auto met = fresh ? there : places[to];
                    places[to] = met;
                    open.insert(open.end(), fresh ? 1U : 0U, to);
                    endless |= (met[0] != there[0] ? 1U : 0U) | (met[1] != there[1] ? 2U : 0U);
                });
            });
            const auto kept = [&](std::size_t at) {
                const auto [x, y] = places[at];
                return std::array{((endless & 1U) != 0U ? wrapped(x, field.width) : x) + 0.5, ((endless & 2U) != 0U ? wrapped(y, field.height) : y) + 0.5};
            };
            regions.push_back(
                {.places = open | std::views::transform(kept) | std::ranges::to<std::vector>(), .endless = endless, .key = static_cast<std::uint32_t>(y0) << 16U | static_cast<std::uint32_t>(x0)});
        });
    }
};

auto offset_from(const imaging_region& region, const std::array<double, 2>& place) -> std::array<double, 2> {
    const std::array offset{place[0] - double{region.centroid.x}, place[1] - double{region.centroid.y}};
    const std::array axis{double{region.axis.x}, double{region.axis.y}};
    return {offset[0] * axis[0] + offset[1] * axis[1], offset[1] * axis[0] - offset[0] * axis[1]};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Regions match a flood fill on a sheet and a torus in membership, key, area, center, spread and axis", "[gpu][relief]") {
    const auto draw = GENERATE(as<Field (*)()>{}, noise, spiral, stripes, band, ring, line, point);
    const auto wrap = GENERATE(shading_texture_wrap_clamp, shading_texture_wrap_periodic);
    const bool diagonal = GENERATE(false, true);
    const auto field = draw();
    const auto capacity = static_cast<std::uint32_t>(field.values.size()) + 1U;
    const auto asked = search(wrap, diagonal, capacity);
    const Flooding expected{field, asked};
    @autoreleasepool {
        const test::metal::Operation_stage stage{static_cast<std::uint32_t>(field.width), static_cast<std::uint32_t>(field.height)};
        const auto values = painted(stage, [&](std::uint32_t x, std::uint32_t y) { return field.values[y * stage.size.width + x]; });
        const Supplied elements{.role = imaging_region_role_elements, .object = stage.numbered([&](std::uint32_t x, std::uint32_t y) { return field.elements[y * stage.size.width + x]; })};
        const auto named = stage.target(MTLPixelFormatRGBA32Uint);
        stage.run(imaging_regions_plan, asked, {.role = imaging_region_role_numbers, .object = named}, {values, elements});
        const auto numbers = test::metal::Operation_stage::texels<std::array<std::uint32_t, 4>>(named);
        const auto regions = stage.items<imaging_region>(imaging_regions_plan, asked, imaging_region_role_regions, capacity, {values, elements});
        const auto placed = stage.picture(imaging_regions_plan, asked, imaging_region_role_places, {values, elements});
        const auto entry = [](const std::array<std::uint32_t, 4>& number) static { return number[0]; };
        const auto pairs = std::views::zip(expected.labels, numbers | std::views::transform(entry)) | std::ranges::to<std::set<std::pair<std::size_t, std::uint32_t>>>();
        REQUIRE(pairs.contains({0U, 0U}) == std::ranges::contains(expected.labels, 0U));
        REQUIRE(pairs.size() + (pairs.contains({0U, 0U}) ? 0U : 1U) == expected.regions.size());
        REQUIRE((pairs | std::views::values | std::ranges::to<std::set>()).size() == pairs.size());
        std::ranges::for_each(pairs | std::views::filter([](const auto& pair) static { return pair.first != 0U; }), [&](const auto& pair) {
            const auto& flooded = expected.regions[pair.first];
            const auto& region = regions[pair.second];
            const auto count = static_cast<double>(flooded.places.size());
            const auto mean = [&](auto term) { return std::ranges::fold_left(flooded.places | std::views::transform(term), 0.0, std::plus{}) / count; };
            const auto members = std::views::indices(numbers.size()) | std::views::filter([&](std::size_t at) { return numbers[at][0] == pair.second; }) | std::ranges::to<std::vector>();
            const auto own = members | std::views::transform([&](std::size_t at) {
                const auto across = static_cast<int>(at) % field.width + std::bit_cast<std::int32_t>(numbers[at][1]) * field.width;
                const auto down = static_cast<int>(at) / field.width + std::bit_cast<std::int32_t>(numbers[at][2]) * field.height;
                return offset_from(region, {(across + 0.5) * pitch[0], (down + 0.5) * pitch[1]});
            }) | std::ranges::to<std::vector>();
            const auto strayed = [&](std::size_t at, const std::array<double, 2>& place) { return std::hypot(double{placed[at][0]} - place[0], double{placed[at][1]} - place[1]); };
            const auto framed = [&](auto term) { return std::ranges::fold_left(own | std::views::transform(term), 0.0, std::plus{}) / count; };
            const double x = mean([](const auto& at) static { return at[0]; });
            const double y = mean([](const auto& at) static { return at[1]; });
            const std::array within{pitch[0] * pitch[0] / 12.0, pitch[1] * pitch[1] / 12.0};
            const double xx = mean([&](const auto& at) { return std::pow((at[0] - x) * pitch[0], 2.0); }) + within[0];
            const double yy = mean([&](const auto& at) { return std::pow((at[1] - y) * pitch[1], 2.0); }) + within[1];
            const double xy = mean([&](const auto& at) { return (at[0] - x) * (at[1] - y); }) * pitch[0] * pitch[1];
            const auto length = double{region.half_extent.x};
            const auto breadth = double{region.half_extent.y};
            const auto off = [](double from, double to, int size) static { return std::abs(std::remainder(from - to, size)); };
            CAPTURE(wrap, diagonal, pair.first, pair.second, count);
            CHECK(region.key == flooded.key);
            CHECK(std::ranges::all_of(members, [&](std::size_t at) { return numbers[at][3] == flooded.key + 1U; }));
            CHECK(std::ranges::max(std::views::zip_transform(strayed, members, own)) < 1e-3 * length);
            CHECK(region.endless == flooded.endless);
            CHECK(std::abs(double{region.area} - count * pitch[0] * pitch[1]) < 1e-3);
            CHECK(off(double{region.centroid.x} / pitch[0], x, field.width) < 1e-3);
            CHECK(off(double{region.centroid.y} / pitch[1], y, field.height) < 1e-3);
            CHECK(std::abs(length * length + breadth * breadth - 3.0 * (xx + yy)) < 3e-3 * (xx + yy));
            CHECK(std::abs(length * length * breadth * breadth / (9.0 * (xx * yy - xy * xy)) - 1.0) < 1e-3);
            CHECK(std::abs(framed([](const auto& at) static { return at[0]; })) < 1e-3 * length);
            CHECK(std::abs(framed([](const auto& at) static { return at[1]; })) < 1e-3 * length);
            CHECK(std::abs(framed([](const auto& at) static { return at[0] * at[1]; }) - double{region.axis.x} * double{region.axis.y} * (within[0] - within[1])) < 3e-3 * (xx + yy));
        });
    }
}

TEST_CASE("A diagonal crack one texel wide keeps its width at any length", "[gpu][relief]") {
    constexpr auto side = 512U;
    const test::metal::Operation_stage stage{side, side};
    const auto values = painted(stage, [](std::uint32_t x, std::uint32_t y) static { return x == y ? 0.5F : 0.0F; });
    const auto asked = search(shading_texture_wrap_clamp, true, 2U);
    const auto crack = stage.items<imaging_region>(imaging_regions_plan, asked, imaging_region_role_regions, 2U, {values}).back();
    const auto end = stage.picture(imaging_regions_plan, asked, imaging_region_role_places, {values}).front();
    const double step = std::hypot(pitch[0], pitch[1]);
    CAPTURE(end);
    CHECK_THAT(double{crack.half_extent.x}, Catch::Matchers::WithinRel(0.5 * side * step, 1e-4));
    CHECK_THAT(double{crack.half_extent.y}, Catch::Matchers::WithinRel(pitch[0] * pitch[1] / (std::numbers::sqrt2 * step), 1e-3));
    CHECK_THAT(std::abs(double{end[2]}), Catch::Matchers::WithinAbs(1.0 - 1.0 / side, 1e-4));
    CHECK(std::abs(end[3]) < 0.05F);
}

TEST_CASE("Regions past the capacity are counted, leave their texels empty and write nothing", "[gpu][relief]") {
    constexpr auto width = 16U;
    constexpr auto height = 4U;
    constexpr auto capacity = 9U;
    const test::metal::Operation_stage stage{width, height};
    const auto values = painted(stage, [](std::uint32_t x, std::uint32_t y) static { return x % 2U == 0U && y % 2U == 0U ? 0.5F : 0.0F; });
    const auto asked = search(shading_texture_wrap_clamp, false, capacity);
    const auto regions = stage.items<imaging_region>(imaging_regions_plan, asked, imaging_region_role_regions, capacity + 1U, {values});
    const auto held = std::views::indices(width * height) | std::views::transform([](std::uint32_t at) static { return at < width && at % 2U == 0U ? at / 2U + 1U : 0U; });
    CHECK(stage.items<std::uint32_t>(imaging_regions_plan, asked, imaging_region_role_counts, 2UZ * height, {values})[height] == 16U);
    const auto entries = stage.target(MTLPixelFormatR32Uint);
    stage.run(imaging_regions_plan, asked, {.role = imaging_region_role_entries, .object = entries}, {values});
    CHECK(std::ranges::equal(test::metal::Operation_stage::texels<std::uint32_t>(entries), held));
    CHECK(regions[capacity - 1U].key == width - 2U);
    CHECK(regions[capacity].key == 0U);
}

}
