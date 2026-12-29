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
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/materials/interface.h"
#include "graphics/materials/rain.hxx"
#include "materials/library.hxx"
#include "metal/compute_harness.hxx"

namespace material {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::material::made;
using test::metal::checked;

// --- [TYPES] ---------------------------------------------------------------------------

struct Substance {
    std::string_view name;
    material_texel texel;
};

// --- [FIXTURES] ------------------------------------------------------------------------

struct Bench {
    static constexpr NSUInteger side = 48;

    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    test::material::Library library = checked(test::material::Library::open());

    auto lighting(material_light_sources rig) const {
        rig.gain = {.x = 1, .y = 1, .z = 1};
        rig.size = 1;
        rig.side = 128;
        rig.filtered_side = 64;
        return checked(made<material_lighting, material_lighting_destroy>([&](auto into, auto error) { return material_lighting_create(&library.handle(), &rig, into, error); }));
    }

    auto scene(std::span<const material_shape> shapes) const {
        return checked(
            made<material_scene, material_scene_destroy>([&](auto into, auto error) { return material_scene_create(&library.handle(), shapes.data(), shapes.size(), nullptr, into, error); }));
    }

    auto texture(NSUInteger width) const -> id<MTLTexture> {
        return checked(gpu.texture(MTLSizeMake(width, side, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
    }

    auto lit(const material_shape& shape, const material_lighting& room, const material_shot& shot) const -> std::vector<std::array<float, 4>> {
        const auto gathered = texture(side);
        const auto standing = scene(std::span{&shape, 1U});
        const material_picture picture{.radiance = gathered};
        checked(
            test::material::accepted(test::material::answer([&](void** error) { return material_scene_render(standing.get(), &room, &shot, 1U, &picture, scheduling_pace_shared, nullptr, error); })));
        return checked(gpu.read_texture<std::array<float, 4>>(gathered));
    }
};

auto neutral() -> material_texel {
    material_texel texel{};
    texel.surface = shading_surface_properties_dielectric;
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
    const shading_light lamp{.shape = shading_light_shape_distant, .center = {.x = 1, .y = 0, .z = 1}, .angular_radius = 0.02F, .radiance = {.x = 1, .y = 1, .z = 1}};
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
    const shading_light softbox{
        .shape = shading_light_shape_rectangle,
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
    const auto toward = simd_normalize(simd_float3{-0.5F, 0.5F, std::numbers::sqrt2_v<float> / 2});
    const Bench bench;
    const auto sky = [toward](float most) {
        return std::views::indices(2 * height * height) | std::views::transform([most, toward](std::size_t texel) {
            const float turn = 2 * std::numbers::pi_v<float> * (0.5F - ((static_cast<float>(texel % (2 * height)) + 0.5F) / static_cast<float>(2 * height)));
            const auto row = texel / (2 * height);
            const float rise = std::numbers::pi_v<float> * (0.5F - ((static_cast<float>(row) + 0.5F) / static_cast<float>(height)));
            const simd_float3 seen{std::cos(rise) * std::cos(turn), std::cos(rise) * std::sin(turn), std::sin(rise)};
            const float off = std::acos(std::min(simd_dot(seen, toward), 1.0F)) / half_width;
            const float light = float(rise > 0) + (flux * std::numbers::inv_pi_v<float> / (half_width * half_width) * std::exp(-off * off));
            return std::array{std::min(light, most), std::min(light, most), std::min(light, most), 1.0F};
        }) | std::ranges::to<std::vector>();
    };
    const auto lit = [&](float most, float sun) {
        const auto pixels = sky(most);
        const auto panorama = checked(bench.gpu.texture(MTLSizeMake(2 * height, height, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{pixels})));
        const auto room = bench.lighting({.panorama = panorama, .sun = sun});
        shading_light lamp{};
        const auto environment = material_lighting_environment_read(room.get(), nullptr, nullptr, &lamp);
        CAPTURE(environment.gain.x, environment.gain.y, environment.gain.z);
        const auto matte = surface_of(changed([](auto& surface) { surface.specular.w = 0; }));
        const auto seen = bench.lit(shape_of(material_form_plane, matte, 1), *room, shot_from(simd_float3{0, 0, 1}, 0.01F, 256));
        const float spread = std::numbers::pi_v<float> * std::sin(lamp.angular_radius) * std::sin(lamp.angular_radius);
        CHECK(simd_dot(simd_float3{lamp.center.x, lamp.center.y, lamp.center.z}, toward) > std::cos(0.002F));
        return std::array{lamp.radiance.y * spread, mean_where(seen, [](const std::array<float, 4>&) static { return true; })};
    };
    const auto whole = lit(std::numeric_limits<float>::infinity(), 1);
    CHECK_THAT(whole[0], WithinRel(flux, 0.05F));
    CHECK_THAT(whole[1], WithinRel(1 + (flux * toward.z * std::numbers::inv_pi_v<float>), 0.03F));
    static constexpr float aeronet_sun_over_sky = 7.68F;
    CHECK_THAT(lit(60, 0)[0], WithinRel(std::numbers::pi_v<float> * aeronet_sun_over_sky, 0.05F));
}

TEST_CASE("A grain bed beside a solid lets no light through at any share", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting({.backdrop = {.sky = {.x = 1, .y = 1, .z = 1}, .ground = 1, .horizon_width = 0.1F, .softbox_width = 0.1F}});
    const auto black = changed([](auto& surface) {
        surface.subsurface = {0, 0, 0, 1};
        surface.specular = {};
    });
    constexpr test::material::Region tile{.texel = 0.002F, .width = 256, .height = 256, .row_mask = material_stored_rows(material_property_thickness)};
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
    const auto program = checked(bench.library.program(checked(bench.library.chain("material_units/random_rubble+material_rock/sandstone+material_pointing/rubble_lime"))));
    const auto bed = checked(bench.gpu.texture(MTLSizeMake(tile.width, tile.height, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, {}, {.slices = 1U}));
    checked(test::material::bake(*program, tile, bed));
    CHECK_THAT(light(bed), WithinAbs(0, 1e-7));
}

TEST_CASE("Light entering dark stone crosses the relief before it comes out again", "[gpu][materials][lighting]") {
    const Bench bench;
    const auto room = bench.lighting({.backdrop = {.sky = {.x = 1, .y = 1, .z = 1}, .ground = 1, .horizon_width = 0.1F, .softbox_width = 0.1F}});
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
        return mean_where(bench.lit(shape, *room, shot), [](const auto&) static { return true; });
    };
    const float shaded = light(material_method_shaded);
    REQUIRE(shaded > 0);
    CHECK_THAT(light(material_method_traced), WithinRel(shaded, 0.5F));
}

TEST_CASE("Rain on brick keeps the same light deposits across the finest flowing level", "[gpu][materials][lighting]") {
    const auto library = checked(test::material::Library::open());
    const auto design =
        checked(made<material_design, material_design_destroy>([&](auto into, auto error) { return material_design_read(&library.handle(), pointed_wall.data(), pointed_wall.size(), into, error); }));
    const auto program = checked(made<material_program, material_program_destroy>([&](auto into, auto error) { return material_design_compile(design.get(), nullptr, 0U, nullptr, into, error); }));
    rain_on_brick([&](std::uint32_t side, float pitch) {
        constexpr auto mask = material_stored_rows(material_property_worn, material_property_loose, material_property_deposit, material_property_moisture);
        const auto baked = checked(test::material::bake(*program, {.texel = pitch, .width = side, .height = side, .row_mask = mask}));
        return std::views::indices(side * side) | std::views::transform([&](std::uint32_t index) {
            const auto read = [&](material_property property) { return baked.at(property, index % side, index / side); };
            return packed_float4{read(material_property_worn), read(material_property_loose), read(material_property_deposit), read(material_property_moisture)};
        }) | std::ranges::to<std::vector>();
    });
}

TEST_CASE("Frost leaves the same clay pattern in a camera view and in a whole tile bake", "[gpu][materials][lighting]") {
    const auto design = GENERATE("material_fired_clay/weathered_clamp+material_frost_damage/soft_brick", "material_fired_clay/weathered_clamp+failed_gutter");
    CAPTURE(design);
    const Bench bench;
    const auto program = checked(bench.library.program(checked(bench.library.chain(design))));
    constexpr test::material::Region tile{.texel = 1.0F / 128, .width = 64, .height = 64};
    constexpr float width = tile.width * tile.texel;
    constexpr float flat = 0;
    const auto rows =
        checked(bench.gpu.texture(MTLSizeMake(tile.width, tile.height, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, {}, {.slices = material_texel_rows}));
    checked(test::material::bake(*program, tile, rows));
    const shading_light sun{.shape = shading_light_shape_distant, .center = {.x = 1, .y = 0, .z = 1}, .angular_radius = 0.02F, .radiance = {.x = 1, .y = 1, .z = 1}};
    const auto room = bench.lighting({.lights = {.first = &sun, .count = 1U}, .backdrop = {.horizon_width = 0.1F, .softbox_width = 0.1F}});
    auto shot = shot_from(simd_float3{0, 0, 1}, 0.5F * Bench::side * tile.texel, 1);
    shot.sampling.method = material_method_shaded;
    shot.centered = 1;
    const auto lit = [&](const material_surface& surface) { return bench.lit(shape_of(material_form_plane, surface, width), *room, shot); };
    const auto baked = lit({.rows = rows, .row_mask = tile.row_mask, .depth = &flat});
    const auto seen = lit({.program = program.get(), .texels = tile.width, .depth = &flat});
    const auto red = [](const auto& pixel) static { return double{pixel[0]}; };
    const auto sum = [&](auto term) { return std::ranges::fold_left(std::views::indices(baked.size()) | std::views::transform(term), 0.0, std::plus{}); };
    const double mean = sum([&](std::size_t at) { return red(baked[at]); }) / static_cast<double>(baked.size());
    const double contrast = sum([&](std::size_t at) { return std::abs(red(baked[at]) - mean); });
    const double difference = sum([&](std::size_t at) { return std::abs(red(baked[at]) - red(seen[at])); });
    REQUIRE(contrast > 0.01 * mean * static_cast<double>(baked.size()));
    CHECK(difference < 0.5 * contrast);
}

TEST_CASE("Every view shows a formed material, traced or shaded, and a picture its shots cannot share is refused", "[gpu][materials][lighting]") {
    const std::array views{material_view_face, material_view_grazing, material_view_close, material_view_corner};
    const auto method = GENERATE(material_method_traced, material_method_shaded);
    CAPTURE(method);
    const Bench bench;
    const auto& stage = bench.library.stages().front();
    REQUIRE(stage.preset_count > 0);
    const auto program = checked(bench.library.program(std::array{test::material::node_of(stage, stage.presets[0])}));
    const material_surface surface{.program = program.get(), .texels = 256};
    const material_shape shape{.surfaces = &surface, .surface_count = 1, .cells = 128};
    const auto scene = bench.scene(std::span{&shape, 1U});
    const auto render = [&](id<MTLTexture> radiance) {
        const auto shots = views | std::views::transform([&](const material_view& view) {
            auto shot = material_scene_shot_read(scene.get(), view, 1);
            shot.sampling.method = method;
            shot.sampling.samples = 8;
            return shot;
        }) | std::ranges::to<std::vector>();
        const material_picture picture{.radiance = radiance};
        return test::material::answer([&](void** error) { return material_scene_render(scene.get(), nullptr, shots.data(), shots.size(), &picture, scheduling_pace_shared, nullptr, error); });
    };
    const auto picture = bench.texture(views.size() * Bench::side);
    checked(test::material::accepted(render(picture)));
    const auto seen = checked(bench.gpu.read_texture<std::array<float, 4>>(picture));
    CHECK(std::ranges::all_of(seen | std::views::join, [](float value) static { return std::isfinite(value); }));
    std::ranges::for_each(std::views::indices(views.size()), [&](std::size_t view) {
        CAPTURE(view);
        const auto covered = std::ranges::count_if(std::views::indices(seen.size()), [&](std::size_t at) { return at % (views.size() * Bench::side) / Bench::side == view && seen[at][3] > 0.5F; });
        CHECK(covered > std::ptrdiff_t{Bench::side * Bench::side / 8});
    });
    CHECK(render(bench.texture(views.size() * Bench::side + 1U)).status == scheduling_status_invalid);
}

}

}
