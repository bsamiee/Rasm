#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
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

#include "passes.hpp"

extern "C" {
#include "graphics/imaging/relief/regions.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr int region_width = 37;
constexpr int region_height = 29;
constexpr auto region_texels = static_cast<std::size_t>(region_width * region_height);
constexpr float region_texel = 0.25F;

struct Field {
    std::vector<float> values;
    std::vector<std::uint32_t> elements;
};

template <typename Value>
auto drawn(Value value) -> Field {
    const auto texels = std::views::iota(0, region_width * region_height);
    return {
        .values = texels | std::views::transform([&](int at) { return value(at % region_width, at / region_width); }) | std::ranges::to<std::vector<float>>(),
        .elements = std::vector<std::uint32_t>(region_texels)
    };
}

auto masked(double phase, double share) -> float { return phase - std::floor(phase) < share ? 0.5F : 0.0F; }

auto noise() -> Field {
    std::mt19937 engine{7U};
    std::uniform_real_distribution<float> draw{0.0F, 1.0F};
    auto field = drawn([&](int, int) { return draw(engine); });
    std::ranges::generate(field.elements, [at = 0]() mutable { return static_cast<std::uint32_t>(at++ / 5 % 3 == 0); });
    return field;
}

auto spiral() -> Field {
    return drawn([](int column, int row) static {
        const double x = ((column + 11) % region_width) - 18.0;
        const double y = ((row + 9) % region_height) - 14.0;
        return masked((std::hypot(x, y) / 5.0) + (std::atan2(y, x) / (2.0 * std::numbers::pi)), 0.5);
    });
}

auto stripes() -> Field {
    return drawn([](int x, int y) static { return masked((2.0 * x / region_width) + (3.0 * y / region_height), 0.5); });
}

auto band() -> Field {
    return drawn([](int x, int y) static { return masked((static_cast<double>(y) / region_height) + (0.35 * std::sin(2.0 * std::numbers::pi * x / region_width)), 0.4); });
}

struct Flooded {
    std::vector<std::array<double, 2>> places{};
    std::uint32_t endless{};
    std::uint32_t key{};
};

struct Flooding {
    std::vector<std::size_t> labels = std::vector<std::size_t>(region_texels);
    std::vector<Flooded> regions = std::vector<Flooded>(1U);

    Flooding(const Field& field, const Region_rule& rule) {
        const bool periodic = rule.domain.across == metal_wrap_mode_code_periodic;
        const auto wrapped = [](int at, int size) static { return ((at % size) + size) % size; };
        const auto inside = [&](std::size_t at) { return field.values[at] >= rule.low && field.values[at] <= rule.high; };
        const auto joined = [&](std::size_t a, std::size_t b) { return inside(a) && inside(b) && std::abs(field.values[a] - field.values[b]) <= rule.step && field.elements[a] == field.elements[b]; };
        const auto steps = std::views::cartesian_product(std::views::iota(-1, 2), std::views::iota(-1, 2))
                           | std::views::filter([&](const auto& step) { return std::abs(std::get<0>(step)) + std::abs(std::get<1>(step)) <= (rule.diagonal != 0U ? 2 : 1); });
        std::vector<std::array<int, 2>> places(region_texels);
        for (const auto seed : std::views::indices(region_texels) | std::views::filter([&](std::size_t at) { return inside(at) && labels[at] == 0U; })) {
            const auto x0 = static_cast<int>(seed) % region_width;
            const auto y0 = static_cast<int>(seed) / region_width;
            std::vector open{seed};
            std::uint32_t endless = 0U;
            labels[seed] = regions.size();
            places[seed] = {x0, y0};
            for (std::size_t next = 0U; next < open.size(); ++next) {
                const auto from = open[next];
                for (const auto [dx, dy] : steps) {
                    const std::array there{places[from][0] + dx, places[from][1] + dy};
                    const std::array on{wrapped(there[0], region_width), wrapped(there[1], region_height)};
                    const auto to = static_cast<std::size_t>((on[1] * region_width) + on[0]);
                    if ((!periodic && on != there) || !joined(from, to)) {
                        continue;
                    }
                    if (std::exchange(labels[to], regions.size()) == 0U) {
                        places[to] = there;
                        open.push_back(to);
                    }
                    endless |= (places[to][0] != there[0] ? 1U : 0U) | (places[to][1] != there[1] ? 2U : 0U);
                }
            }
            const auto kept = [&](std::size_t at) {
                const auto [x, y] = places[at];
                return std::array{((endless & 1U) != 0U ? wrapped(x, region_width) : x) + 0.5, ((endless & 2U) != 0U ? wrapped(y, region_height) : y) + 0.5};
            };
            regions.push_back(
                {.places = open | std::views::transform(kept) | std::ranges::to<std::vector>(), .endless = endless, .key = (static_cast<std::uint32_t>(y0) << 16U) | static_cast<std::uint32_t>(x0)});
        }
    }
};

struct Labeling {
    std::vector<std::uint32_t> numbers;
    std::vector<std::array<float, 4>> locals;
    std::vector<Region> regions;
    Region_tally tally;
};

constexpr std::uint32_t soiled = 0xDEAD'BEEFU;

auto labeled(const Image& image, const Field& field, const Region_rule& rule, std::size_t rounds) -> Labeling {
    const Relief_passes passes{image};
    const auto storage = [&](std::size_t bytes) { return checked(image.gpu.upload(std::vector(bytes / sizeof(std::uint32_t), soiled))); };
    const auto lines = std::max(image.extent.width, image.extent.height);
    const auto values = image.plane(region_width, region_height, [&](std::size_t x, std::size_t y) { return std::array{7.0F, field.values[(y * region_width) + x], 7.0F, 1.0F}; });
    const auto elements = checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{field.elements})));
    const auto labels = checked(image.gpu.texture(image.extent, MTLPixelFormatR32Uint, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageShaderAtomic));
    const auto charts = passes.target(MTLPixelFormatR32Uint);
    const auto locals = passes.target();
    const auto tallies = storage((image.extent.height + 1U) * sizeof(Region_tally));
    const auto regions = storage((rule.capacity + 1U) * sizeof(Region));
    const std::vector<test::metal::Buffer_binding> buffers{
        {.index = 0U, .buffer = image.uniform(rule)},
        {.index = 2U, .buffer = tallies},
        {.index = 3U, .buffer = storage(rule.capacity * sizeof(Region_piece))},
        {.index = 4U, .buffer = storage(lines * region_seam_lines * sizeof(Region_link))},
        {.index = 5U, .buffer = regions}
    };
    auto framing = buffers;
    framing.front().buffer = image.uniform(Region_stock{.domain = rule.domain, .spread = {}, .turn = 0.0F, .seed = 0U});
    const std::vector<test::metal::Texture_binding> textures{{.index = 0U, .texture = values}, {.index = 1U, .texture = elements}, {.index = 2U, .texture = labels}};
    const auto rows = MTLSizeMake(image.extent.height, 1U, 1U);
    const auto entries = MTLSizeMake(rule.capacity, 1U, 1U);
    std::vector<Step> steps{step("region_runs", rows, textures, buffers)};
    std::ranges::for_each(std::views::indices(rounds), [&](std::size_t) {
        steps.append_range(std::array{
            step("region_joins", image.extent, textures, buffers), step("region_roots", image.extent, textures, buffers), step("region_offsets", MTLSizeMake(1U, 1U, 1U), textures, buffers)
        });
    });
    steps.append_range(std::array{
        step("region_numbers", rows, textures, buffers),
        step("region_seams", MTLSizeMake(lines, rule.diagonal != 0U ? region_seam_lines : 2U, 1U), textures, buffers),
        step("region_places", entries, {}, buffers),
        step("region_measures", rows, textures, buffers),
        step("region_shapes", entries, {}, buffers),
        step("region_frames", image.extent, {{.index = 0U, .texture = charts}, {.index = 1U, .texture = locals}, {.index = 2U, .texture = labels}, {.index = 3U, .texture = passes.target()}}, framing)
    });
    auto numbers = image.read<std::uint32_t>(charts, steps);
    return {
        .numbers = std::move(numbers),
        .locals = checked(image.gpu.read_texture<std::array<float, 4>>(locals)),
        .regions = checked(image.gpu.read<Region>(regions)),
        .tally = checked(image.gpu.read<Region_tally>(tallies)).front()
    };
}

auto ruled(metal_wrap_mode_code wrap, bool diagonal, std::uint32_t capacity) -> Region_rule {
    return {
        .domain = {.texel_size = {region_texel, 2.0F * region_texel}, .across = wrap, .down = wrap},
        .low = 0.1F,
        .high = 0.9F,
        .step = 0.35F,
        .channel = 1U,
        .diagonal = diagonal ? 1U : 0U,
        .capacity = capacity
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Regions match a flood fill on a sheet and a torus in membership, key, area, center, spread and axis", "[gpu][relief]") {
    const auto draw = GENERATE(as<Field (*)()>{}, noise, spiral, stripes, band);
    const auto wrap = GENERATE(metal_wrap_mode_code_clamp, metal_wrap_mode_code_periodic);
    const bool diagonal = GENERATE(false, true);
    with_image(region_width, region_height, [&](const Image& image) {
        const auto field = draw();
        const auto rule = ruled(wrap, diagonal, region_texels + 1U);
        const Flooding expected{field, rule};
        const auto found = labeled(image, field, rule, diagonal ? 2U : 1U);
        const auto pairs = std::views::zip(expected.labels, found.numbers) | std::ranges::to<std::set<std::pair<std::size_t, std::uint32_t>>>();
        const auto numbers = pairs | std::views::values | std::ranges::to<std::set>();
        REQUIRE(found.tally.unfinished == 0U);
        REQUIRE(pairs.contains({0U, 0U}));
        REQUIRE(pairs.size() == expected.regions.size());
        REQUIRE(numbers.size() == pairs.size());
        std::ranges::for_each(pairs | std::views::drop(1), [&](const auto& pair) {
            const auto& flooded = expected.regions[pair.first];
            const auto& region = found.regions[pair.second];
            const std::array texel{double{rule.domain.texel_size.x}, double{rule.domain.texel_size.y}};
            const auto count = static_cast<double>(flooded.places.size());
            const auto mean = [&](auto term) { return std::ranges::fold_left(flooded.places | std::views::transform(term), 0.0, std::plus{}) / count; };
            const auto own = std::views::zip(found.numbers, found.locals) | std::views::filter([&](const auto& at) { return std::get<0>(at) == pair.second; }) | std::views::values;
            const auto framed = [&](auto term) { return std::ranges::fold_left(own | std::views::transform(term), 0.0, std::plus{}) / count; };
            const double x = mean([](const auto& at) static { return at[0]; });
            const double y = mean([](const auto& at) static { return at[1]; });
            const double xx = (mean([&](const auto& at) { return std::pow(at[0] - x, 2.0); }) + (1.0 / 12.0)) * std::pow(texel[0], 2.0);
            const double yy = (mean([&](const auto& at) { return std::pow(at[1] - y, 2.0); }) + (1.0 / 12.0)) * std::pow(texel[1], 2.0);
            const double xy = mean([&](const auto& at) { return (at[0] - x) * (at[1] - y); }) * texel[0] * texel[1];
            const auto length = double{region.half_extent.x};
            const auto width = double{region.half_extent.y};
            const auto off = [](double from, double to, int size) static { return std::abs(std::remainder(from - to, size)); };
            CAPTURE(wrap, diagonal, pair.first, pair.second, count);
            CHECK(region.key == flooded.key);
            CHECK(region.endless == flooded.endless);
            CHECK(std::abs(region.area - (count * texel[0] * texel[1])) < 1e-3);
            CHECK(off(region.centroid.x / texel[0], x, region_width) < 1e-3);
            CHECK(off(region.centroid.y / texel[1], y, region_height) < 1e-3);
            CHECK(std::abs((length * length) + (width * width) - (3.0 * (xx + yy))) < 3e-3 * (xx + yy));
            CHECK(std::abs((length * length * width * width) - (9.0 * ((xx * yy) - (xy * xy)))) < 9e-3 * xx * yy);
            CHECK(std::abs(framed([](const auto& at) static { return at[0]; })) < 1e-3 * length);
            CHECK(std::abs(framed([](const auto& at) static { return at[1]; })) < 1e-3 * length);
            CHECK(std::abs(framed([](const auto& at) static { return at[0] * at[1]; })) < 3e-3 * (xx + yy));
        });
    });
}

TEST_CASE("Regions past the capacity are counted, leave their texels empty and write nothing", "[gpu][relief]") {
    with_image(region_width, region_height, [&](const Image& image) {
        constexpr std::uint32_t capacity = 9U;
        const auto field = noise();
        const auto rule = ruled(metal_wrap_mode_code_clamp, false, capacity);
        const Flooding expected{field, rule};
        const auto found = labeled(image, field, rule, 1U);
        CHECK(found.tally.regions == expected.regions.size());
        CHECK(std::ranges::equal(found.numbers, expected.labels, {}, {}, [](std::size_t label) static { return label < capacity ? label : 0U; }));
        CHECK(found.regions[capacity].key == soiled);
        CHECK(found.regions[capacity - 1U].key == expected.regions[capacity - 1U].key);
    });
}

}
