#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/convolution.h"
#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"
#include "metal/buffer.hxx"
#include "metal/runner.hxx"

#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array layers{Extent{.width = 176U, .height = 88U}, frames.front(), frames.back()};
constexpr auto paint = Texel::of(0.5F, 0.25F, 1.0F);
constexpr imaging_blur_frame retina{.pixel = 0.5F, .reads = 256U, .primaries = shading_color_primaries_display_p3, .exact = 0U};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto blurred(float softness, auto... masks) {
    return [=](Extent extent) {
        const imaging_blur_work work{.blur = {.radius = {200.0F, 200.0F}, .opening = imaging_blur_opening_even, .softness = softness, .edge = imaging_blur_edge_clamp}, .frame = retina};
        return preserved({imaging_blur_plan, work}, imaging_blur_role_scene, imaging_blur_role_picture, paint, 0.01F, masks(extent)...);
    };
}

auto smeared(float dispersion, auto... motion) {
    return [=](Extent extent) {
        constexpr bool turns = sizeof...(motion) != 0U;
        const imaging_path_blur_work work{
            .blur =
                {.travel = {turns ? 0.0F : 75.0F, 0.0F},
                    .center = {0.5F, 0.5F},
                    .order = 1.0F,
                    .roundness = 1.0F,
                    .shutter = {.seconds = turns ? 1.0F : 0.0F, .opening = 0.1F, .closing = 0.1F, .phase = -0.5F},
                    .reach = std::numeric_limits<float>::infinity(),
                    .softness = 16.0F,
                    .dispersion = dispersion,
                    .edge = imaging_blur_edge_clamp},
            .motion = shading_motion_field_displacement(1.0F),
            .frame = retina
        };
        return preserved({imaging_path_blur_plan, work}, imaging_blur_role_scene, imaging_blur_role_picture, paint, 0.01F, motion(extent)...);
    };
}

auto correlated(auto weight) {
    struct Bank {
        imaging_correlation_filter filter{};
        std::vector<float> weights;
    };

    return [weight](Extent, std::int64_t length) {
        const auto side = static_cast<std::uint32_t>(length);
        const auto middle = 0.5F * static_cast<float>(side - 1U);
        auto weights = test::metal::sampled(side, side, [&](std::uint32_t x, std::uint32_t y) { return weight(static_cast<float>(x) - middle, static_cast<float>(y) - middle, middle); });
        const auto total = std::ranges::fold_left(weights, 0.0F, std::plus{});
        std::ranges::transform(weights, weights.begin(), std::bind_back(std::divides{}, total));
        const auto corner = -static_cast<std::int32_t>(side / 2U);
        const auto describe = [](const Bank& held) static {
            return imaging_correlation{
                .filters = &held.filter,
                .filter_count = 1U,
                .weights = held.weights.data(),
                .weight_count = held.weights.size(),
                .joining = imaging_correlation_joining_sum,
                .gain = 1.0F,
                .across = shading_texture_wrap_clamp,
                .down = shading_texture_wrap_clamp
            };
        };
        return preserved({imaging_correlation_plan, Bank{.filter = {.width = side, .height = side, .left = corner, .top = corner}, .weights = std::move(weights)}, describe},
            imaging_correlation_role_picture,
            imaging_correlation_role_answer,
            paint,
            0.01F);
    };
}

auto outlined(Extent) -> Work {
    static constexpr std::array<imaging_contour_mark, 3> marks{
        {{.kind = imaging_contour_kind_fraction, .limit = 0.0F}, {.kind = imaging_contour_kind_crease, .limit = 0.5548F}, {.kind = imaging_contour_kind_silhouette, .limit = 0.15F}}
    };
    static constexpr imaging_contour_stroke stroke{.line = {.color = {0.1F, 0.1F, 0.1F, 1.0F}, .width = 2.0F}, .marks = static_cast<std::uint32_t>(marks.size())};
    constexpr auto side = 64U;
    constexpr auto ink = 1.0 - 0.1;
    constexpr auto inked = 4.0 / side;
    const auto turned = [](std::uint32_t x, std::uint32_t y) static { return (x / side + y / side) % 2U != 0U; };
    const auto either = [turned](Texel first, Texel second) { return [=](std::uint32_t x, std::uint32_t y) { return turned(x, y) ? first : second; }; };
    const auto meters = either(Texel::of(4.0F, 0.0F, 0.0F), Texel::of(8.0F, 0.0F, 0.0F));
    return {
        .plan =
            {imaging_contours_plan,
                imaging_contours{.strokes = &stroke, .stroke_count = 1U, .marks = marks.data(), .mark_count = marks.size(), .sheet = {.paper = {1.0F, 1.0F, 1.0F, 1.0F}, .kept = 1.0F}}},
        .given =
            {{.role = imaging_contour_role_depth, .content = meters},
                {.role = imaging_contour_role_guide, .content = either(Texel::of(0.25F, 0.0F, 0.0F), Texel::of(0.5F, 0.0F, 0.0F))},
                {.role = imaging_contour_role_guide + 1U, .content = either(Texel::of(1.0F, 0.0F, 0.0F), Texel::of(0.0F, 0.0F, 1.0F))},
                {.role = imaging_contour_role_guide + 2U, .content = meters}},
        .wanted = imaging_contour_role_drawing,
        .expected = [](std::span<const Texel> texels) static { return std::abs((1.0 - mean_of(texels)) - ink * inked) < 0.5 * ink * inked; }
    };
}

auto toned(Extent) -> Work {
    static constexpr imaging_detail_gain detail{.width = 0.01F, .gain = 0.4F};
    return {
        .plan =
            {imaging_local_tone_plan,
                imaging_tone_by_area{
                    .tone =
                        {.light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
                            .pivot = std::log2(0.18F),
                            .contrast = {1.0F, 1.0F},
                            .lift = {1.5F, -2.0F},
                            .reach = 2.0F,
                            .detail = {1.0F, 1.0F},
                            .edge = 1.0F,
                            .noise = 0.02F,
                            .darkest = -9.0F,
                            .brightest = 6.0F},
                    .gains = &detail,
                    .gain_count = 1U,
                    .area = 0.12F
                }},
        .given = {{.role = imaging_local_tone_role_scene, .content = evenly(paint)}},
        .wanted = imaging_local_tone_role_picture,
        .expected = [](std::span<const Texel> texels) static { return float{texels.front().lanes[1]} > 0.0F && unchanged(texels.front())(texels); }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_filters() -> void {
    const auto mask = [](Extent size) static -> Given {
        return {.role = imaging_blur_role_share, .content = [size](std::uint32_t x, std::uint32_t) { return Texel::of(static_cast<float>(x) / static_cast<float>(size.width), 0.0F, 0.0F); }};
    };
    const auto turning = [](Extent size) static -> Given {
        return {.role = imaging_blur_role_motion, .content = [size](std::uint32_t x, std::uint32_t y) {
                    return Texel::of(0.1F * static_cast<float>(size.height) - 0.2F * static_cast<float>(y), 0.2F * static_cast<float>(x) - 0.1F * static_cast<float>(size.width), 1.0F);
                }};
    };
    const auto cone = [](float x, float y, float radius) static { return 1.0F + radius - std::hypot(x, y) / std::numbers::sqrt2_v<float>; };
    const Parameter sides{.name = "side", .values = {3, 15}};
    register_plan("imaging/blur/masked", blurred(0.42F, mask), layers);
    register_plan("imaging/blur/disc", blurred(16.0F), layers);
    register_plan("imaging/path_blur/straight", smeared(0.0F), layers);
    register_plan("imaging/path_blur/parted", smeared(1.0F), frame);
    register_plan("imaging/path_blur/turning", smeared(0.0F, turning), frame);
    register_plan("imaging/correlation/whole", correlated(cone), frame, sides);
    register_plan("imaging/correlation/in_lines", correlated([](float, float, float) static { return 1.0F; }), frame, sides);
    register_plan("imaging/contours", outlined, frame);
    register_plan("imaging/local_tone", toned, delivery);
}

}
