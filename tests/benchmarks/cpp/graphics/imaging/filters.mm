#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/filters/blur.h"
#include "graphics/imaging/filters/convolution.h"
#include "graphics/imaging/filters/edges.h"
#include "graphics/imaging/filters/local_tone.h"
#include "graphics/shading/textures.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array layers{Extent{.width = 176U, .height = 88U}, Extent{.width = 3840U, .height = 2160U}, Extent{.width = 7680U, .height = 4320U}};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr imaging_blur_frame retina{.pixel = 0.5F, .reads = 256U, .primaries = shading_color_primaries_display_p3, .exact = 0U};

auto painted(std::uint32_t, std::uint32_t) -> Texel { return texel_of(0.5F, 0.25F, 1.0F); }

auto unchanged(std::span<const Texel> texels) -> bool {
    return std::ranges::all_of(texels, [paint = painted(0U, 0U)](const Texel& texel) {
        return std::ranges::equal(texel.lanes, paint.lanes, [](_Float16 found, _Float16 wanted) static { return std::abs(float{found} - float{wanted}) <= 0.01F * float{wanted}; });
    });
}

auto softened(packed_float2 radius, float softness, bool shared) {
    return [=](const benchmark::State& state) -> Work {
        const auto width = extent_of(state).width;
        std::vector<Given> given{{.role = imaging_blur_role_scene, .texel = painted}};
        given.insert(given.end(), shared ? 1U : 0U, {.role = imaging_blur_role_share, .texel = [width](std::uint32_t x, std::uint32_t) {
                                                         return texel_of(static_cast<float>(x) / static_cast<float>(width), 0.0F, 0.0F);
                                                     }});
        return {
            .planner = graphics::scheduling::planner_of(imaging_blur_plan),
            .record = std::make_shared<const imaging_blur_work>(imaging_blur_work{
                .blur =
                    {.radius = radius,
                        .angle = 0.5235988F,
                        .opening = imaging_blur_opening_even,
                        .softness = softness,
                        .pupil = {},
                        .highlights = 0.0F,
                        .steadiness = 0.0F,
                        .edge = imaging_blur_edge_clamp},
                .frame = retina
            }),
            .picture = imaging_blur_role_picture,
            .given = std::move(given),
            .holds = unchanged
        };
    };
}

auto smeared(bool turning, float dispersion) {
    return [=](const benchmark::State& state) -> Work {
        const auto [width, height] = extent_of(state);
        std::vector<Given> given{{.role = imaging_blur_role_scene, .texel = painted}};
        given.insert(given.end(), turning ? 1U : 0U, {.role = imaging_blur_role_motion, .texel = [width, height](std::uint32_t x, std::uint32_t y) {
                                                          const auto across = static_cast<float>(x) - 0.5F * static_cast<float>(width);
                                                          const auto down = static_cast<float>(y) - 0.5F * static_cast<float>(height);
                                                          return texel_of(-0.2F * down, 0.2F * across, 0.0F);
                                                      }});
        return {
            .planner = graphics::scheduling::planner_of(imaging_path_blur_plan),
            .record = std::make_shared<const imaging_path_blur_work>(imaging_path_blur_work{
                .blur =
                    {.travel = {turning ? 0.0F : 75.0F, 0.0F},
                        .center = {0.5F, 0.5F},
                        .zoom = 0.0F,
                        .spin = 0.0F,
                        .order = 1.0F,
                        .roundness = 1.0F,
                        .shutter = {.seconds = turning ? 1.0F : 0.0F, .opening = 0.1F, .closing = 0.1F, .phase = -0.5F, .readout = {0.0F, 0.0F}},
                        .reach = std::numeric_limits<float>::infinity(),
                        .softness = 16.0F,
                        .dispersion = dispersion,
                        .steadiness = 0.0F,
                        .edge = imaging_blur_edge_clamp},
                .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = 1.0F, .moment = 0.0F, .confident = 0U, .fit = picture_fit_stretched},
                .frame = retina
            }),
            .picture = imaging_blur_role_picture,
            .given = std::move(given),
            .holds = unchanged
        };
    };
}

auto correlated(std::vector<imaging_correlation_filter> filters, std::vector<float> weights, imaging_correlation_joining joining, std::function<bool(std::span<const Texel>)> holds) {
    struct Bank {
        std::vector<imaging_correlation_filter> filters;
        std::vector<float> weights;
        imaging_correlation correlation;
    };

    const auto bank = std::make_shared<Bank>(Bank{.filters = std::move(filters), .weights = std::move(weights), .correlation = {}});
    bank->correlation = {
        .filters = bank->filters.data(),
        .filter_count = bank->filters.size(),
        .weights = bank->weights.data(),
        .weight_count = bank->weights.size(),
        .joining = joining,
        .gain = 1.0F,
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp
    };
    return [bank, holds = std::move(holds)](const benchmark::State&) -> Work {
        return {
            .planner = graphics::scheduling::planner_of(imaging_correlation_plan),
            .record = std::shared_ptr<const void>{bank, &bank->correlation},
            .picture = imaging_correlation_role_answer,
            .given = {{.role = imaging_correlation_role_picture, .texel = painted}},
            .holds = holds
        };
    };
}

constexpr auto square(std::uint32_t side) -> imaging_correlation_filter {
    return {.width = side, .height = side, .left = -static_cast<std::int32_t>(side / 2U), .top = -static_cast<std::int32_t>(side / 2U)};
}

auto cone(std::uint32_t side) -> std::vector<float> {
    const auto middle = 0.5F * static_cast<float>(side - 1U);
    const auto height = [=](std::uint32_t at) { return 1.0F + middle - std::hypot(static_cast<float>(at % side) - middle, static_cast<float>(at / side) - middle) / std::numbers::sqrt2_v<float>; };
    const auto taps = std::views::indices(side * side) | std::views::transform(height);
    const auto total = std::ranges::fold_left(taps, 0.0F, std::plus{});
    return taps | std::views::transform([=](float tap) { return tap / total; }) | std::ranges::to<std::vector>();
}

auto contoured(const benchmark::State&) -> Work {
    constexpr std::uint32_t side = 64U;

    struct Scene {
        std::array<imaging_contour_mark, 3> marks;
        imaging_contour_stroke stroke;
        imaging_contours contours;
    };

    const auto turned = [](std::uint32_t x, std::uint32_t y) static { return (x / side + y / side) % 2U != 0U; };
    const auto scene = std::make_shared<Scene>(Scene{
        .marks = {{{.kind = imaging_contour_kind_fraction, .limit = 0.0F}, {.kind = imaging_contour_kind_crease, .limit = 0.5548F}, {.kind = imaging_contour_kind_silhouette, .limit = 0.15F}}},
        .stroke =
            {.line = {.color = {0.1F, 0.1F, 0.1F, 1.0F}, .width = 2.0F, .meters = 0.0F, .alignment = 0.0F, .wobble = 0.0F, .breaks = 0.0F, .spacing = 0.0F, .seed = 0U},
                .marks = 3U,
                .fields = nullptr},
        .contours = {}
    });
    scene->contours = {
        .strokes = &scene->stroke,
        .stroke_count = 1U,
        .marks = scene->marks.data(),
        .mark_count = scene->marks.size(),
        .sheet = {.lens = {}, .canvas = {}, .paper = {1.0F, 1.0F, 1.0F, 1.0F}, .kept = 1.0F}
    };
    const auto meters = [=](std::uint32_t x, std::uint32_t y) { return texel_of(turned(x, y) ? 4.0F : 8.0F, 0.0F, 0.0F); };
    const auto shown = [](float light) { return [light](const Texel& texel) { return std::abs(float{texel.lanes[0]} - light) <= 0.01F; }; };
    return {
        .planner = graphics::scheduling::planner_of(imaging_contours_plan),
        .record = std::shared_ptr<const void>{scene, &scene->contours},
        .picture = imaging_contour_role_drawing,
        .given =
            {{.role = imaging_contour_role_depth, .texel = meters},
                {.role = imaging_contour_role_guide, .texel = [=](std::uint32_t x, std::uint32_t y) { return texel_of(turned(x, y) ? 0.25F : 0.5F, 0.0F, 0.0F); }},
                {.role = imaging_contour_role_guide + 1U, .texel = [=](std::uint32_t x, std::uint32_t y) { return turned(x, y) ? texel_of(1.0F, 0.0F, 0.0F) : texel_of(0.0F, 0.0F, 1.0F); }},
                {.role = imaging_contour_role_guide + 2U, .texel = meters}},
        .holds = [=](std::span<const Texel> texels) { return std::ranges::any_of(texels, shown(0.1F)) && std::ranges::any_of(texels, shown(1.0F)); }
    };
}

auto toned(const benchmark::State&) -> Work {
    static constexpr std::array detail{Detail_gain{.width = 0.01F, .gain = 0.4F}};
    return {
        .planner = graphics::scheduling::planner_of(imaging_local_tone_plan),
        .record = std::make_shared<const Tone_by_area>(Tone_by_area{
            .tone =
                {.light = {.rgb = rec709_luminance},
                    .pivot = std::log2(0.18F),
                    .contrast = {1.0F, 1.0F},
                    .lift = {1.5F, -2.0F},
                    .reach = 2.0F,
                    .detail = {1.0F, 1.0F},
                    .edge = 1.0F,
                    .noise = 0.02F,
                    .darkest = -9.0F,
                    .brightest = 6.0F},
            .gains = detail.data(),
            .gain_count = detail.size(),
            .area = 0.12F
        }),
        .picture = local_tone_role_picture,
        .given = {{.role = local_tone_role_scene, .texel = painted}},
        .holds = [](std::span<const Texel> texels) static {
            const auto even = [first = float{texels.front().lanes[1]}](const Texel& texel) { return first > 0.0F && std::abs(float{texel.lanes[1]} - first) <= 0.02F * first; };
            return std::ranges::all_of(texels, even);
        }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_filters(const std::expected<std::shared_ptr<Bench_context>, std::string>&) -> void {
    const auto add = [](const std::string& name, std::function<Work(const benchmark::State&)> stated) { sized(register_plan(name, std::move(stated)), layers); };
    add("imaging/blur/even", softened({24.0F, 24.0F}, 0.42F, false));
    add("imaging/blur/masked", softened({200.0F, 200.0F}, 0.42F, true));
    add("imaging/blur/stretched", softened({200.0F, 10.0F}, 0.42F, false));
    add("imaging/blur/along", softened({200.0F, 0.0F}, 0.42F, false));
    add("imaging/blur/disc", softened({200.0F, 200.0F}, 16.0F, false));
    add("imaging/path_blur/straight", smeared(false, 0.0F));
    add("imaging/path_blur/parted", smeared(false, 1.0F));
    add("imaging/path_blur/turning", smeared(true, 0.0F));
    std::ranges::for_each(std::array{3U, 9U, 15U}, [&](std::uint32_t side) {
        add("imaging/correlation/square/" + std::to_string(side), correlated({square(side)}, cone(side), imaging_correlation_joining_sum, unchanged));
        add("imaging/correlation/parted/" + std::to_string(side),
            correlated({square(side)}, std::vector(std::size_t{side} * side, 1.0F / static_cast<float>(side * side)), imaging_correlation_joining_sum, unchanged));
    });
    add("imaging/correlation/gradients",
        correlated({square(3U), square(3U)},
            {-3.0F, 0.0F, 3.0F, -10.0F, 0.0F, 10.0F, -3.0F, 0.0F, 3.0F, -3.0F, -10.0F, -3.0F, 0.0F, 0.0F, 0.0F, 3.0F, 10.0F, 3.0F},
            imaging_correlation_joining_norm,
            [](std::span<const Texel> texels) static { return std::ranges::all_of(texels, [](const Texel& texel) static { return std::abs(float{texel.lanes[0]}) <= 0.02F; }); }));
    add("imaging/contours/parted", contoured);
    add("imaging/local_tone", toned);
}

}
