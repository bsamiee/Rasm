#include "materials.h"

#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLTexture.h>
#include <simd/vector_types.h>

#include <cmath>
#include <cstddef>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/materials/interface_digest.h"
#include "graphics/scheduling/transients.hpp"
#include "library.hpp"
#include "preview.h"
#include "weathering/exposure.h"

using data::outcomes::each;
using graphics::materials::answered;
using graphics::materials::baked;
using graphics::materials::borrowed;
using graphics::materials::encoded;
using graphics::materials::Library;
using graphics::materials::Node;
using graphics::materials::Program;
using graphics::materials::stage_kernel;
using graphics::materials::weathering_stage;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::required;
using graphics::scheduling::texture;
using graphics::scheduling::viewed;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [INPUTS]

auto validate_node(const Library& library, const material_node& node, std::size_t index) -> std::expected<void, Failure> {
    const auto stage = library.listing(node.stage);
    const auto record = viewed(static_cast<const std::byte*>(node.record), node.size);
    const auto varying = viewed(node.varying, node.varying_count);
    const auto refused = [&](const std::string& reason) { return failure(Cause::invalid, std::string{node.stage} + ": " + reason); };

    const auto limits = [&] -> std::expected<void, Failure> {
        const auto found = graphics::materials::broken(*stage, record, varying);
        return found ? refused(std::format("{} leaves its limits {} to {} or varies as another type", found->path, found->least, found->most)) : std::expected<void, Failure>{};
    };
    return !stage                                           ? failure(Cause::missing, std::string{node.stage} + " is in no opened listing")
           : node.before > index || node.second > index     ? refused("reads a surface formed after it")
           : stage->size != record.size()                   ? refused("the record holds " + std::to_string(record.size()) + " bytes and the shader reads " + std::to_string(stage->size))
           : (stage->surfaces == 2U) != (node.second != 0U) ? refused(stage->surfaces == 2U ? "takes a second surface" : "takes one surface")
           : varying.size() != node.varying_count || viewed(node.entries, node.entry_count).size() != node.entry_count ? refused("has no storage for its controls or entries")
                                                                                                                       : library.controls(*stage, varying).and_then(limits);
}

}

// --- [PROGRAM_COMPILATION]

auto graphics::materials::library_of(const material_program& program) -> const Library& { return *program.state->library; }

auto graphics::materials::compile_program(const Library& library, std::vector<Node> nodes, std::size_t formed, id _Nullable backing)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, Failure> {
    const auto supported = [&](const Node& node) -> std::expected<void, Failure> {
        const auto bound = [&](const material_varying& control) {
            const auto& field = control.field;
            return field.kind == material_field_kind_image ? library.accepts(borrowed(field.image), MTLTextureUsageShaderRead) : field.image == nullptr;
        };
        const auto local = [](const material_varying& control) static { return control.offset == offsetof(material_weathering, burnish) && control.lanes == 1U; };
        return !std::ranges::all_of(node.varying, bound)           ? failure(Cause::invalid, node.stage + " requires a readable 2D texture on the library device for each image field")
               : node.stage != weathering_stage                    ? std::expected<void, Failure>{}
               : node.record.size() != sizeof(material_weathering) ? failure(Cause::invalid, "incompatible weathering record")
               : !std::ranges::all_of(node.varying, local)         ? failure(Cause::unsupported, "weathering measures the whole surface with one set of process controls. Only burnish may vary")
                                                                   : std::expected<void, Failure>{};
    };
    const auto prepare = [&] {
        return library.machine->pipelines().prepare(
            nodes | std::views::transform([](const Node& node) static { return stage_kernel(node.stage, !node.varying.empty()); }) | std::ranges::to<std::vector>());
    };
    return each(nodes, supported).and_then(prepare).transform([&] {
        return std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>{new material_program{std::make_shared<const Program>(library, std::move(nodes), formed, backing)}};
    });
}

// --- [INTERFACE]

auto material_interface_digest() noexcept -> uint64_t { return materials_interface_digest; }

auto material_interface_resolve(uint64_t expected_digest) noexcept -> const material_interface* _Nullable {
#define MATERIAL_ADDRESS(name, ...) .name = material_##name,
    static constexpr material_interface functions{MATERIAL_OPERATIONS(MATERIAL_ADDRESS)};
#undef MATERIAL_ADDRESS
    return expected_digest == materials_interface_digest ? &functions : nullptr;
}

// --- [ERRORS]

auto material_error_message_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto material_error_place_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->place.c_str() : ""; }

auto material_error_destroy(const material_error* _Nullable error) noexcept -> void { std::default_delete<const material_error>{}(error); }

// --- [LIBRARY]

auto material_library_open(uint64_t interface_digest,
    void* device,
    const material_shaders* shaders,
    size_t count,
    const char* _Nullable archives,
    material_library* _Nullable* _Nonnull library,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        const auto opened = [&](std::unique_ptr<graphics::scheduling::Machine> machine) {
            return required([gpu newMTL4CommandQueue], nil, "the device opened no command queue").and_then([&](id<MTL4CommandQueue> queue) {
                auto made = std::make_shared<Library>(std::move(machine), queue);
                return each(viewed(shaders, count), [&](const material_shaders& source) { return made->open(source); }).and_then([&] { return made->describe(); }).transform([&] {
                    *library = std::make_unique<material_library>(std::move(made)).release();
                });
            });
        };
        const auto* const kept = archives;
        return interface_digest != material_interface_digest()
                   ? failure(Cause::unsupported, "the caller was built against another version of materials.h")
                   : graphics::scheduling::Pipelines::open(gpu, kept != nullptr ? kept : "", interface_digest).and_then(graphics::scheduling::Machine::open).and_then(opened);
    }));
}

auto material_library_stages_read(const material_library* library, const material_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    *stages = library->state->stages.data();
    return library->state->stages.size();
}

auto material_library_parts_read(const material_library* library, const material_stage* _Nullable* _Nonnull parts) noexcept -> size_t {
    *parts = library->state->parts.data();
    return library->state->parts.size();
}

auto material_library_channels_read(const material_library* library, const material_channel* _Nullable* _Nonnull channels) noexcept -> size_t {
    *channels = library->state->channels.data();
    return library->state->channels.size();
}

auto material_library_usage_read(const material_library* library) noexcept -> material_usage {
    const auto [longest, seconds, peak] = library->state->machine->usage();
    return {.longest = longest, .seconds = seconds, .peak = peak};
}

auto material_library_destroy(material_library* _Nullable library) noexcept -> void { std::default_delete<material_library>{}(library); }

// --- [PROGRAM]

auto material_program_create(material_library* library, const material_graph* graph, material_program* _Nullable* _Nonnull program, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto nodes = viewed(graph->nodes, graph->count);
        const auto prepare = [&] {
            return graphics::materials::compile_program(
                *library->state, nodes | std::views::transform(graphics::materials::kept) | std::ranges::to<std::vector>(), graph->formed > 0U ? graph->formed : nodes.size())
                .transform([&](auto compiled) { *program = compiled.release(); });
        };
        return graph->formed > nodes.size() || !std::in_range<std::uint32_t>(nodes.size())
                   ? failure(Cause::invalid, "the node count or relief source is outside the graph")
                   : each(std::views::indices(nodes.size()), [&](std::size_t index) { return validate_node(*library->state, nodes[index], index); }).and_then(prepare);
    }));
}

auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->state->surfaces.graph; }

auto material_program_bake(material_program* program, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] { return baked(*program, *bake); }));
}

auto material_program_encode(material_program* program, void* command_buffer, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] { return encoded(*program, *bake, (__bridge id<MTLCommandBuffer>)command_buffer); }));
}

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
            const auto whole = MTLRegionMake2D(0U, 0U, width, height);
            const auto row = width * sizeof(simd_float4);
            void* const destination = values;
            const auto result = viewed(static_cast<std::byte*>(destination), count * sizeof(packed_float4));
            const material_plane plane{.texture = (__bridge void*)output, .property = property};
            const material_bake bake{
                .domain =
                    {.positions = (__bridge void*)positions,
                        .width = static_cast<std::uint32_t>(width),
                        .height = static_cast<std::uint32_t>(height),
                        .across = metal_wrap_mode_code_clamp,
                        .down = metal_wrap_mode_code_clamp},
                .planes = &plane,
                .plane_count = 1U,
            };
            return each(std::views::indices(1U + (count - 1U) / held.size()), [&](std::size_t index) {
                const auto first = index * held.size();
                const auto size = std::min(held.size(), count - first);
                const auto batch = viewed(points, count).subspan(first, size);
                std::ranges::transform(batch, held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
                std::ranges::fill(std::span{held}.subspan(size), simd_float4{});
                [positions replaceRegion:whole mipmapLevel:0U withBytes:held.data() bytesPerRow:row];
                return baked(*program, bake, footprint).transform([&] {
                    [output getBytes:held.data() bytesPerRow:row fromRegion:whole mipmapLevel:0U];
                    std::ranges::copy(std::as_bytes(std::span{held}.first(size)), result.subspan(first * sizeof(packed_float4)).begin());
                });
            });
        };
        const auto raster_field = [](const material_field& field) static {
            return field.kind == material_field_kind_cavity || field.kind == material_field_kind_curvature || (field.kind == material_field_kind_identity && field.property == material_property_region)
                   || (field.kind == material_field_kind_image && (field.space == material_field_space_raster || field.scale <= 0.0F));
        };
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
               : std::ranges::contains(program->state->surfaces.nodes, weathering_stage, &Node::stage)
                       || std::ranges::any_of(program->state->fields(material_field_kind_cavity, material_field_kind_curvature, material_field_kind_identity, material_field_kind_image), raster_field)
                   ? failure(Cause::unsupported, "the program needs a prepared raster for its measurements or field coordinates")
                   : image().and_then([&](id<MTLTexture> positions) { return image().and_then([&](id<MTLTexture> output) { return measured(positions, output); }); });
    }));
}

auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }
