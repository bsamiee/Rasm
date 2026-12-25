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
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "metal/bakery.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/materials/preview.h"
}

namespace material {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TYPES] ---------------------------------------------------------------------------

struct Substance {
    std::string_view name;
    material_texel texel;
};

// --- [FIXTURES] ------------------------------------------------------------------------

template <typename Made>
auto made(auto create) -> Made* {
    Made* value = nullptr;
    const material_error* error = nullptr;
    const auto status = create(&value, &error);
    const std::string message{material_error_message_read(error)};
    material_error_destroy(error);
    INFO(message);
    REQUIRE(status == material_status_done);
    return value;
}

struct Bench {
    id<MTLDevice> device{MTLCreateSystemDefaultDevice()};
    std::unique_ptr<material_library, std::constant_wrapper<material_library_destroy>> library{made<material_library>([&](auto value, auto error) {
        const auto path = (test::metal::companion_library().parent_path() / "rasm-material-shaders.metallib").string();
        const material_shaders shaders{.path = path.c_str(), .bytes = nullptr, .size = 0U, .listing = nullptr, .listing_size = 0U};
        return material_library_open(material_interface_digest(), (__bridge void*)device, &shaders, 1U, nullptr, value, error);
    })};

    auto studio(material_lighting lighting) const -> std::unique_ptr<material_studio, std::constant_wrapper<material_studio_destroy>> {
        lighting.turn = {0, 0, 0, 1};
        lighting.gain = {.x = 1, .y = 1, .z = 1};
        lighting.size = 1;
        lighting.side = 128;
        lighting.filtered_side = 64;
        return std::unique_ptr<material_studio, std::constant_wrapper<material_studio_destroy>>{made<material_studio>(
            [&](auto value, auto error) { return material_studio_create(library.get(), &lighting, value, error); })};
    }

    auto scene(const material_body& body) const -> std::unique_ptr<material_scene, std::constant_wrapper<material_scene_destroy>> {
        return std::unique_ptr<material_scene, std::constant_wrapper<material_scene_destroy>>{made<material_scene>(
            [&](auto value, auto error) { return material_scene_create(library.get(), &body, value, error); })};
    }

    auto texture(NSUInteger side) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:side height:side mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        descriptor.storageMode = MTLStorageModeShared;
        return [device newTextureWithDescriptor:descriptor];
    }

    static auto pixels(id<MTLTexture> texture) -> std::vector<std::array<float, 4>> {
        std::vector<std::array<float, 4>> values(texture.width * texture.height);
        [texture getBytes:values.data() bytesPerRow:texture.width * sizeof(std::array<float, 4>) fromRegion:MTLRegionMake2D(0, 0, texture.width, texture.height) mipmapLevel:0];
        return values;
    }

    auto lit(std::initializer_list<material_shape> shapes, const std::unique_ptr<material_studio, std::constant_wrapper<material_studio_destroy>>& studio, const material_shot& shot) const
        -> std::vector<std::array<float, 4>> {
        constexpr NSUInteger side = 48;
        const auto gathered = texture(side);
        const auto held = scene({.shapes = shapes.begin(), .shape_count = shapes.size()});
        const material_picture picture{.radiance = (__bridge void*)gathered, .normals = nullptr, .diffuse = nullptr, .specular = nullptr, .depths = nullptr, .motions = nullptr, .roughness = nullptr};
        const material_error* error = nullptr;
        REQUIRE(material_scene_light(held.get(), studio.get(), &shot, &picture, scheduling_pace_shared, &error) == material_status_done);
        return pixels(gathered);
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
    const auto forward = -simd_normalize(eye);
    const auto guide = std::abs(forward.z) < 0.99F ? simd_float3{0, 0, 1} : simd_float3{0, 1, 0};
    const auto across = simd_normalize(simd_cross(forward, guide));
    const auto up = simd_cross(across, forward);
    const auto stored = [](simd_float3 value) static { return packed_float3{.x = value.x, .y = value.y, .z = value.z}; };
    const material_camera camera{
        .eye = stored(eye), .perspective = 0, .forward = stored(forward), .nearest = 0.01F, .across = stored(reach * across), .farthest = 100, .up = stored(reach * up), .reserved = 0
    };
    constexpr auto unset = std::numeric_limits<float>::quiet_NaN();
    return {
        .camera = camera,
        .previous = camera,
        .jitter = {unset, unset},
        .frame = 0,
        .samples = samples,
        .bounces = 24,
        .scatterings = 32,
        .seed = 3,
        .brightest = std::numeric_limits<float>::infinity(),
        .white_luminance = 1,
        .exterior_ior = 1
    };
}

auto shape_of(material_form form, const material_texel& texel, float side) -> material_shape {
    return {.maps = {.uniform_texel = texel, .extent = {side, side}}, .relief = {.form = form, .columns = 130, .rows = 130, .size = {side, side}, .thickness = 0.1F * side, .rounding = 0.2F}};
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
    const auto room =
        bench.studio({.backdrop = {.sky = {.x = 1, .y = 1, .z = 1}, .ground = 1, .horizon = {}, .horizon_height = 0, .softbox = {}, .softbox_side = 0, .horizon_width = 0.1F, .softbox_width = 0.1F}});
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
            const auto seen = bench.lit({shape_of(form, substance.texel, 1)}, room, shot_from(simd_float3{1.1F, -1.7F, 1.2F}, 0.12F, 64));
            CHECK_THAT(mean_where(seen, [](const std::array<float, 4>& pixel) static { return pixel[3] > 0.5F; }), WithinAbs(1.0, 0.02));
        });
    });
}

TEST_CASE("A slope that falls to the right turns its light side to a lamp on the right", "[gpu][materials][lighting]") {
    const Bench bench;
    const metal_light lamp{.shape = metal_light_shape_distant, .center = {.x = 1, .y = 0, .z = 1}, .angular_radius = 0.02F, .radiance = {.x = 1, .y = 1, .z = 1}};
    const auto room = bench.studio({.lights = &lamp, .light_count = 1, .backdrop = {.horizon_width = 0.1F, .softbox_width = 0.1F}});
    const auto lit = [&](float across, float down) {
        auto texel = changed([](auto& surface) { surface.specular.w = 0; });
        texel.slope = texel.coat_slope = packed_float2{across, down};
        return mean_where(bench.lit({shape_of(material_form_plane, texel, 1)}, room, shot_from(simd_float3{0, 0, 1}, 0.01F, 16)), [](const std::array<float, 4>&) static { return true; });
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
    const auto room = bench.studio({.lights = &softbox, .light_count = 1, .backdrop = {.horizon_width = 0.1F, .softbox_width = 0.1F}});
    const auto matte = changed([](auto& surface) { surface.specular.w = 0; });
    const auto seen = bench.lit({shape_of(material_form_plane, matte, 1)}, room, shot_from(simd_float3{0, 0, 1}, 0.01F, 256));
    const float slope = half / std::hypot(half, distance);
    const float form = 4 * std::numbers::inv_pi_v<float> * slope * std::atan(slope);
    CHECK_THAT(mean_where(seen, [](const std::array<float, 4>&) static { return true; }), WithinRel(radiance * form, 0.02F));
}

TEST_CASE("A preview shows every view of a formed material, and refuses a picture of another size", "[gpu][materials][lighting]") {
    const Bench bench;
    const material_stage* stages = nullptr;
    REQUIRE(material_library_stages_read(bench.library.get(), &stages) > 0);
    const auto& stage = stages[0];
    REQUIRE(stage.preset_count > 0);
    const material_node node{.stage = stage.name, .record = stage.presets[0].record, .size = stage.size, .varying = nullptr, .varying_count = 0, .before = 0, .second = 0};
    const material_graph graph{.nodes = &node, .count = 1, .formed = 0};
    const std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>> program{made<material_program>(
        [&](auto value, auto error) { return material_program_create(bench.library.get(), &graph, value, error); })};
    constexpr std::size_t side = 48;
    const material_sheet_layer layer{.program = program.get(), .center = {}, .turn = {}};
    auto sheet = material_sheet_quick;
    sheet.texels = 256;
    sheet.cells = 128;
    sheet.shot.samples = 8;
    const auto preview = [&](id<MTLTexture> picture) {
        const material_error* error = nullptr;
        const auto status = material_sheet_preview(&layer, 1, &sheet, nullptr, (__bridge void*)picture, &error);
        material_error_destroy(error);
        return status;
    };
    MTLTextureDescriptor* const wide = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:4 * side height:side mipmapped:NO];
    wide.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    wide.storageMode = MTLStorageModeShared;
    const auto picture = [bench.device newTextureWithDescriptor:wide];
    REQUIRE(preview(picture) == material_status_done);
    const auto seen = Bench::pixels(picture);
    CHECK(std::ranges::all_of(seen | std::views::join, [](float value) static { return std::isfinite(value); }));
    std::ranges::for_each(std::views::indices(4UZ), [&](std::size_t view) {
        CAPTURE(view);
        const auto covered = std::ranges::count_if(std::views::indices(seen.size()), [&](std::size_t at) { return at % (4 * side) / side == view && seen[at][3] > 0.5F; });
        CHECK(covered > std::ptrdiff_t{side * side / 4});
    });
    CHECK(preview(bench.texture(side)) == material_status_invalid);
}

}

}
