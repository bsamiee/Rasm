#pragma once

#if !__has_feature(objc_arc)
#error "Metal pipeline metrics require Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <cstdint>
#include <expected>
#include <map>
#include <span>

#include "compute.hpp"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Pipeline_metrics {
    NSUInteger threads_per_threadgroup{};
    NSUInteger threadgroup_bytes{};
    NSUInteger render_imageblock_sample_bytes{};
    std::uint64_t archive_bytes{};
};

class Pipeline_inspector {
public:
    auto inspect(std::span<const Compiled_command> commands) -> std::expected<Pipeline_metrics, Compute_error>;

private:
    std::map<id<MTLAllocation>, std::uint64_t> archives_;
};

}
