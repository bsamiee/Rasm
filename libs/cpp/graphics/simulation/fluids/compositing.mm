#include "compositing.h"

#include <algorithm>
#include <array>
#include <expected>
#include <format>

#include "graphics/simulation/domain.hpp"
#include "graphics/simulation/particles/system.hpp"

namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::reported;
using graphics::scheduling::Schedule;
using graphics::simulation::count_of;
using graphics::simulation::longest_of;
using graphics::simulation::valid;
using graphics::simulation::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_grains(const simulation_library& library, const simulation_drawing& drawing, MTLSize picture, scheduling_pace pace) -> std::expected<void, Failure> {
    const auto& scene = drawing.scene;
    const auto& [store, alive, count] = drawing.particles->buffers;
    const auto grains = simulation_particles_count_read(drawing.particles);
    const auto strips = scene.grains.shutter > 0.0F ? (longest_of(picture) + picture_strip_columns - 1U) / picture_strip_columns : 1UZ;
    return buffer(library.device(), count_of(picture) * sizeof(simd_float4)).and_then([&](id<MTLBuffer> marks) {
        const Pass splat{
            .kernel = {.name = "picture_grain_splat"},
            .grid = {.width = grains, .height = strips, .depth = 1U},
            .textures = {drawing.depth, drawing.froxel_light, drawing.froxel_transmission, drawing.froxel_fluence},
            .arguments =
                {{.slot = 0U, .value = Range{.buffer = marks}},
                    {.slot = 1U, .value = Range{.buffer = store}},
                    {.slot = 2U, .value = Range{.buffer = alive}},
                    {.slot = 3U, .value = bytes(scene)},
                    {.slot = 4U, .value = Range{.buffer = drawing.particles->drafts[0]}},
                    {.slot = 5U, .value = bytes(drawing.particles->path)}},
            .weight = static_cast<double>(picture_widest_grain)
        };
        const Pass compose{
            .kernel = {.name = "picture_compose"},
            .grid = picture,
            .textures = {drawing.target, drawing.background, drawing.light, drawing.transmission},
            .arguments = {{.slot = 0U, .value = Range{.buffer = marks}}}
        };
        const auto drawn = [&](Schedule& schedule) {
            return schedule.fill(Range{.buffer = marks}).and_then([&] { return grains > 0U ? schedule.run(splat) : std::expected<void, Failure>{}; }).and_then([&] { return schedule.run(compose); });
        };
        return library.queue().submit(drawn, {.pace = pace});
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_draw(simulation_library* library, const simulation_drawing* drawing, scheduling_pace pace, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& lens = drawing->scene.view.camera.lens;
        const MTLSize picture{.width = lens.width, .height = lens.height, .depth = 1U};
        const std::array<id<MTLTexture> _Nullable, 5> images{drawing->target, drawing->background, drawing->depth, drawing->light, drawing->transmission};
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == lens.width && held.height == lens.height && held.textureType == MTLTextureType2D); };
        const std::array<id<MTLTexture> _Nullable, 2> slices{drawing->froxel_light, drawing->froxel_transmission};
        return valid({
                         {.holds = within(lens.width, picture_most_side) && within(lens.height, picture_most_side),
                             .reason = std::format("a picture has 1 to {} pixels a side, as its lens states", +picture_most_side)},
                         {.holds = std::ranges::all_of(images, fits), .reason = "every image has the pixels the lens states"},
                         {.holds = (slices[0] == nil) == (slices[1] == nil), .reason = "the slices of smoke come with their light and what passes them"},
                     })
            .and_then([&] { return draw_grains(*library, *drawing, picture, pace); });
    });
}
