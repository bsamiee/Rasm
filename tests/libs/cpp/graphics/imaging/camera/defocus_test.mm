#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "graphics/shading/fields/lowering.h"
#include "metal/image.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
}

namespace imaging {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;
using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t frame = 256U;
constexpr Lens_focus portrait{.focal_length = 0.085F, .f_number = 1.4F, .sensor_height = 0.024F, .distance = 2.0F, .tilt = {}, .curvature = 0.0F};

struct Spot {
    double light;
    double radius;
};

auto round_lens() -> Defocus {
    return {
        .lens =
            {.projection = {}, .focus = portrait, .pupil = {.iris = {.blades = 6, .rotation = 0.0F, .roundness = 1.0F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F}}, .exposure = {}},
        .glass = {.closing = 1.0F},
        .zone = {},
        .strength = {1.0F, 1.0F},
        .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
        .radius = 0.0F,
        .limit = 0.15F,
        .highlights = 0.0F,
        .detail = 16.0F,
        .time = 0.0F,
        .border = metal_wrap_mode_code_clamp
    };
}

auto thin_lens_radius(double distance) -> double {
    const double focal = portrait.focal_length;
    const double sharp = portrait.distance;
    const auto across = focal * focal / (double{portrait.f_number} * (sharp - focal)) * std::abs(distance - sharp) / distance;
    return 0.5 * across / double{portrait.sensor_height} * double{frame};
}

auto spot(std::span<const std::array<float, 4>> pixels, double across, double down, std::size_t lane) -> Spot {
    const auto total = [&](auto term) {
        return std::ranges::fold_left(std::views::indices(pixels.size()), 0.0, [&](double sum, std::size_t at) {
            return sum + double{pixels[at][lane]} * term(std::hypot(static_cast<double>(at % frame) - across, static_cast<double>(at / frame) - down));
        });
    };
    const auto light = total([](double) static { return 1.0; });
    return {.light = light, .radius = std::numbers::sqrt2 * std::sqrt(total([](double apart) static { return apart * apart; }) / light)};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A point out of focus fills a disk of its radius in each color and loses no light", "[gpu][optics]") {
    const auto radius = GENERATE(-0.15F, 0.05F, 0.15F);
    CAPTURE(radius);
    @autoreleasepool {
        constexpr std::array scales{1.0F, 0.9F, 0.8F};
        constexpr std::uint32_t middle = frame / 2U;
        const Operation_stage stage{frame, frame};
        auto defocus = round_lens();
        defocus.radius = radius;
        defocus.channel_scale = {scales[0], scales[1], scales[2], 1.0F};
        const auto actual = stage.picture(imaging_defocus_plan,
            Defocus_shot{.fields = nullptr, .defocus = defocus},
            defocus_role_picture,
            {{.role = defocus_role_scene, .texture = stage.plane([](std::uint32_t x, std::uint32_t y) static {
                  const auto light = x == middle && y == middle ? 64.0F : 0.0F;
                  return std::array{light, light, light, 1.0F};
              })}});
        std::ranges::for_each(std::views::enumerate(scales), [&](const auto& row) {
            const auto& [lane, scale] = row;
            CAPTURE(lane);
            const auto found = spot(actual, middle, middle, static_cast<std::size_t>(lane));
            CHECK_THAT(found.light, WithinRel(64.0, 0.01));
            CHECK_THAT(found.radius, WithinRel(double{scale} * std::abs(double{radius}) * double{frame}, 0.03));
        });
    }
}

TEST_CASE("A dark thing in focus keeps its edge before a bright wall out of focus", "[gpu][optics]") {
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const auto thing = [](std::uint32_t x) static { return x >= 100U && x < 156U; };
        const auto light = [&](std::uint32_t x) { return thing(x) ? 0.1F : 10.0F; };
        const auto actual = stage.picture(imaging_defocus_plan,
            Defocus_shot{.fields = nullptr, .defocus = round_lens()},
            defocus_role_picture,
            {{.role = defocus_role_scene, .texture = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{light(x), light(x), light(x), 1.0F}; })},
                {.role = defocus_role_depth, .texture = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{thing(x) ? portrait.distance : 100.0F, 0.0F, 0.0F, 1.0F}; })}});
        std::ranges::for_each(std::views::indices(frame), [&](std::uint32_t x) {
            CAPTURE(x);
            CHECK_THAT(actual[std::size_t{frame / 2U} * frame + x], Catch::Matchers::RangeEquals(std::array{light(x), light(x), light(x), 1.0F}, test::Tolerance{.relative = 0.01}));
        });
    }
}

TEST_CASE("An edge before the focus covers what lies behind it by the share of the opening it fills", "[gpu][optics]") {
    constexpr float near = 1.0F;
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const auto nearer = [](std::uint32_t x) static { return x < frame / 2U; };
        const auto actual = stage.picture(imaging_defocus_plan,
            Defocus_shot{.fields = nullptr, .defocus = round_lens()},
            defocus_role_picture,
            {{.role = defocus_role_scene, .texture = stage.plane([&](std::uint32_t x, std::uint32_t) { return nearer(x) ? std::array{1.0F, 0.0F, 0.0F, 1.0F} : std::array{0.0F, 1.0F, 0.0F, 1.0F}; })},
                {.role = defocus_role_depth, .texture = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{nearer(x) ? near : portrait.distance, 0.0F, 0.0F, 1.0F}; })}});
        std::ranges::for_each(std::views::indices(frame), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto apart = std::clamp((static_cast<double>(x) + 0.5 - 0.5 * double{frame}) / thin_lens_radius(near), -1.0, 1.0);
            const auto covered = 0.5 - (std::asin(apart) + apart * std::sqrt(1.0 - apart * apart)) / std::numbers::pi;
            const auto& texel = actual[std::size_t{frame / 2U} * frame + x];
            CHECK_THAT(double{texel[0]}, WithinAbs(covered, 0.05));
            CHECK_THAT(double{texel[1]}, WithinAbs(1.0 - covered, 0.05));
        });
    }
}

TEST_CASE("A radius that follows a painted picture blurs where the paint lies alone", "[gpu][optics]") {
    constexpr float painted = 0.05F;
    @autoreleasepool {
        const Operation_stage stage{frame, frame};
        const auto right = [](std::uint32_t x) static { return x >= frame / 2U; };
        const auto paint = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{right(x) ? painted : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto light = [](std::uint32_t x, std::uint32_t y) static { return y == frame / 2U && (x == frame / 4U || x == 3U * frame / 4U) ? 64.0F : 0.0F; };
        const field_picture picture{
            .picture = {.texture = (__bridge void*)paint, .path = nullptr, .content = field_picture_content_data, .slot = 0U},
            .place = {},
            .extent = {},
            .fit = picture_fit_stretched,
            .across = metal_wrap_mode_code_clamp,
            .down = metal_wrap_mode_code_clamp,
            .sampling = field_sampling_nearest,
            .texel = {}
        };
        const field_node node{.type = field_kind_picture, .control_count = 0U, .record = &picture, .controls = nullptr};
        const field_control radius{.response = {}, .field = 1U, .lane = field_lane_x, .reach = field_reach_texel, .offset = offsetof(Defocus, radius), .lanes = 1U, .scalar = parameter_scalar_float32};
        const field_graph graph{.fields = &node, .field_count = 1U, .controls = &radius, .control_count = 1U, .extent = {float{frame}, float{frame}}};
        auto defocus = round_lens();
        const auto lowered = [&](std::span<std::max_align_t> chain) {
            const field_storage storage{.record = &defocus, .bytes = chain.data(), .capacity = chain.size_bytes()};
            return field_graph_lower(&graph, &storage);
        };
        std::vector<std::max_align_t> chain(lowered({}).bytes / sizeof(std::max_align_t) + 1U);
        REQUIRE(lowered(chain).refusal == field_refusal_none);
        const auto actual = stage.picture(imaging_defocus_plan,
            Defocus_shot{.fields = chain.data(), .defocus = defocus},
            defocus_role_picture,
            {{.role = defocus_role_scene, .texture = stage.plane([&](std::uint32_t x, std::uint32_t y) { return std::array{light(x, y), light(x, y), light(x, y), 1.0F}; })},
                {.role = defocus_role_followed, .texture = paint}});
        const auto half = [&](bool side) {
            auto kept = actual;
            std::ranges::for_each(std::views::indices(kept.size()), [&](std::size_t at) { kept[at] = right(static_cast<std::uint32_t>(at % frame)) == side ? kept[at] : std::array<float, 4>{}; });
            return kept;
        };
        const auto sharp = spot(half(false), frame / 4U, frame / 2U, 0U);
        const auto blurred = spot(half(true), 3U * frame / 4U, frame / 2U, 0U);
        CHECK_THAT(sharp.light, WithinRel(64.0, 0.01));
        CHECK_THAT(sharp.radius, WithinAbs(0.0, 0.1));
        CHECK_THAT(blurred.light, WithinRel(64.0, 0.01));
        CHECK_THAT(blurred.radius, WithinRel(double{painted} * double{frame}, 0.03));
    }
}

TEST_CASE("Defocus changes sign through the focal plane and clips only after local scaling", "[gpu][optics]") {
    const auto [distance, ratio] = GENERATE(table<float, float>({{2, -1.25F}, {3, -0.5F}, {4.5F, 0}, {6, 0.25F}, {std::numeric_limits<float>::infinity(), 1}}));
    CAPTURE(distance);
    constexpr std::array scales{2.0F, 4.0F, 8.0F, 10.0F};
    with_image(scales.size(), 1, [&](const Image& image) {
        constexpr std::array coverage{std::array<float, 4>{}, std::array{1.0F, 0.0F, 0.0F, 1.0F}};
        const auto mask = image.plane(coverage, coverage.size());
        const Lens_focus wide{.focal_length = 0.05F, .f_number = 1, .sensor_height = 0.024F, .distance = 4.5F, .tilt = {}, .curvature = 0};
        const Defocus_radius settings{
            .scale = {.coverage = std::bit_cast<metal_table_texture>(mask.gpuResourceID), .value = 10.0F * wide.f_number / lens_f_number(wide, 1.0F), .least = 0.2F},
            .lens = {.projection = {}, .focus = wide, .pupil = {}, .exposure = {}},
            .zone = {},
            .strength = {1.0F, 1.0F},
            .limit = 6,
            .reserved = 0
        };
        const auto actual = image.color_program("defocus_radius", settings, image.solid({distance, 0.0F, 0.0F, 1.0F}, scales.size()), {mask});
        image.each_pixel(actual, [&](std::size_t x, std::size_t, const auto& texel) {
            CAPTURE(x);
            const float radius = std::clamp(scales[x] * ratio, -settings.limit, settings.limit);
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(std::array{radius, radius, radius, 1.0F}, test::Tolerance{1e-5}));
        });
    });
}

TEST_CASE("Axial aberration conserves point energy independently across sharp and defocused channels", "[gpu][optics]") {
    const auto sign = GENERATE(-1.0F, 1.0F);
    const auto scales = GENERATE(std::array{0.5F, 0.0F, 1.0F, 0.0F}, std::array{0.0F, 0.75F, 0.5F, 0.25F});
    CAPTURE(sign, scales);
    constexpr auto side = 11UZ;
    constexpr float cap = 4;
    with_image(side, side, [&](const Image& image) {
        const auto input = image.plane(side, side, [](std::size_t x, std::size_t y) static { return x == side / 2 && y == side / 2 ? std::array{1.0F, 1.0F, 1.0F, 1.0F} : std::array<float, 4>{}; });
        const std::array radius{sign * cap, 0.0F, 0.0F, 1.0F};
        const Defocus_gather settings{
            .pupil =
                {.iris = {.blades = 6, .rotation = 0, .roundness = 1, .obstruction = 0, .squeeze = 1, .circumradius = 1},
                    .axial_color = 0,
                    .spherical = 0,
                    .coma = 0,
                    .astigmatism = 0,
                    .barrel = 0,
                    .swirl = 0},
            .channel_scale = std::bit_cast<packed_float4>(scales),
            .limit = cap,
            .highlights = 0,
            .depth = {},
            .border = metal_wrap_mode_code_clamp,
            .reserved = 0
        };
        const auto actual = image.pass("defocus_gather", {input, image.solid(radius, side, side), image.solid(radius)}, {image.uniform(settings)});
        std::array<double, side * side> distances{};
        std::ranges::transform(std::views::indices(distances.size()), distances.begin(), [](std::size_t pixel) static {
            constexpr auto center = static_cast<double>(side - 1U) / 2.0;
            const auto column = pixel % side;
            const auto row = pixel / side;
            return std::hypot(static_cast<double>(column) - center, static_cast<double>(row) - center);
        });
        const auto profile = [&](float scale) {
            const auto disk = [reach = double(scale) * double(cap)](double distance) { return std::clamp(reach + 0.5 - distance, 0.0, 1.0); };
            const auto mass = std::ranges::fold_left(distances | std::views::transform(disk), 0.0, std::plus{});
            return [disk, mass](double distance) { return disk(distance) / mass; };
        };
        const auto profiles = std::apply([&](auto... scale) { return std::array{profile(scale)...}; }, scales);
        image.each_pixel(actual, [&](std::size_t x, std::size_t y, const auto& texel) {
            CAPTURE(x, y);
            const auto expected = profiles | std::views::transform([distance = distances[y * side + x]](const auto& channel) { return channel(distance); });
            CHECK_THAT(texel, Catch::Matchers::RangeEquals(expected, test::Tolerance{2e-6}));
        });
    });
}

}
