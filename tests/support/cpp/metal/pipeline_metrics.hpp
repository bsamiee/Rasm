#pragma once

#if !__has_feature(objc_arc)
#error "Metal pipeline metrics require Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <concepts>
#include <cstdint>
#include <functional>
#include <map>
#include <span>
#include <string>
#include <utility>
#include <variant>

#include "metal/compute.hpp"

namespace test::metal {

// --- [MODELS] --------------------------------------------------------------------------

struct Pipeline_metrics {
    double occupancy_ratio{};
    NSUInteger max_threads_per_threadgroup{};
    NSUInteger simd_width{};
    NSUInteger threadgroup_bytes{};
    NSUInteger tile_bytes{};
    NSUInteger allocated_bytes{};
    std::uint64_t binary_bytes{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Pipeline_inspector {
public:
    static auto open(const Compute_harness& harness) -> Pipeline_inspector;

    auto inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> Pipeline_metrics;

private:
    explicit Pipeline_inspector(Compute_harness harness) noexcept
        : harness_{std::move(harness)} {}

    auto inspect_kernel(const Kernel& kernel) -> Pipeline_metrics;
    auto inspect_draw(const Compiled_draw& compiled_draw) -> Pipeline_metrics;

    template <std::invocable Measure>
    auto binary_bytes_of(const std::string& key, Measure measure) -> std::uint64_t;

    Compute_harness harness_;
    std::map<std::string, std::uint64_t, std::less<>> binary_cache_{};
};

}
