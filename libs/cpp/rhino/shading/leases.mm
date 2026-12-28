#include "leases.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "pixels.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "sights.hpp"
#include "surfaces.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr rhino_shading_bound unseen{.left = std::numeric_limits<std::uint32_t>::max(), .top = std::numeric_limits<std::uint32_t>::max(), .right = 0U, .bottom = 0U, .pixels = 0U};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto areas_of(const Sight& sight, std::span<const rhino_shading_bound> bounds) -> std::vector<rhino_shading_area> {
    struct Extent {
        rhino_shading_bound bound{unseen};
        rhino_status status{rhino_status_done};
    };

    const std::vector<Surface>& surfaces = *sight.surfaces;
    std::map<std::uint32_t, Extent> slots;
    std::ranges::for_each(std::views::zip(surfaces, sight.outcomes), [&](const auto& row) {
        const auto& [surface, status] = row;
        Extent& held = slots[surface.slot];
        held.status = held.status == rhino_status_done ? status : held.status;
    });
    std::ranges::for_each(std::views::zip(sight.draws, bounds), [&](const auto& row) {
        const auto& [draw, bound] = row;
        rhino_shading_bound& held = slots[surfaces[draw.surface].slot].bound;
        held = {
            .left = std::min(held.left, bound.left),
            .top = std::min(held.top, bound.top),
            .right = std::max(held.right, bound.right),
            .bottom = std::max(held.bottom, bound.bottom),
            .pixels = held.pixels + bound.pixels
        };
    });
    return slots | std::views::transform([](const auto& entry) static {
        const auto& [slot, extent] = entry;
        const auto [left, top, right, bottom, pixels] = extent.bound.pixels > 0U ? extent.bound : rhino_shading_bound{};
        return rhino_shading_area{
            .slot = slot, .first_pixel_x = left, .first_pixel_y = top, .pixel_width = right - left, .pixel_height = bottom - top, .visible_pixels = pixels, .status = extent.status
        };
    }) | std::ranges::to<std::vector>();
}

}

// --- [ENGINE]

Engine::Engine(std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLLibrary> library)
    : queue_{std::move(queue)}, library_{library}, pipelines_{library.device}, place_{[library newFunctionWithName:@"rhino_shading_place"]} {}

auto Engine::open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error> {
    return viewport::library_of(device).and_then([device](id<MTLLibrary> library) {
        return graphics::scheduling::required<id<MTL4CommandQueue>>([device newMTL4CommandQueue], nil, "the device opened no command queue")
            .and_then([&](id<MTL4CommandQueue> commands) { return graphics::scheduling::Queue::open(commands, {.libraries = std::span{&library, 1UZ}}); })
            .transform([&](std::shared_ptr<graphics::scheduling::Queue> queue) { return std::shared_ptr<Engine>{new Engine{std::move(queue), library}}; })
            .transform_error(viewport::refusal_of);
    });
}

auto Engine::run(std::span<const graphics::scheduling::Step> steps) const -> std::expected<void, values::Rhino_error> {
    return queue_->submit([&](graphics::scheduling::Schedule& schedule) { return schedule.run(steps); }, {.pace = scheduling_pace_frame}).transform_error(viewport::refusal_of);
}

auto Engine::stage(const Appearance& appearance) -> std::expected<viewport::Stage, values::Rhino_error> {
    const std::unique_lock held{gate_};
    const auto found = fragments_.find(appearance);
    const auto specialized = [&] {
        MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
        [constants setConstantValues:appearance.channels.data() type:MTLDataTypeUInt4 withRange:NSMakeRange(rhino_shading_constant_channels, appearance.channels.size() / 4UZ)];
        [constants setConstantValue:&appearance.cut type:MTLDataTypeBool atIndex:rhino_shading_constant_cuts];
        [constants setConstantValue:&appearance.translucent type:MTLDataTypeBool atIndex:rhino_shading_constant_translucent];
        [constants setConstantValue:&appearance.finished type:MTLDataTypeBool atIndex:rhino_shading_constant_finished];
        NSError* error = nil;
        const id<MTLFunction> made = [library_ newFunctionWithName:@"rhino_shading_composite" constantValues:constants error:&error];
        return graphics::scheduling::required<id<MTLFunction>>(made, error, "no composite takes these maps").transform_error(viewport::refusal_of).transform([&](id<MTLFunction> function) {
            return fragments_.emplace(appearance, function).first->second;
        });
    };
    const auto fragment = found != fragments_.end() ? std::expected<id<MTLFunction>, values::Rhino_error>{found->second} : specialized();
    return fragment.transform([&](id<MTLFunction> function) { return viewport::Stage{.vertex = place_, .fragment = function}; });
}

// --- [PIXELS]

auto Pixels::of(Engine& engine, std::shared_ptr<const Sight> sight) -> std::expected<std::shared_ptr<const Pixels>, values::Rhino_error> {
    const auto extent = MTLSizeMake(static_cast<NSUInteger>(sight->size.cx), static_cast<NSUInteger>(sight->size.cy), 1U);
    const auto target = [&](MTLPixelFormat format) { return graphics::scheduling::Shape{.format = format, .extent = extent, .usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead}; };
    auto [draws, cuts] = sight->records();
    graphics::scheduling::Storing storing{.memory = {.device = engine.pipelines().device()}};
    const auto triangles = storing.image(target(MTLPixelFormatR32Uint));
    const auto depth = storing.image(target(MTLPixelFormatDepth32Float));
    const auto draw_rows = storing.copy(draws);
    const auto cut_rows = storing.copy(cuts);
    const auto bounds = storing.copy(std::vector(draws.size(), unseen));
    const graphics::scheduling::Argument rows{.slot = 0U, .value = graphics::scheduling::Range{.buffer = draw_rows}};
    const auto drawn = [&](std::size_t index) {
        const Draw& draw = sight->draws[index];
        return graphics::scheduling::Draw{
            .pass =
                {.kernel =
                        {.name = "rhino_shading_visible",
                            .constants = {{.index = rhino_shading_constant_cuts, .value = draw.sections.empty() ? 0U : 1U, .type = scheduling_constant_type_bool}},
                            .raster =
                                graphics::scheduling::Raster{
                                    .vertex = "rhino_shading_corner", .targets = {{.format = MTLPixelFormatR32Uint}}, .comparison = scheduling_comparison_less, .deepens = true
                                }},
                    .grid = MTLSizeMake(draw.triangles.count * 3UZ, 1U, 1U),
                    .origin = MTLSizeMake(0U, index, 0U),
                    .arguments = {rows, {.slot = 1U, .value = graphics::scheduling::Range{.buffer = cut_rows}}},
                    .reached = std::ranges::to<std::vector<id<MTLAllocation>>>(draw.buffers())},
            .stages = {graphics::scheduling::Stage_arguments{.arguments = {rows}}}
        };
    };
    const auto found = [&] {
        const std::array<graphics::scheduling::Step, 2> steps{
            graphics::scheduling::Drawing{
                .colors = {{.texture = triangles, .cleared = true}},
                .depth = graphics::scheduling::Target{.texture = depth, .cleared = true, .clear = {1.0F, 0.0F, 0.0F, 0.0F}},
                .draws = std::views::indices(draws.size()) | std::views::transform(drawn) | std::ranges::to<std::vector>()
            },
            graphics::scheduling::Pass{
                .kernel = {.name = "rhino_shading_bounds"},
                .grid = extent,
                .textures = {triangles},
                .arguments = {rows, {.slot = 1U, .value = graphics::scheduling::bytes(static_cast<std::uint32_t>(draws.size()))}, {.slot = 2U, .value = graphics::scheduling::Range{.buffer = bounds}}}
            }
        };
        return engine.run(steps);
    };
    return std::move(storing.outcome).transform_error(viewport::refusal_of).and_then([&] { return draws.empty() ? std::expected<void, values::Rhino_error>{} : found(); }).transform([&] {
        const auto counted = graphics::scheduling::viewed(static_cast<const rhino_shading_bound*>(bounds.contents), draws.size());
        auto areas = areas_of(*sight, counted);
        return std::make_shared<const Pixels>(Pixels{.sight = std::move(sight), .triangles = triangles, .depth = depth, .draws = draw_rows, .records = std::move(draws), .areas = std::move(areas)});
    });
}

auto Pixels::read(Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error> {
    const auto texture = [](void* held) static { return (__bridge id<MTLTexture>)held; };
    const std::array outputs{texture(wanted.place_meters_rgba32float), texture(wanted.slot_r32uint), texture(wanted.step_meters_per_pixel_rgba16float), texture(wanted.frame_rgba16snorm)};
    static constexpr std::array formats{MTLPixelFormatRGBA32Float, MTLPixelFormatR32Uint, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Snorm};
    const auto given = std::ranges::find_if(outputs, [](id<MTLTexture> output) static { return output != nil; });
    const id<MTLTexture> first = given != outputs.end() ? *given : nil;
    const bool fits = std::ranges::all_of(std::views::zip(outputs, formats), [&](const auto& row) {
        const auto& [output, format] = row;
        return output == nil
               || (output.device == engine.pipelines().device() && output.pixelFormat == format && (output.usage & MTLTextureUsageShaderWrite) != 0U && output.width == first.width
                   && output.height == first.height);
    });
    const graphics::scheduling::Step pass{graphics::scheduling::Pass{
        .kernel = {.name = "rhino_shading_read"},
        .grid = MTLSizeMake(first.width, first.height, 1U),
        .textures = {triangles, outputs[0], outputs[1], outputs[2], outputs[3]},
        .arguments =
            {{.slot = 0U, .value = graphics::scheduling::Range{.buffer = draws}},
                {.slot = 1U,
                    .value = graphics::scheduling::bytes(
                        rhino_shading_grid{.x = wanted.first_pixel_x, .y = wanted.first_pixel_y, .spacing = wanted.pixels_per_texel, .draw_count = static_cast<std::uint32_t>(records.size())})}},
        .reached = sight->draws | std::views::transform(&Draw::buffers) | std::views::join | std::ranges::to<std::vector<id<MTLAllocation>>>()
    }};
    return values::all(values::require(first != nil, values::Rhino_error::invalid),
        values::require(wanted.pixels_per_texel > 0U, values::Rhino_error::out_of_range),
        values::require(fits, values::Rhino_error::mismatched))
        .and_then([&] { return engine.run(std::span{&pass, 1UZ}); });
}

// --- [FINISHES]

auto Finish::of(std::shared_ptr<const Pixels> pixels, const rhino_shading_finish& stated) -> std::expected<Finish, values::Rhino_error> {
    const auto device = pixels->triangles.device;
    const auto translucent = [&] {
        const auto of_slot = [&](const Surface& surface) { return surface.slot == stated.slot && surface.translucent; };
        return std::ranges::any_of(*pixels->sight->surfaces, of_slot);
    };
    const auto made = [&](const material_texel& texel, std::span<const rhino_shading_map> rows) {
        const auto maps = rows | std::views::transform([](const rhino_shading_map& row) static { return (__bridge id<MTLTexture>)row.texture; }) | std::ranges::to<std::vector>();
        const auto filters = [device](MTLPixelFormat format) {
            static constexpr std::array wide{MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatRGBA32Float};
            return device.supports32BitFloatFiltering || !std::ranges::contains(wide, format);
        };
        const auto usable = [&](id<MTLTexture> map) {
            return map != nil && map.device == device && map.textureType == MTLTextureType2D && (map.usage & MTLTextureUsageShaderRead) != 0U && filters(map.pixelFormat)
                   && map.width == maps.front().width && map.height == maps.front().height;
        };
        const auto writes = [](const rhino_shading_map& row) static {
            return std::ranges::all_of(row.texel_float_of_lane, [](std::uint8_t channel) static { return channel == rhino_shading_unused_lane || channel < sizeof(material_texel) / sizeof(float); });
        };
        Appearance appearance{.channels = {}, .cut = false, .translucent = translucent(), .finished = stated.unlit};
        std::ranges::fill(appearance.channels, rhino_shading_absent);
        return values::all(values::require(stated.pixels_per_texel > 0U, values::Rhino_error::out_of_range),
            values::require(rows.size() <= appearance.channels.size() && std::ranges::all_of(rows, writes), values::Rhino_error::out_of_range),
            values::require(std::ranges::all_of(maps, usable), values::Rhino_error::mismatched))
            .transform([&] {
                std::ranges::transform(rows, appearance.channels.begin(), [](const rhino_shading_map& row) static { return std::bit_cast<std::uint32_t>(std::to_array(row.texel_float_of_lane)); });
                return Finish{
                    .pixels = pixels,
                    .texel = texel,
                    .maps = maps,
                    .appearance = appearance,
                    .grid = {.x = stated.first_pixel_x, .y = stated.first_pixel_y, .spacing = stated.pixels_per_texel, .draw_count = 0U},
                    .slot = stated.slot
                };
            });
    };
    return values::build_from(made, values::present(stated.mean_texel, values::Rhino_error::invalid), values::elements_of(stated.maps, stated.map_count));
}

}

// --- [INTERFACE] -----------------------------------------------------------------------

auto rhino_shading_lease::pixels() -> std::expected<std::shared_ptr<const rhino::shading::Pixels>, rhino::values::Rhino_error> {
    const std::unique_lock held{gate};
    drawn = drawn.or_else([this] { return std::optional{rhino::shading::Pixels::of(*engine, sight)}; });
    return *drawn;
}

namespace rhino::shading {

extern "C" rhino_status rhino_shading_lease_areas(rhino_shading_lease* lease, rhino_rows areas) noexcept {
    return values::boundary([](rhino_shading_lease& held,
                                const rhino_rows& receiver) static { return held.pixels().transform([&](const std::shared_ptr<const Pixels>& pixels) { values::deliver(receiver, pixels->areas); }); },
        borrowed(lease),
        values::receiver_of(areas));
}

extern "C" rhino_status rhino_shading_lease_read(rhino_shading_lease* lease, const rhino_shading_pixels* pixels) noexcept {
    return values::boundary(
        [](rhino_shading_lease& held, const rhino_shading_pixels& wanted) static {
            return held.pixels().and_then([&](const std::shared_ptr<const Pixels>& drawn) { return drawn->read(*held.engine, wanted); });
        },
        borrowed(lease),
        borrowed(pixels));
}

extern "C" rhino_status rhino_shading_lease_finish(rhino_shading_lease* lease, const rhino_shading_finish* finishes, size_t count) noexcept {
    return values::boundary(
        [=](rhino_shading_lease& held) {
            const auto decode = [&](const std::shared_ptr<const Pixels>& pixels, std::span<const rhino_shading_finish> rows) {
                return traverse(rows, [&](const rhino_shading_finish& row) { return Finish::of(pixels, row); });
            };
            const auto prepare = [&](const Finish& finish) {
                const auto compile = [&](bool cut) {
                    auto appearance = finish.appearance;
                    appearance.cut = cut;
                    return held.engine->stage(appearance).transform([&](const viewport::Stage& stage) { held.engine->pipelines().prepare(held.sight->format, std::span{&stage, 1UZ}); });
                };
                const auto cuts = [](const Draw& draw) static { return !draw.sections.empty(); };
                return compile(std::ranges::any_of(held.sight->draws, cuts));
            };
            return values::build_from(decode, held.pixels(), values::elements_of(finishes, count)).and_then([&](std::vector<Finish> decoded) {
                return each(decoded, prepare).transform([&] { held.show(std::move(decoded)); });
            });
        },
        borrowed(lease));
}

extern "C" void rhino_shading_lease_close(rhino_shading_lease* _Nullable lease) noexcept {
    values::contain([lease] { const std::unique_ptr<rhino_shading_lease> owned{lease}; });
}

}
