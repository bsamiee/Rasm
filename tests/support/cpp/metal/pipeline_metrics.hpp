#pragma once

#if !__has_feature(objc_arc)
#error "Metal pipeline metrics require Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <chrono>
#include <concepts>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <map>
#include <span>
#include <string>
#include <string_view>

#include "metal/compute.hpp"

namespace rasm::test::metal {

// --- [MODELS] --------------------------------------------------------------------------

struct Air_counts {
    std::uint64_t total{};
    std::uint64_t alu{};
    std::uint64_t texture{};
    std::uint64_t memory{};
};

struct Binary_sizes {
    std::uint64_t archive_bytes{};
    std::uint64_t binary_bytes{};
    std::uint64_t code_bytes{};
};

struct Pipeline_metrics {
    double occupancy_ratio{};
    NSUInteger max_threads_per_threadgroup{};
    NSUInteger simd_width{};
    NSUInteger threadgroup_bytes{};
    NSUInteger tile_bytes{};
    NSUInteger allocated_bytes{};
    std::uint64_t archive_bytes{};
    std::uint64_t binary_bytes{};
    std::uint64_t code_bytes{};
    Air_counts air{};
};

struct Compile_metrics {
    double cold_ns{};
    double archive_ns{};
    double binary_archive_ns{};
    double cached_ns{};
    std::uint64_t archive_bytes{};
    std::uint64_t binary_archive_bytes{};
    std::uint64_t binary_bytes{};
    std::uint64_t code_bytes{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Pipeline_inspector {
public:
    static auto open(const Compute_harness& harness) -> Pipeline_inspector;

    auto air_of(std::string_view entry) const -> Air_counts;
    auto inspect_kernel(const Kernel& kernel) -> Pipeline_metrics;
    auto inspect_draw(const Compiled_draw& compiled_draw) -> Pipeline_metrics;
    auto inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> Pipeline_metrics;
    auto measure_compile(const Dispatch& dispatch, const std::function<std::chrono::steady_clock::time_point()>& clock, std::uint32_t cold_salt) const -> std::expected<Compile_metrics, Compute_error>;

private:
    explicit Pipeline_inspector(Compute_harness harness, std::map<std::string, Air_counts, std::less<>> air_table) noexcept
        : harness_{std::move(harness)}, air_table_{std::move(air_table)} {}

    template <std::invocable Measure>
    auto sizes_of(const std::string& key, Measure measure) -> Binary_sizes;

    Compute_harness harness_;
    std::map<std::string, Air_counts, std::less<>> air_table_;
    std::map<std::string, Binary_sizes, std::less<>> binary_cache_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto parse_metal_archive_sizes(std::span<const std::byte> archive_bytes) -> Binary_sizes;

auto parse_air_disassembly(std::string_view text) -> std::map<std::string, Air_counts, std::less<>>;

}
