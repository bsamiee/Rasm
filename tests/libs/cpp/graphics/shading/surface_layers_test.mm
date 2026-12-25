#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <complex>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <random>
#include <ranges>
#include <string_view>
#include <vector>

#include "dispatch.hpp"

extern "C" {
#include "graphics/shading/surface_properties.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TYPES] ---------------------------------------------------------------------------

struct Finish {
    std::string_view name;
    metal_surface_properties surface;
    double tolerance;
};

struct Item {
    Finish finish;
    packed_float4 view;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto white(auto change) -> metal_surface_properties {
    metal_surface_properties surface{};
    surface.base = {1, 1, 1, 1};
    surface.conductor = {1, 1, 1, 0};
    surface.edge = {1, 1, 1};
    surface.specular = {1, 1, 1, 1};
    surface.roughness = 0.3F;
    surface.ior = 1.5F;
    surface.opacity = 1;
    surface.transmission = {1, 1, 1, 0};
    surface.subsurface = {1, 1, 1, 0};
    surface.subsurface_radius = {0.001F, 0.0005F, 0.00025F, 0};
    surface.coat = {1, 1, 1, 0};
    surface.coat_ior = 1.6F;
    surface.coat_darkening = 1;
    surface.fuzz_roughness = 0.5F;
    surface.fuzz = {1, 1, 1, 0};
    surface.film_ior = 1.4F;
    surface.conductor_weight = 1;
    change(surface);
    return surface;
}

auto direction(double cosine, double turn) -> packed_float4 {
    const double sine = std::sqrt(1 - cosine * cosine);
    return {static_cast<float>(sine * std::cos(turn)), static_cast<float>(sine * std::sin(turn)), static_cast<float>(cosine), 0};
}

auto finishes(float roughness) -> std::vector<Finish> {
    const auto rough = [roughness](auto change) {
        return white([&](metal_surface_properties& at) {
            at.roughness = roughness;
            change(at);
        });
    };
    using Surface = metal_surface_properties;
    return {
        {"dielectric", rough([](Surface&) static {}), 0.03},
        {"dense dielectric", rough([](Surface& at) static { at.ior = 2.4F; }), 0.03},
        {"dusty dielectric", rough([](Surface& at) static { at.diffuse_roughness = 1; }), 0.03},
        {"metal", rough([](Surface& at) static { at.conductor.w = 1; }), 0.03},
        {"half metal", rough([](Surface& at) static { at.conductor.w = 0.5F; }), 0.03},
        {"hazy metal", rough([](Surface& at) static { at.conductor.w = 1, at.haze = 0.5F, at.haze_spread = 0.4F; }), 0.03},
        {"returning metal", rough([](Surface& at) static { at.conductor.w = 1, at.retroreflection = 0.5F; }), 0.03},
        {"brushed metal", rough([](Surface& at) static { at.conductor.w = 1, at.anisotropy.x = 0.98F; }), 0.08},
        {"filmed metal", rough([](Surface& at) static { at.conductor.w = 1, at.film_weight = 1, at.film_thickness = 0.4F; }), 0.03},
        {"glass", rough([](Surface& at) static { at.transmission.w = 1; }), 0.04},
        {"pane", rough([](Surface& at) static { at.transmission.w = 1, at.thin_wall = 1; }), 0.04},
        {"leaf", rough([](Surface& at) static { at.subsurface.w = 1, at.thin_wall = 1; }), 0.03},
        {"marble slab", rough([](Surface& at) static { at.subsurface.w = 1, at.thickness = 0.002F; }), 0.03},
        {"coated body", rough([](Surface& at) static { at.coat.w = 1; }), 0.04},
        {"coated metal", rough([](Surface& at) static { at.conductor.w = 1, at.coat.w = 1; }), 0.05},
        {"satin coated metal", rough([](Surface& at) static { at.conductor.w = 1, at.coat.w = 1, at.coat_roughness = 0.4F; }), 0.1},
        {"coated glass", rough([](Surface& at) static { at.transmission.w = 1, at.coat.w = 1; }), 0.05},
        {"fuzzy body", rough([](Surface& at) static { at.fuzz.w = 1; }), 0.08},
        {"fuzzy metal", rough([](Surface& at) static { at.conductor.w = 1, at.fuzz.w = 1; }), 0.08},
        {"fuzzy lacquer", rough([](Surface& at) static { at.conductor.w = 1, at.coat.w = 0.5F, at.fuzz.w = 1; }), 0.12},
    };
}

auto items(auto roughnesses, auto cosines) -> std::vector<Item> {
    return roughnesses | std::views::transform(finishes) | std::views::join
         | std::views::transform([&](const Finish& finish) { return cosines | std::views::transform([finish](double cosine) { return Item{finish, direction(cosine, 0.4)}; }) | std::ranges::to<std::vector>(); })
         | std::views::join | std::ranges::to<std::vector>();
}

auto averaged(const std::vector<std::array<float, 4>>& values, std::size_t repeats) -> std::vector<std::array<double, 4>> {
    const auto mean = [repeats](auto group) {
        std::array<double, 4> sum{};
        for (const auto& value : group) {
            std::ranges::transform(sum, value, sum.begin(), [repeats](double held, float next) { return held + double(next) / double(repeats); });
        }
        return sum;
    };
    return values | std::views::chunk(repeats) | std::views::transform(mean) | std::ranges::to<std::vector>();
}

auto exact_reflectance(std::complex<double> index, double cosine) -> double {
    const auto squared = index * index;
    const auto axial = std::sqrt(squared - (1 - cosine * cosine));
    return 0.5 * (std::norm((cosine - axial) / (cosine + axial)) + std::norm((squared * cosine - axial) / (squared * cosine + axial)));
}

auto surfaces_of(const std::vector<Item>& all) {
    return all | std::views::transform([](const Item& item) static { return item.finish.surface; }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(shading::Probes, "A white surface under uniform light returns that light through every layer", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 256;
    const auto all = items(std::array{0.05F, 0.3F, 0.6F, 1.0F}, std::array{0.2, 0.5, 0.95});
    const auto views = all | std::views::transform(&Item::view) | std::ranges::to<std::vector>();
    const auto result = averaged(probe<std::array<float, 4>>("sampled_albedo_probe", all.size() * repeats, surfaces_of(all), views, std::array{repeats}), repeats);
    std::ranges::for_each(std::views::zip(all, result), [](const auto& entry) static {
        const auto& [item, albedo] = entry;
        CAPTURE(item.finish.name, item.finish.surface.roughness, item.view.z);
        std::ranges::for_each(albedo | std::views::take(3), [&](double channel) { CHECK_THAT(channel, WithinAbs(1.0, item.finish.tolerance)); });
    });
}

TEST_CASE_METHOD(shading::Probes, "Sampling and brute force integrate the same light, and the density of samples sums to one", "[gpu][shading][reflectance]") {
    constexpr std::uint32_t repeats = 1024;
    const auto all = items(std::array{0.5F, 1.0F}, std::array{0.4, 0.9});
    const auto views = all | std::views::transform(&Item::view) | std::ranges::to<std::vector>();
    const auto sampled = averaged(probe<std::array<float, 4>>("sampled_albedo_probe", all.size() * repeats, surfaces_of(all), views, std::array{repeats}), repeats);
    const auto uniform = averaged(probe<std::array<float, 4>>("uniform_albedo_probe", all.size() * repeats, surfaces_of(all), views, std::array{repeats}), repeats);
    std::ranges::for_each(std::views::zip(all, sampled, uniform), [](const auto& entry) static {
        const auto& [item, traced, brute] = entry;
        CAPTURE(item.finish.name, item.finish.surface.roughness, item.view.z);
        CHECK_THAT(brute[1], WithinAbs(traced[1], 0.04));
        CHECK_THAT(brute[3], WithinAbs(traced[3], 0.04));
    });
}

TEST_CASE_METHOD(shading::Probes, "Random stacks reflect the same light with view and lamp exchanged and never more than arrives", "[gpu][shading][reflectance]") {
    constexpr std::size_t count = 512;
    constexpr std::uint32_t repeats = 64;
    std::mt19937 engine{7};
    std::uniform_real_distribution<float> unit;
    const auto draw = [&] { return unit(engine); };
    const auto between = [&](float low, float high) { return low + (high - low) * draw(); };
    const auto surfaces = std::views::indices(count) | std::views::transform([&](std::size_t) {
        return white([&](metal_surface_properties& at) {
            at.base = {draw(), draw(), draw(), 1};
            at.conductor = {draw(), draw(), draw(), draw()};
            at.edge = {draw(), draw(), draw()};
            at.specular = {draw(), draw(), draw(), draw()};
            at.roughness = between(0.2F, 1);
            at.diffuse_roughness = draw();
            at.ior = between(1, 2.5F);
            at.anisotropy = {between(-0.6F, 0.6F), between(-0.6F, 0.6F)};
            at.haze = draw();
            at.haze_spread = draw();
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
        });
    }) | std::ranges::to<std::vector>();
    const auto headings = [&] { return std::views::indices(count) | std::views::transform([&](std::size_t) { return direction(double(between(0.1F, 1)), double(between(0, 6))); }) | std::ranges::to<std::vector>(); };
    const auto views = headings();
    const auto lights = headings();
    std::ranges::for_each(probe<std::array<float, 4>>("reciprocity_probe", count, surfaces, views, lights), [](const auto& pair) static {
        CHECK(pair[0] >= 0);
        CHECK_THAT(double(pair[0]), WithinRel(double(pair[1]), 2e-3));
        CHECK_THAT(double(pair[2]), WithinRel(double(pair[3]), 2e-3));
    });
    const auto albedo = averaged(probe<std::array<float, 4>>("sampled_albedo_probe", count * repeats, surfaces, views, std::array{repeats}), repeats);
    std::ranges::for_each(albedo, [](const auto& sum) static { CHECK(std::ranges::max(sum | std::views::take(3)) <= 1.05); });
}

TEST_CASE_METHOD(shading::Probes, "A conductor built from its measured index keeps that index and its exact reflectance", "[gpu][shading][reflectance]") {
    constexpr std::array measured{packed_float4{1.09F, 6.57F, 0, 0}, packed_float4{0.16F, 3.47F, 0, 0}, packed_float4{0.90F, 2.58F, 0, 0}, packed_float4{2.88F, 3.05F, 0, 0}, packed_float4{3.16F, 3.30F, 0, 0}};
    constexpr std::array cosines{1.0F, 0.7F, 0.4F, 1.0F / 7.0F};
    const auto pairs = std::views::cartesian_product(measured, cosines) | std::ranges::to<std::vector>();
    const auto indices = pairs | std::views::elements<0> | std::ranges::to<std::vector>();
    const auto angles = pairs | std::views::elements<1> | std::ranges::to<std::vector>();
    const auto result = probe<std::array<float, 4>>("conductor_probe", pairs.size(), indices, angles);
    std::ranges::for_each(std::views::zip(indices, angles, result), [](const auto& entry) static {
        const auto& [index, cosine, actual] = entry;
        CAPTURE(index.x, index.y, cosine);
        CHECK_THAT(double(actual[0]), WithinAbs(exact_reflectance({double(index.x), double(index.y)}, double(cosine)), 0.02));
        CHECK_THAT(double(actual[1]), WithinRel(double(index.x), 0.08));
        CHECK_THAT(double(actual[2]), WithinRel(double(index.y), 0.05));
    });
}

}
