#include <algorithm>
#include <array>
#include <cmath>
#include <complex>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <random>
#include <ranges>
#include <span>
#include <string_view>
#include <vector>

#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "data/parameters/vectors.h"
#include "graphics/shading/dispatch.hxx"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/fiber.h"
#include "graphics/shading/surfaces/properties.h"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double degree = std::numbers::pi / 180;

// --- [TYPES] ---------------------------------------------------------------------------

struct Item {
    std::string_view name;
    double tolerance;
    shading_surface_properties surface;
    packed_float4 view;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::size_t Channels>
auto averaged(const std::vector<std::array<float, Channels>>& values, std::size_t repeats) {
    return std::views::indices(values.size() / repeats) | std::views::transform([&, repeats](std::size_t group) {
        const auto add = [repeats](double sum, float sample) { return sum + double{sample} / static_cast<double>(repeats); };
        return std::ranges::fold_left(std::span{values}.subspan(group * repeats, repeats), std::array<double, Channels>{}, [&](const auto& held, const auto& value) -> std::array<double, Channels> {
            std::array<double, Channels> next{};
            std::ranges::transform(held, value, next.begin(), add);
            return next;
        });
    }) | std::ranges::to<std::vector>();
}

auto direction(double cosine, double turn) -> packed_float4 {
    const double sine = std::sqrt(1 - cosine * cosine);
    return {static_cast<float>(sine * std::cos(turn)), static_cast<float>(sine * std::sin(turn)), static_cast<float>(cosine), 0};
}

auto exact_reflectance(std::complex<double> index, double cosine) -> double {
    const auto squared = index * index;
    const auto axial = std::sqrt(squared - (1 - cosine * cosine));
    return 0.5 * (std::norm((cosine - axial) / (cosine + axial)) + std::norm((squared * cosine - axial) / (squared * cosine + axial)));
}

auto sampled_mean(std::span<const std::array<float, 2>> drawn) -> double {
    return std::ranges::fold_left(drawn, 0.0, [](double held, const std::array<float, 2>& next) static { return held + double(next[1]); }) / static_cast<double>(drawn.size());
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto surface_at(float roughness, float metal = 0, float coat = 0) -> shading_surface_properties {
    auto surface = shading_surface_properties_dielectric;
    surface.roughness = roughness;
    surface.haze_roughness = roughness;
    surface.conductor.w = metal;
    surface.coat.w = coat;
    surface.film_thickness = 0.4F;
    return surface;
}

auto items(std::span<const float> roughnesses, std::span<const double> cosines) -> std::vector<Item> {
    struct Finish {
        std::string_view name;
        float metal{};
        float coat{};
        double tolerance = 0.03;
        void (*adjust)(shading_surface_properties&) = [](shading_surface_properties&) static {};
    };

    constexpr auto glass = [](shading_surface_properties& at) static { at.transmission.w = 1; };
    constexpr auto fuzzy = [](shading_surface_properties& at) static { at.fuzz.w = 1; };
    constexpr std::array finishes{
        Finish{.name = "dielectric"},
        Finish{.name = "dense dielectric", .adjust = [](auto& at) static { at.ior = 2.4F; }},
        Finish{.name = "dusty dielectric", .adjust = [](auto& at) static { at.diffuse_roughness = 1; }},
        Finish{.name = "metal", .metal = 1},
        Finish{.name = "half metal", .metal = 0.5F},
        Finish{
            .name = "hazy metal",
            .metal = 1,
            .adjust =
                [](auto& at) static {
                    at.haze = {1, 0.5F, 0.1F, 0.6F};
                    at.haze_roughness = std::lerp(at.roughness, 1.0F, 0.4F);
                }
        },
        Finish{
            .name = "crossed metal",
            .metal = 1,
            .tolerance = 0.1,
            .adjust =
                [](auto& at) static {
                    at.anisotropy.x = 0.9F;
                    at.haze.w = 0.5F;
                    at.haze_anisotropy.x = -at.anisotropy.x;
                }
        },
        Finish{.name = "returning metal", .metal = 1, .adjust = [](auto& at) static { at.retroreflection = 0.5F; }},
        Finish{.name = "brushed metal", .metal = 1, .tolerance = 0.08, .adjust = [](auto& at) static { at.anisotropy.x = 0.98F; }},
        Finish{.name = "filmed metal", .metal = 1, .adjust = [](auto& at) static { at.film_weight = 1; }},
        Finish{.name = "glass", .tolerance = 0.04, .adjust = glass},
        Finish{
            .name = "pane",
            .tolerance = 0.04,
            .adjust =
                [](auto& at) static {
                    at.transmission.w = 1;
                    at.thin_wall = 1;
                }
        },
        Finish{
            .name = "leaf",
            .adjust =
                [](auto& at) static {
                    at.subsurface.w = 1;
                    at.thin_wall = 1;
                }
        },
        Finish{
            .name = "marble slab",
            .adjust =
                [](auto& at) static {
                    at.subsurface.w = 1;
                    at.thickness = 0.002F;
                }
        },
        Finish{.name = "coated body", .coat = 1, .tolerance = 0.04},
        Finish{.name = "coated metal", .metal = 1, .coat = 1, .tolerance = 0.05},
        Finish{.name = "satin coated metal", .metal = 1, .coat = 1, .tolerance = 0.1, .adjust = [](auto& at) static { at.coat_roughness = 0.4F; }},
        Finish{.name = "coated glass", .coat = 1, .tolerance = 0.08, .adjust = glass},
        Finish{
            .name = "glass coated by its own index",
            .coat = 1,
            .tolerance = 0.08,
            .adjust =
                [](auto& at) static {
                    at.transmission.w = 1;
                    at.coat_ior = at.ior;
                }
        },
        Finish{.name = "fuzzy body", .tolerance = 0.08, .adjust = fuzzy},
        Finish{.name = "fuzzy metal", .metal = 1, .tolerance = 0.08, .adjust = fuzzy},
        Finish{.name = "fuzzy lacquer", .metal = 1, .coat = 0.5F, .tolerance = 0.12, .adjust = fuzzy}
    };
    return graphics::shading::crossed(
        [](float roughness, const Finish& finish, double cosine) static {
            Item item{.name = finish.name, .tolerance = finish.tolerance, .surface = surface_at(roughness, finish.metal, finish.coat), .view = direction(cosine, 0.4)};
            finish.adjust(item.surface);
            return item;
        },
        roughnesses,
        finishes,
        cosines);
}

auto stacks(const auto& draw, std::size_t count) -> std::vector<shading_surface_properties> {
    const auto tint = [&] { return simd_float4{draw(), draw(), draw(), draw()}; };
    return std::views::indices(count) | std::views::transform([&](std::size_t) -> shading_surface_properties {
        auto at = shading_surface_properties_dielectric;
        at.base = {draw(), draw(), draw(), 1};
        at.conductor = tint();
        at.edge = {.x = draw(), .y = draw(), .z = draw()};
        at.specular = tint();
        at.roughness = draw(0.2F, 1);
        at.diffuse_roughness = draw();
        at.ior = draw(1, 2.5F);
        at.anisotropy = {draw(-0.6F, 0.6F), draw(-0.6F, 0.6F)};
        at.haze = tint();
        at.haze_roughness = std::lerp(at.roughness, 1.0F, draw());
        at.haze_anisotropy = at.anisotropy;
        at.haze_within = draw();
        at.retroreflection = draw();
        at.subsurface = tint();
        at.coat = tint();
        at.coat_roughness = draw(0.2F, 0.8F);
        at.coat_ior = draw(1.2F, 2);
        at.coat_darkening = draw();
        at.fuzz = tint();
        at.fuzz_roughness = draw(0.2F, 1);
        at.film_weight = draw();
        at.film_thickness = draw();
        return at;
    }) | std::ranges::to<std::vector>();
}

struct Surfaces : graphics::shading::Probes {
    auto albedo(const auto& surfaces, const auto& views, std::uint32_t repeats, std::uint32_t methods = 1) const {
        return averaged(probe<std::array<float, 4>>("albedo_probe", MTLSizeMake(repeats, surfaces.size(), methods), surfaces, views), repeats);
    }

    auto albedo(const std::vector<Item>& all, std::uint32_t repeats, std::uint32_t methods = 1) const {
        const auto surfaces = all | std::views::transform(&Item::surface) | std::ranges::to<std::vector>();
        return albedo(surfaces, all | std::views::transform(&Item::view) | std::ranges::to<std::vector>(), repeats, methods);
    }

    auto reflections(std::string_view entry, const auto& cases, auto surface, auto light, auto compare) const -> void {
        constexpr std::size_t repeats = 64;
        const auto column = [&](auto part) { return cases | std::views::transform(part) | std::ranges::to<std::vector>(); };
        const auto views = column([](const auto& at) static { return direction(std::cos(at.angle * degree), 0); });
        const auto seen = probe<std::array<float, 2>>(entry, MTLSizeMake(repeats, cases.size(), 1), column(surface), views, column(light));
        std::ranges::for_each(std::views::indices(cases.size()), [&](std::size_t index) {
            const auto drawn = std::span{seen}.subspan(index * repeats, repeats);
            compare(cases[index], double(drawn.front()[0]), sampled_mean(drawn));
        });
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Surfaces, "A white surface under uniform light returns that light through every layer", "[gpu][shading][reflectance]") {
    const auto all = items(std::array{0.05F, 0.3F, 0.6F, 1.0F}, std::array{0.2, 0.5, 0.95});
    const auto result = albedo(all, 256U);
    std::ranges::for_each(std::views::zip(all, result), [](const auto& entry) static {
        const auto& [item, reflected] = entry;
        CAPTURE(item.name, item.surface.roughness, item.view.z);
        std::ranges::for_each(reflected | std::views::take(3), [&](double channel) { CHECK_THAT(channel, WithinAbs(1.0, item.tolerance)); });
    });
}

TEST_CASE_METHOD(Surfaces, "Sampling and brute force integrate the same light, and the density of samples sums to one", "[gpu][shading][reflectance]") {
    constexpr auto narrow = [](const Item& item) static { return item.surface.transmission.w > 0 && item.surface.coat.w > 0; };
    auto all = items(std::array{0.5F, 1.0F}, std::array{0.4, 0.9});
    std::erase_if(all, narrow);
    std::ranges::for_each(all, [](Item& item) static { item.surface.coat_roughness = item.surface.roughness; });
    const auto result = albedo(all, 1024U, 2U);
    const auto sampled = std::span{result}.first(all.size());
    const auto uniform = std::span{result}.last(all.size());
    std::ranges::for_each(std::views::zip(all, sampled, uniform), [](const auto& entry) static {
        const auto& [item, traced, brute] = entry;
        CAPTURE(item.name, item.surface.roughness, item.view.z);
        CHECK_THAT(brute[1], WithinAbs(traced[1], 0.04));
        CHECK_THAT(brute[3], WithinAbs(traced[3], 0.04));
    });
}

TEST_CASE_METHOD(Surfaces, "Random stacks reflect the same light with view and lamp exchanged and never more than arrives", "[native][gpu][shading][reflectance]") {
    constexpr std::size_t count = 512;
    std::mt19937 engine{7};
    std::uniform_real_distribution<float> unit;
    const auto draw = [&](float low = 0, float high = 1) { return low + (high - low) * unit(engine); };
    const auto surfaces = stacks(draw, count);
    const auto headings = [&] {
        return std::views::indices(count) | std::views::transform([&](std::size_t) { return direction(double(draw(0.1F, 1)), double(draw(0, 6))); }) | std::ranges::to<std::vector>();
    };
    const auto views = headings();
    const auto lights = headings();
    const auto exchanged = probe<std::array<float, 4>>("reciprocity_probe", MTLSizeMake(2, count, 1), surfaces, views, lights);
    std::ranges::for_each(std::views::indices(count), [&](std::size_t item) {
        CHECK(std::ranges::min(exchanged[2U * item]) >= 0);
        CHECK_THAT(exchanged[2U * item], Catch::Matchers::RangeEquals(exchanged[(2U * item) + 1U], test::Tolerance{0, 2e-3}));
    });
    std::ranges::for_each(albedo(surfaces, views, 64U), [](const auto& sum) static { CHECK(std::ranges::max(sum | std::views::take(3)) <= 1.05); });
}

TEST_CASE_METHOD(Surfaces, "One evaluation lights metal, plaster and lacquer as sampling a small lamp does, at grazing and across a brushed face too", "[native][gpu][shading][reflectance]") {
    struct Strike {
        float metal;
        float roughness;
        float brushed = 0;
        float coat = 0;
        double angle;
        double inside;
    };

    const auto struck = [](const Strike& strike) static {
        auto surface = surface_at(strike.roughness, strike.metal, strike.coat);
        surface.diffuse_roughness = 0.5F;
        surface.anisotropy.x = strike.brushed;
        surface.coat_roughness = 0.1F;
        surface.coat_ior = surface.ior;
        surface.base = {0.7F, 0.7F, 0.7F, 1};
        surface.conductor = {0.9F, 0.9F, 0.9F, strike.metal};
        return surface;
    };
    constexpr std::array strikes{
        Strike{.metal = 1, .roughness = 0.4F, .coat = 1, .angle = 75, .inside = 8},
        Strike{.metal = 1, .roughness = 0.4F, .coat = 1, .angle = 75, .inside = 16},
        Strike{.metal = 1, .roughness = 0.4F, .angle = 85, .inside = 4},
        Strike{.metal = 1, .roughness = 0.4F, .angle = 85, .inside = 8},
        Strike{.metal = 1, .roughness = 0.8F, .angle = 85, .inside = 8},
        Strike{.metal = 1, .roughness = 0.4F, .brushed = 0.9F, .angle = 45, .inside = 25},
        Strike{.metal = 0, .roughness = 0.7F, .angle = 85, .inside = 2},
        Strike{.metal = 0, .roughness = 0.7F, .coat = 1, .angle = 45, .inside = -35}
    };
    const auto lamp = [](const Strike& at) static {
        const auto toward = direction(std::cos((at.angle - at.inside) * degree), std::numbers::pi);
        return shading_light{.shape = shading_light_shape_distant, .center = {.x = toward.x, .y = toward.y, .z = toward.z}, .angular_radius = 0.04F, .radiance = {.x = 1, .y = 1, .z = 1}};
    };
    reflections("lamp_probe", strikes, struck, lamp, [](const Strike& at, double direct, double sampled) static {
        CAPTURE(at.metal, at.roughness, at.brushed, at.coat, at.angle, at.inside);
        CHECK_THAT(direct, WithinRel(sampled, 0.15));
    });
}

TEST_CASE_METHOD(Surfaces, "A metal under a clear coat mirrors its surroundings where the coat bends them", "[native][gpu][shading][reflectance]") {
    struct Divide {
        float roughness;
        double angle;
        double middle;
    };

    constexpr std::array divides{
        Divide{.roughness = 0.25F, .angle = 60, .middle = 57},
        Divide{.roughness = 0.25F, .angle = 75, .middle = 63},
        Divide{.roughness = 0.4F, .angle = 60, .middle = 46},
        Divide{.roughness = 0.4F, .angle = 75, .middle = 49}
    };
    const auto coated = [](const Divide& at) static {
        auto surface = surface_at(at.roughness, 1, 1);
        surface.coat_roughness = 0.1F;
        surface.coat_ior = surface.ior;
        return surface;
    };
    const auto side = [](const Divide& at) static { return direction(-std::sin(at.middle * degree), std::numbers::pi); };
    reflections("divided_probe", divides, coated, side, [](const Divide& at, double direct, double sampled) static {
        CAPTURE(at.roughness, at.angle);
        CHECK_THAT(direct, WithinAbs(sampled, 0.06));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "Gloss lacquer mirrors the bars of a window where they stand", "[native][gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 256;
    constexpr std::size_t side = 128;
    constexpr std::size_t bar = 4;
    constexpr float half = 0.6F;
    constexpr float distance = 2;
    auto lacquer = surface_at(0.3F, 0, 1);
    lacquer.specular.w = 0;
    lacquer.coat_roughness = 0.1F;
    lacquer.base = {0, 0, 0, 1};
    const auto panes = std::views::indices(side * side) | std::views::transform([](std::size_t texel) static {
        const auto barred = [](std::size_t at) static { return at < bar || at + bar >= side || (at + bar >= side / 2 && at < (side / 2) + bar); };
        const float passed = barred(texel % side) || barred(texel / side) ? 0 : 1;
        return std::array{passed, passed, passed, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto view = direction(std::cos(30 * degree), 0);
    const float middle = 0.5F * half;
    const auto window = [&](float shift) {
        return shading_light{
            .shape = shading_light_shape_rectangle,
            .center = {.x = -distance * view.x + middle * view.z, .y = shift, .z = distance * view.z + middle * view.x},
            .across = {.x = 0, .y = half, .z = 0},
            .up = {.x = half * view.z, .y = 0, .z = half * view.x},
            .radiance = {.x = 1, .y = 1, .z = 1}
        };
    };
    const std::array windows{window(0), window(middle)};
    const auto seen = texture_probe<std::array<float, 2>>("window_probe", MTLSizeMake(repeats, windows.size(), 1), MTLSizeMake(side, side, 1), panes, std::array{lacquer}, std::array{view}, windows);
    const auto on_bar = std::span{seen}.first(repeats);
    const auto on_pane = std::span{seen}.last(repeats);
    CHECK(on_bar.front()[0] < 0.5F * on_pane.front()[0]);
    CHECK_THAT(double(on_bar.front()[0]), WithinAbs(sampled_mean(on_bar), 0.1 * sampled_mean(on_pane)));
    CHECK_THAT(double(on_pane.front()[0]), WithinRel(sampled_mean(on_pane), 0.1));
}

TEST_CASE_METHOD(
    graphics::shading::Probes, "A crack in glass mirrors what lies behind over the band Snell's law gives it, from both faces of a pane and inside a body", "[native][gpu][shading][reflectance]") {
    constexpr float thickness = 0.006F;
    constexpr float through = std::numeric_limits<float>::max();
    auto glass = surface_at(0.1F);
    glass.transmission.w = 1;
    glass.thickness = thickness;
    const auto view = direction(std::numbers::sqrt2 / 2, 0);
    const float bent = view.x / glass.ior;
    const float band = thickness * bent / std::sqrt(1 - (bent * bent));
    const float shallow = thickness / 6;
    const auto pair = [band](float mirrored, float direct, float depth, float side, float followed = 0) {
        return std::array{std::array{mirrored * band, depth, side, followed}, std::array{direct * band, depth, side, followed}};
    };
    const std::array fissures{pair(0.95F, 1.05F, through, 1), pair(0.15F, 0.2F, shallow, 1), pair(0.95F, 0.75F, shallow, -1), pair(0.95F, 1.05F, through, 1, 1)};
    const auto walls = fissures | std::views::join | std::ranges::to<std::vector>();
    const auto seen = probe<std::array<float, 2>>("wall_probe", walls, std::array{glass}, std::array{view});
    std::ranges::for_each(std::views::zip(std::views::indices(walls.size()), walls, seen), [](const auto& row) static {
        const auto& [index, wall, light] = row;
        const auto [distance, depth, side, followed] = wall;
        CAPTURE(distance, depth, side, followed, light);
        CHECK(light[1U - index % 2U] > 100 * light[index % 2U]);
    });
}

TEST_CASE_METHOD(
    graphics::shading::Probes, "Flakes smaller than a pixel keep their number and their flicker at any distance, slant and turn, coarse ones laid among fine ones too", "[gpu][shading][glints]") {
    constexpr std::uint32_t repeats = 65'536;
    constexpr double pixel = 1e-3;
    constexpr double fine = 4;
    constexpr double coarse = 1;
    constexpr double surface_roughness = 0.5;
    constexpr double flake_roughness = 0.2;
    const double alpha = surface_roughness * surface_roughness;
    const double facing = std::pow(2 * flake_roughness * flake_roughness, 2) / (std::numbers::pi * alpha * alpha);
    const auto footprint = [&](double size, double stretch, double turn) {
        const double cosine = size * pixel * std::cos(turn);
        const double sine = size * pixel * std::sin(turn);
        return packed_float4{static_cast<float>(stretch * cosine), static_cast<float>(stretch * sine), static_cast<float>(-sine / stretch), static_cast<float>(cosine / stretch)};
    };
    const auto crowd = [&](double seen) { return static_cast<float>(seen / (facing * pixel * pixel)); };
    const std::array footprints{footprint(1, 1, 0), footprint(1, 1.2, 0.4), footprint(1, 2, 0.7), footprint(1, 3, 2.5), footprint(1, 1, 0)};
    constexpr std::array shares{0.0F, 0.0F, 0.0F, 0.0F, 0.25F};
    const packed_float4 crowds{crowd(fine), crowd(coarse), static_cast<float>(flake_roughness), static_cast<float>(surface_roughness)};
    const auto drawn = probe<float>("glint_probe", MTLSizeMake(repeats, footprints.size(), 1), footprints, shares, std::array{crowds});
    std::ranges::for_each(std::views::indices(footprints.size()), [&](std::size_t item) {
        CAPTURE(item);
        const auto row = std::span{drawn}.subspan(item * repeats, repeats);
        const double mean = std::ranges::fold_left(row, 0.0, std::plus{}) / repeats;
        const double variance = std::ranges::fold_left(row, 0.0, [mean](double held, float next) {
            const double delta = double{next} - mean;
            return held + (delta * delta);
        }) / repeats;
        CHECK_THAT(mean, WithinAbs(1, 0.02));
        CHECK_THAT(variance, WithinRel(((1 - double{shares[item]}) / fine) + (double{shares[item]} / coarse), 0.05));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A fiber that absorbs nothing returns all its light wherever it is struck, and its samples have a density of one", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 512;
    const auto fibers =
        graphics::shading::crossed([](float roughness, float spread, float tilt) static { return shading_surface_fiber{.roughness = roughness, .spread = spread, .ior = 1.55F, .tilt = tilt}; },
            std::array{0.3F, 0.7F},
            std::array{0.3F, 0.8F},
            std::array{0.0F, 0.05F});
    constexpr std::array strikes{packed_float2{0, 0}, packed_float2{0.5F, 0.6F}, packed_float2{-0.4F, -0.9F}};
    const auto [struck, places] = graphics::shading::pairs(fibers, strikes);
    const auto means = averaged(probe<std::array<float, 2>>("fiber_probe", MTLSizeMake(repeats, struck.size(), 1), struck, places), repeats);
    std::ranges::for_each(std::views::zip(struck, places, means), [](const auto& row) static {
        const auto& [fiber, place, mean] = row;
        const auto [light, density] = mean;
        CAPTURE(fiber.roughness, fiber.spread, fiber.tilt, place.x, place.y);
        CHECK_THAT(light, WithinAbs(1, 0.04));
        CHECK_THAT(density, WithinAbs(1, 0.04));
    });
}

TEST_CASE_METHOD(graphics::shading::Probes, "A conductor built from its measured index keeps that index and its exact reflectance", "[gpu][shading][reflectance]") {
    constexpr std::array measured{
        packed_float4{1.09F, 6.57F, 0, 0}, packed_float4{0.16F, 3.47F, 0, 0}, packed_float4{0.90F, 2.58F, 0, 0}, packed_float4{2.88F, 3.05F, 0, 0}, packed_float4{3.16F, 3.30F, 0, 0}
    };
    constexpr std::array cosines{1.0F, 0.7F, 0.4F, 1.0F / 7.0F};
    const auto [indices, angles] = graphics::shading::pairs(measured, cosines);
    const auto result = probe<std::array<float, 4>>("conductor_probe", indices, angles);
    std::ranges::for_each(std::views::zip(indices, angles, result), [](const auto& entry) static {
        const auto& [index, cosine, actual] = entry;
        CAPTURE(index.x, index.y, cosine);
        CHECK_THAT(double(actual[0]), WithinAbs(exact_reflectance({double(index.x), double(index.y)}, double(cosine)), 0.02));
        CHECK_THAT(double(actual[1]), WithinRel(double(index.x), 0.08));
        CHECK_THAT(double(actual[2]), WithinRel(double(index.y), 0.05));
    });
}

}
