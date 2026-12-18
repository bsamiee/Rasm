#pragma once

#import <Metal/MTLPixelFormat.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <expected>
#include <limits>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/compute.hpp"

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto checked(std::expected<Value, Compute_error> result) -> Value {
    return *std::move(result).or_else([](Compute_error&& refused) -> std::expected<Value, Compute_error> {
        const auto verdict = refused.kind == Compute_failure::feature ? +[](const std::string& detail) { SKIP(detail); } : +[](const std::string& detail) { FAIL(detail); };
        verdict(refused.detail);
        return std::unexpected{std::move(refused)};
    });
}

inline auto rgba32f_pass(const Compute_harness& harness, Dispatch pass) -> std::vector<std::array<float, 4>> {
    const std::vector untouched(pass.grid.width * pass.grid.height * 4UZ, std::numeric_limits<float>::quiet_NaN());
    const auto output = checked(harness.texture(pass.grid, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite, std::as_bytes(std::span{untouched})));
    pass.textures.insert(pass.textures.begin(), Texture_binding{.index = 0, .texture = output});
    return checked(harness.run(std::array{Step{std::move(pass)}}).and_then([&](const Commit_timing&) { return harness.read_texture<std::array<float, 4>>(output); }));
}

}
