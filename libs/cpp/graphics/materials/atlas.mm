#include "atlas.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "geometry/meshes/atlas.h"
#include "geometry/meshes/body.h"
#include "geometry/meshes/continuations.hxx"
#include "geometry/meshes/scene.h"
#include "graphics/imaging/relief/padding.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/textures.h"

#include "bake.h"
#include "library.h"
#include "library.hxx"
#include "records.hxx"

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

using data::outcomes::each;
using data::outcomes::require;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto cause_of(mesh_status status) -> Cause {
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

auto mesh_failure(mesh_status status) -> Failure { return {.cause = cause_of(status), .message = std::format("the mesh cannot be laid flat: {}", mesh_status_describe(status))}; }

auto settled(mesh_status status) -> std::expected<void, Failure> {
    return require(status == mesh_status_done, [status] { return std::unexpected{mesh_failure(status)}; });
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

auto opened(const Library& library, const mesh_body& mesh, const mesh_raster& raster) -> std::expected<std::unique_ptr<material_atlas>, Failure> {
    std::unique_ptr<mesh_shape, std::constant_wrapper<mesh_shape_destroy>> shape{};
    std::unique_ptr<mesh_atlas, std::constant_wrapper<mesh_atlas_destroy>> atlas{};
    float pitch{};
    const auto side = longest_side(library);
    const auto laid = [&] {
        scheduling::Storing storing{.memory = library.queue->memory()};
        const auto plane = [&](MTLPixelFormat format) {
            return storing.image({.format = format, .extent = {.width = raster.width, .height = raster.height, .depth = 1U}, .usage = MTLTextureUsageShaderRead}, MTLResourceStorageModeShared);
        };
        const auto positions = plane(MTLPixelFormatRGBA32Float);
        const auto charts = plane(MTLPixelFormatR32Uint);
        return std::move(storing.outcome)
            .and_then([&] { return filled(*atlas, raster, positions, charts); })
            .and_then([&] { return geometry::meshes::continuations(*atlas).transform_error(mesh_failure); })
            .transform([&](const std::vector<mesh_continuation>& rows) {
                const auto placed = [](const mesh_continuation& row) static {
                    return imaging_continuation{.at = {.x = row.column, .y = row.row}, .texel = row.texel, .right = row.right, .down = row.down};
                };
                return std::make_unique<material_atlas>(positions, charts, rows | std::views::transform(placed) | std::ranges::to<std::vector>(), pitch, raster.reach);
            });
    };
    return require(raster.width > 0U && raster.height > 0U && std::max(raster.width, raster.height) <= side,
        [&] { return failure(Cause::invalid, std::format("an atlas of {} by {} texels has no place on this device, which takes 1 to {} a side", raster.width, raster.height, side)); })
        .and_then([&] { return require(raster.reach <= 32767U, [&] { return failure(Cause::invalid, std::format("a reach of {} texels passes the 32,767 a domain pads by", raster.reach)); }); })
        .and_then([&] { return require(mesh.coordinates != nullptr, [] static { return failure(Cause::invalid, "the mesh has no texture coordinates to lay it flat by"); }); })
        .and_then([&] { return settled(mesh_shapes_create(&mesh, 1U, nullptr, nullptr, nullptr, std::out_ptr(shape))); })
        .and_then([&] { return settled(mesh_atlas_create(shape.get(), &raster, nullptr, nullptr, &pitch, std::out_ptr(atlas))); })
        .and_then(laid);
}

}

extern "C" auto material_atlas_create(
    const material_library* library, const mesh_body* mesh, const mesh_raster* raster, material_atlas* _Nullable* _Nonnull atlas, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] {
        return on_device(*library).and_then([&](const Library& held) { return opened(held, *mesh, *raster); }).transform([&](std::unique_ptr<material_atlas> made) { *atlas = made.release(); });
    });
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
        .padding = atlas->reach
    };
}

extern "C" auto material_atlas_destroy(material_atlas* _Nullable atlas) noexcept -> void { std::default_delete<material_atlas>{}(atlas); }

}

#pragma clang assume_nonnull end
