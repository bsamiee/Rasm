#include <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>

#include "data/outcomes/traversal.hpp"
#include "graphics/emulation/formats.hpp"
#include "graphics/emulation/kernel.hpp"
#include "graphics/imaging/pixel_format.h"
#include "graphics/materials/library.hpp"
#include "layouts.h"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using graphics::emulation::Image_scalar;
using graphics::emulation::kernel_named;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::viewed;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr char own_listing[]{
#embed "rasm-materials-processor.json"
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto listing_of(const material_shaders& source) -> std::string {
    const auto stated = viewed(source.listing, source.listing_size);
    const auto beside = [&] {
        std::ifstream file{std::filesystem::path{source.path}.replace_extension(".json"), std::ios::binary};
        return std::string{std::istreambuf_iterator<char>{file}, {}};
    };
    return stated.empty() && source.path != nullptr ? beside() : std::string{std::from_range, stated};
}

auto compiled(const Listed& listed) -> std::expected<void, Failure> {
    return each(listed.stages | std::views::filter([](const Definition* stage) static { return stage->role != material_role_field; }), [](const Definition* stage) static {
        return kernel_named(stage->name) != nullptr ? std::expected<void, Failure>{} : failure(Cause::missing, stage->name + " is listed, and this library was built without it");
    });
}

auto level_rows(id<MTLTexture> texture, std::size_t length) {
    const auto& level = *texture.object()->image().level;
    return std::views::indices(level.height) | std::views::transform([&level, length](std::uint32_t row) {
#pragma clang unsafe_buffer_usage begin
        return std::span{static_cast<std::byte*>(level.first) + row * level.row, length};
#pragma clang unsafe_buffer_usage end
    });
}

}

// --- [LIBRARY]

auto opened(id<MTL4CommandQueue> _Nullable queue, std::span<const material_shaders> sources, const std::string& archives, std::uint64_t digest)
    -> std::expected<std::unique_ptr<material_library>, Failure> {
    const auto catalog = std::make_shared<Catalog>();
    const auto read = [&](std::string_view listing) { return catalog->read(listing).and_then(compiled); };
    return (queue == nil ? std::expected<void, Failure>{} : failure(Cause::unsupported, "this library forms surfaces on the processor and takes no queue"))
        .and_then([&] { return read({std::data(own_listing), std::size(own_listing)}); })
        .and_then([&] { return each(sources, [&](const material_shaders& source) { return read(listing_of(source)); }); })
        .and_then([&] { return catalog->describe(); })
        .and_then([&] { return scheduling::Queue::open(nil, {.archives = archives, .layout = digest}); })
        .transform([&](std::shared_ptr<scheduling::Queue> held) { return std::make_unique<material_library>(catalog, std::make_shared<const Library>(catalog, std::move(held))); });
}

auto Library::stride(const std::string& kernel, NSUInteger slot) const -> std::size_t {
    struct Layout {
        std::string_view kernel;
        std::size_t slot;
        std::size_t size;
    };

    static const auto layouts = [] {
        material_layouts sizes{};
        emulation::Bindings bindings{};
        bindings.buffers.front() = &sizes;
        const bool read = emulation::run(*kernel_named("material_layouts_read"), bindings);
        return std::array{
            Layout{.kernel = "material_placed", .slot = 4U, .size = read ? sizes.surface : 0U},
            Layout{.kernel = "material_placed", .slot = 7U, .size = read ? sizes.location : 0U},
            Layout{.kernel = "material_fields", .slot = 4U, .size = read ? sizes.sample : 0U}
        };
    }();
    const auto* const found = std::ranges::find_if(layouts, [&](const Layout& layout) { return layout.kernel == kernel && layout.slot == slot; });
    return found != layouts.end() ? found->size : 0U;
}

auto Library::measured_loss(const std::string& stage) const -> Material_loss {
    auto kind = material_loss_none;
    emulation::Bindings bindings{};
    bindings.buffers.front() = &kind;
    const auto* const told = kernel_named(stage + "_loss");
    return told != nullptr && emulation::run(*told, bindings) ? kind : material_loss_none;
}

// --- [TEXTURES]

auto Library::longest_side() const -> std::uint32_t { return pixel_maximum_texture_side; }

auto pixel_type(MTLPixelFormat format) -> MTLDataType {
    const auto read = [](const emulation::Texel_layout& layout) static {
        switch (layout.scalar) {
        case Image_scalar::float32:
        case Image_scalar::float16:
        case Image_scalar::unorm16:
        case Image_scalar::unorm8:
            return MTLDataTypeFloat;
        case Image_scalar::uint32:
        case Image_scalar::uint16:
        case Image_scalar::uint8:
            return MTLDataTypeUInt;
        case Image_scalar::int32:
        case Image_scalar::int16:
        case Image_scalar::int8:
            return MTLDataTypeInt;
        }
        __builtin_verbose_trap("Image_scalar", "an image holds a scalar of no kind");
    };
    return emulation::layout_of(static_cast<std::uint32_t>(format)).transform(read).value_or(MTLDataTypeNone);
}

auto texel_bytes(MTLPixelFormat format) -> std::size_t {
    return emulation::layout_of(static_cast<std::uint32_t>(format))
        .transform([](const emulation::Texel_layout& layout) static { return layout.lanes * emulation::scalar_size(layout.scalar); })
        .value_or(0U);
}

auto Library::accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value, MTLTextureType type) const -> bool {
    static_cast<void>(usage);
    const auto placed = [&] {
        const auto& memory = texture.object()->memory();
        const auto width = texture.object()->occupied().width;
        const auto aligned = std::bit_cast<std::uintptr_t>(memory.first) % emulation::scalar_size(texture.object()->image().scalar) == 0U;
        return memory.first != nullptr && aligned && memory.width > 0U && memory.height > 0U && memory.row >= width && memory.slice >= (memory.height - 1U) * memory.row + width;
    };
    return texture != nil && texture.textureType == type && value != MTLDataTypeNone && pixel_type(texture.pixelFormat) == value && placed();
}

auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count, MTLTextureSwizzleChannels channels) -> id<MTLTexture> _Nullable {
    return texture != nil ? id<MTLTexture>{texture.object()->view(first, count, channels)} : id<MTLTexture>{};
}

auto fill(id<MTLTexture> texture, std::span<const std::byte> texels) -> void {
    const auto length = texels.size() / texture.height;
    std::ranges::for_each(std::views::enumerate(level_rows(texture, length)), [&](const auto& entry) {
        const auto& [row, into] = entry;
        std::ranges::copy(texels.subspan(static_cast<std::size_t>(row) * length, length), into.begin());
    });
}

auto read(id<MTLTexture> texture, std::span<std::byte> texels) -> void {
    const auto length = texels.size() / texture.height;
    std::ranges::for_each(std::views::enumerate(level_rows(texture, length)), [&](const auto& entry) {
        const auto& [row, from] = entry;
        std::ranges::copy(from, texels.subspan(static_cast<std::size_t>(row) * length).begin());
    });
}

}

#pragma clang assume_nonnull end
