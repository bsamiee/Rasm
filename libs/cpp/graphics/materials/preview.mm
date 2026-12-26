#include "graphics/materials/preview.h"

#include <simd/simd.h>

#include <bit>
#include <cmath>
#include <functional>
#include <memory>
#include <optional>

#include "graphics/denoising/temporal.hpp"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::library_of;
using graphics::materials::viewed;
using graphics::scheduling::Access;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Pipeline;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;

// --- [TYPES] ---------------------------------------------------------------------------

struct material_studio {
    id<MTLTexture> radiance;
    id<MTLTexture> filtered;
    id<MTLBuffer> lights;
    std::vector<id<MTLAllocation>> reached;
    metal_environment environment;
    std::uint32_t light_count;
};

struct material_scene {
    struct Screen {
        id<MTL4FXTemporalDenoisedScaler> scaler;
        Transients guides;

        auto fits(MTLSize size, id<MTLTexture> output) const -> bool {
            return scaler.inputWidth == size.width && scaler.inputHeight == size.height && scaler.outputWidth == output.width && scaler.outputHeight == output.height
                   && scaler.outputTextureFormat == output.pixelFormat;
        }
    };

    std::reference_wrapper<material_library> library;
    id<MTLAccelerationStructure> mesh;
    id<MTLBuffer> parts;
    id<MTLBuffer> openings;
    std::vector<id<MTLAllocation>> reached;
    bool scatters;
    std::optional<id<MTLBuffer>> paths{};
    std::optional<Screen> screen{};
};

namespace {

struct Layer {
    material_part part;
    MTL4AccelerationStructureGeometryDescriptor* geometry;
    NSString* shadow{@"material_shadow_cutout"};
    std::vector<id<MTLAllocation>> reached;
    std::optional<Pass> meshed{};
    bool scatters{};
};

struct Formed {
    material_maps maps;
    id<MTLTexture> _Nullable rows;
};

struct Seen {
    material_view_flags view;
    simd_float3 eye;
    float reach;
    material_form form{material_form_plane};
    bool close{};
    float perspective{1.0F};
    simd_float3 target{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto lanes = std::uint32_t{sizeof(simd_float4) / sizeof(float)};
constexpr auto traced_rows = ((1U << (material_property_pores / lanes)) - 1U) | (1U << (material_property_glint_density / lanes));
constexpr auto looked_rows = traced_rows | (1U << (material_property_sky / lanes));
constexpr auto coat_row = std::uint32_t{material_property_coat_height / lanes};
constexpr auto traced_side = 8UZ;
constexpr auto rays_at_surface = 3U;
constexpr auto filtered_levels = 5UZ;
constexpr auto plastic_number = 1.324717957244746;
constexpr auto longest_side = 16384.0F;
constexpr auto depth_span = 100.0F;
constexpr auto steepest_sine = 0.999F;
constexpr auto macro_margin = 1.5F;
constexpr std::array<MTLPixelFormat, std::to_underlying(graphics::denoising::Guide::reactive) + 1UZ> guide_formats{
    MTLPixelFormatRGBA32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, MTLPixelFormatRG16Float, MTLPixelFormatR16Float
};

constexpr std::array views{
    Seen{.view = material_view_flags_whole, .eye = {0.0F, 0.0F, 3.0F}, .reach = 0.48F, .perspective = 0.0F},
    Seen{.view = material_view_flags_grazing, .eye = {-0.16F, -0.5F, 0.34F}, .reach = 0.36F, .target = {0.0F, -0.06F, 0.0F}},
    Seen{.view = material_view_flags_macro, .eye = {0.0F, 0.0F, 3.0F}, .reach = 0.5F, .close = true, .perspective = 0.0F},
    Seen{.view = material_view_flags_sphere, .eye = {0.0F, -1.3F, 0.55F}, .reach = 0.157F, .form = material_form_sphere},
    Seen{.view = material_view_flags_cube, .eye = {-0.9F, -1.15F, 0.75F}, .reach = 0.18F, .form = material_form_cube}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

auto loaded(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

auto square(std::size_t side) -> MTLSize { return MTLSizeMake(side, side, 1U); }

auto whole(float length) -> std::uint32_t { return static_cast<std::uint32_t>(std::fmin(std::fmax(std::rint(length), 1.0F), longest_side)); }

auto handle(id<MTLTexture> _Nullable image) -> std::uint64_t { return std::bit_cast<std::uint64_t>(image.gpuResourceID); }

auto level_of(id<MTLTexture> map, std::size_t level) -> id<MTLTexture> _Nullable {
    return [map newTextureViewWithPixelFormat:map.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, 1U) slices:NSMakeRange(0U, 1U)];
}

auto touching(const std::ranges::input_range auto& read, std::vector<Access> touched) -> std::vector<Access> {
    touched.append_range(read | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource, .written = false}; }));
    return touched;
}

// --- [OWNERSHIP]

template <typename Made>
auto handed(std::optional<const material_error* _Nullable&> error, std::optional<Made* _Nullable&> into, std::invocable auto make) noexcept -> material_status {
    return answered(error, contain([&] { return make().transform([&](Made made) { *into = std::make_unique<Made>(std::move(made)).release(); }); }));
}

// --- [STUDIO]

auto lit_by(material_library& library, const material_lighting& lighting) -> std::expected<material_studio, Failure> {
    const auto lights = viewed(lighting.lights, lighting.light_count);
    const auto textures = viewed(lighting.textures, lighting.textures != nullptr ? lighting.light_count : 0U);
    const auto placed = [&](std::size_t index) {
        const auto scaled = [&](packed_float3 value) { return stored(lighting.size * loaded(value)); };
        auto light = lights[index];
        const auto images = textures.empty() ? material_light_textures{} : textures[index];
        light.picture = {handle(borrowed(images.picture))};
        light.profile = {handle(borrowed(images.profile))};
        light.mask = {handle(borrowed(images.mask))};
        light.mask_distance *= lighting.size;
        light.center = stored((light.shape == metal_light_shape_distant ? 1.0F : lighting.size) * loaded(light.center));
        light.across = scaled(light.across);
        light.up = scaled(light.up);
        return light;
    };
    const auto mapped = [&](id<MTLTexture> radiance, id<MTLTexture> filtered) {
        const metal_environment measured{.radiance = {handle(radiance)}, .filtered = {handle(filtered)}, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
        const Pass seen{
            .kernel = {.name = "environment_map"},
            .grid = square(lighting.side),
            .textures = {level_of(radiance, 0U), borrowed(lighting.panorama)},
            .arguments = {{.slot = 0U, .value = bytes(lighting.backdrop)}}
        };
        const Command halved{.touched = {{.resource = radiance, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder generateMipmapsForTexture:radiance]; }};
        const auto softened = [&](std::size_t level) {
            const std::array place{static_cast<std::uint32_t>(level), static_cast<std::uint32_t>(filtered_levels)};
            return Pass{
                .kernel = {.name = "environment_filter"},
                .grid = square(lighting.filtered_side >> level),
                .textures = {level_of(filtered, level)},
                .arguments = {{.slot = 0U, .value = bytes(measured)}, {.slot = 1U, .value = bytes(place)}},
                .reached = {radiance}
            };
        };
        const auto table = std::views::indices(lights.size()) | std::views::transform(placed) | std::ranges::to<std::vector>();
        auto reached = std::vector<id<MTLAllocation>>{radiance, filtered};
        std::ranges::for_each(textures, [&](const material_light_textures& images) {
            const std::array held{borrowed(images.picture), borrowed(images.profile), borrowed(images.mask)};
            reached.append_range(held | std::views::filter([](id<MTLTexture> _Nullable image) static { return image != nil; }));
        });
        Schedule schedule{*library.machine, library.queue};
        return schedule.run(seen)
            .and_then([&] { return schedule.run(halved); })
            .and_then([&] { return each(std::views::indices(filtered_levels) | std::views::transform(softened), [&](const Pass& pass) { return schedule.run(pass); }); })
            .and_then([&] { return schedule.finish(); })
            .and_then([&] { return buffer(library.device(), std::as_bytes(std::span{table})); })
            .transform([&](id<MTLBuffer> held) {
                return material_studio{
                    .radiance = radiance,
                    .filtered = filtered,
                    .lights = held,
                    .reached = reached,
                    .environment = {.radiance = measured.radiance, .filtered = measured.filtered, .turn = lighting.turn, .gain = lighting.gain},
                    .light_count = static_cast<std::uint32_t>(lights.size())
                };
            });
    };
    const auto map = [&](std::uint32_t side, std::size_t levels) { return texture(library.device(), {.format = MTLPixelFormatRGBA32Float, .extent = square(side), .levels = levels}); };
    const bool halves = std::has_single_bit(lighting.side) && std::has_single_bit(lighting.filtered_side) && lighting.filtered_side >> filtered_levels > 0U;
    const auto refused = !halves ? failure(Cause::invalid, std::format("maps of the surroundings take sides that are powers of 2, the filtered one at least {}", 1U << filtered_levels))
                         : !(lighting.size > 0.0F)          ? failure(Cause::invalid, "the lights state no size")
                         : lights.size() > metal_most_lamps ? failure(Cause::invalid, std::format("a studio holds at most {} lights", std::to_underlying(metal_most_lamps)))
                                                            : std::expected<void, Failure>{};
    return refused.and_then([&] { return map(lighting.side, static_cast<std::size_t>(std::bit_width(lighting.side))); }).and_then([&](id<MTLTexture> radiance) {
        return map(lighting.filtered_side, filtered_levels).and_then([&](id<MTLTexture> filtered) { return mapped(radiance, filtered); });
    });
}

// --- [MAPS]

auto holds(std::uint32_t rows, std::uint32_t row) -> bool { return (rows >> row & 1U) != 0U; }

auto part_of(const material_maps& maps) -> material_part {
    return {.uniform_texel = maps.uniform_texel, .rows = {handle(borrowed(maps.rows))}, .extent = maps.extent, .varying = maps.rows != nullptr ? maps.row_mask : 0U};
}

auto baked(material_program& program, const material_bake& bake) -> std::expected<void, Failure> {
    const material_error* refused = nullptr;
    const auto status = material_program_bake(&program, &bake, &refused);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{refused};
    const auto refusal = [&] {
        const auto known = std::views::indices(graphics::scheduling::causes) | std::views::transform([](std::size_t index) static { return static_cast<Cause>(index); });
        return failure(*std::ranges::find_if(known, [&](Cause cause) { return answered(std::nullopt, failure(cause, {})) == status; }), material_error_message_read(refused));
    };
    return status == material_status_done ? std::expected<void, Failure>{} : refusal();
}

auto formed(material_program& program, const material_maps& maps, scheduling_pace pace, std::uint32_t wanted = traced_rows) -> std::expected<Formed, Failure> {
    auto& library = library_of(program);
    const auto texel = std::max(maps.extent.x, maps.extent.y) / static_cast<float>(maps.texels);
    const auto width = whole(maps.extent.x / texel);
    const auto height = whole(maps.extent.y / texel);
    const auto grid = MTLSizeMake(width, height, 1U);
    const auto stacked = [&](std::uint32_t rows) { return texture(library.device(), {.format = MTLPixelFormatRGBA32Float, .extent = grid, .slices = rows}); };
    const auto compacted = [&](id<MTLTexture> every, id<MTLBuffer> found) {
        const auto& survey = *static_cast<const material_survey*>(found.contents);
        const auto varying = survey.varying & wanted;
        Schedule schedule{*library.machine, library.queue, pace};
        const auto kept = [&](id<MTLTexture> rows) {
            const auto copy = [=](id<MTL4ComputeCommandEncoder> encoder) {
                std::ranges::for_each(std::views::indices(std::uint32_t{material_texel_rows}) | std::views::filter([&](std::uint32_t row) { return holds(varying, row); }), [&](std::uint32_t row) {
                    [encoder copyFromTexture:every sourceSlice:row sourceLevel:0U toTexture:rows destinationSlice:material_row_slice(varying, row) destinationLevel:0U sliceCount:1U levelCount:1U];
                });
            };
            const packed_float2 extent{texel * static_cast<float>(width), texel * static_cast<float>(height)};
            return schedule.run(Command{.touched = {{.resource = every, .written = false}, {.resource = rows, .written = true}}, .encode = copy})
                .and_then([&] { return schedule.finish(); })
                .transform([&] { return Formed{.maps = {.uniform_texel = survey.texel, .rows = (__bridge void*)rows, .row_mask = varying, .extent = extent}, .rows = rows}; });
        };
        return schedule
            .run(Pass{.kernel = {.name = "material_rows_compared"}, .grid = grid, .textures = {every}, .arguments = {{.slot = 0U, .value = Range{.buffer = found}}, {.slot = 1U, .value = bytes(0U)}}})
            .and_then([&] { return schedule.finish(); })
            .and_then([&] { return stacked(static_cast<std::uint32_t>(std::max(std::popcount(varying), 1))); })
            .and_then(kept);
    };
    const auto refused = texel > 0.0F && std::isfinite(texel) ? std::expected<void, Failure>{} : failure(Cause::invalid, "maps of a program state their extent in meters and the texels along it");
    return refused.and_then([&] { return stacked(material_texel_rows); }).and_then([&](id<MTLTexture> every) {
        const material_domain domain{
            .placement = {.origin = {.x = maps.corner.x, .y = maps.corner.y, .z = 0.0F}, .texel = texel},
            .width = width,
            .height = height,
            .across = metal_wrap_mode_code_clamp,
            .down = metal_wrap_mode_code_clamp
        };
        return baked(program, {.domain = domain, .rows = (__bridge void*)every, .row_mask = (1U << material_texel_rows) - 1U, .pace = pace})
            .and_then([&] { return buffer(library.device(), bytes(material_survey{})); })
            .and_then([&](id<MTLBuffer> found) { return compacted(every, found); });
    });
}

// --- [SCENE]

auto light_kernel() -> graphics::scheduling::Kernel { return {.name = "material_light", .reachable = {"material_path_opening", "material_shadow_cutout", "material_shadow_pane"}}; }

auto relief_layer(id<MTLDevice> device, const material_shape& shape, const Formed& made) -> std::expected<Layer, Failure> {
    auto part = part_of(made.maps);
    auto relief = shape.relief;
    relief.extent = made.maps.extent;
    relief.height = made.maps.uniform_texel.coat_height;
    relief.height_slice = holds(part.varying, coat_row) ? material_row_slice(part.varying, coat_row) : UINT32_MAX;
    const auto& surface = made.maps.uniform_texel.surface;
    const auto varies = [&](material_property property) { return holds(part.varying, property / lanes); };
    const bool sheet = surface.thin_wall >= 1.0F || varies(material_property_thin_wall);
    const bool clear = surface.transmission.w >= 1.0F || varies(material_property_transmission);
    const bool scatters = surface.subsurface.w > 0.0F || simd_reduce_max(surface.scattering.xyz) > 0.0F || varies(material_property_subsurface) || varies(material_property_scattering);
    const auto nodes = std::size_t{relief.columns} * relief.rows;
    const auto triangles = 2U * (nodes - relief.columns - relief.rows + 1U) + 2U;
    const auto meshed = [&](id<MTLBuffer> vertices, id<MTLBuffer> indices) {
        part.vertices = vertices.gpuAddress;
        part.indices = indices.gpuAddress;
        MTL4AccelerationStructureTriangleGeometryDescriptor* const geometry = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
        geometry.vertexBuffer = MTL4BufferRange{part.vertices, vertices.length};
        geometry.vertexStride = sizeof(material_vertex);
        geometry.indexBuffer = MTL4BufferRange{part.indices, indices.length};
        geometry.indexType = MTLIndexTypeUInt32;
        geometry.triangleCount = triangles;
        geometry.opaque = surface.opacity >= 1.0F && !varies(material_property_opacity) && !(sheet && clear);
        return Layer{
            .part = part,
            .geometry = geometry,
            .shadow = sheet && clear ? @"material_shadow_pane" : @"material_shadow_cutout",
            .reached = {vertices, indices},
            .meshed =
                Pass{
                    .kernel = {.name = "material_relief_mesh"},
                    .grid = MTLSizeMake(relief.columns, relief.rows, 1U),
                    .textures = {made.rows, borrowed(shape.positions)},
                    .arguments = {{.slot = 0U, .value = Range{.buffer = vertices}}, {.slot = 1U, .value = Range{.buffer = indices}}, {.slot = 2U, .value = bytes(relief)}}
                },
            .scatters = scatters
        };
    };
    const auto refused = relief.columns < 4U || relief.rows < 4U                                ? failure(Cause::invalid, "a relief takes at least 4 vertices along each side")
                         : relief.form == material_form_positions && shape.positions == nullptr ? failure(Cause::invalid, "a surface given by positions takes their texture")
                                                                                                : std::expected<void, Failure>{};
    return refused.and_then([&] { return buffer(device, sizeof(material_vertex) * nodes); }).and_then([&](id<MTLBuffer> vertices) {
        return buffer(device, 3U * sizeof(std::uint32_t) * triangles).transform([&](id<MTLBuffer> indices) { return meshed(vertices, indices); });
    });
}

auto strand_layer(const material_strand_set& set, const Formed& made) -> Layer {
    const auto points = (__bridge id<MTLBuffer>)set.points;
    const auto segments = (__bridge id<MTLBuffer>)set.segments;
    auto part = part_of(made.maps);
    part.points = points.gpuAddress;
    part.indices = segments.gpuAddress;
    part.fiber = set.fiber;
    MTL4AccelerationStructureCurveGeometryDescriptor* const geometry = [MTL4AccelerationStructureCurveGeometryDescriptor new];
    geometry.controlPointBuffer = MTL4BufferRange{part.points, points.length};
    geometry.controlPointCount = set.point_count;
    geometry.controlPointStride = sizeof(material_strand_point);
    geometry.radiusBuffer = MTL4BufferRange{part.points + offsetof(material_strand_point, radius), points.length - offsetof(material_strand_point, radius)};
    geometry.radiusStride = sizeof(material_strand_point);
    geometry.indexBuffer = MTL4BufferRange{part.indices, segments.length};
    geometry.indexType = MTLIndexTypeUInt32;
    geometry.segmentCount = set.segment_count;
    geometry.segmentControlPointCount = 4U;
    geometry.curveBasis = MTLCurveBasisCatmullRom;
    geometry.curveEndCaps = MTLCurveEndCapsSphere;
    geometry.opaque = YES;
    return {.part = part, .geometry = geometry, .reached = {points, segments}};
}

auto openings_of(material_library& library, const std::vector<Layer>& layers) -> std::expected<id<MTLBuffer>, Failure> {
    return library.machine->pipelines().find(light_kernel()).and_then([&](const Pipeline& pipeline) {
        const auto entries = [&](const Layer& layer) {
            return std::array<MTLResourceID, material_ray_kinds>{
                [pipeline.state functionHandleWithName:@"material_path_opening"].gpuResourceID, [pipeline.state functionHandleWithName:layer.shadow].gpuResourceID
            };
        };
        const auto table = layers | std::views::transform(entries) | std::views::join | std::ranges::to<std::vector>();
        return std::ranges::all_of(table, [](MTLResourceID entry) static { return std::bit_cast<std::uint64_t>(entry) != 0U; }) ? buffer(library.device(), std::as_bytes(std::span{table}))
                                                                                                                                : failure(Cause::unsupported, "the light kernel links no openings");
    });
}

auto raised(material_library& library, const material_body& body) -> std::expected<material_scene, Failure> {
    const auto device = library.device();
    std::vector<Layer> layers{};
    const auto filled = [&](const material_maps& maps) {
        return maps.program != nullptr ? formed(*maps.program, maps, scheduling_pace_shared) : std::expected<Formed, Failure>{Formed{.maps = maps, .rows = borrowed(maps.rows)}};
    };
    const auto added = [&](const Formed& made, Layer layer) {
        layer.reached.append_range(std::views::single(made.rows) | std::views::filter([](id<MTLTexture> _Nullable rows) static { return rows != nil; }));
        layers.push_back(std::move(layer));
    };
    const auto built = [&] -> std::expected<material_scene, Failure> {
        const auto parts = layers | std::views::transform(&Layer::part) | std::ranges::to<std::vector>();
        auto reached = layers | std::views::transform(&Layer::reached) | std::views::join | std::ranges::to<std::vector>();
        NSMutableArray<MTL4AccelerationStructureGeometryDescriptor*>* const geometry = [NSMutableArray arrayWithCapacity:layers.size()];
        std::ranges::for_each(layers, [&](const Layer& layer) { [geometry addObject:layer.geometry]; });
        MTL4PrimitiveAccelerationStructureDescriptor* const described = [MTL4PrimitiveAccelerationStructureDescriptor new];
        described.geometryDescriptors = geometry;
        const auto sizes = [device accelerationStructureSizesWithDescriptor:described];
        const auto traced = [&](id<MTLAccelerationStructure> mesh, id<MTLBuffer> scratch) {
            const auto build = [=](id<MTL4ComputeCommandEncoder> encoder) {
                [encoder buildAccelerationStructure:mesh descriptor:described scratchBuffer:MTL4BufferRange{scratch.gpuAddress, scratch.length}];
            };
            Schedule schedule{*library.machine, library.queue};
            return each(layers | std::views::filter([](const Layer& layer) static { return layer.meshed.has_value(); }), [&](const Layer& layer) {
                return schedule.run(*layer.meshed);
            }).and_then([&] {
                  return schedule.run(Command{.touched = touching(reached, {{.resource = mesh, .written = true}, {.resource = scratch, .written = true}}), .encode = build});
              }).and_then([&] { return schedule.finish(); });
        };
        return required([device newAccelerationStructureWithSize:sizes.accelerationStructureSize], nil, "the device has no memory left", Cause::out_of_memory)
            .and_then([&](id<MTLAccelerationStructure> mesh) {
                return buffer(device, sizes.buildScratchBufferSize)
                    .and_then([&](id<MTLBuffer> scratch) { return traced(mesh, scratch); })
                    .and_then([&] { return openings_of(library, layers); })
                    .and_then([&](id<MTLBuffer> openings) {
                        return buffer(device, std::as_bytes(std::span{parts})).transform([&](id<MTLBuffer> table) {
                            reached.append_range(std::array<id<MTLAllocation>, 2>{openings, mesh});
                            return material_scene{
                                .library = library, .mesh = mesh, .parts = table, .openings = openings, .reached = reached, .scatters = std::ranges::any_of(layers, &Layer::scatters)
                            };
                        });
                    });
            });
    };
    const auto refused = !device.supportsRaytracing || ![device supportsFamily:MTLGPUFamilyApple9] ? failure(Cause::unsupported, "this device has no intersection function buffers")
                         : body.shape_count + body.strand_count == 0U                              ? failure(Cause::invalid, "a body has a surface or strands")
                                                                                                   : std::expected<void, Failure>{};
    return refused
        .and_then([&] {
            return each(viewed(body.shapes, body.shape_count), [&](const material_shape& shape) {
                return filled(shape.maps).and_then([&](const Formed& made) { return relief_layer(device, shape, made).transform([&](const Layer& layer) { added(made, layer); }); });
            });
        })
        .and_then([&] {
            return each(
                viewed(body.strands, body.strand_count), [&](const material_strand_set& set) { return filled(set.maps).transform([&](const Formed& made) { added(made, strand_layer(set, made)); }); });
        })
        .and_then(built);
}

auto lighted(material_scene& scene,
    const material_studio& studio,
    Schedule& schedule,
    const material_shot& shot,
    MTLSize size,
    metal_grid_origin corner,
    const std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)>& targets) -> std::expected<void, Failure> {
    const MTLIntersectionFunctionBufferArguments openings{
        .intersectionFunctionBuffer = scene.openings.gpuAddress, .intersectionFunctionBufferSize = scene.openings.length, .intersectionFunctionStride = sizeof(MTLResourceID)
    };
    auto reached = scene.reached;
    reached.append_range(studio.reached);
    const auto pieces = [](std::size_t whole, std::size_t piece) static { return (whole + piece - 1U) / piece; };
    const auto rows = std::min(std::max(material_stored_paths / size.width / traced_side, 1UZ) * traced_side, size.height);
    const auto surfaces = std::size_t{std::min(shot.bounces, std::uint32_t{material_most_bounces})} + 2U;
    const auto steps = scene.scatters ? 2U * surfaces + std::min(shot.scatterings, std::uint32_t{material_most_scatterings}) : surfaces;
    const auto rounds = pieces(steps, material_path_steps);
    const auto strips = pieces(size.height, rows);
    const auto length = sizeof(material_path) * (rounds > 1U ? size.width * rows : 1U);
    const auto traced = [&](std::size_t index) {
        const auto round = index % rounds;
        const auto sample = index / rounds % shot.samples;
        const auto row = index / rounds / shot.samples * rows;
        const auto drawn = round == 0U && sample == 0U ? targets.size() : 1U;
        material_view view{
            .environment = studio.environment,
            .shot = shot,
            .size = {.x = static_cast<std::uint32_t>(size.width), .y = static_cast<std::uint32_t>(size.height)},
            .corner = corner,
            .light_count = studio.light_count,
            .row = static_cast<std::uint32_t>(row),
            .round = static_cast<std::uint32_t>(round),
            .rounds = static_cast<std::uint32_t>(rounds)
        };
        view.shot.frame += static_cast<std::uint32_t>(sample);
        view.shot.samples = 1U;
        return schedule.run(Pass{
            .kernel = light_kernel(),
            .grid = MTLSizeMake(size.width, std::min(rows, size.height - row), 1U),
            .origin = MTLSizeMake(0U, row, 0U),
            .textures = targets | std::views::take(drawn) | std::ranges::to<std::vector>(),
            .arguments =
                {{.slot = 0U, .value = scene.mesh},
                    {.slot = 1U, .value = Range{.buffer = scene.parts}},
                    {.slot = 2U, .value = bytes(view)},
                    {.slot = 3U, .value = Range{.buffer = studio.lights}},
                    {.slot = 4U, .value = bytes(openings)},
                    {.slot = 5U, .value = Range{.buffer = *scene.paths}}},
            .reached = reached,
            .group = square(traced_side),
            .weight = static_cast<double>(rays_at_surface * std::min(steps, std::size_t{material_path_steps}))
        });
    };
    const auto kept = [&] { return buffer(scene.library.get().device(), length).transform([&](id<MTLBuffer> made) { scene.paths = made; }); };
    return (scene.paths && (*scene.paths).length >= length ? std::expected<void, Failure>{} : kept()).and_then([&] { return each(std::views::indices(strips * shot.samples * rounds), traced); });
}

auto targets_of(const material_picture& picture) -> std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)> {
    std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)> targets{};
    std::ranges::transform(std::bit_cast<std::array<void*, targets.size()>>(picture), targets.begin(), borrowed);
    return targets;
}

auto looked(material_library& library, const material_studio& studio, const material_maps& maps, const material_shot& shot, id<MTLTexture> output, scheduling_pace pace)
    -> std::expected<void, Failure> {
    const auto rounds = std::max((studio.light_count + material_look_lamps - 1U) / material_look_lamps, 1U);
    const auto drawn = [&](const Formed& made) {
        const auto part = part_of(made.maps);
        auto reached = studio.reached;
        reached.append_range(std::views::single(made.rows) | std::views::filter([](id<MTLTexture> _Nullable rows) static { return rows != nil; }));
        Schedule schedule{*library.machine, library.queue, pace.command > 0.0F ? pace : scheduling_pace_frame};
        return each(std::views::indices(rounds), [&](std::uint32_t round) {
            const material_view view{
                .environment = studio.environment,
                .shot = shot,
                .size = {.x = static_cast<std::uint32_t>(output.width), .y = static_cast<std::uint32_t>(output.height)},
                .corner = {},
                .light_count = studio.light_count,
                .round = round,
                .rounds = rounds
            };
            return schedule.run(Pass{
                .kernel = {.name = "material_look"},
                .grid = MTLSizeMake(output.width, output.height, 1U),
                .textures = {output},
                .arguments = {{.slot = 1U, .value = bytes(part)}, {.slot = 2U, .value = bytes(view)}, {.slot = 3U, .value = Range{.buffer = studio.lights}}},
                .reached = reached
            });
        }).and_then([&] { return schedule.finish(); });
    };
    return (maps.program != nullptr ? formed(*maps.program, maps, pace, looked_rows) : std::expected<Formed, Failure>{Formed{.maps = maps, .rows = borrowed(maps.rows)}}).and_then(drawn);
}

// --- [SCREEN]

auto world_to_view(const material_camera& camera) -> simd_float4x4 {
    const auto row = [eye = loaded(camera.eye)](simd_float3 axis) { return simd_make_float4(axis, -simd_dot(axis, eye)); };
    return simd_matrix_from_rows(row(simd_normalize(loaded(camera.across))), row(simd_normalize(loaded(camera.up))), row(-loaded(camera.forward)), simd_float4{0.0F, 0.0F, 0.0F, 1.0F});
}

auto view_to_clip(const material_camera& camera) -> simd_float4x4 {
    const auto parallel = 1.0F - camera.perspective;
    const auto scale = (parallel + camera.perspective * camera.nearest) / (camera.farthest - camera.nearest);
    return simd_matrix_from_rows(simd_float4{1.0F / simd_length(loaded(camera.across)), 0.0F, 0.0F, 0.0F},
        simd_float4{0.0F, 1.0F / simd_length(loaded(camera.up)), 0.0F, 0.0F},
        simd_float4{0.0F, 0.0F, scale, scale * camera.farthest},
        simd_float4{0.0F, 0.0F, -camera.perspective, parallel});
}

auto fitted(material_library& library, MTLSize size, id<MTLTexture> output) -> std::expected<material_scene::Screen, Failure> {
    const auto scaler = [graphics::denoising::described(guide_formats, size, output) newTemporalDenoisedScalerWithDevice:library.device() compiler:library.machine->pipelines().compiler()];
    return required(scaler, nil, "MetalFX makes no scaler between these sizes and formats", Cause::unsupported).and_then([&](id<MTL4FXTemporalDenoisedScaler> made) {
        const auto usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | graphics::denoising::required_usage(made, guide_formats);
        const auto guide = [&](MTLPixelFormat format) { return Transient{.content = Shape{.format = format, .extent = size, .usage = usage}}; };
        const auto guides = guide_formats
                            | std::views::take(std::tuple_size_v<std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)>>)
                            | std::views::transform(guide)
                            | std::ranges::to<std::vector>();
        return Transients::open(library.device(), guides).transform([&](const Transients& held) { return material_scene::Screen{.scaler = made, .guides = held}; });
    });
}

auto shown(material_scene& scene, const material_studio& studio, material_shot shot, id<MTLTexture> output, float scale, scheduling_pace pace) -> std::expected<void, Failure> {
    const auto size = MTLSizeMake(whole(scale * static_cast<float>(output.width)), whole(scale * static_cast<float>(output.height)), 1U);
    const bool fits = scene.screen && scene.screen->fits(size, output);
    const bool restarts = !fits || shot.frame == 0U;
    const auto offset = simd_float(simd_fract((shot.frame + 1.0) * simd_double2{1.0 / plastic_number, 1.0 / (plastic_number * plastic_number)}) - 0.5);
    const auto draw = [&] -> std::expected<void, Failure> {
        const auto& [scaler, guides] = *scene.screen;
        std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)> targets{};
        std::ranges::transform(std::views::indices(targets.size()), targets.begin(), [&](std::size_t at) { return guides.texture(at); });
        graphics::denoising::Temporal_frame frame{.world_to_view = world_to_view(shot.camera), .view_to_clip = view_to_clip(shot.camera), .unshift_pixels = -offset, .restarts = restarts};
        std::ranges::copy(targets, frame.textures.begin());
        graphics::denoising::apply(scaler, frame, output);
        const graphics::scheduling::Framework denoise{.touched = touching(targets, {{.resource = output, .written = true}}), .encode = [denoiser = scaler](id<MTL4CommandBuffer> commands) {
                                                          [denoiser encodeToCommandBuffer:commands];
                                                      }};
        Schedule schedule{*scene.library.get().machine, scene.library.get().queue, pace.command > 0.0F ? pace : scheduling_pace_frame};
        const bool takes = output.storageMode == MTLStorageModePrivate && (output.usage & scaler.outputTextureUsage) == scaler.outputTextureUsage;
        return takes ? lighted(scene, studio, schedule, shot, size, {}, targets).and_then([&] { return schedule.run(denoise); }).and_then([&] { return schedule.finish(); })
                     : failure(Cause::invalid, "MetalFX writes a private texture whose usage allows it");
    };
    shot.jitter = offset;
    shot.seed += std::exchange(shot.frame, 0U);
    return (fits ? std::expected<void, Failure>{} : fitted(scene.library.get(), size, output).transform([&](const material_scene::Screen& made) { scene.screen.emplace(made); })).and_then(draw);
}

// --- [SHEET]

auto drawn(std::span<const material_sheet_layer> layers, const material_sheet& sheet, const material_studio& studio, id<MTLTexture> picture) -> std::expected<void, Failure> {
    auto& library = library_of(*layers.front().program);
    const auto pixels = static_cast<std::uint32_t>(picture.height);
    const auto chosen = views | std::views::filter([&](const Seen& seen) { return (sheet.views & seen.view) != 0U; }) | std::ranges::to<std::vector>();
    const auto lit = [&](material_scene& scene, const std::vector<std::uint32_t>& squares) {
        Schedule schedule{*library.machine, library.queue, sheet.pace};
        return each(squares, [&](std::uint32_t index) {
            const auto& seen = chosen[index];
            const auto span = seen.perspective > 0.0F ? 1.0F : seen.close ? sheet.close_up * sheet.size : sheet.size;
            auto shot = sheet.shot;
            shot.camera = material_camera_aim(stored(sheet.size * seen.eye), stored(sheet.size * seen.target), seen.perspective, span * seen.reach, 1.0F);
            shot.previous = shot.camera;
            return lighted(scene, studio, schedule, shot, square(pixels), {.x = index * pixels, .y = 0U}, {picture});
        }).and_then([&] { return schedule.finish(); });
    };
    std::map<bool, std::map<material_form, std::vector<std::uint32_t>>> bodies{};
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(chosen.size())), [&](std::uint32_t index) { bodies[chosen[index].close][chosen[index].form].push_back(index); });
    const bool fits = !chosen.empty() && pixels > 0U && picture.width == chosen.size() * pixels && picture.pixelFormat == MTLPixelFormatRGBA32Float;
    return !fits ? failure(Cause::invalid, "the picture is a 32-bit float texture of one square for each view, side by side") : each(bodies, [&](const auto& surface) {
        const auto side = surface.first ? macro_margin * sheet.close_up * sheet.size : sheet.size;
        const auto corner = 0.5F * (sheet.size - side);
        std::vector<Formed> sets{};
        const auto baked_layer = [&](const material_sheet_layer& layer) {
            return formed(*layer.program, {.extent = {side, side}, .corner = {corner, corner}, .texels = sheet.texels}, sheet.pace).transform([&](const Formed& made) { sets.push_back(made); });
        };
        const auto bodied = [&](const auto& body) {
            const auto shaped = [&](const material_sheet_layer& layer, const Formed& made) {
                return material_shape{
                    .maps = made.maps,
                    .relief = {
                        .form = body.first,
                        .columns = sheet.cells + 3U,
                        .rows = sheet.cells + 3U,
                        .size = {side, side},
                        .thickness = sheet.thickness * sheet.size,
                        .rounding = sheet.rounding,
                        .center = layer.center,
                        .turn = layer.turn
                    }
                };
            };
            const auto shapes = std::views::zip_transform(shaped, layers, sets) | std::ranges::to<std::vector>();
            return raised(library, {.shapes = shapes.data(), .shape_count = shapes.size()}).and_then([&](material_scene scene) { return lit(scene, body.second); });
        };
        return each(layers, baked_layer).and_then([&] { return each(surface.second, bodied); });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STUDIO]

auto material_studio_create(
    material_library* library, const material_lighting* _Nullable lighting, material_studio* _Nullable* _Nonnull studio, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return handed(target_of(error), target_of(studio), [&] { return lit_by(*library, lighting != nullptr ? *lighting : material_lighting_photographic); });
}

auto material_studio_environment_read(const material_studio* studio, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered) noexcept -> metal_environment {
    std::ranges::for_each(target_of(radiance), [&](void* _Nullable& into) { into = (__bridge void*)studio->radiance; });
    std::ranges::for_each(target_of(filtered), [&](void* _Nullable& into) { into = (__bridge void*)studio->filtered; });
    return studio->environment;
}

auto material_studio_destroy(material_studio* _Nullable studio) noexcept -> void { const std::unique_ptr<material_studio> ended{studio}; }

// --- [SCENE]

auto material_scene_create(material_library* library, const material_body* body, material_scene* _Nullable* _Nonnull scene, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return handed(target_of(error), target_of(scene), [&] { return raised(*library, *body); });
}

auto material_camera_aim(packed_float3 eye, packed_float3 target, float perspective, float reach, float aspect) noexcept -> material_camera {
    const auto toward = loaded(target) - loaded(eye);
    const auto distance = simd_length(toward);
    const auto forward = simd_normalize(toward);
    const auto across = simd_normalize(simd_cross(forward, std::abs(forward.z) < steepest_sine ? simd_float3{0.0F, 0.0F, 1.0F} : simd_float3{0.0F, 1.0F, 0.0F}));
    return {
        .eye = eye,
        .perspective = perspective,
        .forward = stored(forward),
        .nearest = distance / depth_span,
        .across = stored(aspect * reach * across),
        .farthest = distance * depth_span,
        .up = stored(reach * simd_cross(across, forward))
    };
}

auto material_scene_light(
    material_scene* scene, const material_studio* studio, const material_shot* shot, const material_picture* picture, scheduling_pace pace, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto targets = targets_of(*picture);
        const auto size = MTLSizeMake(targets[0].width, targets[0].height, 1U);
        const auto guides = targets | std::views::drop(1U);
        const bool bare = std::ranges::all_of(guides, [](id<MTLTexture> _Nullable guide) static { return guide == nil; });
        const bool paired = std::ranges::all_of(guides, [&](id<MTLTexture> _Nullable guide) { return guide.width == size.width && guide.height == size.height; });
        Schedule schedule{*scene->library.get().machine, scene->library.get().queue, pace};
        return targets[0].pixelFormat != MTLPixelFormatRGBA32Float ? failure(Cause::invalid, "radiance gathers in a 32-bit float texture")
               : !bare && !paired                                  ? failure(Cause::invalid, "the guides of a denoiser come together at the size of the radiance, or not at all")
                                                                   : lighted(*scene, *studio, schedule, *shot, size, {}, targets).and_then([&] { return schedule.finish(); });
    }));
}

auto material_scene_show_supports(void* device) noexcept -> bool {
    const auto gpu = (__bridge id<MTLDevice>)device;
    return gpu.supportsRaytracing && [MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:gpu];
}

auto material_scene_show(
    material_scene* scene, const material_studio* studio, const material_shot* shot, void* output, float scale, scheduling_pace pace, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        return material_scene_show_supports((__bridge void*)scene->library.get().device()) ? shown(*scene, *studio, *shot, (__bridge id<MTLTexture>)output, scale, pace)
                                                                                           : failure(Cause::unsupported, "MetalFX denoises nothing on this device");
    }));
}

auto material_maps_show(material_library* library,
    const material_maps* maps,
    const material_studio* studio,
    const material_shot* shot,
    void* output,
    scheduling_pace pace,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] { return looked(*library, *studio, *maps, *shot, (__bridge id<MTLTexture>)output, pace); }));
}

auto material_scene_destroy(material_scene* _Nullable scene) noexcept -> void { const std::unique_ptr<material_scene> ended{scene}; }

// --- [SHEET]

auto material_sheet_quick_read() noexcept -> material_sheet { return material_sheet_quick; }

auto material_sheet_preview(const material_sheet_layer* layers,
    size_t layer_count,
    const material_sheet* _Nullable sheet,
    const material_studio* _Nullable studio,
    void* picture,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto stacked = viewed(layers, layer_count);
        const auto& wanted = sheet != nullptr ? *sheet : material_sheet_quick;
        const auto into = (__bridge id<MTLTexture>)picture;
        auto lighting = material_lighting_photographic;
        lighting.size = wanted.size;
        return stacked.empty()     ? failure(Cause::invalid, "a preview shows at least one layer")
               : studio != nullptr ? drawn(stacked, wanted, *studio, into)
                                   : lit_by(library_of(*stacked.front().program), lighting).and_then([&](const material_studio& made) { return drawn(stacked, wanted, made, into); });
    }));
}

#pragma clang assume_nonnull end
