#include "library.hpp"

#include <algorithm>
#include <bit>
#include <functional>
#include <map>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {

// --- [LIBRARIES]

auto catalog_of(const material_library& library) -> std::shared_ptr<const Catalog> { return library.catalog; }

auto host_of(const material_library& library) -> std::shared_ptr<const void> { return library.state; }

auto on_device(const material_library& library) -> std::expected<std::reference_wrapper<const Library>, Failure> {
    return library.state != nullptr ? std::expected<std::reference_wrapper<const Library>, Failure>{*library.state} : failure(Cause::unsupported, "the library was opened without a device");
}

auto Library::loss_of(std::string_view stage) const -> Material_loss {
    const auto found = losses.find(stage);
    return found != losses.end() ? found->second : material_loss_none;
}

auto Library::found_losses() const -> std::map<std::string, Material_loss, std::less<>> {
    return catalog->records | std::views::transform([this](const Definition& stage) { return std::pair{stage.name, measured_loss(stage.name)}; }) | std::views::filter([](const auto& found) static {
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

auto Library::rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool {
    return texture == nil
               ? mask == 0U
               : mask != 0U && std::bit_width(mask) <= material_texel_rows && accepts(texture, usage, MTLDataTypeFloat, MTLTextureType2DArray)
                     && (texture.pixelFormat == MTLPixelFormatRGBA32Float || texture.pixelFormat == MTLPixelFormatRGBA16Float) && texture.arrayLength >= static_cast<std::size_t>(std::popcount(mask));
}

}
