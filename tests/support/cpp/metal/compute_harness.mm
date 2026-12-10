#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "compute_harness.hpp"

#import <Foundation/NSError.h>
#import <Foundation/NSString.h>
#import <Foundation/NSURL.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLComputeCommandEncoder.h>
#import <Metal/MTLComputePipeline.h>
#include <stdckdint.h>

#include <algorithm>
#include <format>
#include <utility>

namespace rasm::test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto failure(Compute_failure kind, std::string detail, NSError* error = nil) -> std::unexpected<Compute_error> {
    const char* message = error.localizedDescription.UTF8String;
    return std::unexpected{Compute_error{.kind = kind, .detail = message == nullptr ? std::move(detail) : std::format("{}: {}", detail, message)}};
}

auto require(bool holds, Compute_failure kind, std::string detail, NSError* error = nil) -> std::expected<void, Compute_error> {
    return holds ? std::expected<void, Compute_error>{} : std::expected<void, Compute_error>{failure(kind, std::move(detail), error)};
}

template <typename Handle>
auto present(Handle value, Compute_failure kind, std::string detail, NSError* error = nil) -> std::expected<Handle, Compute_error> {
    return value != nil ? std::expected<Handle, Compute_error>{value} : std::expected<Handle, Compute_error>{failure(kind, std::move(detail), error)};
}

auto nonempty(MTLSize size) -> bool { return size.width != 0 && size.height != 0 && size.depth != 0; }

auto valid_group(MTLSize size, MTLSize limit, NSUInteger max_threads) -> bool {
    NSUInteger area{};
    NSUInteger volume{};
    return nonempty(size) && size.width <= limit.width && size.height <= limit.height && size.depth <= limit.depth && !ckd_mul(&area, size.width, size.height) && !ckd_mul(&volume, area, size.depth)
           && volume <= max_threads;
}

auto checked_row_bytes(MTLSize extent, std::size_t byte_count, NSUInteger requested) -> std::optional<NSUInteger> {
    const NSUInteger row = requested == 0 ? (byte_count % extent.height == 0 ? byte_count / extent.height : 0) : requested;
    NSUInteger total{};
    return row != 0 && !ckd_mul(&total, row, extent.height) && total == byte_count ? std::optional{row} : std::nullopt;
}

}

auto Compute_harness::open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error> {
    @autoreleasepool {
        return present(MTLCreateSystemDefaultDevice(), Compute_failure::device, "No Metal device").and_then([&library_path](id<MTLDevice> _Nonnull device) {
            return present([device newCommandQueue], Compute_failure::queue, "Cannot create Metal command queue").and_then([&device, &library_path](id<MTLCommandQueue> _Nonnull queue) {
                return require(!library_path.empty(), Compute_failure::library, "Missing metallib path").and_then([&device, &queue, &library_path] {
                    NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:library_path.c_str() isDirectory:NO relativeToURL:nil];
                    NSError* error = nil;
                    return present([device newLibraryWithURL:url error:&error], Compute_failure::library, library_path.string(), error).transform([&device, &queue](id<MTLLibrary> _Nonnull library) {
                        return Compute_harness{device, queue, library};
                    });
                });
            });
        });
    }
}

auto Compute_harness::buffer(std::span<const std::byte> bytes) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(!bytes.empty() && bytes.size() <= device_.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, bytes] {
            return present([device_ newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial, NSUInteger bytes_per_row) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const std::optional<NSUInteger> row_bytes = initial.empty() ? std::optional<NSUInteger>{0} : checked_row_bytes(extent, initial.size(), bytes_per_row);
        return require(extent.width != 0 && extent.height != 0 && extent.depth == 1 && row_bytes.has_value(), Compute_failure::texture, "Expected a nonempty 2D texture with valid initial row stride")
            .and_then([this, extent, format, usage, initial, row_bytes] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = usage;
                return present([device_ newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture")
                    .transform([extent, initial, row_bytes](id<MTLTexture> _Nonnull result) {
                        if (!initial.empty()) {
                            [result replaceRegion:MTLRegionMake2D(0, 0, extent.width, extent.height) mipmapLevel:0 withBytes:initial.data() bytesPerRow:*row_bytes];
                        }
                        return result;
                    });
            });
    }
}

auto Compute_harness::dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup, std::span<const Texture_binding> textures) const
    -> std::expected<void, Compute_error> {
    @autoreleasepool {
        const auto valid_buffers = [this, bindings] {
            return std::ranges::all_of(bindings, [this](const Buffer_binding& binding) {
                return binding.buffer != nil && binding.buffer.device == device_ && binding.buffer.storageMode == MTLStorageModeShared && binding.offset < binding.buffer.length;
            });
        };
        const auto valid_textures = [this, textures] {
            return std::ranges::all_of(textures, [this](const Texture_binding& binding) { return binding.texture != nil && binding.texture.device == device_; });
        };
        return require(nonempty(grid), Compute_failure::grid, "Dispatch grid must be nonempty")
            .and_then([this, entry] {
                NSString* const name = entry.empty() ? nil : [[NSString alloc] initWithBytes:entry.data() length:entry.size() encoding:NSUTF8StringEncoding];
                return present(name == nil ? nil : [library_ newFunctionWithName:name], Compute_failure::function, std::format("No Metal function named {}", entry));
            })
            .and_then([this, entry](id<MTLFunction> _Nonnull function) {
                NSError* error = nil;
                return present([device_ newComputePipelineStateWithFunction:function error:&error], Compute_failure::pipeline, std::format("Cannot create pipeline for {}", entry), error);
            })
            .and_then([this, entry, grid, bindings, threadgroup, textures, &valid_buffers, &valid_textures](id<MTLComputePipelineState> _Nonnull pipeline) {
                const MTLSize limit = device_.maxThreadsPerThreadgroup;
                const NSUInteger width = std::min({grid.width, pipeline.threadExecutionWidth, limit.width, pipeline.maxTotalThreadsPerThreadgroup});
                const MTLSize group = threadgroup.value_or(MTLSizeMake(width, std::min({grid.height, limit.height, pipeline.maxTotalThreadsPerThreadgroup / width}), 1));
                return require(valid_group(group, limit, pipeline.maxTotalThreadsPerThreadgroup), Compute_failure::grid, "Threadgroup exceeds pipeline or device limits")
                    .and_then([&] { return require(valid_buffers() && valid_textures(), Compute_failure::binding, "Expected valid shared buffers and textures on the dispatch device"); })
                    .and_then([this, entry, grid, group, bindings, textures, &pipeline] {
                        const id<MTLCommandBuffer> commands = [queue_ commandBuffer];
                        return present([commands computeCommandEncoder], Compute_failure::command, "Cannot create Metal compute encoder")
                            .and_then([entry, grid, group, bindings, textures, &pipeline, &commands](id<MTLComputeCommandEncoder> _Nonnull encoder) {
                                [encoder setComputePipelineState:pipeline];
                                std::ranges::for_each(bindings, [&encoder](const Buffer_binding& binding) { [encoder setBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                                std::ranges::for_each(textures, [&encoder](const Texture_binding& binding) { [encoder setTexture:binding.texture atIndex:binding.index]; });
                                [encoder dispatchThreads:grid threadsPerThreadgroup:group];
                                [encoder endEncoding];
                                [commands commit];
                                [commands waitUntilCompleted];
                                return require(commands.error == nil && commands.status == MTLCommandBufferStatusCompleted,
                                               Compute_failure::command,
                                               std::format("Metal dispatch failed for {}", entry),
                                               commands.error);
                            });
                    });
            });
    }
}

}
