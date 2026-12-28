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
#include "engine.hpp"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "pixels.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "sights.hpp"
#include "surfaces.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RASTER]

auto bound_table(id<MTLDevice> device, std::span<const id<MTLBuffer>> buffers) -> std::expected<id<MTL4ArgumentTable>, graphics::scheduling::Failure> {
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffers.size();
    NSError* error = nil;
    const auto made = [device newArgumentTableWithDescriptor:slots error:&error];
    return graphics::scheduling::required<id<MTL4ArgumentTable>>(made, error, "no argument table", graphics::scheduling::Cause::out_of_memory).transform([&](id<MTL4ArgumentTable> table) {
        std::ranges::for_each(std::views::indices(buffers.size()), [&](std::size_t slot) { [table setAddress:buffers[slot].gpuAddress atIndex:slot]; });
        return table;
    });
}

auto target_pass(id<MTLTexture> triangles, id<MTLTexture> depth) -> MTL4RenderPassDescriptor* {
    MTL4RenderPassDescriptor* const description = [MTL4RenderPassDescriptor new];
    description.colorAttachments[0].texture = triangles;
    description.colorAttachments[0].loadAction = MTLLoadActionClear;
    description.colorAttachments[0].storeAction = MTLStoreActionStore;
    description.colorAttachments[0].clearColor = MTLClearColorMake(static_cast<double>(rhino_shading_absent), 0.0, 0.0, 0.0);
    description.depthAttachment.texture = depth;
    description.depthAttachment.loadAction = MTLLoadActionClear;
    description.depthAttachment.storeAction = MTLStoreActionStore;
    description.depthAttachment.clearDepth = 1.0;
    return description;
}

auto draw_triangles(const Engine& engine, const Sight& sight, id<MTL4RenderCommandEncoder> encoder, id<MTL4ArgumentTable> table) -> void {
    [encoder setArgumentTable:table atStages:MTLRenderStageVertex | MTLRenderStageFragment];
    [encoder setDepthStencilState:engine.nearest()];
    [encoder setCullMode:MTLCullModeNone];
    std::ranges::for_each(std::views::indices(sight.draws.size()), [&](std::size_t index) {
        const Draw& draw = sight.draws[index];
        const auto offset = draw.triangles.first * 3UZ * sizeof(std::uint32_t);
        [encoder setRenderPipelineState:engine.raster(!draw.sections.empty())];
        [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:draw.triangles.count * 3UZ
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:draw.piece->corners.gpuAddress + offset
                     indexBufferLength:draw.piece->corners.length - offset
                         instanceCount:1U
                            baseVertex:0
                          baseInstance:index];
    });
}

// --- [AREAS]

auto areas_of(const Sight& sight, std::span<const rhino_shading_bound> bounds) -> std::vector<rhino_shading_area> {
    struct Extent {
        rhino_shading_bound bound{.left = std::numeric_limits<std::uint32_t>::max(), .top = std::numeric_limits<std::uint32_t>::max(), .right = 0U, .bottom = 0U, .pixels = 0U};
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
        const auto& bound = extent.bound;
        const bool seen = bound.pixels > 0U;
        return rhino_shading_area{
            .slot = slot,
            .first_pixel_x = seen ? bound.left : 0U,
            .first_pixel_y = seen ? bound.top : 0U,
            .pixel_width = seen ? bound.right - bound.left : 0U,
            .pixel_height = seen ? bound.bottom - bound.top : 0U,
            .visible_pixels = bound.pixels,
            .status = extent.status
        };
    }) | std::ranges::to<std::vector>();
}

}

// --- [PIXELS]

auto Pixels::of(Engine& engine, std::shared_ptr<const Sight> sight) -> std::expected<std::shared_ptr<const Pixels>, values::Rhino_error> {
    const auto device = engine.device();
    const auto extent = MTLSizeMake(static_cast<NSUInteger>(sight->size.cx), static_cast<NSUInteger>(sight->size.cy), 1U);
    const auto target = [&](MTLPixelFormat format) { return graphics::scheduling::Shape{.format = format, .extent = extent, .usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead}; };
    auto [draws, cuts] = sight->records();
    const std::vector<rhino_shading_bound> unseen(
        std::max(draws.size(), 1UZ), {.left = std::numeric_limits<std::uint32_t>::max(), .top = std::numeric_limits<std::uint32_t>::max(), .right = 0U, .bottom = 0U, .pixels = 0U});
    graphics::scheduling::Storing storing{.device = device};
    const auto triangles = storing.image(target(MTLPixelFormatR32Uint));
    const auto depth = storing.image(target(MTLPixelFormatDepth32Float));
    const auto draw_rows = storing.copy(draws);
    const auto cut_rows = storing.copy(cuts);
    const auto bounds = storing.copy(unseen);
    const auto reached = sight->allocations();
    std::vector<graphics::scheduling::Access> touched{
        {.resource = triangles, .written = true}, {.resource = depth, .written = true}, {.resource = draw_rows, .written = false}, {.resource = cut_rows, .written = false}
    };
    touched.append_range(reached | std::views::transform([](id<MTLAllocation> held) static { return graphics::scheduling::Access{.resource = held, .written = false}; }));
    const std::array bound{draw_rows, cut_rows};
    return std::move(storing.outcome)
        .and_then([&] { return bound_table(device, bound); })
        .and_then([&](id<MTL4ArgumentTable> table) {
            std::expected<void, graphics::scheduling::Failure> drawn{};
            const auto encode = [&](id<MTL4CommandBuffer> commands) {
                drawn = graphics::scheduling::required<id<MTL4RenderCommandEncoder>>(
                    [commands renderCommandEncoderWithDescriptor:target_pass(triangles, depth)], nil, "the visible surfaces opened no render pass")
                            .transform([&](id<MTL4RenderCommandEncoder> encoder) {
                                draw_triangles(engine, *sight, encoder, table);
                                [encoder endEncoding];
                            });
            };
            const graphics::scheduling::Pass measure{
                .kernel = {.name = "rhino_shading_bounds"},
                .grid = extent,
                .textures = {triangles},
                .arguments = {
                    {.slot = 0U, .value = graphics::scheduling::Range{.buffer = draw_rows}},
                    {.slot = 1U, .value = graphics::scheduling::bytes(static_cast<std::uint32_t>(draws.size()))},
                    {.slot = 2U, .value = graphics::scheduling::Range{.buffer = bounds}}
                }
            };
            const std::array<graphics::scheduling::Step, 2> steps{graphics::scheduling::Framework{.touched = std::move(touched), .encode = encode}, measure};
            return engine.queue().submit([&](graphics::scheduling::Schedule& schedule) { return schedule.run(steps); }, {.pace = scheduling_pace_frame}).and_then([&] { return drawn; });
        })
        .transform_error(refusal_of)
        .transform([&] {
            const auto counted = graphics::scheduling::viewed(static_cast<const rhino_shading_bound*>(bounds.contents), draws.size());
            auto areas = areas_of(*sight, counted);
            return std::make_shared<const Pixels>(
                Pixels{.sight = std::move(sight), .triangles = triangles, .depth = depth, .draws = draw_rows, .records = std::move(draws), .areas = std::move(areas)});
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
               || (output.device == engine.device() && output.pixelFormat == format && (output.usage & MTLTextureUsageShaderWrite) != 0U && output.width == first.width
                   && output.height == first.height);
    });
    const graphics::scheduling::Pass pass{
        .kernel = {.name = "rhino_shading_read"},
        .grid = MTLSizeMake(first.width, first.height, 1U),
        .textures = {triangles, outputs[0], outputs[1], outputs[2], outputs[3]},
        .arguments =
            {{.slot = 0U, .value = graphics::scheduling::Range{.buffer = draws}},
                {.slot = 1U,
                    .value = graphics::scheduling::bytes(
                        rhino_shading_grid{.x = wanted.first_pixel_x, .y = wanted.first_pixel_y, .spacing = wanted.pixels_per_texel, .draw_count = static_cast<std::uint32_t>(records.size())})}},
        .reached = sight->allocations()
    };
    return values::all(values::require(first != nil, values::Rhino_error::invalid),
        values::require(wanted.pixels_per_texel > 0U, values::Rhino_error::out_of_range),
        values::require(fits, values::Rhino_error::mismatched))
        .and_then([&] { return engine.queue().submit([&](graphics::scheduling::Schedule& schedule) { return schedule.run(pass); }, {.pace = scheduling_pace_frame}).transform_error(refusal_of); });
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
