#include "shadings.hxx"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <dispatch/dispatch.h>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/events/changes.hxx"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/registrations.hxx"
#include "rhino/threads.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/viewport/passes.hxx"
#include "scenes.hxx"
#include "surfaces.h"
#include "surfaces.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::find;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto everywhere = -2.0F;
constexpr auto sun_radius = 0.00465F;
constexpr auto usual_white = 100.0F;
constexpr auto thinnest_tube = 0.005;
constexpr std::int64_t longest_wait{8 * NSEC_PER_MSEC};
constexpr rhino_shading_bound unseen{.left = std::numeric_limits<std::uint32_t>::max(), .top = std::numeric_limits<std::uint32_t>::max(), .right = 0U, .bottom = 0U, .pixels = 0U};

// --- [TYPES] ---------------------------------------------------------------------------

struct Environment {
    std::array<id<MTLResource>, 2> maps;
    shading_light_environment row{};
    float white{};
    std::optional<rhino_shading_light> sun{};

    static auto of(const rhino_shading_environment& stated) -> std::expected<Environment, values::Rhino_error> {
        const auto radiance = (__bridge id<MTLTexture>)stated.radiance_texture;
        const auto filtered = (__bridge id<MTLTexture>)stated.filtered_texture;
        const auto handle = [](id<MTLTexture> texture) static { return shading_texture_picture{.handle = std::bit_cast<std::uint64_t>(texture.gpuResourceID)}; };
        const auto& [x, y, z, w] = stated.document_to_map_quaternion;
        const auto& [red, green, blue] = stated.gain_rgb;
        const auto& [east, north, above] = stated.direction_to_sun;
        const auto& [sun_red, sun_green, sun_blue] = stated.sun_on_white_rgb;
        const auto sunlight = rhino_shading_light{
            .position = {.x = east, .y = north, .z = above},
            .placed = 0.0F,
            .heading = {.x = -east, .y = -north, .z = -above},
            .edge = everywhere,
            .color = {.x = sun_red, .y = sun_green, .z = sun_blue},
            .focus = 0.0F,
            .falloff = {.x = 1.0F, .y = 0.0F, .z = 0.0F},
            .area = 0.0F,
            .across = {},
            .shape = shading_light_shape_distant,
            .up = {},
            .reserved = 0U
        };
        return all(require(radiance != nil && filtered != nil, values::Rhino_error::invalid), require(filtered.mipmapLevelCount > 1U && stated.white_nits > 0.0F, values::Rhino_error::out_of_range))
            .transform([&] {
                return Environment{
                    .maps = {radiance, filtered},
                    .row = {.radiance = handle(radiance), .filtered = handle(filtered), .turn = {x, y, z, w}, .gain = {.x = red, .y = green, .z = blue}, .reserved = 0U},
                    .white = stated.white_nits,
                    .sun = sun_red + sun_green + sun_blue > 0.0F ? std::optional{sunlight} : std::nullopt
                };
            });
    }
};

struct Variant {
    std::array<std::uint32_t, rhino_shading_most_maps> channels;
    bool clipped;

    auto operator<=>(const Variant&) const = default;
};

}

class Engine {
public:
    static auto open(id<MTLDevice> _Nonnull device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error> {
        return viewport::library_of(device).and_then([device](id<MTLLibrary> library) {
            const auto opened = graphics::scheduling::required<id<MTL4CommandQueue>>([device newMTL4CommandQueue], nil, "the device opened no command queue")
                                    .and_then([&](id<MTL4CommandQueue> commands) { return graphics::scheduling::Queue::open(commands, {.libraries = std::span{&library, 1UZ}}); })
                                    .transform_error(viewport::refusal_of);
            MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
            constexpr bool composited{true};
            [constants setConstantValue:&composited type:MTLDataTypeBool atIndex:rhino_shading_constant_composited];
            return build_from([&](std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLFunction> vertex) { return std::shared_ptr<Engine>{new Engine{std::move(queue), library, vertex}}; },
                opened,
                function_of(library, @"rhino_shading_surface", constants));
        });
    }

    auto device() const -> id<MTLDevice> _Nonnull { return library_.device; }

    auto memory() const -> graphics::scheduling::Memory { return queue_->memory(); }

    auto run(std::span<const graphics::scheduling::Step> steps) const -> std::expected<void, values::Rhino_error> {
        return queue_->submit([&](graphics::scheduling::Schedule& schedule) { return schedule.run(steps); }, {.pace = scheduling_pace_frame}).transform_error(viewport::refusal_of);
    }

    auto stage(const Variant& variant) -> std::expected<viewport::Stage, values::Rhino_error> {
        const std::unique_lock held{gate_};
        const auto specialized = [&] {
            MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
            [constants setConstantValues:variant.channels.data() type:MTLDataTypeUInt4 withRange:NSMakeRange(rhino_shading_constant_channels, variant.channels.size() / 4UZ)];
            [constants setConstantValue:&variant.clipped type:MTLDataTypeBool atIndex:rhino_shading_constant_clipped];
            return function_of(library_, @"rhino_shading_composite", constants).transform([&](id<MTLFunction> function) { return fragments_.emplace(variant, function).first->second; });
        };
        return present(data::outcomes::find(fragments_, variant), specialized).transform([&](id<MTLFunction> function) { return viewport::Stage{.vertex = vertex_, .fragment = function}; });
    }

    auto prepare(const viewport::Pass::Format& format, const std::array<std::uint32_t, rhino_shading_most_maps>& channels) -> std::expected<void, values::Rhino_error> {
        return build_from([&](const viewport::Stage& full, const viewport::Stage& clipped) { pipelines_.prepare(format, std::array{full, clipped}); },
            stage({.channels = channels, .clipped = false}),
            stage({.channels = channels, .clipped = true}));
    }

    auto bind(const viewport::Pass& pass, const Variant& variant, viewport::Depth_test depth) -> std::expected<void, values::Rhino_error> {
        return stage(variant).and_then([&](const viewport::Stage& found) { return pipelines_.bind(pass, found, depth); });
    }

private:
    Engine(std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLLibrary> _Nonnull library, id<MTLFunction> _Nonnull vertex)
        : queue_{std::move(queue)}, library_{library}, vertex_{vertex}, pipelines_{library.device} {}

    static auto function_of(id<MTLLibrary> library, NSString* name, MTLFunctionConstantValues* constants) -> std::expected<id<MTLFunction>, values::Rhino_error> {
        NSError* error = nil;
        const id<MTLFunction> made = [library newFunctionWithName:name constantValues:constants error:&error];
        return graphics::scheduling::required<id<MTLFunction>>(made, error, graphics::scheduling::text(name)).transform_error(viewport::refusal_of);
    }

    std::shared_ptr<graphics::scheduling::Queue> queue_;
    id<MTLLibrary> _Nonnull library_;
    id<MTLFunction> _Nonnull vertex_;
    viewport::Pass_pipelines pipelines_;
    std::map<Variant, id<MTLFunction>> fragments_{};
    std::mutex gate_{};
};

struct Visibility {
    std::shared_ptr<const Shaded_view> view;
    id<MTLTexture> _Nonnull numbers;
    id<MTLTexture> _Nonnull depth;
    std::vector<rhino_shading_area> areas;

    static auto of(const Engine& engine, std::shared_ptr<const Shaded_view> view) -> std::expected<std::shared_ptr<const Visibility>, values::Rhino_error>;

    auto read(const Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error>;

    auto grid(std::uint32_t x, std::uint32_t y, std::uint32_t spacing) const -> rhino_shading_grid {
        return {.x = x, .y = y, .spacing = spacing, .instances = view->rows.empty() ? 0U : static_cast<std::uint32_t>(view->scene->layout->instances.size())};
    }
};

namespace {

struct Material {
    rhino_shading_result result{};
    std::shared_ptr<const Visibility> visibility;
    std::vector<id<MTLTexture>> maps;
    std::array<std::uint32_t, rhino_shading_most_maps> channels{};
    std::uint32_t slot{};

    static auto of(std::shared_ptr<const Visibility> visibility, const rhino_shading_material& stated) -> std::expected<Material, values::Rhino_error>;
};

struct Shown_viewport {
    std::shared_ptr<const Shaded_view> published{};
    std::shared_ptr<const Shaded_view> now{};
    std::map<std::uint32_t, Material> shown{};
    std::vector<Run> runs{};
    id<MTLBuffer> _Nullable rows{};
    std::uint32_t frame{};

    auto number_of(std::uint32_t instance) const -> std::uint32_t {
        return find(shown, now->scene->part_of(instance).row.slot).transform([&](const Material& material) { return now->scene->number_in(*material.visibility->view->scene, instance); }).value_or(0U);
    }
};

}

struct Shading final : CRhinoDisplayConduit, values::Live_registration, std::enable_shared_from_this<Shading> {
    values::Registration<rhino_shading_callbacks> callbacks;
    std::uint32_t document;
    rhino_shading_flags flags;
    std::shared_ptr<Engine> engine{};
    std::shared_ptr<const std::vector<Surface>> surfaces{std::make_shared<const std::vector<Surface>>()};
    std::flat_set<std::uint32_t> slots{};
    std::optional<Environment> environment{};
    std::shared_ptr<const events::Document_changes> changes{events::watch_documents()};
    Mesh_cache meshes{};
    std::shared_ptr<const Layout> latest{};
    std::uint64_t formed{};
    std::map<ON_UUID, Shown_viewport, std::remove_cv_t<decltype(values::uuid_less)>> viewports{};
    std::optional<Shown_viewport> awaited{};
    std::uint64_t generation{};

    Shading(std::uint32_t shaded, rhino_shading_flags outputs, values::Registration<rhino_shading_callbacks> registration);
    ~Shading() override;

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool& terminate) -> bool override;

    auto replace(std::vector<Surface> rows) -> std::expected<void, values::Rhino_error>;

    auto open(const ON_UUID& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_snapshot>, values::Rhino_error>;

    auto show(const Shaded_view& view, std::span<Material> materials) -> std::expected<void, values::Rhino_error>;

    auto redraw() const -> void;

private:
    auto hide(const CRhinoDisplayPipeline& pipeline) const -> std::expected<void, values::Rhino_error>;

    auto shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error>;

    auto update(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Shown_viewport& into, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error>;

    auto composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const Shown_viewport& drawn, bool translucent) const -> std::expected<void, values::Rhino_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISIBILITY]

namespace {

auto bound(std::size_t slot, id<MTLBuffer> buffer) -> graphics::scheduling::Argument { return {.slot = slot, .value = graphics::scheduling::Range{.buffer = buffer}}; }

}

auto Visibility::of(const Engine& engine, std::shared_ptr<const Shaded_view> view) -> std::expected<std::shared_ptr<const Visibility>, values::Rhino_error> {
    const Layout& layout = *view->scene->layout;
    const auto extent = MTLSizeMake(static_cast<NSUInteger>(view->size.cx), static_cast<NSUInteger>(view->size.cy), 1U);
    graphics::scheduling::Storing storing{.memory = engine.memory()};
    const auto target = [&](MTLPixelFormat format) { return storing.image({.format = format, .extent = extent, .usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead}); };
    const auto numbers = target(MTLPixelFormatRG32Uint);
    const auto depth = target(MTLPixelFormatDepth32Float);
    const auto rows = storing.copy(view->rows);
    const auto camera = storing.copy(std::span{&view->camera, 1UZ});
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> bounds = storing.copy(std::vector(layout.slots.size(), unseen));
    const auto drawn = [&](const Run& run) {
        const Layout::Part& part = layout.parts[run.part];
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
            .stages = {graphics::scheduling::Stage_arguments{.arguments = {bound(0U, layout.part_rows), bound(1U, view->scene->instance_rows), bound(2U, rows), bound(3U, camera)}}}
        };
    };
    const auto found = [&] {
        const std::array<graphics::scheduling::Step, 2> steps{
            graphics::scheduling::Drawing{
                .colors = {{.texture = numbers, .cleared = true}},
                .depth = graphics::scheduling::Target{.texture = depth, .cleared = true, .clear = {1.0F, 0.0F, 0.0F, 0.0F}},
                .draws = runs_of(layout, view->rows) | std::views::transform(drawn) | std::ranges::to<std::vector>()
            },
            graphics::scheduling::Pass{
                .kernel = {.name = "rhino_shading_bounds"}, .grid = extent, .textures = {numbers}, .arguments = {bound(0U, layout.part_rows), bound(1U, view->scene->instance_rows), bound(2U, bounds)}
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
        const auto counted = data::outcomes::borrowed(static_cast<const rhino_shading_bound*>(bounds.contents), layout.slots.size());
        auto covered = std::views::zip_transform(area, layout.slots, counted) | std::ranges::to<std::vector>();
        return std::make_shared<const Visibility>(Visibility{.view = std::move(view), .numbers = numbers, .depth = depth, .areas = std::move(covered)});
    });
}

auto Visibility::read(const Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error> {
    static constexpr std::array formats{MTLPixelFormatRGBA32Float, MTLPixelFormatR32Uint, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA16Snorm};
    const auto texture = [](void* held) static { return (__bridge id<MTLTexture>)held; };
    const std::array outputs{texture(wanted.place_meters_rgba32float), texture(wanted.slot_r32uint), texture(wanted.step_meters_per_pixel_rgba16float), texture(wanted.frame_rgba16snorm)};
    const id<MTLTexture> first = find(outputs, [](id<MTLTexture> output) static { return output != nil; }).value_or(nil);
    const bool fits = std::ranges::all_of(std::views::zip(outputs, formats), [&](const auto& row) {
        const auto& [output, format] = row;
        return output == nil
               || (output.device == numbers.device && output.pixelFormat == format && (output.usage & MTLTextureUsageShaderWrite) != 0U && output.width == first.width
                   && output.height == first.height);
    });
    const Layout& layout = *view->scene->layout;
    const graphics::scheduling::Step pass{graphics::scheduling::Pass{
        .kernel = {.name = "rhino_shading_read"},
        .grid = MTLSizeMake(first.width, first.height, 1U),
        .textures = {numbers, outputs[0], outputs[1], outputs[2], outputs[3]},
        .arguments =
            {bound(0U, layout.part_rows),
                bound(1U, view->scene->instance_rows),
                {.slot = 2U, .value = graphics::scheduling::bytes(view->camera.projection)},
                {.slot = 3U, .value = graphics::scheduling::bytes(grid(wanted.first_pixel_x, wanted.first_pixel_y, wanted.pixels_per_texel))}},
        .reached = layout.parts | std::views::transform(&Layout::Part::resources) | std::views::join | std::ranges::to<std::vector<id<MTLAllocation>>>()
    }};
    return all(require(first != nil, values::Rhino_error::invalid), require(wanted.pixels_per_texel > 0U, values::Rhino_error::out_of_range), require(fits, values::Rhino_error::mismatched))
        .and_then([&] { return engine.run(std::span{&pass, 1UZ}); });
}

// --- [MATERIALS]

auto Material::of(std::shared_ptr<const Visibility> visibility, const rhino_shading_material& stated) -> std::expected<Material, values::Rhino_error> {
    const auto device = visibility->numbers.device;
    const auto made = [&](const material_texel& texel, std::span<const rhino_shading_map> rows) {
        auto textures = rows | std::views::transform([](const rhino_shading_map& row) static { return (__bridge id<MTLTexture>)row.texture; }) | std::ranges::to<std::vector>();
        const auto filters = [device](MTLPixelFormat format) {
            static constexpr std::array wide{MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatRGBA32Float};
            return device.supports32BitFloatFiltering || !std::ranges::contains(wide, format);
        };
        const auto usable = [&](id<MTLTexture> map) {
            return map != nil && map.device == device && map.textureType == MTLTextureType2D && (map.usage & MTLTextureUsageShaderRead) != 0U && filters(map.pixelFormat)
                   && map.width == textures.front().width && map.height == textures.front().height;
        };
        const auto writes = [](const rhino_shading_map& row) static {
            return std::ranges::all_of(row.texel_float_of_lane, [](std::uint8_t channel) static { return channel == rhino_shading_unused_lane || channel < sizeof(material_texel) / sizeof(float); });
        };
        std::array<std::uint32_t, rhino_shading_most_maps> lanes{};
        std::ranges::fill(lanes, rhino_shading_absent);
        return all(require(stated.pixels_per_texel > 0U, values::Rhino_error::out_of_range),
            require(rows.size() <= lanes.size() && std::ranges::all_of(rows, writes), values::Rhino_error::out_of_range),
            require(std::ranges::all_of(textures, usable), values::Rhino_error::mismatched))
            .transform([&] {
                std::ranges::transform(rows, lanes.begin(), [](const rhino_shading_map& row) static { return std::bit_cast<std::uint32_t>(std::to_array(row.texel_float_of_lane)); });
                return Material{
                    .result =
                        {.texel = texel,
                            .grid = visibility->grid(stated.first_pixel_x, stated.first_pixel_y, stated.pixels_per_texel),
                            .unlit = stated.unlit ? 1U : 0U,
                            .heights = {stated.least_height, stated.most_height},
                            .depth = stated.depth},
                    .visibility = std::move(visibility),
                    .maps = std::move(textures),
                    .channels = lanes,
                    .slot = stated.slot
                };
            });
    };
    return build_from(made, present(stated.mean_texel, values::Rhino_error::invalid), values::elements_of(stated.maps, stated.map_count));
}

namespace {

// --- [LIGHT]

auto linear_color(const ON_Color& color, double strength = 1.0) -> packed_float3 {
    const auto linear = [strength](double encoded) { return strength * double{shading_srgb_decoded(static_cast<float>(encoded))}; };
    return viewport::packed(ON_3dVector{linear(color.FractionRed()), linear(color.FractionGreen()), linear(color.FractionBlue())});
}

struct Lamp_face {
    ON_3dVector across;
    ON_3dVector up;

    static auto of(const ON_Light& light, double meters) -> std::optional<Lamp_face> {
        const ON_3dVector length = 0.5 * meters * light.Length();
        const ON_3dVector width = 0.5 * meters * light.Width();
        const auto flat = [&] {
            const bool turned_away = ON_CrossProduct(width, length) * light.Direction() < 0.0;
            return Lamp_face{.across = width, .up = turned_away ? -length : length};
        };
        const auto tube = [&] {
            const auto beside = filled(ON_3dVector::XAxis, values::Rhino_error::invalid, [&length](ON_3dVector& upright) { return upright.PerpendicularTo(length); }).value_or(ON_3dVector::XAxis);
            return Lamp_face{.across = length, .up = std::max(width.Length(), thinnest_tube) * beside.UnitVector()};
        };
        const auto face = light.IsRectangularLight() ? std::optional{flat()} : light.IsLinearLight() ? std::optional{tube()} : std::nullopt;
        return face.and_then([](const Lamp_face& held) static { return held.area() > 0.0 ? std::optional{held} : std::nullopt; });
    }

    auto area() const -> double { return 4.0 * ON_CrossProduct(across, up).Length(); }
};

auto light_row(const ON_Light& light, const ON_Viewport& view, double meters) -> rhino_shading_light {
    const bool held_by_camera = light.CoordinateSystem() == ON::camera_cs;
    const auto turned = [&](const ON_3dVector& vector) { return held_by_camera ? vector.x * view.CameraX() + vector.y * view.CameraY() + vector.z * view.CameraZ() : vector; };
    const auto style = light.Style();
    const bool distant = style == ON::world_directional_light || style == ON::camera_directional_light;
    const bool spot = style == ON::world_spot_light || style == ON::camera_spot_light;
    const bool flat = light.IsRectangularLight();
    const auto face = Lamp_face::of(light, meters);
    const ON_3dVector heading = turned(light.Direction()).UnitVector();
    const ON_3dVector middle = 0.5 * ((light.IsLinearLight() || flat ? light.Length() : ON_3dVector::ZeroVector) + (flat ? light.Width() : ON_3dVector::ZeroVector));
    const ON_3dVector stood = turned(light.Location() - ON_3dPoint::Origin + middle);
    const ON_3dVector away = held_by_camera ? stood : stood - (view.CameraLocation() - ON_3dPoint::Origin);
    const ON_3dVector falloff = light.Attenuation();
    const bool fades = falloff.x + falloff.y + falloff.z > 0.0;
    return {
        .position = viewport::packed(distant ? -heading : meters * away),
        .placed = distant ? 0.0F : 1.0F,
        .heading = viewport::packed(heading),
        .edge = spot ? static_cast<float>(std::cos(light.SpotAngleRadians())) : everywhere,
        .color = linear_color(light.Diffuse(), light.Intensity()),
        .focus = spot ? static_cast<float>(light.SpotExponent()) : 0.0F,
        .falloff = viewport::packed(fades ? ON_3dVector{falloff.x, falloff.y / meters, falloff.z / (meters * meters)} : ON_3dVector::XAxis),
        .area = static_cast<float>(face.transform(&Lamp_face::area).value_or(0.0)),
        .across = viewport::packed(turned(face.transform(&Lamp_face::across).value_or(ON_3dVector::ZeroVector))),
        .shape = !face  ? shading_light_shape_distant
                 : flat ? shading_light_shape_rectangle
                        : shading_light_shape_tube,
        .up = viewport::packed(turned(face.transform(&Lamp_face::up).value_or(ON_3dVector::ZeroVector))),
        .reserved = 0U
    };
}

auto lighting_of(const CRhinoDisplayPipeline& pipeline, double meters, const std::optional<Environment>& environment) -> std::expected<rhino_shading_lighting, values::Rhino_error> {
    const auto build = [&](const CRhinoDisplayEngine& engine, const CDisplayPipelineAttributes& attributes) {
        const auto lights = std::views::indices(engine.LightCount())
                            | std::views::transform([&](int index) { return borrowed(engine.GetLight(index)); })
                            | std::views::join
                            | std::views::filter(&ON_Light::IsEnabled)
                            | std::ranges::to<std::vector<ON_Light>>();
        const auto surrounds = [](const ON_Light& light) static { return light.Style() == ON::ambient_light; };
        const auto stated = attributes.m_eLightingScheme == LS_NONE ? packed_float3{.x = 1.0F, .y = 1.0F, .z = 1.0F} : linear_color(ON_Color{attributes.m_AmbientColor});
        const auto ambient = std::ranges::fold_left(lights | std::views::filter(surrounds), stated, [](packed_float3 sum, const ON_Light& light) static {
            const auto color = linear_color(light.Ambient(), light.Intensity());
            return packed_float3{.x = sum.x + color.x, .y = sum.y + color.y, .z = sum.z + color.z};
        });
        const auto sun = environment.and_then(&Environment::sun);
        auto rows = lights
                    | std::views::filter(std::not_fn(surrounds))
                    | std::views::take(std::size_t{rhino_shading_most_lights} - (sun ? 1U : 0U))
                    | std::views::transform([&](const ON_Light& light) { return light_row(light, pipeline.VP(), meters); })
                    | std::ranges::to<std::vector>();
        rows.append_range(sun);
        const auto sine = std::sin(sun_radius);
        const auto even = 1.0F / (sine * sine);
        shading_light distant{};
        distant.shape = shading_light_shape_distant;
        distant.angular_radius = sun_radius;
        distant.radiance = {.x = even, .y = even, .z = even};
        rhino_shading_lighting lighting{
            .distant = distant,
            .environment = environment.transform(&Environment::row).value_or(shading_light_environment{}),
            .ambient = ambient,
            .white = environment.transform(&Environment::white).value_or(usual_white),
            .light_count = static_cast<std::uint32_t>(rows.size()),
            .encoded = engine.LinearWorkflow().PostProcessFrameBufferOn() ? 0U : 1U,
            .lights = {}
        };
        std::ranges::copy(rows, std::begin(lighting.lights));
        return lighting;
    };
    return build_from(build, present(pipeline.Engine(), values::Rhino_error::unsupported), present(pipeline.DisplayAttrs(), values::Rhino_error::unsupported));
}

// --- [CONDUIT]

auto motions_of(const CRhinoDisplayPipeline& pipeline) -> ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> {
    ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions;
    const auto moves = [&](int index) { return pipeline.ObjectHasTransform(index) && pipeline.GetObject(index) != nullptr; };
    std::ranges::for_each(std::views::indices(pipeline.GetObjectCount()) | std::views::filter(moves),
        [&](int index) { motions.insert_or_assign(pipeline.GetObject(index)->ModelObjectId(), *pipeline.GetObjectTransform(index)); });
    return motions;
}

template <typename Record>
auto bind_record(const viewport::Pass& pass, const Record& record, MTLRenderStages stages, NSUInteger index) -> std::expected<void, values::Rhino_error> {
    return viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{&record, 1UZ}), stages, index);
}

}

Shading::Shading(std::uint32_t shaded, rhino_shading_flags outputs, values::Registration<rhino_shading_callbacks> registration)
    : CRhinoDisplayConduit{CSupportChannels::SC_PREDRAWOBJECTS | CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS | CSupportChannels::SC_OBJECTDISPLAYATTRS},
      callbacks{std::move(registration)},
      document{shaded},
      flags{outputs} {
    EnableConstantBinding(true);
}

Shading::~Shading() {
    values::contain([this] {
        Disable();
        redraw();
    });
}

auto Shading::ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool {
    const values::Protected_region region;
    const auto keep = shared_from_this();
    values::contain([&] {
        return require(active() && !surfaces->empty(), values::Rhino_error::declined).and_then([&] {
            return channel == CSupportChannels::SC_OBJECTDISPLAYATTRS ? hide(pipeline) : shade(pipeline, channel == CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS);
        });
    });
    return true;
}

auto Shading::hide(const CRhinoDisplayPipeline& pipeline) const -> std::expected<void, values::Rhino_error> {
    const auto drawn = [&](const Shown_viewport& held, const CRhinoObject& object) {
        const Layout& seen = *held.now->scene->layout;
        return seen.source.surfaces == surfaces && find(seen.objects, object.ModelObjectId()).transform([&held](std::uint32_t instance) { return held.number_of(instance) != 0U; }).value_or(false);
    };
    return build_from(
        [&](CDisplayPipelineAttributes& attributes, const CRhinoObject& object, const Shown_viewport& held) {
            attributes.m_bShadeSurface = attributes.m_bShadeSurface && !(held.now != nullptr && drawn(held, object));
        },
        present(m_pDisplayAttrs, values::Rhino_error::missing),
        present(m_pChannelAttrs, values::Rhino_error::missing).and_then([](const CChannelAttributes& held) static { return present(held.m_pObject, values::Rhino_error::missing); }),
        present(
            viewport::output_pass(pipeline) ? borrowed<const Shown_viewport>(awaited ? &*awaited : nullptr) : find(viewports, viewport::drawn_viewport_of(pipeline)), values::Rhino_error::missing));
}

auto Shading::shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error> {
    const bool shaded = borrowed(pipeline.DisplayAttrs()).transform(&CDisplayPipelineAttributes::m_bShadeSurface).value_or(false) && pipeline.RealtimeDisplayMode() == nullptr;
    return require(shaded, values::Rhino_error::declined).and_then([&] {
        return viewport::draw_in_pass(pipeline, [&](const viewport::Pass& pass) {
            const auto frame = pass.frame.get().flags;
            const auto wanted = (frame & rhino_frame_flags_printing) != 0U ? rhino_shading_flags_prints : rhino_shading_flags_captures;
            const bool live = !viewport::output_pass(pipeline);
            const auto draw = [&](Shown_viewport& into, rhino_shading_event_kind kind) {
                return (translucent ? std::expected<void, values::Rhino_error>{} : update(pipeline, pass, into, kind)).and_then([&] { return composite(pipeline, pass, into, translucent); });
            };
            const auto in_view = [&] {
                awaited.reset();
                return draw(viewports[std::bit_cast<ON_UUID>(pass.metadata.get().viewport)], rhino_shading_event_kind_changed);
            };
            const auto in_output = [&] {
                auto* const begun = translucent ? (awaited ? &*awaited : nullptr) : &awaited.emplace();
                return present(begun, values::Rhino_error::missing).and_then([&](Shown_viewport& into) { return draw(into, rhino_shading_event_kind_show_before_return); });
            };
            const auto left_out = [&] {
                awaited.reset();
                return std::expected<void, values::Rhino_error>{std::unexpect, values::Rhino_error::declined};
            };
            return live ? in_view() : magic_enum::enum_flags_test(flags, wanted) ? in_output() : left_out();
        });
    });
}

auto Shading::update(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Shown_viewport& into, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error> {
    const auto device = pass.encoder.device;
    const auto opened = [&] {
        const auto keep = [&](std::shared_ptr<Engine> made) {
            engine = std::move(made);
            std::ranges::for_each(viewports | std::views::values, [](Shown_viewport& held) static { held.shown.clear(); });
        };
        return engine != nullptr && engine->device() == device ? std::expected<void, values::Rhino_error>{} : Engine::open(device).transform(keep);
    };
    const auto laid = [&](const CRhinoDoc& shown) -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error> {
        const bool waits = kind == rhino_shading_event_kind_show_before_return;
        Layout::Source source{
            .surfaces = surfaces,
            .changes = changes->shapes.load(std::memory_order_relaxed),
            .formed = formed,
            .mode = borrowed(pipeline.DisplayAttrs()).transform(&CDisplayPipelineAttributes::Id).value_or(ON_nil_uuid),
            .device = device
        };
        const auto serves = [&](const std::shared_ptr<const Layout>& held) { return held != nullptr && (held->whole || !waits) && held->serves(source, pipeline); };
        const auto standing = viewports | std::views::values;
        const auto kept = find(standing, [&](const Shown_viewport& held) {
            return held.now != nullptr && serves(held.now->scene->layout);
        }).transform([](const Shown_viewport& held) static {
              return held.now->scene->layout;
          }).or_else([&] { return serves(latest) ? std::optional{latest} : std::nullopt; });
        const auto await = [&](const std::shared_ptr<const Layout>& made) {
            const auto resume = [weak = weak_from_this()] {
                std::ranges::for_each(borrowed(weak.lock().get()), [](Shading& held) static {
                    ++held.formed;
                    held.redraw();
                });
            };
            const auto unfinished = [&] { return made->whole ? std::nullopt : std::optional{resume}; };
            std::ranges::for_each(unfinished(), [this](const auto& next) { meshes.workers().afterwards(next); });
            latest = made;
            return made;
        };
        const auto made = [&] {
            return Layout::of(shown, pipeline, engine->memory(), std::move(source), meshes, waits ? DISPATCH_TIME_FOREVER : dispatch_time(DISPATCH_TIME_NOW, longest_wait)).transform(await);
        };
        return present(kept, made);
    };
    const auto placed = [&](std::shared_ptr<const Layout> layout) {
        auto motions = motions_of(pipeline);
        const bool same = into.now != nullptr && into.now->scene->layout == layout && into.now->scene->motions == motions;
        return same ? std::expected<std::shared_ptr<const Scene>, values::Rhino_error>{into.now->scene} : Scene::of(engine->memory(), std::move(layout), std::move(motions));
    };
    const auto publish = [&](const std::shared_ptr<const Shaded_view>& view) {
        const auto drawn = view->viewport_id;
        const auto notify = [&](const ON_UUID& id, rhino_shading_event_kind news) {
            callbacks.notify(rhino_shading_event{.viewport = std::bit_cast<rhino_uuid>(id), .generation = view->generation, .kind = news, .reserved = 0U});
        };
        const auto closes = [&](const ON_UUID& id) { return id != drawn && !viewport::viewport_in(document, std::bit_cast<rhino_uuid>(id)); };
        into.published = view;
        notify(drawn, kind);
        std::ranges::for_each(viewports | std::views::keys | std::views::filter(closes) | std::ranges::to<std::vector>(), [&](const ON_UUID& id) {
            viewports.erase(id);
            notify(id, rhino_shading_event_kind_closed);
        });
    };
    const auto seen = [&](Shaded_view view) {
        const auto frame = pass.frame.get().serial;
        const bool known = into.published != nullptr && (into.published->shows_same(view) || (into.frame == frame && into.published->stereo_eye != view.stereo_eye));
        view.generation = known ? into.published->generation : ++generation;
        into.frame = frame;
        into.now = std::make_shared<const Shaded_view>(std::move(view));
        const auto news = [&] { return known ? std::nullopt : std::optional{into.now}; };
        std::ranges::for_each(news(), publish);
        auto rows = into.now->rows;
        std::ranges::for_each(rows, [&](rhino_shading_visible& row) { row.shown = into.number_of(row.instance); });
        graphics::scheduling::Storing storing{.memory = engine->memory()};
        into.rows = storing.copy(rows);
        into.runs = runs_of(*into.now->scene->layout, rows);
        return std::move(storing.outcome).transform_error(viewport::refusal_of);
    };
    return opened()
        .and_then([&] { return present(pipeline.GeometrySource(), values::Rhino_error::missing); })
        .and_then(laid)
        .and_then(placed)
        .and_then([&](std::shared_ptr<const Scene> scene) { return Shaded_view::of(pipeline, pass, std::move(scene), borrowed(into.now.get())); })
        .and_then(seen);
}

auto Shading::composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const Shown_viewport& drawn, bool translucent) const -> std::expected<void, values::Rhino_error> {
    const auto encoder = pass.encoder;
    const auto level = boost::scope::make_scope_exit([encoder] noexcept { [encoder setDepthBias:0.0F slopeScale:0.0F clamp:0.0F]; });
    const auto draw = [&](const Run& run) {
        const Layout::Part& part = drawn.now->scene->layout->parts[run.part];
        const Material& material = drawn.shown.find(part.row.slot)->second;
        const Shaded_view& then = *material.visibility->view;
        return engine->bind(pass, {.channels = material.channels, .clipped = run.clipped}, {.shown = viewport::Depth_test::Shown::before, .written = !translucent})
            .and_then([&] { return bind_record(pass, then.camera.projection, MTLRenderStageVertex, 5U); })
            .and_then([&] { return bind_record(pass, material.result, MTLRenderStageFragment, 1U); })
            .transform([&] {
                const float lift = part.row.whole != 0U ? 0.0F : -1.0F;
                [encoder setDepthBias:2.0F * lift slopeScale:lift clamp:0.0F];
                [encoder setVertexBuffer:then.scene->instance_rows offset:0U atIndex:4U];
                [encoder setFragmentTexture:material.visibility->numbers atIndex:0U];
                [encoder setFragmentTexture:material.visibility->depth atIndex:1U];
                std::ranges::for_each(std::views::indices(std::size_t{rhino_shading_most_maps}),
                    [&](std::size_t slot) { [encoder setFragmentTexture:(slot < material.maps.size() ? material.maps[slot] : nil) atIndex:slot + 2UZ]; });
                [encoder useResources:part.resources.data() count:part.resources.size() usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
                [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                    indexCount:part.row.triangle_count * 3UZ
                                     indexType:MTLIndexTypeUInt32
                                   indexBuffer:part.indices
                             indexBufferOffset:part.row.first_triangle * 3UZ * sizeof(std::uint32_t)
                                 instanceCount:run.rows.count
                                    baseVertex:0
                                  baseInstance:run.rows.first];
            });
    };
    const auto bind = [&](const rhino_shading_lighting& lighting) {
        const Scene& seen = *drawn.now->scene;
        std::ranges::for_each(environment, [&](const Environment& held) { [encoder useResources:held.maps.data() count:held.maps.size() usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; });
        [encoder setVertexBuffer:seen.layout->part_rows offset:0U atIndex:0U];
        [encoder setVertexBuffer:seen.instance_rows offset:0U atIndex:1U];
        [encoder setVertexBuffer:drawn.rows offset:0U atIndex:2U];
        return all(bind_record(pass, drawn.now->camera, MTLRenderStageVertex | MTLRenderStageFragment, 3U), bind_record(pass, lighting, MTLRenderStageFragment, 0U));
    };
    const auto wanted = [&](const Run& run) {
        const auto& row = drawn.now->scene->layout->parts[run.part].row;
        return run.shown && (row.translucent != 0U) == translucent && drawn.shown.contains(row.slot);
    };
    return require(drawn.now != nullptr && std::ranges::any_of(drawn.runs, wanted), values::Rhino_error::missing)
        .and_then([&] { return lighting_of(pipeline, drawn.now->scene->layout->meters, environment); })
        .and_then(bind)
        .and_then([&] { return each(drawn.runs | std::views::filter(wanted), draw); });
}

// --- [CHANGES]

auto Shading::replace(std::vector<Surface> rows) -> std::expected<void, values::Rhino_error> {
    auto whole = rows | std::views::transform(&Surface::whole_object) | std::views::join | std::ranges::to<std::vector>();
    whole.push_back(ON_nil_uuid);
    return values::simple_array_of(whole).transform([&](const ON_SimpleArray<ON_UUID>& filter) {
        slots = rows | std::views::transform(&Surface::slot) | std::ranges::to<std::flat_set<std::uint32_t>>();
        surfaces = std::make_shared<const std::vector<Surface>>(std::move(rows));
        std::ranges::for_each(viewports | std::views::values, [this](Shown_viewport& held) { std::erase_if(held.shown, [this](const auto& entry) { return !slots.contains(entry.first); }); });
        SetObjectFilter(filter);
    });
}

auto Shading::open(const ON_UUID& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_snapshot>, values::Rhino_error> {
    const bool awaits = awaited && awaited->published != nullptr && awaited->published->viewport_id == viewport;
    const auto published = awaits ? awaited->published : find(viewports, viewport).transform(&Shown_viewport::published).value_or(nullptr);
    return require(published != nullptr && engine != nullptr && published->scene->layout->source.device == engine->device(), values::Rhino_error::missing).transform([&] {
        view = {
            .viewport = std::bit_cast<rhino_uuid>(viewport),
            .generation = published->generation,
            .metal_device = (__bridge void*)engine->device(),
            .pixel_width = static_cast<std::uint32_t>(published->size.cx),
            .pixel_height = static_cast<std::uint32_t>(published->size.cy)
        };
        auto snapshot = std::make_unique<rhino_shading_snapshot>();
        snapshot->engine = engine;
        snapshot->view = published;
        snapshot->shading = weak_from_this();
        return snapshot;
    });
}

auto Shading::show(const Shaded_view& view, std::span<Material> materials) -> std::expected<void, values::Rhino_error> {
    const bool awaits = awaited && awaited->published.get() == &view;
    const bool current = engine != nullptr && engine->device() == view.scene->layout->source.device;
    const auto destination = !current ? std::nullopt : awaits ? borrowed(&*awaited) : find(viewports, view.viewport_id);
    return present(destination, values::Rhino_error::missing).and_then([&](Shown_viewport& into) {
        const auto newer = [&](const Material& material) {
            return slots.contains(material.slot)
                   && find(into.shown, material.slot).transform([&view](const Material& shown) { return shown.visibility->view->generation <= view.generation; }).value_or(true);
        };
        std::ranges::for_each(materials | std::views::filter(newer), [&](Material& material) { into.shown.insert_or_assign(material.slot, std::move(material)); });
        return awaits ? all<values::Rhino_error>()
                      : viewport::viewport_in(document, std::bit_cast<rhino_uuid>(view.viewport_id))
                            .and_then([](const CRhinoViewport& shown) static { return present(shown.ParentView(), values::Rhino_error::missing); })
                            .transform([](CRhinoView& held) static { held.Redraw(); });
    });
}

auto Shading::redraw() const -> void {
    std::ignore = values::document_of(document).transform([](CRhinoDoc& shown) static { shown.Redraw(); });
}

// --- [REGISTRATION]

auto Shadings::add(std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    return all(values::require_callbacks(callbacks), values::document_of(document)).and_then([&] {
        return shadings_.add([&] {
            auto shading = std::make_shared<Shading>(document, flags, values::Registration{callbacks, closing_});
            shading->Enable(document);
            return require(shading->IsEnabled(), values::Rhino_error::declined).and_then([&shading] { return values::Live_registration::adopt(std::move(shading)); });
        });
    });
}

auto Shadings::apply(const rhino_shading_edit& edit, rhino_handle shading) const -> std::expected<void, values::Rhino_error> {
    const auto change = [&](const std::shared_ptr<Shading>& held, std::vector<Surface> surfaces, std::optional<Environment> environment) {
        return (edit.replaces_surfaces ? held->replace(std::move(surfaces)) : std::expected<void, values::Rhino_error>{}).transform([&] {
            const auto relight = [&] {
                held->environment = std::move(environment);
                held->redraw();
            };
            edit.replaces_environment ? relight() : held->redraw();
        });
    };
    return build_from(change,
        shadings_.copy(shading),
        values::elements_of(edit.surfaces, edit.replaces_surfaces ? edit.surface_count : 0UZ).and_then(Surface::of),
        decode_optional(borrowed(edit.replaces_environment ? edit.environment : nullptr), Environment::of));
}

auto Shadings::open(rhino_shading_view& view, rhino_handle shading, const rhino_uuid& viewport) const -> std::expected<std::unique_ptr<rhino_shading_snapshot>, values::Rhino_error> {
    return shadings_.copy(shading).and_then([&](const std::shared_ptr<Shading>& held) { return held->open(std::bit_cast<ON_UUID>(viewport), view); });
}

auto Shadings::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return shadings_.take(handle).transform(values::Live_registration::retire); }

}

// --- [INTERFACE]

auto rhino_shading_snapshot::visibility() -> std::expected<std::shared_ptr<const rhino::shading::Visibility>, rhino::values::Rhino_error> {
    const std::unique_lock held{gate};
    return drawn ? *drawn : drawn.emplace(rhino::shading::Visibility::of(*engine, view));
}

namespace rhino::shading {

extern "C" rhino_status rhino_shading_snapshot_read(rhino_shading_snapshot* snapshot, const rhino_shading_pixels* _Nullable pixels, rhino_rows areas) noexcept {
    return values::boundary(
        [=](rhino_shading_snapshot& held) {
            return held.visibility().and_then([&](const std::shared_ptr<const Visibility>& visibility) {
                return (pixels != nullptr ? visibility->read(*held.engine, *pixels) : std::expected<void, values::Rhino_error>{}).and_then([&] { return values::answer(areas, visibility->areas); });
            });
        },
        borrowed(snapshot));
}

extern "C" rhino_status rhino_shading_snapshot_show(rhino_shading_snapshot* snapshot, const rhino_shading_material* materials, size_t count) noexcept {
    return values::boundary(
        [=](rhino_shading_snapshot& held) {
            const auto decode = [](const std::shared_ptr<const Visibility>& visibility, std::span<const rhino_shading_material> rows) static {
                return traverse(rows, [&](const rhino_shading_material& row) { return Material::of(visibility, row); });
            };
            const auto show = [&](std::vector<Material> shown) {
                auto deliver = [weak = held.shading, view = held.view, rows = std::move(shown)](this auto&) {
                    const auto owner = weak.lock();
                    std::ignore = present(owner.get(), values::Rhino_error::missing).and_then([&](Shading& shading) { return shading.show(*view, rows); });
                };
                values::on_main_thread() ? deliver() : values::post(std::move(deliver));
            };
            return build_from(decode, held.visibility(), values::elements_of(materials, count)).and_then([&](std::vector<Material> decoded) {
                return each(decoded, [&](const Material& material) { return held.engine->prepare(held.view->format, material.channels); }).transform([&] { show(std::move(decoded)); });
            });
        },
        borrowed(snapshot));
}

extern "C" void rhino_shading_snapshot_close(rhino_shading_snapshot* _Nullable snapshot) noexcept {
    values::contain([snapshot] { const std::unique_ptr<rhino_shading_snapshot> owned{snapshot}; });
}

}
