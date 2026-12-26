#include <numeric>

#include "graphics/effects/simulation/fluids.hpp"
#include "graphics/effects/simulation/particles.hpp"

namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::simulation::borrowed;
using graphics::simulation::count_of;
using graphics::simulation::each_axis;
using graphics::simulation::extent;
using graphics::simulation::longest_of;
using graphics::simulation::reported;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::volumes;
using graphics::simulation::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Images {
    id<MTLTexture> _Nullable target;
    id<MTLTexture> _Nullable background;
    id<MTLTexture> _Nullable depth;
    id<MTLTexture> _Nullable radiance;
    id<MTLTexture> _Nullable transmission;
    id<MTLTexture> _Nullable deflection;
};

struct Smoke {
    id<MTLTexture> _Nullable quantity;
    id<MTLTexture> _Nullable reaction;
    id<MTLTexture> _Nullable fluence;
    id<MTLTexture> _Nullable depths;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto tabulated(const simulation_library& library, Schedule& schedule, const fire_medium& medium) -> std::expected<id<MTLTexture>, Failure> {
    const MTLSize cells{.width = fire_spectrum_temperatures, .height = fire_rows, .depth = 1U};
    const auto made = [&] {
        return texture(library.device(), Shape{.format = MTLPixelFormatRGBA32Float, .extent = cells}).and_then([&](id<MTLTexture> rows) {
            return schedule.run(Pass{.kernel = {.name = "fire_spectrum"}, .grid = cells, .textures = {rows}, .arguments = {{.slot = 0U, .value = bytes(medium)}}}).transform([&] {
                *library.spectrum = {.medium = medium, .table = rows};
                return rows;
            });
        });
    };
    return library.spectrum->table != nil && bytes(library.spectrum->medium) == bytes(medium) ? std::expected<id<MTLTexture>, Failure>{library.spectrum->table} : made();
}

auto smoked(Schedule& schedule, const simulation_fluid& fluid, const fire_layer& layer, std::uint32_t light_cells, const Images& images, id<MTLTexture> rows) -> std::expected<Smoke, Failure> {
    const auto fine = extent(fluid.quantity);
    const auto block = std::bit_ceil(std::max(longest_of(fine) / light_cells, 1UZ));
    const auto coarse = each_axis(fine, [&](std::size_t length) { return length / std::gcd(length, block); });
    const auto light = volume(MTLPixelFormatRGBA32Float, coarse);
    return volumes(fluid.library.device(), std::array{light, light, volume(MTLPixelFormatRGBA16Float, coarse)}).and_then([&](const auto& made) {
        const auto& [blocks, fluence, depths] = made;
        const auto hot = fluid.scene->fuel ? fluid.reaction : nil;
        const auto quantity = fluid.quantity;
        const auto pass = [&](const char* kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::size_t taps, std::optional<MTLSize> group = std::nullopt) {
            return Pass{
                .kernel = {.name = kernel}, .grid = grid, .textures = std::move(textures), .arguments = {{.slot = 0U, .value = bytes(layer)}}, .group = group, .weight = static_cast<double>(taps)
            };
        };
        const auto shadows = std::min<std::size_t>(count_of(coarse), fire_most_emitters) * std::clamp<std::size_t>(layer.shadow_samples, 1U, fire_most_block_samples);
        std::vector passes{
            pass("fire_radiance", coarse, {blocks, quantity, hot, rows}, count_of(fine) / count_of(coarse)),
            pass("fire_illumination", coarse, {fluence, depths, blocks, quantity, hot, rows}, shadows, MTLSize{.width = 4U, .height = 4U, .depth = 2U}),
            pass("fire_volume", extent(images.radiance), {images.radiance, images.transmission, images.depth, quantity, hot, rows, fluence, depths}, layer.march.samples)
        };
        passes.insert(passes.end(), images.deflection != nil ? 1U : 0U, pass("fire_haze", extent(images.deflection), {images.deflection, nil, images.depth, quantity}, layer.march.samples));
        return schedule.run(passes).transform([&] { return Smoke{.quantity = quantity, .reaction = hot, .fluence = fluence, .depths = depths}; });
    });
}

auto drawn(const simulation_library& library, const simulation_drawing& drawing, const Images& images) -> std::expected<void, Failure> {
    const auto* const fluid = drawing.fluid;
    const auto* const particles = drawing.particles;
    const auto& lens = drawing.layer.view.camera.lens;
    const MTLSize picture{.width = lens.width, .height = lens.height, .depth = 1U};
    const auto grains = particles != nullptr ? simulation_particles_count_read(particles) : 0U;
    const auto device = library.device();
    auto layer = drawing.layer;
    std::ranges::for_each(target_of(fluid), [&](const simulation_fluid& held) { layer.domain = held.domain; });
    auto held = images;
    const auto scratch = [&](id<MTLTexture> _Nullable __strong& slot, bool wanted, MTLPixelFormat format) {
        return wanted && slot == nil ? texture(device, Shape{.format = format, .extent = picture}).transform([&](id<MTLTexture> made) { slot = made; }) : std::expected<void, Failure>{};
    };
    const auto shown = [&](Schedule& schedule, const Smoke& smoke, id<MTLTexture> rows, id<MTLBuffer> marks) {
        const auto splat = [&] {
            const auto& [store, alive, count] = particles->buffers;
            const auto cost = static_cast<double>(picture_widest_grain + drawing.grains.samples);
            return schedule.fill(Range{.buffer = marks}).and_then([&] {
                return schedule.run(Pass{
                    .kernel = {.name = "picture_grain_splat"},
                    .grid = {.width = grains, .height = 1U, .depth = 1U},
                    .textures = {images.depth, smoke.quantity, rows, smoke.fluence, smoke.depths},
                    .arguments =
                        {{.slot = 0U, .value = Range{.buffer = marks}},
                            {.slot = 1U, .value = Range{.buffer = store}},
                            {.slot = 2U, .value = Range{.buffer = alive}},
                            {.slot = 3U, .value = bytes(layer)},
                            {.slot = 4U, .value = bytes(drawing.grains)}},
                    .weight = cost
                });
            });
        };
        const picture_layers layers{.view = layer.view, .grains = grains > 0U ? 1U : 0U};
        const Pass compose{
            .kernel = {.name = "picture_compose"},
            .grid = picture,
            .textures = {images.target, images.background, held.radiance, held.transmission, held.deflection},
            .arguments = {{.slot = 0U, .value = Range{.buffer = marks}}, {.slot = 1U, .value = bytes(layers)}}
        };
        return (grains > 0U ? splat() : std::expected<void, Failure>{}).and_then([&] { return images.target != nil ? schedule.run(compose) : std::expected<void, Failure>{}; });
    };
    return scratch(held.radiance, fluid != nullptr, MTLPixelFormatRGBA32Float)
        .and_then([&] { return scratch(held.transmission, fluid != nullptr, MTLPixelFormatRGBA16Float); })
        .and_then([&] { return scratch(held.deflection, fluid != nullptr && images.background != nil && layer.refractivity > 0.0F, MTLPixelFormatRG16Float); })
        .and_then([&] { return buffer(device, grains > 0U ? count_of(picture) * sizeof(simd_float4) : sizeof(simd_float4)); })
        .and_then([&](id<MTLBuffer> marks) {
            auto schedule = library.schedule();
            return tabulated(library, schedule, layer.medium)
                .and_then([&](id<MTLTexture> rows) {
                    return (fluid != nullptr ? smoked(schedule, *fluid, layer, drawing.light_cells, held, rows) : std::expected<Smoke, Failure>{Smoke{}}).and_then([&](const Smoke& smoke) {
                        return shown(schedule, smoke, rows, marks);
                    });
                })
                .and_then([&] { return schedule.finish(); });
        });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_draw(simulation_library* library, const simulation_drawing* drawing, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto& layer = drawing->layer;
        const auto& lens = layer.view.camera.lens;
        const auto* const fluid = drawing->fluid;
        const Images images{
            .target = borrowed<id<MTLTexture>>(drawing->target),
            .background = borrowed<id<MTLTexture>>(drawing->background),
            .depth = borrowed<id<MTLTexture>>(drawing->depth),
            .radiance = borrowed<id<MTLTexture>>(drawing->radiance),
            .transmission = borrowed<id<MTLTexture>>(drawing->transmission),
            .deflection = borrowed<id<MTLTexture>>(drawing->deflection)
        };
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == lens.width && held.height == lens.height && held.textureType == MTLTextureType2D); };
        const bool lit = fluid == nullptr || longest_of(extent(fluid->quantity)) <= std::size_t{fire_most_light_block} * drawing->light_cells;
        const bool wanted = images.target != nil || (fluid != nullptr && images.radiance != nil && images.transmission != nil);
        return valid(
            {
                {.holds = within(lens.width, picture_most_side) && within(lens.height, picture_most_side),
                    .reason = std::format("a picture has 1 to {} pixels a side, as its lens states", +picture_most_side)},
                {.holds = std::ranges::all_of(std::array{images.target, images.background, images.depth, images.radiance, images.transmission, images.deflection}, fits),
                    .reason = "every image has the pixels the lens states"},
                {.holds = wanted, .reason = "a drawing goes to a target, or for a fluid to radiance and transmission"},
                {.holds = fluid == nullptr || fluid->scene != nullptr, .reason = "a fluid is drawn after it advanced"},
                {.holds = within(drawing->light_cells, simulation_most_light_cells), .reason = std::format("light crosses 1 to {} cells along the longest side", +simulation_most_light_cells)},
                {.holds = lit, .reason = std::format("one light cell averages at most {} cells of the fluid along an axis", +fire_most_light_block)},
                {.holds = layer.shadow_samples <= fire_most_shadow_samples, .reason = std::format("a shadow takes at most {} samples", +fire_most_shadow_samples)},
                {.holds = within(layer.march.samples, metal_march_most_samples) && drawing->grains.samples <= metal_march_most_samples,
                    .reason = std::format("a ray takes 1 to {} samples", +metal_march_most_samples)},
                {.holds = layer.march.octaves <= metal_march_most_octaves, .reason = std::format("scattered light spreads over at most {} octaves", +metal_march_most_octaves)},
            })
            .and_then([&] { return drawn(*library, *drawing, images); });
    });
}
