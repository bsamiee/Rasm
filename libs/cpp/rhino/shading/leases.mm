#include "leases.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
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
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "scenes.hpp"
#include "surfaces.h"
#include "surfaces.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr bool composited{true};
constexpr rhino_shading_bound unseen{.left = std::numeric_limits<std::uint32_t>::max(), .top = std::numeric_limits<std::uint32_t>::max(), .right = 0U, .bottom = 0U, .pixels = 0U};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto function_of(id<MTLLibrary> library, NSString* name, MTLFunctionConstantValues* constants) -> std::expected<id<MTLFunction>, values::Rhino_error> {
    NSError* error = nil;
    const id<MTLFunction> made = [library newFunctionWithName:name constantValues:constants error:&error];
    return graphics::scheduling::required<id<MTLFunction>>(made, error, name.UTF8String).transform_error(viewport::refusal_of);
}

auto bound(std::size_t slot, id<MTLBuffer> buffer) -> graphics::scheduling::Argument { return {.slot = slot, .value = graphics::scheduling::Range{.buffer = buffer}}; }

}

// --- [ENGINE]

Engine::Engine(std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLLibrary> library, id<MTLFunction> vertex)
    : queue_{std::move(queue)}, library_{library}, vertex_{vertex}, pipelines_{library.device} {}

auto Engine::open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error> {
    return viewport::library_of(device).and_then([device](id<MTLLibrary> library) {
        const auto opened = graphics::scheduling::required<id<MTL4CommandQueue>>([device newMTL4CommandQueue], nil, "the device opened no command queue")
                                .and_then([&](id<MTL4CommandQueue> commands) { return graphics::scheduling::Queue::open(commands, {.libraries = std::span{&library, 1UZ}}); })
                                .transform_error(viewport::refusal_of);
        MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
        [constants setConstantValue:&composited type:MTLDataTypeBool atIndex:rhino_shading_constant_composited];
        return values::build_from([&](std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLFunction> vertex) { return std::shared_ptr<Engine>{new Engine{std::move(queue), library, vertex}}; },
            opened,
            function_of(library, @"rhino_shading_surface", constants));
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
        [constants setConstantValue:&appearance.clipped type:MTLDataTypeBool atIndex:rhino_shading_constant_clipped];
        return function_of(library_, @"rhino_shading_composite", constants).transform([&](id<MTLFunction> function) { return fragments_.emplace(appearance, function).first->second; });
    };
    const auto fragment = found != fragments_.end() ? std::expected<id<MTLFunction>, values::Rhino_error>{found->second} : specialized();
    return fragment.transform([&](id<MTLFunction> function) { return viewport::Stage{.vertex = vertex_, .fragment = function}; });
}

// --- [VISIBILITY]

auto Visibility::of(const Engine& engine, std::shared_ptr<const View> view) -> std::expected<std::shared_ptr<const Visibility>, values::Rhino_error> {
    const Scene& scene = *view->scene;
    const auto extent = MTLSizeMake(static_cast<NSUInteger>(view->size.cx), static_cast<NSUInteger>(view->size.cy), 1U);
    graphics::scheduling::Storing storing{.memory = {.device = engine.device()}};
    const auto target = [&](MTLPixelFormat format) { return storing.image({.format = format, .extent = extent, .usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead}); };
    const auto numbers = target(MTLPixelFormatRG32Uint);
    const auto depth = target(MTLPixelFormatDepth32Float);
    const auto rows = storing.copy(view->rows);
    const auto camera = storing.copy(std::span{&view->camera, 1UZ});
    const auto bounds = storing.copy(std::vector(scene.slots.size(), unseen));
    const auto drawn = [&](const Run& run) {
        const Scene::Part& part = scene.parts[run.part];
        return graphics::scheduling::Draw{
            .pass =
                {.kernel =
                        {.name = "rhino_shading_visibility",
                            .constants =
                                {{.index = rhino_shading_constant_clipped, .value = run.clipped ? 1U : 0U, .type = scheduling_constant_type_bool},
                                    {.index = rhino_shading_constant_composited, .value = 0U, .type = scheduling_constant_type_bool}},
                            .raster =
                                graphics::scheduling::Raster{
                                    .vertex = "rhino_shading_surface", .targets = {{.format = MTLPixelFormatRG32Uint}}, .comparison = scheduling_comparison_less, .deepens = true
                                }},
                    .grid = MTLSizeMake(part.row.triangle_count * 3UZ, run.rows.count, 1U),
                    .origin = MTLSizeMake(0U, run.rows.first, 0U),
                    .arguments = {bound(3U, camera)},
                    .reached = part.resources | std::ranges::to<std::vector<id<MTLAllocation>>>()},
            .stages = {graphics::scheduling::Stage_arguments{.arguments = {bound(0U, scene.part_rows), bound(1U, scene.instance_rows), bound(2U, rows), bound(3U, camera)}}}
        };
    };
    const auto found = [&] {
        const std::array<graphics::scheduling::Step, 2> steps{
            graphics::scheduling::Drawing{
                .colors = {{.texture = numbers, .cleared = true}},
                .depth = graphics::scheduling::Target{.texture = depth, .cleared = true, .clear = {1.0F, 0.0F, 0.0F, 0.0F}},
                .draws = runs_of(scene, view->rows) | std::views::transform(drawn) | std::ranges::to<std::vector>()
            },
            graphics::scheduling::Pass{
                .kernel = {.name = "rhino_shading_bounds"}, .grid = extent, .textures = {numbers}, .arguments = {bound(0U, scene.part_rows), bound(1U, scene.instance_rows), bound(2U, bounds)}
            }
        };
        return engine.run(steps);
    };
    const auto area = [](const auto& slot, const rhino_shading_bound& seen) static {
        const auto& [number, state] = slot;
        const auto [left, top, right, bottom, pixels] = seen.pixels > 0U ? seen : rhino_shading_bound{};
        return rhino_shading_area{
            .slot = number, .first_pixel_x = left, .first_pixel_y = top, .pixel_width = right - left, .pixel_height = bottom - top, .visible_pixels = pixels, .status = state.status
        };
    };
    return std::move(storing.outcome).transform_error(viewport::refusal_of).and_then([&] { return view->rows.empty() ? std::expected<void, values::Rhino_error>{} : found(); }).transform([&] {
        const auto counted = graphics::scheduling::viewed(static_cast<const rhino_shading_bound*>(bounds.contents), scene.slots.size());
        auto areas = std::views::zip_transform(area, scene.slots, counted) | std::ranges::to<std::vector>();
        return std::make_shared<const Visibility>(Visibility{.view = std::move(view), .numbers = numbers, .depth = depth, .areas = std::move(areas)});
    });
}

auto Visibility::read(const Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error> {
    static constexpr std::array formats{MTLPixelFormatRGBA32Float, MTLPixelFormatR32Uint, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Snorm};
    const auto texture = [](void* held) static { return (__bridge id<MTLTexture>)held; };
    const std::array outputs{texture(wanted.place_meters_rgba32float), texture(wanted.slot_r32uint), texture(wanted.step_meters_per_pixel_rgba16float), texture(wanted.frame_rgba16snorm)};
    const auto given = std::ranges::find_if(outputs, [](id<MTLTexture> output) static { return output != nil; });
    const id<MTLTexture> first = given != outputs.end() ? *given : nil;
    const bool fits = std::ranges::all_of(std::views::zip(outputs, formats), [&](const auto& row) {
        const auto& [output, format] = row;
        return output == nil
               || (output.device == numbers.device && output.pixelFormat == format && (output.usage & MTLTextureUsageShaderWrite) != 0U && output.width == first.width
                   && output.height == first.height);
    });
    const Scene& scene = *view->scene;
    const graphics::scheduling::Step pass{graphics::scheduling::Pass{
        .kernel = {.name = "rhino_shading_read"},
        .grid = MTLSizeMake(first.width, first.height, 1U),
        .textures = {numbers, outputs[0], outputs[1], outputs[2], outputs[3]},
        .arguments =
            {bound(0U, scene.part_rows),
                bound(1U, scene.instance_rows),
                {.slot = 2U, .value = graphics::scheduling::bytes(view->camera.projection)},
                {.slot = 3U, .value = graphics::scheduling::bytes(grid(wanted.first_pixel_x, wanted.first_pixel_y, wanted.pixels_per_texel))}},
        .reached = scene.parts | std::views::transform(&Scene::Part::resources) | std::views::join | std::ranges::to<std::vector<id<MTLAllocation>>>()
    }};
    return values::all(values::require(first != nil, values::Rhino_error::invalid),
        values::require(wanted.pixels_per_texel > 0U, values::Rhino_error::out_of_range),
        values::require(fits, values::Rhino_error::mismatched))
        .and_then([&] { return engine.run(std::span{&pass, 1UZ}); });
}

// --- [FINISHES]

auto Finish::of(std::shared_ptr<const Visibility> visibility, const rhino_shading_finish& stated) -> std::expected<Finish, values::Rhino_error> {
    const auto device = visibility->numbers.device;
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
        std::array<std::uint32_t, rhino_shading_most_maps> channels{};
        std::ranges::fill(channels, rhino_shading_absent);
        return values::all(values::require(stated.pixels_per_texel > 0U, values::Rhino_error::out_of_range),
            values::require(rows.size() <= channels.size() && std::ranges::all_of(rows, writes), values::Rhino_error::out_of_range),
            values::require(std::ranges::all_of(maps, usable), values::Rhino_error::mismatched))
            .transform([&] {
                std::ranges::transform(rows, channels.begin(), [](const rhino_shading_map& row) static { return std::bit_cast<std::uint32_t>(std::to_array(row.texel_float_of_lane)); });
                return Finish{
                    .visibility = visibility,
                    .maps = maps,
                    .result = {.texel = texel, .grid = visibility->grid(stated.first_pixel_x, stated.first_pixel_y, stated.pixels_per_texel), .unlit = stated.unlit ? 1U : 0U},
                    .channels = channels,
                    .slot = stated.slot
                };
            });
    };
    return values::build_from(made, values::present(stated.mean_texel, values::Rhino_error::invalid), values::elements_of(stated.maps, stated.map_count));
}

}

// --- [INTERFACE] -----------------------------------------------------------------------

auto rhino_shading_lease::visibility() -> std::expected<std::shared_ptr<const rhino::shading::Visibility>, rhino::values::Rhino_error> {
    const std::unique_lock held{gate};
    drawn = drawn.or_else([this] { return std::optional{rhino::shading::Visibility::of(*engine, view)}; });
    return *drawn;
}

namespace rhino::shading {

extern "C" rhino_status rhino_shading_lease_areas(rhino_shading_lease* lease, rhino_rows areas) noexcept {
    return values::boundary(
        [](rhino_shading_lease& held, const rhino_rows& receiver) static {
            return held.visibility().transform([&](const std::shared_ptr<const Visibility>& visibility) { values::deliver(receiver, visibility->areas); });
        },
        borrowed(lease),
        values::receiver_of(areas));
}

extern "C" rhino_status rhino_shading_lease_read(rhino_shading_lease* lease, const rhino_shading_pixels* pixels) noexcept {
    return values::boundary(
        [](rhino_shading_lease& held, const rhino_shading_pixels& wanted) static {
            return held.visibility().and_then([&](const std::shared_ptr<const Visibility>& visibility) { return visibility->read(*held.engine, wanted); });
        },
        borrowed(lease),
        borrowed(pixels));
}

extern "C" rhino_status rhino_shading_lease_finish(rhino_shading_lease* lease, const rhino_shading_finish* finishes, size_t count) noexcept {
    return values::boundary(
        [=](rhino_shading_lease& held) {
            const auto decode = [&](const std::shared_ptr<const Visibility>& visibility, std::span<const rhino_shading_finish> rows) {
                return traverse(rows, [&](const rhino_shading_finish& row) { return Finish::of(visibility, row); });
            };
            const auto prepare = [&](const Finish& finish) {
                const auto stage = [&](bool clipped) { return held.engine->stage({.channels = finish.channels, .clipped = clipped}); };
                return traverse(std::array{false, true}, stage).transform([&](const std::vector<viewport::Stage>& stages) { held.engine->pipelines().prepare(held.view->format, stages); });
            };
            return values::build_from(decode, held.visibility(), values::elements_of(finishes, count)).and_then([&](std::vector<Finish> decoded) {
                return each(decoded, prepare).transform([&] { held.show(std::move(decoded)); });
            });
        },
        borrowed(lease));
}

extern "C" void rhino_shading_lease_close(rhino_shading_lease* _Nullable lease) noexcept {
    values::contain([lease] { const std::unique_ptr<rhino_shading_lease> owned{lease}; });
}

}
