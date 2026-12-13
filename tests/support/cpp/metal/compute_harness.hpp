#pragma once

#include <catch2/catch_test_macros.hpp>

#include <array>
#include <expected>
#include <ranges>
#include <span>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "metal/compute.hpp"

namespace rasm::test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto checked(std::expected<Value, Compute_error> result) -> Value {
    const auto [kind, detail] = result.error_or(Compute_error{});
    INFO(detail);
    (result.has_value() || kind != Compute_failure::feature) ? void() : [&detail] { SKIP(detail); }();
    REQUIRE(result.has_value());
    return *std::move(result);
}

template <typename Values>
    requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values> && std::is_trivially_copyable_v<std::ranges::range_value_t<Values>>
auto upload_buffer(const Compute_harness& harness, const Values& values) {
    return checked(harness.buffer(std::as_bytes(std::span{values})));
}

auto rgba32f_pass(const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const std::array<float, 4>> input_pixels = {})
    -> std::vector<std::array<float, 4>>;

auto assert_pixels(std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, double tolerance) -> void;

}
