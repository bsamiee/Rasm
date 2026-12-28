#include "atlas.h"

#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "geometry/meshes/scene.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/transients.hpp"
#include "library.hpp"
#include "records.hpp"

using data::outcomes::each;
using graphics::materials::on_device;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Shape;

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct material_atlas {
    id<MTLTexture> positions;
    id<MTLTexture> charts;
    material_domain domain;
};

namespace graphics::materials {
namespace {

struct Laid_mesh {
    std::unique_ptr<mesh_shape, std::constant_wrapper<mesh_shape_destroy>> shape{};
    std::unique_ptr<mesh_scene, std::constant_wrapper<mesh_scene_destroy>> scene{};
    std::unique_ptr<mesh_atlas, std::constant_wrapper<mesh_atlas_destroy>> atlas{};
    float pitch{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cause_of(mesh_status status) -> Cause {
    switch (status) {
    case mesh_status_invalid:
        return Cause::invalid;
    case mesh_status_missing:
        return Cause::missing;
    case mesh_status_out_of_memory:
        return Cause::out_of_memory;
    case mesh_status_cancelled:
        return Cause::cancelled;
    case mesh_status_done:
    case mesh_status_failed:
        return Cause::failed;
    }
    __builtin_verbose_trap("graphics::materials", "a mesh status outside its cases");
}

auto settled(mesh_status status) -> std::expected<void, Failure> {
    return status == mesh_status_done ? std::expected<void, Failure>{} : failure(cause_of(status), std::format("the mesh cannot be laid flat: {}", mesh_status_describe(status)));
}

auto laid(const mesh_body& mesh, const mesh_raster& raster) -> std::expected<Laid_mesh, Failure> {
    Laid_mesh made{};
    const auto placed = [&] {
        const mesh_placement placement{
            .shape = made.shape.get(),
            .frame = {.x = {1.0F, 0.0F, 0.0F}, .y = {0.0F, 1.0F, 0.0F}, .z = {0.0F, 0.0F, 1.0F}, .origin = {}},
            .identity = 0U,
            .shelters = 0U,
        };
        return settled(mesh_scene_create(&placement, 1U, nullptr, nullptr, nullptr, std::out_ptr(made.scene)));
    };
    return (mesh.coordinates != nullptr ? std::expected<void, Failure>{} : failure(Cause::invalid, "the mesh has no texture coordinates to lay it flat by"))
        .and_then([&] { return settled(mesh_shapes_create(&mesh, 1U, nullptr, nullptr, nullptr, std::out_ptr(made.shape))); })
        .and_then(placed)
        .and_then([&] { return settled(mesh_atlas_create(made.shape.get(), &raster, &made.pitch, std::out_ptr(made.atlas))); })
        .transform([&] { return std::move(made); });
}

auto filled(const Laid_mesh& mesh, const mesh_raster& raster, id<MTLTexture> positions, id<MTLTexture> charts) -> std::expected<void, Failure> {
    constexpr auto lines = 256U;
    const auto most = std::size_t{raster.width} * std::min(lines, raster.height);
    std::vector<mesh_site> sites(most);
    std::vector<packed_float4> places(most);
    std::vector<std::uint32_t> names(most);
    const auto band = [&](std::uint32_t index) {
        const auto first = index * lines;
        const mesh_window window{.x = 0U, .y = first, .width = raster.width, .height = std::min(lines, raster.height - first)};
        const auto count = std::size_t{window.width} * window.height;
        const auto region = MTLRegionMake2D(0U, first, window.width, window.height);
        return settled(mesh_atlas_sites_read(mesh.atlas.get(), &window, 0U, sites.data(), names.data()))
            .and_then([&] { return settled(mesh_sites_read(mesh.scene.get(), sites.data(), count, mesh_space_body, places.data(), nullptr, nullptr, nullptr)); })
            .transform([&] {
                [positions replaceRegion:region mipmapLevel:0U withBytes:places.data() bytesPerRow:raster.width * sizeof(packed_float4)];
                [charts replaceRegion:region mipmapLevel:0U withBytes:names.data() bytesPerRow:raster.width * sizeof(std::uint32_t)];
            });
    };
    return each(std::views::indices((raster.height + lines - 1U) / lines), band);
}

auto opened(const Library& library, const mesh_body& mesh, const mesh_raster& raster) -> std::expected<std::unique_ptr<material_atlas>, Failure> {
    const auto side = library.longest_side();
    const auto sized = [&](MTLPixelFormat format) {
        return scheduling::texture(
            library.queue->memory(), Shape{.format = format, .extent = MTLSizeMake(raster.width, raster.height, 1U), .usage = MTLTextureUsageShaderRead}, MTLResourceStorageModeShared);
    };
    const bool fits = raster.width > 0U && raster.height > 0U && std::max(raster.width, raster.height) <= side;
    return (fits ? std::expected<void, Failure>{}
                 : failure(Cause::invalid, std::format("an atlas of {} by {} texels has no place on this GPU, which takes 1 to {} a side", raster.width, raster.height, side)))
        .and_then([&] { return laid(mesh, raster); })
        .and_then([&](const Laid_mesh& flat) {
            return sized(MTLPixelFormatRGBA32Float).and_then([&](id<MTLTexture> positions) {
                return sized(MTLPixelFormatR32Uint).and_then([&](id<MTLTexture> charts) {
                    return filled(flat, raster, positions, charts).transform([&] {
                        return std::make_unique<material_atlas>(positions,
                            charts,
                            material_domain{
                                .placement = {.texel = flat.pitch, .turn = {.w = 1.0F}},
                                .positions = (__bridge void*)positions,
                                .charts = (__bridge void*)charts,
                                .width = raster.width,
                                .height = raster.height,
                                .across = metal_wrap_mode_code_clamp,
                                .down = metal_wrap_mode_code_clamp,
                                .padding = raster.reach,
                            });
                    });
                });
            });
        });
}

}
}

// --- [INTERFACE] -----------------------------------------------------------------------

auto material_atlas_create(
    const material_library* library, const mesh_body* mesh, const mesh_raster* raster, material_atlas* _Nullable* _Nonnull atlas, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return graphics::materials::answered(data::outcomes::borrowed(error), contain([&]() -> std::expected<void, Failure> {
        return on_device(*library)
            .and_then([&](const graphics::materials::Library& held) { return graphics::materials::opened(held, *mesh, *raster); })
            .transform([&](std::unique_ptr<material_atlas> made) { *atlas = made.release(); });
    }));
}

auto material_atlas_domain_read(const material_atlas* atlas) noexcept -> material_domain { return atlas->domain; }

auto material_atlas_destroy(material_atlas* _Nullable atlas) noexcept -> void { const std::unique_ptr<material_atlas> held{atlas}; }

#pragma clang assume_nonnull end
