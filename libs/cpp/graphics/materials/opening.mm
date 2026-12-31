#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#import <Foundation/NSArray.h>
#import <Foundation/NSRange.h>
#import <Foundation/NSString.h>
#import <Metal/Metal.h>

#include "data/outcomes/traversal.hxx"
#include "graphics/materials/processor/layouts.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/pixel_format.h"

#include "catalog.hxx"
#include "library.h"
#include "library.hxx"
#include "stage.h"

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto matched(std::span<const id<MTLLibrary>> before, id<MTLLibrary> holder, const Listed& listed) -> std::expected<void, Failure> {
    NSString* const digest = @(listed.digest.c_str());
    NSString* const layout = [@"layout_" stringByAppendingString:digest];
    const auto stage = [&](const Definition* held) -> std::expected<void, Failure> {
        NSString* const name = @(held->name.c_str());
        const auto earlier = std::ranges::find_if(before, [name](id<MTLLibrary> other) { return [other.functionNames containsObject:name]; });
        return ![holder.functionNames containsObject:name]                                    ? failure(Cause::missing, held->name + " is listed and absent from its shader library")
               : earlier != before.end() && ![(*earlier).functionNames containsObject:layout] ? failure(Cause::invalid, held->name + " already denotes a function in another shader library")
                                                                                              : std::expected<void, Failure>{};
    };
    auto formed = listed.stages | std::views::filter([](const Definition* held) static { return held->role != material_role_field; });
    const auto differs = [&] { return failure(Cause::unsupported, (formed.empty() ? listed.stages.front() : formed.front())->name + ": the listing and shader library use different layouts"); };
    return !listed.stages.empty() && ![holder.functionNames containsObject:layout] ? differs() : each(formed, stage);
}

}

// --- [LIBRARY]

auto opened(Catalog& catalog, id<MTL4CommandQueue> _Nullable queue, std::span<const material_source> sources, scheduling::Opening opening)
    -> std::expected<std::shared_ptr<scheduling::Queue>, Failure> {
    const auto listing = [&](const material_source& source) { return catalog.read(source); };
    const auto describe = [&] { return catalog.describe(); };
    const auto open = [&](id<MTL4CommandQueue> _Nonnull through) {
        const id<MTLDevice> device = through.device;
        std::vector<id<MTLLibrary>> holders{};
        holders.reserve(sources.size());
        const auto add = [&](const material_source& source) {
            return scheduling::library_of(device, source.shaders).and_then([&](id<MTLLibrary> holder) {
                return listing(source).and_then([&](const Listed& held) { return matched(holders, holder, held); }).transform([&] { holders.push_back(holder); });
            });
        };
        return each(sources, add).and_then(describe).and_then([&] {
            const auto paths =
                sources | std::views::transform([](const material_source& source) static { return std::filesystem::path{text_of(source.shaders.path)}; }) | std::ranges::to<std::vector>();
            opening.libraries = holders;
            opening.library_paths = paths;
            return scheduling::Queue::open(through, opening);
        });
    };
    const auto active = scheduling::filled(queue);
    return active ? open(*active) : each(sources, listing).and_then(describe).transform([] static { return std::shared_ptr<scheduling::Queue>{}; });
}

auto Library::layouts_of(const scheduling::Queue& queue) -> material_layouts {
    const auto bindings = [&](NSString* name) -> NSArray<id<MTLBinding>>* {
        const id<MTLLibrary> _Nullable holder = queue.library(std::string{text_of(name.UTF8String)});
        return holder != nil ? [holder reflectionForFunctionWithName:name].bindings : @[];
    };
    const auto stride = [](NSArray<id<MTLBinding>>* values, NSUInteger slot) static {
        const auto at = [values indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) {
            return held.type == MTLBindingTypeBuffer && held.index == slot;
        }];
        return at < values.count ? static_cast<std::uint32_t>(static_cast<id<MTLBufferBinding>>(values[at]).bufferDataSize) : 0U;
    };
    const auto placed = bindings(@"material_placed");
    return {.surface = stride(placed, 4U), .sample = stride(bindings(@"material_fields"), 4U), .location = stride(placed, 7U)};
}

// --- [TEXTURES]

auto pixel_type(MTLPixelFormat format) -> MTLDataType { return imaging_pixel_format_layout(format, MTLBlitOptionNone).sampled; }

auto texel_bytes(MTLPixelFormat format) -> std::size_t { return imaging_pixel_format_layout(format, MTLBlitOptionNone).block.bytes; }

auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count, MTLTextureSwizzleChannels channels) -> id<MTLTexture> _Nullable {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(first, count) slices:NSMakeRange(0U, 1U) swizzle:channels];
}

auto fill(id<MTLTexture> texture, std::span<const std::byte> texels, std::size_t from) -> void {
    const auto length = texture.width * texel_bytes(texture.pixelFormat);
    [texture replaceRegion:MTLRegionMake2D(0U, from, texture.width, texels.size() / length) mipmapLevel:0U withBytes:texels.data() bytesPerRow:length];
}

auto read(id<MTLTexture> texture, std::span<std::byte> texels) -> void {
    [texture getBytes:texels.data() bytesPerRow:texels.size() / texture.height fromRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U];
}

auto longest_side(const Library& library) -> std::uint32_t { return static_cast<std::uint32_t>(imaging_pixel_texture_maximum_width(library.device(), MTLTextureType2D)); }

auto accepts(const Library& library, id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value, MTLTextureType type) -> bool {
    const id<MTLTexture> held = texture;
    return held != nil && held.device == library.device() && held.textureType == type && !held.framebufferOnly && held.storageMode != MTLStorageModeMemoryless && pixel_type(held.pixelFormat) == value
           && value != MTLDataTypeNone && scheduling::grants(held, usage);
}

}
