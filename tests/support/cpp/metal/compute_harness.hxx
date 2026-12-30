#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/internal/catch_assertion_handler.hpp>
#include <catch2/internal/catch_result_type.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <source_location>
#include <span>
#include <utility>
#include <variant>
#include <vector>

#include "compute.hxx"

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto checked(std::expected<Value, Compute_error> result, std::source_location source = std::source_location::current()) -> Value {
    return *std::move(result).or_else([source](Compute_error&& error) -> std::expected<Value, Compute_error> {
        auto [kind, detail] = std::move(error);
        const bool unsupported = kind == Compute_failure::feature;
        Catch::AssertionHandler assertion(unsupported ? "SKIP" : "FAIL", {source.file_name(), source.line()}, {}, Catch::ResultDisposition::Normal);
        assertion.handleMessage(unsupported ? Catch::ResultWas::ExplicitSkip : Catch::ResultWas::ExplicitFailure, std::move(detail));
        assertion.complete();
        __builtin_verbose_trap("Metal test failure", "Catch2 returned from a fatal failure or skip");
    });
}

inline auto run_rgba32f(const Compute_harness& harness, Dispatch pass, std::vector<Step> leading = {}) -> std::expected<std::vector<std::array<float, 4>>, Compute_error> {
    constexpr std::array<std::uint32_t, 4> unwritten{0x7FC0'0001U, 0x7FC0'0002U, 0x7FC0'0003U, 0x7FC0'0004U};
    const auto entry = pass.entry;
    const auto extent = pass.grid;
    const std::vector sentinels(extent.width * extent.height, std::bit_cast<std::array<float, 4>>(unwritten));
    return require(!sentinels.empty() && extent.depth == 1U, Compute_failure::texture, std::format("{} fills no picture of {} x {} x {}", entry, extent.width, extent.height, extent.depth))
        .and_then([&] { return harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{sentinels})); })
        .and_then([&](id<MTLTexture> output) {
            pass.textures.push_back(Texture_binding{.index = 0U, .texture = output});
            leading.emplace_back(std::move(pass));
            return harness.run(leading).and_then([&] { return harness.read_texture<std::array<float, 4>>(output); });
        })
        .and_then([&](std::vector<std::array<float, 4>> pixels) {
            const auto bits = [](const std::array<float, 4>& pixel) static { return std::bit_cast<std::array<std::uint32_t, 4>>(pixel); };
            const auto missing = static_cast<std::size_t>(std::ranges::distance(pixels.begin(), std::ranges::find(pixels, unwritten, bits)));
            return require(missing == pixels.size(), Compute_failure::readback, std::format("{} left its output unwritten at ({}, {})", entry, missing % extent.width, missing / extent.width))
                .transform([&] { return std::move(pixels); });
        });
}

// --- [RECORDING] -----------------------------------------------------------------------

class Submission {
public:
    explicit Submission(id<MTL4CommandQueue> _Nonnull queue)
        : queue_{queue} {}

    Submission(const Submission&) = delete;

    auto keep(id<MTLAllocation> _Nonnull allocation) const -> void {
        [held_ addObject:allocation];
        [resident_ addAllocation:allocation];
    }

    auto run(std::chrono::milliseconds timeout, std::invocable<id<MTL4CommandBuffer>> auto encode) {
        const auto commands = checked(present([queue_.device newCommandBuffer], Compute_failure::command, "Cannot create a Metal 4 command buffer"));
        [resident_ commit];
        return record_commands(commands, allocator_, resident_, std::move(encode)).transform([&](id resources) {
            checked(commit(queue_, commands, allocator_, @[ resident_, held_, resources ], timeout));
            const auto signal = ++ticket_;
            [queue_ signalEvent:ended_ value:signal];
            REQUIRE([ended_ waitUntilSignaledValue:signal timeoutMS:static_cast<std::uint64_t>(timeout.count())]);
            [allocator_ reset];
        });
    }

private:
    id<MTL4CommandQueue> _Nonnull queue_;
    id<MTL4CommandAllocator> _Nonnull allocator_ = checked(present([queue_.device newCommandAllocator], Compute_failure::command, "Cannot create a Metal 4 command allocator"));
    id<MTLSharedEvent> _Nonnull ended_ = checked(present([queue_.device newSharedEvent], Compute_failure::command, "Cannot create a completion event"));
    id<MTLResidencySet> _Nonnull resident_ = checked(residency(queue_.device, Compute_failure::binding));
    NSMutableArray<id<MTLAllocation>>* _Nonnull held_ = [NSMutableArray new];
    std::uint64_t ticket_{};
};

}
