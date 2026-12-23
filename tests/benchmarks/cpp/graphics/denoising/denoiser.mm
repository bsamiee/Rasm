#if !__has_feature(objc_arc)
#error "Denoising benchmarks compile with -fobjc-arc"
#endif

#include "graphics/denoising/denoiser.h"

#import <Foundation/NSArray.h>
#import <Foundation/NSObject.h>
#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/types.h>
#include <simd/conversion.h>
#include <simd/geometry.h>
#include <simd/vector_make.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/metric.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "graphics/denoising/interface_digest.h"
#include "metal/buffer.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using test::metal::buffer_span;
using test::metal::Gpu_interval;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t denoising_seed = 0x51A0'2026U;
constexpr std::size_t alternating_frames = 2U;

constexpr auto resolutions = std::to_array<Extent>({{.width = 512U, .height = 512U}, {.width = 1920U, .height = 1080U}, {.width = 3840U, .height = 2160U}});

// --- [TYPES] ---------------------------------------------------------------------------

struct Fixture_spec {
    metal_pixel_format format{metal_pixel_format_float4};
    metal_denoise_kind kind{metal_denoise_kind_beauty};
    metal_denoise_quality quality{metal_denoise_quality_fast};
    bool guided{kind == metal_denoise_kind_beauty};
};

struct Surface {
    simd_float4 clean;
    simd_float4 albedo;
    simd_float4 normal;
    float noise;
};

struct Frame {
    metal_denoise_request request;
    double initial_mse;
};

struct Scene {
    std::vector<simd_float4> clean;
    std::vector<Frame> frames;
    std::vector<id<MTLBuffer>> planes;
};

struct Oracle {
    std::uint64_t digest;
    double denoised_mse;
};

struct Queue_timing {
    Gpu_interval gpu{.start = std::numeric_limits<double>::infinity(), .end = 0.0};
    Gpu_interval schedule{gpu};
    double stall_seconds{};
    std::size_t passes{};
};

struct In_flight {
    NSArray<id<MTLCommandBuffer>>* _Nonnull commands;
    double encode_ns;
};

}

}

@interface DNOCapturingQueue : NSObject
- (instancetype _Nonnull)initWithQueue:(id<MTLCommandQueue> _Nonnull)queue;
- (NSArray<id<MTLCommandBuffer>>* _Nonnull)drainCommands;
@end

@interface DNOCapturingQueue ()
@property (nonatomic, strong) id<MTLCommandQueue> upstream;
@property (nonatomic, strong) NSMutableArray<id<MTLCommandBuffer>>* commands;
@end

@implementation DNOCapturingQueue

- (instancetype)initWithQueue:(id<MTLCommandQueue>)queue {
    self = [super init];
    self.upstream = queue;
    self.commands = [NSMutableArray new];
    return self;
}

- (id<MTLCommandBuffer>)captured:(id<MTLCommandBuffer>)command {
    const auto capture = [&] {
        [self.commands addObject:command];
        return command;
    };
    return command == nil ? nil : capture();
}

- (NSArray<id<MTLCommandBuffer>>*)drainCommands {
    NSArray<id<MTLCommandBuffer>>* const drained = self.commands;
    self.commands = [NSMutableArray new];
    return drained;
}

- (id<MTLCommandBuffer>)commandBuffer {
    return [self captured:[self.upstream commandBuffer]];
}

- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor*)descriptor {
    return [self captured:[self.upstream commandBufferWithDescriptor:descriptor]];
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {
    return [self captured:[self.upstream commandBufferWithUnretainedReferences]];
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return [self.upstream respondsToSelector:selector] ? self.upstream : [super forwardingTargetForSelector:selector];
}

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.upstream respondsToSelector:selector];
}

- (BOOL)conformsToProtocol:(Protocol*)protocol {
    return [super conformsToProtocol:protocol] || [self.upstream conformsToProtocol:protocol];
}

@end

namespace bench {

namespace {

template <auto Operation>
auto call(std::string_view fallback, auto... arguments) -> std::expected<void, std::string> {
    std::unique_ptr<const metal_error, std::constant_wrapper<metal_error_destroy>> error;
    const auto status = Operation(arguments..., std::out_ptr(error));
    return status == metal_status_done ? std::expected<void, std::string>{} : std::unexpected{std::string{error ? metal_error_message_read(error.get()) : fallback}};
}

struct Session {
    DNOCapturingQueue* _Nonnull queue;
    std::unique_ptr<metal_denoiser, std::constant_wrapper<metal_denoiser_destroy>> denoiser{};

    auto submit(const metal_denoise_request& request) const {
        @autoreleasepool {
            auto submitted = call<metal_denoiser_execute>("metal_denoiser_execute failed", denoiser.get(), &request);
            NSArray<id<MTLCommandBuffer>>* const commands = [queue drainCommands];
            return std::move(submitted).transform([commands] { return commands; });
        }
    }

    auto sync() const { return call<metal_denoiser_sync>("metal_denoiser_sync failed", denoiser.get()); }
};

struct Fixture {
    Scene scene;
    Session session;
    std::vector<Oracle> expected{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto nanoseconds(std::chrono::steady_clock::duration elapsed) noexcept -> double { return std::chrono::duration<double, std::nano>{elapsed}.count(); }

constexpr auto wall_albedo(float across) noexcept -> std::array<float, 3> {
    return across < 0.22F ? std::array{0.78F, 0.24F, 0.20F} : across > 0.78F ? std::array{0.22F, 0.74F, 0.30F} : std::array{0.68F, 0.66F, 0.62F};
}

auto surface_of(float across, float down) noexcept -> Surface {
    const float dx = (across * 2.0F) - 1.0F;
    const float dy = (down * 2.0F) - 1.0F;
    const bool sphere = ((dx * dx) + (dy * dy)) < 0.25F;
    const bool floor = !sphere && down > 0.72F;
    const float nx = sphere ? dx * 2.0F : 0.0F;
    const float ny = sphere ? dy * 2.0F : (floor ? 1.0F : 0.0F);
    const float nz = sphere ? std::sqrt(std::ranges::max(0.01F, 1.0F - (nx * nx) - (ny * ny))) : (floor ? 0.0F : 1.0F);
    const float inverse_norm = 1.0F / std::sqrt((nx * nx) + (ny * ny) + (nz * nz));
    const std::array<float, 3> albedo = sphere ? std::array{0.82F, 0.76F, 0.68F} : wall_albedo(across);
    const float key = std::ranges::max(0.12F, (nx * 0.45F) + (ny * 0.62F) + (nz * 0.64F));
    const float light = (std::fabs(dx) < 0.22F && down < 0.14F) ? 3.2F : 0.0F;
    return Surface{
        .clean = {(albedo[0] * key * 1.45F) + light, (albedo[1] * key * 1.38F) + (light * 0.94F), (albedo[2] * key * 1.25F) + (light * 0.82F), 1.0F},
        .albedo = {albedo[0], albedo[1], albedo[2], 1.0F},
        .normal = {nx * inverse_norm, ny * inverse_norm, nz * inverse_norm, 0.0F},
        .noise = 0.26F * (0.4F + (0.6F * key))
    };
}

auto target_texel(const Surface& surface, metal_denoise_kind kind) noexcept -> simd_float4 {
    switch (kind) {
    case metal_denoise_kind_beauty:
    case metal_denoise_kind_lightmap:
        return surface.clean;
    case metal_denoise_kind_albedo:
        return surface.albedo;
    case metal_denoise_kind_normal:
        return simd_make_float4(surface.normal.xyz, 1.0F);
    }
    return surface.clean;
}

auto squared_error(simd_float4 actual, simd_float4 target) noexcept -> double { return simd_length_squared(simd_double(actual.xyz) - simd_double(target.xyz)); }

constexpr auto pixel_bytes(metal_pixel_format format) noexcept -> std::size_t { return format == metal_pixel_format_half4 ? sizeof(simd_half4) : sizeof(simd_float4); }

auto timing_of(NSArray<id<MTLCommandBuffer>>* _Nonnull commands, double previous_end) -> std::expected<Queue_timing, std::string> {
    const auto widened = [](Gpu_interval held, Gpu_interval next) static { return Gpu_interval{.start = std::min(held.start, next.start), .end = std::max(held.end, next.end)}; };
    const auto valid = [](Gpu_interval interval) static { return interval.start > 0.0 && interval.end > interval.start && std::isfinite(interval.end); };
    const auto submitted = std::views::indices(commands.count);
    const auto folded = std::ranges::fold_left(submitted, Queue_timing{}, [&](Queue_timing held, NSUInteger index) {
        const auto command = commands[index];
        [command waitUntilCompleted];
        const Gpu_interval gpu{.start = command.GPUStartTime, .end = command.GPUEndTime};
        const Gpu_interval schedule{.start = command.kernelStartTime, .end = command.kernelEndTime};
        const bool complete = command.status == MTLCommandBufferStatusCompleted && valid(gpu) && valid(schedule);
        const double end = std::max(previous_end, held.gpu.end);
        const double gap = end > 0.0 ? std::max(0.0, gpu.start - end) : 0.0;
        return Queue_timing{
            .gpu = widened(held.gpu, gpu), .schedule = widened(held.schedule, schedule), .stall_seconds = held.stall_seconds + gap, .passes = held.passes + static_cast<std::size_t>(complete)
        };
    });
    return folded.passes == 0U || folded.passes != submitted.size() ? std::unexpected{std::string{"OIDN command buffers failed, are missing, or reported no GPU interval"}}
           : folded.gpu.start < previous_end                        ? std::unexpected{std::string{"OIDN command buffers of consecutive frames overlapped, so their GPU intervals stretch each other"}}
                                                                    : std::expected<Queue_timing, std::string>{folded};
}

// --- [FIXTURES] ------------------------------------------------------------------------

auto scene_of(id<MTLDevice> _Nonnull device, Extent extent, Fixture_spec spec) -> std::expected<Scene, std::string> {
    struct Exposure {
        std::span<std::byte> bytes;
        Deterministic_lcg noise;
        double squared{};
    };

    const std::size_t pixels = extent.pixels();
    const std::size_t plane_bytes = pixels * pixel_bytes(spec.format);
    constexpr std::array guides{&Surface::albedo, &Surface::normal};
    const auto guide_count = spec.guided ? guides.size() : 0UZ;
    const auto plane_count = 1UZ + alternating_frames + guide_count;
    return test::metal::collected(std::views::indices(plane_count), [device, plane_bytes](std::size_t) -> std::expected<id<MTLBuffer>, std::string> {
        const id<MTLBuffer> plane = [device newBufferWithLength:plane_bytes options:MTLResourceStorageModeShared];
        return plane != nil && buffer_span<const std::byte>(plane).size() == plane_bytes ? std::expected<id<MTLBuffer>, std::string>{plane}
                                                                                         : std::unexpected{std::string{"Cannot allocate shared HDR and AOV buffers"}};
    }).transform([&](std::vector<id<MTLBuffer>> planes) {
        std::ranges::fill(buffer_span<std::byte>(planes.front()), std::byte{});
        const auto auxiliary = std::span{planes}.subspan(1UZ, guide_count);
        const auto destinations = auxiliary | std::views::transform(buffer_span<std::byte>) | std::ranges::to<std::vector>();
        const auto colors = std::span{planes}.last<alternating_frames>();
        auto exposures = std::views::indices(colors.size()) | std::views::transform([&](std::size_t frame) {
            const auto seed = denoising_seed ^ static_cast<std::uint32_t>(frame * 0x9E37U) ^ ((extent.width * 31U) + extent.height);
            return Exposure{.bytes = buffer_span<std::byte>(colors[frame]), .noise = Deterministic_lcg{seed}};
        }) | std::ranges::to<std::vector>();
        std::vector<simd_float4> clean(pixels);
        const auto step = [](std::uint32_t length) static { return length > 1U ? 1.0F / static_cast<float>(length - 1U) : 1.0F; };
        const float across_step = step(extent.width);
        const float down_step = step(extent.height);
        const bool unit_range = spec.kind == metal_denoise_kind_albedo;
        const auto encode = [format = spec.format](simd_float4 values, auto store) { return format == metal_pixel_format_half4 ? store(simd_half(values)) : store(values); };
        std::ranges::for_each(std::views::indices(pixels), [&](std::size_t at) {
            const auto write = [at](std::span<std::byte> bytes, const auto& texel) {
                const auto encoded = std::as_bytes(std::span{&texel, 1UZ});
                std::ranges::copy(encoded, bytes.subspan(at * encoded.size(), encoded.size()).begin());
            };
            const auto row = at / extent.width;
            const auto surface = surface_of(static_cast<float>(at % extent.width) * across_step, static_cast<float>(row) * down_step);
            const auto truth = target_texel(surface, spec.kind);
            clean[at] = truth;
            std::ranges::for_each(std::views::zip(destinations, guides), [&](const auto& guide) {
                const auto& [bytes, field] = guide;
                encode(surface.*field, [&](const auto& texel) { write(bytes, texel); });
            });
            std::ranges::for_each(exposures, [&](Exposure& exposure) {
                const auto noisy_of = [&](float level) {
                    const float raw = level + (static_cast<float>(exposure.noise.next_signed_unit()) * surface.noise);
                    return unit_range ? std::clamp(raw, 0.0F, 1.0F) : std::ranges::max(0.0F, raw);
                };
                const simd_float4 noisy{noisy_of(truth.x), noisy_of(truth.y), noisy_of(truth.z), 1.0F};
                exposure.squared += encode(noisy, [&](const auto& texel) {
                    write(exposure.bytes, texel);
                    return squared_error(simd_float(texel), truth);
                });
            });
        });
        const auto plane = [format = spec.format](
                               id<MTLBuffer> _Nullable buffer) { return metal_denoise_plane{.buffer = (__bridge void*)buffer, .byte_offset = 0U, .row_bytes = 0U, .format = format, .reserved = 0U}; };
        const auto frame = [&](id<MTLBuffer> color, const Exposure& exposure) {
            const metal_denoise_request request{
                .image = plane(color),
                .output = plane(planes.front()),
                .albedo = plane(spec.guided ? auxiliary.front() : nil),
                .normal = plane(spec.guided ? auxiliary.back() : nil),
                .width = extent.width,
                .height = extent.height,
                .input_scale = 0.0F,
                .kind = spec.kind,
                .quality = spec.quality,
                .flags = spec.guided ? metal_denoise_flags_clean_aux : metal_denoise_flags_none,
                .memory_budget_mib = std::numeric_limits<std::uint32_t>::max(),
                .reserved = 0U
            };
            return Frame{.request = request, .initial_mse = exposure.squared / static_cast<double>(pixels * simd::traits<simd_float3>::count)};
        };
        auto frames = std::views::zip_transform(frame, colors, exposures) | std::ranges::to<std::vector>();
        return Scene{.clean = std::move(clean), .frames = std::move(frames), .planes = std::move(planes)};
    });
}

auto session_of(id<MTLDevice> _Nonnull device) -> std::expected<Session, std::string> {
    @autoreleasepool {
        const id<MTLCommandQueue> queue = [device newCommandQueue];
        const auto open = [&] {
            Session session{.queue = [[DNOCapturingQueue alloc] initWithQueue:static_cast<id<MTLCommandQueue> _Nonnull>(queue)]};
            const auto created = call<metal_denoiser_create>("metal_denoiser_create failed", DENOISING_INTERFACE_DIGEST, (__bridge void*)session.queue, std::out_ptr(session.denoiser));
            return created.transform([&] { return std::move(session); });
        };
        return queue != nil ? open() : std::unexpected{std::string{"Cannot create a Metal command queue for OIDN"}};
    }
}

auto oracle_of(const Scene& scene, const Frame& frame) -> std::expected<Oracle, std::string> {
    const auto bytes = buffer_span<const std::byte>(scene.planes.front());
    const auto format = frame.request.output.format;
    const auto read = [&] -> std::expected<Oracle, std::string> {
        std::vector<simd_float4> output(scene.clean.size());
        const auto widen = [&] {
            std::ranges::transform(std::views::indices(output.size()), output.begin(), [&](std::size_t pixel) {
                simd_half4 half{};
                std::ranges::copy(bytes.subspan(pixel * sizeof(half), sizeof(half)), std::as_writable_bytes(std::span{&half, 1UZ}).begin());
                return simd_float(half);
            });
        };
        const auto copy = [&] { std::ranges::copy(bytes, std::as_writable_bytes(std::span{output}).begin()); };
        format == metal_pixel_format_half4 ? widen() : copy();
        const double squared = std::ranges::fold_left(std::views::zip_transform(squared_error, output, scene.clean), 0.0, std::plus{});
        const Oracle oracle{.digest = digest(output), .denoised_mse = squared / static_cast<double>(output.size() * simd::traits<simd_float3>::count)};
        const bool finite = std::ranges::all_of(output, [](simd_float4 pixel) static { return std::isfinite(pixel.w); }) && std::isfinite(squared);
        return finite && oracle.denoised_mse < frame.initial_mse * 0.55 ? std::expected<Oracle, std::string>{oracle}
                                                                        : std::unexpected{std::string{"OIDN output is not finite or did not reduce input error"}};
    };
    return bytes.size() == scene.clean.size() * pixel_bytes(format) ? read() : std::unexpected{std::string{"Expected a shared OIDN output buffer with the scene's byte length"}};
}

auto fixture_of(Extent extent, Fixture_spec spec) -> std::expected<Fixture, std::string> {
    return test::metal::default_device()
        .transform_error(described)
        .and_then([&](id<MTLDevice> _Nonnull device) {
            return session_of(device).and_then(
                [&](Session session) { return scene_of(device, extent, spec).transform([&](Scene scene) { return Fixture{.scene = std::move(scene), .session = std::move(session)}; }); });
        })
        .and_then([](Fixture fixture) {
            const auto sample = [&](const Frame& frame) {
                return fixture.session.submit(frame.request).and_then([&](NSArray<id<MTLCommandBuffer>>*) { return fixture.session.sync(); }).and_then([&] { return oracle_of(fixture.scene, frame); });
            };
            return test::metal::collected(fixture.scene.frames, sample).and_then([&](std::vector<Oracle> samples) -> std::expected<Fixture, std::string> {
                const auto digests = samples | std::views::transform(&Oracle::digest);
                const bool distinct = std::ranges::adjacent_find(digests) == digests.end() && digests.front() != digests.back();
                fixture.expected = std::move(samples);
                return distinct ? std::expected<Fixture, std::string>{std::move(fixture)}
                                : std::unexpected{std::string{"Alternating frames produced equal OIDN output digests, so a skipped execute would pass the oracle"}};
            });
        });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto denoise_case(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    const auto outcome = fixture_of(extent_of(state), spec).and_then([&](const Fixture& fixture) {
        struct Totals {
            double encode_ns{};
            double schedule_ns{};
            double wait_ns{};
            double stall_ns{};
            std::size_t passes{};
        } totals;
        const auto& frames = fixture.scene.frames;
        const auto& planes = fixture.scene.planes;
        const auto output = planes.front();
        std::size_t submitted{};
        double previous_end = 0.0;
        const auto encoded = [&] {
            const auto start = now();
            return fixture.session.submit(frames[submitted % frames.size()].request).transform([&](NSArray<id<MTLCommandBuffer>>* _Nonnull commands) {
                ++submitted;
                return In_flight{.commands = commands, .encode_ns = nanoseconds(now() - start)};
            });
        };
        std::size_t alloc_before{};
        const auto run = [&](In_flight pending) {
            const auto step = [&] {
                return encoded().and_then([&](In_flight fresh) {
                    const auto finished = std::exchange(pending, std::move(fresh));
                    const auto waiting = now();
                    return timing_of(finished.commands, previous_end).transform([&](const Queue_timing& queue) {
                        previous_end = queue.gpu.end;
                        totals.wait_ns += nanoseconds(now() - waiting);
                        totals.encode_ns += finished.encode_ns;
                        totals.schedule_ns += queue.schedule.seconds() * 1.0e9;
                        totals.stall_ns += queue.stall_seconds * 1.0e9;
                        totals.passes = std::max(totals.passes, queue.passes);
                        return queue.gpu.seconds();
                    });
                });
            };
            return settle(step).and_then([&](double) {
                totals = {};
                alloc_before = output.device.currentAllocatedSize;
                return measure_gpu(state, 1, step, now);
            });
        };
        return encoded()
            .and_then(run)
            .and_then([&] {
                const std::size_t last_index = (submitted - 1U) % frames.size();
                return fixture.session.sync().and_then([&] { return oracle_of(fixture.scene, frames[last_index]); }).and_then([&](const Oracle& actual) -> std::expected<void, std::string> {
                    const auto expected = fixture.expected[last_index].digest;
                    return actual.digest == expected ? std::expected<void, std::string>{}
                                                     : std::unexpected{std::format("Expected OIDN frame {} digest {:016x}, read {:016x}", last_index, expected, actual.digest)};
                });
            })
            .transform([&] {
                const std::size_t alloc_after = output.device.currentAllocatedSize;
                const std::size_t pixels = fixture.scene.clean.size();
                const std::size_t bytes_per_frame = output.length * (planes.size() - frames.size() + 1UZ);
                const auto allocated = std::ranges::fold_left(planes, 0UZ, [](std::size_t sum, id<MTLBuffer> plane) static { return sum + plane.allocatedSize; });
                const auto digests = fixture.expected | std::views::transform(&Oracle::digest) | std::ranges::to<std::vector>();
                const double mse = std::ranges::fold_left(fixture.expected | std::views::transform(&Oracle::denoised_mse), 0.0, std::plus{}) / static_cast<double>(frames.size());
                record_digest(state, digest(digests));
                state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns, benchmark::Counter::kAvgIterations};
                state.counters["schedule_ns"] = benchmark::Counter{totals.schedule_ns, benchmark::Counter::kAvgIterations};
                state.counters["cpu_wait_ns"] = benchmark::Counter{totals.wait_ns, benchmark::Counter::kAvgIterations};
                state.counters["gpu_stall_ns"] = benchmark::Counter{totals.stall_ns, benchmark::Counter::kAvgIterations};
                state.counters["gpu_passes"] = benchmark::Counter{static_cast<double>(totals.passes)};
                state.counters["denoised_mse"] = benchmark::Counter{mse};
                state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(allocated)};
                state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(alloc_after - std::min(alloc_after, alloc_before))};
                record_throughput(state, pixels, bytes_per_frame, pixels);
            });
    });
    verify_oracle(state, outcome.has_value(), outcome.error_or(""));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    describe("denoising", std::array{Metric{.name = "denoised_mse", .sampling = Sampling::context}, Metric{.name = "gpu_passes", .budget = Budget::ceiling, .sampling = Sampling::exact}});
    const std::function<std::chrono::steady_clock::time_point()> clock = std::ref(std::chrono::steady_clock::now);
    const auto add = [&clock](const std::string& name, Fixture_spec spec = {}) {
        auto& registered = *benchmark::RegisterBenchmark(name, denoise_case, spec, clock);
        sized(registered, resolutions);
        registered.Unit(benchmark::kMillisecond);
    };
    add("denoising/beauty/fast");
    add("denoising/beauty/balanced", {.quality = metal_denoise_quality_balanced});
    add("denoising/beauty/high", {.quality = metal_denoise_quality_high});
    add("denoising/beauty/half4", {.format = metal_pixel_format_half4});
    add("denoising/beauty/unguided", {.guided = false});
    add("denoising/lightmap", {.kind = metal_denoise_kind_lightmap});
    add("denoising/albedo", {.kind = metal_denoise_kind_albedo});
}

}
