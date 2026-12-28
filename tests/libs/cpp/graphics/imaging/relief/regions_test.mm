#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <random>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "metal/operation.hpp"
#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/measurement.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr int width = 37;
constexpr int height = 29;
constexpr float region_texel = 0.25F;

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
    auto field = drawn(width, height, [&](int, int) { return draw(engine); });
    field.elements = std::views::indices(width * height) | std::views::transform([](int at) static { return at / 5 % 3 == 0 ? 1U : 0U; }) | std::ranges::to<std::vector<std::uint32_t>>();
    return field;
}

auto spiral() -> Field {
    return drawn(width, height, [](int column, int row) static {
        const double x = ((column + 11) % width) - 18.0;
        const double y = ((row + 9) % height) - 14.0;
        return masked((std::hypot(x, y) / 5.0) + (std::atan2(y, x) / (2.0 * std::numbers::pi)), 0.5);
    });
}

auto stripes() -> Field {
    return drawn(width, height, [](int x, int y) static { return masked((2.0 * x / width) + (3.0 * y / height), 0.5); });
}

auto band() -> Field {
    return drawn(width, height, [](int x, int y) static { return masked((static_cast<double>(y) / height) + (0.35 * std::sin(2.0 * std::numbers::pi * x / width)), 0.4); });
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

struct Ruled {
    Relief_domain domain;
    Region_rule rule;
};

struct Reached {
    std::array<int, 2> there;
    std::size_t to;
    bool stays;
};

struct Flooding {
    std::vector<std::size_t> labels;
    std::vector<Flooded> regions = std::vector<Flooded>(1U);

    Flooding(const Field& field, const Ruled& ruled)
        : labels(field.values.size()) {
        const auto& [domain, rule] = ruled;
        const bool periodic = domain.across == metal_wrap_mode_code_periodic;
        const auto wrapped = [](int at, int size) static { return ((at % size) + size) % size; };
        const auto inside = [&](std::size_t at) { return field.values[at] >= rule.low && field.values[at] <= rule.high; };
        const auto joined = [&](std::size_t one, std::size_t other) {
            return inside(one) && inside(other) && std::abs(field.values[one] - field.values[other]) <= rule.step && field.elements[one] == field.elements[other];
        };
        const auto steps = std::views::indices(9) | std::views::transform([](int at) static { return std::array{(at % 3) - 1, (at / 3) - 1}; }) | std::views::filter([&](const auto& step) {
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
                    const auto place = (on[1] * field.width) + on[0];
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
                {.places = open | std::views::transform(kept) | std::ranges::to<std::vector>(), .endless = endless, .key = (static_cast<std::uint32_t>(y0) << 16U) | static_cast<std::uint32_t>(x0)});
        });
    }
};

struct Labeling {
    std::vector<std::uint32_t> numbers;
    std::vector<std::array<std::int32_t, 2>> turns;
    std::vector<std::uint32_t> keys;
    std::vector<std::array<float, 4>> places;
    std::vector<Region> regions;
    std::uint32_t found;
};

constexpr std::uint32_t soiled = 0xDEAD'BEEFU;

auto labeled(const Image& image, const Field& field, const Ruled& ruled) -> Labeling {
    const auto& [domain, rule] = ruled;
    const auto& [across, down, _] = image.extent;
    const Relief_passes passes{image};
    const test::metal::Operation_stage stage{static_cast<std::uint32_t>(across), static_cast<std::uint32_t>(down)};
    const auto storage = [&](std::size_t bytes) { return checked(image.gpu.upload(std::vector(bytes / sizeof(std::uint32_t), soiled))); };
    const auto values = image.plane(across, down, [&](std::size_t x, std::size_t y) { return std::array{7.0F, field.values[(y * across) + x], 7.0F, 1.0F}; });
    const auto elements = checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{field.elements})));
    const auto found = [&](imaging_region_role role, auto object) {
        stage.run(imaging_regions_plan,
            imaging_region_search{.domain = domain, .rule = rule},
            {.role = role, .object = object},
            {{.role = imaging_region_role_values, .object = values}, {.role = imaging_region_role_elements, .object = elements}});
        return object;
    };
    const auto numbers = checked(image.gpu.read_texture<std::array<std::uint32_t, 4>>(found(imaging_region_role_numbers, passes.target(MTLPixelFormatRGBA32Uint))));
    const auto lane = [&](std::size_t index) { return numbers | std::views::transform([=](const auto& at) { return at[index]; }) | std::ranges::to<std::vector>(); };
    return {
        .numbers = lane(0U),
        .turns =
            numbers | std::views::transform([](const auto& at) static { return std::array{std::bit_cast<std::int32_t>(at[1]), std::bit_cast<std::int32_t>(at[2])}; }) | std::ranges::to<std::vector>(),
        .keys = lane(3U),
        .places = checked(image.gpu.read_texture<std::array<float, 4>>(found(imaging_region_role_places, passes.target()))),
        .regions = checked(image.gpu.read<Region>(found(imaging_region_role_regions, storage((rule.capacity + 1U) * sizeof(Region))))),
        .found = checked(image.gpu.read<std::uint32_t>(found(imaging_region_role_counts, storage((down / 4U + 1U) * 4U * sizeof(std::uint32_t)))))[down]
    };
}

auto offset_from(const Region& region, const std::array<double, 2>& place) -> std::array<double, 2> {
    const std::array offset{place[0] - double{region.centroid.x}, place[1] - double{region.centroid.y}};
    const std::array axis{double{region.axis.x}, double{region.axis.y}};
    return {(offset[0] * axis[0]) + (offset[1] * axis[1]), (offset[1] * axis[0]) - (offset[0] * axis[1])};
}

auto ruled(metal_wrap_mode_code wrap, bool diagonal, std::uint32_t capacity) -> Ruled {
    return {
        .domain = {.texel_size = {region_texel, 2.0F * region_texel}, .across = wrap, .down = wrap},
        .rule = {.low = 0.1F, .high = 0.9F, .step = 0.35F, .channel = 1U, .diagonal = diagonal ? 1U : 0U, .capacity = capacity}
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Regions match a flood fill on a sheet and a torus in membership, key, area, center, spread and axis", "[gpu][relief]") {
    const auto draw = GENERATE(as<Field (*)()>{}, noise, spiral, stripes, band, ring, line, point);
    const auto wrap = GENERATE(metal_wrap_mode_code_clamp, metal_wrap_mode_code_periodic);
    const bool diagonal = GENERATE(false, true);
    const auto field = draw();
    with_image(static_cast<std::size_t>(field.width), static_cast<std::size_t>(field.height), [&](const Image& image) {
        const auto given = ruled(wrap, diagonal, static_cast<std::uint32_t>(field.values.size()) + 1U);
        const Flooding expected{field, given};
        const auto found = labeled(image, field, given);
        const auto pairs = std::views::zip(expected.labels, found.numbers) | std::ranges::to<std::set<std::pair<std::size_t, std::uint32_t>>>();
        const auto numbers = pairs | std::views::values | std::ranges::to<std::set>();
        REQUIRE(pairs.contains({0U, 0U}) == std::ranges::contains(expected.labels, 0U));
        REQUIRE(pairs.size() + (pairs.contains({0U, 0U}) ? 0U : 1U) == expected.regions.size());
        REQUIRE(numbers.size() == pairs.size());
        std::ranges::for_each(pairs | std::views::filter([](const auto& pair) static { return pair.first != 0U; }), [&](const auto& pair) {
            const auto& flooded = expected.regions[pair.first];
            const auto& region = found.regions[pair.second];
            const std::array texel{double{given.domain.texel_size.x}, double{given.domain.texel_size.y}};
            const auto count = static_cast<double>(flooded.places.size());
            const auto mean = [&](auto term) { return std::ranges::fold_left(flooded.places | std::views::transform(term), 0.0, std::plus{}) / count; };
            const auto members = std::views::indices(found.numbers.size()) | std::views::filter([&](std::size_t at) { return found.numbers[at] == pair.second; }) | std::ranges::to<std::vector>();
            const auto own = members | std::views::transform([&](std::size_t at) {
                const auto column = static_cast<int>(at) % field.width;
                const auto row = static_cast<int>(at) / field.width;
                return offset_from(region, {(column + (found.turns[at][0] * field.width) + 0.5) * texel[0], (row + (found.turns[at][1] * field.height) + 0.5) * texel[1]});
            }) | std::ranges::to<std::vector>();
            const auto strayed = [&](std::size_t at, const std::array<double, 2>& place) { return std::hypot(double{found.places[at][0]} - place[0], double{found.places[at][1]} - place[1]); };
            const auto framed = [&](auto term) { return std::ranges::fold_left(own | std::views::transform(term), 0.0, std::plus{}) / count; };
            const double x = mean([](const auto& at) static { return at[0]; });
            const double y = mean([](const auto& at) static { return at[1]; });
            const std::array within{std::pow(texel[0], 2.0) / 12.0, std::pow(texel[1], 2.0) / 12.0};
            const double xx = mean([&](const auto& at) { return std::pow((at[0] - x) * texel[0], 2.0); }) + within[0];
            const double yy = mean([&](const auto& at) { return std::pow((at[1] - y) * texel[1], 2.0); }) + within[1];
            const double xy = mean([&](const auto& at) { return (at[0] - x) * (at[1] - y); }) * texel[0] * texel[1];
            const auto length = double{region.half_extent.x};
            const auto breadth = double{region.half_extent.y};
            const auto off = [](double from, double to, int size) static { return std::abs(std::remainder(from - to, size)); };
            CAPTURE(wrap, diagonal, pair.first, pair.second, count);
            CHECK(region.key == flooded.key);
            CHECK(std::ranges::all_of(members, [&](std::size_t at) { return found.keys[at] == flooded.key + 1U; }));
            CHECK(std::ranges::max(std::views::zip_transform(strayed, members, own)) < 1e-3 * length);
            CHECK(region.endless == flooded.endless);
            CHECK(std::abs(double{region.area} - (count * texel[0] * texel[1])) < 1e-3);
            CHECK(off(double{region.centroid.x} / texel[0], x, field.width) < 1e-3);
            CHECK(off(double{region.centroid.y} / texel[1], y, field.height) < 1e-3);
            CHECK(std::abs((length * length) + (breadth * breadth) - (3.0 * (xx + yy))) < 3e-3 * (xx + yy));
            CHECK(std::abs((length * length * breadth * breadth) / (9.0 * ((xx * yy) - (xy * xy))) - 1.0) < 1e-3);
            CHECK(std::abs(framed([](const auto& at) static { return at[0]; })) < 1e-3 * length);
            CHECK(std::abs(framed([](const auto& at) static { return at[1]; })) < 1e-3 * length);
            CHECK(std::abs(framed([](const auto& at) static { return at[0] * at[1]; }) - (double{region.axis.x} * double{region.axis.y} * (within[0] - within[1]))) < 3e-3 * (xx + yy));
        });
    });
}

TEST_CASE("Stones that face each other across a gutter are two, measured on their charts alone, and the gutter is named after the closest", "[gpu][relief]") {
    constexpr auto across = 16UZ;
    constexpr auto down = 4UZ;
    constexpr std::array borders{6UZ, 10UZ};
    with_image(across, down, [&](const Image& image) {
        const auto given = ruled(metal_wrap_mode_code_clamp, false, 4U);
        const auto painted = image.plane(across, down, [](std::size_t, std::size_t) static { return std::array{0.0F, 0.5F, 0.0F, 1.0F}; });
        const auto coverage = image.plane(across, down, [&](std::size_t x, std::size_t) {
            return std::array{0.0F, 0.0F, 0.0F, x < borders[0] || x >= borders[1] ? 1.0F : x < across / 2U ? -1.0F : 0.0F};
        });
        const auto charts =
            std::views::indices(across * down) | std::views::transform([](std::size_t at) static { return at % across < across / 2U ? 1U : 2U; }) | std::ranges::to<std::vector<std::uint32_t>>();
        const auto elements = checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{charts})));
        const auto found = [&](imaging_region_role role, auto object) {
            test::metal::Operation_stage{across, down}.run(imaging_regions_plan,
                imaging_region_search{.domain = given.domain, .rule = given.rule},
                {.role = role, .object = object},
                {{.role = imaging_region_role_values, .object = painted}, {.role = imaging_region_role_elements, .object = elements}, {.role = imaging_region_role_coverage, .object = coverage}});
            return object;
        };
        const Relief_passes passes{image};
        const auto regions = checked(image.gpu.read<Region>(found(imaging_region_role_regions, passes.storage(given.rule.capacity * sizeof(Region)))));
        const auto counts = checked(image.gpu.read<std::uint32_t>(found(imaging_region_role_counts, passes.storage((down / 4U + 1U) * 4U * sizeof(std::uint32_t)))));
        CHECK(counts[down] == 2U);
        CHECK(std::ranges::equal(checked(image.gpu.read_texture<std::uint32_t>(found(imaging_region_role_entries, passes.target(MTLPixelFormatR32Uint)))), charts));
        std::ranges::for_each(std::views::zip(std::views::indices(borders.size()), std::array{3.0, 13.0}), [&](const auto& row) {
            const auto& [index, middle] = row;
            CAPTURE(index);
            CHECK(std::abs(double{regions[index + 1U].centroid.x} - middle * double{region_texel}) < 1e-4);
            CHECK(std::abs(double{regions[index + 1U].area} - 48.0 * std::pow(double{region_texel}, 2.0)) < 1e-4);
        });
    });
}

TEST_CASE("A diagonal crack one texel wide keeps its width at any length", "[gpu][relief]") {
    constexpr int side = 512;
    with_image(side, side, [](const Image& image) static {
        const auto field = drawn(side, side, [](int x, int y) static { return x == y ? 0.5F : 0.0F; });
        const auto given = ruled(metal_wrap_mode_code_clamp, true, 3U);
        const auto found = labeled(image, field, given);
        const std::array squared{std::pow(double{given.domain.texel_size.x}, 2.0), std::pow(double{given.domain.texel_size.y}, 2.0)};
        constexpr double run = ((side * side) - 1.0) / 12.0;
        constexpr double texel = 1.0 / 12.0;
        const double longest = 0.5 * (((run + texel) * (squared[0] + squared[1])) + std::hypot((run + texel) * (squared[0] - squared[1]), 2.0 * run * std::sqrt(squared[0] * squared[1])));
        const double shortest = squared[0] * squared[1] * texel * ((2.0 * run) + texel) / longest;
        CHECK(found.found == 1U);
        CHECK(std::abs((double{found.regions[1].half_extent.x} / std::sqrt(3.0 * longest)) - 1.0) < 1e-4);
        CHECK(std::abs((double{found.regions[1].half_extent.y} / std::sqrt(3.0 * shortest)) - 1.0) < 1e-3);
        const auto end = offset_from(found.regions[1], {0.5 * double{given.domain.texel_size.x}, 0.5 * double{given.domain.texel_size.y}});
        CHECK(std::abs(end[0]) < double{found.regions[1].half_extent.x});
    });
}

TEST_CASE("Teeth a thousand texels long that meet at one end are one region", "[gpu][relief]") {
    constexpr int side = 1024;
    const int spine = GENERATE(0, side - 1);
    with_image(side, side, [&](const Image& image) {
        const auto field = drawn(side, side, [&](int x, int y) { return x % 2 == 0 || y == spine ? 0.5F : 0.0F; });
        const auto found = labeled(image, field, ruled(metal_wrap_mode_code_clamp, false, side));
        CAPTURE(spine);
        CHECK(found.found == 1U);
        CHECK(found.regions[1].key == 0U);
        CHECK(std::ranges::equal(found.numbers, field.values, {}, {}, [](float value) static { return value > 0.0F ? 1U : 0U; }));
    });
}

TEST_CASE("Regions past the capacity are counted, leave their texels empty and write nothing", "[gpu][relief]") {
    with_image(width, height, [&](const Image& image) {
        constexpr std::uint32_t capacity = 9U;
        const auto field = noise();
        const auto given = ruled(metal_wrap_mode_code_clamp, false, capacity);
        const Flooding expected{field, given};
        const auto found = labeled(image, field, given);
        CHECK(found.found + 1U == expected.regions.size());
        CHECK(std::ranges::equal(found.numbers, expected.labels, {}, {}, [](std::size_t label) static { return label < capacity ? label : 0U; }));
        CHECK(found.regions[capacity].key == soiled);
        CHECK(found.regions[capacity - 1U].key == expected.regions[capacity - 1U].key);
    });
}

}
