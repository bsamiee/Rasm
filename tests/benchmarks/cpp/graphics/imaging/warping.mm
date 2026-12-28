#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/parameter.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/warping/maps.h"
#include "graphics/imaging/warping/pixel_sort.h"
#include "graphics/imaging/warping/resampling.h"
#include "graphics/imaging/warping/strokes.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 3> moment_counts{1, 4, 16};
constexpr std::array<std::int64_t, 2> plane_counts{1, 4};
constexpr std::array<std::int64_t, 3> stroke_counts{1, 64, 8192};
constexpr std::array scans{Extent{.width = 3840U, .height = 2160U}, Extent{.width = 7680U, .height = 4320U}, Extent{.width = 16'384U, .height = 16'384U}};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Chain : std::uint8_t { homography, reduction, turbulence, panorama };

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto map_of(Warp_map_code kind) noexcept -> Warp_map { return {.kind = kind, .share = 1.0F}; }

auto placed(float scale, float right, float down) -> std::vector<std::byte> {
    return record_bytes(
        Warp_homography{.map = map_of(warp_map_code_homography), .matrix = {.rows = {{scale, -0.02F, 0.0F, 0.0F}, {0.02F, scale, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {right, down, 0.0F, 1.0F}}}});
}

auto maps_of(Chain chain, Extent extent, float phase) -> std::vector<std::byte> {
    switch (chain) {
    case Chain::homography:
        return placed(0.98F, 4.0F * phase, 3.0F * phase);
    case Chain::reduction:
        return placed(5.0F, 4.0F * phase, 3.0F * phase);
    case Chain::turbulence:
        return record_bytes(Warp_turbulence{.map = map_of(warp_map_code_turbulence), .source = default_noise(), .amount = {0.05F * phase, 0.05F * phase}, .seed = default_seed(0U)});
    case Chain::panorama: {
        const float half_angle = (phase - 1.0F) * std::numbers::pi_v<float> / 36.0F;
        return concat_records(std::array{
            record_bytes(Warp_lens{
                .map = map_of(warp_map_code_lens),
                .output = default_projection(extent, shading_camera_projection_fisheye, {}, 0.5F),
                .input = default_projection(extent, shading_camera_projection_rectilinear),
                .turn = {0.0F, std::sin(half_angle), 0.0F, std::cos(half_angle)}
            }),
            record_bytes(Warp_polar{.map = map_of(warp_map_code_polar), .center = {0.5F, 0.5F}, .unrolling = warp_unrolling_disc})
        });
    }
    }
    std::unreachable();
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto warp_workload(const Compute_harness& harness, const benchmark::State& state, Chain chain, bool several) -> std::expected<Gpu_workload, Compute_error> {
    constexpr std::array contents{warp_content_color, warp_content_depth, warp_content_normal, warp_content_averaged};
    const Extent extent = extent_of(state);
    const auto varied = static_cast<std::uint32_t>(state.range(2));
    const auto moments = several ? 1U : varied;
    const auto planes = several ? varied : 1U;
    const Warp_sampling sampling{
        .sampling = metal_sampling_code_linear,
        .reach = 1,
        .across = metal_wrap_mode_code_clamp,
        .down = metal_wrap_mode_code_clamp,
        .share = 1.0F,
        .axis = {0.5F, 0.5F},
        .sides = warp_sides_both,
        .taps = 64U,
        .shutter = {.seconds = 0.02F},
        .moments = moments,
        .frames = 1U
    };
    const auto shown = [&](std::uint32_t moment) { return record_bytes(maps_of(chain, extent, 1.0F + (0.25F * static_cast<float>(moment)))); };
    const auto exposure = concat_records(std::views::indices(moments) | std::views::transform(shown) | std::ranges::to<std::vector>());
    const auto bytes = record_bytes(sampling, exposure);
    const auto packed = std::ranges::fold_right(contents | std::views::take(planes), 0U, [](Warp_content content, std::uint32_t held) static { return (held << 4U) | content; });
    const auto output = [&](std::uint32_t) { return plane_of(harness, extent, MTLPixelFormatRGBA32Float); };
    return harness.upload(std::span{bytes}.subspan(sizeof(metal_step_header))).and_then([&](id<MTLBuffer> record) {
        return data::outcomes::traverse(std::views::indices(planes), output).and_then([&](const std::vector<id<MTLTexture>>& outputs) {
            return sampled_workload(harness, extent, outputs.front(), {.alpha = metal_pixel_alpha_premultiplied}, [&](id<MTLTexture> source) -> test::metal::Step {
                const std::vector frames(planes, Warp_frame{.picture = table_handle(source)});
                const id<MTLBuffer> rows = [harness.device() newBufferWithBytes:frames.data() length:frames.size() * sizeof(Warp_frame) options:MTLResourceStorageModeShared];
                const auto bound = [&](std::uint32_t index) { return test::metal::Texture_binding{.index = index, .texture = outputs[index]}; };
                return test::metal::Dispatch{
                    .entry = "imaging_warp",
                    .grid = MTLSizeMake(extent.width, extent.height, 1U),
                    .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = rows}},
                    .textures = std::views::indices(planes) | std::views::transform(bound) | std::ranges::to<std::vector>(),
                    .indirect_resources = {source},
                    .constants = {{.index = warp_constant_contents, .value = packed}, {.index = warp_constant_followed, .value = false}}
                };
            });
        });
    });
}

auto strokes_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const auto laid = [count](std::uint32_t stroke) {
        const float along = (static_cast<float>(stroke) + 0.5F) / static_cast<float>(count);
        const float angle = 2.3999632F * static_cast<float>(stroke);
        return Warp_stroke{
            .center = {0.5F + (0.45F * std::sqrt(along) * std::cos(angle)), 0.5F + (0.45F * std::sqrt(along) * std::sin(angle))}, .travel = {0.01F, -0.01F}, .radius = 0.05F, .falloff = 2.0F
        };
    };
    const Warp_brushwork brushwork{.width = extent.width, .height = extent.height, .count = count, .kept = 1.0F};
    return harness.upload(std::views::single(brushwork)).and_then([&](id<MTLBuffer> record) {
        return harness.upload(std::views::indices(count) | std::views::transform(laid) | std::ranges::to<std::vector>()).and_then([&](id<MTLBuffer> strokes) {
            return filter_of(harness,
                extent,
                {.entry = "imaging_warp_strokes",
                    .buffers = {{.index = 0, .buffer = record}, {.index = 1, .buffer = strokes}},
                    .threadgroup = MTLSizeMake(8U, 8U, 1U),
                    .constants = {{.index = warp_constant_freezing, .value = false}}},
                {.content = Content::flat});
        });
    });
}

auto sort_work(const benchmark::State& state, bool follows) -> Work {
    static constexpr motion_field drift{.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = 1.0F, .moment = 0.0F, .confident = 1U, .fit = picture_fit_stretched};
    static constexpr auto grain = [](std::uint32_t x, std::uint32_t y) static { return (37U * x + 53U * y) % 101U; };
    static constexpr float steps = 128.0F;
    const auto width = extent_of(state).width;
    std::vector<Given> given{{.role = imaging_sort_role_scene, .texel = [](std::uint32_t x, std::uint32_t y) static {
                                  const float light = static_cast<float>(grain(x, y)) / steps;
                                  return texel_of(light, light, light);
                              }}};
    given.insert(given.end(), follows ? 1U : 0U, {.role = imaging_sort_role_motion, .texel = [](std::uint32_t, std::uint32_t) static { return texel_of(1.0F, 4.0F, 1.0F); }});
    return {
        .planner = graphics::scheduling::planner_of(imaging_sort_plan),
        .record = std::make_shared<const imaging_sort>(imaging_sort{
            .spans =
                {.measure = imaging_measure_light,
                    .encoding = {},
                    .light = {.rgb = rec709_luminance},
                    .stops = 0U,
                    .low = 0.0F,
                    .high = 1.0F,
                    .margin = 0.0F,
                    .descending = 0U,
                    .jitter = 0.0F,
                    .length = 0U,
                    .raggedness = 0.0F,
                    .angle = 0.4F,
                    .share = 1.0F,
                    .seed = {}},
            .motion = follows ? &drift : nullptr,
            .hold = 0.0F,
            .interval = 0.0F
        }),
        .picture = imaging_sort_role_picture,
        .given = std::move(given),
        .holds = [=](std::span<const Texel> texels) {
            const auto found = texels | std::views::transform([](const Texel& texel) static { return static_cast<std::uint64_t>(float{texel.lanes[0]} * steps); });
            const auto wanted = std::views::indices(texels.size())
                                | std::views::transform([width](std::size_t at) { return std::uint64_t{grain(static_cast<std::uint32_t>(at % width), static_cast<std::uint32_t>(at / width))}; });
            return follows ? std::ranges::max(found) <= 100U : std::ranges::fold_left(found, std::uint64_t{}, std::plus{}) == std::ranges::fold_left(wanted, std::uint64_t{}, std::plus{});
        }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_warping(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array chains{
        std::pair{"imaging/warping/homography", Chain::homography},
        std::pair{"imaging/warping/reduction", Chain::reduction},
        std::pair{"imaging/warping/turbulence", Chain::turbulence},
        std::pair{"imaging/warping/panorama", Chain::panorama}
    };
    std::ranges::for_each(chains, [&](const auto& row) {
        const auto [name, chain] = row;
        register_workload(context, name, std::bind_back(warp_workload, chain, false), Parameter{.name = "moments", .values = moment_counts});
    });
    register_workload(context, "imaging/warping/together", std::bind_back(warp_workload, Chain::panorama, true), Parameter{.name = "planes", .values = plane_counts});
    register_workload(context, "imaging/warping/strokes", strokes_workload, Parameter{.name = "strokes", .values = stroke_counts});
    sized(register_plan("imaging/warping/sort/lines", std::bind_back(sort_work, false)), scans);
    sized(register_plan("imaging/warping/sort/field", std::bind_back(sort_work, true)), std::span{scans}.first(2U));
}

}
