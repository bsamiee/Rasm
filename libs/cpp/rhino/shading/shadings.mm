#include "shadings.hpp"

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/light/sources.h"
#include "leases.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/registrations.hpp"
#include "rhino/threads.hpp"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/viewport/views.hpp"
#include "scenes.hpp"
#include "surfaces.h"
#include "surfaces.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto sun_radius = 0.00465F;
constexpr auto usual_white = 100.0F;
constexpr auto everywhere = -2.0F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIGHT]

auto linear_color(const ON_Color& color, double strength = 1.0) -> packed_float3 {
    const auto linear = [strength](double encoded) { return strength * (encoded > 0.04045 ? std::pow((encoded + 0.055) / 1.055, 2.4) : encoded / 12.92); };
    return packed(ON_3dVector{linear(color.FractionRed()), linear(color.FractionGreen()), linear(color.FractionBlue())});
}

auto light_row(const ON_Light& light, const ON_Viewport& view, double meters) -> rhino_shading_light {
    const bool held_by_camera = light.CoordinateSystem() == ON::camera_cs;
    const auto turned = [&](const ON_3dVector& vector) { return held_by_camera ? vector.x * view.CameraX() + vector.y * view.CameraY() + vector.z * view.CameraZ() : vector; };
    const auto style = light.Style();
    const bool distant = style == ON::world_directional_light || style == ON::camera_directional_light;
    const bool spot = style == ON::world_spot_light || style == ON::camera_spot_light;
    const bool flat = light.IsRectangularLight();
    const ON_3dVector heading = turned(light.Direction()).UnitVector();
    const ON_3dVector middle = 0.5 * ((light.IsLinearLight() || flat ? light.Length() : ON_3dVector::ZeroVector) + (flat ? light.Width() : ON_3dVector::ZeroVector));
    const ON_3dVector stood = turned(light.Location() - ON_3dPoint::Origin + middle);
    const ON_3dVector away = held_by_camera ? stood : stood - (view.CameraLocation() - ON_3dPoint::Origin);
    const ON_3dVector falloff = light.Attenuation();
    const bool fades = falloff.x + falloff.y + falloff.z > 0.0;
    return {
        .position = packed(distant ? -heading : meters * away),
        .placed = distant ? 0.0F : 1.0F,
        .heading = packed(heading),
        .edge = spot   ? static_cast<float>(std::cos(light.SpotAngleRadians()))
                : flat ? 0.0F
                       : everywhere,
        .color = linear_color(light.Diffuse(), light.Intensity()),
        .focus = spot   ? static_cast<float>(light.SpotExponent())
                 : flat ? 1.0F
                        : 0.0F,
        .falloff = packed(fades ? ON_3dVector{falloff.x, falloff.y / meters, falloff.z / (meters * meters)} : ON_3dVector::XAxis),
        .reserved = 0.0F
    };
}

auto lighting_of(const CRhinoDisplayPipeline& pipeline, double meters, const std::optional<Surroundings>& surroundings) -> std::expected<rhino_shading_lighting, values::Rhino_error> {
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
        const auto rows = lights | std::views::filter(std::not_fn(surrounds)) | std::views::take(std::size_t{rhino_shading_most_lights}) | std::views::transform([&](const ON_Light& light) {
            return light_row(light, pipeline.VP(), meters);
        }) | std::ranges::to<std::vector>();
        const auto handle = [](id<MTLTexture> texture) static { return metal_filtered_texture{.handle = std::bit_cast<std::uint64_t>(texture.gpuResourceID)}; };
        const auto around = surroundings.transform([&](const Surroundings& held) {
            const auto& [x, y, z, w] = held.stated.document_to_map_quaternion;
            const auto& [red, green, blue] = held.stated.gain_rgb;
            return metal_environment{.radiance = handle(held.radiance), .filtered = handle(held.filtered), .turn = {x, y, z, w}, .gain = {.x = red, .y = green, .z = blue}, .reserved = 0U};
        });
        const auto sine = std::sin(sun_radius);
        const auto even = 1.0F / (sine * sine);
        metal_light distant{};
        distant.shape = metal_light_shape_distant;
        distant.angular_radius = sun_radius;
        distant.radiance = {.x = even, .y = even, .z = even};
        rhino_shading_lighting lighting{
            .distant = distant,
            .environment = around.value_or(metal_environment{}),
            .ambient = ambient,
            .white = surroundings.transform([](const Surroundings& held) static { return held.stated.white_nits; }).value_or(usual_white),
            .light_count = static_cast<std::uint32_t>(rows.size()),
            .encoded = engine.LinearWorkflow().PostProcessFrameBufferOn() ? 0U : 1U,
            .lights = {}
        };
        std::ranges::copy(rows, std::begin(lighting.lights));
        return lighting;
    };
    return values::build_from(build, values::present(pipeline.Engine(), values::Rhino_error::unsupported), values::present(pipeline.DisplayAttrs(), values::Rhino_error::unsupported));
}

// --- [FRAMES]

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

auto Viewport::number_of(std::uint32_t instance) const -> std::uint32_t {
    const Scene& scene = *now->scene;
    const auto finish = shown.find(scene.part_of(instance).row.slot);
    return finish != shown.end() ? scene.number_in(*finish->second.visibility->view->scene, instance) : 0U;
}

// --- [CONDUIT]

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
        return values::require(active() && !surfaces->empty(), values::Rhino_error::declined).and_then([&] {
            return channel == CSupportChannels::SC_OBJECTDISPLAYATTRS ? hide(pipeline) : shade(pipeline, channel == CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS);
        });
    });
    return true;
}

auto Shading::hide(const CRhinoDisplayPipeline& pipeline) const -> std::expected<void, values::Rhino_error> {
    const auto found = viewports.find(viewport::drawn_viewport_of(pipeline));
    const auto drawn = [&](const Viewport& held, const CRhinoObject& object) {
        const auto& objects = held.now->scene->objects;
        const auto instance = objects.find(object.ModelObjectId());
        return held.now->scene->source.surfaces == surfaces && instance != objects.end() && held.number_of(instance->second) != 0U;
    };
    return values::build_from(
        [&](CDisplayPipelineAttributes& attributes, const CRhinoObject& object, const Viewport& held) {
            attributes.m_bShadeSurface = attributes.m_bShadeSurface && !(held.now != nullptr && drawn(held, object));
        },
        values::present(m_pDisplayAttrs, values::Rhino_error::missing),
        values::present(m_pChannelAttrs, values::Rhino_error::missing).and_then([](const CChannelAttributes& held) static { return values::present(held.m_pObject, values::Rhino_error::missing); }),
        values::present(awaited                    ? &*awaited
                        : found != viewports.end() ? &found->second
                                                   : nullptr,
            values::Rhino_error::missing));
}

auto Shading::shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error> {
    const bool shaded = borrowed(pipeline.DisplayAttrs()).transform(&CDisplayPipelineAttributes::m_bShadeSurface).value_or(false) && pipeline.RealtimeDisplayMode() == nullptr;
    return values::require(shaded, values::Rhino_error::declined).and_then([&] {
        return viewport::draw_in_pass(pipeline, [&](const viewport::Pass& pass) {
            const auto frame = pass.frame.get().flags;
            const auto wanted = (frame & rhino_frame_flags_printing) != 0U ? rhino_shading_flags_prints : rhino_shading_flags_captures;
            const bool live = (frame & (rhino_frame_flags_printing | rhino_frame_flags_view_capture | rhino_frame_flags_requires_complete_draw)) == 0U;
            const auto draw = [&](Viewport& into, rhino_shading_event_kind kind) {
                return (translucent ? std::expected<void, values::Rhino_error>{} : look(pipeline, pass, into, kind)).and_then([&] { return composite(pipeline, pass, into, translucent); });
            };
            const auto in_view = [&] {
                awaited.reset();
                return draw(viewports[std::bit_cast<ON_UUID>(pass.metadata.get().viewport)], rhino_shading_event_kind_changed);
            };
            const auto in_output = [&] {
                return values::present(!translucent ? &awaited.emplace()
                                       : awaited    ? &*awaited
                                                    : nullptr,
                    values::Rhino_error::missing)
                    .and_then([&](Viewport& into) { return draw(into, rhino_shading_event_kind_finish_before_return); });
            };
            return values::require(live || magic_enum::enum_flags_test(flags, wanted), values::Rhino_error::declined).and_then([&] { return live ? in_view() : in_output(); });
        });
    });
}

auto Shading::look(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, Viewport& into, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error> {
    const auto device = pass.encoder.device;
    const auto opened = [&] {
        const auto keep = [&](std::shared_ptr<Engine> made) {
            engine = std::move(made);
            std::ranges::for_each(viewports | std::views::values, [](Viewport& held) static { held.shown.clear(); });
        };
        return engine != nullptr && engine->device() == device ? std::expected<void, values::Rhino_error>{} : Engine::open(device).transform(keep);
    };
    const auto resolved = [&](const CRhinoDoc& shown) {
        Scene::Source source{.surfaces = surfaces, .motions = motions_of(pipeline), .changes = changes.count(), .device = device};
        const auto keep = [&](std::shared_ptr<const Scene> made) { scene = std::move(made); };
        return scene != nullptr && scene->source == source ? std::expected<void, values::Rhino_error>{} : Scene::of(shown, std::move(source), meshes).transform(keep);
    };
    const auto publish = [&](const std::shared_ptr<const View>& view) {
        const auto drawn = view->viewport_id;
        const auto notify = [&](const ON_UUID& id, rhino_shading_event_kind news) {
            callbacks.notify(rhino_shading_event{.viewport = std::bit_cast<rhino_uuid>(id), .generation = view->generation, .kind = news, .reserved = 0U});
        };
        const auto closes = [&](const ON_UUID& id) { return id != drawn && !viewport::resolve_viewport(document, std::bit_cast<rhino_uuid>(id)); };
        into.published = view;
        notify(drawn, kind);
        std::ranges::for_each(viewports | std::views::keys | std::views::filter(closes) | std::ranges::to<std::vector>(), [&](const ON_UUID& id) {
            viewports.erase(id);
            notify(id, rhino_shading_event_kind_closed);
        });
    };
    const auto seen = [&](View view) {
        const auto frame = pass.frame.get().serial;
        const bool known = into.published != nullptr && (into.published->shows_same(view) || (into.frame == frame && into.published->stereo_eye != view.stereo_eye));
        view.generation = known ? into.published->generation : ++generation;
        into.frame = frame;
        into.now = std::make_shared<const View>(std::move(view));
        const auto news = [&] { return known ? std::nullopt : std::optional{into.now}; };
        std::ranges::for_each(news(), publish);
        auto rows = into.now->rows;
        std::ranges::for_each(rows, [&](rhino_shading_visible& row) { row.shown = into.number_of(row.instance); });
        graphics::scheduling::Storing storing{.memory = {.device = device}};
        into.rows = storing.copy(rows);
        into.runs = runs_of(*into.now->scene, rows);
        return std::move(storing.outcome).transform_error(viewport::refusal_of);
    };
    return opened()
        .and_then([&] { return values::present(pipeline.GeometrySource(), values::Rhino_error::missing); })
        .and_then(resolved)
        .and_then([&] { return View::of(pipeline, pass, scene, borrowed(into.now.get())); })
        .and_then(seen);
}

auto Shading::composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const Viewport& drawn, bool translucent) const -> std::expected<void, values::Rhino_error> {
    const auto encoder = pass.encoder;
    const auto level = boost::scope::make_scope_exit([encoder] noexcept { [encoder setDepthBias:0.0F slopeScale:0.0F clamp:0.0F]; });
    const auto draw = [&](const Run& run) {
        const Scene::Part& part = drawn.now->scene->parts[run.part];
        const Finish& finish = drawn.shown.find(part.row.slot)->second;
        const View& then = *finish.visibility->view;
        return engine->stage({.channels = finish.channels, .clipped = run.clipped})
            .and_then([&](const viewport::Stage& stage) { return engine->pipelines().bind(pass, stage, {.shown = viewport::Depth_test::Shown::before, .written = !translucent}); })
            .and_then([&] { return bind_record(pass, then.camera.projection, MTLRenderStageVertex, 5U); })
            .and_then([&] { return bind_record(pass, finish.result, MTLRenderStageFragment, 1U); })
            .transform([&] {
                const float lift = part.row.whole != 0U ? 0.0F : -1.0F;
                [encoder setDepthBias:2.0F * lift slopeScale:lift clamp:0.0F];
                [encoder setVertexBuffer:then.scene->instance_rows offset:0U atIndex:4U];
                [encoder setFragmentTexture:finish.visibility->numbers atIndex:0U];
                [encoder setFragmentTexture:finish.visibility->depth atIndex:1U];
                std::ranges::for_each(std::views::indices(std::size_t{rhino_shading_most_maps}),
                    [&](std::size_t slot) { [encoder setFragmentTexture:(slot < finish.maps.size() ? finish.maps[slot] : nil) atIndex:slot + 2UZ]; });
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
        std::ranges::for_each(surroundings, [&](const Surroundings& held) {
            const std::array<id<MTLResource>, 2> read{held.radiance, held.filtered};
            [encoder useResources:read.data() count:read.size() usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        });
        [encoder setVertexBuffer:seen.part_rows offset:0U atIndex:0U];
        [encoder setVertexBuffer:seen.instance_rows offset:0U atIndex:1U];
        [encoder setVertexBuffer:drawn.rows offset:0U atIndex:2U];
        return values::all(bind_record(pass, drawn.now->camera, MTLRenderStageVertex | MTLRenderStageFragment, 3U), bind_record(pass, lighting, MTLRenderStageFragment, 0U));
    };
    const auto wanted = [&](const Run& run) {
        const auto& row = drawn.now->scene->parts[run.part].row;
        return run.shown && (row.translucent != 0U) == translucent && drawn.shown.contains(row.slot);
    };
    return values::require(drawn.now != nullptr && std::ranges::any_of(drawn.runs, wanted), values::Rhino_error::missing)
        .and_then([&] { return lighting_of(pipeline, drawn.now->scene->meters, surroundings); })
        .and_then(bind)
        .and_then([&] { return each(drawn.runs | std::views::filter(wanted), draw); });
}

// --- [CHANGES]

auto Shading::set(std::span<const rhino_shaded_surface> stated) -> std::expected<void, values::Rhino_error> {
    return Surface::of(stated).and_then([this](std::vector<Surface> rows) {
        auto whole = rows | std::views::transform(&Surface::whole_object) | std::views::join | std::ranges::to<std::vector>();
        whole.push_back(ON_nil_uuid);
        return values::simple_array_of(whole).transform([&](const ON_SimpleArray<ON_UUID>& filter) {
            slots = rows | std::views::transform(&Surface::slot) | std::ranges::to<std::flat_set<std::uint32_t>>();
            surfaces = std::make_shared<const std::vector<Surface>>(std::move(rows));
            std::ranges::for_each(viewports | std::views::values, [this](Viewport& held) { std::erase_if(held.shown, [this](const auto& entry) { return !slots.contains(entry.first); }); });
            SetObjectFilter(filter);
            redraw();
        });
    });
}

auto Shading::set(std::optional<const rhino_shading_environment&> stated) -> std::expected<void, values::Rhino_error> {
    const auto decoded = [](const rhino_shading_environment& held) static {
        const id<MTLTexture> radiance = (__bridge id<MTLTexture>)held.radiance_texture;
        const id<MTLTexture> filtered = (__bridge id<MTLTexture>)held.filtered_texture;
        return values::all(values::require(radiance != nil && filtered != nil, values::Rhino_error::invalid),
            values::require(filtered.mipmapLevelCount > 1U && held.white_nits > 0.0F, values::Rhino_error::out_of_range))
            .transform([&] { return Surroundings{.radiance = radiance, .filtered = filtered, .stated = held}; });
    };
    return values::decode_optional(stated, decoded).transform([this](std::optional<Surroundings> around) {
        surroundings = std::move(around);
        redraw();
    });
}

auto Shading::lease(const ON_UUID& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_lease>, values::Rhino_error> {
    const auto found = viewports.find(viewport);
    const bool awaits = awaited && awaited->published != nullptr && awaited->published->viewport_id == viewport;
    const auto published = awaits ? awaited->published : found != viewports.end() ? found->second.published : nullptr;
    return values::require(published != nullptr && engine != nullptr, values::Rhino_error::missing).transform([&] {
        view = {
            .viewport = std::bit_cast<rhino_uuid>(viewport),
            .generation = published->generation,
            .metal_device = (__bridge void*)engine->device(),
            .pixel_width = static_cast<std::uint32_t>(published->size.cx),
            .pixel_height = static_cast<std::uint32_t>(published->size.cy)
        };
        auto lease = std::make_unique<rhino_shading_lease>();
        lease->engine = engine;
        lease->view = published;
        lease->show = [weak = weak_from_this(), published](std::vector<Finish> finishes) {
            auto deliver = [weak, published, held = std::move(finishes)]() mutable {
                std::ranges::for_each(borrowed(weak.lock().get()), [&](Shading& shading) { shading.show(*published, std::move(held)); });
            };
            values::on_main_thread() ? deliver() : values::post(std::move(deliver));
        };
        return lease;
    });
}

auto Shading::show(const View& view, std::vector<Finish> finishes) -> void {
    const auto found = viewports.find(view.viewport_id);
    const bool awaits = awaited && awaited->published.get() == &view;
    const auto keep = [&](Viewport& into) {
        const auto newer = [&](const Finish& finish) {
            const auto shown = into.shown.find(finish.slot);
            return slots.contains(finish.slot) && (shown == into.shown.end() || shown->second.visibility->view->generation <= view.generation);
        };
        std::ranges::for_each(finishes | std::views::filter(newer), [&](Finish& finish) { into.shown.insert_or_assign(finish.slot, std::move(finish)); });
    };
    const auto stale = [&] { return awaits ? std::nullopt : std::optional{view.viewport_id}; };
    const auto into = borrowed(awaits ? &*awaited : found != viewports.end() ? &found->second : nullptr);
    std::ranges::for_each(into, keep);
    std::ranges::for_each(stale(), [this](const ON_UUID& id) { redraw(id); });
}

auto Shading::redraw(const std::optional<ON_UUID>& viewport) const -> void {
    const auto one = [&](const ON_UUID& id) {
        std::ignore = viewport::resolve_viewport(document, std::bit_cast<rhino_uuid>(id)).transform([](const CRhinoViewport& shown) static {
            std::ranges::for_each(borrowed(shown.ParentView()), [](CRhinoView& view) static { view.Redraw(); });
        });
    };
    const auto all = [this] { std::ignore = values::document_of(document).transform([](CRhinoDoc& shown) static { shown.Redraw(); }); };
    viewport ? one(*viewport) : all();
}

// --- [REGISTRY]

auto Shadings::add(std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::all(values::require_callbacks(callbacks), values::document_of(document).transform([](const CRhinoDoc&) static {})).and_then([&] {
        return shadings.add([&] {
            auto shading = std::make_shared<Shading>(document, flags, values::Registration{callbacks, closing});
            shading->Enable(document);
            return values::require(shading->IsEnabled(), values::Rhino_error::declined).and_then([&] { return values::Live_registration::adopt(std::move(shading)); });
        });
    });
}

}
