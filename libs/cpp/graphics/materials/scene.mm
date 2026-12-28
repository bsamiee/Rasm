#include "scene.h"

#import <Foundation/NSError.h>
#import <Metal/MTL4CommandBuffer.h>
#import <Metal/MTL4ComputeCommandEncoder.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/reconstruction/frames.h"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "scene.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using graphics::materials::answered;
using graphics::materials::available;
using graphics::materials::borrowed;
using graphics::materials::Held_bake;
using graphics::materials::independent;
using graphics::materials::Library;
using graphics::materials::Lighting;
using graphics::materials::loaded;
using graphics::materials::Rays;
using graphics::materials::refused;
using graphics::materials::Shapes;
using graphics::materials::square;
using graphics::materials::stored;
using graphics::materials::Tables;
using graphics::scheduling::Access;
using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Framework;
using graphics::scheduling::Kernel;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::stopped;
using graphics::scheduling::texture;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::scheduling::viewed;

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr auto plane_count = sizeof(material_picture) / sizeof(void*);
constexpr auto traced_side = 8UZ;
constexpr auto rays_at_surface = 3U;
constexpr auto most_samples = 65536U;
constexpr auto depth_span = 100.0F;
constexpr auto least_radius = 1.0e-6F;
constexpr auto least_turn = 1.0e-12F;
constexpr auto least_distance = 1.01F;

}

// --- [TYPES] ---------------------------------------------------------------------------

struct material_scene {
    struct Denoiser {
        std::shared_ptr<reconstruction_scaler> scaler;
        Transients guides;
        id<MTLTexture> _Nullable staged;
        MTLSize traced;
        MTLSize shown;

        auto fits(MTLSize from, MTLSize into) const -> bool { return traced.width == from.width && traced.height == from.height && shown.width == into.width && shown.height == into.height; }
    };

    struct Drawn_shot {
        material_shot shot{};
        std::uint64_t lighting{};
        std::uint32_t edit{};
        std::uint32_t samples{};
        std::uint32_t frames{};
        std::optional<Denoiser> denoiser{};
    };

    struct Picture {
        __weak id<MTLTexture> _Nullable destination;
        std::mutex turn{};
        std::vector<Drawn_shot> shots{};

        explicit Picture(id<MTLTexture> output)
            : destination{output} {}
    };

    material_scene(std::shared_ptr<const Library> owner, std::shared_ptr<const Shapes> stated)
        : library{std::move(owner)}, shapes{std::move(stated)} {}

    auto standing() const -> std::shared_ptr<const Shapes> {
        const std::unique_lock held{turn};
        return shapes;
    }

    auto picture(id<MTLTexture> output) -> std::shared_ptr<Picture> {
        const std::unique_lock held{turn};
        std::erase_if(pictures, [](const auto& known) static { return known->destination == nil; });
        const auto found = std::ranges::find_if(pictures, [&](const auto& known) { return known->destination == output; });
        return found != pictures.end() ? *found : pictures.emplace_back(std::make_shared<Picture>(output));
    }

    std::shared_ptr<const Library> library;
    std::shared_ptr<const Shapes> shapes;
    std::vector<std::shared_ptr<Picture>> pictures{};
    std::vector<Held_bake> bakes{};
    std::shared_ptr<const Lighting> photographic{};
    std::mutex editing{};
    std::mutex lighting{};
    mutable std::mutex turn{};
};

namespace {

struct Drawing {
    const Shapes& shapes;
    const Lighting& lighting;
    std::vector<std::byte> lamps;
    std::vector<id<MTLAllocation>> reached;
    id<MTLBuffer> _Nullable traced_openings;
    id<MTLBuffer> _Nullable shaded_openings;
    std::vector<id>& kept;
};

struct Lamps {
    std::vector<std::byte> records;
    id<MTLBuffer> masks;
};

struct Drawn_part {
    material_scene::Drawn_shot shown;
    bool whole;
};

struct Clip_matrices {
    metal_packed_float4x4 world_to_view;
    metal_packed_float4x4 view_to_clip;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto traced_kernel() -> Kernel { return {.name = "material_traced", .reachable = {"material_path_opening", "material_shadow_cutout", "material_shadow_pane"}}; }

auto shaded_kernel() -> Kernel { return {.name = "material_shaded", .reachable = {"material_path_opening"}}; }

auto planes_of(const material_picture& picture) -> std::array<id<MTLTexture> _Nullable, plane_count> {
    std::array<id<MTLTexture> _Nullable, plane_count> planes{};
    std::ranges::transform(std::bit_cast<std::array<void*, plane_count>>(picture), planes.begin(), borrowed);
    return planes;
}

// --- [CAMERA]

auto is_parallel(const metal_depth_view& view) -> bool { return view.camera.lens.kind == metal_projection_code_orthographic; }

auto is_flat(const metal_depth_view& view) -> bool { return is_parallel(view) || (view.camera.lens.kind == metal_projection_code_rectilinear && view.camera.lens.has_distortion == 0U); }

auto placement(const metal_depth_view& view) -> simd_float4x4 {
    const auto& rows = view.camera.view_to_world.rows;
    const auto column = [](packed_float4 row) static { return simd_float4{row.x, row.y, row.z, row.w}; };
    return simd_matrix(column(rows[0]), column(rows[1]), column(rows[2]), column(rows[3]));
}

auto usable(const metal_depth_view& view) -> bool {
    const auto volume = simd_determinant(placement(view));
    const auto& lens = view.camera.lens;
    const bool windowed = lens.kind == metal_projection_code_orthographic || lens.kind == metal_projection_code_rectilinear || lens.kind == metal_projection_code_cylindrical;
    return std::isfinite(volume) && volume != 0.0F && lens.kind <= metal_projection_code_panini && lens.kind != metal_projection_code_fitted
           && (!windowed || (lens.size.x > 0.0F && lens.size.y > 0.0F && std::isfinite(lens.size.x) && std::isfinite(lens.size.y)));
}

auto codes_depth(const metal_depth_view& view) -> bool { return view.depth.scale != 0.0F && std::isfinite(view.depth.scale) && std::isfinite(view.depth.offset); }

auto sized(metal_depth_view view, MTLSize size) -> metal_depth_view {
    view.camera.lens.width = static_cast<std::uint32_t>(size.width);
    view.camera.lens.height = static_cast<std::uint32_t>(size.height);
    return view;
}

auto clip_matrices(const metal_depth_view& view) -> Clip_matrices {
    const auto& lens = view.camera.lens;
    const auto& [scale, offset, empty, reciprocal] = view.depth;
    const bool parallel = is_parallel(view);
    const auto row = [&](float size, float center, simd_float4 axis) {
        const auto shift = -2.0F * center / size;
        return (2.0F / size) * axis + (parallel ? simd_float4{0.0F, 0.0F, 0.0F, shift} : simd_float4{0.0F, 0.0F, -shift, 0.0F});
    };
    const auto depth = parallel ? simd_float4{0.0F, 0.0F, -1.0F / scale, -offset / scale} : simd_float4{0.0F, 0.0F, offset / scale, 1.0F / scale};
    const auto weight = parallel ? simd_float4{0.0F, 0.0F, 0.0F, 1.0F} : simd_float4{0.0F, 0.0F, -1.0F, 0.0F};
    const auto packed = [](simd_float4 line) static { return packed_float4{line.x, line.y, line.z, line.w}; };
    const auto turned = simd_transpose(simd_inverse(placement(view)));
    return {
        .world_to_view = {.rows = {packed(turned.columns[0]), packed(turned.columns[1]), packed(turned.columns[2]), packed(turned.columns[3])}},
        .view_to_clip = {
            .rows = {
                packed(row(lens.size.x, lens.center.x, simd_float4{1.0F, 0.0F, 0.0F, 0.0F})),
                packed(row(lens.size.y, lens.center.y, simd_float4{0.0F, 1.0F, 0.0F, 0.0F})),
                packed(depth),
                packed(weight)
            }
        }
    };
}

auto framed(const material_bounds& bounds, const material_view& view, float aspect) -> metal_depth_view {
    const auto toward = loaded(view.toward);
    const auto share = view.share > 0.0F ? view.share : 1.0F;
    const auto low = loaded(bounds.least);
    const auto high = loaded(bounds.most);
    const auto middle = simd_mix(low, high, simd_float3(0.5F));
    const auto radius = std::max(0.5F * simd_distance(low, high), least_radius);
    const simd_float3 upright{0.0F, 0.0F, 1.0F};
    const auto back = simd_length_squared(toward) > 0.0F ? simd_normalize(toward) : upright;
    const auto across = [&](simd_float3 above) { return simd_cross(above, back); };
    const auto sideways = std::array{across(loaded(view.up)), across(upright), across(simd_float3{0.0F, 1.0F, 0.0F})};
    const auto right = simd_normalize(*std::ranges::find_if(sideways, [](simd_float3 side) static { return simd_length_squared(side) > least_turn; }));
    const auto up = simd_cross(back, right);
    const bool parallel = !(view.distance > 0.0F);
    const auto away = radius * (parallel ? 2.0F : std::max(view.distance, least_distance));
    const auto eye = middle + away * back;
    const auto reach = [&](std::uint32_t at) {
        const auto offset = simd_float3{(at & 1U) != 0U ? high.x : low.x, (at & 2U) != 0U ? high.y : low.y, (at & 4U) != 0U ? high.z : low.z} - eye;
        const auto depth = parallel ? 1.0F : -simd_dot(offset, back);
        return std::max(std::abs(simd_dot(offset, right)) / aspect, std::abs(simd_dot(offset, up))) / depth;
    };
    const auto height = 2.0F * share * std::ranges::max(std::views::indices(8U) | std::views::transform(reach));
    const auto row = [](simd_float3 axis, float weight) static { return packed_float4{axis.x, axis.y, axis.z, weight}; };
    return {
        .camera =
            {.view_to_world = {.rows = {row(right, 0.0F), row(up, 0.0F), row(back, 0.0F), row(eye, 1.0F)}},
                .lens = {.kind = parallel ? metal_projection_code_orthographic : metal_projection_code_rectilinear, .upright = 1U, .size = {aspect * height, height}}},
        .depth = parallel ? metal_depth_coding{.scale = -2.0F * away, .offset = 2.0F * away} : metal_depth_coding{.scale = depth_span / away, .reciprocal = 1U}
    };
}

// --- [LAMPS]

auto lamps_of(const Lighting& lighting, const material_bounds& bounds, id<MTLDevice> device) -> std::expected<Lamps, Failure> {
    const auto low = loaded(bounds.least);
    const auto high = loaded(bounds.most);
    const bool stands = lighting.rig.size > 0.0F;
    const auto size = stands ? lighting.rig.size : std::max(simd_reduce_max(high - low), least_radius);
    const auto middle = stands ? simd_float3(0.0F) : simd_mix(low, high, simd_float3(0.5F));
    const auto placed = [&](auto held) {
        held.center = stored(size * loaded(held.center) + middle);
        held.across = stored(size * loaded(held.across));
        held.up = stored(size * loaded(held.up));
        return held;
    };
    const auto masks = lighting.masks | std::views::transform(placed) | std::ranges::to<std::vector>();
    return buffer(device, std::as_bytes(std::span{masks})).transform([&](id<MTLBuffer> table) {
        const auto lit = [&](const metal_light& light) {
            auto lamp = placed(light);
            lamp.center = light.shape == metal_light_shape_distant ? light.center : lamp.center;
            lamp.masks = table.gpuAddress + light.masks * sizeof(light_mask);
            return lamp;
        };
        const auto lamps = lighting.lights.empty() ? std::vector<metal_light>(1U) : lighting.lights | std::views::transform(lit) | std::ranges::to<std::vector>();
        auto records = std::as_bytes(std::span{lamps}) | std::ranges::to<std::vector>();
        records.append_range(std::as_bytes(std::span{lighting.emitters}));
        return Lamps{.records = std::move(records), .masks = table};
    });
}

// --- [PASSES]

auto openings_of(const Library& library, const Rays& rays, const Kernel& kernel) -> std::expected<id<MTLBuffer>, Failure> {
    return library.queue->pipeline(kernel).and_then([&](id<MTLComputePipelineState> pipeline) {
        const auto entry = [&](NSString* name) { return [pipeline functionHandleWithName:name].gpuResourceID; };
        const bool shadows = kernel.reachable.size() > 1U;
        const auto path = entry(@"material_path_opening");
        const auto cutout = shadows ? entry(@"material_shadow_cutout") : path;
        const auto pane = shadows ? entry(@"material_shadow_pane") : path;
        const auto table = rays.panes
                           | std::views::transform([&](bool clear) { return std::array<MTLResourceID, material_ray_kinds>{path, clear ? pane : cutout}; })
                           | std::views::join
                           | std::ranges::to<std::vector>();
        return std::ranges::all_of(table, [](MTLResourceID held) static { return std::bit_cast<std::uint64_t>(held) != 0U; }) ? buffer(library.device(), std::as_bytes(std::span{table}))
                                                                                                                              : failure(Cause::unsupported, "a kernel of the scene links no openings");
    });
}

auto arguments_of(const Drawing& drawing, const material_path_view& view, id<MTLBuffer> _Nullable openings) -> std::vector<Argument> {
    const auto& shapes = drawing.shapes;
    const auto traced = [&] {
        const MTLIntersectionFunctionBufferArguments linked{
            .intersectionFunctionBuffer = openings.gpuAddress, .intersectionFunctionBufferSize = openings.length, .intersectionFunctionStride = sizeof(MTLResourceID)
        };
        return std::vector<Argument>{{.slot = 0U, .value = shapes.rays->instances}, {.slot = 1U, .value = Range{.buffer = shapes.rays->tables.record}}, {.slot = 4U, .value = bytes(linked)}};
    };
    const auto flat = [&] { return std::vector<Argument>{{.slot = 1U, .value = Range{.buffer = shapes.plane->record}}, {.slot = 4U, .value = bytes(shapes.placed.front().relief)}}; };
    auto arguments = openings != nil ? traced() : flat();
    arguments.append_range(std::vector<Argument>{{.slot = 2U, .value = bytes(view)}, {.slot = 3U, .value = drawing.lamps}});
    return arguments;
}

auto gathered(std::uint32_t samples, const std::uint32_t* _Nullable cancelled, auto draw) -> std::expected<std::uint32_t, Failure> {
    return data::outcomes::iterate(0U, [&](std::uint32_t done) -> std::expected<std::optional<std::uint32_t>, Failure> {
        const bool ends = done == samples || stopped(data::outcomes::borrowed(cancelled));
        return ends ? std::expected<std::optional<std::uint32_t>, Failure>{std::nullopt} : draw(done).transform([&] { return std::optional{done + 1U}; });
    });
}

auto shade(const Drawing& drawing, Schedule& schedule, const material_path_view& first, id<MTLBuffer> _Nullable openings, std::vector<id<MTLTexture> _Nullable> planes)
    -> std::expected<void, Failure> {
    const bool lit = planes.front() != nil;
    const auto rounds = lit ? std::max((first.light_count + material_shaded_lamps - 1U) / material_shaded_lamps, 1U) : 1U;
    return each(std::views::indices(rounds), [&](std::uint32_t round) {
        auto view = first;
        view.round = round;
        view.rounds = rounds;
        const auto& lens = view.view.camera.lens;
        return schedule.run(Pass{
            .kernel = openings != nil ? shaded_kernel() : Kernel{.name = "material_shaded_plane"},
            .grid = MTLSizeMake(lens.width, lens.height, 1U),
            .textures = planes,
            .arguments = arguments_of(drawing, view, openings),
            .reached = drawing.reached
        });
    });
}

auto trace(const Drawing& drawing, Schedule& schedule, const material_path_view& first, std::uint32_t samples, id<MTLTexture> picture, const std::uint32_t* _Nullable cancelled = nullptr)
    -> std::expected<std::uint32_t, Failure> {
    const auto device = drawing.shapes.library->device();
    const auto& lens = first.view.camera.lens;
    const auto pieces = [](std::size_t length, std::size_t piece) static { return (length + piece - 1U) / piece; };
    const auto capacity = std::min<std::uint64_t>(available(device), device.maxBufferLength) / sizeof(material_path);
    const auto full = static_cast<std::size_t>(std::min<std::uint64_t>(capacity, material_stored_paths)) / lens.width;
    const auto surfaces = std::size_t{first.bounces} + 2U;
    const auto steps = drawing.shapes.scatters() ? 2U * surfaces + first.scatterings : surfaces;
    const auto rounds = pieces(steps, material_path_steps);
    const auto height = std::size_t{lens.height};
    const auto rows = rounds == 1U ? height : std::min(height, full >= traced_side ? full / traced_side * traced_side : full);
    const auto strips = pieces(height, std::max(rows, 1UZ));
    const auto traced = [&](id<MTLBuffer> paths, std::uint32_t sample, std::size_t index) {
        const auto row = index / rounds * rows;
        auto view = first;
        view.frame += sample;
        view.row = static_cast<std::uint32_t>(row);
        view.round = static_cast<std::uint32_t>(index % rounds);
        view.rounds = static_cast<std::uint32_t>(rounds);
        auto arguments = arguments_of(drawing, view, drawing.traced_openings);
        arguments.push_back({.slot = 5U, .value = Range{.buffer = paths}});
        return schedule.run(Pass{
            .kernel = traced_kernel(),
            .grid = MTLSizeMake(lens.width, std::min(rows, height - row), 1U),
            .origin = MTLSizeMake(0U, row, 0U),
            .textures = {picture},
            .arguments = std::move(arguments),
            .reached = drawing.reached,
            .group = square(traced_side),
            .weight = static_cast<double>(rays_at_surface * std::min(steps, std::size_t{material_path_steps}))
        });
    };
    return rows == 0U ? failure(Cause::out_of_memory, "a row of paths does not fit in device memory")
                      : buffer(device, sizeof(material_path) * (rounds > 1U ? lens.width * rows : 1U)).and_then([&](id<MTLBuffer> paths) {
                            return gathered(
                                samples, cancelled, [&](std::uint32_t sample) { return each(std::views::indices(strips * rounds), [&](std::size_t index) { return traced(paths, sample, index); }); });
                        });
}

// --- [DENOISING]

constexpr std::array guide_formats{
    MTLPixelFormatRGBA32Float,
    MTLPixelFormatRGBA16Float,
    MTLPixelFormatRGBA16Float,
    MTLPixelFormatRGBA16Float,
    MTLPixelFormatR32Float,
    MTLPixelFormatRG16Float,
    MTLPixelFormatR16Float,
    MTLPixelFormatR16Float,
    MTLPixelFormatR16Float
};

auto settled(scheduling_status status, void* _Nullable error) -> std::expected<void, Failure> {
    NSError* const cause = (__bridge_transfer NSError*)error;
    return status == scheduling_status_done ? std::expected<void, Failure>{} : failure(cause, "a denoised picture", static_cast<Cause>(status));
}

auto make_denoiser(const Library& library, MTLSize traced, MTLSize shown, id<MTLTexture> output, std::shared_ptr<reconstruction_scaler> held) -> std::expected<material_scene::Denoiser, Failure> {
    const auto device = library.device();
    const auto opened = [&] -> std::expected<std::shared_ptr<reconstruction_scaler>, Failure> {
        reconstruction_scaler* made = nullptr;
        void* error = nullptr;
        const auto status = reconstruction_scaler_create(device, &made, &error);
        return settled(status, error).transform([&] { return std::shared_ptr<reconstruction_scaler>{made, reconstruction_scaler_destroy}; });
    };
    const auto guide = [&](MTLPixelFormat format) {
        return Transient{.content = Shape{.format = format, .extent = traced, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget}};
    };
    const bool whole_picture = output.width == shown.width && output.height == shown.height;
    const auto staged = [&] { return texture(device, {.format = output.pixelFormat, .extent = shown, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget}); };
    const auto guided = [&](std::shared_ptr<reconstruction_scaler> scaler) {
        return Transients::open(device, guide_formats | std::views::transform(guide) | std::ranges::to<std::vector>()).and_then([&](Transients guides) {
            return (whole_picture ? std::expected<id<MTLTexture>, Failure>{nil} : staged()).transform([&](id<MTLTexture> _Nullable stage) {
                return material_scene::Denoiser{.scaler = std::move(scaler), .guides = std::move(guides), .staged = stage, .traced = traced, .shown = shown};
            });
        });
    };
    return (held ? std::expected<std::shared_ptr<reconstruction_scaler>, Failure>{std::move(held)} : opened()).and_then(guided);
}

auto denoise(const Drawing& drawing, Schedule& schedule, const material_path_view& view, std::uint32_t samples, bool follows, const material_scene::Denoiser& denoiser, id<MTLTexture> output)
    -> std::expected<void, Failure> {
    const auto guide = [&](std::size_t at) { return denoiser.guides.texture(at); };
    const auto matrices = clip_matrices(view.view);
    const auto shown = denoiser.staged != nil ? denoiser.staged : output;
    const reconstruction_guides guides{.diffuse_albedo = guide(2U), .specular_albedo = guide(3U), .normal = guide(1U), .roughness = guide(6U), .hit_distance = guide(7U)};
    const reconstruction_frame frame{
        .color = guide(0U),
        .output = shown,
        .motion = guide(5U),
        .depth = guide(4U),
        .reactive = guide(8U),
        .guides = &guides,
        .world_to_view = matrices.world_to_view,
        .view_to_clip = matrices.view_to_clip,
        .jitter = view.view.jitter,
        .depth_reversed = view.view.depth.empty == 0.0F ? 1U : 0U,
        .reset = follows ? 0U : 1U
    };
    std::vector<id<MTLTexture> _Nullable> planes{nil};
    planes.append_range(std::views::iota(1UZ, guide_formats.size()) | std::views::transform(guide));
    auto inside = view;
    inside.corner = {};
    const auto prepared = [&] {
        void* error = nullptr;
        const auto status = reconstruction_scaler_prepare(denoiser.scaler.get(), &frame, reconstruction_commands_metal4, &error);
        return settled(status, error);
    };
    const auto rebuilt = [&] {
        auto outcome = std::expected<void, Failure>{};
        std::vector<Access> touched{{.resource = shown, .written = true}};
        touched.append_range(std::views::indices(guide_formats.size()) | std::views::transform([&](std::size_t at) { return Access{.resource = guide(at)}; }));
        const Framework denoised{.touched = std::move(touched), .encode = [&](id<MTL4CommandBuffer> commands) {
                                     void* used = nullptr;
                                     void* error = nullptr;
                                     const auto status = reconstruction_scaler_encode(denoiser.scaler.get(), &frame, commands, &used, &error);
                                     drawing.kept.push_back((__bridge_transfer id)used);
                                     outcome = settled(status, error);
                                 }};
        return schedule.run(denoised).and_then([&] { return std::move(outcome); });
    };
    const auto delivered = [&](id<MTLTexture> from) {
        const auto extent = MTLSizeMake(from.width, from.height, 1U);
        const auto corner = MTLOriginMake(view.corner.x, view.corner.y, 0U);
        const auto copy = [=](id<MTL4ComputeCommandEncoder> encoder) {
            [encoder copyFromTexture:from
                         sourceSlice:0U
                         sourceLevel:0U
                        sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                          sourceSize:extent
                           toTexture:output
                    destinationSlice:0U
                    destinationLevel:0U
                   destinationOrigin:corner];
        };
        return schedule.run(Command{.touched = {{.resource = from}, {.resource = output, .written = true}}, .encode = copy});
    };
    return prepared()
        .and_then([&] { return shade(drawing, schedule, inside, drawing.shaded_openings, planes); })
        .and_then([&] { return trace(drawing, schedule, inside, samples, guide(0U)).transform([](std::uint32_t) static {}); })
        .and_then(rebuilt)
        .and_then([&] { return each(filled(denoiser.staged), delivered); });
}

// --- [REQUIREMENTS]

auto accepted(const Library& library, std::span<const material_shot> shots, std::span<const id<MTLTexture> _Nullable, plane_count> planes) -> std::expected<void, Failure> {
    const auto radiance = planes.front();
    const auto format = radiance.pixelFormat;
    const auto takes = [&](material_method method) { return std::ranges::contains(shots, method, &material_shot::method); };
    const bool gathers = library.accepts(radiance, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
                         && (format == MTLPixelFormatRGBA32Float || (format == MTLPixelFormatRGBA16Float && !takes(material_method_traced)));
    const auto named = planes.back();
    const bool identified = named == nil || (library.accepts(named, MTLTextureUsageShaderWrite, MTLDataTypeUInt) && named.pixelFormat == MTLPixelFormatRG32Uint);
    const auto written = [&](id<MTLTexture> _Nullable plane) { return plane == nil || library.accepts(plane, MTLTextureUsageShaderWrite); };
    const auto matches = [&](id<MTLTexture> _Nullable plane) { return plane == nil || (plane.width == radiance.width && plane.height == radiance.height); };
    const auto stated = [&](const auto& entry) -> std::expected<void, Failure> {
        const auto& [index, shot] = entry;
        const auto place = std::format("shots[{}]", index);
        const bool coded = codes_depth(shot.view);
        return shot.method > material_method_denoised              ? refused(place, "names no method")
               : !usable(shot.view)                                ? refused(place, "needs a camera at a finite place with a lens that states its own window")
               : shot.samples == 0U || shot.samples > most_samples ? refused(place, "takes 1 to 65,536 samples")
               : shot.bounces > material_most_bounces || shot.scatterings == 0U || shot.scatterings > material_most_scatterings
                   ? refused(place, "takes up to 64 bounces and 1 to 256 scattering events")
               : !(shot.scale >= 0.0F) || !std::isfinite(shot.scale)                     ? refused(place, "has a negative or endless scale")
               : !coded && (planes[4] != nil || shot.method == material_method_denoised) ? refused(place, "codes no depth, which its picture needs")
               : shot.method == material_method_denoised && (!is_flat(shot.view) || is_parallel(shot.view) == (shot.view.depth.reciprocal != 0U))
                   ? refused(place, "has a lens or depth coding no projection matrix can state, which a denoised picture needs", Cause::unsupported)
               : shot.method == material_method_denoised && reconstruction_support_read(library.device()).denoised_enlargement.metal4 == 0U
                   ? refused(place, "asks for denoising, which this device lacks", Cause::unsupported)
                   : std::expected<void, Failure>{};
    };
    return shots.empty() || radiance == nil || radiance.width < shots.size() || radiance.width % shots.size() != 0U
               ? failure(Cause::invalid, "the picture takes one or more shots side by side, each of one width")
           : radiance.device != library.device() ? failure(Cause::invalid, "the picture and the scene use different devices")
           : (takes(material_method_shaded) || takes(material_method_traced)) && !gathers
               ? failure(Cause::invalid, "light gathers in a readable and writable RGBA texture, of 32-bit floats for traced light and 16 or 32 for shaded")
           : !std::ranges::all_of(planes.subspan(1U, plane_count - 2U), written) || !identified || !std::ranges::all_of(planes, matches)
               ? failure(Cause::invalid, "the planes beside the light must be writable at its size, floating point but for the RG32Uint identities")
               : each(std::views::enumerate(shots), stated);
}

// --- [RENDERING]

auto same_light(const material_scene::Drawn_shot& held, material_shot shot, std::uint64_t lighting, std::uint32_t edit) -> bool {
    shot.samples = held.shot.samples;
    shot.restarts = held.shot.restarts;
    return held.samples > 0U && held.lighting == lighting && held.edit == edit && std::ranges::equal(bytes(held.shot), bytes(shot));
}

auto draw_shot(const Drawing& drawing,
    Schedule& schedule,
    const material_shot& shot,
    std::uint32_t index,
    MTLSize size,
    std::span<const id<MTLTexture> _Nullable, plane_count> planes,
    std::optional<material_scene::Drawn_shot> held,
    const std::uint32_t* _Nullable cancelled) -> std::expected<Drawn_part, Failure> {
    const auto& library = *drawing.shapes.library;
    const auto edit = drawing.shapes.edit;
    const auto lighting = drawing.lighting.identity;
    auto known = shot.restarts == 0U ? std::move(held) : std::nullopt;
    const bool denoised = shot.method == material_method_denoised;
    const auto openings = shot.method == material_method_shaded && drawing.shapes.plane ? nil : drawing.shaded_openings;
    const auto start = !denoised && known && same_light(*known, shot, lighting, edit) ? known->samples : 0U;
    const auto before = known ? known->shot.view : shot.view;
    const auto seen = known ? known->edit : edit;
    const auto view_at = [&](MTLSize extent) {
        return material_path_view{
            .environment = drawing.lighting.environment,
            .view = sized(shot.view, extent),
            .previous = sized(before, extent).camera,
            .corner = {.x = index * static_cast<std::uint32_t>(size.width), .y = 0U},
            .light_count = static_cast<std::uint32_t>(drawing.lighting.lights.size()),
            .centered = shot.centered,
            .frame = start,
            .bounces = shot.bounces,
            .scatterings = shot.scatterings,
            .seed = shot.seed,
            .brightest = shot.brightest,
            .white_luminance = shot.white_luminance,
            .exterior_ior = shot.exterior_ior,
            .seen = seen
        };
    };
    const auto kept = [&](std::uint32_t samples, std::uint32_t frames, std::optional<material_scene::Denoiser> denoiser) {
        return material_scene::Drawn_shot{.shot = shot, .lighting = lighting, .edit = edit, .samples = samples, .frames = frames, .denoiser = std::move(denoiser)};
    };
    const auto guide = [&] -> std::expected<void, Failure> {
        const auto beside = planes.subspan(1U);
        auto view = view_at(size);
        view.centered = 1U;
        std::vector<id<MTLTexture> _Nullable> chosen{nil};
        chosen.append_range(beside);
        const bool wanted = start == 0U && std::ranges::any_of(beside, [](id<MTLTexture> _Nullable plane) static { return plane != nil; });
        return wanted ? shade(drawing, schedule, view, openings, std::move(chosen)) : std::expected<void, Failure>{};
    };
    const auto added = [&] {
        const auto view = view_at(size);
        const auto shaded = [&](std::uint32_t sample) {
            auto next = view;
            next.frame += sample;
            return shade(drawing, schedule, next, openings, {planes.front()});
        };
        return (shot.method == material_method_traced ? trace(drawing, schedule, view, shot.samples, planes.front(), cancelled) : gathered(shot.samples, cancelled, shaded))
            .transform([&](std::uint32_t done) { return Drawn_part{.shown = kept(std::saturating_add(start, done), 0U, std::nullopt), .whole = done == shot.samples}; });
    };
    const auto rebuilt = [&] {
        const auto pixels = [](MTLSize extent) static { return reconstruction_size{.width = static_cast<std::uint32_t>(extent.width), .height = static_cast<std::uint32_t>(extent.height)}; };
        const auto rendered = reconstruction_render_size(library.device(), pixels(size), shot.scale > 0.0F ? 1.0F / shot.scale : 1.0F);
        const auto traced = MTLSizeMake(rendered.width, rendered.height, 1U);
        auto prior = known.and_then([](material_scene::Drawn_shot& shown) static { return std::exchange(shown.denoiser, std::nullopt); });
        const bool follows = prior && prior->fits(traced, size);
        const auto frames = follows ? known->frames : 0U;
        const auto resized = [&] {
            auto scaler = prior.transform([](material_scene::Denoiser& held) static { return std::move(held.scaler); }).value_or(nullptr);
            prior.reset();
            return make_denoiser(library, traced, size, planes.front(), std::move(scaler));
        };
        const auto draw = [&](material_scene::Denoiser denoiser) {
            auto view = view_at(traced);
            view.view.jitter = reconstruction_jitter(frames, rendered, pixels(size));
            view.centered = 1U;
            view.seed += frames;
            return denoise(drawing, schedule, view, shot.samples, follows, denoiser, planes.front()).transform([&] {
                return Drawn_part{.shown = kept(std::saturating_add(follows ? known->samples : 0U, shot.samples), frames + 1U, std::move(denoiser)), .whole = true};
            });
        };
        return (follows ? std::expected<material_scene::Denoiser, Failure>{*std::move(prior)} : resized()).and_then(draw);
    };
    return guide().and_then([&] { return denoised ? rebuilt() : added(); });
}

auto render(material_scene& scene,
    std::shared_ptr<const Shapes> shapes,
    const Lighting& lighting,
    std::span<const material_shot> shots,
    const std::array<id<MTLTexture> _Nullable, plane_count>& planes,
    scheduling_pace pace,
    const std::uint32_t* _Nullable cancelled) -> std::expected<void, Failure> {
    const auto& library = *scene.library;
    const auto takes = [&](material_method method) { return std::ranges::contains(shots, method, &material_shot::method); };
    const bool traces = takes(material_method_traced) || takes(material_method_denoised);
    const auto lined = [&](const Rays& rays, const Kernel& kernel, bool needed) {
        const auto found = [&] { return library.queue->prepare(std::span{&kernel, 1UZ}, data::outcomes::borrowed(cancelled)).and_then([&] { return openings_of(library, rays, kernel); }); };
        return needed ? found() : std::expected<id<MTLBuffer>, Failure>{nil};
    };
    const auto drawn = [&](id<MTLBuffer> _Nullable traced, id<MTLBuffer> _Nullable shaded, Lamps lamps) -> std::expected<void, Failure> {
        const auto radiance = planes.front();
        const auto stream = scene.picture(radiance);
        const std::unique_lock turn{stream->turn};
        const auto size = MTLSizeMake(radiance.width / shots.size(), radiance.height, 1U);
        std::vector<id> kept{};
        Drawing drawing{.shapes = *shapes, .lighting = lighting, .lamps = std::move(lamps.records), .reached = lighting.reached, .traced_openings = traced, .shaded_openings = shaded, .kept = kept};
        drawing.reached.push_back(lamps.masks);
        std::ranges::for_each(shapes->plane, [&](const Tables& plane) { drawing.reached.append_range(plane.reached); });
        std::ranges::for_each(data::outcomes::borrowed(shapes->rays.get()), [&](const Rays& rays) { drawing.reached.append_range(rays.reached); });
        drawing.reached.append_range(std::array{filled(traced), filled(shaded)} | std::views::join);
        auto held = std::exchange(stream->shots, {});
        held = held.size() == shots.size() ? std::move(held) : std::vector<material_scene::Drawn_shot>{};
        std::vector<Drawn_part> done{};
        done.reserve(shots.size());
        const auto step = [&](Schedule& schedule, const auto& entry) {
            const auto& [index, shot] = entry;
            const auto at = static_cast<std::size_t>(index);
            auto before = at < held.size() ? std::optional{std::move(held[at])} : std::nullopt;
            const auto next = [&] { return draw_shot(drawing, schedule, shot, static_cast<std::uint32_t>(at), size, planes, std::move(before), cancelled); };
            const auto left = [&] { return std::expected<Drawn_part, Failure>{Drawn_part{.shown = std::move(before).value_or(material_scene::Drawn_shot{}), .whole = false}}; };
            return (stopped(data::outcomes::borrowed(cancelled)) ? left() : next()).transform([&](Drawn_part part) { done.push_back(std::move(part)); });
        };
        const auto finished = independent(planes, drawing.reached)
                                  ? library.queue->submit([&](Schedule& schedule) { return each(std::views::enumerate(shots), [&](const auto& entry) { return step(schedule, entry); }); },
                                        {.pace = pace.command > 0.0F || takes(material_method_traced) ? pace : scheduling_pace_frame})
                                  : failure(Cause::invalid, "the planes of the picture overlap one another or an input of the scene");
        return finished.and_then([&]() -> std::expected<void, Failure> {
            stream->shots = done | std::views::transform([](Drawn_part& part) static { return std::move(part.shown); }) | std::ranges::to<std::vector>();
            return std::ranges::all_of(done, &Drawn_part::whole) ? std::expected<void, Failure>{} : failure(Cause::cancelled, "the caller stopped the picture");
        });
    };
    const auto open = [&](Lamps lamps) {
        const bool guides = std::ranges::any_of(planes | std::views::drop(1U), [](id<MTLTexture> _Nullable plane) static { return plane != nil; });
        const bool shades = (takes(material_method_shaded) && !shapes->plane) || takes(material_method_denoised) || (guides && traces);
        return !shapes->rays ? drawn(nil, nil, std::move(lamps)) : lined(*shapes->rays, traced_kernel(), traces).and_then([&](id<MTLBuffer> _Nullable traced) {
            return lined(*shapes->rays, shaded_kernel(), shades).and_then([&](id<MTLBuffer> _Nullable shaded) { return drawn(traced, shaded, std::move(lamps)); });
        });
    };
    return lamps_of(lighting, shapes->bounds, library.device()).and_then(open);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto material_method_supports(const material_library* library, material_method method) noexcept -> bool {
    return graphics::materials::on_device(*library)
        .transform([&](const Library& opened) {
            return graphics::materials::traces_rays(opened.device()) && (method != material_method_denoised || reconstruction_support_read(opened.device()).denoised_enlargement.metal4 != 0U);
        })
        .value_or(false);
}

auto material_scene_create(material_library* library,
    const material_shape* shapes,
    size_t count,
    const uint32_t* _Nullable cancelled,
    material_scene* _Nullable* _Nonnull scene,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        std::vector<Held_bake> bakes{};
        return graphics::materials::on_device(*library)
            .and_then([&](const Library& opened) { return graphics::materials::formed_shapes(opened, viewed(shapes, count), std::nullopt, bakes, cancelled); })
            .transform([&](std::shared_ptr<const Shapes> formed) { *scene = std::make_unique<material_scene>(library->state, std::move(formed)).release(); });
    }));
}

auto material_scene_edit(material_scene* scene, const material_shape* shapes, size_t count, const uint32_t* _Nullable cancelled, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const std::unique_lock editing{scene->editing};
        const auto former = scene->standing();
        return graphics::materials::formed_shapes(*scene->library, viewed(shapes, count), *former, scene->bakes, cancelled).transform([&](std::shared_ptr<const Shapes> formed) {
            const std::unique_lock turn{scene->turn};
            scene->shapes = std::move(formed);
        });
    }));
}

auto material_scene_bounds_read(const material_scene* scene) noexcept -> material_bounds { return scene->standing()->bounds; }

auto material_scene_shot_read(const material_scene* scene, material_view view, float aspect) noexcept -> material_shot {
    auto shot = material_shot_quick;
    shot.view = framed(scene->standing()->bounds, view, aspect);
    return shot;
}

auto material_scene_render(material_scene* scene,
    const material_lighting* _Nullable lighting,
    const material_shot* shots,
    size_t count,
    const material_picture* picture,
    scheduling_pace pace,
    const uint32_t* _Nullable cancelled,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto& library = *scene->library;
        const auto stated = viewed(shots, count);
        const auto planes = planes_of(*picture);
        const auto photographic = [&] {
            const std::unique_lock held{scene->lighting};
            return graphics::materials::make_lighting(library, material_light_rig_photographic, scene->photographic).transform([&](std::shared_ptr<const Lighting> made) {
                scene->photographic = made;
                return made;
            });
        };
        const auto lit = [&] -> std::expected<std::shared_ptr<const Lighting>, Failure> {
            return lighting == nullptr                               ? photographic()
                   : lighting->library.get() != scene->library.get() ? failure(Cause::invalid, "the lighting belongs to another material library")
                                                                     : std::expected<std::shared_ptr<const Lighting>, Failure>{lighting->standing()};
        };
        const auto standing = [&]() -> std::expected<std::shared_ptr<const Shapes>, Failure> {
            const auto shapes = scene->standing();
            const auto traced = [&]() -> std::expected<std::shared_ptr<const Shapes>, Failure> {
                const std::unique_lock editing{scene->editing};
                const auto latest = scene->standing();
                return latest->rays ? std::expected<std::shared_ptr<const Shapes>, Failure>{latest} : graphics::materials::with_rays(*latest).transform([&](std::shared_ptr<const Shapes> built) {
                    const std::unique_lock turn{scene->turn};
                    scene->shapes = built;
                    return built;
                });
            };
            const bool flat = std::ranges::all_of(stated, [](material_method method) static { return method == material_method_shaded; }, &material_shot::method);
            return shapes->rays || flat ? std::expected<std::shared_ptr<const Shapes>, Failure>{shapes} : traced();
        };
        return accepted(library, stated, planes).and_then(lit).and_then([&](const std::shared_ptr<const Lighting>& used) {
            return standing().and_then([&](const std::shared_ptr<const Shapes>& shapes) { return render(*scene, shapes, *used, stated, planes, pace, cancelled); });
        });
    }));
}

auto material_scene_samples_read(const material_scene* scene, void* radiance) noexcept -> std::uint32_t {
    const auto wanted = (__bridge id<MTLTexture>)radiance;
    const auto found = [&] -> std::shared_ptr<material_scene::Picture> {
        const std::unique_lock turn{scene->turn};
        const auto known = std::ranges::find_if(scene->pictures, [&](const auto& held) { return held->destination == wanted; });
        return known != scene->pictures.end() ? *known : nullptr;
    }();
    const auto counted = [&] {
        const std::unique_lock turn{found->turn};
        return found->shots.empty() ? 0U : std::ranges::min(found->shots | std::views::transform(&material_scene::Drawn_shot::samples));
    };
    return found ? counted() : 0U;
}

auto material_scene_destroy(material_scene* _Nullable scene) noexcept -> void { const std::unique_ptr<material_scene> ended{scene}; }

#pragma clang assume_nonnull end
