#include <mutex>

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
using graphics::simulation::Combustion_spectrum;
using graphics::simulation::count_of;
using graphics::simulation::extent;
using graphics::simulation::longest_of;
using graphics::simulation::reported;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::volumes;
using graphics::simulation::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Render_textures {
    id<MTLTexture> _Nullable target;
    id<MTLTexture> _Nullable background;
    id<MTLTexture> _Nullable depth;
    id<MTLTexture> _Nullable radiance;
    id<MTLTexture> _Nullable transmission;
    id<MTLTexture> _Nullable deflection;
};

struct Volume_lighting {
    id<MTLTexture> _Nullable quantity;
    id<MTLTexture> _Nullable fluence;
    id<MTLTexture> _Nullable depths;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto render_combustion(Schedule& schedule, const simulation_fluid& fluid, const fire_layer& layer, std::uint32_t light_cells, const Render_textures& images, id<MTLTexture> _Nullable spectrum_lut)
    -> std::expected<Volume_lighting, Failure> {
    const auto fine = extent(fluid.quantity);
    const auto longest = longest_of(fine);
    const auto coarse = graphics::simulation::each_axis(fine, [&](std::size_t length) { return std::min(length, (length * light_cells + longest - 1U) / longest); });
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
        const auto taps = [](std::size_t cells, std::size_t groups) static { return cells / groups + 2UZ * (cells % groups != 0U); };
        std::vector passes{
            pass("fire_radiance", coarse, {blocks, quantity, hot, spectrum_lut}, taps(fine.width, coarse.width) * taps(fine.height, coarse.height) * taps(fine.depth, coarse.depth)),
            pass("fire_illumination", coarse, {fluence, depths, blocks, quantity, hot, spectrum_lut}, shadows, MTLSize{.width = 4U, .height = 4U, .depth = 2U}),
            pass("fire_volume", extent(images.radiance), {images.radiance, images.transmission, images.depth, quantity, hot, spectrum_lut, fluence, depths}, layer.march.samples)
        };
        passes.insert(passes.end(), images.deflection != nil ? 1U : 0U, pass("fire_haze", extent(images.deflection), {images.deflection, nil, images.depth, quantity}, layer.march.samples));
        return schedule.run(passes).transform([&] { return Volume_lighting{.quantity = quantity, .fluence = fluence, .depths = depths}; });
    });
}

auto render_particles_and_volume(const simulation_library& library, const simulation_drawing& drawing, const Render_textures& images) -> std::expected<void, Failure> {
    const auto* const fluid = drawing.fluid;
    const auto* const particles = drawing.particles;
    const auto& lens = drawing.layer.view.camera.lens;
    const MTLSize picture{.width = lens.width, .height = lens.height, .depth = 1U};
    const auto grains = particles != nullptr && images.target != nil ? simulation_particles_count_read(particles) : 0U;
    const auto device = library.device();
    auto layer = drawing.layer;
    std::ranges::for_each(target_of(fluid), [&](const simulation_fluid& held) { layer.domain = held.domain; });
    auto held = images;
    const auto scratch = [&](id<MTLTexture> _Nullable __strong& slot, bool wanted, MTLPixelFormat format) {
        return wanted && slot == nil ? texture(device, Shape{.format = format, .extent = picture}).transform([&](id<MTLTexture> made) { slot = made; }) : std::expected<void, Failure>{};
    };
    const auto composite = [&](Schedule& schedule, const Volume_lighting& smoke, id<MTLTexture> _Nullable spectrum_lut, id<MTLBuffer> particle_accumulation) {
        const auto splat = [&] {
            const auto& [store, alive, count] = particles->buffers;
            const auto strips = drawing.grains.shutter > 0.0F ? (longest_of(picture) + picture_strip_columns - 1U) / picture_strip_columns : 1UZ;
            const auto cost = static_cast<double>(picture_widest_grain + drawing.grains.samples);
            return schedule.fill(Range{.buffer = particle_accumulation}).and_then([&] {
                return schedule.run(Pass{
                    .kernel = {.name = "picture_grain_splat"},
                    .grid = {.width = grains, .height = strips, .depth = 1U},
                    .textures = {images.depth, smoke.quantity, spectrum_lut, smoke.fluence, smoke.depths},
                    .arguments =
                        {{.slot = 0U, .value = Range{.buffer = particle_accumulation}},
                            {.slot = 1U, .value = Range{.buffer = store}},
                            {.slot = 2U, .value = Range{.buffer = alive}},
                            {.slot = 3U, .value = bytes(layer)},
                            {.slot = 4U, .value = bytes(drawing.grains)},
                            {.slot = 5U, .value = Range{.buffer = particles->drafts[0]}},
                            {.slot = 6U, .value = bytes(particles->path)}},
                    .weight = cost
                });
            });
        };
        const picture_layers layers{.view = layer.view, .grains = grains > 0U ? 1U : 0U};
        const Pass compose{
            .kernel = {.name = "picture_compose"},
            .grid = picture,
            .textures = {images.target, images.background, held.radiance, held.transmission, held.deflection},
            .arguments = {{.slot = 0U, .value = Range{.buffer = particle_accumulation}}, {.slot = 1U, .value = bytes(layers)}}
        };
        return (grains > 0U ? splat() : std::expected<void, Failure>{}).and_then([&] { return images.target != nil ? schedule.run(compose) : std::expected<void, Failure>{}; });
    };
    return scratch(held.radiance, fluid != nullptr, MTLPixelFormatRGBA32Float)
        .and_then([&] { return scratch(held.transmission, fluid != nullptr, MTLPixelFormatRGBA16Float); })
        .and_then([&] { return scratch(held.deflection, fluid != nullptr && images.background != nil && layer.refractivity > 0.0F, MTLPixelFormatRG16Float); })
        .and_then([&] { return buffer(device, grains > 0U ? count_of(picture) * sizeof(simd_float4) : sizeof(simd_float4)); })
        .and_then([&](id<MTLBuffer> particle_accumulation) {
            auto schedule = library.schedule();
            const auto finish = [&](id<MTLTexture> _Nullable spectrum_lut) {
                return schedule.finish([&] {
                    return (fluid != nullptr ? render_combustion(schedule, *fluid, layer, drawing.light_cells, held, spectrum_lut) : std::expected<Volume_lighting, Failure>{Volume_lighting{}})
                        .and_then([&](const Volume_lighting& smoke) { return composite(schedule, smoke, spectrum_lut, particle_accumulation); });
                });
            };
            auto& cache = *library.spectra;
            auto parameters = bytes(layer.medium);
            const auto cached_spectrum = [&]->id<MTLTexture> _Nullable {
                const std::scoped_lock lock(cache.mutex);
                return cache.spectrum && cache.spectrum->parameters == parameters ? cache.spectrum->lookup : nil;
            };
            const auto prepare_spectrum = [&] {
                const MTLSize cells{.width = fire_spectrum_temperatures, .height = fire_rows, .depth = 1U};
                return texture(device, Shape{.format = MTLPixelFormatRGBA32Float, .extent = cells}).and_then([&](id<MTLTexture> spectrum_lut) {
                    return schedule.run(Pass{.kernel = {.name = "fire_spectrum"}, .grid = cells, .textures = {spectrum_lut}, .arguments = {{.slot = 0U, .value = parameters}}})
                        .and_then([&] { return finish(spectrum_lut); })
                        .transform([&] {
                            const std::scoped_lock lock(cache.mutex);
                            cache.spectrum.emplace(Combustion_spectrum{.parameters = std::move(parameters), .lookup = spectrum_lut});
                        });
                });
            };
            const auto spectrum_lut = fluid != nullptr || grains > 0U ? cached_spectrum() : nil;
            return spectrum_lut != nil || (fluid == nullptr && grains == 0U) ? finish(spectrum_lut) : prepare_spectrum();
        });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_draw(simulation_library* library, const simulation_drawing* drawing, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto& layer = drawing->layer;
        const auto& lens = layer.view.camera.lens;
        const auto* const fluid = drawing->fluid;
        const Render_textures images{
            .target = borrowed<>(drawing->target),
            .background = borrowed<>(drawing->background),
            .depth = borrowed<>(drawing->depth),
            .radiance = borrowed<>(drawing->radiance),
            .transmission = borrowed<>(drawing->transmission),
            .deflection = borrowed<>(drawing->deflection)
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
                {.holds = fluid == nullptr || fluid->scene != nullptr, .reason = "a fluid can render after advancing"},
                {.holds = within(drawing->light_cells, simulation_most_light_cells), .reason = std::format("light crosses 1 to {} cells along the longest side", +simulation_most_light_cells)},
                {.holds = lit, .reason = std::format("one light cell averages at most {} cells of the fluid along an axis", +fire_most_light_block)},
                {.holds = layer.shadow_samples <= fire_most_shadow_samples, .reason = std::format("a shadow takes at most {} samples", +fire_most_shadow_samples)},
                {.holds = within(layer.march.samples, metal_march_most_samples) && drawing->grains.samples <= metal_march_most_samples,
                    .reason = std::format("a ray takes 1 to {} samples", +metal_march_most_samples)},
                {.holds = layer.march.octaves <= metal_march_most_octaves, .reason = std::format("scattered light spreads over at most {} octaves", +metal_march_most_octaves)},
            })
            .and_then([&] { return render_particles_and_volume(*library, *drawing, images); });
    });
}
