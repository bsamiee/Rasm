#include "metal/pipeline_metrics.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <variant>

namespace test::metal {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Captured_compiler {
    id<MTL4PipelineDataSetSerializer> _Nonnull serializer;
    id<MTL4Compiler> _Nonnull compiler;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Temporary_archive {
public:
    explicit Temporary_archive(std::string_view entry)
        : url_{[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"metal_%@_%@.metallib", ns_string(entry), NSUUID.UUID.UUIDString]]]} {}

    Temporary_archive(Temporary_archive&&) = delete;
    auto operator=(Temporary_archive&&) -> Temporary_archive& = delete;

    ~Temporary_archive() { [NSFileManager.defaultManager removeItemAtURL:url_ error:nil]; }

    auto url() const noexcept -> NSURL* _Nonnull { return url_; }

    auto byte_size() const -> std::uint64_t {
        NSData* const raw = [NSData dataWithContentsOfURL:url_];
        return raw != nil ? static_cast<std::uint64_t>(raw.length) : 0ULL;
    }

private:
    NSURL* _Nonnull url_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto capturing_compiler(id<MTLDevice> _Nonnull device) -> std::expected<Captured_compiler, Compute_error> {
    MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
    captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
    descriptor.pipelineDataSetSerializer = [device newPipelineDataSetSerializerWithDescriptor:captured];
    NSError* error = nil;
    const auto compiler = [device newCompilerWithDescriptor:descriptor error:&error];
    return present(compiler, Compute_failure::pipeline, "Cannot create capturing MTL4Compiler", error).transform([descriptor](id<MTL4Compiler> _Nonnull made) {
        return Captured_compiler{.serializer = static_cast<id<MTL4PipelineDataSetSerializer> _Nonnull>(descriptor.pipelineDataSetSerializer), .compiler = made};
    });
}

auto flushed(id<MTL4PipelineDataSetSerializer> _Nonnull serializer, const Temporary_archive& archive) -> std::expected<void, Compute_error> {
    NSError* error = nil;
    const BOOL written = [serializer serializeAsArchiveAndFlushToURL:archive.url() error:&error];
    return require(written == YES, Compute_failure::pipeline, "Cannot serialize MTL4Archive", error);
}

template <std::invocable<id<MTL4Compiler>> Compile>
auto serialized_bytes(const Compute_harness& harness, std::string_view entry, Compile compile) -> std::uint64_t {
    @autoreleasepool {
        return capturing_compiler(harness.device())
            .and_then([&](const Captured_compiler& captured) {
                const Temporary_archive archive{entry};
                return std::invoke(compile, captured.compiler).and_then([&](const auto&) { return flushed(captured.serializer, archive); }).transform([&] { return archive.byte_size(); });
            })
            .value_or(0ULL);
    }
}

auto min_positive(NSUInteger lhs, NSUInteger rhs) noexcept -> NSUInteger { return lhs == 0U ? rhs : rhs == 0U ? lhs : std::min(lhs, rhs); }

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Pipeline_inspector::open(const Compute_harness& harness) -> Pipeline_inspector { return Pipeline_inspector{harness}; }

template <std::invocable Measure>
auto Pipeline_inspector::binary_bytes_of(const std::string& key, Measure measure) -> std::uint64_t {
    const auto found = binary_cache_.find(key);
    return found != binary_cache_.end() ? found->second : binary_cache_.emplace(key, std::invoke(measure)).first->second;
}

auto Pipeline_inspector::inspect_kernel(const Kernel& kernel) -> Pipeline_metrics {
    const Dispatch& dispatch = kernel.dispatch;
    const std::uint64_t binary_bytes = binary_bytes_of(pipeline_key(dispatch), [&] {
        return serialized_bytes(harness_, dispatch.entry, [&](id<MTL4Compiler> _Nonnull compiler) {
            return pipeline_descriptor(harness_.library(), dispatch).and_then([&](MTL4ComputePipelineDescriptor* _Nonnull descriptor) {
                NSError* error = nil;
                const auto made = [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                return present(made, Compute_failure::pipeline, dispatch.entry, error);
            });
        });
    });
    const NSUInteger max_threads = kernel.pipeline.maxTotalThreadsPerThreadgroup;
    const NSUInteger device_max = harness_.device().maxThreadsPerThreadgroup.width;
    return Pipeline_metrics{
        .occupancy_ratio = device_max > 0U ? static_cast<double>(max_threads) / static_cast<double>(device_max) : 0.0,
        .max_threads_per_threadgroup = max_threads,
        .simd_width = kernel.pipeline.threadExecutionWidth,
        .threadgroup_bytes = kernel.pipeline.staticThreadgroupMemoryLength,
        .tile_bytes = [kernel.pipeline imageblockMemoryLengthForDimensions:kernel.group],
        .allocated_bytes = kernel.pipeline.allocatedSize,
        .binary_bytes = binary_bytes
    };
}

auto Pipeline_inspector::inspect_draw(const Compiled_draw& compiled_draw) -> Pipeline_metrics {
    const Render_draw& draw = compiled_draw.draw;
    const id<MTLRenderPipelineState> pipeline = compiled_draw.pipeline;
    const std::uint64_t binary_bytes = binary_bytes_of(pipeline_key(draw, compiled_draw.color_formats), [&] {
        return serialized_bytes(harness_, draw.fragment_entry, [&](id<MTL4Compiler> _Nonnull compiler) {
            return pipeline_descriptor(harness_.library(), draw, compiled_draw.color_formats).and_then([&](MTL4RenderPipelineDescriptor* _Nonnull descriptor) {
                NSError* error = nil;
                const auto made = [compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                return present(made, Compute_failure::pipeline, draw.fragment_entry, error);
            });
        });
    });
    const NSUInteger max_threads = pipeline.maxTotalThreadsPerThreadgroup;
    const NSUInteger device_max = harness_.device().maxThreadsPerThreadgroup.width;
    return Pipeline_metrics{
        .occupancy_ratio = device_max > 0U ? static_cast<double>(max_threads) / static_cast<double>(device_max) : 0.0,
        .max_threads_per_threadgroup = max_threads,
        .simd_width = 0U,
        .threadgroup_bytes = 0U,
        .tile_bytes = pipeline.imageblockSampleLength,
        .allocated_bytes = pipeline.allocatedSize,
        .binary_bytes = binary_bytes
    };
}

auto Pipeline_inspector::inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> Pipeline_metrics {
    std::map<std::string, Pipeline_metrics, std::less<>> pipelines{};
    const Overloaded inspect{
        [&](const Kernel& kernel) { pipelines.insert_or_assign(pipeline_key(kernel.dispatch), inspect_kernel(kernel)); },
        [&](const Compiled_render& render) {
            std::ranges::for_each(
                render.draws, [&](const Compiled_draw& compiled_draw) { pipelines.insert_or_assign(pipeline_key(compiled_draw.draw, compiled_draw.color_formats), inspect_draw(compiled_draw)); });
        },
        [](const Fill&) {},
        [](const Copy&) {}
    };
    std::ranges::for_each(commands, [&inspect](const auto& command) { command.visit(inspect); });
    const auto joined = [](const Pipeline_metrics& held, const Pipeline_metrics& item) {
        return Pipeline_metrics{
            .occupancy_ratio = std::min(held.occupancy_ratio, item.occupancy_ratio),
            .max_threads_per_threadgroup = std::min(held.max_threads_per_threadgroup, item.max_threads_per_threadgroup),
            .simd_width = min_positive(held.simd_width, item.simd_width),
            .threadgroup_bytes = std::max(held.threadgroup_bytes, item.threadgroup_bytes),
            .tile_bytes = std::max(held.tile_bytes, item.tile_bytes),
            .allocated_bytes = held.allocated_bytes + item.allocated_bytes,
            .binary_bytes = held.binary_bytes + item.binary_bytes
        };
    };
    return std::ranges::fold_left_first(pipelines | std::views::values, joined).value_or(Pipeline_metrics{});
}

}
