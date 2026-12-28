#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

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

#include "graphics/shading/dispatch.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/light/sources.h"
#include "graphics/shading/surfaces/fiber.h"
#include "graphics/shading/surfaces/properties.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TYPES] ---------------------------------------------------------------------------

struct Finish {
    std::string_view name;
    double tolerance = 0.03;
    double mirrored = 0;
    float specular = 1;
    float ior = 1.5F;
    float dusty = 0;
    float metal = 0;
    float brushed = 0;
    float returned = 0;
    simd_float4 haze = {1, 1, 1, 0};
    float haze_spread = 0;
    float haze_within = 0;
    float haze_brushed = 0;
    float film = 0;
    float transmission = 0;
    float subsurface = 0;
    float thickness = 0;
    float thin_wall = 0;
    float coat = 0;
    float coat_roughness = 0;
    float coat_ior = 1.6F;
    float fuzz = 0;

    auto surface(float roughness) const -> metal_surface_properties {
        auto made = metal_surface_properties_dielectric;
        made.specular.w = specular;
        made.ior = ior;
        made.roughness = roughness;
        made.diffuse_roughness = dusty;
        made.conductor.w = metal;
        made.anisotropy.x = brushed;
        made.retroreflection = returned;
        made.haze = haze;
        made.haze_roughness = std::lerp(roughness, 1.0F, haze_spread);
        made.haze_within = haze_within;
        made.haze_anisotropy.x = haze_brushed;
        made.film_weight = film;
        made.film_thickness = 0.4F;
        made.transmission.w = transmission;
        made.subsurface.w = subsurface;
        made.thickness = thickness;
        made.thin_wall = thin_wall;
        made.coat.w = coat;
        made.coat_roughness = coat_roughness;
        made.coat_ior = coat_ior;
        made.fuzz.w = fuzz;
        return made;
    }
};

struct Item {
    Finish finish;
    float roughness;
    packed_float4 view;
};

struct Fissure {
    float distance;
    float depth;
    float side;
    float followed;
    bool mirrors;
};

struct Strike {
    float metal;
    float roughness;
    float brushed;
    float coat;
    double angle;
    double inside;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr double degree = std::numbers::pi / 180;

constexpr std::array finishes{
    Finish{.name = "dielectric"},
    Finish{.name = "dense dielectric", .ior = 2.4F},
    Finish{.name = "dusty dielectric", .dusty = 1},
    Finish{.name = "metal", .metal = 1},
    Finish{.name = "half metal", .metal = 0.5F},
    Finish{.name = "hazy metal", .metal = 1, .haze = {1, 0.5F, 0.1F, 0.6F}, .haze_spread = 0.4F},
    Finish{.name = "crossed metal", .tolerance = 0.1, .metal = 1, .brushed = 0.9F, .haze = {1, 1, 1, 0.5F}, .haze_brushed = -0.9F},
    Finish{.name = "returning metal", .metal = 1, .returned = 0.5F},
    Finish{.name = "brushed metal", .tolerance = 0.08, .metal = 1, .brushed = 0.98F},
    Finish{.name = "filmed metal", .metal = 1, .film = 1},
    Finish{.name = "glass", .tolerance = 0.04, .transmission = 1},
    Finish{.name = "pane", .tolerance = 0.04, .transmission = 1, .thin_wall = 1},
    Finish{.name = "leaf", .subsurface = 1, .thin_wall = 1},
    Finish{.name = "marble slab", .subsurface = 1, .thickness = 0.002F},
    Finish{.name = "figured body", .tolerance = 0.08, .haze = {1, 1, 1, 1}, .haze_within = 1},
    Finish{.name = "coated body", .tolerance = 0.04, .coat = 1},
    Finish{.name = "coated metal", .tolerance = 0.05, .metal = 1, .coat = 1},
    Finish{.name = "satin coated metal", .tolerance = 0.1, .metal = 1, .coat = 1, .coat_roughness = 0.4F},
    Finish{.name = "coated glass", .tolerance = 0.08, .transmission = 1, .coat = 1},
    Finish{.name = "glass coated by its own index", .tolerance = 0.08, .transmission = 1, .coat = 1, .coat_ior = 1.5F},
    Finish{.name = "fuzzy body", .tolerance = 0.08, .fuzz = 1},
    Finish{.name = "fuzzy metal", .tolerance = 0.08, .metal = 1, .fuzz = 1},
    Finish{.name = "fuzzy lacquer", .tolerance = 0.12, .metal = 1, .coat = 0.5F, .fuzz = 1}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto direction(double cosine, double turn) -> packed_float4 {
    const double sine = std::sqrt(1 - cosine * cosine);
    return {static_cast<float>(sine * std::cos(turn)), static_cast<float>(sine * std::sin(turn)), static_cast<float>(cosine), 0};
}

auto small_lamp(packed_float4 toward) -> metal_light {
    return {.shape = metal_light_shape_distant, .center = {.x = toward.x, .y = toward.y, .z = toward.z}, .angular_radius = 0.04F, .radiance = {.x = 1, .y = 1, .z = 1}};
}

auto sampled_mean(std::span<const std::array<float, 2>> drawn) -> double {
    return std::ranges::fold_left(drawn, 0.0, [](double held, const std::array<float, 2>& next) static { return held + double(next[1]); }) / static_cast<double>(drawn.size());
}

auto items(auto roughnesses, auto cosines) -> std::vector<Item> {
    return shading::crossed(
        [](float roughness, const Finish& finish, double cosine) static { return Item{.finish = finish, .roughness = roughness, .view = direction(cosine, 0.4)}; }, roughnesses, finishes, cosines);
}

auto averaged(const std::vector<std::array<float, 4>>& values, std::size_t repeats) -> std::vector<std::array<double, 4>> {
    return std::views::indices(values.size() / repeats) | std::views::transform([&, repeats](std::size_t group) {
        return std::ranges::fold_left(std::span{values}.subspan(group * repeats, repeats), std::array<double, 4>{}, [repeats](std::array<double, 4> held, const auto& value) {
            std::ranges::transform(held, value, held.begin(), [repeats](double sum, float next) { return sum + (double(next) / static_cast<double>(repeats)); });
            return held;
        });
    }) | std::ranges::to<std::vector>();
}

auto stacks(std::mt19937& engine, std::size_t count) -> std::vector<metal_surface_properties> {
    std::uniform_real_distribution<float> unit;
    const auto draw = [&] { return unit(engine); };
    const auto between = [&](float low, float high) { return low + (high - low) * draw(); };
    return std::views::indices(count) | std::views::transform([&](std::size_t) {
        auto at = metal_surface_properties_dielectric;
        at.base = {draw(), draw(), draw(), 1};
        at.conductor = {draw(), draw(), draw(), draw()};
        at.edge = {.x = draw(), .y = draw(), .z = draw()};
        at.specular = {draw(), draw(), draw(), draw()};
        at.roughness = between(0.2F, 1);
        at.diffuse_roughness = draw();
        at.ior = between(1, 2.5F);
        at.anisotropy = {between(-0.6F, 0.6F), between(-0.6F, 0.6F)};
        at.haze = {draw(), draw(), draw(), draw()};
        at.haze_roughness = std::lerp(at.roughness, 1.0F, draw());
        at.haze_anisotropy = at.anisotropy;
        at.haze_within = draw();
        at.retroreflection = draw();
        at.subsurface = {draw(), draw(), draw(), draw()};
        at.coat = {draw(), draw(), draw(), draw()};
        at.coat_roughness = between(0.2F, 0.8F);
        at.coat_ior = between(1.2F, 2);
        at.coat_darkening = draw();
        at.fuzz = {draw(), draw(), draw(), draw()};
        at.fuzz_roughness = between(0.2F, 1);
        at.film_weight = draw();
        at.film_thickness = draw();
        return at;
    }) | std::ranges::to<std::vector>();
}

auto exact_reflectance(std::complex<double> index, double cosine) -> double {
    const auto squared = index * index;
    const auto axial = std::sqrt(squared - (1 - cosine * cosine));
    return 0.5 * (std::norm((cosine - axial) / (cosine + axial)) + std::norm((squared * cosine - axial) / (squared * cosine + axial)));
}

auto surfaces_of(const std::vector<Item>& all) {
    return all | std::views::transform([](const Item& item) static { return item.finish.surface(item.roughness); }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A white surface under uniform light returns that light through every layer", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 256;
    const auto all = items(std::array{0.05F, 0.3F, 0.6F, 1.0F}, std::array{0.2, 0.5, 0.95});
    const auto views = all | std::views::transform(&Item::view) | std::ranges::to<std::vector>();
    const auto result = averaged(probe<std::array<float, 4>>("albedo_probe", all.size() * repeats, surfaces_of(all), views, std::array{repeats, 1U}), repeats);
    std::ranges::for_each(std::views::zip(all, result), [](const auto& entry) static {
        const auto& [item, albedo] = entry;
        CAPTURE(item.finish.name, item.roughness, item.view.z);
        std::ranges::for_each(albedo | std::views::take(3), [&](double channel) { CHECK_THAT(channel, WithinAbs(1.0, item.finish.tolerance)); });
    });
}

TEST_CASE_METHOD(shading::Probes, "Sampling and brute force integrate the same light, and the density of samples sums to one", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 1024;
    constexpr auto narrow = [](const Item& item) static { return item.finish.transmission > 0 && item.finish.coat > 0; };
    auto all = items(std::array{0.5F, 1.0F}, std::array{0.4, 0.9});
    std::erase_if(all, narrow);
    std::ranges::for_each(all, [](Item& item) static { item.finish.coat_roughness = item.roughness; });
    const auto views = all | std::views::transform(&Item::view) | std::ranges::to<std::vector>();
    constexpr std::uint32_t methods = 2;
    const auto result = averaged(probe<std::array<float, 4>>("albedo_probe", methods * all.size() * repeats, surfaces_of(all), views, std::array{repeats, methods}), repeats);
    const auto sampled = std::span{result}.first(all.size());
    const auto uniform = std::span{result}.last(all.size());
    std::ranges::for_each(std::views::zip(all, sampled, uniform), [](const auto& entry) static {
        const auto& [item, traced, brute] = entry;
        CAPTURE(item.finish.name, item.roughness, item.view.z);
        CHECK_THAT(brute[1], WithinAbs(traced[1], 0.04));
        CHECK_THAT(brute[3], WithinAbs(traced[3], 0.04));
    });
}

TEST_CASE_METHOD(shading::Probes, "Random stacks reflect the same light with view and lamp exchanged and never more than arrives", "[native][gpu][shading][reflectance]") {
    constexpr std::size_t count = 512;
    constexpr std::uint32_t repeats = 64;
    std::mt19937 engine{7};
    const auto surfaces = stacks(engine, count);
    std::uniform_real_distribution<float> unit;
    const auto between = [&](float low, float high) { return low + (high - low) * unit(engine); };
    const auto headings = [&] {
        return std::views::indices(count) | std::views::transform([&](std::size_t) { return direction(double(between(0.1F, 1)), double(between(0, 6))); }) | std::ranges::to<std::vector>();
    };
    const auto views = headings();
    const auto lights = headings();
    const auto exchanged = probe<std::array<float, 4>>("reciprocity_probe", 2U * count, surfaces, views, lights);
    std::ranges::for_each(std::views::indices(count), [&](std::size_t item) {
        CHECK(std::ranges::min(exchanged[2U * item]) >= 0);
        CHECK_THAT(exchanged[2U * item], Catch::Matchers::RangeEquals(exchanged[(2U * item) + 1U], test::Tolerance{0, 2e-3}));
    });
    const auto albedo = averaged(probe<std::array<float, 4>>("albedo_probe", count * repeats, surfaces, views, std::array{repeats, 1U}), repeats);
    std::ranges::for_each(albedo, [](const auto& sum) static { CHECK(std::ranges::max(sum | std::views::take(3)) <= 1.05); });
}

TEST_CASE_METHOD(shading::Probes, "A response keeps the light it mirrors apart from what it scatters, passes and sends back", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 64;
    const double face = exact_reflectance(1.5, 0.95);
    const std::array shines{
        Finish{.name = "matte", .specular = 0},
        Finish{.name = "polished body", .mirrored = face},
        Finish{.name = "figured body", .mirrored = face, .haze = {1, 1, 1, 1}, .haze_spread = 0.4F, .haze_within = 1},
        Finish{.name = "matte under lacquer", .mirrored = face, .specular = 0, .coat = 1, .coat_roughness = 0.1F, .coat_ior = 1.5F},
        Finish{.name = "pane", .mirrored = 2 * face / (1 + face), .transmission = 1, .thin_wall = 1},
        Finish{.name = "metal", .mirrored = 1, .metal = 1},
        Finish{.name = "returning metal", .metal = 1, .returned = 1}
    };
    const auto surfaces = shines | std::views::transform([](const Finish& shine) static { return shine.surface(0.1F); }) | std::ranges::to<std::vector>();
    const auto drawn = probe<float>("mirrored_probe", shines.size() * repeats, surfaces, std::array{direction(0.95, 0)}, std::array{repeats});
    std::ranges::for_each(std::views::indices(shines.size()), [&](std::size_t item) {
        const double mirrored = std::ranges::fold_left(std::span{drawn}.subspan(item * repeats, repeats), 0.0, std::plus{}) / repeats;
        CAPTURE(shines[item].name);
        CHECK_THAT(mirrored, WithinAbs(shines[item].mirrored, 0.02));
    });
}

TEST_CASE_METHOD(shading::Probes, "One evaluation lights metal, plaster and lacquer as sampling a small lamp does, at grazing and across a brushed face too", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 64;
    const auto struck = [](const Strike& strike) static {
        auto surface = Finish{.dusty = 0.5F, .metal = strike.metal, .brushed = strike.brushed, .coat = strike.coat, .coat_roughness = 0.1F, .coat_ior = 1.5F}.surface(strike.roughness);
        surface.base = {0.7F, 0.7F, 0.7F, 1};
        surface.conductor = {0.9F, 0.9F, 0.9F, strike.metal};
        return surface;
    };
    constexpr std::array strikes{
        Strike{1, 0.4F, 0, 1, 60, 8},
        Strike{1, 0.4F, 0, 1, 60, 16},
        Strike{1, 0.4F, 0, 1, 75, 8},
        Strike{1, 0.4F, 0, 1, 75, 16},
        Strike{1, 0.4F, 0, 0, 75, 8},
        Strike{1, 0.4F, 0, 0, 85, 4},
        Strike{1, 0.4F, 0, 0, 85, 8},
        Strike{1, 0.6F, 0, 0, 85, 2},
        Strike{1, 0.8F, 0, 0, 85, 8},
        Strike{1, 0.4F, 0.9F, 0, 45, 25},
        Strike{1, 0.4F, -0.9F, 0, 45, 25},
        Strike{0, 0.7F, 0, 0, 85, 2},
        Strike{0, 0.7F, 0, 0, 85, 110},
        Strike{0, 0.7F, 0, 1, 45, -35}
    };
    const auto surfaces = strikes | std::views::transform(struck) | std::ranges::to<std::vector>();
    const auto views = strikes | std::views::transform([](const Strike& at) static { return direction(std::cos(at.angle * degree), 0); }) | std::ranges::to<std::vector>();
    const auto lamps =
        strikes | std::views::transform([](const Strike& at) static { return small_lamp(direction(std::cos((at.angle - at.inside) * degree), std::numbers::pi)); }) | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 2>>("lamp_probe", views.size() * repeats, surfaces, views, lamps, std::array{repeats});
    std::ranges::for_each(std::views::indices(views.size()), [&](std::size_t item) {
        const auto drawn = std::span{result}.subspan(item * repeats, repeats);
        CAPTURE(strikes[item].metal, strikes[item].roughness, strikes[item].brushed, strikes[item].coat, strikes[item].angle, strikes[item].inside);
        CHECK_THAT(double(drawn.front()[0]), WithinRel(sampled_mean(drawn), 0.15));
    });
}

TEST_CASE_METHOD(shading::Probes, "A metal under a clear coat mirrors its surroundings where the coat bends them", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 64;

    struct Divide {
        float roughness;
        double angle;
        double middle;
    };

    constexpr std::array divides{Divide{0.25F, 60, 57}, Divide{0.25F, 75, 63}, Divide{0.4F, 60, 46}, Divide{0.4F, 75, 49}};
    const auto surfaces = divides
                          | std::views::transform([](const Divide& at) static { return Finish{.metal = 1, .coat = 1, .coat_roughness = 0.1F, .coat_ior = 1.5F}.surface(at.roughness); })
                          | std::ranges::to<std::vector>();
    const auto views = divides | std::views::transform([](const Divide& at) static { return direction(std::cos(at.angle * degree), 0); }) | std::ranges::to<std::vector>();
    const auto sides = divides | std::views::transform([](const Divide& at) static { return direction(-std::sin(at.middle * degree), std::numbers::pi); }) | std::ranges::to<std::vector>();
    const auto seen = probe<std::array<float, 2>>("divided_probe", divides.size() * repeats, surfaces, views, sides, std::array{repeats});
    std::ranges::for_each(std::views::indices(divides.size()), [&](std::size_t item) {
        const auto drawn = std::span{seen}.subspan(item * repeats, repeats);
        CAPTURE(divides[item].roughness, divides[item].angle);
        CHECK_THAT(double(drawn.front()[0]), WithinAbs(sampled_mean(drawn), 0.06));
    });
}

TEST_CASE_METHOD(shading::Probes, "Gloss lacquer mirrors the bars of a window where they stand", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 256;
    constexpr std::size_t side = 128;
    constexpr std::size_t bar = 4;
    constexpr float half = 0.6F;
    constexpr float distance = 2;
    auto lacquer = Finish{.specular = 0, .coat = 1, .coat_roughness = 0.1F}.surface(0.3F);
    lacquer.base = {0, 0, 0, 1};
    const auto panes = std::views::indices(side * side) | std::views::transform([](std::size_t texel) static {
        const auto barred = [](std::size_t at) static { return at < bar || at + bar >= side || (at + bar >= side / 2 && at < (side / 2) + bar); };
        const float passed = barred(texel % side) || barred(texel / side) ? 0 : 1;
        return std::array{passed, passed, passed, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto view = direction(std::cos(30 * degree), 0);
    const auto window = [&](float shift) {
        return metal_light{
            .shape = metal_light_shape_rectangle,
            .center = {.x = -distance * view.x, .y = shift, .z = distance * view.z},
            .across = {.x = 0, .y = half, .z = 0},
            .up = {.x = half * view.z, .y = 0, .z = half * view.x},
            .radiance = {.x = 1, .y = 1, .z = 1}
        };
    };
    const float middle = 0.5F * half;
    const auto raised = [&](metal_light held) {
        held.center.x += middle * view.z;
        held.center.z += middle * view.x;
        return held;
    };
    const std::array windows{raised(window(0)), raised(window(middle))};
    const auto seen =
        texture_probe<std::array<float, 2>>("window_probe", windows.size() * repeats, MTLSizeMake(side, side, 1), panes, std::array{lacquer}, std::array{view}, windows, std::array{repeats});
    const auto on_bar = std::span{seen}.first(repeats);
    const auto on_pane = std::span{seen}.last(repeats);
    CHECK(on_bar.front()[0] < 0.5F * on_pane.front()[0]);
    CHECK_THAT(double(on_bar.front()[0]), WithinAbs(sampled_mean(on_bar), 0.1 * sampled_mean(on_pane)));
    CHECK_THAT(double(on_pane.front()[0]), WithinRel(sampled_mean(on_pane), 0.1));
}

TEST_CASE_METHOD(shading::Probes, "An opaque painted sheet keeps its lacquer and its raised relief seen from behind", "[gpu][shading][reflectance]") {
    auto lacquered = Finish{.coat = 1, .coat_roughness = 0.2F}.surface(0.4F);
    lacquered.conductor = {0.9F, 0.9F, 0.9F, 0.5F};
    const auto front = direction(std::cos(40 * degree), 0);
    const auto lamp = direction(std::cos(35 * degree), std::numbers::pi);
    const std::array views{front, packed_float4{front.x, front.y, -front.z, 0}};
    const std::array lamps{small_lamp(lamp), small_lamp({lamp.x, lamp.y, -lamp.z, 0})};
    const auto seen = probe<float>("sheet_probe", views.size(), std::array{lacquered}, views, lamps);
    CHECK(seen[0] > 0);
    CHECK_THAT(double(seen[1]), WithinRel(double(seen[0]), 1e-3));
}

TEST_CASE_METHOD(shading::Probes, "A crack in glass mirrors what lies behind over the band Snell's law gives it, from both faces of a pane and inside a body", "[gpu][shading][reflectance]") {
    constexpr float thickness = 0.006F;
    constexpr float through = std::numeric_limits<float>::max();
    const auto glass = Finish{.transmission = 1, .thickness = thickness}.surface(0.1F);
    const auto view = direction(std::numbers::sqrt2 / 2, 0);
    const float bent = view.x / glass.ior;
    const float band = thickness * bent / std::sqrt(1 - (bent * bent));
    const float shallow = thickness / 6;
    const std::array fissures{
        Fissure{0.95F * band, through, 1, 0, true},
        Fissure{1.05F * band, through, 1, 0, false},
        Fissure{0.15F * band, shallow, 1, 0, true},
        Fissure{0.2F * band, shallow, 1, 0, false},
        Fissure{0.95F * band, shallow, -1, 0, true},
        Fissure{0.75F * band, shallow, -1, 0, false},
        Fissure{0.95F * band, through, 1, 1, true},
        Fissure{1.05F * band, through, 1, 1, false}
    };
    const auto walls = fissures | std::views::transform([](const Fissure& at) static { return packed_float4{at.distance, at.depth, at.side, at.followed}; }) | std::ranges::to<std::vector>();
    const auto seen = probe<std::array<float, 2>>("wall_probe", walls.size(), std::array{glass}, walls, std::array{view});
    std::ranges::for_each(std::views::zip(fissures, seen), [](const auto& row) static {
        const auto& [fissure, light] = row;
        CAPTURE(fissure.distance, fissure.depth, fissure.side, fissure.followed, light);
        CHECK(light[fissure.mirrors ? 1 : 0] > 100 * light[fissure.mirrors ? 0 : 1]);
    });
}

TEST_CASE_METHOD(shading::Probes, "Flakes smaller than a pixel keep their number and their flicker at any distance, slant and turn, coarse ones laid among fine ones too", "[gpu][shading][glints]") {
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
    const auto drawn = probe<float>("glint_probe", footprints.size() * repeats, footprints, shares, std::array{crowds}, std::array{repeats});
    std::ranges::for_each(std::views::indices(footprints.size()), [&](std::size_t item) {
        CAPTURE(item);
        const auto row = std::span{drawn}.subspan(item * repeats, repeats);
        const double mean = std::ranges::fold_left(row, 0.0, std::plus{}) / repeats;
        const double variance = std::ranges::fold_left(row, 0.0, [mean](double held, float next) { return held + ((next - mean) * (next - mean)); }) / repeats;
        CHECK_THAT(mean, WithinAbs(1, 0.02));
        CHECK_THAT(variance, WithinRel(((1 - double{shares[item]}) / fine) + (double{shares[item]} / coarse), 0.05));
    });
}

TEST_CASE_METHOD(shading::Probes, "A fiber that absorbs nothing returns all its light wherever it is struck, and its samples have a density of one", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 512;
    const auto fibers = shading::crossed([](float roughness, float spread, float tilt) static { return metal_fiber{.roughness = roughness, .spread = spread, .ior = 1.55F, .tilt = tilt}; },
        std::array{0.3F, 0.7F},
        std::array{0.3F, 0.8F},
        std::array{0.0F, 0.05F});
    constexpr std::array strikes{packed_float2{0, 0}, packed_float2{0.5F, 0.6F}, packed_float2{-0.4F, -0.9F}};
    const auto struck = shading::crossed([](const metal_fiber& fiber, packed_float2) static { return fiber; }, fibers, strikes);
    const auto places = shading::crossed([](const metal_fiber&, packed_float2 strike) static { return strike; }, fibers, strikes);
    const auto drawn = probe<std::array<float, 2>>("fiber_probe", struck.size() * repeats, struck, places, std::array{repeats});
    std::ranges::for_each(std::views::indices(struck.size()), [&](std::size_t item) {
        const auto [light, density] = std::ranges::fold_left(std::span{drawn}.subspan(item * repeats, repeats),
            std::array<double, 2>{},
            [](std::array<double, 2> held, const std::array<float, 2>& next) static { return std::array{held[0] + (double(next[0]) / repeats), held[1] + (double(next[1]) / repeats)}; });
        CAPTURE(struck[item].roughness, struck[item].spread, struck[item].tilt, places[item].x, places[item].y);
        CHECK_THAT(light, WithinAbs(1, 0.04));
        CHECK_THAT(density, WithinAbs(1, 0.04));
    });
}

TEST_CASE_METHOD(shading::Probes, "A conductor built from its measured index keeps that index and its exact reflectance", "[gpu][shading][reflectance]") {
    constexpr std::array measured{
        packed_float4{1.09F, 6.57F, 0, 0}, packed_float4{0.16F, 3.47F, 0, 0}, packed_float4{0.90F, 2.58F, 0, 0}, packed_float4{2.88F, 3.05F, 0, 0}, packed_float4{3.16F, 3.30F, 0, 0}
    };
    constexpr std::array cosines{1.0F, 0.7F, 0.4F, 1.0F / 7.0F};
    const auto indices = shading::crossed([](packed_float4 index, float) static { return index; }, measured, cosines);
    const auto angles = shading::crossed([](packed_float4, float cosine) static { return cosine; }, measured, cosines);
    const auto result = probe<std::array<float, 4>>("conductor_probe", indices.size(), indices, angles);
    std::ranges::for_each(std::views::zip(indices, angles, result), [](const auto& entry) static {
        const auto& [index, cosine, actual] = entry;
        CAPTURE(index.x, index.y, cosine);
        CHECK_THAT(double(actual[0]), WithinAbs(exact_reflectance({double(index.x), double(index.y)}, double(cosine)), 0.02));
        CHECK_THAT(double(actual[1]), WithinRel(double(index.x), 0.08));
        CHECK_THAT(double(actual[2]), WithinRel(double(index.y), 0.05));
    });
}

}
