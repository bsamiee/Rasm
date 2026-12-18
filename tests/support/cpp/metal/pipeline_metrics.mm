#include "metal/pipeline_metrics.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <unordered_set>
#include <utility>
#include <variant>

namespace test::metal {

namespace {

class Temporary_archive {
public:
    Temporary_archive()
        : url_{[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.metallib", NSUUID.UUID.UUIDString]] isDirectory:NO]} {}

    Temporary_archive(Temporary_archive&&) = delete;
    auto operator=(Temporary_archive&&) -> Temporary_archive& = delete;

    ~Temporary_archive() { [NSFileManager.defaultManager removeItemAtURL:url_ error:nil]; }

    auto write_size(id<MTL4PipelineDataSetSerializer> _Nonnull serializer) const -> std::expected<std::uint64_t, Compute_error> {
        NSError* error = nil;
        const BOOL written = [serializer serializeAsArchiveAndFlushToURL:url_ error:&error];
        return require(written == YES, Compute_failure::pipeline, "Cannot serialize MTL4Archive", error).and_then([&]() -> std::expected<std::uint64_t, Compute_error> {
            id size = nil;
            NSError* metadata_error = nil;
            const BOOL read = [url_ getResourceValue:&size forKey:NSURLFileSizeKey error:&metadata_error];
            const auto bytes = [size unsignedLongLongValue];
            return read == YES && bytes != 0U ? std::expected<std::uint64_t, Compute_error>{bytes}
                                             : failure(Compute_failure::pipeline, "Cannot measure MTL4Archive file size", metadata_error);
        });
    }

private:
    NSURL* _Nonnull url_;
};

template <typename Descriptor>
auto serialized_bytes(id<MTLDevice> _Nonnull device, Descriptor* _Nonnull descriptor) -> std::expected<std::uint64_t, Compute_error> {
    @autoreleasepool {
        MTL4PipelineDataSetSerializerDescriptor* const capture = [MTL4PipelineDataSetSerializerDescriptor new];
        capture.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        return present([device newPipelineDataSetSerializerWithDescriptor:capture], Compute_failure::pipeline, "Cannot create MTL4PipelineDataSetSerializer")
            .and_then([&](id<MTL4PipelineDataSetSerializer> _Nonnull serializer) {
                MTL4CompilerDescriptor* const settings = [MTL4CompilerDescriptor new];
                settings.pipelineDataSetSerializer = serializer;
                NSError* error = nil;
                const auto compiler = [device newCompilerWithDescriptor:settings error:&error];
                const Overloaded compile{
                    [](id<MTL4Compiler> _Nonnull owner, MTL4ComputePipelineDescriptor* _Nonnull compute, NSError** error_out) {
                        return [owner newComputePipelineStateWithDescriptor:compute compilerTaskOptions:nil error:error_out];
                    },
                    [](id<MTL4Compiler> _Nonnull owner, MTL4RenderPipelineDescriptor* _Nonnull render, NSError** error_out) {
                        return [owner newRenderPipelineStateWithDescriptor:render compilerTaskOptions:nil error:error_out];
                    }
                };
                return present(compiler, Compute_failure::pipeline, "Cannot create capturing MTL4Compiler", error)
                    .and_then([&](id<MTL4Compiler> _Nonnull owner) {
                        NSError* compile_error = nil;
                        const auto pipeline = compile(owner, descriptor, &compile_error);
                        return present(pipeline, Compute_failure::pipeline, "Cannot capture compiled Metal pipeline", compile_error);
                    })
                    .and_then([&](const auto&) { return Temporary_archive{}.write_size(serializer); });
            });
    }
}

auto min_positive(NSUInteger lhs, NSUInteger rhs) noexcept -> NSUInteger { return lhs == 0U ? rhs : rhs == 0U ? lhs : std::min(lhs, rhs); }

auto joined(const Pipeline_metrics& held, const Pipeline_metrics& next) -> Pipeline_metrics {
    return Pipeline_metrics{
        .max_threads_per_threadgroup = min_positive(held.max_threads_per_threadgroup, next.max_threads_per_threadgroup),
        .simd_width = min_positive(held.simd_width, next.simd_width),
        .threadgroup_bytes = std::max(held.threadgroup_bytes, next.threadgroup_bytes),
        .tile_bytes = std::max(held.tile_bytes, next.tile_bytes),
        .render_imageblock_sample_bytes = std::max(held.render_imageblock_sample_bytes, next.render_imageblock_sample_bytes),
        .allocated_bytes = held.allocated_bytes + next.allocated_bytes,
        .binary_bytes = held.binary_bytes + next.binary_bytes
    };
}

auto measure_all(const auto& uses, auto measure) -> std::expected<Pipeline_metrics, Compute_error> {
    return std::ranges::fold_left(uses, std::expected<Pipeline_metrics, Compute_error>{}, [&](auto measured, const auto& use) {
        return std::move(measured).and_then([&](const Pipeline_metrics& total) {
            return std::invoke(measure, use).transform([&](const Pipeline_metrics& next) { return joined(total, next); });
        });
    });
}

}

auto Pipeline_inspector::open(const Compute_harness& harness) -> Pipeline_inspector { return Pipeline_inspector{harness}; }

template <std::invocable Measure>
auto Pipeline_inspector::binary_bytes_of(const std::string& key, Measure measure) -> std::expected<std::uint64_t, Compute_error> {
    const auto cached = binary_cache_.find(key);
    return cached != binary_cache_.end() ? std::expected<std::uint64_t, Compute_error>{cached->second} : std::invoke(measure).transform([&](std::uint64_t bytes) {
        binary_cache_.emplace(key, bytes);
        return bytes;
    });
}

auto Pipeline_inspector::inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> std::expected<Pipeline_metrics, Compute_error> {
    std::unordered_set<const void*> allocations;
    std::unordered_set<std::string> binaries;
    const auto device = harness_.device();
    const auto library = harness_.library();
    const auto inspect_pipeline = [&](id<MTLAllocation> _Nonnull pipeline, const Pipeline_metrics& usage, const auto&... definition) -> std::expected<Pipeline_metrics, Compute_error> {
        const auto allocated = allocations.emplace((__bridge const void*)pipeline).second ? pipeline.allocatedSize : 0U;
        const auto [key, inserted] = binaries.emplace(pipeline_key(definition...));
        const auto measure = [&] {
            return pipeline_descriptor(library, definition...).and_then([&](auto* descriptor) { return serialized_bytes(device, descriptor); });
        };
        const auto binary = inserted ? binary_bytes_of(*key, measure) : std::expected<std::uint64_t, Compute_error>{0U};
        return binary
            .transform_error([&](const Compute_error& error) { return Compute_error{.kind = error.kind, .detail = std::format("Pipeline archive for {}: {}", *key, error.detail)}; })
            .transform([&](std::uint64_t bytes) { return joined(usage, Pipeline_metrics{.allocated_bytes = allocated, .binary_bytes = bytes}); });
    };
    const Overloaded inspect{
        [&](const Kernel& kernel) {
            const auto pipeline = kernel.pipeline;
            const auto threadgroup_bytes = std::ranges::fold_left(kernel.dispatch.threadgroup_memory, pipeline.staticThreadgroupMemoryLength,
                [](NSUInteger bytes, const Threadgroup_memory& binding) { return bytes + binding.blocks() * Threadgroup_memory::alignment; });
            return inspect_pipeline(pipeline,
                Pipeline_metrics{
                    .max_threads_per_threadgroup = pipeline.maxTotalThreadsPerThreadgroup,
                    .simd_width = pipeline.threadExecutionWidth,
                    .threadgroup_bytes = threadgroup_bytes,
                    .tile_bytes = [pipeline imageblockMemoryLengthForDimensions:kernel.group]
                },
                kernel.dispatch);
        },
        [&](const Compiled_render& render) {
            return measure_all(render.draws, [&](const Compiled_draw& draw) {
                return inspect_pipeline(draw.pipeline, Pipeline_metrics{.render_imageblock_sample_bytes = draw.pipeline.imageblockSampleLength}, draw.draw, draw.color_formats);
            });
        },
        [](const Fill&) -> std::expected<Pipeline_metrics, Compute_error> { return {}; },
        [](const Copy&) -> std::expected<Pipeline_metrics, Compute_error> { return {}; }
    };
    return measure_all(commands, [&](const auto& command) { return command.visit(inspect); })
        .transform([&](Pipeline_metrics metrics) {
            const auto device_width = device.maxThreadsPerThreadgroup.width;
            metrics.threadgroup_limit_ratio = device_width > 0U ? static_cast<double>(metrics.max_threads_per_threadgroup) / static_cast<double>(device_width) : 0.0;
            return metrics;
        });
}

}
