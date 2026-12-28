#include "library.hpp"

#import <Metal/MTLTexture.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "baking/bake.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "fields/types.hpp"
#include "following.hpp"
#include "graphics/materials/interface_digest.h"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/lowering.h"
#include "interface.h"
#include "weathering/exposure.h"

using data::outcomes::each;
using graphics::materials::answered;
using graphics::materials::Built;
using graphics::materials::Library;
using graphics::materials::Node;
using graphics::materials::Program;
using graphics::materials::Refusal;
using graphics::materials::weathering_stage;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::texture;
using graphics::scheduling::viewed;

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

auto library_of(const material_program& program) -> const Library& { return *program.state->library; }

auto compile_program(const Library& library, Built made, id<NSObject> _Nullable backing) -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, Failure> {
    const auto measured = [](std::shared_ptr<const Program> program) static {
        const auto& graph = program->surfaces.graph;
        const auto fields = field_nodes(viewed(graph.fields, graph.field_count), surface_field_types);
        const auto varies = [&](const field_control& control) {
            const field_graph asked{
                .fields = fields.data(), .field_count = fields.size(), .controls = &control, .control_count = 1U, .added = surface_field_types.data(), .added_count = surface_field_types.size()
            };
            const field_storage nothing{};
            return control.offset != offsetof(material_weathering, burnish) && field_graph_lower(&asked, &nothing).bytes != 0U;
        };
        const auto even = [&](const Node& node) -> std::expected<void, Failure> {
            return node.stage == weathering_stage && std::ranges::any_of(node.made.controls, varies)
                       ? failure(Cause::unsupported, node.place + " follows a field that varies over the surface, and one storm meets all of it. Only burnish can. Shelter a part of it by its rain")
                       : std::expected<void, Failure>{};
        };
        return each(program->surfaces.nodes, even).transform([&] {
            return std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>{new material_program{std::move(program)}};
        });
    };
    return each(std::views::concat(made.nodes, made.fields), std::bind_front(shows, std::cref(library))).and_then([&] { return prepare(library, made.nodes); }).and_then([&] {
        return measured(std::make_shared<const Program>(library, std::move(made), backing));
    });
}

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

auto uploaded(const scheduling::Memory& memory, const Record_bytes& record) -> std::expected<id<MTLBuffer>, Failure> {
    return scheduling::buffer(memory, record.laid_size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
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

// --- [INTERFACE]

auto material_interface_digest() noexcept -> uint64_t { return materials_interface_digest; }

auto material_interface_resolve(uint64_t expected_digest) noexcept -> const material_interface* _Nullable {
#define MATERIAL_ADDRESS(name, ...) .name = material_##name,
    static constexpr material_interface functions{MATERIAL_OPERATIONS(MATERIAL_ADDRESS)};
#undef MATERIAL_ADDRESS
    return expected_digest == materials_interface_digest ? &functions : nullptr;
}

auto material_library_open(uint64_t interface_digest,
    void* _Nullable queue,
    const material_shaders* _Nullable shaders,
    size_t count,
    const char* _Nullable archives,
    material_library* _Nullable* _Nonnull library,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto* const kept = archives;
        return interface_digest != material_interface_digest()
                   ? failure(Cause::unsupported, "the caller was built against another version of the material headers")
                   : graphics::materials::opened((__bridge id<MTL4CommandQueue>)queue, viewed(shaders, count), kept != nullptr ? kept : "", interface_digest)
                         .transform([&](std::unique_ptr<material_library> made) { *library = made.release(); });
    }));
}

auto material_library_usage_read(const material_library* library) noexcept -> material_usage {
    const auto [longest, seconds, peak] = library->state != nullptr ? library->state->queue->usage() : scheduling_usage{};
    return {.longest = longest, .seconds = seconds, .peak = peak};
}

auto material_library_destroy(material_library* _Nullable library) noexcept -> void { std::default_delete<material_library>{}(library); }

// --- [COMPILED_PROGRAMS]

auto material_design_compile(const material_design* design,
    void* _Nullable const* _Nullable textures,
    size_t texture_count,
    void* _Nullable backing,
    material_program* _Nullable* _Nonnull program,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Refusal> {
        const auto* const library = static_cast<const Library*>(design->host.get());
        const auto compile = [&](Built made) {
            return graphics::materials::compile_program(*library, std::move(made), (__bridge id<NSObject>)backing)
                .transform([&](auto compiled) { *program = compiled.release(); })
                .transform_error([](Failure held) static { return Refusal{std::move(held)}; });
        };
        return library == nullptr ? std::expected<void, Refusal>{failure(Cause::unsupported, "the library was opened without a device")}
                                  : graphics::materials::bound(*design, viewed(textures, texture_count), texture_count).and_then(compile);
    }));
}

auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->state->surfaces.graph; }

auto material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        constexpr auto largest_batch = 1UZ << 16U;
        const auto capacity = std::clamp(count, 1UZ, largest_batch);
        const auto width = static_cast<std::size_t>(std::ceil(std::sqrt(static_cast<double>(capacity))));
        const auto height = (capacity + width - 1U) / width;
        const auto image = [&] { return texture(program->state->library->device(), {.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(width, height, 1U)}, MTLResourceStorageModeShared); };
        const auto measured = [&](id<MTLTexture> positions, id<MTLTexture> output) {
            std::vector<simd_float4> held(width * height);
            void* const destination = values;
            const auto result = viewed(static_cast<std::byte*>(destination), count * sizeof(packed_float4));
            const material_domain domain{
                .positions = (__bridge void*)positions,
                .width = static_cast<std::uint32_t>(width),
                .height = static_cast<std::uint32_t>(height),
                .across = metal_wrap_mode_code_clamp,
                .down = metal_wrap_mode_code_clamp
            };
            const material_plane plane{.texture = (__bridge void*)output, .lanes = {{.property = property}}};
            const material_window window{.planes = &plane, .plane_count = 1U};
            return material_bake::create(*program, {}, domain, {}, 1.0F, scheduling_pace_shared, footprint).and_then([&](const auto& bake) {
                return each(std::views::indices(1U + (count - 1U) / held.size()), [&](std::size_t index) {
                    const auto first = index * held.size();
                    const auto size = std::min(held.size(), count - first);
                    std::ranges::transform(viewed(points, count).subspan(first, size), held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
                    std::ranges::fill(std::span{held}.subspan(size), simd_float4{});
                    graphics::materials::fill(positions, std::as_bytes(std::span{held}));
                    return bake->write(window).transform([&] {
                        graphics::materials::read(output, std::as_writable_bytes(std::span{held}));
                        std::ranges::copy(std::as_bytes(std::span{held}.first(size)), result.subspan(first * sizeof(packed_float4)).begin());
                    });
                });
            });
        };
        const bool measures = program->state->measures("material_weathering", "material_shelter", "material_curvature", "material_edge", "material_identity", "field_picture");
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
               : measures ? failure(Cause::unsupported, "the program needs a prepared raster for its measurements or field coordinates")
                          : image().and_then([&](id<MTLTexture> positions) { return image().and_then([&](id<MTLTexture> output) { return measured(positions, output); }); });
    }));
}

auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }
