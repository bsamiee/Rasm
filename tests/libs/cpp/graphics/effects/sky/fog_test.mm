#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/fog.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinAbs;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr auto infinity = std::numeric_limits<float>::infinity();

auto level_scene(std::uint32_t width, std::uint32_t height, float across) -> effect_sky_scene {
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.air.count = 0;
    scene.samples = 1;
    scene.exposure = 1;
    scene.most = infinity;
    scene.view = {
        .camera =
            {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {across, 0, 0, 1}}},
                .lens = {.kind = shading_camera_projection_orthographic, .width = width, .height = height, .size = {static_cast<float>(width), static_cast<float>(height)}}},
        .depth = {.scale = 1, .offset = 0, .empty = infinity, .reciprocal = 0}
    };
    return scene;
}

auto even_fog(id<MTLTexture> colors) -> effect_sky_fog {
    effect_sky_fog fog{};
    fog.paint = {.colors = std::bit_cast<metal_table_texture>(colors.gpuResourceID), .extinction = {-1, -1, -1}, .absorbed = 1};
    fog.samples = 8;
    fog.extinction = 1;
    fog.height = infinity;
    fog.thickness = 1;
    return fog;
}

template <typename Record>
auto thickness_following(const Record& record, field_kind kind, field_lane lane, effect_sky_fog& fog) -> std::vector<std::max_align_t> {
    const field_node node{.type = static_cast<std::uint32_t>(kind), .record = &record};
    const field_control control{.response = {}, .field = 1U, .lane = lane, .reach = field_reach_texel, .offset = offsetof(effect_sky_fog, extinction), .lanes = 1U, .scalar = parameter_scalar_float32};
    const field_graph graph{.fields = &node, .field_count = 1U, .controls = &control, .control_count = 1U};
    const auto lowered = [&](std::span<std::max_align_t> room) {
        const field_storage storage{.record = &fog, .bytes = room.data(), .capacity = room.size_bytes()};
        return field_graph_lower(&graph, &storage);
    };
    std::vector<std::max_align_t> chain(lowered({}).bytes / sizeof(std::max_align_t) + 1U);
    REQUIRE(lowered(chain).refusal == field_refusal_none);
    fog.fields = chain.data();
    return chain;
}

auto seen(const test::metal::Operation_stage& stage, const effect_sky_scene& scene, id<MTLTexture> colors, id<MTLTexture> depth) -> std::vector<std::array<float, 4>> {
    const auto drawn = stage.plane(stage.size);
    const test::metal::Supplied result{.role = effect_sky_role_picture, .object = drawn};
    const test::metal::Supplied given{.role = effect_sky_role_depth, .object = depth};
    const id<MTLResource> reached = colors;
    stage.run(effect_sky_plan, scene, std::span{&result, 1UZ}, std::span{&given, 1UZ}, std::span{&reached, 1UZ});
    std::vector<std::array<float, 4>> texels(std::size_t{stage.size.width} * stage.size.height);
    [drawn getBytes:texels.data() bytesPerRow:stage.size.width * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, stage.size.width, stage.size.height) mipmapLevel:0U];
    return texels;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fog takes light between its start and its end alone, as thick as its field says across the picture", "[gpu][sky]") {
    constexpr std::uint32_t width = 5U;
    constexpr std::uint32_t intervals = width - 1U;
    const auto distance = GENERATE(1.0F, 2.0F, 3.0F, 4.0F, 5.0F);
    CAPTURE(distance);
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, 1U};
        constexpr std::array tint{1.0F, 0.25F, 0.5F, 1.0F};
        const auto colors = stage.plane([&](std::uint32_t, std::uint32_t) { return tint; });
        const auto depth = stage.plane([distance](std::uint32_t, std::uint32_t) { return std::array{distance, 0.0F, 0.0F, 1.0F}; });
        auto fog = even_fog(colors);
        fog.start = 2;
        fog.cutoff = 4;
        const field_ramp across{.shape = field_ramp_shape_linear, .past = field_repeat_held, .basis = field_basis_frame, .start = {0.1F, 0, 0}, .end = {0.9F, 0, 0}};
        const auto chain = thickness_following(across, field_kind_ramp, field_lane_y, fog);
        auto scene = level_scene(width, 1U, 0);
        scene.fogs = &fog;
        scene.fog_count = 1;
        const auto actual = seen(stage, scene, colors, depth);
        std::ranges::for_each(std::views::indices(width), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto taken = -std::expm1(-double(x) / intervals * (std::clamp(double{distance}, 2.0, 4.0) - 2.0));
            std::ranges::for_each(std::views::zip(tint, actual[x]), [&](const auto& lane) { CHECK_THAT(double{std::get<1>(lane)}, WithinAbs(taken * double{std::get<0>(lane)}, 1e-3)); });
        });
    }
}

TEST_CASE("Billows of fog stay in the world when the camera moves", "[gpu][sky]") {
    constexpr std::uint32_t width = 16U;
    constexpr std::uint32_t moved = 4U;
    @autoreleasepool {
        const test::metal::Operation_stage stage{width, 1U};
        const auto colors = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 1.0F, 1.0F, 1.0F}; });
        const auto depth = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{1.0F, 0.0F, 0.0F, 1.0F}; });
        auto fog = even_fog(colors);
        field_noise billows{};
        billows.wavelength = {.x = 6, .y = 6, .z = 6};
        billows.basis = metal_noise_basis_code_perlin;
        billows.octaves = {.detail = 2, .roughness = 0.5F, .lacunarity = 2};
        const auto chain = thickness_following(billows, field_kind_noise, field_lane_y, fog);
        const auto seen_from = [&](float across) {
            auto scene = level_scene(width, 1U, across);
            auto held = fog;
            held.travel = {.x = -across, .y = 0, .z = 0};
            scene.fogs = &held;
            scene.fog_count = 1;
            return seen(stage, scene, colors, depth);
        };
        const auto before = seen_from(0);
        const auto after = seen_from(moved);
        const auto [least, most] = std::ranges::minmax(before | std::views::transform([](const auto& texel) static { return texel[3]; }));
        REQUIRE(most - least > 0.01F);
        std::ranges::for_each(std::views::indices(width - moved), [&](std::uint32_t x) {
            CAPTURE(x);
            CHECK_THAT(double{after[x][3]}, WithinAbs(double{before[x + moved][3]}, 1e-3));
        });
    }
}

}
