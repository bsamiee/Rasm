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

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/metric.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "metal/buffer.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using test::metal::buffer_span;
using test::metal::Gpu_interval;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t denoising_seed = 0x51A0'2026U;
constexpr std::size_t channels_per_pixel = 4U;
constexpr std::size_t alternating_frames = 2U;

constexpr std::array<Extent, 3> resolutions{Extent{.width = 512U, .height = 512U}, Extent{.width = 1920U, .height = 1080U}, Extent{.width = 3840U, .height = 2160U}};

// --- [MODELS] --------------------------------------------------------------------------

struct Fixture_spec {
    metal_pixel_format format;
    metal_denoise_kind kind;
    metal_denoise_quality quality;
    metal_denoise_flags flags;
    bool guided;
};

struct Denoise_row {
    std::string_view name;
    Fixture_spec spec;
};

struct Surface {
    std::array<float, 4> clean;
    std::array<float, 4> albedo;
    std::array<float, 4> normal;
    float noise;
};

struct Target_map {
    std::array<float, 4> (*extract)(const Surface&) noexcept;
    metal_denoise_kind kind;
};

struct Frame {
    id<MTLBuffer> _Nonnull color;
    double initial_mse;
};

struct Scene {
    std::vector<float> clean;
    std::vector<Frame> frames;
    id<MTLDevice> _Nonnull device;
    id<MTLBuffer> _Nonnull albedo;
    id<MTLBuffer> _Nonnull normal;
    id<MTLBuffer> _Nonnull output;
    std::size_t resource_bytes;
    std::size_t bytes_per_pixel;
    Fixture_spec spec;
    std::uint32_t width;
    std::uint32_t height;

    auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }
};

struct Oracle {
    std::uint64_t digest;
    double denoised_mse;
};

struct Queue_timing {
    Gpu_interval gpu;
    Gpu_interval schedule;
    double stall_seconds;
    std::size_t passes;
};

struct Timing_fold {
    Gpu_interval gpu;
    Gpu_interval schedule;
    double previous_end;
    double stall;
};

struct Submission_timing {
    double gpu_seconds;
    double encode_ns;
    double schedule_ns;
    double wait_ns;
    double stall_ns;
    std::size_t passes;

    auto operator+(const Submission_timing& other) const noexcept -> Submission_timing {
        return {
            .gpu_seconds = gpu_seconds + other.gpu_seconds,
            .encode_ns = encode_ns + other.encode_ns,
            .schedule_ns = schedule_ns + other.schedule_ns,
            .wait_ns = wait_ns + other.wait_ns,
            .stall_ns = stall_ns + other.stall_ns,
            .passes = other.passes
        };
    }
};

struct In_flight {
    NSArray<id<MTLCommandBuffer>>* _Nonnull commands;
    double encode_ns;
};

struct Destroys_error {
    static auto operator()(const metal_error* error) noexcept -> void { metal_error_destroy(error); }
};

struct Destroys_denoiser {
    static auto operator()(metal_denoiser* _Nullable denoiser) noexcept -> void { metal_denoiser_destroy(denoiser); }
};

}

}

// --- [SERVICES] ------------------------------------------------------------------------

@interface DNOCapturingQueue : NSObject
- (instancetype _Nonnull)initWithQueue:(id<MTLCommandQueue> _Nonnull)queue;
- (NSArray<id<MTLCommandBuffer>>* _Nonnull)drainCommands;
@end

@interface DNOCapturingQueue ()
@property (nonatomic, strong, readwrite) id<MTLCommandQueue> upstream;
@property (nonatomic, strong) NSMutableArray<id<MTLCommandBuffer>>* commands;
@end

@implementation DNOCapturingQueue

- (instancetype)configureWithQueue:(id<MTLCommandQueue>)queue {
    self.upstream = queue;
    self.commands = [NSMutableArray new];
    return self;
}

- (instancetype)initWithQueue:(id<MTLCommandQueue>)queue {
    self = [super init];
    return self == nil ? nil : [self configureWithQueue:queue];
}

- (id<MTLCommandBuffer>)captured:(id<MTLCommandBuffer>)command {
    const auto record = [self](id<MTLCommandBuffer> held) {
        [self.commands addObject:held];
        return held;
    };
    return command == nil ? nil : record(command);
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

struct Session {
    DNOCapturingQueue* _Nonnull queue;
    std::unique_ptr<metal_denoiser, Destroys_denoiser> denoiser;
};

struct Fixture {
    Session session;
    Scene scene;
    std::vector<metal_denoise_request> requests;
    std::vector<Oracle> expected{};
    std::size_t submitted{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto beauty(metal_denoise_quality quality, metal_pixel_format format) noexcept -> Fixture_spec {
    return {.format = format, .kind = metal_denoise_kind_beauty, .quality = quality, .flags = metal_denoise_flags_clean_aux, .guided = true};
}

constexpr auto unguided(metal_denoise_kind kind) noexcept -> Fixture_spec {
    return {.format = metal_pixel_format_float4, .kind = kind, .quality = metal_denoise_quality_fast, .flags = metal_denoise_flags_none, .guided = false};
}

auto nanoseconds(std::chrono::steady_clock::duration elapsed) noexcept -> double { return std::chrono::duration<double, std::nano>{elapsed}.count(); }

auto checked_status(metal_status status, const std::unique_ptr<const metal_error, Destroys_error>& error, std::string_view fallback) -> std::expected<void, std::string> {
    return status == metal_status_done ? std::expected<void, std::string>{} : std::unexpected{std::string{error ? metal_error_message_read(error.get()) : fallback}};
}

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

auto target_texel(const Surface& surface, metal_denoise_kind kind) noexcept -> std::array<float, 4> {
    constexpr std::array targets{
        Target_map{.extract = +[](const Surface& item) noexcept { return item.clean; }, .kind = metal_denoise_kind_beauty},
        Target_map{.extract = +[](const Surface& item) noexcept { return item.clean; }, .kind = metal_denoise_kind_lightmap},
        Target_map{.extract = +[](const Surface& item) noexcept { return item.albedo; }, .kind = metal_denoise_kind_albedo},
        Target_map{.extract = +[](const Surface& item) noexcept { return std::array{item.normal[0], item.normal[1], item.normal[2], 1.0F}; }, .kind = metal_denoise_kind_normal}
    };
    const auto matched = std::ranges::find(targets, kind, &Target_map::kind);
    return matched != targets.end() ? matched->extract(surface) : surface.clean;
}

auto write_texel(id<MTLBuffer> _Nonnull buffer, std::size_t pixel_index, const std::array<float, 4>& values, metal_pixel_format format) -> void {
    const auto half = format == metal_pixel_format_half4;
    const auto narrowed = half ? std::apply([](auto... channel) { return std::array{static_cast<_Float16>(channel)...}; }, values) : std::array<_Float16, channels_per_pixel>{};
    const auto texel = half ? std::span<const std::byte>{std::as_bytes(std::span{narrowed})} : std::span<const std::byte>{std::as_bytes(std::span{values})};
    const auto destination = buffer_span<std::byte>(buffer).subspan(pixel_index * texel.size(), texel.size());
    std::ranges::copy(texel, destination.begin());
}

auto read_output_floats(const Scene& scene) -> std::expected<std::vector<float>, std::string> {
    const auto bytes = buffer_span<const std::byte>(scene.output);
    const auto read = [&]<typename Channel> -> std::expected<std::vector<float>, std::string> {
        const auto count = bytes.size() / sizeof(Channel);
        const auto decoded = std::views::indices(count) | std::views::transform([bytes](std::size_t index) {
            std::array<std::byte, sizeof(Channel)> representation{};
            std::ranges::copy(bytes.subspan(index * representation.size(), representation.size()), representation.begin());
            return static_cast<float>(std::bit_cast<Channel>(representation));
        });
        return bytes.size() % sizeof(Channel) == 0U && count == scene.clean.size() ? std::expected<std::vector<float>, std::string>{std::ranges::to<std::vector>(decoded)}
                                                                                   : std::unexpected{std::string{"Expected a shared OIDN output buffer with the scene's byte length"}};
    };
    return scene.spec.format == metal_pixel_format_half4 ? read.template operator()<_Float16>() : read.template operator()<float>();
}

auto scene_of(id<MTLDevice> _Nonnull device, Extent extent, Fixture_spec spec) -> std::expected<Scene, std::string> {
    const std::size_t pixels = extent.pixels();
    const std::size_t floats = pixels * channels_per_pixel;
    const std::size_t bpp = spec.format == metal_pixel_format_half4 ? channels_per_pixel * sizeof(_Float16) : channels_per_pixel * sizeof(float);
    const std::size_t plane_bytes = pixels * bpp;
    return test::metal::collected(std::views::indices(3U + alternating_frames) | std::views::transform([device, plane_bytes](std::size_t) -> std::expected<id<MTLBuffer>, std::string> {
        const id<MTLBuffer> plane = [device newBufferWithLength:plane_bytes options:MTLResourceStorageModeShared];
        return plane != nil && buffer_span<const std::byte>(plane).size() == plane_bytes ? std::expected<id<MTLBuffer>, std::string>{plane}
                                                                                         : std::unexpected{std::string{"Cannot allocate shared HDR and AOV buffers"}};
    })).transform([&](const std::vector<id<MTLBuffer>>& planes) {
        const auto plane = [&planes](std::size_t at) { return static_cast<id<MTLBuffer> _Nonnull>(planes[at]); };
        auto noise = std::views::indices(alternating_frames) | std::views::transform([&](std::size_t frame) {
            return Deterministic_lcg{denoising_seed ^ static_cast<std::uint32_t>(frame * 0x9E37U) ^ ((extent.width * 31U) + extent.height)};
        }) | std::ranges::to<std::vector>();
        std::vector<float> clean(floats);
        const float across_step = extent.width > 1U ? 1.0F / static_cast<float>(extent.width - 1U) : 1.0F;
        const float down_step = extent.height > 1U ? 1.0F / static_cast<float>(extent.height - 1U) : 1.0F;
        const bool unit_range = spec.kind == metal_denoise_kind_albedo;
        const auto squared = std::ranges::fold_left(std::views::indices(pixels), std::vector<double>(alternating_frames), [&](std::vector<double> held, std::size_t at) {
            const auto row = at / extent.width;
            const Surface surface = surface_of(static_cast<float>(at % extent.width) * across_step, static_cast<float>(row) * down_step);
            const std::array<float, 4> truth = target_texel(surface, spec.kind);
            std::ranges::copy(truth, clean.begin() + static_cast<std::ptrdiff_t>(at * channels_per_pixel));
            write_texel(plane(0U), at, surface.albedo, spec.format);
            write_texel(plane(1U), at, surface.normal, spec.format);
            std::ranges::for_each(std::views::zip(std::views::iota(3UZ, planes.size()), noise, held), [&](auto&& entry) {
                auto&& [plane_idx, lcg, error] = entry;
                const auto noisy_of = [&](float level) {
                    const float raw = level + (static_cast<float>(lcg.next_signed_unit()) * surface.noise);
                    return unit_range ? std::clamp(raw, 0.0F, 1.0F) : std::ranges::max(0.0F, raw);
                };
                const std::array noisy{noisy_of(truth[0]), noisy_of(truth[1]), noisy_of(truth[2]), 1.0F};
                write_texel(plane(plane_idx), at, noisy, spec.format);
                error = std::ranges::fold_left(std::views::zip(noisy, truth) | std::views::take(3U), error, [](double sum, const auto& channels) {
                    const auto [measured, ref] = channels;
                    return sum + (static_cast<double>(measured - ref) * static_cast<double>(measured - ref));
                });
            });
            return held;
        });
        const std::size_t total_res_bytes = std::ranges::fold_left(planes, 0UZ, [](std::size_t sum, id<MTLBuffer> buf) { return sum + buf.allocatedSize; });
        return Scene{
            .clean = std::move(clean),
            .frames = std::views::zip(std::views::iota(3UZ, planes.size()), squared) | std::views::transform([&](const auto& frame) {
                const auto [at, error] = frame;
                return Frame{.color = plane(at), .initial_mse = error / static_cast<double>(pixels * 3U)};
            }) | std::ranges::to<std::vector>(),
            .device = device,
            .albedo = plane(0U),
            .normal = plane(1U),
            .output = plane(2U),
            .resource_bytes = total_res_bytes,
            .bytes_per_pixel = bpp,
            .spec = spec,
            .width = extent.width,
            .height = extent.height
        };
    });
}

auto session_of(id<MTLDevice> _Nonnull device) -> std::expected<Session, std::string> {
    @autoreleasepool {
        const id<MTLCommandQueue> queue = [device newCommandQueue];
        return (queue != nil ? std::expected<DNOCapturingQueue*, std::string>{[[DNOCapturingQueue alloc] initWithQueue:static_cast<id<MTLCommandQueue> _Nonnull>(queue)]}
                             : std::unexpected{std::string{"Cannot create a Metal command queue for OIDN"}})
            .and_then([](DNOCapturingQueue* _Nonnull capturing) {
                std::unique_ptr<metal_denoiser, Destroys_denoiser> denoiser{};
                std::unique_ptr<const metal_error, Destroys_error> error{};
                const auto status = metal_denoiser_create(DENOISING_INTERFACE_DIGEST, (__bridge void*)capturing, std::out_ptr(denoiser), std::out_ptr(error));
                return checked_status(status, error, "metal_denoiser_create failed").transform([&] { return Session{.queue = capturing, .denoiser = std::move(denoiser)}; });
            });
    }
}

auto request_of(const Scene& scene, const Frame& frame) noexcept -> metal_denoise_request {
    const auto plane = [format = scene.spec.format](
                           id<MTLBuffer> _Nullable buffer) { return metal_denoise_plane{.buffer = (__bridge void*)buffer, .byte_offset = 0U, .row_bytes = 0U, .format = format}; };
    return metal_denoise_request{
        .image = plane(frame.color),
        .output = plane(scene.output),
        .albedo = plane(scene.spec.guided ? scene.albedo : nil),
        .normal = plane(scene.spec.guided ? scene.normal : nil),
        .width = scene.width,
        .height = scene.height,
        .input_scale = 0.0F,
        .kind = scene.spec.kind,
        .quality = scene.spec.quality,
        .flags = scene.spec.flags,
        .memory_budget_mib = 0U,
        .reserved = 0U
    };
}

auto oracle_of(const Scene& scene, const Frame& frame) -> std::expected<Oracle, std::string> {
    return read_output_floats(scene).and_then([&](const std::vector<float>& output) -> std::expected<Oracle, std::string> {
        const double squared = std::ranges::fold_left(std::views::indices(scene.pixels() * 3U), 0.0, [&](double held, std::size_t channel) {
            const std::size_t at = ((channel / 3U) * channels_per_pixel) + (channel % 3U);
            const double error = static_cast<double>(output[at]) - static_cast<double>(scene.clean[at]);
            return held + (error * error);
        });
        const Oracle oracle{.digest = digest(output), .denoised_mse = squared / static_cast<double>(scene.pixels() * 3U)};
        return std::ranges::all_of(output, [](float level) { return std::isfinite(level); }) && oracle.denoised_mse < frame.initial_mse * 0.55
                   ? std::expected<Oracle, std::string>{oracle}
                   : std::unexpected{std::string{"OIDN output is not finite or did not reduce input error"}};
    });
}

auto execute_request(const Session& session, const metal_denoise_request& request) -> std::expected<void, std::string> {
    std::unique_ptr<const metal_error, Destroys_error> error{};
    const auto status = metal_denoiser_execute(session.denoiser.get(), &request, std::out_ptr(error));
    return checked_status(status, error, "metal_denoiser_execute failed");
}

auto submit(Fixture& fixture) -> std::expected<NSArray<id<MTLCommandBuffer>>* _Nonnull, std::string> {
    return execute_request(fixture.session, fixture.requests[fixture.submitted % fixture.requests.size()]).transform([&fixture] {
        ++fixture.submitted;
        return [fixture.session.queue drainCommands];
    });
}

auto sync(const Session& session) -> std::expected<void, std::string> {
    std::unique_ptr<const metal_error, Destroys_error> error{};
    const auto status = metal_denoiser_sync(session.denoiser.get(), std::out_ptr(error));
    return checked_status(status, error, "metal_denoiser_sync failed");
}

auto timing_of(NSArray<id<MTLCommandBuffer>>* _Nonnull commands, double previous_end) -> std::expected<Queue_timing, std::string> {
    constexpr Gpu_interval empty{.start = std::numeric_limits<double>::infinity(), .end = 0.0};
    const auto widened = [](Gpu_interval held, double start, double end) { return Gpu_interval{.start = std::min(held.start, start), .end = std::max(held.end, end)}; };
    const auto submitted = std::views::indices(commands.count);
    std::ranges::for_each(submitted, [commands](NSUInteger index) { [commands[index] waitUntilCompleted]; });
    const bool complete = !submitted.empty() && std::ranges::all_of(submitted, [commands](NSUInteger index) {
        const auto command = commands[index];
        return command.status == MTLCommandBufferStatusCompleted && command.GPUStartTime > 0.0 && command.GPUEndTime > command.GPUStartTime && std::isfinite(command.GPUEndTime)
               && command.kernelStartTime > 0.0 && command.kernelEndTime > command.kernelStartTime && std::isfinite(command.kernelEndTime);
    });
    const auto folded = std::ranges::fold_left(submitted, Timing_fold{.gpu = empty, .schedule = empty, .previous_end = previous_end, .stall = 0.0}, [&](Timing_fold held, NSUInteger index) {
        const auto command = commands[index];
        const double gap = held.previous_end > 0.0 && command.GPUStartTime > held.previous_end ? command.GPUStartTime - held.previous_end : 0.0;
        return Timing_fold{
            .gpu = widened(held.gpu, command.GPUStartTime, command.GPUEndTime),
            .schedule = widened(held.schedule, command.kernelStartTime, command.kernelEndTime),
            .previous_end = std::max(held.previous_end, command.GPUEndTime),
            .stall = held.stall + gap
        };
    });
    return complete ? std::expected<Queue_timing, std::string>{Queue_timing{.gpu = folded.gpu, .schedule = folded.schedule, .stall_seconds = folded.stall, .passes = commands.count}}
                    : std::unexpected{std::string{"OIDN command buffers failed, are missing, or reported no GPU interval"}};
}

auto fixture_of(const benchmark::State& state, Fixture_spec spec) -> std::expected<Fixture, std::string> {
    const Extent extent = extent_of(state);
    return test::metal::select_device()
        .transform_error(described)
        .and_then([&](id<MTLDevice> _Nonnull device) {
            return session_of(device).and_then([&](Session session) {
                return scene_of(device, extent, spec).transform([&](Scene scene) {
                    auto requests = scene.frames | std::views::transform([&](const Frame& frame) { return request_of(scene, frame); }) | std::ranges::to<std::vector>();
                    return Fixture{.session = std::move(session), .scene = std::move(scene), .requests = std::move(requests)};
                });
            });
        })
        .and_then([](Fixture fixture) {
            return test::metal::collected(fixture.scene.frames | std::views::transform([&fixture](const Frame& frame) {
                return submit(fixture).and_then([&](NSArray<id<MTLCommandBuffer>>*) { return sync(fixture.session); }).and_then([&] { return oracle_of(fixture.scene, frame); });
            })).and_then([&](std::vector<Oracle> expected) -> std::expected<Fixture, std::string> {
                const bool distinct = std::ranges::adjacent_find(expected, {}, &Oracle::digest) == expected.end() && expected.front().digest != expected.back().digest;
                fixture.expected = std::move(expected);
                return distinct ? std::expected<Fixture, std::string>{std::move(fixture)}
                                : std::unexpected{std::string{"Alternating frames produced equal OIDN output digests, so a skipped execute would pass the oracle"}};
            });
        });
}

[[gnu::aligned(128)]] auto denoise_case(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    const auto outcome = fixture_of(state, spec).and_then([&](Fixture fixture) {
        std::optional<In_flight> pending{};
        double previous_end = 0.0;
        const auto encoded = [&] {
            const auto start = now();
            return submit(fixture).transform([&](NSArray<id<MTLCommandBuffer>>* _Nonnull commands) { return In_flight{.commands = commands, .encode_ns = nanoseconds(now() - start)}; });
        };
        const auto step = [&] {
            const auto primed = pending ? std::expected<void, std::string>{} : encoded().transform([&pending](const In_flight& made) { pending.emplace(made); });
            return primed.and_then(encoded).and_then([&](const In_flight& fresh) {
                const In_flight finished = *std::exchange(pending, fresh);
                const auto waiting = now();
                return timing_of(finished.commands, previous_end).and_then([&](const Queue_timing& queue) -> std::expected<Submission_timing, std::string> {
                    const bool ordered = queue.gpu.start >= previous_end;
                    previous_end = queue.gpu.end;
                    return ordered ? std::expected<Submission_timing, std::string>{Submission_timing{
                                         .gpu_seconds = queue.gpu.seconds(),
                                         .encode_ns = finished.encode_ns,
                                         .schedule_ns = queue.schedule.seconds() * 1.0e9,
                                         .wait_ns = nanoseconds(now() - waiting),
                                         .stall_ns = queue.stall_seconds * 1.0e9,
                                         .passes = queue.passes
                                     }}
                                   : std::unexpected{std::string{"OIDN command buffers of consecutive frames overlapped, so their GPU intervals stretch each other"}};
                });
            });
        };
        const auto warm = [&] { return step().transform([](const Submission_timing& one) { return one.gpu_seconds; }); };
        Submission_timing totals{};
        const auto timed = [&] {
            return step().transform([&totals](const Submission_timing& one) {
                totals = totals + one;
                return one.gpu_seconds;
            });
        };
        std::size_t alloc_before = 0UZ;
        return settle(warm)
            .and_then([&](double) {
                alloc_before = fixture.scene.device.currentAllocatedSize;
                return measure_gpu(state, 1, timed, now);
            })
            .and_then([&] {
                const std::size_t last_index = (fixture.submitted - 1U) % fixture.scene.frames.size();
                return sync(fixture.session)
                    .and_then([&] { return oracle_of(fixture.scene, fixture.scene.frames[last_index]); })
                    .and_then([&](const Oracle& actual) -> std::expected<void, std::string> {
                        const auto expected = fixture.expected[last_index].digest;
                        return actual.digest == expected ? std::expected<void, std::string>{}
                                                         : std::unexpected{std::format("Expected OIDN frame {} digest {:016x}, read {:016x}", last_index, expected, actual.digest)};
                    });
            })
            .transform([&] {
                const std::size_t alloc_after = fixture.scene.device.currentAllocatedSize;
                const std::size_t bytes_per_frame = fixture.scene.pixels() * fixture.scene.bytes_per_pixel * (fixture.scene.spec.guided ? 4UZ : 2UZ);
                const auto digests = fixture.expected | std::views::transform(&Oracle::digest) | std::ranges::to<std::vector>();
                const double mse =
                    std::ranges::fold_left(fixture.expected, 0.0, [](double held, const Oracle& oracle) { return held + oracle.denoised_mse; }) / static_cast<double>(fixture.expected.size());
                record_digest(state, digest(digests));
                state.counters["encode_ns"] = benchmark::Counter{totals.encode_ns, benchmark::Counter::kAvgIterations};
                state.counters["schedule_ns"] = benchmark::Counter{totals.schedule_ns, benchmark::Counter::kAvgIterations};
                state.counters["cpu_wait_ns"] = benchmark::Counter{totals.wait_ns, benchmark::Counter::kAvgIterations};
                state.counters["gpu_stall_ns"] = benchmark::Counter{totals.stall_ns, benchmark::Counter::kAvgIterations};
                state.counters["gpu_passes"] = benchmark::Counter{static_cast<double>(totals.passes)};
                state.counters["denoised_mse"] = benchmark::Counter{mse};
                state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(fixture.scene.resource_bytes)};
                state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(alloc_after - std::min(alloc_after, alloc_before))};
                record_throughput(state, fixture.scene.pixels(), bytes_per_frame, fixture.scene.pixels());
            });
    });
    verify_oracle(state, outcome.has_value(), outcome.error_or(""));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    describe("denoising", std::array{Metric{.name = "denoised_mse", .sampling = Sampling::context}, Metric{.name = "gpu_passes", .budget = Budget::ceiling, .sampling = Sampling::exact}});
    constexpr std::array rows{
        Denoise_row{.name = "denoising/beauty/fast", .spec = beauty(metal_denoise_quality_fast, metal_pixel_format_float4)},
        Denoise_row{.name = "denoising/beauty/balanced", .spec = beauty(metal_denoise_quality_balanced, metal_pixel_format_float4)},
        Denoise_row{.name = "denoising/beauty/high", .spec = beauty(metal_denoise_quality_high, metal_pixel_format_float4)},
        Denoise_row{.name = "denoising/beauty/half4", .spec = beauty(metal_denoise_quality_fast, metal_pixel_format_half4)},
        Denoise_row{.name = "denoising/beauty/unguided", .spec = unguided(metal_denoise_kind_beauty)},
        Denoise_row{.name = "denoising/lightmap", .spec = unguided(metal_denoise_kind_lightmap)},
        Denoise_row{.name = "denoising/albedo", .spec = unguided(metal_denoise_kind_albedo)}
    };
    const std::function<std::chrono::steady_clock::time_point()> clock = std::ref(std::chrono::steady_clock::now);
    std::ranges::for_each(rows, [&clock](const Denoise_row& row) {
        auto& registered = *benchmark::RegisterBenchmark(std::string{row.name}, denoise_case, row.spec, clock);
        sized(registered, resolutions);
        registered.Unit(benchmark::kMillisecond);
    });
}

}
