#pragma once

#if !__has_feature(objc_arc)
#error "Metal pipeline metrics require Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <cstdint>
#include <expected>
#include <memory>
#include <span>

#include "metal/compute.hpp"

namespace test::metal {

// --- [MODELS] --------------------------------------------------------------------------

struct Pipeline_metrics {
    double threadgroup_limit_ratio{};
    NSUInteger max_threads_per_threadgroup{};
    NSUInteger simd_width{};
    NSUInteger threadgroup_bytes{};
    NSUInteger render_imageblock_sample_bytes{};
    NSUInteger allocated_bytes{};
    std::uint64_t archive_bytes{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Pipeline_inspector {
public:
    static auto open(const Compute_harness& harness) -> Pipeline_inspector;

    auto inspect_graph(std::span<const Compiled_command> commands) const -> std::expected<Pipeline_metrics, Compute_error>;

private:
    struct State;

    explicit Pipeline_inspector(const Compute_harness& harness);

    std::shared_ptr<const State> state_;
};

}
