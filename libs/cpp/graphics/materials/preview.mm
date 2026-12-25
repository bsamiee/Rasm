#include "graphics/materials/preview.h"

#import <MetalFX/MetalFX.h>
#include <simd/simd.h>

#include <bit>
#include <cmath>

#include "graphics/materials/library.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::library_of;
using graphics::materials::viewed;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Kernel;
using graphics::scheduling::Outcome;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;

// --- [TYPES] ---------------------------------------------------------------------------

struct material_studio {
    Transients maps;
    id<MTLBuffer> lights;
    std::vector<id<MTLAllocation>> pictures;
    metal_environment environment;
    std::uint32_t light_count;
};

struct material_scene {
    struct Screen {
        id<MTL4FXTemporalDenoisedScaler> scaler;
        Transients guides;
        std::uint32_t frame;
    };

    material_library& library;
    Transients body;
    id<MTLAccelerationStructure> mesh;
    id<MTLBuffer> parts;
    MTLIntersectionFunctionBufferArguments cutouts;
    std::vector<id<MTLAllocation>> reached;
    std::optional<Screen> screen{};
};

namespace {

struct Seen {
    material_sheet_views view;
    material_form form;
    bool close;
    simd_float3 eye;
    simd_float3 target;
    float reach;
    float perspective;
};

using Targets = std::array<id<MTLTexture> _Nullable, 7>;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto surveyed_rows = 5UZ;
constexpr auto filtered_levels = 5UZ;
constexpr auto texel_rows = sizeof(material_texel) / sizeof(simd_float4);
constexpr auto most_shared = 1UZ << 16U;
constexpr auto plastic_steps = simd_float2{0.75487767F, 0.56984029F};
constexpr auto close_place = simd_float2{0.6F, 0.4F};
constexpr auto close_margin = 1.5F;
constexpr std::array guide_formats{MTLPixelFormatRGBA32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Float, MTLPixelFormatR32Float, MTLPixelFormatRG16Float, MTLPixelFormatR16Float};

constexpr std::array views{
    Seen{.view = material_sheet_view_whole, .form = material_form_plane, .close = false, .eye = {0.0F, 0.0F, 3.0F}, .target = {}, .reach = 0.48F, .perspective = 0.0F},
    Seen{.view = material_sheet_view_grazing, .form = material_form_plane, .close = false, .eye = {-0.16F, -0.5F, 0.34F}, .target = {0.0F, -0.06F, 0.0F}, .reach = 0.36F, .perspective = 1.0F},
    Seen{.view = material_sheet_view_macro, .form = material_form_plane, .close = true, .eye = {0.0F, 0.0F, 3.0F}, .target = {}, .reach = 0.5F, .perspective = 0.0F},
    Seen{.view = material_sheet_view_sphere, .form = material_form_sphere, .close = false, .eye = {0.0F, -1.3F, 0.55F}, .target = {}, .reach = 0.157F, .perspective = 1.0F},
    Seen{.view = material_sheet_view_cube, .form = material_form_cube, .close = false, .eye = {-0.9F, -1.15F, 0.75F}, .target = {}, .reach = 0.18F, .perspective = 1.0F}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stored(simd_float3 value) -> packed_float3 { return {value.x, value.y, value.z}; }

auto loaded(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

auto square(std::size_t side) -> MTLSize { return MTLSizeMake(side, side, 1U); }

auto handle(id<MTLTexture> _Nullable texture) -> std::uint64_t { return std::bit_cast<std::uint64_t>(texture.gpuResourceID); }

auto light_kernel() -> Kernel { return {.name = "material_light", .reachable = {"material_cutout"}}; }

template <typename Item>
auto shared(id<MTLDevice> device, std::span<const Item> items) -> Outcome<id<MTLBuffer>> {
    const auto length = std::max(items.size_bytes(), sizeof(simd_float4));
    const id<MTLBuffer> made = [device newBufferWithLength:length options:MTLResourceStorageModeShared];
    std::ranges::copy(std::as_bytes(items), static_cast<std::byte*>(made.contents));
    return required(made, nil, "the device has no memory left", Cause::out_of_memory);
}

template <typename Made>
auto handed(const material_error* _Nullable* _Nullable error, Made* _Nullable* _Nonnull into, auto make) noexcept -> material_status {
    return answered(error, contain([&] { return make().transform([&](Made made) { *into = new Made{std::move(made)}; }); }));
}

// --- [STUDIO]

auto surrounded(material_library& library, const material_lighting& lighting, material_studio studio) -> Outcome<material_studio> {
    const auto radiance = studio.maps.texture(0U);
    const auto filtered = studio.maps.texture(1U);
    studio.environment = {.radiance = {handle(radiance)}, .filtered = {handle(filtered)}, .turn = lighting.turn, .gain = lighting.gain};
    auto unscaled = studio.environment;
    unscaled.gain = {1.0F, 1.0F, 1.0F};
    const auto level_of = [](id<MTLTexture> map, std::size_t level) { return [map newTextureViewWithPixelFormat:map.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, 1U) slices:NSMakeRange(0U, 1U)]; };
    Schedule schedule{*library.machine, library.queue};
    return schedule
        .run({.kernel = {.name = "environment_map"}, .grid = square(lighting.side), .textures = {level_of(radiance, 0U), borrowed(lighting.panorama)}, .arguments = {{0U, bytes(lighting.backdrop)}}})
        .and_then([&] { return schedule.run({.touched = {{.resource = radiance, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder generateMipmapsForTexture:radiance]; }}); })
        .and_then([&] {
            return each(std::views::indices(filtered_levels), [&](std::size_t level) {
                const simd_uint2 place{static_cast<std::uint32_t>(level), static_cast<std::uint32_t>(filtered_levels)};
                return schedule.run({.kernel = {.name = "environment_filter"}, .grid = square(lighting.filtered_side >> level), .textures = {level_of(filtered, level)}, .arguments = {{0U, bytes(unscaled)}, {1U, bytes(place)}}, .reached = {radiance}});
            });
        })
        .and_then([&] { return schedule.finish(); })
        .transform([&] { return std::move(studio); });
}

auto lit_by(material_library& library, const material_lighting& lighting) -> Outcome<material_studio> {
    const auto placed = viewed(lighting.lights, lighting.light_count) | std::views::transform([&](metal_light light) {
                            const auto scaled = [&](packed_float3 value) { return stored(lighting.size * loaded(value)); };
                            light.center = light.shape == metal_light_shape_distant ? light.center : scaled(light.center);
                            light.across = scaled(light.across);
                            light.up = scaled(light.up);
                            return light;
                        })
                        | std::ranges::to<std::vector>();
    const auto refused = [&] {
        const bool sides = std::has_single_bit(lighting.side) && std::has_single_bit(lighting.filtered_side) && (lighting.filtered_side >> filtered_levels) > 0U;
        return !sides                                    ? "maps of the surroundings take sides that are powers of 2, the filtered one at least 32"
               : !(lighting.size > 0.0F)                 ? "the lights state no size"
               : placed.size() > material_most_lights    ? "a studio holds at most 256 lights"
                                                         : nullptr;
    }();
    const std::array maps{
        Transient{Shape{.format = MTLPixelFormatRGBA32Float, .extent = square(lighting.side), .levels = static_cast<std::size_t>(std::bit_width(lighting.side))}},
        Transient{Shape{.format = MTLPixelFormatRGBA32Float, .extent = square(lighting.filtered_side), .levels = filtered_levels}}
    };
    return refused != nullptr ? failure(Cause::invalid, refused) : Transients::open(library.device(), maps).and_then([&](Transients made) {
        return shared(library.device(), std::span<const metal_light>{placed}).and_then([&](id<MTLBuffer> lights) {
            const auto pictures = viewed(lighting.pictures, lighting.picture_count) | std::views::transform([](void* _Nullable picture) static -> id<MTLAllocation> { return borrowed(picture); }) | std::ranges::to<std::vector>();
            return surrounded(library, lighting, {.maps = std::move(made), .lights = lights, .pictures = pictures, .environment = {}, .light_count = static_cast<std::uint32_t>(placed.size())});
        });
    });
}

// --- [SCENE]

auto part_of(const material_maps& maps) -> material_part {
    return {.uniform_texel = maps.uniform_texel, .rows = {handle(borrowed(maps.rows))}, .extent = maps.extent, .varying = maps.rows != nullptr ? maps.row_mask : 0U};
}

auto solid(const material_maps& maps) -> bool { return !(maps.uniform_texel.surface.opacity < 1.0F) && (part_of(maps).varying >> (material_property_opacity / 4U) & 1U) == 0U; }

auto relief_of(const material_body& body) -> material_relief {
    constexpr auto outer = material_property_coat_height / 4U;
    const auto varying = part_of(body.maps).varying;
    auto relief = body.relief;
    relief.extent = body.maps.extent;
    relief.height = body.maps.uniform_texel.coat_height;
    relief.height_slice = (varying >> outer & 1U) != 0U ? static_cast<std::uint32_t>(std::popcount(varying & ((1U << outer) - 1U))) : UINT32_MAX;
    return relief;
}

auto triangles_of(const material_relief& relief) -> std::size_t { return 2U * (std::size_t{relief.columns} - 1U) * (relief.rows - 1U) + 2U; }

auto geometry_of(const material_body& body, const Transients& made) -> NSArray<MTL4AccelerationStructureGeometryDescriptor*>* {
    MTL4AccelerationStructureTriangleGeometryDescriptor* const relief = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
    relief.vertexBuffer = MTL4BufferRange{made.buffer(0U).gpuAddress};
    relief.vertexStride = sizeof(material_vertex);
    relief.indexBuffer = MTL4BufferRange{made.buffer(1U).gpuAddress};
    relief.indexType = MTLIndexTypeUInt32;
    relief.triangleCount = triangles_of(body.relief);
    relief.opaque = solid(body.maps);
    NSMutableArray<MTL4AccelerationStructureGeometryDescriptor*>* const geometry = [NSMutableArray arrayWithObject:relief];
    std::ranges::for_each(viewed(body.strands, body.strand_count), [&](const material_strand_set& set) {
        const id<MTLBuffer> points = (__bridge id<MTLBuffer>)set.points;
        MTL4AccelerationStructureCurveGeometryDescriptor* const strands = [MTL4AccelerationStructureCurveGeometryDescriptor new];
        strands.controlPointBuffer = MTL4BufferRange{points.gpuAddress};
        strands.controlPointCount = set.point_count;
        strands.controlPointStride = sizeof(material_strand_point);
        strands.radiusBuffer = MTL4BufferRange{points.gpuAddress + offsetof(material_strand_point, radius)};
        strands.radiusStride = sizeof(material_strand_point);
        strands.indexBuffer = MTL4BufferRange{((__bridge id<MTLBuffer>)set.segments).gpuAddress};
        strands.indexType = MTLIndexTypeUInt32;
        strands.segmentCount = set.segment_count;
        strands.segmentControlPointCount = 4U;
        strands.curveType = MTLCurveTypeRound;
        strands.curveBasis = MTLCurveBasisCatmullRom;
        strands.curveEndCaps = MTLCurveEndCapsSphere;
        strands.opaque = YES;
        [geometry addObject:strands];
    });
    return geometry;
}

auto parts_of(const material_body& body, const Transients& made) -> std::vector<material_part> {
    auto parts = std::vector{part_of(body.maps)};
    parts.front().vertices = made.buffer(0U).gpuAddress;
    parts.front().indices = made.buffer(1U).gpuAddress;
    parts.append_range(viewed(body.strands, body.strand_count) | std::views::transform([](const material_strand_set& set) static {
        auto part = part_of(set.maps);
        part.points = ((__bridge id<MTLBuffer>)set.points).gpuAddress;
        part.indices = ((__bridge id<MTLBuffer>)set.segments).gpuAddress;
        return part;
    }));
    return parts;
}

auto held_by(const material_body& body, const Transients& made) -> std::vector<id<MTLAllocation>> {
    const auto kept = [](void* _Nullable resource) static -> std::optional<id<MTLAllocation>> { return resource != nullptr ? std::optional{(__bridge id<MTLAllocation>)resource} : std::nullopt; };
    auto held = std::vector<id<MTLAllocation>>{made.buffer(0U), made.buffer(1U)};
    held.append_range(kept(body.maps.rows));
    std::ranges::for_each(viewed(body.strands, body.strand_count), [&](const material_strand_set& set) { held.append_range(std::array{kept(set.maps.rows), kept(set.points), kept(set.segments)} | std::views::join); });
    return held;
}

auto raised(material_library& library, const material_body& body) -> Outcome<material_scene> {
    const auto device = library.device();
    const auto& form = body.relief;
    const auto meshed = [&](Transients made) -> Outcome<material_scene> {
        MTL4PrimitiveAccelerationStructureDescriptor* const described = [MTL4PrimitiveAccelerationStructureDescriptor new];
        described.geometryDescriptors = geometry_of(body, made);
        const auto sizes = [device accelerationStructureSizesWithDescriptor:described];
        const id<MTLAccelerationStructure> mesh = [device newAccelerationStructureWithSize:sizes.accelerationStructureSize];
        const id<MTLBuffer> scratch = [device newBufferWithLength:std::max<std::size_t>(sizes.buildScratchBufferSize, 1U) options:MTLResourceStorageModePrivate];
        const auto reached = held_by(body, made);
        auto touched = reached | std::views::transform([](id<MTLAllocation> resource) static { return graphics::scheduling::Access{.resource = resource, .written = false}; }) | std::ranges::to<std::vector>();
        touched.append_range(std::array{graphics::scheduling::Access{.resource = mesh, .written = true}, graphics::scheduling::Access{.resource = scratch, .written = true}});
        Schedule schedule{*library.machine, library.queue};
        const auto build = [&] {
            return schedule.run({.touched = touched, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder buildAccelerationStructure:mesh descriptor:described scratchBuffer:MTL4BufferRange{scratch.gpuAddress}]; }});
        };
        const auto linked = [&](const auto* pipeline) -> Outcome<material_scene> {
            const auto cutout = std::array{[pipeline->state functionHandleWithName:@"material_cutout"].gpuResourceID};
            const auto parts = parts_of(body, made);
            return shared(device, std::span<const MTLResourceID>{cutout}).and_then([&](id<MTLBuffer> functions) {
                return shared(device, std::span<const material_part>{parts}).transform([&](id<MTLBuffer> table) {
                    auto kept = reached;
                    kept.append_range(std::array<id<MTLAllocation>, 2>{functions, mesh});
                    return material_scene{
                        .library = library,
                        .body = std::move(made),
                        .mesh = mesh,
                        .parts = table,
                        .cutouts = {.intersectionFunctionBuffer = functions.gpuAddress, .intersectionFunctionBufferSize = sizeof cutout, .intersectionFunctionStride = 0U},
                        .reached = std::move(kept)
                    };
                });
            });
        };
        return mesh == nil || scratch == nil
                   ? failure(Cause::out_of_memory, "the device has no memory left")
                   : schedule.run({.kernel = {.name = "material_relief_mesh"}, .grid = MTLSizeMake(form.columns, form.rows, 1U), .textures = {borrowed(body.maps.rows), borrowed(body.positions)}, .arguments = {{0U, Range{made.buffer(0U)}}, {1U, Range{made.buffer(1U)}}, {2U, bytes(relief_of(body))}}})
                         .and_then(build)
                         .and_then([&] { return schedule.finish(); })
                         .and_then([&] { return library.machine->pipelines().find(light_kernel()); })
                         .and_then(linked);
    };
    const auto refused = !device.supportsRaytracing || ![device supportsFamily:MTLGPUFamilyApple9]     ? failure(Cause::unsupported, "this device has no intersection function buffers")
                         : form.columns < 4U || form.rows < 4U                                         ? failure(Cause::invalid, "a relief takes at least 4 vertices along each side")
                         : form.form == material_form_positions && body.positions == nullptr            ? failure(Cause::invalid, "a surface given by positions takes their texture")
                                                                                                        : Outcome<>{};
    return refused.and_then([&] {
        const std::array memory{Transient{sizeof(material_vertex) * form.columns * form.rows}, Transient{3U * sizeof(std::uint32_t) * triangles_of(form)}};
        return Transients::open(device, memory);
    }).and_then(meshed);
}

auto lighted(const material_scene& scene, const material_studio& studio, Schedule& schedule, const material_shot& shot, MTLSize size, metal_grid_origin corner, const Targets& targets) -> Outcome<> {
    auto reached = scene.reached;
    reached.append_range(std::array<id<MTLAllocation>, 1>{studio.maps.texture(0U)});
    reached.append_range(studio.pictures);
    return each(std::views::indices(shot.samples), [&](std::uint32_t sample) {
        material_view view{.environment = studio.environment, .shot = shot, .size = {static_cast<std::uint32_t>(size.width), static_cast<std::uint32_t>(size.height)}, .corner = corner, .light_count = studio.light_count};
        view.shot.frame += sample;
        view.shot.samples = 1U;
        return schedule.run({
            .kernel = light_kernel(),
            .grid = size,
            .textures = targets | std::ranges::to<std::vector>(),
            .arguments = {{0U, scene.mesh}, {1U, Range{scene.parts}}, {2U, bytes(view)}, {3U, Range{studio.lights}}, {4U, bytes(scene.cutouts)}},
            .reached = reached
        });
    });
}

// --- [SCREEN]

auto world_to_view(const material_camera& camera) -> simd_float4x4 {
    const auto row = [eye = loaded(camera.eye)](simd_float3 axis) { return simd_make_float4(axis, -simd_dot(axis, eye)); };
    return simd_matrix_from_rows(row(simd_normalize(loaded(camera.across))), row(simd_normalize(loaded(camera.up))), row(-loaded(camera.forward)), simd_float4{0.0F, 0.0F, 0.0F, 1.0F});
}

auto view_to_clip(const material_camera& camera) -> simd_float4x4 {
    const auto span = camera.farthest - camera.nearest;
    const bool spreads = camera.perspective > 0.0F;
    return {{{1.0F / simd_length(loaded(camera.across)), 0.0F, 0.0F, 0.0F},
        {0.0F, 1.0F / simd_length(loaded(camera.up)), 0.0F, 0.0F},
        {0.0F, 0.0F, (spreads ? camera.nearest : 1.0F) / span, spreads ? -1.0F : 0.0F},
        {0.0F, 0.0F, camera.farthest * (spreads ? camera.nearest : 1.0F) / span, spreads ? 0.0F : 1.0F}}};
}

auto fitted(material_library& library, MTLSize size, id<MTLTexture> output) -> Outcome<material_scene::Screen> {
    MTLFXTemporalDenoisedScalerDescriptor* const descriptor = [MTLFXTemporalDenoisedScalerDescriptor new];
    descriptor.colorTextureFormat = guide_formats[0];
    descriptor.normalTextureFormat = guide_formats[1];
    descriptor.diffuseAlbedoTextureFormat = guide_formats[2];
    descriptor.specularAlbedoTextureFormat = guide_formats[3];
    descriptor.depthTextureFormat = guide_formats[4];
    descriptor.motionTextureFormat = guide_formats[5];
    descriptor.roughnessTextureFormat = guide_formats[6];
    descriptor.outputTextureFormat = output.pixelFormat;
    descriptor.inputWidth = size.width;
    descriptor.inputHeight = size.height;
    descriptor.outputWidth = output.width;
    descriptor.outputHeight = output.height;
    descriptor.autoExposureEnabled = YES;
    const auto guides = guide_formats | std::views::transform([&](MTLPixelFormat format) { return Transient{Shape{.format = format, .extent = size}}; }) | std::ranges::to<std::vector>();
    return required([descriptor newTemporalDenoisedScalerWithDevice:library.device() compiler:library.machine->pipelines().compiler()], nil, "MetalFX made no scaler for these sizes", Cause::unsupported)
        .and_then([&](id<MTL4FXTemporalDenoisedScaler> scaler) { return Transients::open(library.device(), guides).transform([&](Transients made) { return material_scene::Screen{.scaler = scaler, .guides = std::move(made), .frame = 0U}; }); });
}

auto shown(material_scene& scene, const material_studio& studio, material_shot shot, MTLSize size, id<MTLTexture> output, scheduling_pace pace) -> Outcome<> {
    const auto fits = [&](const material_scene::Screen& screen) {
        const id<MTL4FXTemporalDenoisedScaler> scaler = screen.scaler;
        return scaler.inputWidth == size.width && scaler.inputHeight == size.height && scaler.outputWidth == output.width && scaler.outputHeight == output.height && scaler.outputTextureFormat == output.pixelFormat;
    };
    const auto draw = [&]() -> Outcome<> {
        auto& screen = *scene.screen;
        const auto scaler = screen.scaler;
        const auto offset = simd_fract(static_cast<float>(screen.frame % 64U + 1U) * plastic_steps) - 0.5F;
        const auto targets = [&]<std::size_t... At>(std::index_sequence<At...>) { return Targets{screen.guides.texture(At)...}; }(std::make_index_sequence<guide_formats.size()>{});
        shot.jitter = {offset.x, offset.y};
        shot.seed += screen.frame;
        shot.frame = 0U;
        scaler.colorTexture = targets[0];
        scaler.normalTexture = targets[1];
        scaler.diffuseAlbedoTexture = targets[2];
        scaler.specularAlbedoTexture = targets[3];
        scaler.depthTexture = targets[4];
        scaler.motionTexture = targets[5];
        scaler.roughnessTexture = targets[6];
        scaler.outputTexture = output;
        scaler.jitterOffsetX = -offset.x;
        scaler.jitterOffsetY = -offset.y;
        scaler.motionVectorScaleX = 1.0F;
        scaler.motionVectorScaleY = 1.0F;
        scaler.depthReversed = YES;
        scaler.shouldResetHistory = screen.frame == 0U;
        scaler.worldToViewMatrix = world_to_view(shot.camera);
        scaler.viewToClipMatrix = view_to_clip(shot.camera);
        auto touched = targets | std::views::transform([](id<MTLTexture> guide) static { return graphics::scheduling::Access{.resource = guide, .written = false}; }) | std::ranges::to<std::vector>();
        touched.push_back({.resource = output, .written = true});
        Schedule schedule{*scene.library.machine, scene.library.queue, pace.command > 0.0F ? pace : scheduling_pace_frame};
        return lighted(scene, studio, schedule, shot, size, {}, targets)
            .and_then([&] { return schedule.run(graphics::scheduling::Framework{.touched = touched, .encode = [=](id<MTL4CommandBuffer> commands) { [scaler encodeToCommandBuffer:commands]; }}); })
            .and_then([&] { return schedule.finish(); })
            .transform([&] { ++screen.frame; });
    };
    return (scene.screen && fits(*scene.screen) ? Outcome<>{} : fitted(scene.library, size, output).transform([&](material_scene::Screen made) { scene.screen.emplace(std::move(made)); })).and_then(draw);
}

// --- [SHEET]

auto camera_of(const Seen& seen, float size, float reach) -> material_camera {
    const auto eye = size * seen.eye;
    const auto toward = size * seen.target - eye;
    const auto forward = simd_normalize(toward);
    const auto across = simd_normalize(simd_cross(forward, std::abs(forward.z) < 0.999F ? simd_float3{0.0F, 0.0F, 1.0F} : simd_float3{0.0F, 1.0F, 0.0F}));
    const auto distance = simd_length(toward);
    return {
        .eye = stored(eye), .perspective = seen.perspective, .forward = stored(forward), .nearest = 0.05F * distance, .across = stored(reach * across), .farthest = 4.0F * distance, .up = stored(reach * simd_cross(across, forward))
    };
}

auto baked(material_program& program, material_bake bake, id<MTLTexture> rows, std::uint32_t mask) -> Outcome<> {
    const material_error* refused = nullptr;
    bake.rows = (__bridge void*)rows;
    bake.row_mask = mask;
    const auto status = material_program_bake(&program, &bake, &refused);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> cause{refused};
    return status == material_status_done ? Outcome<>{} : failure(Cause::failed, material_error_message_read(refused));
}

auto formed(material_program& program, const material_sheet& sheet, packed_float3 origin, float side) -> Outcome<std::pair<material_maps, Transients>> {
    auto& library = library_of(program);
    const auto grid = square(sheet.texels);
    const auto stacked = [&](std::size_t slices) { return Transients::open(library.device(), std::array{Transient{Shape{.format = MTLPixelFormatRGBA32Float, .extent = grid, .slices = slices}}}); };
    const material_bake bake{
        .domain = {.placement = {.origin = origin, .texel = side / static_cast<float>(sheet.texels), .turn = {0.0F, 0.0F, 0.0F, 1.0F}}, .width = sheet.texels, .height = sheet.texels, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
        .pace = sheet.pace
    };
    return stacked(surveyed_rows).and_then([&](const Transients& group) {
        return shared(library.device(), std::span<const material_survey>{std::array{material_survey{}}}).and_then([&](id<MTLBuffer> found) {
            return each(std::views::indices((texel_rows + surveyed_rows - 1U) / surveyed_rows), [&](std::size_t index) {
                const auto first = static_cast<std::uint32_t>(index * surveyed_rows);
                const auto mask = ((1U << std::min(surveyed_rows, texel_rows - first)) - 1U) << first;
                return baked(program, bake, group.texture(0U), mask).and_then([&] {
                    Schedule schedule{*library.machine, library.queue, sheet.pace};
                    return schedule.run({.kernel = {.name = "material_rows_compared"}, .grid = grid, .textures = {group.texture(0U)}, .arguments = {{0U, Range{found}}, {1U, bytes(first)}}}).and_then([&] { return schedule.finish(); });
                });
            }).transform([&] { return *static_cast<const material_survey*>(found.contents); });
        });
    }).and_then([&](const material_survey& survey) {
        return stacked(static_cast<std::size_t>(std::max(std::popcount(survey.varying), 1))).and_then([&](Transients kept) {
            const material_maps maps{.uniform_texel = survey.texel, .rows = (__bridge void*)kept.texture(0U), .row_mask = survey.varying, .extent = {side, side}};
            return (survey.varying != 0U ? baked(program, bake, kept.texture(0U), survey.varying) : Outcome<>{}).transform([&] { return std::pair{maps, std::move(kept)}; });
        });
    });
}

auto drawn(material_program& program, const material_sheet& sheet, const material_studio& studio, id<MTLTexture> picture) -> Outcome<> {
    auto& library = library_of(program);
    const auto near = close_margin * sheet.close_up * sheet.size;
    const auto place = sheet.size * close_place - 0.5F * near;
    const auto chosen = views | std::views::filter([&](const Seen& seen) { return (sheet.views & seen.view) != 0U; }) | std::ranges::to<std::vector>();
    const auto pictured = [&](bool close) {
        const auto side = close ? near : sheet.size;
        const auto view = [&](const material_maps& maps, std::size_t index) {
            const auto& seen = chosen[index];
            const auto reach = close ? seen.reach * sheet.close_up * sheet.size : seen.perspective > 0.0F ? seen.reach : seen.reach * sheet.size;
            const material_body body{
                .maps = maps, .relief = {.form = seen.form, .columns = sheet.cells + 2U, .rows = sheet.cells + 2U, .size = {side, side}, .thickness = sheet.thickness * sheet.size, .rounding = sheet.rounding}
            };
            auto shot = sheet.shot;
            shot.camera = shot.previous = camera_of(seen, sheet.size, reach);
            return raised(library, body).and_then([&](const material_scene& scene) {
                Schedule schedule{*library.machine, library.queue, sheet.pace};
                return lighted(scene, studio, schedule, shot, square(sheet.pixels), {static_cast<std::uint32_t>(index) * sheet.pixels, 0U}, {picture}).and_then([&] { return schedule.finish(); });
            });
        };
        const auto indices = std::views::indices(chosen.size()) | std::views::filter([&](std::size_t index) { return chosen[index].close == close; }) | std::ranges::to<std::vector>();
        return indices.empty() ? Outcome<>{} : formed(program, sheet, close ? packed_float3{place.x, place.y, 0.0F} : packed_float3{}, side).and_then([&](const auto& made) { return each(indices, [&](std::size_t index) { return view(made.first, index); }); });
    };
    const bool fits = !chosen.empty() && picture.width == chosen.size() * sheet.pixels && picture.height == sheet.pixels && picture.pixelFormat == MTLPixelFormatRGBA32Float;
    return fits ? pictured(false).and_then([&] { return pictured(true); }) : failure(Cause::invalid, "the picture is a 32-bit float texture of one square for each view, side by side");
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STUDIO]

auto material_studio_create(material_library* library, const material_lighting* lighting, material_studio* _Nullable* _Nonnull studio, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return handed(error, studio, [&] { return lit_by(*library, *lighting); });
}

auto material_studio_environment_read(const material_studio* studio, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered) noexcept -> metal_environment {
    radiance != nullptr ? void(*radiance = (__bridge void*)studio->maps.texture(0U)) : void();
    filtered != nullptr ? void(*filtered = (__bridge void*)studio->maps.texture(1U)) : void();
    return studio->environment;
}

auto material_studio_destroy(material_studio* _Nullable studio) noexcept -> void { delete studio; }

// --- [SCENE]

auto material_scene_create(material_library* library, const material_body* body, material_scene* _Nullable* _Nonnull scene, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return handed(error, scene, [&] { return raised(*library, *body); });
}

auto material_scene_light(material_scene* scene, const material_studio* studio, const material_shot* shot, const material_picture* picture, scheduling_pace pace, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(error, contain([&]() -> Outcome<> {
        const Targets targets{borrowed(picture->radiance), borrowed(picture->normals), borrowed(picture->diffuse), borrowed(picture->specular), borrowed(picture->depths), borrowed(picture->motions), borrowed(picture->roughness)};
        const auto guides = std::ranges::count(targets, nil);
        Schedule schedule{*scene->library.machine, scene->library.queue, pace};
        return targets[0].pixelFormat != MTLPixelFormatRGBA32Float ? failure(Cause::invalid, "radiance gathers in a 32-bit float texture")
               : guides != 0 && guides != 6                        ? failure(Cause::invalid, "the guides of a scaler come together or not at all")
                                                                   : lighted(*scene, *studio, schedule, *shot, MTLSizeMake(targets[0].width, targets[0].height, 1U), {}, targets).and_then([&] { return schedule.finish(); });
    }));
}

auto material_scene_shows(void* device) noexcept -> bool {
    const id<MTLDevice> gpu = (__bridge id<MTLDevice>)device;
    return gpu.supportsRaytracing && [MTLFXTemporalDenoisedScalerDescriptor supportsMetal4FX:gpu];
}

auto material_scene_show(material_scene* scene, const material_studio* studio, const material_shot* shot, uint32_t width, uint32_t height, void* output, scheduling_pace pace, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(error, contain([&]() -> Outcome<> {
        return material_scene_shows((__bridge void*)scene->library.device()) ? shown(*scene, *studio, *shot, MTLSizeMake(width, height, 1U), borrowed(output), pace) : failure(Cause::unsupported, "MetalFX denoises nothing on this device");
    }));
}

auto material_scene_destroy(material_scene* _Nullable scene) noexcept -> void { delete scene; }

// --- [SHEET]

auto material_program_preview(material_program* program, const material_sheet* sheet, const material_studio* _Nullable studio, void* picture, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(error, contain([&]() -> Outcome<> {
        const auto usual = [&] {
            const material_lighting lighting{
                .lights = material_lamps, .light_count = std::size(material_lamps), .backdrop = metal_studio_photographic, .turn = {0.0F, 0.0F, 0.0F, 1.0F}, .gain = {1.0F, 1.0F, 1.0F}, .size = sheet->size, .side = 512U, .filtered_side = 128U
            };
            return lit_by(library_of(*program), lighting).and_then([&](const material_studio& made) { return drawn(*program, *sheet, made, borrowed(picture)); });
        };
        return !(sheet->size > 0.0F) ? failure(Cause::invalid, "the sheet states no size") : studio != nullptr ? drawn(*program, *sheet, *studio, borrowed(picture)) : usual();
    }));
}

#pragma clang assume_nonnull end
