#if !__has_feature(objc_arc)
#error "tests/benchmarks/cpp/metal/denoise/main.mm requires Objective-C ARC (-fobjc-arc)"
#endif

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLResource.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <benchmark/statistics.h>
#include <benchmark/types.h>
#include <benchmark/utils.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>

#include "metal/bridge.h"
#include "runner.hpp"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t channels_per_pixel = 4U;
constexpr std::size_t pixel_stride_bytes = channels_per_pixel * sizeof(float);

// --- [MODELS] --------------------------------------------------------------------------

struct Error_deleter {
    static auto operator()(rasm_metal_error* error) noexcept -> void { rasm_metal_error_destroy(error); }
};

struct Denoiser_deleter {
    static auto operator()(rasm_metal_denoiser* denoiser) noexcept -> void { rasm_metal_denoiser_destroy(denoiser); }
};

using Unique_error = std::unique_ptr<rasm_metal_error, Error_deleter>;
using Unique_denoiser = std::unique_ptr<rasm_metal_denoiser, Denoiser_deleter>;

struct Denoise_fixture {
    id<MTLDevice> _Nonnull device;
    id<MTLCommandQueue> _Nonnull queue;
    Unique_denoiser denoiser;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto error_text(const Unique_error& error, std::string_view fallback) -> std::string { return error ? std::string{rasm_metal_error_message_read(error.get())} : std::string{fallback}; }

auto checked_status(rasm_metal_status status, const Unique_error& error, std::string_view fallback) -> std::expected<void, std::string> {
    return status == rasm_metal_status_done ? std::expected<void, std::string>{} : std::unexpected{error_text(error, fallback)};
}

auto make_shared_buffer(id<MTLDevice> _Nonnull device, std::size_t width, std::size_t height, float base_value) -> id<MTLBuffer> _Nullable {
    const std::size_t pixel_count = width * height;
    const std::size_t byte_count = pixel_count * pixel_stride_bytes;
    const id<MTLBuffer> _Nullable buffer = [device newBufferWithLength:byte_count options:MTLResourceStorageModeShared];
    if (buffer == nil) {
        return nil;
    }
    auto* const destination = static_cast<float*>([buffer contents]);
    std::ranges::copy(std::views::indices(pixel_count * channels_per_pixel)
                          | std::views::transform([base_value](std::size_t index) noexcept { return base_value + (static_cast<float>(index % 17U) * 0.015625F); }),
                      destination);
    return buffer;
}

auto make_denoise_fixture() -> std::expected<Denoise_fixture, std::string> {
    const id<MTLDevice> _Nullable device = MTLCreateSystemDefaultDevice();
    if (device == nil) {
        return std::unexpected{std::string{"Metal device unavailable"}};
    }
    const auto active_device = static_cast<id<MTLDevice> _Nonnull>(device);
    const id<MTLCommandQueue> _Nullable queue = [active_device newCommandQueue];
    if (queue == nil) {
        return std::unexpected{std::string{"Metal command queue unavailable"}};
    }
    const auto active_queue = static_cast<id<MTLCommandQueue> _Nonnull>(queue);
    Unique_denoiser denoiser{};
    Unique_error create_error{};
    const rasm_metal_status created = rasm_metal_denoiser_create(RASM_METAL_INTERFACE_DIGEST, (__bridge void*)active_queue, std::out_ptr(denoiser), std::out_ptr(create_error));
    return checked_status(created, create_error, "rasm_metal_denoiser_create failed").and_then([&] -> std::expected<Denoise_fixture, std::string> {
        return denoiser ? std::expected<Denoise_fixture, std::string>{Denoise_fixture{.device = active_device, .queue = active_queue, .denoiser = std::move(denoiser)}}
                        : std::unexpected{error_text(create_error, "rasm_metal_denoiser_create returned null denoiser")};
    });
}

auto run_denoise_step(rasm_metal_denoiser& denoiser, const rasm_metal_denoise_request& request) -> std::expected<void, std::string> {
    @autoreleasepool {
        Unique_error exec_error{};
        rasm_metal_status exec_status = rasm_metal_denoiser_execute(&denoiser, &request, std::out_ptr(exec_error));
        return checked_status(exec_status, exec_error, "rasm_metal_denoiser_execute failed").and_then([&] -> std::expected<void, std::string> {
            Unique_error sync_error{};
            rasm_metal_status sync_status = rasm_metal_denoiser_sync(&denoiser, std::out_ptr(sync_error));
            return checked_status(sync_status, sync_error, "rasm_metal_denoiser_sync failed").transform([&] noexcept {
                benchmark::DoNotOptimize(exec_status);
                benchmark::DoNotOptimize(sync_status);
                benchmark::ClobberMemory();
            });
        });
    }
}

auto denoise_beauty_hdr(benchmark::State& state) -> void {
    @autoreleasepool {
        std::expected<Denoise_fixture, std::string> fixture = make_denoise_fixture();
        if (!fixture) {
            state.SkipWithError(fixture.error());
            return;
        }
        const auto side = static_cast<std::uint32_t>(state.range(0));
        const id<MTLBuffer> _Nullable image = make_shared_buffer(fixture->device, side, side, 0.5F);
        const id<MTLBuffer> _Nullable albedo = make_shared_buffer(fixture->device, side, side, 0.35F);
        const id<MTLBuffer> _Nullable normal = make_shared_buffer(fixture->device, side, side, 0.1F);
        if (image == nil || albedo == nil || normal == nil) {
            state.SkipWithError("Failed to allocate shared Metal buffers");
            return;
        }
        const rasm_metal_denoise_request request{
            .image_buffer = (__bridge void*)image,
            .albedo_buffer = (__bridge void*)albedo,
            .normal_buffer = (__bridge void*)normal,
            .width = side,
            .height = side,
            .kind = rasm_metal_denoise_kind_beauty,
            .quality = rasm_metal_denoise_quality_fast,
            .flags = rasm_metal_denoise_flags_clean_aux,
        };
        const std::size_t total_bytes = std::size_t{side} * std::size_t{side} * pixel_stride_bytes;
        while (state.KeepRunning()) {
            const std::expected<void, std::string> step = run_denoise_step(*fixture->denoiser, request);
            if (!step) {
                state.SkipWithError(step.error());
                break;
            }
        }
        state.SetBytesProcessed(state.iterations() * static_cast<std::int64_t>(total_bytes));
        state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(side) * static_cast<std::int64_t>(side));
        state.SetComplexityN(static_cast<benchmark::ComplexityN>(side) * static_cast<benchmark::ComplexityN>(side));
    }
}

template <auto Create>
auto fx_descriptor_interop(benchmark::State& state) -> void {
    while (state.KeepRunning()) {
        @autoreleasepool {
            Unique_error create_error{};
            void* _Nullable const raw_descriptor = Create(std::out_ptr(create_error));
            if (raw_descriptor == nullptr) {
                state.SkipWithError(error_text(create_error, "rasm_metal_fx_descriptor_create failed"));
                break;
            }
            const id _Nullable descriptor = (__bridge_transfer id)raw_descriptor;
            bool non_nil = descriptor != nil;
            benchmark::DoNotOptimize(non_nil);
            benchmark::ClobberMemory();
        }
    }
    state.SetItemsProcessed(state.iterations());
}

auto denoiser_validation_reject(benchmark::State& state) -> void {
    @autoreleasepool {
        std::expected<Denoise_fixture, std::string> fixture = make_denoise_fixture();
        if (!fixture) {
            state.SkipWithError(fixture.error());
            return;
        }
        const id<MTLBuffer> _Nullable image = make_shared_buffer(fixture->device, 4U, 4U, 0.25F);
        if (image == nil) {
            state.SkipWithError("Failed to allocate shared Metal buffer");
            return;
        }
        const rasm_metal_denoise_request invalid_request{
            .image_buffer = (__bridge void*)image,
            .albedo_buffer = nullptr,
            .normal_buffer = nullptr,
            .width = 0U,
            .height = 0U,
            .kind = rasm_metal_denoise_kind_beauty,
            .quality = rasm_metal_denoise_quality_fast,
            .flags = rasm_metal_denoise_flags{},
        };
        while (state.KeepRunning()) {
            @autoreleasepool {
                Unique_error exec_error{};
                rasm_metal_status status = rasm_metal_denoiser_execute(fixture->denoiser.get(), &invalid_request, std::out_ptr(exec_error));
                if (status != rasm_metal_status_invalid) {
                    state.SkipWithError("Expected rasm_metal_status_invalid");
                    break;
                }
                benchmark::DoNotOptimize(status);
                benchmark::ClobberMemory();
            }
        }
        state.SetItemsProcessed(state.iterations());
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int {
    const rasm::bench::Allocation_scope allocation_scope{};
    const std::array<const benchmark::Benchmark*, 4> registered{
        benchmark::RegisterBenchmark("Metal/DenoiseBeautyHDR", denoise_beauty_hdr)->Arg(128)->Arg(256)->UseRealTime()->Unit(benchmark::kMillisecond)->Complexity(benchmark::oN),
        benchmark::RegisterBenchmark("Metal/FXSpatialDescriptorInterop", fx_descriptor_interop<rasm_metal_fx_spatial_descriptor_create>)->Unit(benchmark::kNanosecond),
        benchmark::RegisterBenchmark("Metal/FXTemporalDescriptorInterop", fx_descriptor_interop<rasm_metal_fx_temporal_descriptor_create>)->Unit(benchmark::kNanosecond),
        benchmark::RegisterBenchmark("Metal/DenoiserValidationReject", denoiser_validation_reject)->Unit(benchmark::kNanosecond),
    };
    if (std::ranges::any_of(registered, [](const benchmark::Benchmark* entry) static noexcept { return entry == nullptr; })) {
        return 1;
    }
    benchmark::Initialize(&argc, argv);
    if (benchmark::ReportUnrecognizedArguments(argc, argv)) {
        return 1;
    }
    std::size_t ran = benchmark::RunSpecifiedBenchmarks();
    benchmark::DoNotOptimize(ran);
    benchmark::Shutdown();
    return 0;
}
