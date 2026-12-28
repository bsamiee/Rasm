#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/pixel_format.h"
#include "graphics/scheduling/transients.hxx"
#include "library.hxx"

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
    const auto formed = listed.stages | std::views::filter([](const Definition* held) static { return held->role != material_role_field; }) | std::ranges::to<std::vector>();
    const auto differs = [&] { return failure(Cause::unsupported, (formed.empty() ? listed.stages : formed).front()->name + ": the listing and shader library use different layouts"); };
    return !listed.stages.empty() && ![holder.functionNames containsObject:layout] ? differs() : each(formed, stage);
}

}

// --- [LIBRARY]

auto opened(id<MTL4CommandQueue> _Nullable queue, std::span<const material_shaders> sources, scheduling::Opening opening) -> std::expected<std::unique_ptr<material_library>, Failure> {
    const auto catalog = std::make_shared<Catalog>();
    const auto described = [&] { return catalog->describe(); };
    const auto portable = [&] {
        return each(sources, [&](const material_shaders& source) { return catalog->read(source).transform([](const Listed&) static {}); }).and_then(described).transform([&] {
            return std::make_unique<material_library>(catalog, nullptr);
        });
    };
    const auto native = [&](id<MTL4CommandQueue> through) {
        const id<MTLDevice> device = through.device;
        std::vector<id<MTLLibrary>> holders{};
        const auto add = [&](const material_shaders& source) {
            return scheduling::library_of(device, {.path = source.path, .bytes = source.bytes, .size = source.size}).and_then([&](id<MTLLibrary> holder) {
                return catalog->read(source).and_then([&](const Listed& held) { return matched(holders, holder, held); }).transform([&] { holders.push_back(holder); });
            });
        };
        const auto open = [&] {
            const auto paths = sources
                               | std::views::transform([](const material_shaders& source) static { return std::filesystem::path{source.path != nullptr ? source.path : ""}; })
                               | std::ranges::to<std::vector>();
            opening.libraries = holders;
            opening.library_paths = paths;
            return scheduling::Queue::open(through, opening);
        };
        return each(sources, add).and_then(described).and_then(open).transform([&](std::shared_ptr<scheduling::Queue> held) {
            return std::make_unique<material_library>(catalog, std::make_shared<const Library>(catalog, std::move(held)));
        });
    };
    return queue != nil ? native(queue) : portable();
}

auto Library::stride(const std::string& kernel, NSUInteger slot) const -> std::size_t {
    NSString* const name = @(kernel.c_str());
    NSArray<id<MTLBinding>>* const none = @[];
    const id<MTLLibrary> holder = queue->library(kernel);
    NSArray<id<MTLBinding>>* const bindings = holder != nil ? [holder reflectionForFunctionWithName:name].bindings : none;
    const auto at = [bindings indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) {
        return held.type == MTLBindingTypeBuffer && held.index == slot;
    }];
    return at != NSNotFound && at < bindings.count ? static_cast<id<MTLBufferBinding>>(bindings[at]).bufferDataSize : 0U;
}

auto Library::measured_loss(const std::string& stage) const -> material_loss {
    constexpr auto places = 5U;
    const auto kernel = lost_kernel(stage);
    NSString* const name = @(kernel.c_str());
    const id<MTLLibrary> holder = queue->library(kernel);
    NSArray<id<MTLBinding>>* const bindings = [holder reflectionForFunctionWithName:name].bindings;
    const auto at = [bindings indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) {
        return held.used && held.type == MTLBindingTypeBuffer && held.index == places;
    }];
    return holder == nil ? material_loss_none : bindings != nil && at != NSNotFound ? material_loss_broken : material_loss_worn;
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

auto Library::longest_side() const -> std::uint32_t { return [device() supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U; }

auto Library::accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value, MTLTextureType type) const -> bool {
    const id<MTLTexture> held = texture;
    return held != nil && held.device == device() && held.textureType == type && !held.framebufferOnly && held.storageMode != MTLStorageModeMemoryless && pixel_type(held.pixelFormat) == value
           && value != MTLDataTypeNone && scheduling::grants(held, usage);
}

}
