#include "atlas.h"

#import <Metal/MTLTexture.h>
#import <Metal/MTLTypes.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "geometry/meshes/scene.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/transients.hxx"
#include "library.hxx"
#include "records.hxx"

using data::outcomes::each;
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
    std::vector<imaging_continuation> continuations;
    float pitch;
    std::uint32_t reach;
};

namespace graphics::materials {
namespace {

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
    case mesh_status_unsupported:
        return Cause::unsupported;
    case mesh_status_done:
    case mesh_status_failed:
        return Cause::failed;
    }
    __builtin_verbose_trap("graphics::materials", "a mesh status outside its cases");
}

auto settled(mesh_status status) -> std::expected<void, Failure> {
    return status == mesh_status_done ? std::expected<void, Failure>{} : failure(cause_of(status), std::format("the mesh cannot be laid flat: {}", mesh_status_describe(status)));
}

auto filled(const mesh_atlas& atlas, const mesh_raster& raster, id<MTLTexture> positions, id<MTLTexture> charts) -> std::expected<void, Failure> {
    constexpr auto lines = 256U;
    const auto most = std::size_t{raster.width} * std::min(lines, raster.height);
    std::vector<packed_float4> places(most);
    std::vector<std::uint32_t> names(most);
    const auto band = [&](std::uint32_t first) {
        const mesh_window window{.y = first, .width = raster.width, .height = std::min(lines, raster.height - first)};
        const mesh_places texels{.atlas = &atlas, .window = window};
        return settled(mesh_sites_read(&texels, mesh_space_body, {}, nullptr, nullptr, nullptr, names.data(), places.data(), nullptr, nullptr, nullptr, nullptr)).transform([&] {
            const auto read = std::size_t{window.width} * window.height;
            fill(positions, std::as_bytes(std::span{places}.first(read)), first);
            fill(charts, std::as_bytes(std::span{names}.first(read)), first);
        });
    };
    return each(std::views::indices(raster.height) | std::views::stride(lines), band);
}

auto continued(const mesh_atlas& atlas, const mesh_raster& raster) -> std::expected<std::vector<imaging_continuation>, Failure> {
    const mesh_window whole{.x = 0U, .y = 0U, .width = raster.width, .height = raster.height};
    std::vector<mesh_continuation> rows{};
    std::size_t count{};
    return settled(mesh_atlas_continue(&atlas, &whole, nullptr, nullptr, nullptr, nullptr, 0U, &count))
        .and_then([&] {
            rows.resize(count);
            return settled(mesh_atlas_continue(&atlas, &whole, nullptr, nullptr, rows.data(), nullptr, rows.size(), &count));
        })
        .transform([&] { return rows | std::views::transform([](const mesh_continuation& row) static { return std::bit_cast<imaging_continuation>(row); }) | std::ranges::to<std::vector>(); });
}

auto opened(const Library& library, const mesh_body& mesh, const mesh_raster& raster) -> std::expected<std::unique_ptr<material_atlas>, Failure> {
    std::unique_ptr<mesh_shape, std::constant_wrapper<mesh_shape_destroy>> shape{};
    std::unique_ptr<mesh_atlas, std::constant_wrapper<mesh_atlas_destroy>> atlas{};
    float pitch{};
    const auto side = library.longest_side();
    const auto sized = [&](MTLPixelFormat format) {
        return scheduling::texture(
            library.queue->memory(), Shape{.format = format, .extent = MTLSizeMake(raster.width, raster.height, 1U), .usage = MTLTextureUsageShaderRead}, MTLResourceStorageModeShared);
    };
    const bool fits = raster.width > 0U && raster.height > 0U && std::max(raster.width, raster.height) <= side;
    return (fits ? std::expected<void, Failure>{}
                 : failure(Cause::invalid, std::format("an atlas of {} by {} texels has no place on this GPU, which takes 1 to {} a side", raster.width, raster.height, side)))
        .and_then([&] {
            return mesh.coordinates != nullptr ? settled(mesh_shapes_create(&mesh, 1U, nullptr, nullptr, nullptr, std::out_ptr(shape)))
                                               : failure(Cause::invalid, "the mesh has no texture coordinates to lay it flat by");
        })
        .and_then([&] { return settled(mesh_atlas_create(shape.get(), &raster, nullptr, nullptr, &pitch, std::out_ptr(atlas))); })
        .and_then([&] { return sized(MTLPixelFormatRGBA32Float); })
        .and_then([&](id<MTLTexture> positions) {
            return sized(MTLPixelFormatR32Uint).and_then([&](id<MTLTexture> charts) {
                return filled(*atlas, raster, positions, charts).and_then([&] { return continued(*atlas, raster); }).transform([&](std::vector<imaging_continuation> rows) {
                    return std::make_unique<material_atlas>(positions, charts, std::move(rows), pitch, raster.reach);
                });
            });
        });
}

}

extern "C" auto material_atlas_create(
    const material_library* library, const mesh_body* mesh, const mesh_raster* raster, material_atlas* _Nullable* _Nonnull atlas, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return on_device(*library).and_then([&](const Library& held) { return opened(held, *mesh, *raster); }).transform([&](std::unique_ptr<material_atlas> made) { *atlas = made.release(); });
    }));
}

extern "C" auto material_atlas_domain_read(const material_atlas* atlas) noexcept -> material_domain {
    return {
        .placement = {.texel = atlas->pitch, .turn = {0.0F, 0.0F, 0.0F, 1.0F}},
        .positions = static_cast<decltype(material_domain::positions)>(atlas->positions),
        .charts = static_cast<decltype(material_domain::charts)>(atlas->charts),
        .continuations = atlas->continuations.data(),
        .continuation_count = atlas->continuations.size(),
        .width = static_cast<std::uint32_t>(atlas->positions.width),
        .height = static_cast<std::uint32_t>(atlas->positions.height),
        .across = shading_texture_wrap_clamp,
        .down = shading_texture_wrap_clamp,
        .padding = atlas->reach,
    };
}

extern "C" auto material_atlas_destroy(material_atlas* _Nullable atlas) noexcept -> void { const std::unique_ptr<material_atlas> held{atlas}; }

}

#pragma clang assume_nonnull end
