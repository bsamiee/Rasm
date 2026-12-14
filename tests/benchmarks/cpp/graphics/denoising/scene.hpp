#pragma once

#if !__has_feature(objc_arc)
#error "Denoising benchmarks compile with -fobjc-arc"
#endif

#import <Foundation/NSArray.h>
#import <Foundation/NSObject.h>
#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <benchmark/state.h>

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "bench/oracle.hpp"
#include "cases.hpp"
#include "graphics/denoising/denoiser.h"
#include "metal/compute.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

@interface RASMCapturingQueue : NSObject
- (instancetype _Nonnull)initWithQueue:(id<MTLCommandQueue> _Nonnull)queue;
- (NSArray<id<MTLCommandBuffer>>* _Nonnull)drainCommands;
- (void)clearCommands;
@end

namespace rasm::bench::denoising {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t denoising_seed = 0x51A0'2026U;
inline constexpr std::size_t channels_per_pixel = 4U;
inline constexpr std::size_t alternating_frames = 2U;

// --- [MODELS] --------------------------------------------------------------------------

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
    std::uint32_t width;
    std::uint32_t height;
    Fixture_spec spec;

    auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }
};

struct Oracle {
    std::uint64_t digest;
    double denoised_mse;
};

struct Queue_timing {
    test::metal::Gpu_interval gpu;
    test::metal::Gpu_interval schedule;
    double stall_seconds;
};

struct Destroys_denoiser {
    static auto operator()(rasm_metal_denoiser* _Nullable denoiser) noexcept -> void { rasm_metal_denoiser_destroy(denoiser); }
};

struct Session {
    RASMCapturingQueue* _Nonnull queue;
    std::unique_ptr<rasm_metal_denoiser, Destroys_denoiser> denoiser;
};

struct Fixture {
    Session session;
    Scene scene;
    std::vector<rasm_metal_denoise_request> requests;
    std::vector<Oracle> expected{};
    std::size_t submitted{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sync(const Session& session) -> std::expected<void, std::string>;

auto submit(Fixture& fixture) -> std::expected<void, std::string>;

auto timing_of(const Session& session) -> std::expected<Queue_timing, std::string>;

auto fixture_of(const benchmark::State& state, Fixture_spec spec, std::size_t frames) -> std::expected<Fixture, std::string>;

auto verify(benchmark::State& state, const Fixture& fixture, std::size_t per_iteration, std::size_t alloc_before) -> void;

inline auto reported(benchmark::State& state, std::expected<void, std::string> outcome) -> std::expected<void, std::string> {
    verify_oracle(state, outcome.has_value(), outcome ? std::string_view{} : std::string_view{outcome.error()});
    return outcome;
}

auto run_fixture(benchmark::State& state, Fixture_spec spec, std::size_t frames, std::size_t per_iteration, std::invocable<Fixture&> auto body) -> void {
    const auto measured = fixture_of(state, spec, frames).and_then([&](Fixture fixture) {
        const std::size_t alloc_before = fixture.scene.device.currentAllocatedSize;
        return body(fixture).transform([&] { std::ranges::for_each(state.skipped() ? std::nullopt : std::optional{0}, [&](int) { verify(state, fixture, per_iteration, alloc_before); }); });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}
