#if !__has_feature(objc_arc)
#error "Denoising workloads compile with -fobjc-arc"
#endif

#import <Foundation/NSError.h>
#import <Metal/MTL4CommandAllocator.h>
#import <Metal/MTL4CommandBuffer.h>
#import <Metal/MTL4CommandQueue.h>
#import <Metal/MTL4CommitFeedback.h>
#import <Metal/MTL4Compiler.h>
#import <Metal/MTLBlitCommandEncoder.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLResidencySet.h>
#import <Metal/MTLTexture.h>
#import <MetalFX/MTL4FXSpatialScaler.h>
#import <MetalFX/MTL4FXTemporalScaler.h>
#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <latch>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "graphics/denoising/denoiser.h"
#include "metal/buffer.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"
#include "scene.hpp"

namespace rasm::bench::denoising {

namespace {

using test::metal::buffer_span;
using test::metal::Gpu_interval;

// --- [MODELS] --------------------------------------------------------------------------

struct Destroys_fx_error {
    static auto operator()(const rasm_metal_error* error) noexcept -> void { rasm_metal_error_destroy(error); }
};

struct Fx_commit_report {
    std::latch done{1};
    double gpu_start{};
    double gpu_end{};
    bool ok{false};
};

struct Fx_commit_result {
    std::shared_ptr<Fx_commit_report> report;
    double encode_ns;
};

struct Fx_residency {
    id<MTLResidencySet> _Nonnull set;
    double residency_ns;
    std::size_t residency_bytes;
    std::size_t allocations;
};

struct Fx_runtime {
    id<MTLDevice> _Nonnull device;
    id<MTL4CommandQueue> _Nonnull queue;
    id<MTL4Compiler> _Nonnull compiler;
    std::array<id<MTL4CommandAllocator>, 2> allocators;
    std::array<id<MTL4CommandBuffer>, 2> command_buffers;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto open_fx_runtime() -> std::expected<Fx_runtime, std::string> {
    return test::metal::select_device().transform_error(described).and_then([](id<MTLDevice> _Nonnull device) -> std::expected<Fx_runtime, std::string> {
        const id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
        NSError* compiler_err = nil;
        const id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&compiler_err];
        const id<MTL4CommandAllocator> alloc_a = [device newCommandAllocator];
        const id<MTL4CommandAllocator> alloc_b = [device newCommandAllocator];
        const id<MTL4CommandBuffer> cb_a = [device newCommandBuffer];
        const id<MTL4CommandBuffer> cb_b = [device newCommandBuffer];
        return queue != nil && compiler != nil && alloc_a != nil && alloc_b != nil && cb_a != nil && cb_b != nil ? std::expected<Fx_runtime, std::string>{Fx_runtime{
                                                                                                                       .device = device,
                                                                                                                       .queue = queue,
                                                                                                                       .compiler = compiler,
                                                                                                                       .allocators = {alloc_a, alloc_b},
                                                                                                                       .command_buffers = {cb_a, cb_b},
                                                                                                                   }}
                                                                                                                 : std::unexpected{std::string{"Cannot create Metal 4 runtime for MetalFX"}};
    });
}

auto create_private_texture(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, MTLPixelFormat format, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, std::string> {
    MTLTextureDescriptor* const desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = usage;
    const id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    return tex != nil ? std::expected<id<MTLTexture>, std::string>{tex} : std::unexpected{std::string{"Cannot create MetalFX private texture"}};
}

auto upload_shared_texture(
    id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> bytes, std::size_t row_bytes)
    -> std::expected<id<MTLTexture>, std::string> {
    MTLTextureDescriptor* const desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = usage;
    const id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    const auto populated = [&] -> id<MTLTexture> {
        [tex replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:bytes.data() bytesPerRow:row_bytes];
        return tex;
    };
    return tex != nil ? std::expected<id<MTLTexture>, std::string>{populated()} : std::unexpected{std::string{"Cannot create MetalFX shared input texture"}};
}

auto half4_texture(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, MTLTextureUsage usage, std::uint32_t frame) -> std::expected<id<MTLTexture>, std::string> {
    Deterministic_lcg lcg{denoising_seed ^ 0xF00DU ^ (frame * 0x9E37U) ^ width};
    const auto texels = std::views::indices(std::size_t{width} * height * 4U)
                        | std::views::transform([&](std::size_t idx) { return static_cast<_Float16>((idx % 4U) == 3U ? 1.0F : static_cast<float>(0.08 + 0.85 * lcg.next_unit())); })
                        | std::ranges::to<std::vector>();
    return upload_shared_texture(device, width, height, MTLPixelFormatRGBA16Float, usage, std::as_bytes(std::span{texels}), std::size_t{width} * 4U * sizeof(_Float16));
}

auto depth_r32_texture(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, std::string> {
    const auto texels = std::views::indices(std::size_t{width} * height) | std::views::transform([width, height](std::size_t idx) {
        const float across = static_cast<float>(idx % width) / static_cast<float>(std::max(1U, width));
        const auto row = idx / width;
        const float down = static_cast<float>(row) / static_cast<float>(std::max(1U, height));
        return 0.15F + 0.7F * (0.5F * across + 0.5F * down);
    }) | std::ranges::to<std::vector>();
    return upload_shared_texture(device, width, height, MTLPixelFormatR32Float, usage, std::as_bytes(std::span{texels}), std::size_t{width} * sizeof(float));
}

auto motion_rg16_texture(id<MTLDevice> _Nonnull device, std::uint32_t width, std::uint32_t height, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, std::string> {
    const auto texels = std::views::indices(std::size_t{width} * height * 2U)
                        | std::views::transform([](std::size_t idx) { return static_cast<_Float16>((idx % 2U) == 0U ? 0.5F : -0.25F); })
                        | std::ranges::to<std::vector>();
    return upload_shared_texture(device, width, height, MTLPixelFormatRG16Float, usage, std::as_bytes(std::span{texels}), std::size_t{width} * 2U * sizeof(_Float16));
}

auto make_residency(const Fx_runtime& runtime, std::span<const id<MTLAllocation>> resources, const std::function<std::chrono::steady_clock::time_point()>& now)
    -> std::expected<Fx_residency, std::string> {
    MTLResidencySetDescriptor* const desc = [MTLResidencySetDescriptor new];
    desc.initialCapacity = resources.size();
    NSError* err = nil;
    const id<MTLResidencySet> set = [runtime.device newResidencySetWithDescriptor:desc error:&err];
    const auto populate = [&] -> Fx_residency {
        std::ranges::for_each(resources, [set](id<MTLAllocation> res) { [set addAllocation:res]; });
        const auto start = now();
        [set commit];
        [set requestResidency];
        [runtime.queue addResidencySet:set];
        const std::chrono::duration<double, std::nano> elapsed = now() - start;
        return Fx_residency{.set = set, .residency_ns = elapsed.count(), .residency_bytes = set.allocatedSize, .allocations = set.allocationCount};
    };
    return set != nil ? std::expected<Fx_residency, std::string>{populate()} : std::unexpected{std::string{"Cannot create Metal 4 residency set for MetalFX"}};
}

auto copy_and_digest_half4(id<MTLCommandBuffer> _Nonnull cmd,
    id<MTLBlitCommandEncoder> _Nonnull blit,
    id<MTLTexture> _Nonnull private_tex,
    id<MTLBuffer> _Nonnull staging,
    std::uint32_t width,
    std::uint32_t height,
    std::size_t row_bytes,
    std::size_t total_bytes) -> std::expected<std::uint64_t, std::string> {
    [blit copyFromTexture:private_tex
                     sourceSlice:0
                     sourceLevel:0
                    sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(width, height, 1)
                        toBuffer:staging
               destinationOffset:0
          destinationBytesPerRow:row_bytes
        destinationBytesPerImage:total_bytes];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    const auto halfs = buffer_span<const _Float16>(staging).first(std::size_t{width} * height * 4U);
    const auto floats = halfs | std::views::transform([](_Float16 val) { return static_cast<float>(val); }) | std::ranges::to<std::vector>();
    const bool all_finite = std::ranges::all_of(floats, [](float val) { return std::isfinite(val); });
    return cmd.status == MTLCommandBufferStatusCompleted && all_finite ? std::expected<std::uint64_t, std::string>{digest(floats)}
                                                                       : std::unexpected{std::string{"MetalFX output readback failed or contained non-finite values"}};
}

auto readback_half4_digest(id<MTLDevice> _Nonnull device, id<MTLTexture> _Nonnull private_tex, std::uint32_t width, std::uint32_t height) -> std::expected<std::uint64_t, std::string> {
    const std::size_t row_bytes = std::size_t{width} * 4U * sizeof(_Float16);
    const std::size_t total_bytes = row_bytes * height;
    const id<MTLBuffer> staging = [device newBufferWithLength:total_bytes options:MTLResourceStorageModeShared];
    const id<MTLCommandQueue> blit_queue = [device newCommandQueue];
    const id<MTLCommandBuffer> cmd = [blit_queue commandBuffer];
    const id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    return staging != nil && blit_queue != nil && cmd != nil && blit != nil ? copy_and_digest_half4(cmd, blit, private_tex, staging, width, height, row_bytes, total_bytes)
                                                                            : std::unexpected{std::string{"Cannot create readback staging resources for MetalFX"}};
}

auto run_fx_loop(benchmark::State& state,
    const Fx_runtime& runtime,
    const Fx_residency& residency,
    id<MTLTexture> _Nonnull output,
    std::uint32_t width,
    std::uint32_t height,
    std::size_t resource_bytes,
    std::size_t bytes_per_frame,
    const std::function<std::chrono::steady_clock::time_point()>& now,
    std::invocable<id<MTL4CommandBuffer>, std::size_t> auto encode_frame) -> std::expected<void, std::string> {
    const auto submit_slot = [&](std::size_t slot, std::size_t frame_idx) -> Fx_commit_result {
        const auto enc_start = now();
        [runtime.allocators[slot] reset];
        [runtime.command_buffers[slot] beginCommandBufferWithAllocator:runtime.allocators[slot]];
        encode_frame(runtime.command_buffers[slot], frame_idx);
        [runtime.command_buffers[slot] endCommandBuffer];
        auto report = std::make_shared<Fx_commit_report>();
        MTL4CommitOptions* const opts = [MTL4CommitOptions new];
        [opts addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            report->gpu_start = feedback.GPUStartTime;
            report->gpu_end = feedback.GPUEndTime;
            report->ok = feedback.error == nil && feedback.GPUStartTime > 0.0 && feedback.GPUEndTime > feedback.GPUStartTime;
            report->done.count_down();
        }];
        const std::array batch{runtime.command_buffers[slot]};
        [runtime.queue commit:batch.data() count:batch.size() options:opts];
        const std::chrono::duration<double, std::nano> enc_elapsed = now() - enc_start;
        return Fx_commit_result{.report = std::move(report), .encode_ns = enc_elapsed.count()};
    };
    const auto wait_commit = [&](const Fx_commit_result& commit) -> std::expected<std::pair<Gpu_interval, double>, std::string> {
        const auto wait_start = now();
        commit.report->done.wait();
        const std::chrono::duration<double, std::nano> wait_elapsed = now() - wait_start;
        return commit.report->ok
                   ? std::expected<std::pair<Gpu_interval, double>, std::string>{std::pair{Gpu_interval{.start = commit.report->gpu_start, .end = commit.report->gpu_end}, wait_elapsed.count()}}
                   : std::unexpected{std::string{"MetalFX Metal 4 commit failed or reported no GPU timestamp"}};
    };
    const auto run_single = [&](std::size_t frame_idx) -> std::expected<double, std::string> {
        return wait_commit(submit_slot(0U, frame_idx)).transform([](const auto& pair) { return pair.first.seconds(); });
    };
    return run_single(0U)
        .and_then([&](double) { return readback_half4_digest(runtime.device, output, width, height); })
        .and_then([&](std::uint64_t digest_a) {
            return run_single(1U)
                .and_then([&](double) { return readback_half4_digest(runtime.device, output, width, height); })
                .and_then([&](std::uint64_t digest_b) -> std::expected<std::array<std::uint64_t, 2>, std::string> {
                    return digest_a != digest_b ? std::expected<std::array<std::uint64_t, 2>, std::string>{std::array{digest_a, digest_b}}
                                                : std::unexpected{std::string{"Alternating MetalFX inputs produced identical digests"}};
                });
        })
        .and_then([&](std::array<std::uint64_t, 2> digests) -> std::expected<void, std::string> {
            std::size_t frame_counter = 0U;
            auto warm = [&] { return run_single((frame_counter++) % 2U); };
            return settle(warm).and_then([&](double) -> std::expected<void, std::string> {
                const std::size_t alloc_before = runtime.device.currentAllocatedSize;
                auto inflight = submit_slot(0U, 0U);
                std::size_t submitted = 1U;
                double total_encode_ns = 0.0;
                double total_wait_ns = 0.0;
                double total_stall_ns = 0.0;
                double prev_gpu_end = 0.0;
                std::optional<std::string> loop_error{};
                const auto iterations = std::views::iota(0ULL) | std::views::take_while([&](auto) { return state.KeepRunning(); });
                std::ranges::for_each(iterations, [&](auto) {
                    const std::size_t next_slot = submitted % 2U;
                    const std::size_t next_frame = submitted % 2U;
                    auto next_commit = submit_slot(next_slot, next_frame);
                    ++submitted;
                    const auto finished = wait_commit(inflight);
                    total_encode_ns += inflight.encode_ns;
                    const auto record = [&](const auto& pair) {
                        const auto [interval, wait_ns] = pair;
                        total_wait_ns += wait_ns;
                        total_stall_ns += prev_gpu_end > 0.0 && interval.start > prev_gpu_end ? (interval.start - prev_gpu_end) * 1.0e9 : 0.0;
                        prev_gpu_end = std::max(prev_gpu_end, interval.end);
                        state.SetIterationTime(interval.seconds());
                    };
                    const auto refuse = [&](const std::string& message) {
                        loop_error = message;
                        state.SkipWithError(message);
                    };
                    finished ? record(*finished) : refuse(finished.error());
                    inflight = std::move(next_commit);
                });
                const auto tail = wait_commit(inflight);
                const std::size_t last_frame = (submitted - 1U) % 2U;
                const std::size_t alloc_after = runtime.device.currentAllocatedSize;
                const auto final_digest = readback_half4_digest(runtime.device, output, width, height);
                [runtime.queue removeResidencySet:residency.set];
                [residency.set endResidency];
                const double iters = static_cast<double>(std::max<benchmark::IterationCount>(state.iterations(), 1));
                state.counters["encode_ns"] = benchmark::Counter{total_encode_ns / iters};
                state.counters["cpu_wait_ns"] = benchmark::Counter{total_wait_ns / iters};
                state.counters["gpu_stall_ns"] = benchmark::Counter{total_stall_ns / iters};
                state.counters["residency_ns"] = benchmark::Counter{residency.residency_ns};
                state.counters["residency_bytes"] = benchmark::Counter{static_cast<double>(residency.residency_bytes)};
                state.counters["residency_allocations"] = benchmark::Counter{static_cast<double>(residency.allocations)};
                state.counters["resource_bytes"] = benchmark::Counter{static_cast<double>(resource_bytes)};
                state.counters["gpu_allocated_bytes"] = benchmark::Counter{static_cast<double>(alloc_after > alloc_before ? alloc_after - alloc_before : 0UZ)};
                state.counters["mpix_per_sec"] = benchmark::Counter{iters * static_cast<double>(std::size_t{width} * height) / 1.0e6, benchmark::Counter::kIsRate};
                state.SetBytesProcessed(static_cast<std::int64_t>(state.iterations()) * static_cast<std::int64_t>(bytes_per_frame));
                state.SetComplexityN(static_cast<benchmark::ComplexityN>(width) * height);
                return loop_error                             ? std::expected<void, std::string>{std::unexpect, *loop_error}
                       : !tail                                ? std::expected<void, std::string>{std::unexpect, tail.error()}
                       : !final_digest                        ? std::expected<void, std::string>{std::unexpect, final_digest.error()}
                       : *final_digest != digests[last_frame] ? std::expected<void, std::string>{std::unexpect, "MetalFX output digest diverged from expected frame"}
                                                              : std::expected<void, std::string>{};
            });
        });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto execute(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    run_fixture(state, spec, alternating_frames, 1U, [&](Fixture& fixture) {
        double total_encode_ns = 0.0;
        double total_schedule_ns = 0.0;
        double total_wait_ns = 0.0;
        double total_stall_ns = 0.0;
        double prev_gpu_end = 0.0;
        auto warm_span = [&fixture] { return submit(fixture).and_then([&] { return timing_of(fixture.session); }).transform([](const Queue_timing& timing) { return timing.gpu.seconds(); }); };
        auto timed_span = [&] -> std::expected<double, std::string> {
            const auto enc_start = now();
            return submit(fixture).and_then([&] {
                const auto wait_start = now();
                total_encode_ns += std::chrono::duration<double, std::nano>(wait_start - enc_start).count();
                return timing_of(fixture.session).transform([&](const Queue_timing& timing) {
                    total_wait_ns += std::chrono::duration<double, std::nano>(now() - wait_start).count();
                    total_schedule_ns += timing.schedule.seconds() * 1.0e9;
                    const double inter_gap = prev_gpu_end > 0.0 && timing.gpu.start > prev_gpu_end ? timing.gpu.start - prev_gpu_end : 0.0;
                    total_stall_ns += (timing.stall_seconds + inter_gap) * 1.0e9;
                    prev_gpu_end = std::max(prev_gpu_end, timing.gpu.end);
                    return timing.gpu.seconds();
                });
            });
        };
        return settle(warm_span).and_then([&](double) { return measure_gpu(state, timed_span); }).transform([&] {
            const double iters = static_cast<double>(std::max<benchmark::IterationCount>(state.iterations(), 1));
            state.counters["encode_ns"] = benchmark::Counter{total_encode_ns / iters};
            state.counters["schedule_ns"] = benchmark::Counter{total_schedule_ns / iters};
            state.counters["cpu_wait_ns"] = benchmark::Counter{total_wait_ns / iters};
            state.counters["gpu_stall_ns"] = benchmark::Counter{total_stall_ns / iters};
        });
    });
}

[[gnu::aligned(128)]] auto commit(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    run_fixture(state, spec, alternating_frames, 1U, [&](Fixture& fixture) {
        double encoding_ns = 0.0;
        double scheduling_ns = 0.0;
        double wait_ns = 0.0;
        double stall_ns = 0.0;
        return measure(state, [&] {
            const auto start = now();
            return reported(state, submit(fixture).and_then([&] {
                const auto synced = now();
                encoding_ns += std::chrono::duration<double, std::nano>(synced - start).count();
                return timing_of(fixture.session).transform([&](const Queue_timing& timing) {
                    wait_ns += std::chrono::duration<double, std::nano>(now() - synced).count();
                    scheduling_ns += timing.schedule.seconds() * 1.0e9;
                    stall_ns += timing.stall_seconds * 1.0e9;
                });
            }));
        }).transform([&] {
            state.counters["encode_ns"] = benchmark::Counter{encoding_ns, benchmark::Counter::kAvgIterations};
            state.counters["schedule_ns"] = benchmark::Counter{scheduling_ns, benchmark::Counter::kAvgIterations};
            state.counters["cpu_wait_ns"] = benchmark::Counter{wait_ns, benchmark::Counter::kAvgIterations};
            state.counters["gpu_stall_ns"] = benchmark::Counter{stall_ns, benchmark::Counter::kAvgIterations};
        });
    });
}

[[gnu::aligned(128)]] auto pipelined(benchmark::State& state, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    const auto frames = static_cast<std::size_t>(state.range(2));
    const Fixture_spec spec{
        .format = rasm_metal_pixel_format_float4,
        .kind = rasm_metal_denoise_kind_beauty,
        .quality = rasm_metal_denoise_quality_fast,
        .flags = rasm_metal_denoise_flags_clean_aux,
        .use_albedo = true,
        .use_normal = true,
    };
    run_fixture(state, spec, frames, frames, [&](Fixture& fixture) {
        double encoding_ns = 0.0;
        double wait_ns = 0.0;
        double stall_ns = 0.0;
        return measure(state, [&] {
            const auto start = now();
            return reported(state, std::ranges::fold_left(std::views::indices(frames), std::expected<void, std::string>{}, [&fixture](std::expected<void, std::string> held, std::size_t) {
                return held.and_then([&fixture] { return submit(fixture); });
            }).and_then([&] {
                const auto synced = now();
                encoding_ns += std::chrono::duration<double, std::nano>(synced - start).count();
                return timing_of(fixture.session).transform([&](const Queue_timing& timing) {
                    wait_ns += std::chrono::duration<double, std::nano>(now() - synced).count();
                    stall_ns += timing.stall_seconds * 1.0e9;
                });
            }));
        }).transform([&] {
            state.counters["encode_ns"] = benchmark::Counter{encoding_ns, benchmark::Counter::kAvgIterations};
            state.counters["cpu_wait_ns"] = benchmark::Counter{wait_ns, benchmark::Counter::kAvgIterations};
            state.counters["gpu_stall_ns"] = benchmark::Counter{stall_ns, benchmark::Counter::kAvgIterations};
        });
    });
}

[[gnu::aligned(128)]] auto metalfx_spatial(benchmark::State& state, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    const auto out_w = static_cast<std::uint32_t>(state.range(0));
    const auto out_h = static_cast<std::uint32_t>(state.range(1));
    const std::uint32_t in_w = std::max(64U, out_w / 2U);
    const std::uint32_t in_h = std::max(64U, out_h / 2U);
    const auto measured = open_fx_runtime().and_then([&](const Fx_runtime& runtime) -> std::expected<void, std::string> {
        std::unique_ptr<const rasm_metal_error, Destroys_fx_error> err{};
        const void* const raw_desc = rasm_metal_fx_spatial_descriptor_create(std::out_ptr(err));
        MTLFXSpatialScalerDescriptor* const desc = raw_desc != nullptr ? (__bridge_transfer MTLFXSpatialScalerDescriptor*)raw_desc : nil;
        const auto run_with_desc = [&] -> std::expected<void, std::string> {
            desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
            desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
            desc.inputWidth = in_w;
            desc.inputHeight = in_h;
            desc.outputWidth = out_w;
            desc.outputHeight = out_h;
            desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
            const id<MTL4FXSpatialScaler> scaler = [desc newSpatialScalerWithDevice:runtime.device compiler:runtime.compiler];
            return scaler == nil ? std::expected<void, std::string>{std::unexpect, "Cannot create MTL4FXSpatialScaler"}
                                 : half4_texture(runtime.device, in_w, in_h, scaler.colorTextureUsage, 0U).and_then([&](id<MTLTexture> in_a) {
                                       return half4_texture(runtime.device, in_w, in_h, scaler.colorTextureUsage, 1U).and_then([&](id<MTLTexture> in_b) {
                                           return create_private_texture(runtime.device, out_w, out_h, MTLPixelFormatRGBA16Float, scaler.outputTextureUsage).and_then([&](id<MTLTexture> out_tex) {
                                               const std::array<id<MTLAllocation>, 3> resources{in_a, in_b, out_tex};
                                               return make_residency(runtime, resources, now).and_then([&](const Fx_residency& res) {
                                                   const std::size_t res_bytes = in_a.allocatedSize + in_b.allocatedSize + out_tex.allocatedSize;
                                                   const std::size_t frame_bytes = (std::size_t{in_w} * in_h + std::size_t{out_w} * out_h) * 4U * sizeof(_Float16);
                                                   const std::array inputs{in_a, in_b};
                                                   return run_fx_loop(state, runtime, res, out_tex, out_w, out_h, res_bytes, frame_bytes, now, [&](id<MTL4CommandBuffer> cb, std::size_t idx) {
                                                       scaler.colorTexture = inputs[idx % 2U];
                                                       scaler.inputContentWidth = in_w;
                                                       scaler.inputContentHeight = in_h;
                                                       scaler.outputTexture = out_tex;
                                                       [scaler encodeToCommandBuffer:cb];
                                                   });
                                               });
                                           });
                                       });
                                   });
        };
        return desc != nil ? run_with_desc() : std::unexpected{std::string{err ? rasm_metal_error_message_read(err.get()) : "rasm_metal_fx_spatial_descriptor_create failed"}};
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

[[gnu::aligned(128)]] auto metalfx_temporal(benchmark::State& state, std::function<std::chrono::steady_clock::time_point()> now) -> void {
    const auto out_w = static_cast<std::uint32_t>(state.range(0));
    const auto out_h = static_cast<std::uint32_t>(state.range(1));
    const std::uint32_t in_w = std::max(64U, out_w / 2U);
    const std::uint32_t in_h = std::max(64U, out_h / 2U);
    const auto measured = open_fx_runtime().and_then([&](const Fx_runtime& runtime) -> std::expected<void, std::string> {
        std::unique_ptr<const rasm_metal_error, Destroys_fx_error> err{};
        const void* const raw_desc = rasm_metal_fx_temporal_descriptor_create(std::out_ptr(err));
        MTLFXTemporalScalerDescriptor* const desc = raw_desc != nullptr ? (__bridge_transfer MTLFXTemporalScalerDescriptor*)raw_desc : nil;
        const auto run_with_desc = [&] -> std::expected<void, std::string> {
            desc.colorTextureFormat = MTLPixelFormatRGBA16Float;
            desc.depthTextureFormat = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.outputTextureFormat = MTLPixelFormatRGBA16Float;
            desc.inputWidth = in_w;
            desc.inputHeight = in_h;
            desc.outputWidth = out_w;
            desc.outputHeight = out_h;
            desc.autoExposureEnabled = YES;
            desc.requiresSynchronousInitialization = YES;
            const id<MTL4FXTemporalScaler> scaler = [desc newTemporalScalerWithDevice:runtime.device compiler:runtime.compiler];
            return scaler == nil
                       ? std::expected<void, std::string>{std::unexpect, "Cannot create MTL4FXTemporalScaler"}
                       : half4_texture(runtime.device, in_w, in_h, scaler.colorTextureUsage, 0U).and_then([&](id<MTLTexture> in_a) {
                             return half4_texture(runtime.device, in_w, in_h, scaler.colorTextureUsage, 1U).and_then([&](id<MTLTexture> in_b) {
                                 return depth_r32_texture(runtime.device, in_w, in_h, scaler.depthTextureUsage).and_then([&](id<MTLTexture> depth_tex) {
                                     return motion_rg16_texture(runtime.device, in_w, in_h, scaler.motionTextureUsage).and_then([&](id<MTLTexture> motion_tex) {
                                         return create_private_texture(runtime.device, out_w, out_h, MTLPixelFormatRGBA16Float, scaler.outputTextureUsage).and_then([&](id<MTLTexture> out_tex) {
                                             const std::array<id<MTLAllocation>, 5> resources{in_a, in_b, depth_tex, motion_tex, out_tex};
                                             return make_residency(runtime, resources, now).and_then([&](const Fx_residency& res) {
                                                 const std::size_t res_bytes = in_a.allocatedSize + in_b.allocatedSize + depth_tex.allocatedSize + motion_tex.allocatedSize + out_tex.allocatedSize;
                                                 const std::size_t frame_bytes = (std::size_t{in_w} * in_h * (4U * sizeof(_Float16) + sizeof(float) + 2U * sizeof(_Float16)))
                                                                                 + (std::size_t{out_w} * out_h * 4U * sizeof(_Float16));
                                                 const std::array inputs{in_a, in_b};
                                                 return run_fx_loop(state, runtime, res, out_tex, out_w, out_h, res_bytes, frame_bytes, now, [&](id<MTL4CommandBuffer> cb, std::size_t idx) {
                                                     scaler.colorTexture = inputs[idx % 2U];
                                                     scaler.depthTexture = depth_tex;
                                                     scaler.motionTexture = motion_tex;
                                                     scaler.outputTexture = out_tex;
                                                     scaler.inputContentWidth = in_w;
                                                     scaler.inputContentHeight = in_h;
                                                     scaler.motionVectorScaleX = 1.0F;
                                                     scaler.motionVectorScaleY = 1.0F;
                                                     scaler.jitterOffsetX = (idx % 2U) == 0U ? -0.25F : 0.25F;
                                                     scaler.jitterOffsetY = (idx % 2U) == 0U ? 0.25F : -0.25F;
                                                     scaler.depthReversed = NO;
                                                     scaler.reset = YES;
                                                     [scaler encodeToCommandBuffer:cb];
                                                 });
                                             });
                                         });
                                     });
                                 });
                             });
                         });
        };
        return desc != nil ? run_with_desc() : std::unexpected{std::string{err ? rasm_metal_error_message_read(err.get()) : "rasm_metal_fx_temporal_descriptor_create failed"}};
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
