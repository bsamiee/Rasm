#if !__has_feature(objc_arc)
#error "tests/benchmarks/cpp/metal/denoise/main.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#import <Metal/MTLBlitCommandEncoder.h>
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
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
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
#include "metal/bridge.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t channels_per_pixel = 4U;
constexpr std::size_t pixel_stride_bytes = channels_per_pixel * sizeof(float);
constexpr std::uint32_t scene_seed = 0x51A0'2026U;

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
    std::vector<float> clean_hdr;
    std::vector<float> noisy_hdr;
    id<MTLBuffer> _Nonnull image;
    id<MTLBuffer> _Nonnull albedo;
    id<MTLBuffer> _Nonnull normal;
    double initial_mse{0.0};
};

struct Metal_host {
    id<MTLDevice> _Nonnull device;
    id<MTLCommandQueue> _Nonnull queue;
    id<MTLBuffer> _Nonnull marker;
};

struct Denoise_fixture {
    Metal_host host;
    Unique_denoiser denoiser;
};

struct Warm_pipeline {
    Metal_host host;
    Frame_buffers scene;
    oidn::DeviceRef device;
    oidn::FilterRef filter;
};

struct Gpu_timing {
    double gpu_seconds{0.0};
    double kernel_seconds{0.0};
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
    return checked_status(rasm_metal_denoiser_execute(&denoiser, &request, std::out_ptr(error)), error, fallback);
}

auto execute_pair(rasm_metal_denoiser& denoiser, const rasm_metal_denoise_request& first, const rasm_metal_denoise_request& second) -> std::expected<void, std::string> {
    return execute_request(denoiser, first, "Frame A execute failed").and_then([&] { return execute_request(denoiser, second, "Frame B execute failed"); });
}

auto sync_denoiser(rasm_metal_denoiser& denoiser, std::string_view fallback) -> std::expected<void, std::string> {
    Unique_error error{};
    return checked_status(rasm_metal_denoiser_sync(&denoiser, std::out_ptr(error)), error, fallback);
}

auto make_request(const Frame_buffers& scene, std::uint32_t width, std::uint32_t height, rasm_metal_denoise_quality quality) noexcept -> rasm_metal_denoise_request {
    return rasm_metal_denoise_request{
        .image_buffer = (__bridge void*)scene.image,
        .albedo_buffer = (__bridge void*)scene.albedo,
        .normal_buffer = (__bridge void*)scene.normal,
        .width = width,
        .height = height,
        .kind = rasm_metal_denoise_kind_beauty,
        .quality = quality,
        .flags = rasm_metal_denoise_flags_clean_aux,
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

auto make_metal_host() -> std::expected<Metal_host, std::string> {
    const id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    if (device == nil) {
        return std::unexpected{std::string{"Metal device unavailable"}};
    }
    const auto active_device = static_cast<id<MTLDevice> _Nonnull>(device);
    const id<MTLCommandQueue> _Nullable queue = [active_device newCommandQueue];
    const id<MTLBuffer> _Nullable marker = [active_device newBufferWithLength:16U options:MTLResourceStorageModeShared];
    if (queue == nil || marker == nil) {
        return std::unexpected{std::string{"Metal command queue or marker unavailable"}};
    }
    return Metal_host{
        .device = active_device,
        .queue = static_cast<id<MTLCommandQueue> _Nonnull>(queue),
        .marker = static_cast<id<MTLBuffer> _Nonnull>(marker),
    };
}

auto commit_marker(id<MTLCommandQueue> _Nonnull queue, id<MTLBuffer> _Nonnull marker, std::uint8_t tag) -> std::expected<id<MTLCommandBuffer> _Nonnull, std::string> {
    const id<MTLCommandBuffer> _Nullable command_buffer = [queue commandBuffer];
    if (command_buffer == nil) {
        return std::unexpected{std::string{"Failed to create Metal marker command buffer"}};
    }
    const auto active_cb = static_cast<id<MTLCommandBuffer> _Nonnull>(command_buffer);
    const id<MTLBlitCommandEncoder> _Nullable blit = [active_cb blitCommandEncoder];
    if (blit == nil) {
        return std::unexpected{std::string{"Failed to create Metal marker blit encoder"}};
    }
    [blit fillBuffer:marker range:NSMakeRange(0U, 4U) value:tag];
    [blit endEncoding];
    [active_cb commit];
    return active_cb;
}

auto wall_albedo(float uu) noexcept -> std::array<float, 3> {
    if (uu < 0.22F) {
        return {0.78F, 0.24F, 0.20F};
    }
    if (uu > 0.78F) {
        return {0.22F, 0.74F, 0.30F};
    }
    return {0.68F, 0.66F, 0.62F};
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

auto make_scene_buffers(id<MTLDevice> _Nonnull device, std::size_t width, std::size_t height) -> std::expected<Frame_buffers, std::string> {
    const std::size_t pixel_count = width * height;
    const std::size_t float_count = pixel_count * channels_per_pixel;
    const std::size_t byte_count = pixel_count * pixel_stride_bytes;
    const id<MTLBuffer> _Nullable image = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    const id<MTLBuffer> _Nullable albedo = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    const id<MTLBuffer> _Nullable normal = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    if (image == nil || albedo == nil || normal == nil) {
        return std::unexpected{std::string{"Failed to allocate shared Metal HDR/AOV buffers"}};
    }
    const auto active_image = static_cast<id<MTLBuffer> _Nonnull>(image);
    const auto active_albedo = static_cast<id<MTLBuffer> _Nonnull>(albedo);
    const auto active_normal = static_cast<id<MTLBuffer> _Nonnull>(normal);
    std::vector<float> clean_hdr(float_count);
    std::vector<float> noisy_hdr(float_count);
    const std::span<float> albedo_out = buffer_floats(active_albedo, float_count);
    const std::span<float> normal_out = buffer_floats(active_normal, float_count);
    rasm::bench::Deterministic_lcg lcg{scene_seed ^ static_cast<std::uint32_t>((width * 31U) + height)};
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
        std::ranges::copy(sample.noisy, std::span{noisy_hdr}.subspan(base, channels_per_pixel).begin());
        std::ranges::copy(sample.albedo, albedo_out.subspan(base, channels_per_pixel).begin());
        std::ranges::copy(sample.normal, normal_out.subspan(base, channels_per_pixel).begin());
        return acc + sample.sq_err;
    });
    std::ranges::copy(noisy_hdr, buffer_floats(active_image, float_count).begin());
    return Frame_buffers{
        .clean_hdr = std::move(clean_hdr),
        .noisy_hdr = std::move(noisy_hdr),
        .image = active_image,
        .albedo = active_albedo,
        .normal = active_normal,
        .initial_mse = sq_err_sum / static_cast<double>(pixel_count * 3U),
    };
}

auto make_denoise_fixture() -> std::expected<Denoise_fixture, std::string> {
    std::expected<Metal_host, std::string> host = make_metal_host();
    if (!host) {
        return std::unexpected{std::move(host.error())};
    }
    Unique_denoiser denoiser{};
    Unique_error create_error{};
    const rasm_metal_status created = rasm_metal_denoiser_create(RASM_METAL_INTERFACE_DIGEST, (__bridge void*)host->queue, std::out_ptr(denoiser), std::out_ptr(create_error));
    return checked_status(created, create_error, "rasm_metal_denoiser_create failed").and_then([&] -> std::expected<Denoise_fixture, std::string> {
        return denoiser ? std::expected<Denoise_fixture, std::string>{Denoise_fixture{.host = std::move(*host), .denoiser = std::move(denoiser)}}
                        : std::unexpected{error_text(create_error, "rasm_metal_denoiser_create returned null denoiser")};
    });
}

template <oidn::Quality Quality>
auto make_warm_pipeline(std::uint32_t width, std::uint32_t height) -> std::expected<Warm_pipeline, std::string> {
    std::expected<Metal_host, std::string> host = make_metal_host();
    if (!host) {
        return std::unexpected{std::move(host.error())};
    }
    std::expected<Frame_buffers, std::string> scene = make_scene_buffers(host->device, width, height);
    if (!scene) {
        return std::unexpected{std::move(scene.error())};
    }
    oidn::DeviceRef oidn_device = oidn::newMetalDevice(host->queue);
    if (!oidn_device) {
        return std::unexpected{std::string{"oidn::newMetalDevice failed"}};
    }
    oidn_device.commit();
    oidn::FilterRef filter = oidn_device.newFilter("RT");
    const oidn::BufferRef color_buf = oidn_device.newBuffer(scene->image);
    const oidn::BufferRef albedo_buf = oidn_device.newBuffer(scene->albedo);
    const oidn::BufferRef normal_buf = oidn_device.newBuffer(scene->normal);
    if (!filter || !color_buf || !albedo_buf || !normal_buf) {
        return std::unexpected{std::string{"Failed to bind persistent OIDN Metal buffers"}};
    }
    filter.setImage("color", color_buf, oidn::Format::Float3, width, height, 0U, pixel_stride_bytes);
    filter.setImage("output", color_buf, oidn::Format::Float3, width, height, 0U, pixel_stride_bytes);
    filter.setImage("albedo", albedo_buf, oidn::Format::Float3, width, height, 0U, pixel_stride_bytes);
    filter.setImage("normal", normal_buf, oidn::Format::Float3, width, height, 0U, pixel_stride_bytes);
    filter.set("hdr", true);
    filter.set("cleanAux", true);
    filter.set("quality", Quality);
    filter.commit();
    filter.executeAsync();
    oidn_device.sync();
    return check_oidn(oidn_device, "OIDN warm-reuse warmup failed").transform([&] {
        return Warm_pipeline{.host = std::move(*host), .scene = std::move(*scene), .device = std::move(oidn_device), .filter = std::move(filter)};
    });
}

auto evaluate_output_oracle(const Frame_buffers& scene, std::size_t pixel_count) noexcept -> Oracle_summary {
    const std::span<const float> output = buffer_const_floats(scene.image, pixel_count * channels_per_pixel);
    const std::size_t sample_stride = std::ranges::max(std::size_t{1U}, pixel_count / 4096U);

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
        const std::uint64_t next_digest = (pixel % sample_stride) == 0U ? rasm::bench::mix_f32(rasm::bench::mix_f32(rasm::bench::mix_f32(acc.digest, out_r), out_g), out_b) : acc.digest;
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

template <typename Submit, typename Sync>
auto measure_gpu_bracket(const Metal_host& host, Submit submit, Sync sync) -> std::expected<Gpu_timing, std::string> {
    @autoreleasepool {
        const std::expected<id<MTLCommandBuffer> _Nonnull, std::string> start_cb = commit_marker(host.queue, host.marker, 1U);
        if (!start_cb) {
            return std::unexpected{start_cb.error()};
        }
        if (const std::expected<void, std::string> submitted = submit(); !submitted) {
            return std::unexpected{submitted.error()};
        }
        if (const std::expected<void, std::string> synced = sync(); !synced) {
            return std::unexpected{synced.error()};
        }
        const std::expected<id<MTLCommandBuffer> _Nonnull, std::string> end_cb = commit_marker(host.queue, host.marker, 2U);
        if (!end_cb) {
            return std::unexpected{end_cb.error()};
        }
        [*end_cb waitUntilCompleted];
        if ([*end_cb status] == MTLCommandBufferStatusError) {
            return std::unexpected{std::string{"Metal marker command buffer failed"}};
        }
        const double gpu_start = [*start_cb GPUStartTime];
        const double gpu_end = [*end_cb GPUEndTime];
        const double kernel_start = [*start_cb kernelStartTime];
        const double kernel_end = [*end_cb kernelEndTime];
        const double gpu_delta = gpu_end > gpu_start ? gpu_end - gpu_start : 0.0;
        const double kernel_delta = kernel_end > kernel_start ? kernel_end - kernel_start : 0.0;
        return gpu_delta > 0.0 ? std::expected<Gpu_timing, std::string>{Gpu_timing{.gpu_seconds = gpu_delta, .kernel_seconds = kernel_delta}}
                               : std::unexpected{std::string{"Metal GPU timestamp returned zero duration"}};
    }
}

auto publish_frame_counters(benchmark::State& state, std::size_t pixel_count, std::size_t frames_per_iter, double kernel_seconds) -> void {
    const auto total_pixels = static_cast<double>(state.iterations()) * static_cast<double>(pixel_count) * static_cast<double>(frames_per_iter);
    const auto total_bytes = static_cast<std::int64_t>(state.iterations()) * static_cast<std::int64_t>(pixel_count * pixel_stride_bytes * frames_per_iter);
    state.SetBytesProcessed(total_bytes);
    state.SetItemsProcessed(static_cast<std::int64_t>(total_pixels));
    state.SetComplexityN(static_cast<benchmark::ComplexityN>(pixel_count));
    state.counters["mpix_per_sec"] = benchmark::Counter{total_pixels / 1.0e6, benchmark::Counter::kIsRate};
    state.counters["kernel_submit_ms"] = benchmark::Counter{kernel_seconds * 1.0e3, benchmark::Counter::kDefaults};
}

template <typename Step>
auto run_gpu_timed_loop(benchmark::State& state, Step step) -> double {
    double last_kernel_seconds = 0.0;
    const rasm::bench::Pmu_scope pmu{state};
    while (state.KeepRunning()) {
        const std::expected<Gpu_timing, std::string> timing = step();
        if (!timing) {
            state.SkipWithError(timing.error());
            break;
        }
        state.SetIterationTime(timing->gpu_seconds);
        last_kernel_seconds = timing->kernel_seconds;
    }
    return last_kernel_seconds;
}

template <rasm_metal_denoise_quality Quality>
auto denoise_cold_commit(benchmark::State& state) -> void {
    @autoreleasepool {
        std::expected<Denoise_fixture, std::string> fixture = make_denoise_fixture();
        if (!fixture) {
            state.SkipWithError(fixture.error());
            return;
        }
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        std::expected<Frame_buffers, std::string> scene = make_scene_buffers(fixture->host.device, width, height);
        if (!scene) {
            state.SkipWithError(scene.error());
            return;
        }
        const rasm_metal_denoise_request request = make_request(*scene, width, height, Quality);
        const std::expected<void, std::string> warmed =
            execute_request(*fixture->denoiser, request, "warmup execute failed").and_then([&] { return sync_denoiser(*fixture->denoiser, "warmup sync failed"); });
        if (!warmed) {
            state.SkipWithError(warmed.error());
            return;
        }
        const std::size_t pixel_count = std::size_t{width} * std::size_t{height};
        const std::span<float> dst = buffer_floats(scene->image, pixel_count * channels_per_pixel);
        const double kernel_seconds = run_gpu_timed_loop(state, [&] {
            std::ranges::copy(scene->noisy_hdr, dst.begin());
            return measure_gpu_bracket(
                fixture->host,
                [&] { return execute_request(*fixture->denoiser, request, "rasm_metal_denoiser_execute failed"); },
                [&] { return sync_denoiser(*fixture->denoiser, "rasm_metal_denoiser_sync failed"); });
        });
        if (!state.skipped()) {
            const Oracle_summary oracle = evaluate_output_oracle(*scene, pixel_count);
            rasm::bench::verify_oracle(state, oracle.all_finite && oracle.digest != 0U && oracle.denoised_mse < scene->initial_mse * 0.5, "OIDN cold-commit denoiser oracle failed");
            publish_frame_counters(state, pixel_count, 1U, kernel_seconds);
        }
    }
}

template <oidn::Quality Quality>
auto denoise_warm_reuse(benchmark::State& state) -> void {
    @autoreleasepool {
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        std::expected<Warm_pipeline, std::string> pipeline = make_warm_pipeline<Quality>(width, height);
        if (!pipeline) {
            state.SkipWithError(pipeline.error());
            return;
        }
        const std::size_t pixel_count = std::size_t{width} * std::size_t{height};
        const std::span<float> dst = buffer_floats(pipeline->scene.image, pixel_count * channels_per_pixel);
        const double kernel_seconds = run_gpu_timed_loop(state, [&] {
            std::ranges::copy(pipeline->scene.noisy_hdr, dst.begin());
            return measure_gpu_bracket(
                pipeline->host,
                [&] {
                    pipeline->filter.executeAsync();
                    return check_oidn(pipeline->device, "OIDN executeAsync failed");
                },
                [&] {
                    pipeline->device.sync();
                    return check_oidn(pipeline->device, "OIDN sync failed");
                });
        });
        if (!state.skipped()) {
            const Oracle_summary oracle = evaluate_output_oracle(pipeline->scene, pixel_count);
            rasm::bench::verify_oracle(state, oracle.all_finite && oracle.digest != 0U && oracle.denoised_mse < pipeline->scene.initial_mse * 0.5, "OIDN warm-reuse denoiser oracle failed");
            publish_frame_counters(state, pixel_count, 1U, kernel_seconds);
        }
    }
}

auto denoise_pipelined_2frame(benchmark::State& state) -> void {
    @autoreleasepool {
        std::expected<Denoise_fixture, std::string> fixture = make_denoise_fixture();
        if (!fixture) {
            state.SkipWithError(fixture.error());
            return;
        }
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        std::expected<Frame_buffers, std::string> frame_a = make_scene_buffers(fixture->host.device, width, height);
        std::expected<Frame_buffers, std::string> frame_b = make_scene_buffers(fixture->host.device, width, height);
        if (!frame_a || !frame_b) {
            state.SkipWithError("Failed to allocate pipelined Metal HDR/AOV buffers");
            return;
        }
        const rasm_metal_denoise_request req_a = make_request(*frame_a, width, height, rasm_metal_denoise_quality_fast);
        const rasm_metal_denoise_request req_b = make_request(*frame_b, width, height, rasm_metal_denoise_quality_fast);
        const std::expected<void, std::string> warmed =
            execute_request(*fixture->denoiser, req_a, "pipelined warmup execute failed").and_then([&] { return sync_denoiser(*fixture->denoiser, "pipelined warmup sync failed"); });
        if (!warmed) {
            state.SkipWithError(warmed.error());
            return;
        }
        const std::size_t pixel_count = std::size_t{width} * std::size_t{height};
        const std::span<float> dst_a = buffer_floats(frame_a->image, pixel_count * channels_per_pixel);
        const std::span<float> dst_b = buffer_floats(frame_b->image, pixel_count * channels_per_pixel);
        const double kernel_seconds = run_gpu_timed_loop(state, [&] {
            std::ranges::copy(frame_a->noisy_hdr, dst_a.begin());
            std::ranges::copy(frame_b->noisy_hdr, dst_b.begin());
            return measure_gpu_bracket(fixture->host, [&] { return execute_pair(*fixture->denoiser, req_a, req_b); }, [&] { return sync_denoiser(*fixture->denoiser, "Pipelined sync failed"); });
        });
        if (!state.skipped()) {
            const Oracle_summary oracle_a = evaluate_output_oracle(*frame_a, pixel_count);
            const Oracle_summary oracle_b = evaluate_output_oracle(*frame_b, pixel_count);
            rasm::bench::verify_oracle(state,
                                       oracle_a.all_finite && oracle_b.all_finite && oracle_a.digest == oracle_b.digest && oracle_a.denoised_mse < frame_a->initial_mse * 0.5,
                                       "OIDN 2-frame pipelined oracle mismatch");
            publish_frame_counters(state, pixel_count, 2U, kernel_seconds);
        }
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    return rasm::bench::run_main(rasm::bench::command_args(argv, static_cast<std::size_t>(argc)), [] {
        return std::array<const benchmark::Benchmark*, 5>{
            benchmark::RegisterBenchmark("Metal/DenoiseColdCommitFast", denoise_cold_commit<rasm_metal_denoise_quality_fast>)
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseColdCommitBalanced", denoise_cold_commit<rasm_metal_denoise_quality_balanced>)
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseWarmReuseFast", denoise_warm_reuse<oidn::Quality::Fast>)
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoiseWarmReuseBalanced", denoise_warm_reuse<oidn::Quality::Balanced>)
                ->Args({512, 512})
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
            benchmark::RegisterBenchmark("Metal/DenoisePipelined2FrameFast", denoise_pipelined_2frame)
                ->Args({1920, 1080})
                ->Args({3840, 2160})
                ->UseManualTime()
                ->Unit(benchmark::kMillisecond)
                ->Complexity(benchmark::oN),
        };
    });
}
