#include "compute_harness.hpp"

#import <Foundation/NSError.h>
#import <Foundation/NSString.h>
#import <Foundation/NSURL.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLComputeCommandEncoder.h>
#import <Metal/MTLComputePipeline.h>
#include <magic_enum/magic_enum.hpp>
#include <stdckdint.h>

#include <algorithm>
#include <format>
#include <utility>

#include "catch2/matchers.hpp"
#include "graphics/imaging/pixel_format.h"

namespace rasm::test::metal {

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Feature_row {
    MTLGPUFamily family;
    std::string_view operations;
};

}

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr std::array feature_rows{
    Feature_row{.family = MTLGPUFamilyApple4, .operations = "quad-scoped permute operations"},
    Feature_row{.family = MTLGPUFamilyApple6, .operations = "quad-scoped ballot operation"},
    Feature_row{.family = MTLGPUFamilyApple7, .operations = "quad-scoped reduction operations"},
    Feature_row{.family = MTLGPUFamilyApple6, .operations = "SIMD-scoped permute operations"},
    Feature_row{.family = MTLGPUFamilyApple7, .operations = "SIMD-scoped reduction operations"},
    Feature_row{.family = MTLGPUFamilyApple7, .operations = "SIMD-scoped matrix multiply operations"},
};
static_assert(feature_rows.size() == magic_enum::enum_count<Gpu_feature>());

constexpr std::array ranked_families{
    MTLGPUFamilyApple1,
    MTLGPUFamilyApple2,
    MTLGPUFamilyApple3,
    MTLGPUFamilyApple4,
    MTLGPUFamilyApple5,
    MTLGPUFamilyApple6,
    MTLGPUFamilyApple7,
    MTLGPUFamilyApple8,
    MTLGPUFamilyApple9,
    MTLGPUFamilyApple10,
    MTLGPUFamilyApple11,
    MTLGPUFamilyMetal3,
    MTLGPUFamilyMetal4,
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto family_rank(id<MTLDevice> _Nullable device) -> std::ptrdiff_t {
    return std::ranges::count_if(ranked_families, [device](MTLGPUFamily family) { return [device supportsFamily:family]; });
}

auto described(Gpu_feature feature) -> std::string {
    const auto [family, operations] = feature_rows[std::to_underlying(feature)];
    return std::format("{} ({} of MTLGPUFamilyApple{})", magic_enum::enum_name(feature), operations, family - MTLGPUFamilyApple1 + 1);
}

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

auto load_library(id<MTLDevice> _Nonnull device, const std::filesystem::path& library_path) -> std::expected<id<MTLLibrary>, Compute_error> {
    return require(!library_path.empty(), Compute_failure::library, "Missing metallib path").and_then([device, &library_path] {
        NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:library_path.c_str() isDirectory:NO relativeToURL:nil];
        NSError* error = nil;
        const auto library = [device newLibraryWithURL:url error:&error];
        return present(library, Compute_failure::library, library_path.string(), error);
    });
}

auto load_function(id<MTLLibrary> _Nonnull library, std::string_view entry) -> std::expected<id<MTLFunction>, Compute_error> {
    NSString* const name = entry.empty() ? nil : [[NSString alloc] initWithBytes:entry.data() length:entry.size() encoding:NSUTF8StringEncoding];
    return present(name == nil ? nil : [library newFunctionWithName:name], Compute_failure::function, std::format("No Metal function named {}", entry));
}

auto build_pipeline(id<MTLDevice> _Nonnull device, std::string_view entry, id<MTLFunction> _Nonnull function) -> std::expected<id<MTLComputePipelineState>, Compute_error> {
    NSError* error = nil;
    const auto pipeline = [device newComputePipelineStateWithFunction:function error:&error];
    return present(pipeline, Compute_failure::pipeline, std::format("Cannot create pipeline for {}", entry), error);
}

auto resolve_group(MTLSize grid, id<MTLDevice> _Nonnull device, id<MTLComputePipelineState> _Nonnull pipeline, std::optional<MTLSize> threadgroup) -> std::expected<MTLSize, Compute_error> {
    const MTLSize limit = device.maxThreadsPerThreadgroup;
    const NSUInteger width = std::min({grid.width, pipeline.threadExecutionWidth, limit.width, pipeline.maxTotalThreadsPerThreadgroup});
    const MTLSize group = threadgroup.value_or(MTLSizeMake(width, width == 0U ? 0U : std::min({grid.height, limit.height, pipeline.maxTotalThreadsPerThreadgroup / width}), 1));
    return require(valid_group(group, limit, pipeline.maxTotalThreadsPerThreadgroup), Compute_failure::grid, "Threadgroup exceeds pipeline or device limits").transform([group] { return group; });
}

auto valid_bindings(id<MTLDevice> _Nonnull device, std::span<const Buffer_binding> bindings, std::span<const Texture_binding> textures) -> bool {
    const bool buffers_ok = std::ranges::all_of(bindings, [device](const Buffer_binding& binding) {
        return binding.buffer != nil && binding.buffer.device == device && binding.buffer.storageMode == MTLStorageModeShared && binding.offset < binding.buffer.length;
    });
    const bool textures_ok = std::ranges::all_of(textures, [device](const Texture_binding& binding) { return binding.texture != nil && binding.texture.device == device; });
    return buffers_ok && textures_ok;
}

auto encode_dispatch(id<MTLCommandQueue> _Nonnull queue,
    std::string_view entry,
    id<MTLComputePipelineState> _Nonnull pipeline,
    MTLSize grid,
    MTLSize group,
    std::span<const Buffer_binding> bindings,
    std::span<const Texture_binding> textures) -> std::expected<void, Compute_error> {
    const id<MTLCommandBuffer> commands = [queue commandBuffer];
    return present([commands computeCommandEncoder], Compute_failure::command, "Cannot create Metal compute encoder")
        .and_then([entry, grid, group, bindings, textures, pipeline, commands](id<MTLComputeCommandEncoder> _Nonnull encoder) {
            [encoder setComputePipelineState:pipeline];
            std::ranges::for_each(bindings, [encoder](const Buffer_binding& binding) { [encoder setBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
            std::ranges::for_each(textures, [encoder](const Texture_binding& binding) { [encoder setTexture:binding.texture atIndex:binding.index]; });
            [encoder dispatchThreads:grid threadsPerThreadgroup:group];
            [encoder endEncoding];
            [commands commit];
            [commands waitUntilCompleted];
            return require(commands.error == nil && commands.status == MTLCommandBufferStatusCompleted, Compute_failure::command, std::format("Metal dispatch failed for {}", entry), commands.error);
        });
}

}

auto select_device() -> std::expected<id<MTLDevice>, Compute_error> {
    @autoreleasepool {
        NSArray<id<MTLDevice>>* const listed = MTLCopyAllDevices();
        const id<MTLDevice> fallback = MTLCreateSystemDefaultDevice();
        const auto candidates = std::views::indices(listed.count + 1U) | std::views::transform([listed, fallback](NSUInteger at) -> id<MTLDevice> { return at == 0U ? fallback : listed[at - 1U]; });
        return present(std::ranges::max(candidates, {}, family_rank), Compute_failure::device, "No Metal device");
    }
}

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error> {
    return require(holds, Compute_failure::feature, std::format("{} lacks {}", device.name.UTF8String, capability));
}

auto supporting(id<MTLDevice> _Nonnull device, std::span<const Gpu_feature> features) -> std::expected<void, Compute_error> {
    const auto missing = std::ranges::find_if(features, [device](Gpu_feature feature) { return ![device supportsFamily:feature_rows[std::to_underlying(feature)].family]; });
    return missing == features.end() ? std::expected<void, Compute_error>{} : supporting(device, described(*missing), false);
}

auto Compute_harness::open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error> {
    @autoreleasepool {
        const auto device = select_device();
        const auto queue = device.and_then([](id<MTLDevice> _Nonnull dev) { return present([dev newCommandQueue], Compute_failure::queue, "Cannot create Metal command queue"); });
        const auto library = queue.and_then([&device, &library_path](id<MTLCommandQueue> _Nonnull) { return load_library(*device, library_path); });
        return library.transform([&device, &queue](id<MTLLibrary> _Nonnull lib) { return Compute_harness{*device, *queue, lib}; });
    }
}

auto Compute_harness::buffer(std::span<const std::byte> bytes) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(!bytes.empty() && bytes.size() <= device_.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, bytes] {
            return present([device_ newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::footprint(MTLSize extent, MTLPixelFormat format, NSUInteger pitch) const -> std::optional<Footprint> {
    const auto [block, component, channels] = pixel_format_layout(format, MTLBlitOptionNone);
    NSUInteger row{};
    const bool fits = nonempty(extent) && extent.depth == 1 && block.bytes != 0 && !ckd_mul(&row, 1 + (extent.width - 1) / block.width, block.bytes);
    const auto stride = pitch == 0 ? row : pitch;
    const auto maximum_row_blocks = pixel_transfer_maximum_row_blocks(device_, MTLTextureType2D, block);
    NSUInteger preceding{};
    NSUInteger total{};
    return fits && stride >= row && stride % block.bytes == 0 && stride / block.bytes <= maximum_row_blocks && !ckd_mul(&preceding, stride, (extent.height - 1) / block.height)
                   && !ckd_add(&total, preceding, row)
               ? std::optional{Footprint{.row_bytes = stride, .required_bytes = total, .block_bytes = block.bytes, .component = component, .channels = channels}}
               : std::nullopt;
}

auto Compute_harness::texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial, NSUInteger bytes_per_row) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const auto layout = initial.empty() ? std::nullopt : footprint(extent, format, bytes_per_row);
        const bool upload = initial.empty() ? bytes_per_row == 0 : layout && layout->required_bytes <= initial.size();
        return require(nonempty(extent) && extent.depth == 1 && format != MTLPixelFormatInvalid && format != MTLPixelFormatUnspecialized,
            Compute_failure::texture,
            "Expected a nonempty 2D texture with a concrete format")
            .and_then([&] { return require(upload, Compute_failure::texture, "Initial image has an invalid size or row stride"); })
            .and_then([&] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = usage;
                return present([device_ newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture");
            })
            .transform([&](id<MTLTexture> _Nonnull texture) {
                std::ranges::for_each(layout,
                    [&](const Footprint& image) { [texture replaceRegion:MTLRegionMake2D(0, 0, extent.width, extent.height) mipmapLevel:0 withBytes:initial.data() bytesPerRow:image.row_bytes]; });
                return texture;
            });
    }
}

auto Compute_harness::dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup, std::span<const Texture_binding> textures) const
    -> std::expected<void, Compute_error> {
    @autoreleasepool {
        const auto pipeline = require(nonempty(grid), Compute_failure::grid, "Dispatch grid must be nonempty")
                                  .and_then([this, entry] { return load_function(library_, entry); })
                                  .and_then([this, entry](id<MTLFunction> _Nonnull function) { return build_pipeline(device_, entry, function); });
        const auto group = pipeline.and_then([this, grid, threadgroup](id<MTLComputePipelineState> _Nonnull state) { return resolve_group(grid, device_, state, threadgroup); });
        const auto bound = group.and_then([this, bindings, textures](MTLSize) {
            return require(valid_bindings(device_, bindings, textures), Compute_failure::binding, "Expected valid shared buffers and textures on the dispatch device");
        });
        return bound.and_then([this, entry, grid, bindings, textures, &pipeline, &group] { return encode_dispatch(queue_, entry, *pipeline, grid, *group, bindings, textures); });
    }
}

auto rgba32f_pass(const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const std::array<float, 4>> input_pixels)
    -> std::vector<std::array<float, 4>> {
    constexpr auto format = MTLPixelFormatRGBA32Float;
    const id<MTLTexture> output = checked(harness.texture(extent, format, MTLTextureUsageShaderWrite));
    const id<MTLTexture> input = input_pixels.empty() ? nil : checked(harness.texture(extent, format, MTLTextureUsageShaderRead, std::as_bytes(input_pixels)));
    const std::array textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = input}};
    const auto active = std::span{textures}.first(input_pixels.empty() ? 1UZ : textures.size());
    const auto dispatched = harness.dispatch(entry, extent, buffers, std::nullopt, active);
    INFO(dispatched.error_or(Compute_error{}).detail);
    REQUIRE_THAT(dispatched, expected_value());
    return checked(harness.read_texture<std::array<float, 4>>(output, format));
}

auto assert_pixels(std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, double tolerance) -> void {
    REQUIRE(actual.size() == expected.size());
    std::ranges::for_each(std::views::zip(std::views::indices(actual.size()), actual, expected), [tolerance](const auto& pair) {
        const auto& [index, received, wanted] = pair;
        CAPTURE(index);
        CHECK_THAT(received, approx_vec(wanted, tolerance, 0.0));
    });
}

}
