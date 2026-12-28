#include "materials.h"

#import <Metal/MTLTexture.h>
#include <simd/vector_types.h>

#include <cmath>
#include <cstddef>

#include "baking/bake.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/materials/interface_digest.h"
#include "graphics/scheduling/transients.hpp"
#include "interface.h"
#include "library.hpp"
#include "weathering/exposure.h"

using data::outcomes::each;
using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::Built;
using graphics::materials::got;
using graphics::materials::Library;
using graphics::materials::Node;
using graphics::materials::Picture_slot;
using graphics::materials::Program;
using graphics::materials::Refusal;
using graphics::materials::stage_kernel;
using graphics::materials::weathering_stage;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::texture;
using graphics::scheduling::viewed;

// --- [PROGRAM_COMPILATION]

auto graphics::materials::library_of(const material_program& program) -> const Library& { return *program.state->library; }

auto graphics::materials::compile_program(const Library& library, Built made, id _Nullable backing)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, Failure> {
    const auto supported = [&](const Node& node) -> std::expected<void, Failure> {
        const auto readable = [&](const Picture_slot& slot) { return library.accepts(borrowed(got<field_picture_slot>(node.made.at(slot.at)).texture), MTLTextureUsageShaderRead); };
        const auto unread = std::ranges::find_if_not(node.made.pictures, readable);
        const auto local = [](const field_control& control) static { return control.offset == offsetof(material_weathering, burnish) && control.lanes == 1U && control.rows == 0U; };
        return unread != node.made.pictures.end() ? failure(Cause::invalid, unread->place + " needs a readable 2D texture on the device of the library")
               : node.stage == weathering_stage && !std::ranges::all_of(node.made.controls, local)
                   ? failure(Cause::unsupported, node.place + " measures the whole surface with one set of process controls. Only burnish follows a field")
                   : std::expected<void, Failure>{};
    };
    const auto prepare = [&] {
        return library.machine->pipelines().prepare(
            made.nodes | std::views::transform([](const Node& node) static { return stage_kernel(node.stage, !node.made.controls.empty()); }) | std::ranges::to<std::vector>());
    };
    return each(std::views::concat(made.nodes, made.fields), supported).and_then(prepare).transform([&] {
        return std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>{new material_program{std::make_shared<const Program>(library, std::move(made), backing)}};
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

// --- [LIBRARY]

auto material_library_open(uint64_t interface_digest,
    void* _Nullable device,
    const material_shaders* shaders,
    size_t count,
    const char* _Nullable archives,
    material_library* _Nullable* _Nonnull library,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto* const kept = archives;
        return interface_digest != material_interface_digest() ? failure(Cause::unsupported, "the caller was built against another version of the material headers")
                                                               : graphics::materials::opened((__bridge id<MTLDevice>)device, viewed(shaders, count), kept != nullptr ? kept : "", interface_digest)
                                                                     .transform([&](std::unique_ptr<material_library> made) { *library = made.release(); });
    }));
}

auto material_library_usage_read(const material_library* library) noexcept -> material_usage {
    const auto [longest, seconds, peak] = library->state != nullptr ? library->state->machine->usage() : decltype(library->state->machine->usage()){};
    return {.longest = longest, .seconds = seconds, .peak = peak};
}

auto material_library_destroy(material_library* _Nullable library) noexcept -> void { std::default_delete<material_library>{}(library); }

// --- [PROGRAM]

auto material_design_compile(const material_design* design,
    void* _Nullable const* _Nullable textures,
    size_t texture_count,
    void* _Nullable backing,
    material_program* _Nullable* _Nonnull program,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Refusal> {
        const auto* const library = static_cast<const Library*>(design->host.get());
        const auto compile = [&](Built made) {
            return graphics::materials::compile_program(*library, std::move(made), (__bridge id)backing)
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
        const bool measures = program->state->measures("material_weathering", "material_shelter", "material_curvature", "material_edge", "material_identity", "field_picture", "field_volume");
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
               : measures ? failure(Cause::unsupported, "the program needs a prepared raster for its measurements or field coordinates")
                          : image().and_then([&](id<MTLTexture> positions) { return image().and_then([&](id<MTLTexture> output) { return measured(positions, output); }); });
    }));
}

auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }
