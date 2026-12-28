#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <span>
#include <string_view>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/viewport/marks.h"
#include "graphics/viewport/measures.h"
#include "graphics/viewport/normals.h"
#include "graphics/viewport/tones.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A plan gives every picture by its role to the slot its kernel reads it from", "[gpu][viewport]") {
    constexpr NSUInteger side = 32U;
    with_image(side, side, [](const Image& image) static {
        const test::metal::Operation_stage stage{side, side};
        const Surface surface{.image = image};
        const shading_camera_view camera{.camera = surface.camera(), .depth = {.scale = 1}, .jitter = {}};
        const auto positions = surface.positions([](float x, float y) static { return (0.3F * x) + (0.6F * std::sin(3 * y)) - 10; });
        const auto nearer = surface.positions([](float x, float) static { return x - 5; });
        const auto normals = surface.plane([](float x, float) static { return std::array{0.5F * std::sin(x), 0.0F, std::sqrt(1 - (0.25F * std::sin(x) * std::sin(x))), 0.0F}; });
        const auto picture = surface.plane([](float x, float y) static { return std::array{0.5F + (0.4F * std::sin(5 * x)), 0.5F + (0.4F * std::cos(4 * y)), 0.3F, 1.0F}; });
        const auto table = image.plane(std::array<std::array<float, 4>, 4>{{{0, 0, 0, 1}, {1, 0, 0, 1}, {0, 1, 0, 1}, {1, 1, 0, 1}}}, 2);
        const simd_uint2 held = viewport_identity_packed({.object = 1, .material = 1, .cut = 1});
        const std::vector packed(side * side, std::array{held.x, held.y});
        const auto identities = checked(image.gpu.texture(MTLSizeMake(side, side, 1), MTLPixelFormatRG32Uint, MTLTextureUsageShaderRead, std::as_bytes(std::span{packed})));
        const auto agrees = [](std::string_view operation, const std::vector<std::array<float, 4>>& planned, const std::vector<std::array<float, 4>>& stated) static {
            CAPTURE(operation);
            CHECK(std::ranges::equal(planned, stated, [](const std::array<float, 4>& left, const std::array<float, 4>& right) static {
                return std::ranges::equal(left, right, [](float one, float other) static { return std::abs(one - other) <= 1e-6F; });
            }));
        };

        const viewport_measure measure{
            .camera = camera, .reading = viewport_reading_hidden, .axis = {.x = 0, .y = 0, .z = 1}, .north = {.x = 0, .y = 1, .z = 0}, .origin = {}, .tolerance = 0, .reach = 0.3F
        };
        agrees("measure",
            stage.picture(viewport_measure_plan,
                measure,
                viewport_measure_role_picture,
                {{viewport_surface_role_positions, positions}, {viewport_surface_role_normals, normals}, {viewport_measure_role_scene, nearer}, {viewport_surface_role_identities, identities}}),
            image.pass("viewport_measured", {positions, normals, nearer, nil, identities}, {image.uniform(measure)}));

        const metal_light sun{.shape = metal_light_shape_distant, .center = {.x = 0.6F, .y = 0, .z = 0.8F}, .angular_radius = 0.01F, .radiance = {.x = 900, .y = 800, .z = 700}};
        const viewport_lighting lighting{.light = {.camera = camera, .ground = {.x = 0, .y = 0, .z = 1}, .ambient = 0.1F, .aspect = 0.5F, .lamps = 1}, .lamps = &sun};
        agrees("light",
            stage.picture(viewport_light_plan,
                lighting,
                viewport_light_role_picture,
                {{viewport_surface_role_positions, positions}, {viewport_surface_role_normals, normals}, {viewport_surface_role_identities, identities}}),
            image.pass("viewport_lit", {positions, normals, nil, identities}, {image.uniform(lighting.light), image.uniform(sun)}));

        const std::array<packed_float4, 2> colors{{{0, 0, 0, 1}, {0.8F, 0.6F, 0.4F, 1}}};
        const viewport_toning toning{
            .table =
                {.camera = camera,
                    .across = {.tone = viewport_tone_right, .range = {-1, 1}},
                    .down = {.tone = viewport_tone_measure, .range = {0, 1}},
                    .light = {.x = 0, .y = 0, .z = 1},
                    .turn = 0.3F,
                    .material = 0.5F,
                    .highlight = 0,
                    .shininess = 1,
                    .colors = 2},
            .colors = colors.data()
        };
        agrees("tone",
            stage.picture(viewport_tone_plan,
                toning,
                viewport_tone_role_picture,
                {{viewport_surface_role_positions, positions},
                    {viewport_surface_role_normals, normals},
                    {viewport_tone_role_table, table},
                    {viewport_tone_role_measure, picture},
                    {viewport_surface_role_identities, identities}}),
            image.pass("viewport_toned", {positions, normals, table, nil, picture, identities}, {image.uniform(toning.table), checked(image.gpu.upload(colors))}));

        const viewport_relief relief{.camera = camera, .ridge = 1, .valley = 1, .edge = 1, .reach = 1, .near_radius = 1, .far_radius = 4, .far_share = 0.5F};
        agrees("relief",
            stage.picture(viewport_relief_plan,
                relief,
                viewport_relief_role_picture,
                {{viewport_relief_role_color, picture}, {viewport_surface_role_positions, positions}, {viewport_surface_role_normals, normals}}),
            image.pass("viewport_relieved", {picture, positions, normals}, {image.uniform(relief)}));

        const viewport_normal_fit fit{.camera = camera, .reach = 0.4F, .samples = 24};
        agrees("normals",
            stage.picture(viewport_normal_plan, fit, viewport_normal_role_picture, {{viewport_surface_role_positions, positions}, {viewport_surface_role_identities, identities}}),
            image.pass("viewport_normals_fitted", {positions, nil, nil, identities}, {image.uniform(fit)}));

        const viewport_plane cut{.origin = {.x = 0, .y = 0, .z = -10}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
        const viewport_mark row{
            .family = {.angle = 0.4F, .spacing = 1, .marks = {.width = 0.5F, .full = 1}, .dashes = 2, .lengths = {3, -1}}, .ink = {0.2F, 0.4F, 0.6F, 1}, .material = 1, .cut = viewport_every_surface
        };
        viewport_marking marking{
            .marks =
                {.camera = camera,
                    .frame = {.origin = {.x = 0, .y = 0, .z = -4}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}},
                    .paper = viewport_paper_cut,
                    .unit = 0.4F,
                    .least = 0,
                    .growth = 2,
                    .steps = 0,
                    .aspect = 0.2F,
                    .sharpness = 0,
                    .softness = 0,
                    .weights = {.x = 1, .y = 0, .z = 0},
                    .tone = {1, 0},
                    .gamma = 1,
                    .ground = {0.1F, 0.1F, 0.1F, 0.5F},
                    .outline = {},
                    .outline_width = 0,
                    .reach = 100,
                    .count = 1,
                    .seed = 3},
            .rows = &row,
            .cuts = &cut,
            .cut_count = 1,
            .reserved = 0
        };
        agrees("marks",
            stage.picture(viewport_mark_plan,
                marking,
                viewport_mark_role_picture,
                {{viewport_surface_role_positions, positions}, {viewport_mark_role_tone, picture}, {viewport_surface_role_normals, normals}, {viewport_surface_role_identities, identities}}),
            image.pass("viewport_marked", {positions, picture, normals, identities}, {image.uniform(marking.marks), image.uniform(row), image.uniform(cut)}));

        marking.marks.paper = viewport_paper_plane;
        agrees("grid",
            stage.picture(viewport_grid_plan, marking, viewport_mark_role_picture, {{viewport_surface_role_positions, nearer}}),
            image.pass("viewport_plane_marked", {nearer}, {image.uniform(marking.marks), image.uniform(row)}));
    });
}

}
