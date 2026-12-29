#include <benchmark/state.h>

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
#include <utility>
#include <vector>

#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/convolution.h"
#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_blur_frame retina{.pixel = 0.5F, .reads = 256U, .primaries = shading_color_primaries_display_p3, .exact = 0U};
constexpr auto paint = Texel::of(0.5F, 0.25F, 1.0F);
constexpr std::array layers{Extent{.width = 176U, .height = 88U}, frames.front(), frames.back()};
constexpr std::array<std::int64_t, 2> filter_sides{3, 15};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto masked(const benchmark::State& state) -> Work {
    const auto share = [width = extent_of(state).width](std::uint32_t x, std::uint32_t) { return Texel::of(static_cast<float>(x) / static_cast<float>(width), 0.0F, 0.0F); };
    return {
        .plan = {imaging_blur_plan, imaging_blur_work{.blur = {.radius = {200.0F, 200.0F}, .opening = imaging_blur_opening_even, .softness = 0.42F, .edge = imaging_blur_edge_clamp}, .frame = retina}},
        .given = {{.role = imaging_blur_role_scene, .content = evenly(paint)}, {.role = imaging_blur_role_share, .content = share}},
        .wanted = imaging_blur_role_picture,
        .expected = unchanged(paint, 0.01F)
    };
}

auto discs(const benchmark::State&) -> Work {
    return {
        .plan = {imaging_blur_plan, imaging_blur_work{.blur = {.radius = {200.0F, 200.0F}, .opening = imaging_blur_opening_even, .softness = 16.0F, .edge = imaging_blur_edge_clamp}, .frame = retina}},
        .given = {{.role = imaging_blur_role_scene, .content = evenly(paint)}},
        .wanted = imaging_blur_role_picture,
        .expected = unchanged(paint, 0.01F)
    };
}

auto smeared(const benchmark::State& state, bool turns, float dispersion) -> Work {
    const auto [width, height] = extent_of(state);
    const auto turning = [width, height](std::uint32_t x, std::uint32_t y) {
        return Texel::of(0.1F * static_cast<float>(height) - 0.2F * static_cast<float>(y), 0.2F * static_cast<float>(x) - 0.1F * static_cast<float>(width), 1.0F);
    };
    std::vector<Given> given{{.role = imaging_blur_role_scene, .content = evenly(paint)}};
    given.insert(given.end(), turns ? 1U : 0U, {.role = imaging_blur_role_motion, .content = turning});
    return {
        .plan =
            {imaging_path_blur_plan,
                imaging_path_blur_work{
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
                }},
        .given = std::move(given),
        .wanted = imaging_blur_role_picture,
        .expected = unchanged(paint, 0.01F)
    };
}

auto correlated(const benchmark::State& state, bool parts) -> Work {
    struct Bank {
        imaging_correlation_filter filter;
        std::vector<float> weights;
        imaging_correlation correlation;
    };

    const auto side = static_cast<std::uint32_t>(state.range(2));
    const auto middle = 0.5F * static_cast<float>(side - 1U);
    const auto cone = [=](std::uint32_t at) {
        const auto row = at / side;
        return parts ? 1.0F : 1.0F + middle - std::hypot(static_cast<float>(at % side) - middle, static_cast<float>(row) - middle) / std::numbers::sqrt2_v<float>;
    };
    auto weights = std::views::indices(side * side) | std::views::transform(cone) | std::ranges::to<std::vector>();
    const auto total = std::ranges::fold_left(weights, 0.0F, std::plus{});
    std::ranges::transform(weights, weights.begin(), [total](float weight) { return weight / total; });
    const auto corner = -static_cast<std::int32_t>(side / 2U);
    const auto bank = std::make_shared<Bank>(Bank{.filter = {.width = side, .height = side, .left = corner, .top = corner}, .weights = std::move(weights)});
    bank->correlation = {
        .filters = &bank->filter,
        .filter_count = 1U,
        .weights = bank->weights.data(),
        .weight_count = bank->weights.size(),
        .joining = imaging_correlation_joining_sum,
        .gain = 1.0F,
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp
    };
    return {
        .plan = {imaging_correlation_plan, std::shared_ptr<const imaging_correlation>{bank, &bank->correlation}},
        .given = {{.role = imaging_correlation_role_picture, .content = evenly(paint)}},
        .wanted = imaging_correlation_role_answer,
        .expected = unchanged(paint, 0.01F)
    };
}

auto outlined(const benchmark::State&) -> Work {
    struct Sheet {
        std::array<imaging_contour_mark, 3> marks{
            {{.kind = imaging_contour_kind_fraction, .limit = 0.0F}, {.kind = imaging_contour_kind_crease, .limit = 0.5548F}, {.kind = imaging_contour_kind_silhouette, .limit = 0.15F}}
        };
        imaging_contour_stroke stroke{.line = {.color = {0.1F, 0.1F, 0.1F, 1.0F}, .width = 2.0F}, .marks = 3U};
        imaging_contours contours{.sheet = {.paper = {1.0F, 1.0F, 1.0F, 1.0F}, .kept = 1.0F}};
    };

    constexpr auto side = 64U;
    constexpr auto ink = 1.0 - 0.1;
    constexpr auto inked = 4.0 / side;
    const auto turned = [](std::uint32_t x, std::uint32_t y) static { return (x / side + y / side) % 2U != 0U; };
    const auto either = [turned](Texel first, Texel second) { return [=](std::uint32_t x, std::uint32_t y) { return turned(x, y) ? first : second; }; };
    const auto meters = either(Texel::of(4.0F, 0.0F, 0.0F), Texel::of(8.0F, 0.0F, 0.0F));
    const auto sheet = std::make_shared<Sheet>();
    sheet->contours.strokes = &sheet->stroke;
    sheet->contours.stroke_count = 1U;
    sheet->contours.marks = sheet->marks.data();
    sheet->contours.mark_count = sheet->marks.size();
    return {
        .plan = {imaging_contours_plan, std::shared_ptr<const imaging_contours>{sheet, &sheet->contours}},
        .given =
            {{.role = imaging_contour_role_depth, .content = meters},
                {.role = imaging_contour_role_guide, .content = either(Texel::of(0.25F, 0.0F, 0.0F), Texel::of(0.5F, 0.0F, 0.0F))},
                {.role = imaging_contour_role_guide + 1U, .content = either(Texel::of(1.0F, 0.0F, 0.0F), Texel::of(0.0F, 0.0F, 1.0F))},
                {.role = imaging_contour_role_guide + 2U, .content = meters}},
        .wanted = imaging_contour_role_drawing,
        .expected = [](std::span<const Texel> texels) static { return std::abs((1.0 - mean_of(texels)) - ink * inked) < 0.5 * ink * inked; }
    };
}

auto toned(const benchmark::State&) -> Work {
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
    const auto frame = std::span{frames}.first(1U);
    const Parameter sides{.name = "side", .values = filter_sides};
    register_plan("imaging/blur/masked", masked, layers);
    register_plan("imaging/blur/disc", discs, layers);
    register_plan("imaging/path_blur/straight", std::bind_back(smeared, false, 0.0F), layers);
    register_plan("imaging/path_blur/parted", std::bind_back(smeared, false, 1.0F), frame);
    register_plan("imaging/path_blur/turning", std::bind_back(smeared, true, 0.0F), frame);
    register_plan("imaging/correlation/whole", std::bind_back(correlated, false), frame, sides);
    register_plan("imaging/correlation/in_lines", std::bind_back(correlated, true), frame, sides);
    register_plan("imaging/contours", outlined, frame);
    register_plan("imaging/local_tone", toned, std::span{frames}.last(1U));
}

}
