#include <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <format>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/emulation/formats.hxx"
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/imaging/pixel_format.h"
#include "graphics/materials/catalog.hxx"
#include "graphics/materials/library.h"
#include "graphics/materials/library.hxx"
#include "graphics/materials/loss.h"
#include "graphics/materials/stage.h"
#include "graphics/scheduling/outcome.hxx"
#include "graphics/scheduling/queue.hxx"
#include "layouts.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using graphics::emulation::Image_scalar;
using graphics::emulation::kernel_named;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr char own_listing[]{
#embed "rasm-materials-processor.json"
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto native_beside(std::string_view stated) -> std::optional<std::string> {
#if defined(_WIN32)
    constexpr std::array<std::string_view, 2U> forms{"{}.dll", "lib{}.dll"};
#elif defined(__APPLE__)
    constexpr std::array<std::string_view, 4U> forms{"{}.dylib", "lib{}.dylib", "{}.so", "lib{}.so"};
#else
    constexpr std::array<std::string_view, 2U> forms{"{}.so", "lib{}.so"};
#endif
    const std::filesystem::path path{std::u8string{std::from_range, stated}};
    const auto stem = path.stem().string();
    const auto files = forms | std::views::transform([&](std::string_view form) { return path.parent_path() / std::vformat(form, std::make_format_args(stem)); }) | std::ranges::to<std::vector>();
    const auto found = std::ranges::find_if(files, [](const std::filesystem::path& file) static {
        std::error_code fault{};
        return std::filesystem::is_regular_file(file, fault);
    });
    return found != files.end() ? std::optional{found->string()} : std::nullopt;
}

auto matched(std::span<const id<MTLLibrary>> before, const id<MTLLibrary>& holder, const Listed& listed, bool same) -> std::expected<void, Failure> {
    const auto stage = [&](const Definition* held) -> std::expected<void, Failure> {
        const bool earlier = kernel_named(held->name) || std::ranges::any_of(before, [&](const id<MTLLibrary>& other) { return other.object()->kernel(held->name).has_value(); });
        return !holder.object()->kernel(held->name) ? failure(Cause::missing, held->name + " is listed and absent from its native library")
               : earlier && !same                   ? failure(Cause::invalid, held->name + " already denotes a kernel in another library")
                                                    : std::expected<void, Failure>{};
    };
    return each(listed.stages | std::views::filter([](const Definition* held) static { return held->role != material_role_field; }), stage);
}

auto level_rows(id<MTLTexture> texture, std::size_t length) {
    const auto& level = *texture.object()->image().level;
    const auto bytes = data::outcomes::borrowed(static_cast<std::byte*>(level.first), texture.object()->occupied().length);
    return std::views::indices(level.height) | std::views::transform([bytes, stride = level.row, length](std::uint32_t row) { return bytes.subspan(row * stride, length); });
}

}

// --- [LIBRARY]

auto opened(id<MTL4CommandQueue> _Nullable queue, std::span<const material_shaders> sources, scheduling::Opening opening) -> std::expected<std::unique_ptr<material_library>, Failure> {
    const auto catalog = std::make_shared<Catalog>();
    std::vector<id<MTLLibrary>> holders{};
    const auto add = [&](const material_shaders& source, const std::string& digest) {
        return catalog->read(source).and_then([&](const Listed& listed) {
            const auto native = source.path != nullptr ? native_beside(text_of(source.path)) : std::nullopt;
            const auto hold = [&](id<MTLLibrary> holder) { return matched(holders, holder, listed, listed.digest == digest).transform([&] { holders.push_back(holder); }); };
            return native ? scheduling::library_of(MTLCreateSystemDefaultDevice(), {.path = native->c_str(), .bytes = nullptr, .size = 0U}).and_then(hold) : std::expected<void, Failure>{};
        });
    };
    const auto open = [&] {
        opening.libraries = holders;
        return scheduling::Queue::open(nil, opening);
    };
    return (queue == nil ? std::expected<void, Failure>{} : failure(Cause::unsupported, "this library forms surfaces on the processor and takes no queue"))
        .and_then([&] { return catalog->read({.listing = std::data(own_listing), .listing_size = std::size(own_listing)}); })
        .and_then([&](const Listed& own) { return each(sources, [&](const material_shaders& source) { return add(source, own.digest); }); })
        .and_then([&] { return catalog->describe(); })
        .and_then(open)
        .transform([&](std::shared_ptr<scheduling::Queue> held) { return std::make_unique<material_library>(catalog, std::make_shared<const Library>(catalog, std::move(held))); });
}

auto Library::stride(const std::string& kernel, NSUInteger slot) const -> std::size_t {
    struct Layout {
        std::string_view kernel;
        std::size_t slot;
        std::size_t size;
    };

    [[clang::no_destroy]] static const auto layouts = [] {
        material_layouts sizes{};
        emulation::Bindings bindings{};
        bindings.buffers.front() = &sizes;
        const auto layout = kernel_named("material_layouts_read");
        const bool read = layout && emulation::run(*layout, bindings);
        return std::array{
            Layout{.kernel = "material_placed", .slot = 4U, .size = read ? sizes.surface : 0U},
            Layout{.kernel = "material_placed", .slot = 7U, .size = read ? sizes.location : 0U},
            Layout{.kernel = "material_fields", .slot = 4U, .size = read ? sizes.sample : 0U}
        };
    }();
    const auto* const found = std::ranges::find_if(layouts, [&](const Layout& layout) { return layout.kernel == kernel && layout.slot == slot; });
    return found != layouts.end() ? found->size : 0U;
}

auto Library::measured_loss(const std::string& stage) const -> material_loss {
    auto kind = material_loss_none;
    emulation::Bindings bindings{};
    bindings.buffers.front() = &kind;
    const auto kernel = stage + "_loss";
    const auto holder = queue->library(kernel);
    const auto told = holder != nil ? holder.object()->kernel(kernel) : std::nullopt;
    return told && emulation::run(*told, bindings) ? kind : material_loss_none;
}

// --- [TEXTURES]

auto Library::longest_side() const -> std::uint32_t { return imaging_pixel_maximum_texture_side; }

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

auto Library::accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage, MTLDataType value, MTLTextureType type) const -> bool {
    const auto placed = [&] {
        const auto& memory = texture.object()->memory();
        const auto width = texture.object()->occupied().width;
        const auto aligned = std::bit_cast<std::uintptr_t>(memory.first) % emulation::scalar_size(texture.object()->image().scalar) == 0U;
        return memory.first != nullptr && aligned && memory.width > 0U && memory.height > 0U && memory.row >= width && memory.slice >= (memory.height - 1U) * memory.row + width;
    };
    return texture != nil && texture.textureType == type && value != MTLDataTypeNone && pixel_type(texture.pixelFormat) == value && placed();
}

auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count, MTLTextureSwizzleChannels channels) -> id<MTLTexture> _Nullable {
    return texture != nil ? id<MTLTexture>{texture.object()->view(first, count, 0U, channels)} : id<MTLTexture>{};
}

auto fill(id<MTLTexture> texture, std::span<const std::byte> texels, std::size_t from) -> void {
    const auto length = texture.width * texel_bytes(texture.pixelFormat);
    std::ranges::for_each(std::views::enumerate(level_rows(texture, length) | std::views::drop(from) | std::views::take(texels.size() / length)), [&](const auto& entry) {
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
