#include "library.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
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

auto Library::remembers(std::string_view stage) const -> bool {
    const auto flows = [](this const auto& self, const Definition& held) -> bool {
        return held.name == film_record || std::ranges::any_of(held.parts, [&](const Definition* _Nullable part) { return part != nullptr && self(*part); });
    };
    return loss_of(stage) != material_loss_none || catalog->record(stage).transform(flows).value_or(false);
}

auto Library::found_losses() const -> std::map<std::string, Material_loss, std::less<>> {
    return catalog->records | std::views::transform([this](const Definition& stage) { return std::pair{stage.name, measured_loss(stage.name)}; }) | std::views::filter([](const auto& found) static {
        return found.second != material_loss_none;
    }) | std::ranges::to<std::map<std::string, Material_loss, std::less<>>>();
}

// --- [PROGRAMS]

auto prepare(const Library& library, std::span<const Node> nodes) -> std::expected<void, Failure> {
    const auto loses = [&](const Node& node) { return library.loss_of(node.stage) != material_loss_none; };
    const bool losing = std::ranges::any_of(nodes, [&](const Node& node) { return library.remembers(node.stage); });
    const auto varied = [](const Node& node) static { return !node.made.controls.empty(); };
    const auto kernel = [&](std::string name, const Node& node) { return stage_kernel(std::move(name), varied(node), losing, absent_parts(library, node)); };
    auto made = nodes | std::views::transform([&](const Node& node) { return kernel(node.stage, node); }) | std::ranges::to<std::vector>();
    made.append_range(nodes | std::views::filter(loses) | std::views::transform([&](const Node& node) { return kernel(lost_kernel(node.stage), node); }));
    made.insert(made.end(), std::ranges::any_of(nodes, varied) ? 1U : 0U, stage_kernel("material_fields", false, losing));
    const auto entire = made | std::views::transform([](scheduling::Kernel held) static {
        std::ranges::find(held.constants, absent_constant, &scheduling::Constant::index)->value = 0U;
        return held;
    }) | std::ranges::to<std::vector>();
    const auto awaited =
        std::views::zip(made, entire) | std::views::filter([&](const auto& pair) { return !library.queue->built(std::get<1>(pair)); }) | std::views::keys | std::ranges::to<std::vector>();
    library.queue->begin(entire);
    library.queue->begin(made);
    return library.queue->prepare(awaited);
}

auto absent_parts(const Library& library, const Node& node) -> std::uint32_t {
    const auto definition = library.catalog->record(node.stage);
    const auto rests = [&](const Span_in_record& part) {
        const auto inside = [&](std::size_t offset) { return offset >= part.offset && offset < part.offset + part.size; };
        const auto named = [&](std::size_t offset) {
            return std::ranges::any_of(
                node.made.pictures, [&](const Picture_slot& slot) { return slot.at.list == 0U && offset - (slot.at.offset + offsetof(field_picture_slot, path)) < sizeof(void*); });
        };
        const auto supplied = [&](const auto& member) {
            const auto& [parameter, type] = member;
            const auto filled = [](const material_parameter& held) static { return (held.flags & material_parameter_flags_supplied) != 0U; };
            return parameter.offset == part.offset && type != nullptr && holds(*type, filled);
        };
        return std::ranges::all_of(std::views::iota(part.offset, part.offset + part.size), [&](std::size_t offset) { return node.made.record[offset] == std::byte{} || named(offset); })
               && std::ranges::none_of(node.made.controls, [&](const field_control& control) { return control.rows == 0U && inside(control.offset); })
               && std::ranges::none_of(std::views::zip(definition->parameters, definition->parts), supplied);
    };
    const auto parts = definition ? std::span{definition->omitted} : std::span<const Span_in_record>{};
    return std::ranges::fold_left(std::views::indices(parts.size()), 0U, [&](std::uint32_t held, std::size_t part) { return held | std::uint32_t{rests(parts[part])} << part; });
}

// --- [TEXTURES]

auto pictured(std::vector<Node> nodes) -> std::vector<Node> {
    const auto form_of = [](MTLTextureType type) static {
        return type == MTLTextureType3D ? field_picture_form_volume : type == MTLTextureType2DArray ? field_picture_form_layers : field_picture_form_single;
    };
    std::ranges::for_each(nodes, [&](Node& node) {
        std::ranges::for_each(node.made.pictures, [&](const Picture_slot& held) {
            auto slot = got<field_picture_slot>(node.made.at(held.at));
            const auto texture = borrowed(slot.texture);
            slot.form = texture != nil ? form_of(texture.textureType) : field_picture_form_single;
            put(node.made.at(held.at), slot);
        });
    });
    return nodes;
}

auto shows(const Library& library, const Node& node) -> std::expected<void, Failure> {
    const auto readable = [&](const Picture_slot& slot) {
        const auto texture = borrowed(got<field_picture_slot>(node.made.at(slot.at)).texture);
        return std::ranges::any_of(
            std::array{MTLTextureType2D, MTLTextureType2DArray, MTLTextureType3D}, [&](MTLTextureType type) { return library.accepts(texture, MTLTextureUsageShaderRead, MTLDataTypeFloat, type); });
    };
    const auto unread = std::ranges::find_if_not(node.made.pictures, readable);
    return unread == node.made.pictures.end() ? std::expected<void, Failure>{}
                                              : failure(Cause::invalid, unread->place + " needs a readable texture of numbers on the device of the library: a picture, an array of them or a volume");
}

auto uploaded(id<MTLDevice> device, const Record_bytes& record) -> std::expected<id<MTLBuffer>, Failure> {
    return scheduling::buffer(device, record.laid_size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
        const auto contents = scheduling::viewed(static_cast<std::byte*>(made.contents), made.length);
        record.lay(contents, made.gpuAddress);
        std::ranges::for_each(record.pictures, [&](const Picture_slot& held) {
            auto slot = got<field_picture_slot>(record.at(held.at));
            const auto texture = borrowed(slot.texture);
            slot.texture = texture != nil ? std::bit_cast<void*>(texture.gpuResourceID) : nullptr;
            slot.path = nullptr;
            put(contents.subspan(record.laid_at(held.at)), slot);
        });
        return made;
    });
}

auto Library::rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool {
    return texture == nil
               ? mask == 0U
               : mask != 0U && std::bit_width(mask) <= material_texel_rows && accepts(texture, usage, MTLDataTypeFloat, MTLTextureType2DArray)
                     && (texture.pixelFormat == MTLPixelFormatRGBA32Float || texture.pixelFormat == MTLPixelFormatRGBA16Float) && texture.arrayLength >= static_cast<std::size_t>(std::popcount(mask));
}

}
