#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "bench/metric.hpp"
#include "bench/results.hpp"
#include "bench/runner.hpp"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/point_spread.h"
}

namespace bench::imaging {

namespace {

using graphics::scheduling::Bound;
using graphics::scheduling::Executor;
using graphics::scheduling::Failure;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> blur_limits{2, 8};
constexpr std::array star_sizes{Extent{.width = 129U, .height = 129U}, Extent{.width = 513U, .height = 513U}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel {
    std::array<_Float16, 4> lanes;
};

struct Given {
    std::uint32_t role;
    std::function<Texel(std::uint32_t, std::uint32_t)> texel;
};

struct Work {
    scheduling_planner planner;
    std::variant<imaging_defocus_shot, imaging_diffraction> record;
    std::uint32_t picture;
    std::vector<Given> given;
    std::function<bool(std::span<const Texel>)> holds;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto texel_of(float red, float green, float blue) -> Texel { return {{static_cast<_Float16>(red), static_cast<_Float16>(green), static_cast<_Float16>(blue), _Float16{1}}}; }

auto picture_of(id<MTLDevice> _Nonnull device, Extent extent) -> id<MTLTexture> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:extent.width height:extent.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModeShared;
    descriptor.usage = sampled_usage;
    return [device newTextureWithDescriptor:descriptor];
}

auto picture_of(id<MTLDevice> _Nonnull device, Extent extent, const Given& given) -> id<MTLTexture> {
    const id<MTLTexture> picture = picture_of(device, extent);
    const auto texels = std::views::indices(extent.pixels())
                        | std::views::transform([&](std::size_t at) { return given.texel(static_cast<std::uint32_t>(at % extent.width), static_cast<std::uint32_t>(at / extent.width)); })
                        | std::ranges::to<std::vector>();
    [picture replaceRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:extent.width * sizeof(Texel)];
    return picture;
}

auto texels_in(id<MTLTexture> picture, Extent extent) -> std::vector<Texel> {
    std::vector<Texel> texels(extent.pixels());
    [picture getBytes:texels.data() bytesPerRow:extent.width * sizeof(Texel) fromRegion:MTLRegionMake2D(0U, 0U, extent.width, extent.height) mipmapLevel:0U];
    return texels;
}

auto defocused(Extent extent, float limit, std::function<float(std::uint32_t, std::uint32_t)> distance) -> Work {
    const auto scene = texel_of(0.5F, 0.25F, 1.0F);
    return {
        .planner = reinterpret_cast<scheduling_planner>(imaging_defocus_plan),
        .record =
            imaging_defocus_shot{
                .fields = nullptr,
                .defocus =
                    {.lens =
                            {.projection = default_projection(extent),
                                .focus = {.focal_length = 0.085F, .f_number = 1.4F, .sensor_height = 0.024F, .distance = 2.0F},
                                .pupil = {.iris = {.blades = 9, .roundness = 0.5F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.5F}},
                        .glass = {.closing = 1.0F},
                        .strength = {1.0F, 1.0F},
                        .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
                        .limit = limit,
                        .detail = 8.0F,
                        .border = metal_wrap_mode_code_clamp}
            },
        .picture = imaging_defocus_role_picture,
        .given =
            {{.role = imaging_defocus_role_scene, .texel = [scene](std::uint32_t, std::uint32_t) { return scene; }},
                {.role = imaging_defocus_role_depth, .texel = [distance = std::move(distance)](std::uint32_t x, std::uint32_t y) { return texel_of(distance(x, y), 0.0F, 0.0F); }}},
        .holds = [scene](std::span<const Texel> texels) {
            return std::ranges::all_of(texels, [&](const Texel& texel) {
                return std::ranges::equal(texel.lanes, scene.lanes, [](_Float16 found, _Float16 wanted) { return std::abs(float{found} - float{wanted}) <= 0.02F * float{wanted}; });
            });
        }
    };
}

auto hand_over_ground(const benchmark::State& state) -> Work {
    const Extent extent = extent_of(state);
    return defocused(extent, 0.01F * static_cast<float>(state.range(2)), [extent](std::uint32_t x, std::uint32_t y) {
        const auto across = 2.0F * static_cast<float>(x) / static_cast<float>(extent.width) - 1.0F;
        const auto down = 2.0F * static_cast<float>(y) / static_cast<float>(extent.height) - 1.0F;
        const bool hand = std::hypot(across, down - 0.5F) < 0.25F;
        return hand ? 0.5F : down > 0.01F ? 1.5F / down : 60000.0F;
    });
}

auto wall_in_focus(const benchmark::State& state) -> Work {
    return defocused(extent_of(state), 0.01F * static_cast<float>(state.range(2)), [](std::uint32_t, std::uint32_t) static { return 2.0F; });
}

auto starred(float dust) {
    return [dust](const benchmark::State&) -> Work {
        return {
            .planner = reinterpret_cast<scheduling_planner>(imaging_diffraction_plan),
            .record =
                imaging_diffraction{
                    .iris = {.blades = 6, .rotation = 0.2F, .roundness = 0.25F, .squeeze = 1.0F, .circumradius = 1.0F},
                    .glass = {.closing = 1.0F, .dust = dust, .speck = 0.05F, .seed = default_seed(0U)},
                    .radius = 3.0F,
                    .dispersion = 1.0F,
                    .gamut = rec709_gamut
                },
            .picture = imaging_diffraction_role_picture,
            .given = {},
            .holds = [](std::span<const Texel> texels) static {
                const auto light = std::ranges::fold_left(texels, 0.0, [](double held, const Texel& texel) static { return held + static_cast<double>(texel.lanes[1]); });
                return light > 0.9 && light < 1.03;
            }
        };
    };
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto opened(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const auto path = test::metal::companion_library().string();
    const scheduling_shaders shaders{.path = path.c_str(), .bytes = nullptr, .size = 0U};
    return Queue::open([device newMTL4CommandQueue], { .shaders = std::span{&shaders, 1U} });
}

auto planned(benchmark::State& state, const std::function<Work(const benchmark::State&)>& stated) -> void {
    @autoreleasepool {
        const auto work = std::invoke(stated, std::as_const(state));
        const Extent extent = extent_of(state);
        const auto measured = test::metal::default_device().transform_error(described).and_then([&](id<MTLDevice> device) {
            return opened(device).transform_error(&Failure::message).and_then([&](const std::shared_ptr<Queue>& queue) {
                const Executor executor{queue};
                const auto result = picture_of(device, extent);
                std::vector<Bound> bound(std::ranges::fold_left(work.given, work.picture, [](std::uint32_t most, const Given& given) static { return std::max(most, given.role); }) + 1U);
                std::ranges::for_each(work.given, [&](const Given& given) { bound[given.role].resource = picture_of(device, extent, given); });
                bound[work.picture].resource = result;
                const Operation operation{
                    .planner = work.planner,
                    .record = work.record.visit([](const auto& record) static -> const void* { return &record; }),
                    .request =
                        {.width = extent.width,
                            .height = extent.height,
                            .held = std::ranges::fold_left(work.given, std::uint64_t{}, [](std::uint64_t bits, const Given& given) static { return bits | (1ULL << given.role); }),
                            .wanted = 1ULL << work.picture},
                    .resources = bound
                };
                auto submit = [&] {
                    const double before = queue->usage().seconds;
                    return executor.run(std::span{&operation, 1U}).transform_error(&Failure::message).transform([&, before] { return queue->usage().seconds - before; });
                };
                return settle(submit).and_then([&](double) { return measure_gpu(state, 1, submit); }).transform([&] {
                    state.counters["gpu_peak_bytes"] = benchmark::Counter{static_cast<double>(queue->usage().peak)};
                    return work.holds(texels_in(result, extent));
                });
            });
        });
        record_digest(state, digest(std::array{state.range(0), state.range(1), std::int64_t{work.picture}}));
        verify(state, measured.value_or(false), measured.error_or("The picture lost or gained light"));
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_focus(const std::expected<std::shared_ptr<Bench_context>, std::string>&) -> void {
    describe("imaging", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    const Parameter limits{.name = "limit", .values = blur_limits};
    const auto add = [](const std::string& name, std::function<Work(const benchmark::State&)> stated) -> benchmark::Benchmark& {
        return *benchmark::RegisterBenchmark(name, planned, std::move(stated));
    };
    sized(add("imaging/defocus/hand_over_ground", hand_over_ground), resolutions, limits);
    sized(add("imaging/defocus/in_focus", wall_in_focus), resolutions, limits);
    sized(add("imaging/diffraction/blades", starred(0.0F)), star_sizes);
    sized(add("imaging/diffraction/dusty", starred(0.1F)), star_sizes);
}

}
