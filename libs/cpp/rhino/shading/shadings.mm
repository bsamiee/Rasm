#include "shadings.hpp"

#import <Metal/Metal.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <simd/matrix_types.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "engine.hpp"
#include "graphics/materials/texel.h"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/light/sources.h"
#include "leases.hpp"
#include "pixels.hpp"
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
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/viewport/views.hpp"
#include "sights.hpp"
#include "surfaces.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto sun_radius = 0.00465F;
constexpr auto usual_white = 100.0F;
constexpr auto everywhere = -2.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Lighting {
    std::vector<rhino_shading_lamp> lamps;
    rhino_shading_room room;
};

struct Found {
    ON_Xform to_shown;
    rhino_range triangles;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIGHT]

auto light_of(const ON_Color& color, double strength = 1.0) -> packed_float3 {
    const auto linear = [strength](double encoded) { return static_cast<float>(strength * (encoded > 0.04045 ? std::pow((encoded + 0.055) / 1.055, 2.4) : encoded / 12.92)); };
    return {.x = linear(color.FractionRed()), .y = linear(color.FractionGreen()), .z = linear(color.FractionBlue())};
}

auto added(packed_float3 left, packed_float3 right) -> packed_float3 { return {.x = left.x + right.x, .y = left.y + right.y, .z = left.z + right.z}; }

auto packed(const ON_3dVector& vector) -> packed_float3 { return {.x = static_cast<float>(vector.x), .y = static_cast<float>(vector.y), .z = static_cast<float>(vector.z)}; }

auto lamp_of(const ON_Light& light, const Sight& sight, const ON_Viewport& view) -> rhino_shading_lamp {
    const bool held_by_camera = light.CoordinateSystem() == ON::camera_cs;
    const auto turned = [&](const ON_3dVector& vector) { return held_by_camera ? vector.x * view.CameraX() + vector.y * view.CameraY() + vector.z * view.CameraZ() : vector; };
    const auto style = light.Style();
    const bool distant = style == ON::world_directional_light || style == ON::camera_directional_light;
    const bool spot = style == ON::world_spot_light || style == ON::camera_spot_light;
    const bool flat = light.IsRectangularLight();
    const ON_3dVector heading = turned(light.Direction()).UnitVector();
    const ON_3dVector middle = 0.5 * ((light.IsLinearLight() || flat ? light.Length() : ON_3dVector::ZeroVector) + (flat ? light.Width() : ON_3dVector::ZeroVector));
    const ON_3dVector stood = turned(light.Location() - ON_3dPoint::Origin + middle);
    const ON_3dVector away = held_by_camera ? stood : stood - (sight.eye - ON_3dPoint::Origin);
    const ON_3dVector falloff = light.Attenuation();
    const bool fades = falloff.x + falloff.y + falloff.z > 0.0;
    return {
        .place = packed(distant ? -heading : sight.meters * away),
        .placed = distant ? 0.0F : 1.0F,
        .heading = packed(heading),
        .edge = spot   ? static_cast<float>(std::cos(light.SpotAngleRadians()))
                : flat ? 0.0F
                       : everywhere,
        .color = light_of(light.Diffuse(), light.Intensity()),
        .focus = spot   ? static_cast<float>(light.SpotExponent())
                 : flat ? 1.0F
                        : 0.0F,
        .falloff = packed(fades ? ON_3dVector{falloff.x, falloff.y / sight.meters, falloff.z / (sight.meters * sight.meters)} : ON_3dVector::XAxis),
        .reserved = 0.0F
    };
}

auto lighting_of(const CRhinoDisplayPipeline& pipeline, const Sight& sight, const std::optional<Surroundings>& surroundings) -> std::expected<Lighting, values::Rhino_error> {
    const auto build = [&](const CRhinoDisplayEngine& engine, const CDisplayPipelineAttributes& attributes) {
        const auto lights = std::views::indices(engine.LightCount())
                            | std::views::transform([&](int index) { return borrowed(engine.GetLight(index)); })
                            | std::views::join
                            | std::views::filter(&ON_Light::IsEnabled)
                            | std::ranges::to<std::vector<ON_Light>>();
        const auto surrounds = [](const ON_Light& light) static { return light.Style() == ON::ambient_light; };
        const auto stated = attributes.m_eLightingScheme == LS_NONE ? packed_float3{.x = 1.0F, .y = 1.0F, .z = 1.0F} : light_of(ON_Color{attributes.m_AmbientColor});
        const auto ambient = std::ranges::fold_left(
            lights | std::views::filter(surrounds) | std::views::transform([](const ON_Light& light) static { return light_of(light.Ambient(), light.Intensity()); }), stated, added);
        auto lamps = lights | std::views::filter(std::not_fn(surrounds)) | std::views::take(std::size_t{rhino_shading_most_lamps}) | std::views::transform([&](const ON_Light& light) {
            return lamp_of(light, sight, pipeline.VP());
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
        const auto count = static_cast<std::uint32_t>(lamps.size());
        return Lighting{
            .lamps = std::move(lamps),
            .room = {
                .distant = distant,
                .environment = around.value_or(metal_environment{}),
                .ambient = ambient,
                .white = surroundings.transform([](const Surroundings& held) static { return held.stated.white_nits; }).value_or(usual_white),
                .toward = packed(sight.toward),
                .perspective = sight.perspective ? 1.0F : 0.0F,
                .lamp_count = count,
                .encoded = engine.LinearWorkflow().PostProcessFrameBufferOn() ? 0U : 1U,
                .reserved = {}
            }
        };
    };
    return values::build_from(build, values::present(pipeline.Engine(), values::Rhino_error::unsupported), values::present(pipeline.DisplayAttrs(), values::Rhino_error::unsupported));
}

// --- [RESULTS]

auto found_in(const Pixels& pixels, const Sight& now, std::size_t index) -> std::optional<Found> {
    const Draw& draw = now.draws[index];
    const Sight& then = *pixels.sight;
    const Surface& surface = (*now.surfaces)[draw.surface];
    const auto same = [&](const Draw& other) {
        const Surface& was = (*then.surfaces)[other.surface];
        const bool same_surface = then.surfaces == now.surfaces ? other.surface == draw.surface : was.slot == surface.slot && was.object == surface.object && was.instances == surface.instances;
        return same_surface && draw.same_triangles(other);
    };
    const auto usual = std::ranges::next(then.draws.begin(), static_cast<std::ptrdiff_t>(index), then.draws.end());
    const auto match = usual != then.draws.end() && same(*usual) ? usual : std::ranges::find_if(then.draws, same);
    const auto found = [&] {
        const auto& record = pixels.records[static_cast<std::size_t>(std::ranges::distance(then.draws.begin(), match))];
        return Found{.to_shown = then.world_to_clip * match->to_piece(), .triangles = {.first = record.first, .count = record.count}};
    };
    return match != then.draws.end() ? std::optional{found()} : std::nullopt;
}

auto result_of(const Finish& finish, const Sight& now, std::size_t index) -> rhino_shading_result {
    const auto found = found_in(*finish.pixels, now, index).value_or(Found{.to_shown = ON_Xform::IdentityTransformation, .triangles = {.first = 0U, .count = 0U}});
    return {.texel = finish.texel, .to_shown = metal_clip(found.to_shown), .grid = finish.grid, .first = found.triangles.first, .count = found.triangles.count, .reserved = {}};
}

auto output_pass(const viewport::Pass& pass) -> rhino_frame_flags {
    return static_cast<rhino_frame_flags>(pass.frame.get().flags & (rhino_frame_flags_printing | rhino_frame_flags_view_capture | rhino_frame_flags_requires_complete_draw));
}

}

auto Surroundings::of(const rhino_shading_environment& stated) -> std::expected<Surroundings, values::Rhino_error> {
    const id<MTLTexture> radiance = (__bridge id<MTLTexture>)stated.radiance_texture;
    const id<MTLTexture> filtered = (__bridge id<MTLTexture>)stated.filtered_texture;
    return values::all(values::require(radiance != nil && filtered != nil, values::Rhino_error::invalid),
        values::require(filtered.mipmapLevelCount > 1U && stated.white_nits > 0.0F, values::Rhino_error::out_of_range))
        .transform([&] { return Surroundings{.radiance = radiance, .filtered = filtered, .stated = stated}; });
}

// --- [CONDUIT]

Shading::Shading(std::uint32_t document, rhino_shading_flags flags, values::Registration<rhino_shading_callbacks> registration)
    : CRhinoDisplayConduit{CSupportChannels::SC_PREDRAWOBJECTS | CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS | CSupportChannels::SC_OBJECTDISPLAYATTRS},
      callbacks{std::move(registration)},
      document_{document},
      flags_{flags} {
    EnableConstantBinding(true);
}

Shading::~Shading() {
    values::contain([this] {
        Disable();
        redraw();
    });
}

auto Shading::view_of(const ON_UUID& viewport) const -> std::optional<const View&> {
    const auto found = views_.find(viewport);
    return borrowed(found != views_.end() ? &found->second : nullptr);
}

auto Shading::ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) -> bool {
    const values::Protected_region region;
    const auto keep = shared_from_this();
    const auto hide = [&](const CRhinoObject& object) {
        const auto id = viewport::active_viewport_of(pipeline).transform(&CRhinoViewport::ViewportId).value_or(pipeline.VP().ViewportId());
        const auto view = awaited_ ? std::optional<const View&>{*awaited_} : view_of(id);
        const auto covered = [&](const Surface& surface) { return surface.covers_object() && surface.object == object.ModelObjectId() && view && view->shown.contains(surface.slot); };
        const auto attributes = borrowed(std::ranges::any_of(*surfaces_, covered) ? m_pDisplayAttrs : nullptr);
        std::ranges::for_each(attributes, [](CDisplayPipelineAttributes& held) static { held.m_bShadeSurface = false; });
    };
    const auto object = [&] { std::ranges::for_each(borrowed(m_pChannelAttrs).and_then([](const CChannelAttributes& held) static { return borrowed(held.m_pObject); }), hide); };
    values::contain([&] {
        const bool objects = channel == CSupportChannels::SC_OBJECTDISPLAYATTRS;
        const auto given = [this, channel](bool wanted) { return wanted && active() && !surfaces_->empty() ? std::optional{channel} : std::nullopt; };
        std::ranges::for_each(given(objects), [&](UINT) { object(); });
        std::ranges::for_each(given(!objects), [&](UINT stage) { static_cast<void>(shade(pipeline, stage == CSupportChannels::SC_PREDRAWTRANSPARENTOBJECTS)); });
    });
    return true;
}

auto Shading::shade(CRhinoDisplayPipeline& pipeline, bool translucent) -> std::expected<void, values::Rhino_error> {
    const bool shaded = borrowed(pipeline.DisplayAttrs()).transform(&CDisplayPipelineAttributes::m_bShadeSurface).value_or(false) && pipeline.RealtimeDisplayMode() == nullptr;
    return values::require(shaded, values::Rhino_error::declined).and_then([&] {
        return viewport::draw_in_pass(pipeline, [&](const viewport::Pass& pass) {
            const auto output = output_pass(pass);
            const auto wanted = (output & rhino_frame_flags_printing) != 0U ? rhino_shading_flags_prints : rhino_shading_flags_captures;
            const auto viewport = std::bit_cast<ON_UUID>(pass.metadata.get().viewport);
            const auto drawn = [&](const View& view) {
                return values::require(view.now != nullptr && !view.shown.empty(), values::Rhino_error::missing).and_then([&] { return composite(pipeline, pass, view, translucent); });
            };
            const auto seen = [&](View& view, rhino_shading_event_kind kind) { return translucent ? std::expected<void, values::Rhino_error>{} : look(pipeline, pass, view, kind); };
            const auto live = [&] {
                awaited_.reset();
                View& view = views_[viewport];
                return seen(view, rhino_shading_event_kind_changed).and_then([&] { return drawn(view); });
            };
            const auto awaited = [&] {
                awaited_ = translucent ? std::move(awaited_) : std::optional{View{}};
                return values::require(awaited_.has_value(), values::Rhino_error::missing).and_then([&] { return seen(*awaited_, rhino_shading_event_kind_finish_before_return); }).and_then([&] {
                    return drawn(*awaited_);
                });
            };
            const bool draws = output == rhino_frame_flags_none || magic_enum::enum_flags_test(flags_, wanted);
            return values::require(draws, values::Rhino_error::declined).and_then([&] { return output == rhino_frame_flags_none ? live() : awaited(); });
        });
    });
}

auto Shading::look(CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, View& view, rhino_shading_event_kind kind) -> std::expected<void, values::Rhino_error> {
    const auto opened = [&]() -> std::expected<std::shared_ptr<Engine>, values::Rhino_error> {
        return engine_ != nullptr && engine_->device() == pass.encoder.device ? std::expected<std::shared_ptr<Engine>, values::Rhino_error>{engine_} : Engine::open(pass.encoder.device);
    };
    const auto changed = [&](Sight sight) {
        const auto [draws, cuts] = sight.records();
        graphics::scheduling::Storing storing{.device = pass.encoder.device};
        view.draws = storing.copy(draws);
        view.cuts = storing.copy(cuts);
        const std::uint32_t frame = pass.frame.get().serial;
        const bool other_eye = view.published != nullptr && view.frame == frame && view.published->stereo_eye != sight.stereo_eye;
        const bool same = view.published != nullptr && view.published->shows_same(sight);
        view.frame = frame;
        sight.generation = same || other_eye ? view.published->generation : ++generations_;
        view.now = std::make_shared<const Sight>(std::move(sight));
        view.published = same || other_eye ? view.published : view.now;
        const rhino_shading_event event{.viewport = pass.metadata.get().viewport, .generation = view.published->generation, .kind = kind, .reserved = 0U};
        const auto news = same || other_eye ? std::nullopt : std::optional{event};
        return std::move(storing.outcome).transform_error(refusal_of).transform([&] {
            std::ranges::for_each(news, [this](const rhino_shading_event& held) {
                callbacks.notify(held);
                forget_closed(std::bit_cast<ON_UUID>(held.viewport));
            });
        });
    };
    return opened().and_then([&](std::shared_ptr<Engine> engine) {
        engine_ = std::move(engine);
        pieces_.age();
        return Sight::of(pipeline, pass, surfaces_, pieces_).and_then(changed);
    });
}

auto Shading::composite(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, const View& view, bool translucent) const -> std::expected<void, values::Rhino_error> {
    const Sight& now = *view.now;
    const auto encoder = pass.encoder;
    const auto level = boost::scope::make_scope_exit([encoder] noexcept { [encoder setDepthBias:0.0F slopeScale:0.0F clamp:0.0F]; });
    const auto draw = [&](std::size_t index) -> std::expected<void, values::Rhino_error> {
        const Draw& drawn = now.draws[index];
        const Surface& surface = (*now.surfaces)[drawn.surface];
        const auto finish = view.shown.find(surface.slot);
        const auto shown = [&] {
            auto appearance = finish->second.appearance;
            appearance.cut = !drawn.sections.empty();
            appearance.translucent = translucent;
            const rhino_shading_result result = result_of(finish->second, now, index);
            const auto& maps = finish->second.maps;
            return engine_->stage(appearance)
                .and_then([&](const viewport::Stage& stage) { return engine_->pipelines().bind(pass, stage, {.shown = viewport::Depth_test::Shown::before, .written = !translucent}); })
                .and_then([&] { return viewport::bind_bytes(encoder, std::as_bytes(std::span{&result, 1UZ}), MTLRenderStageFragment, 2U); })
                .transform([&] {
                    const float lift = surface.covers_object() ? 0.0F : -1.0F;
                    [encoder setDepthBias:2.0F * lift slopeScale:lift clamp:0.0F];
                    [encoder setFragmentTexture:finish->second.pixels->triangles atIndex:0U];
                    [encoder setFragmentTexture:finish->second.pixels->depth atIndex:1U];
                    std::ranges::for_each(
                        std::views::indices(std::size_t{rhino_shading_most_maps}), [&](std::size_t slot) { [encoder setFragmentTexture:(slot < maps.size() ? maps[slot] : nil) atIndex:slot + 2UZ]; });
                    [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                        indexCount:drawn.triangles.count * 3UZ
                                         indexType:MTLIndexTypeUInt32
                                       indexBuffer:drawn.piece->corners
                                 indexBufferOffset:drawn.triangles.first * 3UZ * sizeof(std::uint32_t)
                                     instanceCount:1U
                                        baseVertex:0
                                      baseInstance:index];
                });
        };
        return surface.translucent == translucent && finish != view.shown.end() ? shown() : std::expected<void, values::Rhino_error>{};
    };
    const auto bind = [&](const Lighting& lighting) {
        std::ranges::for_each(now.draws, [&](const Draw& drawn) {
            const std::array<id<MTLResource>, 3> read{drawn.piece->vertices, drawn.piece->corners, drawn.coordinates};
            [encoder useResources:read.data() count:drawn.coordinates != nil ? 3U : 2U usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        });
        std::ranges::for_each(surroundings_, [&](const Surroundings& held) {
            const std::array<id<MTLResource>, 2> read{held.radiance, held.filtered};
            [encoder useResources:read.data() count:read.size() usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        });
        [encoder setVertexBuffer:view.draws offset:0U atIndex:0U];
        [encoder setFragmentBuffer:view.draws offset:0U atIndex:0U];
        [encoder setFragmentBuffer:view.cuts offset:0U atIndex:1U];
        graphics::scheduling::Storing storing{.device = encoder.device};
        [encoder setFragmentBuffer:storing.copy(std::span{&lighting.room, 1UZ}) offset:0U atIndex:3U];
        [encoder setFragmentBuffer:storing.copy(lighting.lamps) offset:0U atIndex:4U];
        return std::move(storing.outcome).transform_error(refusal_of);
    };
    const auto distance = [&](std::size_t index) { return translucent ? (now.draws[index].to_document * now.draws[index].piece->origin).DistanceTo(now.eye) : 0.0; };
    auto order = std::views::indices(now.draws.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(order, std::greater{}, distance);
    return lighting_of(pipeline, now, surroundings_).and_then(bind).and_then([&] { return each(order, draw); });
}

// --- [CHANGES]

auto Shading::set(std::vector<Surface> surfaces) -> void {
    const auto whole = surfaces | std::views::filter(&Surface::covers_object) | std::views::transform(&Surface::object) | std::ranges::to<std::vector>();
    const auto slots = [&](std::uint32_t slot) { return std::ranges::contains(surfaces, slot, &Surface::slot); };
    std::ranges::for_each(views_ | std::views::values, [&](View& view) { std::erase_if(view.shown, [&](const auto& entry) { return !slots(entry.first); }); });
    surfaces_ = std::make_shared<const std::vector<Surface>>(std::move(surfaces));
    SetObjectFilter(values::simple_array_of(whole).value());
    redraw();
}

auto Shading::set(std::optional<Surroundings> surroundings) -> void {
    surroundings_ = std::move(surroundings);
    redraw();
}

auto Shading::lease(const ON_UUID& viewport) -> std::expected<std::unique_ptr<rhino_shading_lease>, values::Rhino_error> {
    const auto known = view_of(viewport);
    const bool awaits = awaited_ && awaited_->published != nullptr && awaited_->published->viewport_id == viewport;
    const auto sight = awaits ? awaited_->published : known ? known->published : nullptr;
    return values::require(sight != nullptr && engine_ != nullptr, values::Rhino_error::missing).transform([&] {
        const auto show_here = [weak = weak_from_this()](std::vector<Finish> finishes) {
            auto deliver = [weak, held = std::move(finishes)]() mutable { std::ranges::for_each(borrowed(weak.lock().get()), [&](Shading& shading) { shading.show(std::move(held)); }); };
            values::on_main_thread() ? deliver() : values::post(std::move(deliver));
        };
        auto lease = std::make_unique<rhino_shading_lease>();
        lease->engine = engine_;
        lease->sight = sight;
        lease->show = show_here;
        return lease;
    });
}

auto Shading::show(std::vector<Finish> finishes) -> void {
    const auto viewport = finishes.empty() ? ON_nil_uuid : finishes.front().pixels->sight->viewport_id;
    const auto found = views_.find(viewport);
    const auto into = [&](View& view) {
        const auto wanted = [&](const Finish& finish) {
            const auto held = view.shown.find(finish.slot);
            const bool newer = held == view.shown.end() || held->second.pixels->sight->generation <= finish.pixels->sight->generation;
            return newer && std::ranges::contains(*surfaces_, finish.slot, &Surface::slot);
        };
        std::ranges::for_each(finishes | std::views::filter(wanted), [&view](Finish& finish) { view.shown.insert_or_assign(finish.slot, std::move(finish)); });
    };
    const bool awaits = awaited_ && !finishes.empty() && awaited_->published == finishes.front().pixels->sight;
    const auto stale = awaits ? std::nullopt : std::optional{viewport};
    std::ranges::for_each(borrowed(awaits ? &*awaited_ : found != views_.end() ? &found->second : nullptr), into);
    std::ranges::for_each(stale, [this](const ON_UUID& shown) { redraw(shown); });
}

auto Shading::forget_closed(const ON_UUID& drawn) -> void {
    const auto closed = views_ | std::views::keys | std::views::filter([&](const ON_UUID& id) {
        return id != drawn && !viewport::resolve_viewport(document_, std::bit_cast<rhino_uuid>(id));
    }) | std::ranges::to<std::vector>();
    std::ranges::for_each(closed, [this](const ON_UUID& id) {
        views_.erase(id);
        callbacks.notify(rhino_shading_event{.viewport = std::bit_cast<rhino_uuid>(id), .generation = generations_, .kind = rhino_shading_event_kind_closed, .reserved = 0U});
    });
}

auto Shading::redraw() const -> void {
    std::ignore = values::document_of(document_).transform([](CRhinoDoc& document) static { document.Redraw(); });
}

auto Shading::redraw(const ON_UUID& viewport) const -> void {
    const auto shown = viewport::resolve_viewport(document_, std::bit_cast<rhino_uuid>(viewport));
    const auto view = shown.transform([](const CRhinoViewport& held) static { return held.ParentView(); }).value_or(nullptr);
    std::ranges::for_each(borrowed(view), [](CRhinoView& held) static { held.Redraw(); });
}

// --- [COMPONENT]

auto add_shading(Shadings& shadings, std::uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::all(values::require_callbacks(callbacks), values::document_of(document).transform([](const CRhinoDoc&) static {})).and_then([&] {
        return shadings.shadings.add([&] {
            auto shading = std::make_shared<Shading>(document, flags, values::Registration{callbacks, shadings.closing});
            shading->Enable(document);
            return values::require(shading->IsEnabled(), values::Rhino_error::declined).and_then([&] { return values::Live_registration::adopt(std::move(shading)); });
        });
    });
}

auto set_surfaces(const Shadings& shadings, rhino_handle shading, const rhino_shaded_surface* surfaces, std::size_t count) -> std::expected<void, values::Rhino_error> {
    const auto decoded = values::elements_of(surfaces, count).and_then([](std::span<const rhino_shaded_surface> rows) static { return traverse(rows, Surface::of); });
    return values::build_from([](const std::shared_ptr<Shading>& held, std::vector<Surface> rows) static { held->set(std::move(rows)); }, shadings.shadings.copy(shading), decoded);
}

auto set_environment(const Shadings& shadings, rhino_handle shading, const rhino_shading_environment* environment) -> std::expected<void, values::Rhino_error> {
    return values::build_from([](const std::shared_ptr<Shading>& held, std::optional<Surroundings> surroundings) static { held->set(std::move(surroundings)); },
        shadings.shadings.copy(shading),
        values::decode_optional(borrowed(environment), Surroundings::of));
}

auto open_lease(const Shadings& shadings, rhino_handle shading, const rhino_uuid& viewport, rhino_shading_view& view) -> std::expected<std::unique_ptr<rhino_shading_lease>, values::Rhino_error> {
    return shadings.shadings.copy(shading)
        .and_then([&](const std::shared_ptr<Shading>& held) { return held->lease(std::bit_cast<ON_UUID>(viewport)); })
        .transform([&](std::unique_ptr<rhino_shading_lease> lease) {
            view = {
                .viewport = viewport,
                .generation = lease->sight->generation,
                .metal_device = (__bridge void*)lease->engine->device(),
                .pixel_width = static_cast<std::uint32_t>(lease->sight->size.cx),
                .pixel_height = static_cast<std::uint32_t>(lease->sight->size.cy)
            };
            return lease;
        });
}

}
