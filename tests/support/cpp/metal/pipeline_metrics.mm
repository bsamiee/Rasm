#include "metal/pipeline_metrics.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <variant>

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Allocation_hash {
    auto operator()(id<MTLAllocation> _Nonnull allocation) const noexcept -> std::size_t { return allocation.hash; }
};

class Temporary_archive {
public:
    static auto measure(id<MTL4PipelineDataSetSerializer> _Nonnull serializer) -> std::expected<std::uint64_t, Compute_error> {
        NSError* error = nil;
        NSURL* const volume = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
        NSURL* const directory = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:volume create:YES error:&error];
        return present(directory, Compute_failure::pipeline, "Cannot create temporary Metal archive directory", error).and_then([serializer](NSURL* _Nonnull created) {
            return Temporary_archive{created}.write_size(serializer);
        });
    }

    Temporary_archive(Temporary_archive&&) = delete;
    auto operator=(Temporary_archive&&) -> Temporary_archive& = delete;

    ~Temporary_archive() { [NSFileManager.defaultManager removeItemAtURL:directory_ error:nil]; }

private:
    explicit Temporary_archive(NSURL* _Nonnull directory) noexcept
        : directory_{directory} {}

    auto write_size(id<MTL4PipelineDataSetSerializer> _Nonnull serializer) const -> std::expected<std::uint64_t, Compute_error> {
        const auto url = [directory_ URLByAppendingPathComponent:@"Pipeline.metallib" isDirectory:NO];
        return present(url, Compute_failure::pipeline, "Cannot form Metal archive URL").and_then([serializer](NSURL* _Nonnull archive) {
            NSError* error = nil;
            const BOOL written = [serializer serializeAsArchiveAndFlushToURL:archive error:&error];
            return require(written == YES, Compute_failure::pipeline, "Cannot serialize MTL4Archive", error)
                .and_then([archive] {
                    [archive removeAllCachedResourceValues];
                    NSError* metadata_error = nil;
                    const auto attributes = [archive resourceValuesForKeys:@[ NSURLIsRegularFileKey, NSURLFileSizeKey ] error:&metadata_error];
                    return present(attributes, Compute_failure::pipeline, "Cannot read Metal archive file metadata", metadata_error);
                })
                .and_then([](NSDictionary<NSURLResourceKey, id>* _Nonnull attributes) -> std::expected<std::uint64_t, Compute_error> {
                    NSNumber* const regular = attributes[NSURLIsRegularFileKey];
                    NSNumber* const size = attributes[NSURLFileSizeKey];
                    const auto bytes = size.unsignedLongLongValue;
                    return regular.boolValue && bytes != 0U ? std::expected<std::uint64_t, Compute_error>{bytes} : failure(Compute_failure::pipeline, "Expected a nonempty regular Metal archive file");
                });
        });
    }

    NSURL* _Nonnull directory_;
};

}

struct Pipeline_inspector::State {
private:
    struct Entry {
        std::once_flag capture;
        std::optional<std::expected<std::uint64_t, Compute_error>> result;
    };

    const Compute_harness harness_;
    mutable std::mutex mutex_;
    mutable std::unordered_map<id<MTLAllocation>, std::shared_ptr<Entry>, Allocation_hash> entries_ __attribute__((guarded_by(mutex_)));

    [[clang::requires_capability(!static_cast<bool>(&mutex_))]] auto entry_for(id<MTLAllocation> _Nonnull key) const -> std::shared_ptr<Entry> {
        const std::scoped_lock lock{mutex_};
        const auto next = entries_.find(key);
        return next != entries_.end() ? next->second : entries_.try_emplace(key, std::make_shared<Entry>()).first->second;
    }

    [[clang::requires_capability(!static_cast<bool>(&mutex_))]] auto bytes_of(id<MTLAllocation> _Nonnull key, std::invocable auto measure) const -> std::expected<std::uint64_t, Compute_error> {
        const auto entry = entry_for(key);
        const auto evict = [this, &key](Compute_error error) {
            const std::scoped_lock lock{mutex_};
            entries_.erase(key);
            return error;
        };
        std::call_once(entry->capture, [&] { entry->result.emplace(std::invoke(std::move(measure)).transform_error(evict)); });
        return *entry->result;
    }

public:
    explicit State(Compute_harness harness) noexcept
        : harness_{std::move(harness)} {}

    auto inspect_graph(std::span<const Compiled_command> commands) const -> std::expected<Pipeline_metrics, Compute_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Pipeline_inspector::open(const Compute_harness& harness) -> Pipeline_inspector { return Pipeline_inspector{harness}; }

Pipeline_inspector::Pipeline_inspector(const Compute_harness& harness)
    : state_{std::make_shared<const State>(harness)} {}

namespace {

auto serialized_bytes(id<MTLDevice> _Nonnull device, auto descriptor) -> std::expected<std::uint64_t, Compute_error> {
    MTL4PipelineDataSetSerializerDescriptor* const capture = [MTL4PipelineDataSetSerializerDescriptor new];
    capture.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
    return present([device newPipelineDataSetSerializerWithDescriptor:capture], Compute_failure::pipeline, "Cannot create MTL4PipelineDataSetSerializer")
        .and_then([&](id<MTL4PipelineDataSetSerializer> _Nonnull serializer) {
            MTL4CompilerDescriptor* const settings = [MTL4CompilerDescriptor new];
            settings.pipelineDataSetSerializer = serializer;
            NSError* error = nil;
            const auto compiler = [device newCompilerWithDescriptor:settings error:&error];
            return present(compiler, Compute_failure::pipeline, "Cannot create capturing MTL4Compiler", error).and_then([&](id<MTL4Compiler> _Nonnull owner) {
                return compile_pipeline(owner, descriptor).and_then([serializer](const auto&) { return Temporary_archive::measure(serializer); });
            });
        });
}

auto min_positive(NSUInteger lhs, NSUInteger rhs) noexcept -> NSUInteger { return lhs == 0U ? rhs : rhs == 0U ? lhs : std::min(lhs, rhs); }

auto joined(const Pipeline_metrics& held, const Pipeline_metrics& next) -> Pipeline_metrics {
    return Pipeline_metrics{
        .max_threads_per_threadgroup = min_positive(held.max_threads_per_threadgroup, next.max_threads_per_threadgroup),
        .simd_width = min_positive(held.simd_width, next.simd_width),
        .threadgroup_bytes = std::max(held.threadgroup_bytes, next.threadgroup_bytes),
        .render_imageblock_sample_bytes = std::max(held.render_imageblock_sample_bytes, next.render_imageblock_sample_bytes),
        .allocated_bytes = held.allocated_bytes + next.allocated_bytes,
        .archive_bytes = held.archive_bytes + next.archive_bytes
    };
}

}

auto Pipeline_inspector::State::inspect_graph(std::span<const Compiled_command> commands) const -> std::expected<Pipeline_metrics, Compute_error> {
    std::unordered_set<id<MTLAllocation>, Allocation_hash> allocations;
    const auto device = harness_.device();
    const Overloaded identify{
        [](const Kernel& kernel) static { return kernel.dispatch.entry; }, [](const Compiled_draw& draw) static { return std::format("{}+{}", draw.draw.vertex_entry, draw.draw.fragment_entry); }
    };
    const auto measure = [&](const auto& use, Pipeline_metrics metrics) -> std::expected<Pipeline_metrics, Compute_error> {
        const id<MTLAllocation> key = use.pipeline;
        const auto first_use = [&] {
            return harness_.descriptor(use)
                .and_then([&](auto descriptor) {
                    return bytes_of(key, [&] {
                        @autoreleasepool {
                            return serialized_bytes(device, descriptor);
                        }
                    }).transform([&](std::uint64_t bytes) {
                        metrics.archive_bytes = bytes;
                        metrics.allocated_bytes = use.pipeline.allocatedSize;
                        return metrics;
                    });
                })
                .transform_error([&](Compute_error error) { return Compute_error{.kind = error.kind, .detail = std::format("Pipeline archive for {}. {}", identify(use), error.detail)}; });
        };
        return allocations.insert(key).second ? first_use() : std::expected<Pipeline_metrics, Compute_error>{metrics};
    };
    const auto add = [](const Pipeline_metrics& held, auto next) { return next.transform([&](const Pipeline_metrics& observed) { return joined(held, observed); }); };
    return std::ranges::fold_left(commands, std::expected<Pipeline_metrics, Compute_error>{}, [&](auto total, const Compiled_command& command) {
        return std::move(total).and_then([&](const Pipeline_metrics& held) {
            return command.visit(Overloaded{
                [&](const Kernel& kernel) {
                    const auto pipeline = kernel.pipeline;
                    const auto memory = std::ranges::fold_left(kernel.dispatch.threadgroup_memory, pipeline.staticThreadgroupMemoryLength, [](NSUInteger size, const Threadgroup_memory& item) {
                        return size + item.blocks() * Threadgroup_memory::alignment;
                    });
                    return add(held,
                        measure(
                            kernel, Pipeline_metrics{.max_threads_per_threadgroup = pipeline.maxTotalThreadsPerThreadgroup, .simd_width = pipeline.threadExecutionWidth, .threadgroup_bytes = memory}));
                },
                [&](const Compiled_render& render) {
                    return std::ranges::fold_left(render.draws, std::expected<Pipeline_metrics, Compute_error>{held}, [&](auto metrics, const Compiled_draw& draw) {
                        return std::move(metrics).and_then(
                            [&](const Pipeline_metrics& current) { return add(current, measure(draw, Pipeline_metrics{.render_imageblock_sample_bytes = draw.pipeline.imageblockSampleLength})); });
                    });
                },
                [&](const Blit auto&) { return std::expected<Pipeline_metrics, Compute_error>{held}; }
            });
        });
    }).transform([&](Pipeline_metrics usage) {
        const auto width = device.maxThreadsPerThreadgroup.width;
        usage.threadgroup_limit_ratio = width > 0U ? static_cast<double>(usage.max_threads_per_threadgroup) / static_cast<double>(width) : 0.0;
        return usage;
    });
}

auto Pipeline_inspector::inspect_graph(std::span<const Compiled_command> commands) const -> std::expected<Pipeline_metrics, Compute_error> {
    return state_ ? state_->inspect_graph(commands) : failure(Compute_failure::pipeline, "Cannot inspect pipelines after moving the inspector");
}

}
