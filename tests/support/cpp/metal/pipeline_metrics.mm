#include "pipeline_metrics.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <set>
#include <span>
#include <system_error>
#include <variant>

#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"

namespace test::metal {

namespace {

using data::outcomes::fold;
using data::outcomes::Overloaded;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto file_bytes(id<MTL4PipelineDataSetSerializer> _Nonnull serializer, const std::filesystem::path& scratch) -> std::expected<std::uint64_t, Compute_error> {
    const auto file = scratch / NSUUID.UUID.UUIDString.UTF8String;
    NSError* error = nil;
    const bool written = [serializer serializeAsArchiveAndFlushToURL:[NSURL fileURLWithFileSystemRepresentation:file.c_str() isDirectory:NO relativeToURL:nil] error:&error];
    std::error_code unsized;
    std::error_code kept;
    const auto bytes = std::filesystem::file_size(file, unsized);
    std::filesystem::remove(file, kept);
    return require(written && !unsized, Compute_failure::pipeline, "Cannot write a pipeline archive", error).transform([bytes] { return std::uint64_t{bytes}; });
}

auto archive_bytes(id<MTLDevice> _Nonnull device, auto descriptor, const std::filesystem::path& scratch) -> std::expected<std::uint64_t, Compute_error> {
    @autoreleasepool {
        MTL4PipelineDataSetSerializerDescriptor* const capture = [MTL4PipelineDataSetSerializerDescriptor new];
        capture.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        const auto serializer = [device newPipelineDataSetSerializerWithDescriptor:capture];
        MTL4CompilerDescriptor* const settings = [MTL4CompilerDescriptor new];
        settings.pipelineDataSetSerializer = serializer;
        NSError* error = nil;
        const id<MTL4Compiler> capturing = [device newCompilerWithDescriptor:settings error:&error];
        return present(capturing, Compute_failure::pipeline, "Cannot create a compiler that captures its pipelines", error)
            .and_then([descriptor](id<MTL4Compiler> _Nonnull compiler) { return compile_pipeline(compiler, descriptor); })
            .and_then([&](const auto&) { return file_bytes(serializer, scratch); });
    }
}

}

auto Pipeline_inspector::inspect(std::span<const Compiled_command> commands) -> std::expected<Pipeline_metrics, Compute_error> {
    std::set<id<MTLAllocation>> counted;
    const auto added_bytes = [&](const auto& use) {
        const id<MTLAllocation> pipeline = use.pipeline;
        const auto held = archives_.find(pipeline);
        const auto known = held != archives_.end() ? std::expected<std::uint64_t, Compute_error>{held->second} : archive_bytes(use.pipeline.device, use.descriptor, scratch_);
        return known.transform([&](std::uint64_t bytes) {
            archives_.try_emplace(pipeline, bytes);
            return counted.insert(pipeline).second ? bytes : 0U;
        });
    };
    const auto with_draw = [&](const Pipeline_metrics& held, const Compiled_draw& draw) {
        return added_bytes(draw).transform([&](std::uint64_t bytes) {
            return Pipeline_metrics{
                .threads_per_threadgroup = held.threads_per_threadgroup,
                .threadgroup_bytes = held.threadgroup_bytes,
                .render_imageblock_sample_bytes = std::max(held.render_imageblock_sample_bytes, draw.pipeline.imageblockSampleLength),
                .archive_bytes = held.archive_bytes + bytes
            };
        });
    };
    const auto with_kernel = [&](const Pipeline_metrics& held, const Kernel& kernel) {
        return added_bytes(kernel).transform([&](std::uint64_t bytes) {
            const auto threads = kernel.pipeline.maxTotalThreadsPerThreadgroup;
            const auto memory = std::ranges::fold_left(
                kernel.dispatch.threadgroup_memory, kernel.pipeline.staticThreadgroupMemoryLength, [](NSUInteger size, const Threadgroup_memory& item) static { return size + item.bytes(); });
            return Pipeline_metrics{
                .threads_per_threadgroup = held.threads_per_threadgroup == 0U ? threads : std::min(held.threads_per_threadgroup, threads),
                .threadgroup_bytes = std::max(held.threadgroup_bytes, memory),
                .render_imageblock_sample_bytes = held.render_imageblock_sample_bytes,
                .archive_bytes = held.archive_bytes + bytes
            };
        });
    };
    return fold(commands, Pipeline_metrics{}, [&](const Pipeline_metrics& held, const Compiled_command& command) {
        return command.visit(Overloaded{
            [&](const Kernel& kernel) { return with_kernel(held, kernel); },
            [&](const Compiled_render& render) { return fold(render.draws, held, with_draw); },
            [&](const Fill&) { return std::expected<Pipeline_metrics, Compute_error>{held}; }
        });
    });
}

}
