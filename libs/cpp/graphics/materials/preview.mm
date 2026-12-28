#include "graphics/materials/preview.h"

#include <simd/simd.h>

#include <bit>
#include <cmath>
#include <compare>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>

#include "graphics/materials/library.hpp"
#include "graphics/reconstruction/denoised_scaling.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using graphics::materials::answered;
using graphics::materials::available;
using graphics::materials::Baked_maps;
using graphics::materials::borrowed;
using graphics::materials::independent;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::library_of;
using graphics::scheduling::Access;
using graphics::scheduling::aliases;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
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
using graphics::scheduling::viewed;

// --- [TYPES] ---------------------------------------------------------------------------

struct material_studio {
    std::shared_ptr<const Library> library;
    id<MTLTexture> radiance;
    id<MTLTexture> filtered;
    id<MTLBuffer> lights;
    std::vector<id<MTLAllocation>> reached;
    metal_environment environment;
    std::uint32_t light_count;
};

struct material_scene {
    struct Temporal_scaler {
        id<MTL4FXTemporalDenoisedScaler> scaler;
        Transients guides;

        auto fits(MTLSize size, id<MTLTexture> output) const -> bool {
            return scaler.inputWidth == size.width && scaler.inputHeight == size.height && scaler.outputWidth == output.width && scaler.outputHeight == output.height
                   && scaler.outputTextureFormat == output.pixelFormat;
        }
    };

    struct View_history {
        __weak id<MTLTexture> _Nullable destination;
        __weak id<MTLBuffer> _Nullable lighting{};
        std::mutex turn;
        std::optional<Temporal_scaler> screen{};
        material_camera camera{};
        std::uint32_t frame{};

        explicit View_history(id<MTLTexture> output)
            : destination{output} {}
    };

    struct Temporal_views {
        std::mutex turn;
        std::vector<std::shared_ptr<View_history>> views{};

        auto stream(id<MTLTexture> output) -> std::shared_ptr<View_history> {
            const std::unique_lock lock{turn};
            std::erase_if(views, [](const auto& held) static { return held->destination == nil; });
            const auto found = std::ranges::find_if(views, [&](const auto& held) { return held->destination == output; });
            return found != views.end() ? *found : views.emplace_back(std::make_shared<View_history>(output));
        }
    };

    std::shared_ptr<const Library> library;
    id<MTLAccelerationStructure> mesh;
    id<MTLBuffer> parts;
    id<MTLBuffer> openings;
    std::vector<id<MTLAllocation>> reached;
    bool scatters;
    std::unique_ptr<Temporal_views> temporal{std::make_unique<Temporal_views>()};
};

namespace {

struct Scene_geometry {
    material_part part;
    MTL4AccelerationStructureGeometryDescriptor* geometry;
    NSString* shadow{@"material_shadow_cutout"};
    std::vector<id<MTLAllocation>> reached;
    std::optional<Pass> meshed{};
    bool scatters{};
};

struct Sheet_view {
    material_view_flags view;
    simd_float3 eye;
    float reach;
    material_form form{material_form_plane};
    bool close{};
    float perspective{1.0F};
    simd_float3 target{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto traced_rows = (material_stored_rows(material_property_pores) - 1U) | material_stored_rows(material_property_glint_density, material_property_slope_covariance);
constexpr auto looked_rows = traced_rows | material_stored_rows(material_property_sky);
constexpr auto coat_row = material_row(material_property_coat_height);
constexpr auto traced_side = 8UZ;
constexpr auto rays_at_surface = 3U;
constexpr auto filtered_levels = 5UZ;
constexpr auto plastic_number = 1.324717957244746;
constexpr auto depth_span = 100.0F;
constexpr auto steepest_sine = 0.999F;
constexpr auto macro_margin = 1.5F;
constexpr std::array<MTLPixelFormat, std::to_underlying(graphics::reconstruction::Guide::reactive) + 1UZ> guide_formats{
    MTLPixelFormatRGBA32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, MTLPixelFormatRG16Float, MTLPixelFormatR16Float
};

constexpr std::array views{
    Sheet_view{.view = material_view_flags_whole, .eye = {0.0F, 0.0F, 3.0F}, .reach = 0.48F, .perspective = 0.0F},
    Sheet_view{.view = material_view_flags_grazing, .eye = {-0.16F, -0.5F, 0.34F}, .reach = 0.36F, .target = {0.0F, -0.06F, 0.0F}},
    Sheet_view{.view = material_view_flags_macro, .eye = {0.0F, 0.0F, 3.0F}, .reach = 0.5F, .close = true, .perspective = 0.0F},
    Sheet_view{.view = material_view_flags_sphere, .eye = {0.0F, -1.3F, 0.55F}, .reach = 0.157F, .form = material_form_sphere},
    Sheet_view{.view = material_view_flags_cube, .eye = {-0.9F, -1.15F, 0.75F}, .reach = 0.18F, .form = material_form_cube}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

auto loaded(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

auto square(std::size_t side) -> MTLSize { return MTLSizeMake(side, side, 1U); }

auto whole(float length) -> std::uint32_t { return static_cast<std::uint32_t>(std::max(std::rint(length), 1.0F)); }

auto usable(const material_camera& camera) -> bool {
    const auto axis = [](packed_float3 value) static {
        const auto length = simd_length_squared(loaded(value));
        return length > 0.0F && std::isfinite(length);
    };
    return axis(camera.across) && axis(camera.up) && axis(camera.forward) && std::isfinite(simd_length_squared(loaded(camera.eye))) && camera.perspective >= 0.0F && camera.perspective <= 1.0F
           && camera.nearest >= 0.0F && camera.farthest > camera.nearest && std::isfinite(camera.farthest);
}

auto handle(id<MTLTexture> _Nullable image) -> std::uint64_t { return image != nil ? std::bit_cast<std::uint64_t>(image.gpuResourceID) : 0U; }

auto touching(const std::ranges::input_range auto& read, std::vector<Access> touched) -> std::vector<Access> {
    touched.append_range(read | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource, .written = false}; }));
    return touched;
}

// --- [OWNERSHIP]

template <typename Made>
auto handed(std::optional<const material_error* _Nullable&> error, std::optional<Made* _Nullable&> into, std::invocable auto make) noexcept -> material_status {
    return answered(error, contain([&] { return make().transform([&](Made made) { *into = std::make_unique<Made>(std::move(made)).release(); }); }));
}

auto compatible(const Library& library, std::optional<const material_program&> program) -> std::expected<void, Failure> {
    const auto accepts = [&](const Library& origin) {
        return graphics::scheduling::valid(
            {{.holds = origin.device() == library.device(), .reason = "the program and the scene use different devices"},
                {.holds = &origin == &library, .reason = "the program belongs to another material library"}});
    };
    return program ? accepts(library_of(*program)) : std::expected<void, Failure>{};
}

auto compatible(const Library& library, const material_studio& studio) -> std::expected<void, Failure> {
    return graphics::scheduling::valid(
        {{.holds = studio.lights.device == library.device(), .reason = "the scene and lights use different devices"},
            {.holds = studio.library.get() == &library, .reason = "the studio belongs to another material library"}});
}

// --- [STUDIO]

auto make_studio(const Library& library, const material_lighting& lighting) -> std::expected<material_studio, Failure> {
    const auto lights = viewed(lighting.lights, lighting.light_count);
    const auto textures = viewed(lighting.textures, lighting.textures != nullptr ? lighting.light_count : 0U);
    const auto images_of = [](const material_light_textures& images) static { return std::array{borrowed(images.picture), borrowed(images.profile), borrowed(images.mask)}; };
    const auto readable = [&](id<MTLTexture> _Nullable image) { return image == nil || library.accepts(image, MTLTextureUsageShaderRead); };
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
            .textures = {levels_of(radiance, 0U), borrowed(lighting.panorama)},
            .arguments = {{.slot = 0U, .value = bytes(lighting.backdrop)}}
        };
        const Command halved{.touched = {{.resource = radiance, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder generateMipmapsForTexture:radiance]; }};
        const auto softened = [&](std::size_t level) {
            const std::array place{static_cast<std::uint32_t>(level), static_cast<std::uint32_t>(filtered_levels)};
            return Pass{
                .kernel = {.name = "environment_filter"},
                .grid = square(lighting.filtered_side >> level),
                .textures = {levels_of(filtered, level)},
                .arguments = {{.slot = 0U, .value = bytes(measured)}, {.slot = 1U, .value = bytes(place)}},
                .reached = {radiance}
            };
        };
        const auto table = std::views::indices(lights.size()) | std::views::transform(placed) | std::ranges::to<std::vector>();
        auto reached = std::vector<id<MTLAllocation>>{radiance, filtered};
        reached.append_range(textures | std::views::transform(images_of) | std::views::join | std::views::filter([](id<MTLTexture> _Nullable image) static { return image != nil; }));
        Schedule schedule{*library.machine, library.queue};
        return schedule
            .finish([&] {
                return schedule.run(seen).and_then([&] { return schedule.run(halved); }).and_then([&] {
                    return each(std::views::indices(filtered_levels) | std::views::transform(softened), [&](const Pass& pass) { return schedule.run(pass); });
                });
            })
            .and_then([&] { return buffer(library.device(), std::as_bytes(std::span{table})); })
            .transform([&](id<MTLBuffer> held) {
                return material_studio{
                    .library = library.shared_from_this(),
                    .radiance = radiance,
                    .filtered = filtered,
                    .lights = held,
                    .reached = std::move(reached),
                    .environment = {.radiance = measured.radiance, .filtered = measured.filtered, .turn = lighting.turn, .gain = lighting.gain},
                    .light_count = static_cast<std::uint32_t>(lights.size())
                };
            });
    };
    const auto map = [&](std::uint32_t side, std::size_t levels) { return texture(library.device(), {.format = MTLPixelFormatRGBA32Float, .extent = square(side), .levels = levels}); };
    const bool halves = std::has_single_bit(lighting.side) && std::has_single_bit(lighting.filtered_side) && lighting.filtered_side >> filtered_levels > 0U;
    const auto refused = !halves ? failure(Cause::invalid, std::format("maps of the surroundings take sides that are powers of 2, the filtered one at least {}", 1U << filtered_levels))
                         : std::max(lighting.side, lighting.filtered_side) > library.longest_side() ? failure(Cause::invalid, "the lighting map exceeds this device's texture dimensions")
                         : !(lighting.size > 0.0F) || !std::isfinite(lighting.size)                 ? failure(Cause::invalid, "the lights state no finite positive size")
                         : lights.size() != lighting.light_count || lights.size() > metal_most_lamps
                             ? failure(Cause::invalid, std::format("a studio takes a list of up to {} lights", std::to_underlying(metal_most_lamps)))
                         : !readable(borrowed(lighting.panorama)) || !std::ranges::all_of(textures | std::views::transform(images_of) | std::views::join, readable)
                             ? failure(Cause::invalid, "the panorama and light maps must be readable on the studio device")
                             : std::expected<void, Failure>{};
    return refused.and_then([&] { return map(lighting.side, static_cast<std::size_t>(std::bit_width(lighting.side))); }).and_then([&](id<MTLTexture> radiance) {
        return map(lighting.filtered_side, filtered_levels).and_then([&](id<MTLTexture> filtered) { return mapped(radiance, filtered); });
    });
}

// --- [MAPS]

auto has_row(std::uint32_t rows, std::uint32_t row) -> bool { return (rows >> row & 1U) != 0U; }

auto part_of(const material_maps& maps) -> material_part {
    return {.uniform_texel = maps.uniform_texel, .rows = {handle(borrowed(maps.rows))}, .extent = maps.extent, .varying = maps.rows != nullptr ? maps.row_mask : 0U};
}

struct Map_cache {
    struct Key {
        const material_program* program;
        std::uint32_t texels;
        std::array<float, 2U> corner;
        std::array<float, 2U> extent;

        auto operator<=>(const Key&) const = default;
    };

    std::reference_wrapper<const Library> library;
    scheduling_pace pace;
    std::uint32_t wanted{traced_rows};
    std::map<Key, Baked_maps> baked{};

    auto formed(const material_maps& maps) -> std::expected<Baked_maps, Failure> {
        const auto& held = library.get();
        const auto provided = [&] -> std::expected<Baked_maps, Failure> {
            const auto rows = borrowed(maps.rows);
            return held.rows(rows, maps.row_mask, MTLTextureUsageShaderRead) ? std::expected<Baked_maps, Failure>{Baked_maps{.maps = maps, .rows = rows}}
                                                                             : failure(Cause::invalid, "the row mask and readable floating point array do not describe the same rows on this device");
        };
        const auto rendered = [&](const material_program& program) -> std::expected<Baked_maps, Failure> {
            const Key key{.program = &program, .texels = maps.texels, .corner = {maps.corner.x, maps.corner.y}, .extent = {maps.extent.x, maps.extent.y}};
            const auto found = baked.find(key);
            const auto texel = std::max(maps.extent.x, maps.extent.y) / static_cast<float>(maps.texels);
            const auto made = [&] {
                const material_domain domain{
                    .placement = {.origin = {.x = maps.corner.x, .y = maps.corner.y, .z = 0.0F}, .texel = texel},
                    .width = whole(maps.extent.x / texel),
                    .height = whole(maps.extent.y / texel),
                    .across = metal_wrap_mode_code_clamp,
                    .down = metal_wrap_mode_code_clamp
                };
                return graphics::materials::rasterized(program, domain, pace, wanted).transform([&](Baked_maps result) { return baked.emplace(key, std::move(result)).first->second; });
            };
            return found != baked.end()                                                                                 ? std::expected<Baked_maps, Failure>{found->second}
                   : maps.texels == 0U || maps.texels > held.longest_side() || !(texel > 0.0F) || !std::isfinite(texel) ? failure(Cause::invalid, "the maps exceed this device's resolution")
                                                                                                                        : made();
        };
        const bool metric = maps.extent.x > 0.0F && maps.extent.y > 0.0F && std::isfinite(maps.extent.x) && std::isfinite(maps.extent.y);
        return !metric                                                          ? failure(Cause::invalid, "maps state their finite positive extent in meters")
               : maps.program == nullptr                                        ? provided()
               : !std::isfinite(maps.corner.x) || !std::isfinite(maps.corner.y) ? failure(Cause::invalid, "the bake needs a finite corner")
                                                                                : rendered(*maps.program);
    }
};

// --- [SCENE]

auto light_kernel() -> graphics::scheduling::Kernel { return {.name = "material_light", .reachable = {"material_path_opening", "material_shadow_cutout", "material_shadow_pane"}}; }

auto relief_layer(const Library& library, const material_shape& shape, const Baked_maps& made) -> std::expected<Scene_geometry, Failure> {
    const auto device = library.device();
    auto part = part_of(made.maps);
    auto relief = shape.relief;
    relief.extent = made.maps.extent;
    relief.height = made.maps.uniform_texel.coat_height;
    relief.height_slice = has_row(part.varying, coat_row) ? material_row_slice(part.varying, coat_row) : UINT32_MAX;
    const auto& surface = made.maps.uniform_texel.surface;
    const auto varies = [&](material_property property) { return has_row(part.varying, material_row(property)); };
    const bool sheet = surface.thin_wall >= 1.0F || varies(material_property_thin_wall);
    const bool clear = surface.transmission.w >= 1.0F || varies(material_property_transmission);
    const bool scatters = surface.subsurface.w > 0.0F || simd_reduce_max(surface.scattering.xyz) > 0.0F || varies(material_property_subsurface) || varies(material_property_scattering);
    const auto nodes = std::size_t{relief.columns} * relief.rows;
    const auto cells = std::size_t{std::max(relief.columns, 1U) - 1U} * (std::max(relief.rows, 1U) - 1U);
    const auto corners = std::saturating_mul(6UZ, cells + 1U);
    const bool cube = relief.form == material_form_cube;
    const auto positions = relief.form == material_form_positions ? borrowed(shape.positions) : nil;
    const auto meshed = [&](id<MTLBuffer> vertices, id<MTLBuffer> indices) {
        part.vertices = vertices.gpuAddress;
        part.indices = indices.gpuAddress;
        MTL4AccelerationStructureTriangleGeometryDescriptor* const geometry = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
        geometry.vertexBuffer = MTL4BufferRange{part.vertices, vertices.length};
        geometry.vertexStride = sizeof(material_vertex);
        geometry.indexBuffer = MTL4BufferRange{part.indices, indices.length};
        geometry.indexType = MTLIndexTypeUInt32;
        geometry.triangleCount = corners / 3U;
        geometry.opaque = surface.opacity >= 1.0F && !varies(material_property_opacity) && !(sheet && clear);
        return Scene_geometry{
            .part = part,
            .geometry = geometry,
            .shadow = sheet && clear ? @"material_shadow_pane" : @"material_shadow_cutout",
            .reached = {vertices, indices},
            .meshed =
                Pass{
                    .kernel = {.name = "material_relief_mesh"},
                    .grid = MTLSizeMake(relief.columns, relief.rows, 1U),
                    .textures = {made.rows, positions},
                    .arguments = {{.slot = 0U, .value = Range{.buffer = vertices}}, {.slot = 1U, .value = Range{.buffer = indices}}, {.slot = 2U, .value = bytes(relief)}}
                },
            .scatters = scatters
        };
    };
    const auto refused = graphics::scheduling::valid(
        {{.holds = relief.form <= material_form_positions, .reason = "the relief names no supported shape"},
            {.holds = relief.columns >= 4U && relief.rows >= 4U && std::in_range<std::uint32_t>(corners), .reason = "a relief needs four or more vertices along each side and 32-bit triangle indices"},
            {.holds = relief.size.x > 0.0F && relief.size.y > 0.0F && std::isfinite(relief.size.x) && std::isfinite(relief.size.y), .reason = "a relief needs a finite positive extent"},
            {.holds = !cube || (relief.columns >= 8U && relief.rows >= 6U && relief.rounding > 0.0F && relief.rounding <= 1.0F),
                .reason = "a cube needs a rounded grid with at least two vertices across each face"},
            {.holds = relief.form != material_form_positions || library.accepts(positions, MTLTextureUsageShaderRead), .reason = "a surface given by positions needs a readable map on this device"}});
    return refused.and_then([&] { return buffer(device, sizeof(material_vertex) * nodes); }).and_then([&](id<MTLBuffer> vertices) {
        return buffer(device, sizeof(std::uint32_t) * corners).transform([&](id<MTLBuffer> indices) { return meshed(vertices, indices); });
    });
}

auto strand_layer(const Library& library, const material_strand_set& set, const Baked_maps& made) -> std::expected<Scene_geometry, Failure> {
    constexpr auto controls = 4UZ;
    const auto points = (__bridge id<MTLBuffer>)set.points;
    const auto segments = (__bridge id<MTLBuffer>)set.segments;
    const auto device = library.device();
    const auto point_bytes = std::saturating_mul(set.point_count, sizeof(material_strand_point));
    const auto index_bytes = std::saturating_mul(set.segment_count, sizeof(std::uint32_t));
    const auto arranged = [&](id<MTLBuffer> indices) -> std::expected<Scene_geometry, Failure> {
        auto part = part_of(made.maps);
        part.points = points.gpuAddress;
        part.indices = indices.gpuAddress;
        part.fiber = set.fiber;
        MTL4AccelerationStructureCurveGeometryDescriptor* const geometry = [MTL4AccelerationStructureCurveGeometryDescriptor new];
        geometry.controlPointBuffer = MTL4BufferRange{part.points, point_bytes};
        geometry.controlPointCount = set.point_count;
        geometry.controlPointStride = sizeof(material_strand_point);
        geometry.radiusBuffer = MTL4BufferRange{part.points + offsetof(material_strand_point, radius), point_bytes - offsetof(material_strand_point, radius)};
        geometry.radiusStride = sizeof(material_strand_point);
        geometry.indexBuffer = MTL4BufferRange{part.indices, index_bytes};
        geometry.indexType = MTLIndexTypeUInt32;
        geometry.segmentCount = set.segment_count;
        geometry.segmentControlPointCount = controls;
        geometry.curveBasis = MTLCurveBasisCatmullRom;
        geometry.curveEndCaps = MTLCurveEndCapsSphere;
        geometry.opaque = YES;
        const auto starts = viewed(static_cast<const std::uint32_t*>(indices.contents), set.segment_count);
        return std::ranges::all_of(starts, [&](std::uint32_t first) { return first <= set.point_count - controls; })
                   ? std::expected<Scene_geometry, Failure>{Scene_geometry{.part = part, .geometry = geometry, .reached = {points, indices}}}
                   : failure(Cause::invalid, "a strand segment reaches past its control points");
    };
    const auto copied = [&](id<MTLBuffer> indices) {
        Schedule schedule{*library.machine, library.queue};
        const auto copy = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder copyFromBuffer:segments sourceOffset:0U toBuffer:indices destinationOffset:0U size:index_bytes]; };
        return schedule.finish(schedule.run(Command{.touched = {{.resource = segments}, {.resource = indices, .written = true}}, .encode = copy, .bytes = index_bytes})).and_then([&] {
            return arranged(indices);
        });
    };
    return points.device != device || segments.device != device || aliases(points, segments) ? failure(Cause::invalid, "strands need distinct point and index buffers on this device")
           : set.point_count < controls || !std::in_range<std::uint32_t>(set.point_count) || point_bytes > points.length
               ? failure(Cause::invalid, "the strand buffer does not hold its Catmull-Rom control points")
           : set.segment_count == 0U || !std::in_range<std::uint32_t>(set.segment_count) || index_bytes > segments.length
               ? failure(Cause::invalid, "the strand index buffer does not hold its segments")
               : buffer(device, index_bytes, MTLResourceStorageModeShared).and_then(copied);
}

auto openings_of(const Library& library, const std::vector<Scene_geometry>& layers) -> std::expected<id<MTLBuffer>, Failure> {
    return library.machine->pipelines().find(light_kernel()).and_then([&](const Pipeline& pipeline) {
        const auto entries = [&](const Scene_geometry& layer) {
            return std::array<MTLResourceID, material_ray_kinds>{
                [pipeline.state() functionHandleWithName:@"material_path_opening"].gpuResourceID, [pipeline.state() functionHandleWithName:layer.shadow].gpuResourceID
            };
        };
        const auto table = layers | std::views::transform(entries) | std::views::join | std::ranges::to<std::vector>();
        return std::ranges::all_of(table, [](MTLResourceID entry) static { return std::bit_cast<std::uint64_t>(entry) != 0U; }) ? buffer(library.device(), std::as_bytes(std::span{table}))
                                                                                                                                : failure(Cause::unsupported, "the light kernel links no openings");
    });
}

auto make_scene(const Library& library, const material_body& body) -> std::expected<material_scene, Failure> {
    const auto device = library.device();
    Map_cache surfaces{.library = library, .pace = scheduling_pace_shared};
    std::vector<Scene_geometry> layers{};
    const auto added = [&](const Baked_maps& made, Scene_geometry layer) {
        layer.reached.append_range(filled(made.rows));
        layers.push_back(std::move(layer));
    };
    const auto built = [&] -> std::expected<material_scene, Failure> {
        const auto parts = layers | std::views::transform(&Scene_geometry::part) | std::ranges::to<std::vector>();
        auto reached = layers | std::views::transform(&Scene_geometry::reached) | std::views::join | std::ranges::to<std::vector>();
        NSMutableArray<MTL4AccelerationStructureGeometryDescriptor*>* const geometry = [NSMutableArray arrayWithCapacity:layers.size()];
        std::ranges::for_each(layers, [&](const Scene_geometry& layer) { [geometry addObject:layer.geometry]; });
        MTL4PrimitiveAccelerationStructureDescriptor* const described = [MTL4PrimitiveAccelerationStructureDescriptor new];
        described.geometryDescriptors = geometry;
        const auto sizes = [device accelerationStructureSizesWithDescriptor:described];
        const auto traced = [&](id<MTLAccelerationStructure> mesh, id<MTLBuffer> scratch) {
            const auto build = [=](id<MTL4ComputeCommandEncoder> encoder) {
                [encoder buildAccelerationStructure:mesh descriptor:described scratchBuffer:MTL4BufferRange{scratch.gpuAddress, scratch.length}];
            };
            Schedule schedule{*library.machine, library.queue};
            return schedule.finish([&] {
                return each(layers | std::views::filter([](const Scene_geometry& layer) static { return layer.meshed.has_value(); }), [&](const Scene_geometry& layer) {
                    return schedule.run(*layer.meshed);
                }).and_then([&] { return schedule.run(Command{.touched = touching(reached, {{.resource = mesh, .written = true}, {.resource = scratch, .written = true}}), .encode = build}); });
            });
        };
        const auto length = sizes.accelerationStructureSize;
        const auto fits = length > 0U && std::saturating_add(length, sizes.buildScratchBufferSize) <= available(device);
        return required(fits ? [device newAccelerationStructureWithSize:length] : nil, nil, "the scene and its build storage do not fit on this device", Cause::out_of_memory)
            .and_then([&](id<MTLAccelerationStructure> mesh) {
                return buffer(device, sizes.buildScratchBufferSize)
                    .and_then([&](id<MTLBuffer> scratch) { return traced(mesh, scratch); })
                    .and_then([&] { return openings_of(library, layers); })
                    .and_then([&](id<MTLBuffer> openings) {
                        return buffer(device, std::as_bytes(std::span{parts})).transform([&](id<MTLBuffer> table) {
                            reached.append_range(std::array<id<MTLAllocation>, 2>{openings, mesh});
                            return material_scene{
                                .library = library.shared_from_this(),
                                .mesh = mesh,
                                .parts = table,
                                .openings = openings,
                                .reached = std::move(reached),
                                .scatters = std::ranges::any_of(layers, &Scene_geometry::scatters)
                            };
                        });
                    });
            });
    };
    const auto shapes = viewed(body.shapes, body.shape_count);
    const auto strands = viewed(body.strands, body.strand_count);
    const auto maps = std::views::concat(shapes | std::views::transform(&material_shape::maps), strands | std::views::transform(&material_strand_set::maps));
    const auto count = std::saturating_add(body.shape_count, body.strand_count);
    const auto assembled = [&](const auto& section, const auto build) {
        return surfaces.formed(section.maps).and_then([&](const Baked_maps& made) { return build(library, section, made).transform([&](Scene_geometry layer) { added(made, std::move(layer)); }); });
    };
    const auto assemble = [&] {
        return !device.supportsRaytracing || ![device supportsFamily:MTLGPUFamilyApple9] ? failure(Cause::unsupported, "this device has no intersection function buffers")
                                                                                         : each(shapes, [&](const material_shape& shape) { return assembled(shape, relief_layer); }).and_then([&] {
                                                                                               return each(strands, [&](const material_strand_set& set) { return assembled(set, strand_layer); });
                                                                                           });
    };
    return count == 0U || count > UINT32_MAX / material_ray_kinds || shapes.size() != body.shape_count || strands.size() != body.strand_count
               ? failure(Cause::invalid, "a body needs addressable surfaces or strands")
               : each(maps, [&](const material_maps& source) { return compatible(library, target_of(source.program)); }).and_then(assemble).and_then(built);
}

auto trace_scene(const material_scene& scene,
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
    const auto device = scene.library->device();
    const auto capacity = std::min<std::uint64_t>(available(device), device.maxBufferLength) / sizeof(material_path);
    const auto full = static_cast<std::size_t>(std::min<std::uint64_t>(capacity, material_stored_paths)) / std::max(size.width, 1UZ);
    const auto surfaces = std::size_t{std::min(shot.bounces, std::uint32_t{material_most_bounces})} + 2U;
    const auto steps = scene.scatters ? 2U * surfaces + std::min(shot.scatterings, std::uint32_t{material_most_scatterings}) : surfaces;
    const auto rounds = pieces(steps, material_path_steps);
    const auto rows = rounds == 1U ? size.height : std::min(size.height, full >= traced_side ? full / traced_side * traced_side : full);
    const auto strips = pieces(size.height, std::max(rows, 1UZ));
    const auto length = sizeof(material_path) * (rounds > 1U ? size.width * rows : 1U);
    const auto traced = [&](id<MTLBuffer> paths, std::size_t index) {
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
        view.shot.previous = usable(shot.previous) ? shot.previous : shot.camera;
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
                    {.slot = 5U, .value = Range{.buffer = paths}}},
            .reached = reached,
            .group = square(traced_side),
            .weight = static_cast<double>(rays_at_surface * std::min(steps, std::size_t{material_path_steps}))
        });
    };
    const auto guides = targets | std::views::drop(1U);
    const bool bare = std::ranges::all_of(guides, [](id<MTLTexture> _Nullable guide) static { return guide == nil; });
    const auto paired = [&](const auto& pair) {
        const auto& [guide, expected] = pair;
        const auto format = guide.pixelFormat;
        const bool fits = format == MTLPixelFormatRGBA16Float || format == MTLPixelFormatRGBA32Float
                          || (expected == MTLPixelFormatRG16Float && (format == MTLPixelFormatRG16Float || format == MTLPixelFormatRG32Float))
                          || ((expected == MTLPixelFormatR16Float || expected == MTLPixelFormatR32Float) && (format == MTLPixelFormatR16Float || format == MTLPixelFormatR32Float));
        return fits && guide.width == size.width && guide.height == size.height && scene.library->accepts(guide, MTLTextureUsageShaderWrite);
    };
    const auto picture = targets.front();
    return !scene.library->accepts(picture, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite) || picture.pixelFormat != MTLPixelFormatRGBA32Float
               ? failure(Cause::invalid, "radiance gathers in a readable and writable 32-bit float texture on this device")
           : !bare && !std::ranges::all_of(std::views::zip(guides, guide_formats | std::views::drop(1U)), paired)
               ? failure(Cause::invalid, "the six floating point guides must be writable together at the size of the radiance")
           : !independent(targets, reached) ? failure(Cause::invalid, "the picture and guides overlap one another or a scene input")
           : !usable(shot.camera) || shot.samples == 0U || shot.samples > 65536U || shot.frame > UINT32_MAX - (shot.samples - 1U) || shot.bounces > material_most_bounces
                   || shot.scatterings > material_most_scatterings
               ? failure(Cause::invalid, "the camera or path sample range is outside the shot limits")
           : rows == 0U ? failure(Cause::out_of_memory, "a row of paths does not fit in device memory")
                        : buffer(device, length).and_then([&](id<MTLBuffer> paths) {
                              return each(std::views::indices(strips * shot.samples * rounds), [&](std::size_t index) { return traced(paths, index); });
                          });
}

auto targets_of(const material_picture& picture) -> std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)> {
    std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)> targets{};
    std::ranges::transform(std::bit_cast<std::array<void*, targets.size()>>(picture), targets.begin(), borrowed);
    return targets;
}

auto render_maps(const material_studio& studio, const material_maps& maps, const material_shot& shot, id<MTLTexture> output, scheduling_pace pace) -> std::expected<void, Failure> {
    const auto& library = *studio.library;
    const auto rounds = std::max((studio.light_count + material_look_lamps - 1U) / material_look_lamps, 1U);
    const auto drawn = [&](const Baked_maps& made) {
        const auto part = part_of(made.maps);
        auto reached = studio.reached;
        reached.append_range(filled(made.rows));
        Schedule schedule{*library.machine, library.queue, pace.command > 0.0F ? pace : scheduling_pace_frame};
        return schedule.finish([&] {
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
            });
        });
    };
    return !usable(shot.camera) ? failure(Cause::invalid, "the view requires a camera and lights on this device")
           : !library.accepts(output, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite) || (output.pixelFormat != MTLPixelFormatRGBA16Float && output.pixelFormat != MTLPixelFormatRGBA32Float)
               ? failure(Cause::invalid, "a flat view uses a readable and writable RGBA floating point texture")
           : !independent(std::array{output}, studio.reached) || (maps.program == nullptr && aliases(output, borrowed(maps.rows)))
               ? failure(Cause::invalid, "the view overlaps a material or light map")
               : Map_cache{.library = library, .pace = pace, .wanted = looked_rows}.formed(maps).and_then(drawn);
}

// --- [TEMPORAL_SCALING]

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

auto make_temporal_scaler(const Library& library, MTLSize size, id<MTLTexture> output) -> std::expected<material_scene::Temporal_scaler, Failure> {
    const auto scaler = [graphics::reconstruction::create_scaler_descriptor(guide_formats, size, output) newTemporalDenoisedScalerWithDevice:library.device()
                                                                                                                                    compiler:library.machine->pipelines().compiler()];
    return required(scaler, nil, "MetalFX makes no scaler between these sizes and formats", Cause::unsupported).and_then([&](id<MTL4FXTemporalDenoisedScaler> made) {
        const auto guide = [&](std::size_t index) {
            const auto usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | graphics::reconstruction::guide_bindings[index].usage(made);
            return Transient{.content = Shape{.format = guide_formats[index], .extent = size, .usage = usage}};
        };
        const auto guides = std::views::indices(sizeof(material_picture) / sizeof(void*)) | std::views::transform(guide) | std::ranges::to<std::vector>();
        return Transients::open(library.device(), guides).transform([&](const Transients& held) { return material_scene::Temporal_scaler{.scaler = made, .guides = held}; });
    });
}

auto render_scene(material_scene& scene, const material_studio& studio, material_shot shot, id<MTLTexture> output, float scale, scheduling_pace pace) -> std::expected<void, Failure> {
    const auto stream = scene.temporal->stream(output);
    auto& history = *stream;
    const std::unique_lock turn{history.turn};
    const auto size = MTLSizeMake(whole(scale * static_cast<float>(output.width)), whole(scale * static_cast<float>(output.height)), 1U);
    const auto sequence = shot.frame;
    const auto& previous = shot.previous.farthest > shot.previous.nearest ? shot.previous : shot.camera;
    const bool fits = history.screen && history.screen->fits(size, output);
    const bool proceeds = fits && history.lighting == studio.lights && sequence > 0U && sequence - 1U == history.frame
                          && std::ranges::equal(std::as_bytes(std::span{&previous, 1UZ}).first(offsetof(material_camera, reserved)),
                              std::as_bytes(std::span{&history.camera, 1UZ}).first(offsetof(material_camera, reserved)));
    const auto offset = simd_float(simd_fract((sequence + 1.0) * simd_double2{1.0 / plastic_number, 1.0 / (plastic_number * plastic_number)}) - 0.5);
    const auto draw = [&](const material_scene::Temporal_scaler& screen) -> std::expected<void, Failure> {
        const auto& [scaler, guides] = screen;
        std::array<id<MTLTexture> _Nullable, sizeof(material_picture) / sizeof(void*)> targets{};
        std::ranges::transform(std::views::indices(targets.size()), targets.begin(), [&](std::size_t at) { return guides.texture(at); });
        graphics::reconstruction::Temporal_frame frame{
            .world_to_view = world_to_view(shot.camera), .view_to_clip = view_to_clip(shot.camera), .jitter_offset_pixels = -offset, .reset_history = !proceeds
        };
        std::ranges::copy(targets, frame.textures.begin());
        graphics::reconstruction::bind_scaler_frame(scaler, frame, output);
        const graphics::scheduling::Framework denoise{.touched = touching(targets, {{.resource = output, .written = true}}), .encode = [denoiser = scaler](id<MTL4CommandBuffer> commands) {
                                                          [denoiser encodeToCommandBuffer:commands];
                                                      }};
        Schedule schedule{*scene.library->machine, scene.library->queue, pace.command > 0.0F ? pace : scheduling_pace_frame};
        const bool takes = scene.library->accepts(output, scaler.outputTextureUsage);
        const auto traced = takes ? schedule.finish([&] { return trace_scene(scene, studio, schedule, shot, size, {}, targets).and_then([&] { return schedule.run(denoise); }); })
                                  : failure(Cause::invalid, "MetalFX writes a private texture whose usage allows it");
        return traced.transform([&] {
            scaler.outputTexture = nil;
            history.lighting = studio.lights;
            history.camera = shot.camera;
            history.frame = sequence;
        });
    };
    shot.jitter = offset;
    shot.previous = proceeds ? history.camera : shot.camera;
    shot.seed += std::exchange(shot.frame, 0U);
    auto prior = std::exchange(history.screen, std::nullopt);
    const auto opened = [&] {
        prior.reset();
        return make_temporal_scaler(*scene.library, size, output);
    };
    auto screen = fits ? std::expected<material_scene::Temporal_scaler, Failure>{std::move(*prior)} : opened();
    return screen.and_then([&](material_scene::Temporal_scaler& made) { return draw(made).transform([&] { history.screen.emplace(std::move(made)); }); });
}

// --- [SHEET]

auto render_sheet(std::span<const material_sheet_layer> layers, const material_sheet& sheet, const material_studio& studio, id<MTLTexture> picture) -> std::expected<void, Failure> {
    const auto& library = *studio.library;
    const auto pixels = static_cast<std::uint32_t>(picture.height);
    const auto chosen = views | std::views::filter([&](const Sheet_view& seen) { return (sheet.views & seen.view) != 0U; }) | std::ranges::to<std::vector>();
    const auto lit = [&](material_scene& scene, const std::vector<std::uint32_t>& squares) {
        Schedule schedule{*library.machine, library.queue, sheet.pace};
        return schedule.finish([&] {
            return each(squares, [&](std::uint32_t index) {
                const auto& seen = chosen[index];
                const auto span = seen.perspective > 0.0F ? 1.0F : seen.close ? sheet.close_up * sheet.size : sheet.size;
                auto shot = sheet.shot;
                shot.camera = material_camera_aim(stored(sheet.size * seen.eye), stored(sheet.size * seen.target), seen.perspective, span * seen.reach, 1.0F);
                shot.previous = shot.camera;
                return trace_scene(scene, studio, schedule, shot, square(pixels), {.x = index * pixels, .y = 0U}, {picture});
            });
        });
    };
    std::map<bool, std::map<material_form, std::vector<std::uint32_t>>> bodies{};
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(chosen.size())), [&](std::uint32_t index) { bodies[chosen[index].close][chosen[index].form].push_back(index); });
    const bool fits = !chosen.empty() && pixels > 0U && picture.width == chosen.size() * pixels && picture.pixelFormat == MTLPixelFormatRGBA32Float
                      && library.accepts(picture, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    return !fits ? failure(Cause::invalid, "the picture is a 32-bit float texture of one square for each view, side by side") : each(bodies, [&](const auto& surface) {
        const auto side = surface.first ? macro_margin * sheet.close_up * sheet.size : sheet.size;
        const auto corner = 0.5F * (sheet.size - side);
        Map_cache surfaces{.library = library, .pace = sheet.pace};
        std::vector<Baked_maps> sets{};
        const auto baked_layer = [&](const material_sheet_layer& layer) {
            return surfaces.formed({.extent = {side, side}, .program = layer.program, .corner = {corner, corner}, .texels = sheet.texels}).transform([&](const Baked_maps& made) {
                sets.push_back(made);
            });
        };
        const auto bodied = [&](const auto& body) {
            const auto shaped = [&](const material_sheet_layer& layer, const Baked_maps& made) {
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
            return make_scene(library, {.shapes = shapes.data(), .shape_count = shapes.size()}).and_then([&](material_scene scene) { return lit(scene, body.second); });
        };
        return each(layers, baked_layer).and_then([&] { return each(surface.second, bodied); });
    });
}

}

// --- [STUDIO_API]

auto material_studio_create(
    material_library* library, const material_lighting* _Nullable lighting, material_studio* _Nullable* _Nonnull studio, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return handed(target_of(error), target_of(studio), [&] { return make_studio(*library->state, lighting != nullptr ? *lighting : material_lighting_photographic); });
}

auto material_studio_environment_read(const material_studio* studio, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered) noexcept -> metal_environment {
    std::ranges::for_each(target_of(radiance), [&](void* _Nullable& into) { into = (__bridge void*)studio->radiance; });
    std::ranges::for_each(target_of(filtered), [&](void* _Nullable& into) { into = (__bridge void*)studio->filtered; });
    return studio->environment;
}

auto material_studio_destroy(material_studio* _Nullable studio) noexcept -> void { const std::unique_ptr<material_studio> ended{studio}; }

// --- [SCENE_API]

auto material_scene_create(material_library* library, const material_body* body, material_scene* _Nullable* _Nonnull scene, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return handed(target_of(error), target_of(scene), [&] { return make_scene(*library->state, *body); });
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
    return answered(target_of(error), contain([&] {
        return compatible(*scene->library, *studio).and_then([&] {
            const auto targets = targets_of(*picture);
            const auto size = MTLSizeMake(targets[0].width, targets[0].height, 1U);
            Schedule schedule{*scene->library->machine, scene->library->queue, pace};
            return schedule.finish([&] { return trace_scene(*scene, *studio, schedule, *shot, size, {}, targets); });
        });
    }));
}

auto material_scene_show_supports(void* device) noexcept -> bool {
    const auto gpu = (__bridge id<MTLDevice>)device;
    return gpu.supportsRaytracing && [gpu supportsFamily:MTLGPUFamilyApple9] && [MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:gpu];
}

auto material_scene_show(
    material_scene* scene, const material_studio* studio, const material_shot* shot, void* output, float scale, scheduling_pace pace, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] {
        const auto& library = *scene->library;
        return compatible(library, *studio).and_then([&] -> std::expected<void, Failure> {
            const auto destination = (__bridge id<MTLTexture>)output;
            const auto side = scale * static_cast<float>(std::max(destination.width, destination.height));
            return !material_scene_show_supports((__bridge void*)library.device()) ? failure(Cause::unsupported, "MetalFX denoises nothing on this device")
                   : !library.accepts(destination, MTLTextureUsageUnknown) || destination.storageMode != MTLStorageModePrivate || !independent(std::array{destination}, scene->reached, studio->reached)
                       ? failure(Cause::invalid, "MetalFX needs a private output on the scene device separate from its inputs")
                   : !(side > 0.0F && side <= static_cast<float>(library.longest_side())) || !usable(shot->camera)
                       ? failure(Cause::invalid, "the view needs a camera and a positive scale within this device's texture dimensions")
                       : render_scene(*scene, *studio, *shot, destination, scale, pace);
        });
    }));
}

auto material_maps_show(material_library* library,
    const material_maps* maps,
    const material_studio* studio,
    const material_shot* shot,
    void* output,
    scheduling_pace pace,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] {
        return compatible(*library->state, *studio).and_then([&] { return compatible(*library->state, target_of(maps->program)); }).and_then([&] {
            return render_maps(*studio, *maps, *shot, (__bridge id<MTLTexture>)output, pace);
        });
    }));
}

auto material_scene_destroy(material_scene* _Nullable scene) noexcept -> void { const std::unique_ptr<material_scene> ended{scene}; }

// --- [SHEET_API]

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
        const auto draw = [&](const material_studio& lights) { return render_sheet(stacked, wanted, lights, (__bridge id<MTLTexture>)picture); };
        const auto preview = [&] {
            const auto& library = library_of(*stacked.front().program);
            const auto lit = [&] {
                auto lighting = material_lighting_photographic;
                lighting.size = wanted.size;
                return make_studio(library, lighting).and_then(draw);
            };
            return each(stacked.subspan(1U), [&](const material_sheet_layer& layer) { return compatible(library, target_of(layer.program)); }).and_then([&] {
                return studio != nullptr ? compatible(library, *studio).and_then([&] { return draw(*studio); }) : lit();
            });
        };
        return stacked.empty() || std::ranges::contains(stacked, nullptr, &material_sheet_layer::program) ? failure(Cause::invalid, "a preview needs a program for each layer")
               : wanted.cells == 0U || wanted.cells > UINT32_MAX - 3U                                     ? failure(Cause::invalid, "the relief grid is outside the addressable range")
                                                                                                          : preview();
    }));
}

#pragma clang assume_nonnull end
