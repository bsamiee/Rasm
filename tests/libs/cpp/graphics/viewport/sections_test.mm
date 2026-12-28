#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <string>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace imaging {

using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 8U;
constexpr float pitch = 0.25F;
constexpr float narrow = 0.06F;
constexpr std::uint32_t cut_materials = 100U;
constexpr std::size_t face_corners = 6U;
constexpr std::array<std::uint32_t, 36> box_triangles{0, 4, 6, 0, 6, 2, 1, 3, 7, 1, 7, 5, 0, 1, 5, 0, 5, 4, 2, 6, 7, 2, 7, 3, 0, 2, 3, 0, 3, 1, 4, 5, 7, 4, 7, 6};
constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
constexpr viewport_plane away_from_eye{.origin = {.x = 0, .y = 0, .z = -3.1F}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 1, .y = 0, .z = 0}};
constexpr viewport_plane rightward{.origin = {}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}};

struct Shell {
    std::array<float, 3> low;
    std::array<float, 3> high;
    bool hollow{};

    auto corner(std::size_t at, float mirror) const -> packed_float3 {
        const auto& across = (mirror < 0) == ((at & 1U) != 0U) ? low : high;
        return {.x = mirror * across[0], .y = ((at >> 1U) & 1U) != 0U ? high[1] : low[1], .z = ((at >> 2U) & 1U) != 0U ? high[2] : low[2]};
    }
};

struct Body {
    std::vector<Shell> shells;
    std::uint32_t precedence{};
    viewport_fill fill{viewport_fill_solid};
    std::vector<std::size_t> faces{0U, 1U, 2U, 3U, 4U, 5U};

    auto corners(float mirror) const -> std::vector<packed_float3> {
        return std::views::indices(8U * shells.size()) | std::views::transform([&](std::size_t at) { return shells[at / 8U].corner(at % 8U, mirror); }) | std::ranges::to<std::vector>();
    }

    auto triangles() const -> std::vector<std::uint32_t> {
        const auto each = face_corners * faces.size();
        return std::views::indices(each * shells.size()) | std::views::transform([&](std::size_t at) {
            const auto corner = at % face_corners;
            const auto turned = shells[at / each].hollow ? (corner / 3U * 3U) + ((3U - (corner % 3U)) % 3U) : corner;
            return box_triangles[(face_corners * faces[at % each / face_corners]) + turned] + static_cast<std::uint32_t>(8U * (at / each));
        }) | std::ranges::to<std::vector>();
    }
};

struct Seen {
    viewport_identity identity{};
    float depth{};
    float facing{};
};

struct Subject {
    std::string name;
    std::vector<Body> bodies;
    std::vector<viewport_plane> planes;
    bool notched{};
    bool perspective{};
    std::function<Seen(float, float)> expected;

    auto step() const -> float { return perspective ? narrow : pitch; }
};

constexpr Shell block{.low = {-1, -1, -4}, .high = {1, 1, -2}};

constexpr auto cut_of(std::uint32_t object, std::uint32_t plane = 1U, float depth = 3, float facing = 1) -> Seen {
    return {.identity = {.object = object, .material = cut_materials + object, .cut = plane}, .depth = depth, .facing = facing};
}

constexpr auto wall_of(std::uint32_t object, float depth) -> Seen { return {.identity = {.object = object, .material = object, .cut = 0}, .depth = depth, .facing = 1}; }

constexpr auto across_x(float x, float sense) -> viewport_plane { return {.origin = {.x = x, .y = 0, .z = 0}, .across = {.x = 0, .y = sense, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}}; }

constexpr auto across_y(float y, float sense) -> viewport_plane { return {.origin = {.x = 0, .y = y, .z = 0}, .across = {.x = 0, .y = 0, .z = sense}, .up = {.x = 1, .y = 0, .z = 0}}; }

constexpr auto across_z(float z, float sense) -> viewport_plane { return {.origin = {.x = 0, .y = 0, .z = z}, .across = {.x = sense, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}}; }

auto section_of(const Subject& subject) -> viewport_section {
    const auto window = static_cast<float>(side) * subject.step();
    viewport_section section{
        .camera =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                        .lens =
                            {.kind = subject.perspective ? shading_camera_projection_rectilinear : shading_camera_projection_orthographic,
                                .width = side,
                                .height = side,
                                .center = {},
                                .size = {window, window},
                                .distortion = {},
                                .sweep = 0,
                                .panini = {}}},
                .depth = {.scale = 10, .offset = 0, .empty = subject.perspective ? 0.0F : 1.0F, .reciprocal = subject.perspective ? 1U : 0U},
                .jitter = {}},
        .planes = {},
        .count = static_cast<std::uint32_t>(subject.planes.size()),
        .tolerance = 1e-4F
    };
    std::ranges::copy(subject.planes, std::ranges::begin(section.planes));
    return section;
}

auto drawn(const Subject& subject, float mirror) -> std::vector<Seen> {
    const Operation_stage stage{side, side};
    const auto each_body = [&](auto row) { return subject.bodies | std::views::transform(row) | std::ranges::to<std::vector>(); };
    const auto corners = each_body([&](const Body& body) { return stage.buffer(body.corners(mirror)); });
    const auto triangles = each_body([&](const Body& body) { return stage.buffer(body.triangles()); });
    const auto sizes = each_body([](const Body& body) static { return static_cast<std::uint32_t>(body.triangles().size() / 3U); });
    const auto bodies = std::views::indices(static_cast<std::uint32_t>(subject.bodies.size())) | std::views::transform([&](std::uint32_t at) {
        return viewport_body{
            .positions = corners[at].gpuAddress,
            .triangles = triangles[at].gpuAddress,
            .normals = 0,
            .slots = 0,
            .materials = 0,
            .parts = 0,
            .colors = 0,
            .x = {.x = mirror, .y = 0, .z = 0},
            .y = {.x = 0, .y = 1, .z = 0},
            .z = {.x = 0, .y = 0, .z = 1},
            .origin = {},
            .object = at + 1U,
            .material = at + 1U,
            .cut_material = cut_materials + at + 1U,
            .precedence = subject.bodies[at].precedence,
            .fill = subject.bodies[at].fill,
            .count = sizes[at]
        };
    }) | std::ranges::to<std::vector>();
    const viewport_batch every{.first = 0, .count = static_cast<std::uint32_t>(bodies.size()), .triangles = std::ranges::max(sizes), .work = viewport_batch_flags_all};
    const viewport_model model{.section = section_of(subject), .notched = subject.notched ? 1U : 0U, .bodies = every.count, .shown = nullptr, .batches = &every, .shown_count = 0U, .batch_count = 1U};
    const auto places = stage.plane(stage.size);
    const auto normals = stage.plane(stage.size);
    MTLTextureDescriptor* const paired = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Uint width:side height:side mipmapped:NO];
    paired.usage = MTLTextureUsageRenderTarget;
    paired.storageMode = MTLStorageModeShared;
    const id<MTLTexture> names = [stage.device newTextureWithDescriptor:paired];
    std::vector<id<MTLResource>> reached(std::from_range, corners);
    reached.append_range(triangles);
    stage.run(viewport_model_plan,
        model,
        std::array{
            Supplied{.role = viewport_surface_role_positions, .object = places},
            Supplied{.role = viewport_surface_role_normals, .object = normals},
            Supplied{.role = viewport_surface_role_identities, .object = names}
        },
        std::array{Supplied{.role = viewport_model_role_bodies, .object = stage.buffer(bodies)}},
        reached);
    const auto read = []<typename Texel>(id<MTLTexture> picture, const Texel&) static {
        std::vector<Texel> texels(std::size_t{side} * side);
        [picture getBytes:texels.data() bytesPerRow:side * sizeof(Texel) fromRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U];
        return texels;
    };
    return std::views::zip_transform(
               [](const auto& place, const auto& normal, const auto& name) static { return Seen{.identity = viewport_identity_unpacked({name[0], name[1]}), .depth = -place[2], .facing = normal[2]}; },
               read(places, std::array<float, 4>{}),
               read(normals, std::array<float, 4>{}),
               read(names, std::array<std::uint32_t, 2>{}))
           | std::ranges::to<std::vector>();
}

auto check(const Subject& subject, float mirror) -> void {
    std::ranges::for_each(std::views::enumerate(drawn(subject, mirror)), [&](const auto& row) {
        const auto& [at, actual] = row;
        const auto place = static_cast<std::uint32_t>(at);
        const float x = (static_cast<float>(place % side) + 0.5F - (static_cast<float>(side) / 2)) * subject.step();
        const float y = ((static_cast<float>(side) / 2) - 0.5F - static_cast<float>(place / side)) * subject.step();
        const auto expected = subject.expected(x, y);
        CAPTURE(subject.name, mirror, x, y);
        CHECK(actual.identity.object == expected.identity.object);
        CHECK(actual.identity.material == expected.identity.material);
        CHECK(actual.identity.cut == expected.identity.cut);
        CHECK_THAT(actual.depth, Catch::Matchers::WithinAbs(expected.depth, 1e-5));
        CHECK_THAT(actual.facing, Catch::Matchers::WithinAbs(expected.facing, 1e-5));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A cut shows the solid it opens, whatever lies behind the plane", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "two solids that touch",
            .bodies = {{.shells = {{.low = {-1, -1, -4}, .high = {0, 1, -2}}}}, {.shells = {{.low = {0, -1, -4}, .high = {1, 1, -2}}}}},
            .planes = {toward_eye},
            .expected = [](float x, float) static { return cut_of(x < 0 ? 1U : 2U); }},
        {.name = "one bar buried behind the plane and one the plane crosses",
            .bodies =
                {{.shells = {block}},
                    {.shells = {{.low = {-1, -1, -3.5F}, .high = {-0.5F, 1, -3.2F}}}, .precedence = 1},
                    {.shells = {{.low = {0.5F, -1, -3.5F}, .high = {1, 1, -2.5F}}}, .precedence = 1}},
            .planes = {toward_eye},
            .expected = [](float x, float) static { return cut_of(x > 0.5F ? 3U : 1U); }},
        {.name = "a slice thinner than the solid", .bodies = {{.shells = {block}}}, .planes = {toward_eye, away_from_eye}, .expected = [](float, float) static { return cut_of(1U); }},
        {.name = "a notch out of one corner",
            .bodies = {{.shells = {block}}},
            .planes = {rightward, toward_eye},
            .notched = true,
            .expected = [](float x, float) static { return x < 0 ? wall_of(1U, 2) : cut_of(1U, 2U); }},
        {.name = "a core that stands in the void of another solid",
            .bodies =
                {{.shells = {block, {.low = {-0.5F, -0.5F, -3.75F}, .high = {0.5F, 0.5F, -2.25F}, .hollow = true}}}, {.shells = {{.low = {-0.25F, -0.25F, -3.75F}, .high = {0.25F, 0.25F, -2.25F}}}}},
            .planes = {toward_eye},
            .expected =
                [](float x, float y) static {
                    const auto reach = std::max(std::abs(x), std::abs(y));
                    return reach < 0.25F ? cut_of(2U) : reach < 0.5F ? wall_of(1U, 3.75F) : cut_of(1U);
                }},
        {.name = "a room seen from inside its section box",
            .bodies = {{.shells = {{.low = {-3, -2, -5}, .high = {3, 2, 1}}, {.low = {-2.5F, -1.5F, -4}, .high = {2.5F, 1.5F, 0.5F}, .hollow = true}}}},
            .planes = {across_x(2.8F, 1), across_x(-2.8F, -1), across_y(1.8F, 1), across_y(-1.8F, -1), across_z(0.8F, 1), across_z(-4.5F, -1)},
            .perspective = true,
            .expected = [](float, float) static { return wall_of(1U, 4); }},
        {.name = "two crossing planes seen across their edge", .bodies = {{.shells = {block}}}, .planes = {toward_eye, across_x(-0.5F, 1)}, .perspective = true, .expected = [](float x, float) static {
             return x < -0.5F / 3 ? cut_of(1U) : x < -0.5F / 4 ? cut_of(1U, 2U, -0.5F / x, 0) : Seen{};
         }},
    }));
    const auto mirror = GENERATE(1.0F, -1.0F);
    check(subject, mirror);
}

TEST_CASE("The cut of an open mesh fills where its curve closes, whichever faces the sight passes", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "a wall without its ends",
            .bodies = {{.shells = {block}, .fill = viewport_fill_enclosed, .faces = {0U, 1U, 2U, 3U}}},
            .planes = {toward_eye},
            .expected = [](float, float) static { return cut_of(1U); }},
        {.name = "a wall that lacks a side too",
            .bodies = {{.shells = {block}, .fill = viewport_fill_enclosed, .faces = {0U, 2U, 3U}}},
            .planes = {toward_eye},
            .expected = [](float, float) static { return Seen{}; }},
        {.name = "earth under a level terrain",
            .bodies = {{.shells = {{.low = {-1, 0, -4}, .high = {1, 0, -2}}}, .fill = viewport_fill_below, .faces = {3U}}},
            .planes = {toward_eye},
            .expected = [](float, float y) static { return y < 0 ? cut_of(1U) : Seen{}; }},
    }));
    check(subject, 1);
}

}
