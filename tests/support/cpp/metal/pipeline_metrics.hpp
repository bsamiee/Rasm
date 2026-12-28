#pragma once

#if !__has_feature(objc_arc)
#error "Metal pipeline metrics require Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <cstdint>
#include <expected>
#include <filesystem>
#include <map>
#include <span>
#include <utility>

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
    explicit Pipeline_inspector(std::filesystem::path scratch)
        : scratch_{std::move(scratch)} {}

    auto inspect(std::span<const Compiled_command> commands) -> std::expected<Pipeline_metrics, Compute_error>;

private:
    std::filesystem::path scratch_;
    std::map<id<MTLAllocation>, std::uint64_t> archives_;
};

}
