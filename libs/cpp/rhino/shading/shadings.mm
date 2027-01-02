#include "shadings.hxx"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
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

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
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
#include "rhino/views.h"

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
constexpr auto usual_white = 100.0F;
constexpr auto thinnest_tube = 0.005;
constexpr std::chrono::milliseconds longest_wait{8};
constexpr Bound unseen{.left = std::numeric_limits<std::uint32_t>::max(), .top = std::numeric_limits<std::uint32_t>::max(), .right = 0U, .bottom = 0U, .pixels = 0U};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHTING]

struct Environment {
    std::array<id<MTLResource>, 2> maps;
    shading_light_environment row{};
    float white{};
    std::optional<Light> sun{};

    static auto of(const rhino_shading_environment& stated) -> std::expected<Environment, values::Rhino_error> {
        const auto radiance = (__bridge id<MTLTexture>)stated.radiance_texture;
        const auto filtered = (__bridge id<MTLTexture>)stated.filtered_texture;
        const auto handle = [](id<MTLTexture> texture) static { return shading_texture_picture{.handle = std::bit_cast<std::uint64_t>(texture.gpuResourceID)}; };
        const auto& [east, north, above] = stated.direction_to_sun;
        const auto sun_color = std::bit_cast<packed_float3>(stated.sun_on_white_rgb);
        const auto sunlight = Light{
            .position = {.x = east, .y = north, .z = above},
            .heading = {.x = -east, .y = -north, .z = -above},
            .edge = everywhere,
            .color = sun_color,
            .falloff = {.x = 1.0F, .y = 0.0F, .z = 0.0F},
            .shape = shading_light_shape_distant
        };
        return all(require(radiance != nil && filtered != nil, values::Rhino_error::invalid),
            require(radiance.device == filtered.device && radiance.textureType == MTLTextureType2D && filtered.textureType == MTLTextureType2D, values::Rhino_error::mismatched),
            require(filtered.mipmapLevelCount > 1U && stated.white_nits > 0.0F, values::Rhino_error::out_of_range))
            .transform([&] {
                return Environment{
                    .maps = {radiance, filtered},
                    .row =
                        {.radiance = handle(radiance),
                            .filtered = handle(filtered),
                            .turn = std::bit_cast<packed_quaternion>(stated.document_to_map_quaternion),
                            .gain = std::bit_cast<packed_float3>(stated.gain_rgb),
                            .reserved = 0U},
                    .white = stated.white_nits,
                    .sun = sun_color.x + sun_color.y + sun_color.z > 0.0F ? std::optional{sunlight} : std::nullopt
                };
            });
    }
};

}

// --- [ENGINE]

class Engine final : private viewport::Pass_pipelines {
public:
    using viewport::Pass_pipelines::bind;
    using viewport::Pass_pipelines::device;
    using viewport::Pass_pipelines::prepare;

    static auto open(id<MTLDevice> _Nonnull device, bool validation) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error> {
        return viewport::library_of(device).and_then([device, validation](id<MTLLibrary> library) {
            const auto opened =
                graphics::scheduling::required<id<MTL4CommandQueue>>([device newMTL4CommandQueue], nil, "the device opened no command queue")
                    .and_then([&](id<MTL4CommandQueue> commands) { return graphics::scheduling::Queue::open(commands, {.libraries = std::span{&library, 1UZ}, .validation = validation}); })
                    .transform_error(viewport::refusal_of);
            MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
            constexpr bool composited{true};
            [constants setConstantValue:&composited type:MTLDataTypeBool atIndex:composited_constant];
            return build_from([&](std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLFunction> vertex) { return std::shared_ptr<Engine>{new Engine{std::move(queue), library, vertex}}; },
                opened,
                viewport::function_of(library, @"rhino_shading_surface", constants));
        });
    }

    auto memory() const -> graphics::scheduling::Memory { return queue_->memory(); }

    auto run(std::span<const graphics::scheduling::Step> steps) const -> std::expected<void, values::Rhino_error> {
        return queue_->submit([&](graphics::scheduling::Schedule& schedule) { return schedule.run(steps); }, {.pace = scheduling_pace_frame}).transform_error(viewport::refusal_of);
    }

    auto stages(std::span<const rhino_shading_map> maps) -> std::expected<std::array<viewport::Stage, 2>, values::Rhino_error> {
        std::array<std::uint32_t, rhino_shading_most_maps> channels{};
        channels.fill(std::numeric_limits<std::uint32_t>::max());
        std::ranges::transform(maps, channels.begin(), [](const rhino_shading_map& row) static { return std::bit_cast<std::uint32_t>(row.texel_float_of_lane); });
        const auto specialized = [&] {
            MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
            [constants setConstantValues:channels.data() type:MTLDataTypeUInt4 withRange:NSMakeRange(channels_constant, channel_groups)];
            const auto stage = [&](bool clipped) {
                [constants setConstantValue:&clipped type:MTLDataTypeBool atIndex:clipped_constant];
                return viewport::function_of(library_, @"rhino_shading_composite", constants).transform([this](id<MTLFunction> function) {
                    return viewport::Stage{.vertex = vertex_, .fragment = function};
                });
            };
            return build_from([&](viewport::Stage full, viewport::Stage clipped) { return gate_.run([&] { return stages_.try_emplace(channels, std::array{full, clipped}).first->second; }); },
                stage(false),
                stage(true));
        };
        const auto cached = gate_.run([&] { return find(stages_, channels).transform([](const std::array<viewport::Stage, 2>& found) static { return found; }); });
        return present(cached, specialized);
    }

private:
    Engine(std::shared_ptr<graphics::scheduling::Queue> queue, id<MTLLibrary> _Nonnull library, id<MTLFunction> _Nonnull vertex)
        : Pass_pipelines{library.device}, queue_{std::move(queue)}, library_{library}, vertex_{vertex} {}

    std::shared_ptr<graphics::scheduling::Queue> queue_;
    id<MTLLibrary> _Nonnull library_;
    id<MTLFunction> _Nonnull vertex_;
    std::flat_map<std::array<std::uint32_t, rhino_shading_most_maps>, std::array<viewport::Stage, 2>> stages_{};
    values::Unfair_lock gate_{};
};

// --- [VISIBILITY]

struct Visibility {
    std::shared_ptr<const Shaded_view> view;
    id<MTLTexture> _Nonnull numbers;
    id<MTLTexture> _Nonnull depth;
    std::vector<rhino_shading_area> areas;

    static auto of(const Engine& engine, std::shared_ptr<const Shaded_view> view) -> std::expected<std::shared_ptr<const Visibility>, values::Rhino_error>;

    auto read(const Engine& engine, const rhino_shading_pixels& wanted) const -> std::expected<void, values::Rhino_error>;

    auto grid(const auto& request) const -> Grid {
        const auto half = NSUInteger{request.pixels_per_texel} / 2U;
        const bool covered = !view->rows.empty() && request.first_pixel_x + half < numbers.width && request.first_pixel_y + half < numbers.height;
        return {
            .x = request.first_pixel_x, .y = request.first_pixel_y, .spacing = request.pixels_per_texel, .instances = covered ? static_cast<std::uint32_t>(view->scene->layout->instances.size()) : 0U
        };
    }
};

// --- [MATERIALS]

namespace {

struct Material {
    Result result{};
    std::array<id<MTLTexture> _Nullable, 2UZ + rhino_shading_most_maps> textures{};
    std::array<viewport::Stage, 2> stages;
    std::shared_ptr<const Shaded_view> view;
    std::uint32_t slot{};

    static auto of(Engine& engine, const Visibility& visibility, const rhino_shading_material& stated) -> std::expected<Material, values::Rhino_error> {
        const auto device = visibility.numbers.device;
        const auto made = [&](const material_texel& texel, std::span<const rhino_shading_map> rows) {
            const auto maps = rows | std::views::transform([](const rhino_shading_map& row) static { return (__bridge id<MTLTexture>)row.texture; });
            const auto usable = [&](id<MTLTexture> map) {
                const id<MTLTexture> first = maps.front();
                return map != nil && map.device == device && map.textureType == MTLTextureType2D && (map.usage & MTLTextureUsageShaderRead) != 0U && viewport::filterable(device, map.pixelFormat)
                       && map.width == first.width && map.height == first.height;
            };
            const auto writes = [](const rhino_shading_map& row) static {
                return std::ranges::all_of(
                    row.texel_float_of_lane, [](std::uint8_t channel) static { return channel == rhino_shading_unused_lane || channel < sizeof(material_texel) / sizeof(float); });
            };
            return require(stated.pixels_per_texel > 0U && rows.size() <= std::size_t{rhino_shading_most_maps} && std::ranges::all_of(rows, writes), values::Rhino_error::out_of_range)
                .and_then([&] { return require(std::ranges::all_of(maps, usable), values::Rhino_error::mismatched); })
                .and_then([&] { return engine.stages(rows); })
                .transform([&](std::array<viewport::Stage, 2> stages) {
                    engine.prepare(visibility.view->format, stages);
                    Material material{
                        .result =
                            {.texel = texel,
                                .grid = visibility.grid(stated),
                                .unlit = static_cast<std::uint32_t>(stated.unlit),
                                .heights = {stated.least_height, stated.most_height},
                                .depth = stated.depth},
                        .textures = {visibility.numbers, visibility.depth},
                        .stages = std::move(stages),
                        .view = visibility.view,
                        .slot = stated.slot
                    };
                    std::ranges::copy(maps, std::span{material.textures}.last<rhino_shading_most_maps>().begin());
                    return material;
                });
        };
        return build_from(made, present(stated.mean_texel, values::Rhino_error::invalid), values::elements_of(stated.maps, stated.map_count));
    }
};

struct Run {
    std::uint32_t part;
    rhino_range rows;
    bool clipped;
    bool shown;
};

auto runs_of(const Layout& layout, std::span<const Visible> rows) {
    const auto alike = [&](const Visible& left, const Visible& right) {
        return layout.instances[left.instance].part == layout.instances[right.instance].part && (left.planes != 0U) == (right.planes != 0U) && (left.shown != 0U) == (right.shown != 0U);
    };
    return rows | std::views::chunk_by(alike) | std::views::transform([&layout, rows](const auto& run) {
        const Visible& head = run.front();
        return Run{
            .part = layout.instances[head.instance].part,
            .rows = {.first = static_cast<std::uint32_t>(std::ranges::distance(rows.begin(), run.begin())), .count = static_cast<std::uint32_t>(std::ranges::size(run))},
            .clipped = head.planes != 0U,
            .shown = head.shown != 0U
        };
    });
}

struct Shown_viewport {
    std::shared_ptr<const Shaded_view> published{};
    std::shared_ptr<const Shaded_view> now{};
    std::flat_map<std::uint32_t, Material> shown{};
    std::vector<Run> runs{};
    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> covered{};
    id<MTLBuffer> _Nullable rows{};
    std::optional<std::uint32_t> frame{};

    auto current(const CRhinoDisplayPipeline& pipeline, const Surfaces& surfaces) const -> bool {
        return frame == CRhinoDisplayPipeline::DrawFrameBufferSerialNumber() && now != nullptr && now->stereo_eye == pipeline.ActiveStereoProjection()
               && now->viewport_id == viewport::drawn_viewport_of(pipeline) && now->scene->layout->source.surfaces.get() == &surfaces;
    }

    auto number_of(std::uint32_t instance) const -> std::uint32_t {
        return find(shown, now->scene->part_of(instance).row.slot).transform([&](const Material& material) { return now->scene->number_in(*material.view->scene, instance); }).value_or(0U);
    }
};

}

// --- [CONDUIT]

struct Shading final : CRhinoDisplayConduit, values::Live_registration, std::enable_shared_from_this<Shading> {
    values::Registration<rhino_shading_callbacks> callbacks;
    std::uint32_t document;
    rhino_shading_flags flags;
    std::reference_wrapper<const events::Document_changes> changes;
    bool validation;
    std::shared_ptr<Engine> engine{};
    std::shared_ptr<const Surfaces> surfaces{std::make_shared<const Surfaces>()};
    std::optional<Environment> environment{};
    Mesh_cache meshes{};
    std::shared_ptr<const Layout> latest{};
    std::uint64_t formed{};
    std::map<ON_UUID, Shown_viewport, std::remove_cv_t<decltype(values::uuid_less)>> viewports{};
    std::optional<Shown_viewport> awaited{};
    std::uint64_t generation{};

    Shading(
        std::uint32_t shaded, rhino_shading_flags outputs, values::Registration<rhino_shading_callbacks> registration, std::reference_wrapper<const events::Document_changes> watched, bool validate)
        : CRhinoDisplayConduit{CSupportChannels::SC_PREDRAWOBJECTS | CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS | CSupportChannels::SC_OBJECTDISPLAYATTRS},
          callbacks{std::move(registration)},
          document{shaded},
          flags{outputs},
          changes{watched},
          validation{validate} {
        EnableConstantBinding(true);
    }

    ~Shading() override;

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool override {
        const values::Protected_region region;
        const auto keep = shared_from_this();
        values::contain([&] {
            return require(active() && !surfaces->rows.empty(), values::Rhino_error::declined).and_then([&] {
                return channel == CSupportChannels::SC_OBJECTDISPLAYATTRS ? hide(pipeline) : shade(pipeline, channel == CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS);
            });
        });
        return true;
    }

    auto replace(std::vector<Surface> rows) -> std::expected<void, values::Rhino_error> {
        auto whole = rows | std::views::transform(&Surface::whole_object) | std::views::join | std::ranges::to<std::vector>();
        whole.push_back(ON_nil_uuid);
        return values::simple_array_of(whole).transform([&](const ON_SimpleArray<ON_UUID>& filter) {
            surfaces = std::make_shared<const Surfaces>(std::move(rows));
            latest.reset();
            awaited.reset();
            std::ranges::for_each(viewports | std::views::values, [](Shown_viewport& held) static { held = {}; });
            SetObjectFilter(filter);
        });
    }

private:
    auto destination(this auto& self, const ON_UUID& viewport, bool output) { return output ? borrowed(self.awaited ? &*self.awaited : nullptr) : find(self.viewports, viewport); }

public:
    auto open(const ON_UUID& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_snapshot>, values::Rhino_error> {
        const bool awaits = awaited && awaited->published != nullptr && awaited->published->viewport_id == viewport;
        const auto published = destination(viewport, awaits).transform(&Shown_viewport::published).value_or(nullptr);
        return require(published != nullptr && published->scene->layout->source.surfaces == surfaces && uses(published->scene->layout->source.device), values::Rhino_error::missing).transform([&] {
            view = {
                .viewport = std::bit_cast<rhino_uuid>(viewport),
                .generation = published->generation,
                .metal_device = (__bridge void*)published->scene->layout->source.device,
                .pixel_width = static_cast<std::uint32_t>(published->size.cx),
                .pixel_height = static_cast<std::uint32_t>(published->size.cy)
            };
            return std::make_unique<rhino_shading_snapshot>(engine, published, weak_from_this());
        });
    }

    auto show(const Shaded_view& view, std::span<Material> materials) -> std::expected<void, values::Rhino_error> {
        const auto& source = view.scene->layout->source;
        const bool current = source.surfaces == surfaces && uses(source.device) && (!view.output || (awaited && awaited->published.get() == &view));
        const auto target = current ? destination(view.viewport_id, view.output) : std::nullopt;
        return present(target, values::Rhino_error::missing).and_then([&](Shown_viewport& into) {
            const auto newer = [&](const Material& material) {
                return surfaces->slots.contains(material.slot)
                       && find(into.shown, material.slot).transform([&view](const Material& shown) { return shown.view->generation <= view.generation; }).value_or(true);
            };
            std::ranges::for_each(materials | std::views::filter(newer), [&](Material& material) {
                into.shown.insert_or_assign(material.slot, std::move(material));
                into.rows = nil;
            });
            return view.output ? all<values::Rhino_error>()
                               : viewport::viewport_in(document, std::bit_cast<rhino_uuid>(view.viewport_id))
                                     .and_then([](const CRhinoViewport& shown) static { return present(shown.ParentView(), values::Rhino_error::missing); })
                                     .transform([](CRhinoView& held) static { held.Redraw(); });
        });
    }

    auto redraw() const -> void {
        std::ignore = values::open_document(document).transform([](CRhinoDoc& shown) static { shown.Redraw(); });
    }

private:
    auto uses(id<MTLDevice> device) const -> bool { return engine != nullptr && engine->device() == device; }

    auto hide(const CRhinoDisplayPipeline& pipeline) const -> std::expected<void, values::Rhino_error> {
        return build_from(
            [&](CDisplayPipelineAttributes& attributes, const CRhinoObject& object, const Shown_viewport& held) {
                attributes.m_bShadeSurface = attributes.m_bShadeSurface && !(held.current(pipeline, *surfaces) && held.rows != nil && held.covered.contains(object.ModelObjectId()));
            },
            present(m_pDisplayAttrs, values::Rhino_error::missing),
            present(m_pChannelAttrs, values::Rhino_error::missing).and_then([](const CChannelAttributes& held) static { return present(held.m_pObject, values::Rhino_error::missing); }),
            present(destination(viewport::drawn_viewport_of(pipeline), viewport::output_pass(pipeline)), values::Rhino_error::missing));
    }

    auto shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error> {
        const bool shaded = borrowed(pipeline.DisplayAttrs()).transform(&CDisplayPipelineAttributes::m_bShadeSurface).value_or(false) && pipeline.RealtimeDisplayMode() == nullptr;
        return require(shaded, values::Rhino_error::declined).and_then([&] {
            return viewport::draw_in_pass(pipeline, [&](const viewport::Pass& pass) {
                const auto frame = pass.frame.get().flags;
                const auto wanted = (frame & rhino_frame_flags_printing) != 0U ? rhino_shading_flags_prints : rhino_shading_flags_captures;
                const auto id = std::bit_cast<ON_UUID>(pass.metadata.get().viewport);
                const bool output = viewport::output_pass(pipeline);
                const auto begin = [&](rhino_shading_event_kind kind) { return translucent ? all<values::Rhino_error>() : update(pipeline, pass, output ? awaited.emplace() : viewports[id], kind); };
                const auto display = [&] {
                    awaited.reset();
                    return require(!output, values::Rhino_error::declined).and_then([&] { return begin(rhino_shading_event_kind_changed); });
                };
                return (output && magic_enum::enum_flags_test(flags, wanted) ? begin(rhino_shading_event_kind_show_before_return) : display())
                    .and_then([&] { return present(destination(id, output), values::Rhino_error::missing); })
                    .and_then([&](Shown_viewport& held) { return composite(pipeline, pass, held, translucent); });
            });
        });
    }

    auto update(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Shown_viewport& into, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error>;

    auto composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Shown_viewport& drawn, bool translucent) const -> std::expected<void, values::Rhino_error>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto bound(std::size_t slot, id<MTLBuffer> buffer) -> graphics::scheduling::Argument { return {.slot = slot, .value = graphics::scheduling::Range{.buffer = buffer}}; }

auto bound(std::size_t slot, const auto& value) -> graphics::scheduling::Argument { return {.slot = slot, .value = graphics::scheduling::bytes(value)}; }

auto scene_arguments(const Scene& scene, const auto&... extra) -> std::vector<graphics::scheduling::Argument> {
    std::vector<graphics::scheduling::Argument> arguments;
    arguments.reserve(2UZ + sizeof...(extra));
    arguments.push_back(bound(0UZ, scene.layout->part_rows));
    arguments.push_back(bound(1UZ, scene.instance_rows));
    (arguments.push_back(bound(arguments.size(), extra)), ...);
    return arguments;
}

auto linear_color(const ON_Color& color, double strength = 1.0) -> packed_float3 {
    const auto linear = [strength](double encoded) { return strength * double{shading_srgb_decoded(static_cast<float>(encoded))}; };
    return viewport::packed(ON_3dVector{linear(color.FractionRed()), linear(color.FractionGreen()), linear(color.FractionBlue())});
}

auto light_row(const ON_Light& light, const ON_Viewport& view, double meters) -> Light {
    const bool held_by_camera = light.CoordinateSystem() == ON::camera_cs;
    const auto turned = [&](const ON_3dVector& vector) { return held_by_camera ? vector.x * view.CameraX() + vector.y * view.CameraY() + vector.z * view.CameraZ() : vector; };
    const bool distant = light.IsDirectionalLight();
    const bool spot = light.IsSpotLight();
    const bool flat = light.IsRectangularLight();
    const bool extended = flat || light.IsLinearLight();
    const ON_3dVector along = extended ? light.Length() : ON_3dVector::ZeroVector;
    const ON_3dVector span = extended ? light.Width() : ON_3dVector::ZeroVector;
    const auto point = std::tuple{packed_float3{}, packed_float3{}, 0.0F, shading_light_shape_distant};
    const auto face = [&] {
        const ON_3dVector length = 0.5 * meters * along;
        const ON_3dVector width = 0.5 * meters * span;
        const auto tube = [&] {
            const auto beside = filled(ON_3dVector::XAxis, values::Rhino_error::invalid, [&length](ON_3dVector& upright) { return upright.PerpendicularTo(length); }).value_or(ON_3dVector::XAxis);
            return std::pair{length, std::max(width.Length(), thinnest_tube) * beside.UnitVector()};
        };
        const auto [across, up] = flat ? std::pair{width, ON_CrossProduct(width, length) * light.Direction() < 0.0 ? -length : length} : tube();
        const float area = static_cast<float>(4.0 * ON_CrossProduct(across, up).Length());
        return area > 0.0F ? std::tuple{viewport::packed(turned(across)), viewport::packed(turned(up)), area, flat ? shading_light_shape_rectangle : shading_light_shape_tube} : point;
    };
    const auto [across, up, area, shape] = extended ? face() : point;
    const ON_3dVector heading = turned(light.Direction()).UnitVector();
    const ON_3dVector middle = 0.5 * (along + (flat ? span : ON_3dVector::ZeroVector));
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
        .area = area,
        .across = across,
        .shape = shape,
        .up = up,
        .reserved = 0U
    };
}

auto lighting_of(const CRhinoDisplayPipeline& pipeline, double meters, std::optional<const Environment&> environment) -> std::expected<Lighting, values::Rhino_error> {
    const auto build = [&](const CRhinoDisplayEngine& engine, const CDisplayPipelineAttributes& attributes) {
        const auto indices = std::views::indices(engine.LightCount());
        const auto enabled = std::views::transform([&engine](int index) { return borrowed(engine.GetLight(index)); }) | std::views::join | std::views::filter(&ON_Light::IsEnabled);
        const auto surrounds = [](const ON_Light& light) static { return light.Style() == ON::ambient_light; };
        const auto stated = attributes.m_eLightingScheme == LS_NONE ? packed_float3{.x = 1.0F, .y = 1.0F, .z = 1.0F} : linear_color(ON_Color{attributes.m_AmbientColor});
        const auto ambient = std::ranges::fold_left(indices | enabled | std::views::filter(surrounds), stated, [](packed_float3 sum, const ON_Light& light) static {
            const auto color = linear_color(light.Ambient(), light.Intensity());
            return packed_float3{.x = sum.x + color.x, .y = sum.y + color.y, .z = sum.z + color.z};
        });
        const auto sun = environment.and_then(&Environment::sun);
        const auto lamps = enabled
                           | std::views::filter(std::not_fn(surrounds))
                           | std::views::take(std::size_t{most_lights} - std::ranges::size(sun))
                           | std::views::transform([&](const ON_Light& light) { return light_row(light, pipeline.VP(), meters); });
        const auto distant = shading_light_facing(shading_light_shape_distant, {}, 0.0F, {});
        const float gain = 1.0F / (distant.across.x * distant.across.x);
        Lighting lighting{
            .distant = {.shape = distant.shape, .angular_radius = distant.angular_radius, .radiance = {.x = gain, .y = gain, .z = gain}},
            .environment = environment.transform(&Environment::row).value_or(shading_light_environment{}),
            .ambient = ambient,
            .white = environment.transform(&Environment::white).value_or(usual_white),
            .encoded = engine.LinearWorkflow().PostProcessFrameBufferOn() ? 0U : 1U,
            .lights = {}
        };
        const auto* const end = std::ranges::copy(std::views::concat(indices | lamps, sun), lighting.lights.begin()).out;
        lighting.light_count = static_cast<std::uint32_t>(end - lighting.lights.begin());
        return lighting;
    };
    return build_from(build, present(pipeline.Engine(), values::Rhino_error::unsupported), present(pipeline.DisplayAttrs(), values::Rhino_error::unsupported));
}

auto motions_of(const CRhinoDisplayPipeline& pipeline) -> ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> {
    ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions;
    std::ranges::for_each(std::views::indices(pipeline.GetObjectCount()), [&](int index) {
        std::ranges::for_each(borrowed(pipeline.GetObjectTransform(index)),
            [&](const ON_Xform& motion) { std::ranges::for_each(borrowed(pipeline.GetObject(index)), [&](const CRhinoObject& object) { motions.insert_or_assign(object.ModelObjectId(), motion); }); });
    });
    return motions;
}

}

// --- [VISIBILITY]

auto Visibility::of(const Engine& engine, std::shared_ptr<const Shaded_view> view) -> std::expected<std::shared_ptr<const Visibility>, values::Rhino_error> {
    const Layout& layout = *view->scene->layout;
    const bool empty = view->rows.empty();
    const auto extent = empty ? MTLSizeMake(1U, 1U, 1U) : MTLSizeMake(static_cast<NSUInteger>(view->size.cx), static_cast<NSUInteger>(view->size.cy), 1U);
    graphics::scheduling::Storing storing{.memory = engine.memory()};
    const auto target = [&](MTLPixelFormat format) { return storing.image({.format = format, .extent = extent, .usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead}); };
    const auto numbers = target(MTLPixelFormatRG32Uint);
    const auto depth = target(MTLPixelFormatDepth32Float);
    const auto rows = storing.copy(view->rows);
    const auto camera = view->lens;
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> bounds = storing.copy(std::vector(layout.statuses.size(), unseen));
    const auto drawn = [&](const auto& entry) {
        const auto& [index, run] = entry;
        const Layout::Piece& part = layout.parts[run.part];
        return graphics::scheduling::Draw{
            .pass =
                {.kernel =
                        {.name = "rhino_shading_visibility",
                            .constants =
                                {{.index = clipped_constant, .value = run.clipped ? 1U : 0U, .type = scheduling_constant_type_bool},
                                    {.index = composited_constant, .value = 0U, .type = scheduling_constant_type_bool}},
                            .raster =
                                graphics::scheduling::Raster{
                                    .vertex = "rhino_shading_surface", .targets = {{.format = MTLPixelFormatRG32Uint}}, .comparison = scheduling_comparison_less, .deepens = true
                                }},
                    .grid = MTLSizeMake(part.row.triangle_count * 3UZ, run.rows.count, 1U),
                    .origin = MTLSizeMake(0U, run.rows.first, 0U),
                    .arguments = {bound(3U, camera)},
                    .reached = index == 0 ? layout.resources | std::ranges::to<std::vector<id<MTLAllocation>>>() : std::vector<id<MTLAllocation>>{}},
            .stages = {graphics::scheduling::Stage_arguments{.arguments = scene_arguments(*view->scene, rows, camera)}}
        };
    };
    const auto found = [&] {
        const std::array<graphics::scheduling::Step, 2> steps{
            graphics::scheduling::Drawing{
                .colors = {{.texture = numbers, .cleared = true}},
                .depth = graphics::scheduling::Target{.texture = depth, .cleared = true, .clear = {1.0F, 0.0F, 0.0F, 0.0F}},
                .draws = std::views::enumerate(runs_of(layout, view->rows)) | std::views::transform(drawn) | std::ranges::to<std::vector>()
            },
            graphics::scheduling::Pass{.kernel = {.name = "rhino_shading_bounds"}, .grid = extent, .textures = {numbers}, .arguments = scene_arguments(*view->scene, bounds)}
        };
        return engine.run(steps);
    };
    const auto area = [](std::uint32_t number, rhino_status status, const Bound& seen) static {
        const auto [left, top, right, bottom, pixels] = seen.pixels > 0U ? seen : Bound{};
        return rhino_shading_area{.slot = number, .first_pixel_x = left, .first_pixel_y = top, .pixel_width = right - left, .pixel_height = bottom - top, .visible_pixels = pixels, .status = status};
    };
    return std::move(storing.outcome).transform_error(viewport::refusal_of).and_then([&] { return empty ? all<values::Rhino_error>() : found(); }).transform([&] {
        const auto seen = borrowed(static_cast<const Bound*>(bounds.contents), layout.statuses.size());
        auto covered = std::views::zip_transform(area, layout.source.surfaces->slots, layout.statuses, seen) | std::ranges::to<std::vector>();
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
               || (output.device == numbers.device && output.textureType == MTLTextureType2D && output.pixelFormat == format && (output.usage & MTLTextureUsageShaderWrite) != 0U
                   && output.width == first.width && output.height == first.height);
    });
    return all(require(first != nil, values::Rhino_error::invalid), require(wanted.pixels_per_texel > 0U, values::Rhino_error::out_of_range), require(fits, values::Rhino_error::mismatched))
        .and_then([&] {
            const auto& resources = view->scene->layout->resources;
            const graphics::scheduling::Step pass{graphics::scheduling::Pass{
                .kernel = {.name = "rhino_shading_read"},
                .grid = MTLSizeMake(first.width, first.height, 1U),
                .textures = {numbers, outputs[0], outputs[1], outputs[2], outputs[3]},
                .arguments = scene_arguments(*view->scene, view->camera.projection, grid(wanted)),
                .reached = view->rows.empty() ? std::vector<id<MTLAllocation>>{} : resources | std::ranges::to<std::vector<id<MTLAllocation>>>()
            }};
            return engine.run(std::span{&pass, 1UZ});
        });
}

// --- [CONDUIT]

Shading::~Shading() {
    values::contain([this] {
        Disable();
        redraw();
    });
}

auto Shading::update(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Shown_viewport& into, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error> {
    const auto device = pass.encoder.device;
    const auto prior = std::exchange(into.frame, std::nullopt);
    into.covered.clear();
    const auto opened = [&] {
        const auto keep = [&](std::shared_ptr<Engine> made) {
            engine = std::move(made);
            std::ranges::for_each(viewports | std::views::values, [](Shown_viewport& held) static {
                held.shown.clear();
                held.rows = nil;
            });
        };
        return uses(device) ? all<values::Rhino_error>() : Engine::open(device, validation).transform(keep);
    };
    const auto laid = [&](const CRhinoDoc& shown) -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error> {
        const bool waits = kind == rhino_shading_event_kind_show_before_return;
        Layout::Source source{
            .surfaces = surfaces,
            .projection = pass.projection().value_or(ON_Xform::Unset),
            .changes = changes.get().shapes.load(std::memory_order_relaxed),
            .formed = formed,
            .mode = borrowed(pipeline.DisplayAttrs()).transform(&CDisplayPipelineAttributes::Id).value_or(ON_nil_uuid),
            .device = device
        };
        const auto serves = [&](const std::shared_ptr<const Layout>& held) { return held != nullptr && (held->whole ? !held->retry : !waits) && held->serves(source); };
        const auto reused = serves(latest) ? std::optional{latest} : find(viewports | std::views::values, [&](const Shown_viewport& held) {
            return held.now != nullptr && serves(held.now->scene->layout);
        }).transform([](const Shown_viewport& held) static { return held.now->scene->layout; });
        const auto await = [&](const std::shared_ptr<const Layout>& made) {
            const auto resume = [weak = weak_from_this()] {
                const auto owner = weak.lock();
                std::ranges::for_each(borrowed(owner.get()), [](Shading& held) static {
                    ++held.formed;
                    held.redraw();
                });
            };
            const auto unfinished = [&] { return made->whole ? std::nullopt : std::optional{resume}; };
            std::ranges::for_each(unfinished(), [this](const auto& next) { meshes.afterwards(next); });
            latest = made;
            return made;
        };
        const auto made = [&] {
            return Layout::of(shown, pipeline, engine->memory(), std::move(source), meshes, waits ? std::nullopt : std::optional<std::chrono::nanoseconds>{longest_wait}).transform(await);
        };
        return present(reused, made).transform([&](const std::shared_ptr<const Layout>& next) {
            const auto prior_layout = into.now != nullptr ? into.now->scene->layout : nullptr;
            const bool retrying = prior_layout && prior_layout->whole && prior_layout->retry && prior_layout->serves(next->source);
            const bool unchanged = retrying && (!next->whole || (next->retry && next->statuses == prior_layout->statuses && next->numbers == prior_layout->numbers));
            return unchanged ? prior_layout : next;
        });
    };
    const auto placed = [&](std::shared_ptr<const Layout> layout) {
        auto motions = motions_of(pipeline);
        const bool same = into.now != nullptr && into.now->scene->layout == layout && into.now->scene->motions == motions;
        return same ? std::expected<std::shared_ptr<const Scene>, values::Rhino_error>{into.now->scene} : Scene::of(engine->memory(), std::move(layout), std::move(motions));
    };
    const auto publish = [&](const std::shared_ptr<const Shaded_view>& view) {
        const auto drawn = view->viewport_id;
        const auto notify = [&](const ON_UUID& id, std::uint64_t serial, rhino_shading_event_kind news) {
            callbacks.notify(rhino_shading_event{.viewport = std::bit_cast<rhino_uuid>(id), .generation = serial, .kind = news, .reserved = 0U});
        };
        const auto closes = [&](const auto& entry) { return entry.first != drawn && !viewport::viewport_in(document, std::bit_cast<rhino_uuid>(entry.first)); };
        const auto closed = [](const auto& entry) static {
            const auto& last = entry.second.published;
            return std::pair{entry.first, last ? last->generation : 0U};
        };
        into.published = view;
        notify(drawn, view->generation, kind);
        std::ranges::replace(std::ranges::ref_view{awaited} | std::views::transform(&Shown_viewport::published), view, nullptr);
        std::ranges::for_each(viewports | std::views::filter(closes) | std::views::transform(closed) | std::ranges::to<std::vector>(), [&](const auto& entry) {
            viewports.erase(entry.first);
            notify(entry.first, entry.second, rhino_shading_event_kind_closed);
        });
    };
    const auto seen = [&](Shaded_view view) {
        const auto frame = pass.frame.get().serial;
        const bool known = into.published != nullptr && (into.published->shows_same(view) || (prior == frame && into.published->stereo_eye != view.stereo_eye));
        const auto fresh = [&] {
            return view.prepare(engine->memory(), pipeline.VP().CameraLocation()).transform([&] {
                view.output = kind == rhino_shading_event_kind_show_before_return;
                view.generation = known ? into.published->generation : ++generation;
                into.now = std::make_shared<const Shaded_view>(std::move(view));
                into.rows = nil;
            });
        };
        const auto ready = known && into.now != nullptr && into.now->shows_same(view) ? all<values::Rhino_error>() : fresh();
        return ready.transform([&] {
            into.frame = frame;
            return known ? std::nullopt : std::optional{into.now};
        });
    };
    return opened()
        .and_then([&] { return present(pipeline.GeometrySource(), values::Rhino_error::missing); })
        .and_then(laid)
        .and_then(placed)
        .and_then([&](std::shared_ptr<const Scene> scene) { return Shaded_view::of(pipeline, pass, std::move(scene), borrowed(into.now.get())); })
        .and_then(seen)
        .transform([&](const auto& news) { std::ranges::for_each(news, publish); });
}

auto Shading::composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Shown_viewport& drawn, bool translucent) const -> std::expected<void, values::Rhino_error> {
    const auto encoder = pass.encoder;
    const auto room = borrowed(environment && environment->maps.front().device == encoder.device ? &*environment : nullptr);
    const auto rebuild = [&] {
        graphics::scheduling::Storing storing{.memory = engine->memory()};
        const auto buffer = storing.room<Visible>(drawn.now->rows.size(), MTLResourceStorageModeShared);
        return std::move(storing.outcome).transform_error(viewport::refusal_of).transform([&] {
            const auto rows = borrowed(static_cast<Visible*>(buffer.contents), drawn.now->rows.size());
            std::ranges::transform(drawn.now->rows, rows.begin(), [&](Visible row) {
                row.shown = drawn.number_of(row.instance);
                return row;
            });
            drawn.runs.assign_range(runs_of(*drawn.now->scene->layout, rows));
            drawn.rows = buffer;
        });
    };
    const auto wanted = [&](const Run& run) {
        const auto& row = drawn.now->scene->layout->parts[run.part].row;
        return run.shown && (!translucent || row.translucent != 0U) && drawn.shown.contains(row.slot);
    };
    auto runs = drawn.runs | std::views::filter(wanted);
    const auto draw = [&](const std::vector<Layout::Piece>& parts) {
        const auto submit = [&](const Run& run) {
            const Layout::Piece& part = parts[run.part];
            const float lift = part.row.whole != 0U ? 0.0F : -1.0F;
            [encoder setDepthBias:2.0F * lift slopeScale:lift clamp:0.0F];
            [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                indexCount:part.row.triangle_count * 3UZ
                                 indexType:MTLIndexTypeUInt32
                               indexBuffer:part.indices
                         indexBufferOffset:part.row.first_triangle * 3UZ * sizeof(std::uint32_t)
                             instanceCount:run.rows.count
                                baseVertex:0
                              baseInstance:run.rows.first];
        };
        const auto cover = [&](const Run& run) {
            const auto whole = [&](const Visible& row) { return surfaces->rows[drawn.now->scene->layout->instances[row.instance].surface].whole_object(); };
            const auto submitted = std::span{drawn.now->rows}.subspan(run.rows.first, run.rows.count);
            std::ranges::for_each(submitted | std::views::transform(whole) | std::views::join, [&](const ON_UUID& id) { drawn.covered.emplace(id); });
        };
        const auto batch = [&](auto slot_runs) {
            const Material& material = drawn.shown.find(parts[slot_runs.front().part].row.slot)->second;
            const Shaded_view& then = *material.view;
            return all(pass.bind(then.camera.projection, MTLRenderStageVertex, 5U), pass.bind(material.result, MTLRenderStageFragment, 1U)).and_then([&] {
                [encoder setVertexBuffer:then.scene->instance_rows offset:0U atIndex:4U];
                [encoder setFragmentTextures:material.textures.data() withRange:NSMakeRange(0U, material.textures.size())];
                const auto same = [](const Run& left, const Run& right) static { return left.clipped == right.clipped; };
                return each(slot_runs | std::views::chunk_by(same), [&](auto group) {
                    return engine->bind(pass, material.stages[static_cast<std::size_t>(group.front().clipped)], {.shown = viewport::Depth_test::Shown::before, .written = !translucent}).transform([&] {
                        std::ranges::for_each(group, submit);
                    });
                });
            });
        };
        const auto level = boost::scope::make_scope_exit([encoder] noexcept { [encoder setDepthBias:0.0F slopeScale:0.0F clamp:0.0F]; });
        const auto passed = [&](const Run& run) { return (parts[run.part].row.translucent != 0U) == translucent; };
        const auto slot = [&](const Run& left, const Run& right) { return parts[left.part].row.slot == parts[right.part].row.slot; };
        return each(runs | std::views::filter(passed) | std::views::chunk_by(slot), batch).transform([&] {
            std::ranges::for_each(runs | std::views::filter([&](const Run& run) { return !translucent && parts[run.part].row.whole != 0U; }), cover);
        });
    };
    const auto bind = [&](const Lighting& lighting) {
        const Scene& seen = *drawn.now->scene;
        const std::array<id<MTLBuffer> _Nullable, 4> buffers{seen.layout->part_rows, seen.instance_rows, drawn.rows, drawn.now->lens};
        static constexpr std::array<NSUInteger, std::tuple_size_v<decltype(buffers)>> offsets{};
        [encoder useResources:seen.layout->resources.data() count:seen.layout->resources.size() usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        std::ranges::for_each(room, [&](const Environment& held) { [encoder useResources:held.maps.data() count:held.maps.size() usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; });
        [encoder setVertexBuffers:buffers.data() offsets:offsets.data() withRange:NSMakeRange(0U, buffers.size())];
        [encoder setFragmentBuffer:drawn.now->lens offset:0U atIndex:3U];
        return pass.bind(lighting, MTLRenderStageFragment, 0U);
    };
    const auto encode = [&] {
        const auto frame = std::exchange(drawn.frame, std::nullopt);
        const Layout& layout = *drawn.now->scene->layout;
        return lighting_of(pipeline, layout.meters, room).and_then(bind).and_then([&] { return draw(layout.parts); }).transform([&] { drawn.frame = frame; });
    };
    return require(drawn.current(pipeline, *surfaces) && uses(encoder.device) && (!translucent || drawn.rows != nil), values::Rhino_error::missing)
        .and_then([&] { return drawn.rows == nil ? rebuild() : all<values::Rhino_error>(); })
        .and_then([&] { return require(!runs.empty(), values::Rhino_error::missing); })
        .and_then(encode);
}

// --- [REGISTRATION]

auto Shadings::add(std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks, bool validation) -> std::expected<rhino_handle, values::Rhino_error> {
    return all(values::require_callbacks(callbacks), values::flag_set_of(flags), values::open_document(document))
        .and_then(events::watch_documents)
        .and_then([&](std::reference_wrapper<const events::Document_changes> watched) {
            return shadings_.add([&] {
                auto shading = std::make_shared<Shading>(document, flags, values::Registration{callbacks, closing_}, watched, validation);
                shading->Enable(document);
                return require(shading->IsEnabled(), values::Rhino_error::declined).and_then([&shading] { return values::Live_registration::adopt(std::move(shading)); });
            });
        });
}

auto Shadings::apply(const rhino_shading_edit& edit, rhino_handle shading) const -> std::expected<void, values::Rhino_error> {
    const auto change = [](const std::shared_ptr<Shading>& held, std::optional<std::vector<Surface>> surfaces, std::optional<std::optional<Environment>> environment) static {
        return each(std::move(surfaces), [&](auto& rows) { return held->replace(std::move(rows)); }).transform([&] {
            std::ranges::for_each(environment, [&](auto& next) { held->environment.swap(next); });
            held->redraw();
        });
    };
    auto surfaces = decode_optional(
        borrowed(edit.replaces_surfaces ? &edit : nullptr), [](const rhino_shading_edit& next) static { return values::elements_of(next.surfaces, next.surface_count).and_then(Surface::of); });
    auto environment = decode_optional(
        borrowed(edit.replaces_environment ? &edit.environment : nullptr), [](const rhino_shading_environment* _Nullable next) static { return decode_optional(borrowed(next), Environment::of); });
    return build_from(change, shadings_.copy(shading), std::move(surfaces), std::move(environment));
}

auto Shadings::open(rhino_shading_view& view, rhino_handle shading, const rhino_uuid& viewport) const -> std::expected<std::unique_ptr<rhino_shading_snapshot>, values::Rhino_error> {
    return shadings_.copy(shading).and_then([&](const std::shared_ptr<Shading>& held) { return held->open(std::bit_cast<ON_UUID>(viewport), view); });
}

auto Shadings::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return shadings_.take(handle).transform(values::Live_registration::retire); }

}

// --- [SNAPSHOTS]

auto rhino_shading_snapshot::visibility() -> decltype(drawn) {
    std::call_once(once, [this] { drawn = rhino::shading::Visibility::of(*engine, view); });
    return drawn;
}

namespace rhino::shading {

extern "C" rhino_status rhino_shading_snapshot_read(rhino_shading_snapshot* snapshot, const rhino_shading_pixels* _Nullable pixels, rhino_rows areas) noexcept {
    return values::boundary(
        [=](rhino_shading_snapshot& held) {
            return held.visibility().and_then([&](const std::shared_ptr<const Visibility>& visibility) {
                return (pixels != nullptr ? visibility->read(*held.engine, *pixels) : all<values::Rhino_error>()).and_then([&] { return values::answer(areas, visibility->areas); });
            });
        },
        borrowed(snapshot));
}

extern "C" rhino_status rhino_shading_snapshot_show(rhino_shading_snapshot* snapshot, const rhino_shading_material* materials, size_t count) noexcept {
    return values::boundary(
        [=](rhino_shading_snapshot& held) {
            const auto decode = [&](const std::shared_ptr<const Visibility>& visibility, std::span<const rhino_shading_material> rows) {
                return traverse(rows, [&](const rhino_shading_material& row) { return Material::of(*held.engine, *visibility, row); });
            };
            const auto show = [&](std::vector<Material> shown) {
                auto deliver = [weak = held.shading, view = held.view, rows = std::move(shown)](this auto&) {
                    const auto owner = weak.lock();
                    return present(owner.get(), values::Rhino_error::missing).and_then([&](Shading& shading) { return shading.show(*view, rows); });
                };
                return values::on_main_thread() ? deliver() : build_from<values::Rhino_error>([&] { values::post(std::move(deliver)); });
            };
            return build_from(decode, held.visibility(), values::elements_of(materials, count)).and_then(show);
        },
        borrowed(snapshot));
}

extern "C" void rhino_shading_snapshot_close(rhino_shading_snapshot* _Nullable snapshot) noexcept {
    values::contain([snapshot] { const std::unique_ptr<rhino_shading_snapshot> owned{snapshot}; });
}

}
