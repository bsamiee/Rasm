#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/rain.hxx"
#include "materials/answers.hxx"
#include "materials/library.hxx"
#include "metal/compute_harness.hxx"

namespace material {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::checked;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mean(std::ranges::forward_range auto&& pixels) -> float {
    REQUIRE_FALSE(std::ranges::empty(pixels));
    const auto sum = std::ranges::fold_left(pixels, 0.0, [](double total, const auto& pixel) static { return total + double((pixel[0] + pixel[1] + pixel[2]) / 3); });
    return static_cast<float>(sum / static_cast<double>(std::ranges::distance(pixels)));
}

// --- [FIXTURES] ------------------------------------------------------------------------

struct Bench {
    static constexpr NSUInteger side = 48;
    static constexpr shading_light sun{.shape = shading_light_shape_distant, .center = {.x = 1, .z = 1}, .angular_radius = 0.02F, .radiance = {.x = 1, .y = 1, .z = 1}};

    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    test::material::Library library = checked(test::material::Library::open());

    auto lighting(material_light_sources rig = {.backdrop = {.sky = {.x = 1, .y = 1, .z = 1}, .ground = 1, .horizon_width = 0.1F, .softbox_width = 0.1F}}) const {
        rig.gain = {.x = 1, .y = 1, .z = 1};
        rig.size = 1;
        rig.side = 128;
        rig.filtered_side = 64;
        return checked(library.lighting(rig));
    }

    auto lighting(const shading_light& lamp) const { return lighting(material_light_sources{.lights = {.first = &lamp, .count = 1U}, .backdrop = {.horizon_width = 0.1F, .softbox_width = 0.1F}}); }

    auto rows(material_program& program, test::material::Region tile) const -> id<MTLTexture> {
        const auto target = checked(library.target_for(tile, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        checked(test::material::bake(program, tile, target));
        return target;
    }

    auto texture(NSUInteger width) const -> id<MTLTexture> {
        return checked(gpu.texture(MTLSizeMake(width, side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }

    auto lit(const material_shape& shape, const material_lighting& room, const material_shot& shot) const -> std::vector<std::array<float, 4>> {
        const auto gathered = texture(side);
        const auto standing = checked(library.scene(std::span{&shape, 1U}));
        const material_picture picture{.radiance = gathered};
        checked(test::material::accepted(test::material::answer(material_scene_render, standing.get(), &room, &shot, 1UZ, &picture, scheduling_pace_shared, nullptr)));
        return checked(gpu.read_texture<std::array<float, 4>>(gathered));
    }
};

auto changed(auto change) -> material_texel {
    material_texel texel{.surface = shading_surface_properties_dielectric};
    texel.surface.base = {1, 1, 1, 1};
    texel.surface.subsurface_radius = {0.02F, 0.02F, 0.02F, 0};
    change(texel.surface);
    return texel;
}

auto shape_of(material_form form, const material_surface& surface [[clang::lifetimebound]], float side) -> material_shape {
    return {.surfaces = &surface, .surface_count = 1, .form = form, .cells = 128, .size = {side, side}, .thickness = 0.1F * side, .rounding = 0.2F};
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

auto matte(const Bench& bench, const material_lighting& room, std::uint32_t samples = 256U, packed_float2 slope = {}) -> float {
    auto texel = changed([](auto& surface) static { surface.specular.w = 0; });
    texel.slope = texel.coat_slope = slope;
    const material_surface surface{.texel = texel};
    return mean(bench.lit(shape_of(material_form_plane, surface, 1), room, shot_from(simd_float3{0, 0, 1}, 0.01F, samples)));
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A body that absorbs nothing vanishes in uniform light, whatever it is made of", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting();
    constexpr auto substances = std::to_array<std::pair<std::string_view, void (*)(shading_surface_properties&)>>({
        {"diffuse", [](auto&) static {}},
        {"rough diffuse", [](auto& surface) static { surface.diffuse_roughness = 1; }},
        {"metal", [](auto& surface) static { surface.conductor.w = 1; }},
        {"rough metal",
            [](auto& surface) static {
                surface.conductor.w = 1;
                surface.roughness = 0.9F;
            }},
        {"scattering body", [](auto& surface) static { surface.subsurface.w = 1; }},
        {"clear glass",
            [](auto& surface) static {
                surface.transmission.w = 1;
                surface.roughness = 0.05F;
            }},
        {"coated", [](auto& surface) static { surface.coat.w = 1; }},
        {"half coated metal",
            [](auto& surface) static {
                surface.conductor.w = 1;
                surface.coat.w = 0.5F;
            }},
        {"dusted", [](auto& surface) static { surface.fuzz.w = 1; }},
        {"clear pane",
            [](auto& surface) static {
                surface.transmission.w = 1;
                surface.thin_wall = 1;
                surface.roughness = 0;
            }},
        {"mesh with holes", [](auto& surface) static { surface.opacity = 0.5F; }},
    });
    const auto shot = shot_from(simd_float3{1.1F, -1.7F, 1.2F}, 0.12F, 64);
    std::ranges::for_each(std::array{material_form_sphere, material_form_cube}, [&](material_form form) {
        std::ranges::for_each(substances, [&](const auto& substance) {
            const auto& [name, change] = substance;
            CAPTURE(form, name);
            const material_surface surface{.texel = changed(change)};
            const auto seen = bench.lit(shape_of(form, surface, 1), *room, shot);
            CHECK_THAT(mean(seen | std::views::filter([](const auto& pixel) static { return pixel[3] > 0.5F; })), WithinAbs(1.0, 0.02));
        });
    });
}

TEST_CASE("A slope that falls to the right turns its light side to a lamp on the right", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting(Bench::sun);
    const auto flat = matte(bench, *room, 16U);
    std::ranges::for_each(std::array{packed_float2{-0.3F, 0}, packed_float2{0.3F, 0}, packed_float2{0, 0.4F}}, [&](packed_float2 slope) {
        const auto expected = flat * (1 - slope.x) / std::sqrt(1 + slope.x * slope.x + slope.y * slope.y);
        CAPTURE(slope.x, slope.y);
        CHECK_THAT(matte(bench, *room, 16U, slope), WithinRel(expected, 0.02F));
    });
}

TEST_CASE("A softbox over a matte plane gives the light its size, distance and radiance state", "[gpu][materials][lighting]") {
    const Bench bench;
    constexpr float half = 0.5F;
    constexpr float distance = 1.25F;
    constexpr float radiance = 3;
    const shading_light softbox{
        .shape = shading_light_shape_rectangle, .center = {.z = distance}, .across = {.x = half}, .up = {.y = -half}, .radiance = {.x = radiance, .y = radiance, .z = radiance}
    };
    const auto room = bench.lighting(softbox);
    const float slope = half / std::hypot(half, distance);
    const float form = 4 * std::numbers::inv_pi_v<float> * slope * std::atan(slope);
    CHECK_THAT(matte(bench, *room), WithinRel(radiance * form, 0.02F));
}

TEST_CASE("A sun drawn into a panorama leaves it as a lamp, with the light it had or, where the file cut it off, the light of a clear sky", "[gpu][materials][lighting]") {
    static constexpr std::size_t height = 1024;
    static constexpr auto width = 2 * height;
    static constexpr float half_width = 0.00465F;
    static constexpr float flux = 5;
    const auto toward = simd_normalize(simd_float3{-0.5F, 0.5F, std::numbers::sqrt2_v<float> / 2});
    const Bench bench;
    const auto sky = [toward](float most) {
        return std::views::indices(width * height) | std::views::transform([most, toward](std::size_t texel) {
            const auto row = texel / width;
            const float turn = 2 * std::numbers::pi_v<float> * (0.5F - ((static_cast<float>(texel % width) + 0.5F) / static_cast<float>(width)));
            const float rise = std::numbers::pi_v<float> * (0.5F - ((static_cast<float>(row) + 0.5F) / static_cast<float>(height)));
            const simd_float3 seen{std::cos(rise) * std::cos(turn), std::cos(rise) * std::sin(turn), std::sin(rise)};
            const float off = std::acos(std::min(simd_dot(seen, toward), 1.0F)) / half_width;
            const float light = float(rise > 0) + (flux * std::numbers::inv_pi_v<float> / (half_width * half_width) * std::exp(-off * off));
            const float clipped = std::min(light, most);
            return std::array{clipped, clipped, clipped, 1.0F};
        }) | std::ranges::to<std::vector>();
    };
    const auto lit = [&](float most, float sun) {
        const auto pixels = sky(most);
        const auto panorama = checked(bench.gpu.texture(MTLSizeMake(width, height, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{pixels})));
        const auto room = bench.lighting(material_light_sources{.panorama = panorama, .sun = sun});
        shading_light lamp{};
        const auto environment = material_lighting_environment_read(room.get(), nullptr, nullptr, &lamp);
        CAPTURE(environment.gain.x, environment.gain.y, environment.gain.z);
        const auto seen = matte(bench, *room);
        const float spread = std::numbers::pi_v<float> * std::sin(lamp.angular_radius) * std::sin(lamp.angular_radius);
        CHECK(simd_dot(simd_float3{lamp.center.x, lamp.center.y, lamp.center.z}, toward) > std::cos(0.002F));
        return std::array{lamp.radiance.y * spread, seen};
    };
    const auto whole = lit(std::numeric_limits<float>::infinity(), 1);
    CHECK_THAT(whole[0], WithinRel(flux, 0.05F));
    CHECK_THAT(whole[1], WithinRel(1 + (flux * toward.z * std::numbers::inv_pi_v<float>), 0.03F));
    static constexpr float aeronet_sun_over_sky = 7.68F;
    CHECK_THAT(lit(60, 0)[0], WithinRel(std::numbers::pi_v<float> * aeronet_sun_over_sky, 0.05F));
}

TEST_CASE("A grain bed beside a solid lets no light through at any share", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting();
    const auto black = changed([](auto& surface) {
        surface.subsurface = {0, 0, 0, 1};
        surface.specular = {};
    });
    constexpr test::material::Region tile{.texel = 0.002F, .width = 256, .row_mask = material_stored_rows(material_property_thickness)};
    const auto light = [&](id<MTLTexture> rows) {
        const material_surface surface{.texel = black, .rows = rows, .row_mask = tile.row_mask};
        const material_shape shape{.surfaces = &surface, .surface_count = 1, .form = material_form_plane, .cells = 1, .size = {1, 1}};
        auto shot = shot_from(simd_float3{0, 0, 1}, 0.25F, 1);
        shot.sampling.method = material_method_shaded;
        shot.centered = 1;
        const auto pixels = bench.lit(shape, *room, shot);
        return std::ranges::max(pixels | std::views::transform([](const auto& pixel) static { return pixel[0]; }));
    };
    const auto across = [&](float thickness) {
        const std::array values{packed_float4{0, 0, 0.001F, 0}, packed_float4{0, 0, thickness, 0}};
        return light(checked(bench.gpu.texture(MTLSizeMake(2, 1, 1), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{values}), {.slices = 1U})));
    };
    REQUIRE(across(0.001F) > 0.5F);
    CHECK_THAT(across(0), WithinAbs(0, 1e-7));
    const auto program = checked(bench.library.program("material_units/random_rubble+material_rock/sandstone+material_pointing/rubble_lime"));
    CHECK_THAT(light(bench.rows(*program, tile)), WithinAbs(0, 1e-7));
}

TEST_CASE("Light entering dark stone crosses the relief before it comes out again", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting();
    constexpr float rise = 0.06F;
    const auto heights = std::views::indices(Bench::side * Bench::side) | std::views::transform([](NSUInteger index) static {
        const auto across = (static_cast<float>(index % Bench::side) + 0.5F) / static_cast<float>(Bench::side);
        return std::array{rise * (across - 0.5F), rise, 0.0F, 0.0F};
    }) | std::ranges::to<std::vector>();
    const auto rows = checked(bench.gpu.texture(MTLSizeMake(Bench::side, Bench::side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{heights}), {.slices = 1U}));
    const auto stone = changed([](auto& surface) {
        surface.subsurface = {0.06F, 0.06F, 0.06F, 1};
        surface.subsurface_radius = {0.0003F, 0.0003F, 0.0003F, 0};
        surface.specular.w = 0;
    });
    const material_surface surface{.texel = stone, .rows = rows, .row_mask = material_stored_rows(material_property_coat_height)};
    const auto shape = shape_of(material_form_plane, surface, 1);
    const auto light = [&](material_method method) {
        auto shot = shot_from(simd_float3{0, 0, 2}, 0.02F, 16);
        shot.view.camera.lens.kind = shading_camera_projection_rectilinear;
        shot.sampling.method = method;
        return mean(bench.lit(shape, *room, shot));
    };
    const float shaded = light(material_method_shaded);
    REQUIRE(shaded > 0);
    CHECK_THAT(light(material_method_traced), WithinRel(shaded, 0.5F));
}

TEST_CASE("Rain on brick keeps the same light deposits across the finest flowing level", "[gpu][materials][lighting]") {
    const auto library = checked(test::material::Library::open());
    const auto program = checked(library.compile(pointed_wall));
    rain_on_brick([&](std::uint32_t side, float pitch) {
        constexpr auto mask = material_stored_rows(material_property_worn, material_property_loose, material_property_deposit, material_property_moisture);
        const auto baked = checked(library.bake(*program, {.texel = pitch, .width = side, .row_mask = mask}));
        return std::views::indices(side * side) | std::views::transform([&](std::uint32_t index) {
            const auto read = [&](material_property property) { return baked.at(property, index); };
            return packed_float4{read(material_property_worn), read(material_property_loose), read(material_property_deposit), read(material_property_moisture)};
        }) | std::ranges::to<std::vector>();
    });
}

TEST_CASE("Frost leaves the same clay pattern in a camera view and in a whole tile bake", "[gpu][materials][lighting]") {
    const auto design = GENERATE("material_fired_clay/weathered_clamp+material_frost_damage/soft_brick", "material_fired_clay/weathered_clamp+failed_gutter");
    CAPTURE(design);
    const Bench bench;
    const auto program = checked(bench.library.program(design));
    constexpr test::material::Region tile{.texel = 1.0F / 128, .width = 64};
    constexpr float width = tile.width * tile.texel;
    constexpr float flat = 0;
    const auto rows = bench.rows(*program, tile);
    const auto room = bench.lighting(Bench::sun);
    auto shot = shot_from(simd_float3{0, 0, 1}, 0.5F * Bench::side * tile.texel, 1);
    shot.sampling.method = material_method_shaded;
    shot.centered = 1;
    const auto lit = [&](const material_surface& surface) { return bench.lit(shape_of(material_form_plane, surface, width), *room, shot); };
    const auto baked = lit({.rows = rows, .row_mask = tile.row_mask, .depth = &flat});
    const auto seen = lit({.program = program.get(), .texels = tile.width, .depth = &flat});
    const auto red = [](const auto& pixel) static { return double{pixel[0]}; };
    const auto sum = [&](auto term) { return std::ranges::fold_left(std::views::indices(baked.size()) | std::views::transform(term), 0.0, std::plus{}); };
    const double mean_red = sum([&](std::size_t at) { return red(baked[at]); }) / static_cast<double>(baked.size());
    const double contrast = sum([&](std::size_t at) { return std::abs(red(baked[at]) - mean_red); });
    const double difference = sum([&](std::size_t at) { return std::abs(red(baked[at]) - red(seen[at])); });
    REQUIRE(contrast > 0.01 * mean_red * static_cast<double>(baked.size()));
    CHECK(difference < 0.5 * contrast);
}

TEST_CASE("Every view shows a formed material, traced or shaded, and a picture its shots cannot share is refused", "[gpu][materials][lighting]") {
    const std::array views{material_view_face, material_view_grazing, material_view_close, material_view_corner};
    const auto method = GENERATE(material_method_traced, material_method_shaded);
    CAPTURE(method);
    const Bench bench;
    auto stages = bench.library.stages();
    const auto& stage = stages.front();
    REQUIRE(stage.preset_count > 0);
    const auto program = checked(bench.library.program(std::format("{}/{}", stage.name, stage.presets[0].name)));
    const material_surface surface{.program = program.get(), .texels = 256};
    const material_shape shape{.surfaces = &surface, .surface_count = 1, .cells = 128};
    const auto scene = checked(bench.library.scene(std::span{&shape, 1U}));
    const auto shots = views | std::views::transform([&](const material_view& view) {
        auto shot = material_scene_shot_read(scene.get(), view, 1);
        shot.sampling.method = method;
        shot.sampling.samples = 8;
        return shot;
    }) | std::ranges::to<std::vector>();
    const auto render = [&](id<MTLTexture> radiance) {
        const material_picture picture{.radiance = radiance};
        return test::material::answer(material_scene_render, scene.get(), nullptr, shots.data(), shots.size(), &picture, scheduling_pace_shared, nullptr);
    };
    const auto picture = bench.texture(views.size() * Bench::side);
    checked(test::material::accepted(render(picture)));
    const auto seen = checked(bench.gpu.read_texture<std::array<float, 4>>(picture));
    CHECK(std::ranges::all_of(seen | std::views::join, [](float value) static { return std::isfinite(value); }));
    std::ranges::for_each(std::views::indices(views.size()), [&](std::size_t view) {
        CAPTURE(view);
        constexpr auto area = Bench::side * Bench::side;
        const auto covered =
            std::ranges::count_if(std::views::indices(area), [&](std::size_t at) { return seen[(at / Bench::side * views.size() + view) * Bench::side + at % Bench::side][3] > 0.5F; });
        CHECK(covered > std::ptrdiff_t{area / 8});
    });
    CHECK(render(bench.texture(views.size() * Bench::side + 1U)).status == scheduling_status_invalid);
}

}

}
