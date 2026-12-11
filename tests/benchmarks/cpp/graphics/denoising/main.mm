#if !__has_feature(objc_arc)
#error "tests/benchmarks/cpp/graphics/denoising/main.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#import <Foundation/NSObject.h>
#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLResource.h>
#include <OpenImageDenoise/oidn.hpp>
#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/pmu_counters.hpp"
#include "bench/runner.hpp"
#include "graphics/denoising/denoiser.h"

// --- [TYPES] ---------------------------------------------------------------------------

using Command_buffers = std::vector<id<MTLCommandBuffer> _Nonnull>;

// --- [SERVICES] ------------------------------------------------------------------------

@interface RASMDenoiseTimingQueue : NSObject
- (instancetype _Nonnull)initWithQueue:(id<MTLCommandQueue> _Nonnull)queue;
- (id<MTLDevice> _Nonnull)device;
- (id<MTLCommandBuffer> _Nullable)commandBuffer;
- (id<MTLCommandBuffer> _Nullable)commandBufferWithDescriptor:(MTLCommandBufferDescriptor* _Nonnull)descriptor;
- (id<MTLCommandBuffer> _Nullable)commandBufferWithUnretainedReferences;
@property (nonatomic, readonly) id<MTLCommandQueue> _Nonnull underlyingQueue;
@property (nonatomic, readonly) Command_buffers* _Nonnull commands;
@end

@implementation RASMDenoiseTimingQueue {
    id<MTLCommandQueue> _underlyingQueue;
    Command_buffers _commandStorage;
}

- (instancetype)initWithQueue:(id<MTLCommandQueue>)queue {
    self = [super init];
    if (self != nil) {
        _underlyingQueue = queue;
        _commands = &_commandStorage;
    }
    return self;
}

- (id<MTLDevice>)device {
    return [[self underlyingQueue] device];
}

- (id<MTLCommandBuffer>)commandBuffer {
    const id<MTLCommandBuffer> _Nullable command = [[self underlyingQueue] commandBuffer];
    if (command != nil) {
        [self commands]->push_back(static_cast<id<MTLCommandBuffer> _Nonnull>(command));
    }
    return command;
}

- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor*)descriptor {
    const id<MTLCommandBuffer> _Nullable command = [[self underlyingQueue] commandBufferWithDescriptor:descriptor];
    if (command != nil) {
        [self commands]->push_back(static_cast<id<MTLCommandBuffer> _Nonnull>(command));
    }
    return command;
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {
    const id<MTLCommandBuffer> _Nullable command = [[self underlyingQueue] commandBufferWithUnretainedReferences];
    if (command != nil) {
        [self commands]->push_back(static_cast<id<MTLCommandBuffer> _Nonnull>(command));
    }
    return command;
}

- (id)forwardingTargetForSelector:(SEL)selector {
    return [[self underlyingQueue] respondsToSelector:selector] ? [self underlyingQueue] : [super forwardingTargetForSelector:selector];
}

- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [[self underlyingQueue] respondsToSelector:selector];
}

- (BOOL)conformsToProtocol:(Protocol*)protocol {
    return [super conformsToProtocol:protocol] || [[self underlyingQueue] conformsToProtocol:protocol];
}

@end

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t channels_per_pixel = 4U;
constexpr std::size_t pixel_stride_bytes = channels_per_pixel * sizeof(float);
constexpr std::array<std::uint32_t, 2> scene_seeds{0x51A0'2026U, 0xA951'6C4BU};

// --- [MODELS] --------------------------------------------------------------------------

struct Error_deleter {
    static auto operator()(rasm_metal_error* error) noexcept -> void { rasm_metal_error_destroy(error); }
};

struct Denoiser_deleter {
    static auto operator()(rasm_metal_denoiser* denoiser) noexcept -> void { rasm_metal_denoiser_destroy(denoiser); }
};

using Unique_error = std::unique_ptr<rasm_metal_error, Error_deleter>;
using Unique_denoiser = std::unique_ptr<rasm_metal_denoiser, Denoiser_deleter>;

struct Frame_buffers {
    std::uint32_t width;
    std::uint32_t height;
    std::vector<float> clean_hdr;
    id<MTLBuffer> _Nonnull color;
    id<MTLBuffer> _Nonnull output;
    id<MTLBuffer> _Nonnull albedo;
    id<MTLBuffer> _Nonnull normal;
    double initial_mse{0.0};
};

struct Gpu_timing {
    double gpu_seconds{0.0};
    double kernel_seconds{0.0};
};

struct Denoise_timing {
    double submit_seconds{0.0};
    Gpu_timing gpu{};
};

struct Oracle_summary {
    std::uint64_t digest{0U};
    double denoised_mse{0.0};
    bool all_finite{false};
};

struct Synthetic_pixel {
    std::array<float, 4> clean{};
    std::array<float, 4> noisy{};
    std::array<float, 4> albedo{};
    std::array<float, 4> normal{};
    double sq_err{0.0};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto error_text(const Unique_error& error, std::string_view fallback) -> std::string { return error ? std::string{rasm_metal_error_message_read(error.get())} : std::string{fallback}; }

auto checked_status(rasm_metal_status status, const Unique_error& error, std::string_view fallback) -> std::expected<void, std::string> {
    return status == rasm_metal_status_done ? std::expected<void, std::string>{} : std::unexpected{error_text(error, fallback)};
}

auto check_oidn(oidn::DeviceRef& device, std::string_view fallback) -> std::expected<void, std::string> {
    const char* msg = nullptr;
    return device.getError(msg) == oidn::Error::None ? std::expected<void, std::string>{} : std::unexpected{std::string{msg != nullptr ? msg : fallback}};
}

auto execute_request(rasm_metal_denoiser& denoiser, const rasm_metal_denoise_request& request, std::string_view fallback) -> std::expected<void, std::string> {
    Unique_error error{};
    const auto status = rasm_metal_denoiser_execute(&denoiser, &request, std::out_ptr(error));
    return checked_status(status, error, fallback);
}

auto sync_denoiser(rasm_metal_denoiser& denoiser, std::string_view fallback) -> std::expected<void, std::string> {
    Unique_error error{};
    const auto status = rasm_metal_denoiser_sync(&denoiser, std::out_ptr(error));
    return checked_status(status, error, fallback);
}

auto make_request(const Frame_buffers& scene, rasm_metal_denoise_quality quality) noexcept -> rasm_metal_denoise_request {
    return rasm_metal_denoise_request{
        .image_buffer = (__bridge void*)scene.output,
        .output_buffer = nullptr,
        .albedo_buffer = (__bridge void*)scene.albedo,
        .normal_buffer = (__bridge void*)scene.normal,
        .width = scene.width,
        .height = scene.height,
        .input_scale = 0.0F,
        .format = rasm_metal_pixel_format_float4,
        .kind = rasm_metal_denoise_kind_beauty,
        .quality = quality,
        .flags = rasm_metal_denoise_flags_clean_aux,
        .reserved = 0U,
    };
}

auto buffer_floats(id<MTLBuffer> _Nonnull buffer, std::size_t count) noexcept -> std::span<float> {
#pragma clang unsafe_buffer_usage begin
    return std::span<float>{static_cast<float*>([buffer contents]), count};
#pragma clang unsafe_buffer_usage end
}

auto buffer_const_floats(id<MTLBuffer> _Nonnull buffer, std::size_t count) noexcept -> std::span<const float> {
#pragma clang unsafe_buffer_usage begin
    return std::span<const float>{static_cast<const float*>([buffer contents]), count};
#pragma clang unsafe_buffer_usage end
}

auto make_metal_host() -> std::expected<RASMDenoiseTimingQueue* _Nonnull, std::string> {
    const id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    const id<MTLCommandQueue> _Nullable queue = [device newCommandQueue];
    return queue != nil ? std::expected<RASMDenoiseTimingQueue* _Nonnull, std::string>{[[RASMDenoiseTimingQueue alloc] initWithQueue:static_cast<id<MTLCommandQueue> _Nonnull>(queue)]}
                        : std::unexpected{std::string{"Metal device or command queue unavailable"}};
}

constexpr auto wall_albedo(float uu) noexcept -> std::array<float, 3> {
    return uu < 0.22F ? std::array{0.78F, 0.24F, 0.20F} : uu > 0.78F ? std::array{0.22F, 0.74F, 0.30F} : std::array{0.68F, 0.66F, 0.62F};
}

auto synthesise_pixel(float uu, float vv, rasm::bench::Deterministic_lcg& lcg) noexcept -> Synthetic_pixel {
    const float dx = (uu * 2.0F) - 1.0F;
    const float dy = (vv * 2.0F) - 1.0F;
    const bool sphere = ((dx * dx) + (dy * dy)) < 0.25F;
    const bool floor = !sphere && vv > 0.72F;
    const float nx = sphere ? dx * 2.0F : 0.0F;
    const float ny = sphere ? dy * 2.0F : (floor ? 1.0F : 0.0F);
    const float nz = sphere ? std::sqrt(std::ranges::max(0.01F, 1.0F - (nx * nx) - (ny * ny))) : (floor ? 0.0F : 1.0F);
    const float inv_norm = 1.0F / std::sqrt((nx * nx) + (ny * ny) + (nz * nz));
    const std::array<float, 3> alb = sphere ? std::array<float, 3>{0.82F, 0.76F, 0.68F} : wall_albedo(uu);
    const float key_dot = std::ranges::max(0.12F, (nx * 0.45F) + (ny * 0.62F) + (nz * 0.64F));
    const float light = (std::fabs(dx) < 0.22F && vv < 0.14F) ? 3.2F : 0.0F;
    const std::array<float, 3> rad{(alb[0] * key_dot * 1.45F) + light, (alb[1] * key_dot * 1.38F) + (light * 0.94F), (alb[2] * key_dot * 1.25F) + (light * 0.82F)};
    const float noise_scale = 0.26F * (0.4F + (0.6F * key_dot));
    const float out_r = std::ranges::max(0.0F, rad[0] + (static_cast<float>(lcg.next_signed_unit()) * noise_scale));
    const float out_g = std::ranges::max(0.0F, rad[1] + (static_cast<float>(lcg.next_signed_unit()) * noise_scale));
    const float out_b = std::ranges::max(0.0F, rad[2] + (static_cast<float>(lcg.next_signed_unit()) * noise_scale));
    const auto er = static_cast<double>(out_r - rad[0]);
    const auto eg = static_cast<double>(out_g - rad[1]);
    const auto eb = static_cast<double>(out_b - rad[2]);
    return Synthetic_pixel{
        .clean = {rad[0], rad[1], rad[2], 1.0F},
        .noisy = {out_r, out_g, out_b, 1.0F},
        .albedo = {alb[0], alb[1], alb[2], 1.0F},
        .normal = {nx * inv_norm, ny * inv_norm, nz * inv_norm, 0.0F},
        .sq_err = (er * er) + (eg * eg) + (eb * eb),
    };
}

auto make_scene_buffers(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, std::uint32_t seed) -> std::expected<Frame_buffers, std::string> {
    const std::size_t pixel_count = std::size_t{width} * height;
    const std::size_t float_count = pixel_count * channels_per_pixel;
    const std::size_t byte_count = pixel_count * pixel_stride_bytes;
    const id<MTLBuffer> _Nullable color = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    const id<MTLBuffer> _Nullable output = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    const id<MTLBuffer> _Nullable albedo = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    const id<MTLBuffer> _Nullable normal = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    if (color == nil || output == nil || albedo == nil || normal == nil) {
        return std::unexpected{std::string{"Failed to allocate shared Metal HDR/AOV buffers"}};
    }
    const auto active_color = static_cast<id<MTLBuffer> _Nonnull>(color);
    const auto active_output = static_cast<id<MTLBuffer> _Nonnull>(output);
    const auto active_albedo = static_cast<id<MTLBuffer> _Nonnull>(albedo);
    const auto active_normal = static_cast<id<MTLBuffer> _Nonnull>(normal);
    std::vector<float> clean_hdr(float_count);
    const std::span<float> color_out = buffer_floats(active_color, float_count);
    const std::span<float> albedo_out = buffer_floats(active_albedo, float_count);
    const std::span<float> normal_out = buffer_floats(active_normal, float_count);
    rasm::bench::Deterministic_lcg lcg{seed ^ ((width * 31U) + height)};
    const float inv_w = width > 1U ? 1.0F / static_cast<float>(width - 1U) : 1.0F;
    const float inv_h = height > 1U ? 1.0F / static_cast<float>(height - 1U) : 1.0F;
    const double sq_err_sum = std::ranges::fold_left(std::views::indices(pixel_count), 0.0, [&](double acc, std::size_t pixel) noexcept {
        const std::size_t row = pixel / width;
        const std::size_t col = pixel % width;
        const float uu = static_cast<float>(col) * inv_w;
        const float vv = static_cast<float>(row) * inv_h;
        const Synthetic_pixel sample = synthesise_pixel(uu, vv, lcg);
        const std::size_t base = pixel * channels_per_pixel;
        std::ranges::copy(sample.clean, std::span{clean_hdr}.subspan(base, channels_per_pixel).begin());
        std::ranges::copy(sample.noisy, color_out.subspan(base, channels_per_pixel).begin());
        std::ranges::copy(sample.albedo, albedo_out.subspan(base, channels_per_pixel).begin());
        std::ranges::copy(sample.normal, normal_out.subspan(base, channels_per_pixel).begin());
        return acc + sample.sq_err;
    });
    return Frame_buffers{
        .width = width,
        .height = height,
        .clean_hdr = std::move(clean_hdr),
        .color = active_color,
        .output = active_output,
        .albedo = active_albedo,
        .normal = active_normal,
        .initial_mse = sq_err_sum / static_cast<double>(pixel_count * 3U),
    };
}

template <std::size_t Frames>
auto make_frames(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height) -> std::expected<std::vector<Frame_buffers>, std::string> {
    static_assert(Frames > 0U && Frames <= scene_seeds.size());
    using Result = std::expected<std::vector<Frame_buffers>, std::string>;
    return std::ranges::fold_left(scene_seeds | std::views::take(Frames), Result{}, [&](Result held, std::uint32_t seed) {
        return std::move(held).and_then([&](std::vector<Frame_buffers> frames) {
            return make_scene_buffers(device, width, height, seed).transform([&](Frame_buffers frame) {
                frames.push_back(std::move(frame));
                return std::move(frames);
            });
        });
    });
}

auto make_denoiser(RASMDenoiseTimingQueue* _Nonnull queue) -> std::expected<Unique_denoiser, std::string> {
    Unique_denoiser denoiser{};
    Unique_error error{};
    const auto status = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, std::out_ptr(denoiser), std::out_ptr(error));
    return checked_status(status, error, "rasm_metal_denoiser_create failed").and_then([&] -> std::expected<Unique_denoiser, std::string> {
        return denoiser ? std::expected<Unique_denoiser, std::string>{std::move(denoiser)} : std::unexpected{error_text(error, "rasm_metal_denoiser_create returned null denoiser")};
    });
}

auto make_oidn_device(RASMDenoiseTimingQueue* _Nonnull queue) -> std::expected<oidn::DeviceRef, std::string> {
    oidn::DeviceRef device = oidn::newMetalDevice(static_cast<id>(queue));
    if (!device) {
        return std::unexpected{std::string{"oidn::newMetalDevice failed"}};
    }
    device.commit();
    return check_oidn(device, "OIDN device commit failed").transform([&] { return std::move(device); });
}

template <oidn::Quality Quality>
auto make_warm_filter(oidn::DeviceRef& device, const Frame_buffers& scene) -> std::expected<oidn::FilterRef, std::string> {
    oidn::FilterRef filter = device.newFilter("RT");
    const oidn::BufferRef color = device.newBuffer(scene.color);
    const oidn::BufferRef output = device.newBuffer(scene.output);
    const oidn::BufferRef albedo = device.newBuffer(scene.albedo);
    const oidn::BufferRef normal = device.newBuffer(scene.normal);
    if (!filter || !color || !output || !albedo || !normal) {
        return std::unexpected{std::string{"Failed to bind persistent OIDN Metal buffers"}};
    }
    filter.setImage("color", color, oidn::Format::Float3, scene.width, scene.height, 0U, pixel_stride_bytes);
    filter.setImage("output", output, oidn::Format::Float3, scene.width, scene.height, 0U, pixel_stride_bytes);
    filter.setImage("albedo", albedo, oidn::Format::Float3, scene.width, scene.height, 0U, pixel_stride_bytes);
    filter.setImage("normal", normal, oidn::Format::Float3, scene.width, scene.height, 0U, pixel_stride_bytes);
    filter.set("hdr", true);
    filter.set("cleanAux", true);
    filter.set("quality", Quality);
    filter.commit();
    return check_oidn(device, "OIDN warm filter commit failed").transform([&] { return std::move(filter); });
}

template <oidn::Quality Quality>
auto make_warm_filters(oidn::DeviceRef& device, std::span<const Frame_buffers> frames) -> std::expected<std::vector<oidn::FilterRef>, std::string> {
    using Result = std::expected<std::vector<oidn::FilterRef>, std::string>;
    return std::ranges::fold_left(frames, Result{}, [&](Result held, const Frame_buffers& frame) {
        return std::move(held).and_then([&](std::vector<oidn::FilterRef> filters) {
            return make_warm_filter<Quality>(device, frame).transform([&](oidn::FilterRef filter) {
                filters.push_back(std::move(filter));
                return std::move(filters);
            });
        });
    });
}

auto evaluate_output_oracle(const Frame_buffers& scene) noexcept -> Oracle_summary {
    const std::size_t pixel_count = scene.clean_hdr.size() / channels_per_pixel;
    const std::span<const float> output = buffer_const_floats(scene.output, scene.clean_hdr.size());

    struct Acc {
        std::uint64_t digest{rasm::bench::digest_seed};
        double sq_err{0.0};
        bool finite{true};
    };

    const Acc summary = std::ranges::fold_left(std::views::indices(pixel_count), Acc{}, [&](Acc acc, std::size_t pixel) noexcept {
        const std::size_t base = pixel * channels_per_pixel;
        const float out_r = output[base];
        const float out_g = output[base + 1U];
        const float out_b = output[base + 2U];
        const bool ok = std::isfinite(out_r) && std::isfinite(out_g) && std::isfinite(out_b);
        const auto er = static_cast<double>(out_r - scene.clean_hdr[base]);
        const auto eg = static_cast<double>(out_g - scene.clean_hdr[base + 1U]);
        const auto eb = static_cast<double>(out_b - scene.clean_hdr[base + 2U]);
        const std::uint64_t next_digest = rasm::bench::mix_f32(rasm::bench::mix_f32(rasm::bench::mix_f32(acc.digest, out_r), out_g), out_b);
        return Acc{
            .digest = next_digest,
            .sq_err = acc.sq_err + (er * er) + (eg * eg) + (eb * eb),
            .finite = acc.finite && ok,
        };
    });
    return Oracle_summary{
        .digest = summary.digest,
        .denoised_mse = summary.sq_err / static_cast<double>(pixel_count * 3U),
        .all_finite = summary.finite,
    };
}

auto read_gpu_timing(const Command_buffers& commands) -> std::expected<Gpu_timing, std::string> {
    using Result = std::expected<Gpu_timing, std::string>;
    if (commands.empty()) {
        return std::unexpected{std::string{"No OIDN Metal command buffers were submitted"}};
    }
    return std::ranges::fold_left(commands, Result{}, [](Result held, id<MTLCommandBuffer> _Nonnull command) {
        return std::move(held).and_then([&](Gpu_timing timing) -> Result {
            const double gpu_start = [command GPUStartTime];
            const double gpu_end = [command GPUEndTime];
            const double kernel_start = [command kernelStartTime];
            const double kernel_end = [command kernelEndTime];
            return [command status] == MTLCommandBufferStatusCompleted && gpu_start > 0.0 && gpu_end > gpu_start && kernel_start > 0.0 && kernel_end >= kernel_start
                       ? Result{Gpu_timing{.gpu_seconds = timing.gpu_seconds + (gpu_end - gpu_start), .kernel_seconds = timing.kernel_seconds + (kernel_end - kernel_start)}}
                       : std::unexpected{std::string{"OIDN Metal command buffer failed or returned invalid timestamps"}};
        });
    });
}

auto reset_in_place(const Frame_buffers& scene) -> void { std::ranges::copy(buffer_const_floats(scene.color, scene.clean_hdr.size()), buffer_floats(scene.output, scene.clean_hdr.size()).begin()); }

auto checked_oracle(const Frame_buffers& frame) -> std::expected<Oracle_summary, std::string> {
    const auto oracle = evaluate_output_oracle(frame);
    return oracle.all_finite && oracle.digest != 0U && oracle.denoised_mse < frame.initial_mse * 0.5 ? std::expected<Oracle_summary, std::string>{oracle}
                                                                                                     : std::unexpected{std::string{"OIDN denoiser oracle failed to improve finite HDR output"}};
}

auto publish_frame_counters(benchmark::State& state, std::size_t pixel_count, std::size_t frames_per_iter, const Denoise_timing& total, std::string_view submit_counter) -> void {
    const auto total_pixels = static_cast<double>(state.iterations()) * static_cast<double>(pixel_count) * static_cast<double>(frames_per_iter);
    const auto total_bytes = static_cast<std::int64_t>(state.iterations()) * static_cast<std::int64_t>(pixel_count * pixel_stride_bytes * frames_per_iter);
    state.SetBytesProcessed(total_bytes);
    state.SetItemsProcessed(static_cast<std::int64_t>(total_pixels));
    state.SetComplexityN(static_cast<benchmark::ComplexityN>(pixel_count));
    state.counters["mpix_per_sec"] = benchmark::Counter{total_pixels / 1.0e6, benchmark::Counter::kIsRate};
    state.counters["gpu_execute_ms"] = benchmark::Counter{total.gpu.gpu_seconds * 1.0e3, benchmark::Counter::kAvgIterations};
    state.counters["kernel_submit_ms"] = benchmark::Counter{total.gpu.kernel_seconds * 1.0e3, benchmark::Counter::kAvgIterations};
    state.counters[std::string{submit_counter}] = benchmark::Counter{total.submit_seconds * 1.0e3, benchmark::Counter::kAvgIterations};
}

using Steady_now = std::chrono::steady_clock::time_point (&)() noexcept;

template <typename Submit>
auto submit_all_frames(std::size_t count, Submit& submit) -> std::expected<void, std::string> {
    return std::ranges::fold_left(std::views::indices(count), std::expected<void, std::string>{}, [&](std::expected<void, std::string> held, std::size_t index) {
        return std::move(held).and_then([&] { return submit(index); });
    });
}

template <typename Reset, typename Submit, typename Sync>
auto run_gpu_timed_loop(benchmark::State& state, RASMDenoiseTimingQueue* _Nonnull queue, std::span<const Frame_buffers> frames, Steady_now now, Reset reset, Submit submit, Sync sync)
    -> Denoise_timing {
    Denoise_timing total{};
    rasm::bench::Pmu_scope pmu{state};
    auto& commands = *[queue commands];
    while (state.KeepRunning()) {
        @autoreleasepool {
            {
                const rasm::bench::Scoped_measurement_pause pause{state, pmu};
                commands.clear();
                std::ranges::for_each(frames, reset);
            }
            const auto start = now();
            const auto submitted = submit_all_frames(frames.size(), submit);
            const auto submitted_at = now();
            const auto synced = sync();
            const auto completed_at = now();
            const auto measured = submitted.and_then([&] { return synced; }).and_then([&] {
                const rasm::bench::Scoped_measurement_pause pause{state, pmu};
                return read_gpu_timing(commands);
            });
            if (!measured) {
                state.SkipWithError(measured.error());
                break;
            }
            const auto elapsed = std::chrono::duration<double>{completed_at - start}.count();
            state.SetIterationTime(elapsed);
            total = Denoise_timing{
                .submit_seconds = total.submit_seconds + std::chrono::duration<double>{submitted_at - start}.count(),
                .gpu = Gpu_timing{.gpu_seconds = total.gpu.gpu_seconds + measured->gpu_seconds, .kernel_seconds = total.gpu.kernel_seconds + measured->kernel_seconds},
            };
        }
    }
    return total;
}

auto append_distinct_oracle(std::vector<Oracle_summary> oracles, Oracle_summary oracle) -> std::expected<std::vector<Oracle_summary>, std::string> {
    if (std::ranges::any_of(oracles, [digest = oracle.digest](const Oracle_summary& prior) { return prior.digest == digest; })) {
        return std::unexpected{std::string{"Distinct frame inputs produced the same warmup digest"}};
    }
    oracles.push_back(oracle);
    return oracles;
}

auto matches_warmed_oracles(std::span<const Frame_buffers> frames, std::span<const Oracle_summary> expected) -> bool {
    return std::ranges::all_of(std::views::indices(frames.size()), [&](std::size_t index) {
        return checked_oracle(frames[index]).transform([digest = expected[index].digest](Oracle_summary actual) { return actual.digest == digest; }).value_or(false);
    });
}

template <typename Reset, typename Submit, typename Sync>
auto warm_frame_oracles(std::span<const Frame_buffers> frames, Reset& reset, Submit& submit, Sync& sync) -> std::expected<std::vector<Oracle_summary>, std::string> {
    using Oracles = std::expected<std::vector<Oracle_summary>, std::string>;
    return std::ranges::fold_left(std::views::indices(frames.size()), Oracles{}, [&](Oracles held, std::size_t index) {
        return std::move(held).and_then([&](std::vector<Oracle_summary> oracles) {
            const auto& frame = frames[index];
            reset(frame);
            const auto submitted = submit(index);
            const auto synced = sync();
            return submitted.and_then([&] { return synced; }).and_then([&] { return checked_oracle(frame); }).and_then([&](Oracle_summary oracle) {
                return append_distinct_oracle(std::move(oracles), oracle);
            });
        });
    });
}

template <typename Reset, typename Submit, typename Sync>
auto run_denoise_benchmark(
    benchmark::State& state, RASMDenoiseTimingQueue* _Nonnull queue, std::span<const Frame_buffers> frames, Steady_now now, Reset reset, Submit submit, Sync sync, std::string_view submit_counter)
    -> std::expected<void, std::string> {
    return warm_frame_oracles(frames, reset, submit, sync).and_then([&](const std::vector<Oracle_summary>& expected) -> std::expected<void, std::string> {
        std::ranges::for_each(frames, [](const Frame_buffers& frame) { std::ranges::fill(buffer_floats(frame.output, frame.clean_hdr.size()), std::numeric_limits<float>::quiet_NaN()); });
        const auto total = run_gpu_timed_loop(state, queue, frames, now, reset, submit, sync);
        [queue commands]->clear();
        if (!state.skipped()) {
            rasm::bench::verify_oracle(state, matches_warmed_oracles(frames, expected), "OIDN output differs from its independently warmed frame");
            if (!state.skipped()) {
                publish_frame_counters(state, frames.front().clean_hdr.size() / channels_per_pixel, frames.size(), total, submit_counter);
            }
        }
        return {};
    });
}

template <rasm_metal_denoise_quality Quality>
auto run_cold_commit_frames(benchmark::State& state, RASMDenoiseTimingQueue* _Nonnull queue, Unique_denoiser& denoiser, std::span<const Frame_buffers> frames, Steady_now now)
    -> std::expected<void, std::string> {
    const auto requests = frames | std::views::transform([](const Frame_buffers& frame) { return make_request(frame, Quality); }) | std::ranges::to<std::vector>();
    return run_denoise_benchmark(
        state,
        queue,
        frames,
        now,
        reset_in_place,
        [&](std::size_t index) { return execute_request(*denoiser, requests[index], "rasm_metal_denoiser_execute failed"); },
        [&] { return sync_denoiser(*denoiser, "rasm_metal_denoiser_sync failed"); },
        "cpu_commit_ms");
}

template <rasm_metal_denoise_quality Quality, std::size_t Frames>
auto run_cold_commit_on_queue(benchmark::State& state, RASMDenoiseTimingQueue* _Nonnull queue, std::uint32_t width, std::uint32_t height, Steady_now now) -> std::expected<void, std::string> {
    return make_denoiser(queue).and_then([&](Unique_denoiser denoiser) {
        return make_frames<Frames>([queue device], width, height).and_then([&](const std::vector<Frame_buffers>& frames) {
            return run_cold_commit_frames<Quality>(state, queue, denoiser, frames, now);
        });
    });
}

template <rasm_metal_denoise_quality Quality, std::size_t Frames = 1U>
auto denoise_cold_commit(benchmark::State& state, Steady_now now) -> void {
    @autoreleasepool {
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        const auto result = make_metal_host().and_then([&](RASMDenoiseTimingQueue* _Nonnull queue) { return run_cold_commit_on_queue<Quality, Frames>(state, queue, width, height, now); });
        if (!result) {
            state.SkipWithError(result.error());
        }
    }
}

template <oidn::Quality Quality>
auto run_warm_reuse_frames(benchmark::State& state, RASMDenoiseTimingQueue* _Nonnull queue, oidn::DeviceRef& device, std::span<const Frame_buffers> frames, Steady_now now)
    -> std::expected<void, std::string> {
    return make_warm_filters<Quality>(device, frames).and_then([&](std::vector<oidn::FilterRef> filters) {
        return run_denoise_benchmark(
            state,
            queue,
            frames,
            now,
            [](const Frame_buffers&) {},
            [&](std::size_t index) {
                filters[index].executeAsync();
                return check_oidn(device, "OIDN executeAsync failed");
            },
            [&] {
                device.sync();
                return check_oidn(device, "OIDN sync failed");
            },
            "cpu_encode_ms");
    });
}

template <oidn::Quality Quality, std::size_t Frames>
auto run_warm_reuse_on_queue(benchmark::State& state, RASMDenoiseTimingQueue* _Nonnull queue, std::uint32_t width, std::uint32_t height, Steady_now now) -> std::expected<void, std::string> {
    return make_oidn_device(queue).and_then([&](oidn::DeviceRef device) {
        return make_frames<Frames>([queue device], width, height).and_then([&](const std::vector<Frame_buffers>& frames) { return run_warm_reuse_frames<Quality>(state, queue, device, frames, now); });
    });
}

template <oidn::Quality Quality, std::size_t Frames = 1U>
auto denoise_warm_reuse(benchmark::State& state, Steady_now now) -> void {
    @autoreleasepool {
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        const auto result = make_metal_host().and_then([&](RASMDenoiseTimingQueue* _Nonnull queue) { return run_warm_reuse_on_queue<Quality, Frames>(state, queue, width, height, now); });
        if (!result) {
            state.SkipWithError(result.error());
        }
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 6>{
            benchmark::RegisterBenchmark("Metal/DenoiseColdCommitFast", [](benchmark::State& state) { denoise_cold_commit<rasm_metal_denoise_quality_fast>(state, std::chrono::steady_clock::now); })
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseColdCommitBalanced",
                                         [](benchmark::State& state) { denoise_cold_commit<rasm_metal_denoise_quality_balanced>(state, std::chrono::steady_clock::now); })
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseWarmReuseFast", [](benchmark::State& state) { denoise_warm_reuse<oidn::Quality::Fast>(state, std::chrono::steady_clock::now); })
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseWarmReuseBalanced", [](benchmark::State& state) { denoise_warm_reuse<oidn::Quality::Balanced>(state, std::chrono::steady_clock::now); })
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseColdCommit2FrameFast",
                                         [](benchmark::State& state) { denoise_cold_commit<rasm_metal_denoise_quality_fast, 2U>(state, std::chrono::steady_clock::now); })
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoisePipelined2FrameFast", [](benchmark::State& state) { denoise_warm_reuse<oidn::Quality::Fast, 2U>(state, std::chrono::steady_clock::now); })
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
        };
    });
}
