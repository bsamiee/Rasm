#include "metal/pipeline_metrics.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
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
    static auto measure(id<MTL4PipelineDataSetSerializer> _Nonnull serializer) -> std::expected<std::uint64_t, Compute_error> {
        NSError* error = nil;
        NSURL* const volume = [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
        NSURL* const directory = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask appropriateForURL:volume create:YES error:&error];
        return present(directory, Compute_failure::pipeline, "Cannot create temporary Metal archive directory", error)
            .and_then([serializer](NSURL* _Nonnull created) { return Temporary_archive{created}.write_size(serializer); });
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
                    NSNumber* const size = attributes[NSURLFileSizeKey];
                    NSNumber* const regular = attributes[NSURLIsRegularFileKey];
                    const auto bytes = size.unsignedLongLongValue;
                    return regular.boolValue == YES && bytes != 0U
                               ? std::expected<std::uint64_t, Compute_error>{bytes}
                               : failure(Compute_failure::pipeline, "Expected a nonempty regular Metal archive file");
                });
        });
    }

    NSURL* _Nonnull directory_;
};

template <typename Descriptor>
auto serialized_bytes(id<MTLDevice> _Nonnull device, Descriptor* _Nonnull descriptor) -> std::expected<std::uint64_t, Compute_error> {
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
                .and_then([serializer](const auto&) { return Temporary_archive::measure(serializer); });
        });
}

auto min_positive(NSUInteger lhs, NSUInteger rhs) noexcept -> NSUInteger { return lhs == 0U ? rhs : rhs == 0U ? lhs : std::min(lhs, rhs); }

auto joined(const Pipeline_metrics& held, const Pipeline_metrics& next) -> Pipeline_metrics {
    return Pipeline_metrics{
        .max_threads_per_threadgroup = min_positive(held.max_threads_per_threadgroup, next.max_threads_per_threadgroup),
        .simd_width = min_positive(held.simd_width, next.simd_width),
        .threadgroup_bytes = std::max(held.threadgroup_bytes, next.threadgroup_bytes),
        .render_imageblock_sample_bytes = std::max(held.render_imageblock_sample_bytes, next.render_imageblock_sample_bytes),
        .allocated_bytes = held.allocated_bytes + next.allocated_bytes
    };
}

}

struct Pipeline_inspector::State {
private:
    struct Entry {
        std::once_flag capture;
        std::optional<std::expected<std::uint64_t, Compute_error>> result;
    };

    mutable std::mutex mutex_;
    mutable std::map<std::string, std::shared_ptr<Entry>, std::less<>> entries_ __attribute__((guarded_by(mutex_)));

    [[clang::requires_capability(!&mutex_)]] auto entry_for(const std::string& key) const -> std::shared_ptr<Entry> {
        const std::scoped_lock lock{mutex_};
        const auto next = entries_.lower_bound(key);
        return next != entries_.end() && next->first == key ? next->second : entries_.emplace_hint(next, key, std::make_shared<Entry>())->second;
    }

public:
    explicit State(const Compute_harness& owner) noexcept
        : harness{owner} {}

    const Compute_harness harness;

    [[clang::requires_capability(!&mutex_)]] auto bytes_of(const std::string& key, std::invocable auto measure) const -> std::expected<std::uint64_t, Compute_error> {
        const auto entry = entry_for(key);
        std::call_once(entry->capture, [&] {
            entry->result.emplace(std::invoke(measure));
            if (!entry->result->has_value()) {
                const std::scoped_lock lock{mutex_};
                entries_.erase(key);
            }
        });
        return *entry->result;
    }
};

auto Pipeline_inspector::open(const Compute_harness& harness) -> Pipeline_inspector { return Pipeline_inspector{harness}; }

Pipeline_inspector::Pipeline_inspector(const Compute_harness& harness)
    : state_{std::make_shared<const State>(harness)} {}

auto Pipeline_inspector::inspect_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) const -> std::expected<Pipeline_metrics, Compute_error> {
    if (!state_) {
        return failure(Compute_failure::pipeline, "Cannot inspect pipelines after moving the inspector");
    }
    const auto& state = *state_;
    const auto& harness = state.harness;
    std::unordered_set<const void*> allocations;
    std::map<std::string, std::variant<const Kernel*, const Compiled_draw*>, std::less<>> definitions;
    const auto device = harness.device();
    const auto observe = [&](const auto& use, std::string key, auto measure) -> std::expected<Pipeline_metrics, Compute_error> {
        const auto [definition, inserted] = definitions.try_emplace(std::move(key), &use);
        const auto* const first = std::get_if<decltype(&use)>(&definition->second);
        const bool matches = inserted ? harness.owns_pipeline(use, definition->first) : first != nullptr && (*first)->pipeline == use.pipeline;
        if (!matches) {
            return failure(Compute_failure::pipeline, std::format("Expected the harness pipeline state for {}", definition->first));
        }
        const auto bytes = allocations.emplace((__bridge const void*)use.pipeline).second ? use.pipeline.allocatedSize : 0U;
        return measure(bytes);
    };
    const auto accumulate = [](std::expected<Pipeline_metrics, Compute_error> total, auto measure) {
        return std::move(total).and_then([&](const Pipeline_metrics& held) {
            return measure().transform([&](const Pipeline_metrics& next) { return joined(held, next); });
        });
    };
    const Overloaded live_metrics{
        [&](const Kernel& kernel) {
            return observe(kernel, pipeline_key(kernel.dispatch), [&](NSUInteger allocated_bytes) {
                const auto pipeline = kernel.pipeline;
                const auto threadgroup_bytes = std::ranges::fold_left(kernel.dispatch.threadgroup_memory, pipeline.staticThreadgroupMemoryLength,
                    [](NSUInteger bytes, const Threadgroup_memory& binding) { return bytes + binding.blocks() * Threadgroup_memory::alignment; });
                return Pipeline_metrics{
                    .max_threads_per_threadgroup = pipeline.maxTotalThreadsPerThreadgroup,
                    .simd_width = pipeline.threadExecutionWidth,
                    .threadgroup_bytes = threadgroup_bytes,
                    .allocated_bytes = allocated_bytes
                };
            });
        },
        [&](const Compiled_render& render) {
            return std::ranges::fold_left(render.draws, std::expected<Pipeline_metrics, Compute_error>{}, [&](auto total, const Compiled_draw& draw) {
                return accumulate(std::move(total), [&] {
                    return observe(draw, pipeline_key(draw.draw, draw.color_formats), [&](NSUInteger allocated_bytes) {
                        return Pipeline_metrics{.render_imageblock_sample_bytes = draw.pipeline.imageblockSampleLength, .allocated_bytes = allocated_bytes};
                    });
                });
            });
        },
        [](const Fill&) { return std::expected<Pipeline_metrics, Compute_error>{}; },
        [](const Copy&) { return std::expected<Pipeline_metrics, Compute_error>{}; }
    };
    const auto runtime = std::ranges::fold_left(commands, std::expected<Pipeline_metrics, Compute_error>{}, [&](auto total, const auto& command) {
        return accumulate(std::move(total), [&] { return command.visit(live_metrics); });
    });
    return runtime.and_then([&](Pipeline_metrics usage) {
        const auto library = harness.library();
        const auto archive_size = [&](const auto&... descriptor_inputs) {
            @autoreleasepool {
                return pipeline_descriptor(library, descriptor_inputs...).and_then([&](auto* descriptor) { return serialized_bytes(device, descriptor); });
            }
        };
        const Overloaded capture{
            [&](const Kernel* kernel) { return archive_size(kernel->dispatch); },
            [&](const Compiled_draw* draw) { return archive_size(draw->draw, draw->color_formats); }
        };
        const auto archives = std::ranges::fold_left(definitions, std::expected<std::uint64_t, Compute_error>{0U}, [&](auto measured, const auto& item) {
            const auto& [key, definition] = item;
            return std::move(measured).and_then([&](std::uint64_t total) {
                return state.bytes_of(key, [&] { return definition.visit(capture); })
                    .transform_error([&](Compute_error error) {
                        error.detail = std::format("Pipeline archive for {}. {}", key, error.detail);
                        return error;
                    })
                    .transform([total](std::uint64_t bytes) { return total + bytes; });
            });
        });
        return archives.transform([&](std::uint64_t bytes) {
            const auto device_width = device.maxThreadsPerThreadgroup.width;
            usage.threadgroup_limit_ratio = device_width > 0U ? static_cast<double>(usage.max_threads_per_threadgroup) / static_cast<double>(device_width) : 0.0;
            usage.archive_bytes = bytes;
            return usage;
        });
    });
}

}
