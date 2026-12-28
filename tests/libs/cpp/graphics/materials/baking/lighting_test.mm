#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "materials/library.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/materials/interface.h"
}

namespace material {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::checked;

// --- [TYPES] ---------------------------------------------------------------------------

struct Substance {
    std::string_view name;
    material_texel texel;
};

// --- [FIXTURES] ------------------------------------------------------------------------

template <typename Made, auto Destroy>
auto made(auto create) -> std::unique_ptr<Made, std::constant_wrapper<Destroy>> {
    Made* value = nullptr;
    const auto [status, message] = test::material::answer([&](const material_error** error) { return create(&value, error); });
    INFO(message);
    REQUIRE(status == material_status_done);
    return std::unique_ptr<Made, std::constant_wrapper<Destroy>>{value};
}

struct Bench {
    static constexpr NSUInteger side = 48;

    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    test::material::Library library = checked(test::material::Library::open());

    auto lighting(material_light_rig rig) const -> std::unique_ptr<material_lighting, std::constant_wrapper<material_lighting_destroy>> {
        rig.gain = {.x = 1, .y = 1, .z = 1};
        rig.size = 1;
        rig.side = 128;
        rig.filtered_side = 64;
        return made<material_lighting, material_lighting_destroy>([&](auto value, auto error) { return material_lighting_create(&library.handle(), &rig, value, error); });
    }

    auto scene(std::span<const material_shape> shapes) const -> std::unique_ptr<material_scene, std::constant_wrapper<material_scene_destroy>> {
        return made<material_scene, material_scene_destroy>([&](auto value, auto error) { return material_scene_create(&library.handle(), shapes.data(), shapes.size(), nullptr, value, error); });
    }

    auto texture(NSUInteger width) const -> id<MTLTexture> {
        return checked(gpu.texture(MTLSizeMake(width, side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }

    auto lit(const material_shape& shape, const material_lighting& room, const material_shot& shot) const -> std::vector<std::array<float, 4>> {
        const auto gathered = texture(side);
        const auto standing = scene(std::span{&shape, 1U});
        const material_picture picture{.radiance = (__bridge void*)gathered};
        const auto given =
            test::material::answer([&](const material_error** error) { return material_scene_render(standing.get(), &room, &shot, 1U, &picture, scheduling_pace_shared, nullptr, error); });
        INFO(given.message);
        REQUIRE(given.status == material_status_done);
        return checked(gpu.read_texture<std::array<float, 4>>(gathered));
    }
};

auto neutral() -> material_texel {
    material_texel texel{};
    texel.surface = metal_surface_properties_dielectric;
    texel.surface.base = {1, 1, 1, 1};
    texel.surface.subsurface_radius = {0.02F, 0.02F, 0.02F, 0};
    return texel;
}

auto changed(auto change) -> material_texel {
    auto texel = neutral();
    change(texel.surface);
    return texel;
}

auto shot_from(simd_float3 eye, float reach, std::uint32_t samples) -> material_shot {
    const auto back = simd_normalize(eye);
    const auto guide = std::abs(back.z) < 0.99F ? simd_float3{0, 0, 1} : simd_float3{0, 1, 0};
    const auto right = simd_normalize(simd_cross(guide, back));
    const auto row = [](simd_float3 axis, float weight) static { return packed_float4{axis.x, axis.y, axis.z, weight}; };
    material_shot shot{.sampling = material_sampling_quick};
    shot.view.camera = {
        .view_to_world = {.rows = {row(right, 0), row(simd_cross(back, right), 0), row(back, 0), row(eye, 1)}}, .lens = {.kind = shading_camera_projection_orthographic, .size = {2 * reach, 2 * reach}}
    };
    shot.sampling.samples = samples;
    shot.sampling.bounces = 24;
    shot.sampling.seed = 3;
    shot.sampling.brightest = std::numeric_limits<float>::infinity();
    return shot;
}

auto surface_of(const material_texel& texel) -> material_surface { return {.texel = texel}; }

auto shape_of(material_form form, const material_surface& surface [[clang::lifetimebound]], float side) -> material_shape {
    return {.surfaces = &surface, .surface_count = 1, .form = form, .cells = 128, .size = {side, side}, .thickness = 0.1F * side, .rounding = 0.2F};
}

auto mean_where(std::span<const std::array<float, 4>> pixels, auto chosen) -> float {
    const auto values = pixels | std::views::filter(chosen) | std::views::transform([](const std::array<float, 4>& pixel) static {
        return double((pixel[0] + pixel[1] + pixel[2]) / 3);
    }) | std::ranges::to<std::vector>();
    REQUIRE_FALSE(values.empty());
    return static_cast<float>(std::ranges::fold_left(values, 0.0, std::plus{}) / static_cast<double>(values.size()));
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A body that absorbs nothing vanishes in uniform light, whatever it is made of", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting(
        {.backdrop = {.sky = {.x = 1, .y = 1, .z = 1}, .ground = 1, .horizon = {}, .horizon_height = 0, .softbox = {}, .softbox_side = 0, .horizon_width = 0.1F, .softbox_width = 0.1F}});
    const std::array substances{
        Substance{.name = "diffuse", .texel = neutral()},
        Substance{.name = "rough diffuse", .texel = changed([](auto& surface) { surface.diffuse_roughness = 1; })},
        Substance{.name = "metal", .texel = changed([](auto& surface) { surface.conductor.w = 1; })},
        Substance{.name = "rough metal", .texel = changed([](auto& surface) {
                      surface.conductor.w = 1;
                      surface.roughness = 0.9F;
                  })},
        Substance{.name = "scattering body", .texel = changed([](auto& surface) { surface.subsurface.w = 1; })},
        Substance{.name = "clear glass", .texel = changed([](auto& surface) {
                      surface.transmission.w = 1;
                      surface.roughness = 0.05F;
                  })},
        Substance{.name = "coated", .texel = changed([](auto& surface) { surface.coat.w = 1; })},
        Substance{.name = "half coated metal", .texel = changed([](auto& surface) {
                      surface.conductor.w = 1;
                      surface.coat.w = 0.5F;
                  })},
        Substance{.name = "dusted", .texel = changed([](auto& surface) { surface.fuzz.w = 1; })},
        Substance{.name = "clear pane", .texel = changed([](auto& surface) {
                      surface.transmission.w = 1;
                      surface.thin_wall = 1;
                      surface.roughness = 0;
                  })},
        Substance{.name = "mesh with holes", .texel = changed([](auto& surface) { surface.opacity = 0.5F; })},
    };
    std::ranges::for_each(std::array{material_form_sphere, material_form_cube}, [&](material_form form) {
        std::ranges::for_each(substances, [&](const Substance& substance) {
            CAPTURE(form, substance.name);
            const auto surface = surface_of(substance.texel);
            const auto seen = bench.lit(shape_of(form, surface, 1), *room, shot_from(simd_float3{1.1F, -1.7F, 1.2F}, 0.12F, 64));
            CHECK_THAT(mean_where(seen, [](const std::array<float, 4>& pixel) static { return pixel[3] > 0.5F; }), WithinAbs(1.0, 0.02));
        });
    });
}

TEST_CASE("A slope that falls to the right turns its light side to a lamp on the right", "[gpu][materials][lighting]") {
    const Bench bench;
    const metal_light lamp{.shape = metal_light_shape_distant, .center = {.x = 1, .y = 0, .z = 1}, .angular_radius = 0.02F, .radiance = {.x = 1, .y = 1, .z = 1}};
    const auto room = bench.lighting({.lights = {.first = &lamp, .count = 1U}, .backdrop = {.horizon_width = 0.1F, .softbox_width = 0.1F}});
    const auto lit = [&](float across, float down) {
        auto texel = changed([](auto& surface) { surface.specular.w = 0; });
        texel.slope = texel.coat_slope = packed_float2{across, down};
        const auto surface = surface_of(texel);
        return mean_where(bench.lit(shape_of(material_form_plane, surface, 1), *room, shot_from(simd_float3{0, 0, 1}, 0.01F, 16)), [](const std::array<float, 4>&) static { return true; });
    };
    const auto expected = [flat = lit(0, 0)](float across, float down) { return flat * (1 - across) / std::sqrt(1 + (across * across) + (down * down)); };
    CHECK_THAT(lit(-0.3F, 0), WithinRel(expected(-0.3F, 0), 0.02F));
    CHECK_THAT(lit(0.3F, 0), WithinRel(expected(0.3F, 0), 0.02F));
    CHECK_THAT(lit(0, 0.4F), WithinRel(expected(0, 0.4F), 0.02F));
}

TEST_CASE("A softbox over a matte plane gives the light its size, distance and radiance state", "[gpu][materials][lighting]") {
    const Bench bench;
    constexpr float half = 0.5F;
    constexpr float distance = 1.25F;
    constexpr float radiance = 3;
    const metal_light softbox{
        .shape = metal_light_shape_rectangle,
        .center = {.x = 0, .y = 0, .z = distance},
        .across = {.x = half, .y = 0, .z = 0},
        .up = {.x = 0, .y = -half, .z = 0},
        .radiance = {.x = radiance, .y = radiance, .z = radiance}
    };
    const auto room = bench.lighting({.lights = {.first = &softbox, .count = 1U}, .backdrop = {.horizon_width = 0.1F, .softbox_width = 0.1F}});
    const auto matte = surface_of(changed([](auto& surface) { surface.specular.w = 0; }));
    const auto seen = bench.lit(shape_of(material_form_plane, matte, 1), *room, shot_from(simd_float3{0, 0, 1}, 0.01F, 256));
    const float slope = half / std::hypot(half, distance);
    const float form = 4 * std::numbers::inv_pi_v<float> * slope * std::atan(slope);
    CHECK_THAT(mean_where(seen, [](const std::array<float, 4>&) static { return true; }), WithinRel(radiance * form, 0.02F));
}

TEST_CASE("A sun drawn into a panorama leaves it as a lamp, with the light it had or, where the file cut it off, the light of a clear sky", "[gpu][materials][lighting]") {
    static constexpr std::size_t height = 1024;
    static constexpr float half_width = 0.00465F;
    static constexpr float flux = 5;
    static const simd_float3 toward = simd_normalize(simd_float3{-0.5F, 0.5F, std::numbers::sqrt2_v<float> / 2});
    const Bench bench;
    const auto sky = [](float most) {
        return std::views::indices(2 * height * height) | std::views::transform([most](std::size_t texel) static {
            const float turn = 2 * std::numbers::pi_v<float> * (0.5F - ((static_cast<float>(texel % (2 * height)) + 0.5F) / static_cast<float>(2 * height)));
            const float rise = std::numbers::pi_v<float> * (0.5F - ((static_cast<float>(texel / (2 * height)) + 0.5F) / static_cast<float>(height)));
            const simd_float3 seen{std::cos(rise) * std::cos(turn), std::cos(rise) * std::sin(turn), std::sin(rise)};
            const float off = std::acos(std::min(simd_dot(seen, toward), 1.0F)) / half_width;
            const float light = float(rise > 0) + (flux * std::numbers::inv_pi_v<float> / (half_width * half_width) * std::exp(-off * off));
            return std::array{std::min(light, most), std::min(light, most), std::min(light, most), 1.0F};
        }) | std::ranges::to<std::vector>();
    };
    const auto lit = [&](float most, float sun) {
        const auto pixels = sky(most);
        const auto panorama = checked(bench.gpu.texture(MTLSizeMake(2 * height, height, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{pixels})));
        const auto room = bench.lighting({.panorama = (__bridge void*)panorama, .sun = sun});
        const auto lamp = material_lighting_sun_read(room.get());
        const auto matte = surface_of(changed([](auto& surface) { surface.specular.w = 0; }));
        const auto seen = bench.lit(shape_of(material_form_plane, matte, 1), *room, shot_from(simd_float3{0, 0, 1}, 0.01F, 256));
        const float spread = std::numbers::pi_v<float> * std::sin(lamp.angular_radius) * std::sin(lamp.angular_radius);
        CHECK(simd_dot(simd_float3{lamp.center.x, lamp.center.y, lamp.center.z}, toward) > std::cos(0.002F));
        return std::array{lamp.radiance.y * spread, mean_where(seen, [](const std::array<float, 4>&) static { return true; })};
    };
    const auto whole = lit(std::numeric_limits<float>::infinity(), 1);
    CHECK_THAT(whole[0], WithinRel(flux, 0.05F));
    CHECK_THAT(whole[1], WithinRel(1 + (flux * toward.z * std::numbers::inv_pi_v<float>), 0.03F));
    CHECK_THAT(lit(60, 0)[0], WithinRel(6.85F * std::numbers::pi_v<float>, 0.05F));
}

TEST_CASE("Every method shows a formed material from every side, and refuses a picture its shots cannot share", "[gpu][materials][lighting]") {
    const std::array views{material_view_face, material_view_grazing, material_view_close, material_view_corner};
    const Bench bench;
    const auto& stage = bench.library.stages().front();
    REQUIRE(stage.preset_count > 0);
    const auto program = checked(bench.library.program(std::array{test::material::node_of(stage, stage.presets[0])}));
    const material_surface surface{.program = program.get(), .texels = 256};
    const material_shape shape{.surfaces = &surface, .surface_count = 1, .cells = 128};
    const auto scene = bench.scene(std::span{&shape, 1U});
    const auto render = [&](material_method method, id<MTLTexture> radiance) {
        const auto shots = views | std::views::transform([&](const material_view& view) {
            auto shot = material_scene_shot_read(scene.get(), view, 1);
            shot.sampling.method = method;
            shot.sampling.samples = 8;
            return shot;
        }) | std::ranges::to<std::vector>();
        const material_picture picture{.radiance = (__bridge void*)radiance};
        return test::material::answer(
            [&](const material_error** error) { return material_scene_render(scene.get(), nullptr, shots.data(), shots.size(), &picture, scheduling_pace_shared, nullptr, error); });
    };
    std::ranges::for_each(std::array{material_method_shaded, material_method_traced, material_method_denoised}, [&](material_method method) {
        CAPTURE(method);
        const auto picture = bench.texture(views.size() * Bench::side);
        const auto [status, message] = render(method, picture);
        INFO(message);
        REQUIRE(status == (method == material_method_shaded || material_method_supports(&bench.library.handle(), method) ? material_status_done : material_status_unsupported));
        const auto seen = checked(bench.gpu.read_texture<std::array<float, 4>>(picture));
        CHECK(std::ranges::all_of(seen | std::views::join, [](float value) static { return std::isfinite(value); }));
        CHECK(material_scene_samples_read(scene.get(), (__bridge void*)picture) == (status == material_status_done ? 8U : 0U));
        std::ranges::for_each(std::views::indices(status == material_status_done ? views.size() : 0U), [&](std::size_t view) {
            CAPTURE(view);
            const auto covered = std::ranges::count_if(std::views::indices(seen.size()), [&](std::size_t at) {
                const auto& pixel = seen[at];
                return at % (views.size() * Bench::side) / Bench::side == view && pixel[0] + pixel[1] + pixel[2] > 0;
            });
            CHECK(covered > std::ptrdiff_t{Bench::side * Bench::side / 8});
        });
        CHECK(render(method, bench.texture(views.size() * Bench::side + 1U)).status == material_status_invalid);
    });
}

}

}
