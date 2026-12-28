#include "library.hpp"

#include <bit>
#include <filesystem>
#include <format>
#include <functional>
#include <map>
#include <ranges>
#include <utility>

#include "data/outcomes/traversal.hpp"

using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::required;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto listing_of(const material_shaders& source) -> std::string {
    const auto stated = viewed(source.listing, source.listing_size);
    const auto* const located = source.path;
    const auto beside = [&] {
        NSData* const held = [NSData dataWithContentsOfURL:file_at(std::filesystem::path{located}.replace_extension(".json").string())];
        const auto bytes = viewed(static_cast<const char*>(held.bytes), held.length);
        return std::string{bytes.begin(), bytes.end()};
    };
    return !stated.empty() || located == nullptr ? std::string{stated.begin(), stated.end()} : beside();
}

auto shaders_of(id<MTLDevice> device, const material_shaders& source) -> std::expected<id<MTLLibrary>, Failure> {
    NSError* error = nil;
    const auto* const located = source.path;
    const auto data = viewed(static_cast<const std::byte*>(source.bytes), source.size);
    const auto made = located != nullptr ? [device newLibraryWithURL:file_at(located) error:&error]
                      : !data.empty()    ? [device newLibraryWithData:dispatch_data_create(data.data(), data.size(), nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error]
                                         : nil;
    return required<id<MTLLibrary>>(made, error, located != nullptr ? located : "a shader library held in memory", Cause::missing);
}

auto matched(std::span<const id<MTLLibrary>> before, id<MTLLibrary> holder, const Listed& listed) -> std::expected<void, Failure> {
    NSString* const layout = [@"layout_" stringByAppendingString:@(listed.digest.c_str())];
    const auto stage = [&](const Definition* held) -> std::expected<void, Failure> {
        NSString* const name = @(held->name.c_str());
        const auto earlier = std::ranges::find_if(before, [name](id<MTLLibrary> other) { return [other.functionNames containsObject:name]; });
        return ![holder.functionNames containsObject:name]                                    ? failure(Cause::missing, held->name + " is listed and absent from its shader library")
               : earlier != before.end() && ![(*earlier).functionNames containsObject:layout] ? failure(Cause::invalid, held->name + " already denotes a function in another shader library")
                                                                                              : std::expected<void, Failure>{};
    };
    const auto formed = listed.stages | std::views::filter([](const Definition* held) static { return held->role != material_role_field; });
    return !listed.stages.empty() && ![holder.functionNames containsObject:layout] ? failure(Cause::unsupported, listed.stages.front()->name + ": the listing and shader library use different layouts")
                                                                                   : each(formed, stage);
}

}

// --- [LIBRARIES]

auto catalog_of(const material_library& library) -> std::shared_ptr<const Catalog> { return library.catalog; }

auto host_of(const material_library& library) -> std::shared_ptr<const void> { return library.state; }

auto on_device(const material_library& library) -> std::expected<std::reference_wrapper<const Library>, Failure> {
    return library.state != nullptr ? std::expected<std::reference_wrapper<const Library>, Failure>{*library.state} : failure(Cause::unsupported, "the library was opened without a device");
}

auto opened(id<MTL4CommandQueue> _Nullable queue, std::span<const material_shaders> sources, const std::string& archives, std::uint64_t digest)
    -> std::expected<std::unique_ptr<material_library>, Failure> {
    const auto catalog = std::make_shared<Catalog>();
    const auto listed = [&](const material_shaders& source) { return catalog->read(listing_of(source)); };
    const auto described = [&] { return catalog->describe(); };
    const auto portable = [&] {
        return each(sources, [&](const material_shaders& source) { return listed(source).transform([](const Listed&) static {}); }).and_then(described).transform([&] {
            return std::make_unique<material_library>(catalog, nullptr);
        });
    };
    const auto native = [&] {
        std::vector<id<MTLLibrary>> holders{};
        const auto add = [&](const material_shaders& source) {
            return shaders_of(queue.device, source).and_then([&](id<MTLLibrary> holder) {
                return listed(source).and_then([&](const Listed& held) { return matched(holders, holder, held); }).transform([&] { holders.push_back(holder); });
            });
        };
        const auto open = [&] { return scheduling::Queue::open(queue, {.libraries = holders, .archives = archives, .layout = digest}); };
        return each(sources, add).and_then(described).and_then(open).transform([&](std::shared_ptr<scheduling::Queue> held) {
            return std::make_unique<material_library>(catalog, std::make_shared<const Library>(catalog, std::move(held)));
        });
    };
    return queue != nil ? native() : portable();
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

auto Library::loss_of(std::string_view stage) const -> Material_loss {
    const auto found = losses.find(stage);
    return found != losses.end() ? found->second : material_loss_none;
}

auto Library::found_losses() const -> std::map<std::string, Material_loss, std::less<>> {
    constexpr auto places = 5U;
    const auto moves = [](id<MTLLibrary> holder, const std::string& name) static {
        NSArray<id<MTLBinding>>* const bindings = [holder reflectionForFunctionWithName:@(name.c_str())].bindings;
        const auto at = [bindings indexOfObjectPassingTest:^BOOL(id<MTLBinding> held, NSUInteger, BOOL*) {
            return held.used && held.type == MTLBindingTypeBuffer && held.index == places;
        }];
        return bindings != nil && at != NSNotFound;
    };
    const auto loss = [&](const Definition& stage) {
        const auto name = lost_kernel(stage.name);
        const id<MTLLibrary> holder = queue->library(name);
        return std::pair{stage.name, holder == nil ? material_loss_none : moves(holder, name) ? material_loss_broken : material_loss_worn};
    };
    return catalog->records | std::views::transform(loss) | std::views::filter([](const auto& found) static {
        return found.second != material_loss_none;
    }) | std::ranges::to<std::map<std::string, Material_loss, std::less<>>>();
}

// --- [PROGRAMS]

auto kernels_of(const Library& library, std::span<const Node> nodes) -> std::vector<scheduling::Kernel> {
    const auto loses = [&](const Node& node) { return library.loss_of(node.stage) != material_loss_none; };
    const bool losing = std::ranges::any_of(nodes, loses);
    const auto varied = [](const Node& node) static { return !node.made.controls.empty(); };
    auto made = nodes | std::views::transform([=](const Node& node) { return stage_kernel(node.stage, varied(node), losing); }) | std::ranges::to<std::vector>();
    made.append_range(nodes | std::views::filter(loses) | std::views::transform([=](const Node& node) { return stage_kernel(lost_kernel(node.stage), varied(node), losing); }));
    made.insert(made.end(), std::ranges::any_of(nodes, varied) ? 1U : 0U, stage_kernel("material_fields", false, losing));
    return made;
}

// --- [TEXTURES]

auto file_at(const std::string& path) -> NSURL* {
    NSString* const located = @(path.c_str());
    return [NSURL fileURLWithPath:located];
}

auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count, MTLTextureSwizzleChannels channels) -> id<MTLTexture> _Nullable {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(first, count) slices:NSMakeRange(0U, 1U) swizzle:channels];
}

auto fill(id<MTLTexture> texture, std::span<const std::byte> texels) -> void {
    [texture replaceRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:texels.size() / texture.height];
}

auto read(id<MTLTexture> texture, std::span<std::byte> texels) -> void {
    [texture getBytes:texels.data() bytesPerRow:texels.size() / texture.height fromRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U];
}

auto Library::longest_side() const -> std::uint32_t { return [device() supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U; }

auto Library::accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value, MTLTextureType type) const -> bool {
    return texture != nil && texture.device == device() && texture.textureType == type && !texture.framebufferOnly && texture.storageMode != MTLStorageModeMemoryless
           && pixel_type(texture.pixelFormat) == value && value != MTLDataTypeNone && (texture.usage == MTLTextureUsageUnknown || (texture.usage & usage) == usage);
}

auto Library::rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool {
    return texture == nil
               ? mask == 0U
               : mask != 0U && std::bit_width(mask) <= material_texel_rows && accepts(texture, usage, MTLDataTypeFloat, MTLTextureType2DArray)
                     && (texture.pixelFormat == MTLPixelFormatRGBA32Float || texture.pixelFormat == MTLPixelFormatRGBA16Float) && texture.arrayLength >= static_cast<std::size_t>(std::popcount(mask));
}

}
