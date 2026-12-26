#include "rhino/viewport/views.h"

#include <boost/scope/scope_exit.hpp>
#include <stdckdint.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/views.hpp"

namespace rhino::viewport {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

class Frame_capture final : public CRhinoDisplayConduit {
public:
    Frame_capture(CRhinoDisplayPipeline& exact, const std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)>& capture)
        : CRhinoDisplayConduit{CSupportChannels::SC_POSTPROCESSFRAMEBUFFER}, pipeline_{exact}, capture_{capture} {
        EnableConstantBinding(false);
        Bind(pipeline_);
    }

    ~Frame_capture() override { Disable(); }

    auto ExecConduit(CRhinoDisplayPipeline& pipeline, UINT channel, bool&) noexcept -> bool override {
        const bool drawn = &pipeline == &pipeline_ || pipeline.ClonedFrom() == pipeline_.RuntimeSerialNumber();
        const bool outer = drawn && channel == CSupportChannels::SC_POSTPROCESSFRAMEBUFFER && pipeline.NestLevel() == 0;
        const auto captured = outer ? std::optional{values::unpooled_catch(values::outcome_of, [&] { return capture_(pipeline); })} : std::nullopt;
        outcome_ = captured.value_or(outcome_);
        return true;
    }

    auto outcome() const noexcept -> std::expected<void, values::Rhino_error> { return outcome_; }

private:
    CRhinoDisplayPipeline& pipeline_;
    const std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)>& capture_;
    std::expected<void, values::Rhino_error> outcome_{std::unexpected{values::Rhino_error::missing}};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

auto resolve_viewport(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    const auto find_by_id = [&] {
        const auto wanted = std::bit_cast<ON_UUID>(id);
        return values::require_main_thread()
            .and_then([&] { return values::require(!ON_UuidIsNil(wanted), values::Rhino_error::invalid); })
            .and_then([&] { return values::present(CRhinoViewport::FromViewportId(wanted), values::Rhino_error::missing); })
            .and_then([&](const CRhinoViewport& view) {
                return viewport_at(view.DocumentRuntimeSerialNumber(), id).and_then([&](const CRhinoViewport& live) {
                    return values::present(&live == &view ? &live : nullptr, values::Rhino_error::missing);
                });
            });
    };
    return document == CRhinoDoc::NullRuntimeSerialNumber ? find_by_id() : viewport_at(document, id);
}

auto viewport_in(const CRhinoDoc& document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    const auto wanted = std::bit_cast<ON_UUID>(id);
    const auto find_detail_viewport = [&] {
        CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
        objects.SetObjectFilter(ON::detail_object);
        auto views = values::objects_in(objects) | std::views::transform([](const CRhinoObject& object) static {
            return values::borrowed(CRhinoDetailViewObject::Cast(&object)).transform([](const CRhinoDetailViewObject& detail) static -> const CRhinoViewport& { return detail.Viewport(); });
        }) | std::views::join;
        const auto found = std::ranges::find(views, wanted, &CRhinoViewport::ViewportId);
        return found == views.end() ? std::nullopt : std::optional<const CRhinoViewport&>{*found};
    };
    return values::require(!ON_UuidIsNil(wanted), values::Rhino_error::invalid)
        .and_then([&] { return values::require(!document.IsClosing(), values::Rhino_error::missing); })
        .and_then([&] {
            const auto viewport = values::borrowed(document.ViewportFromId(wanted));
            const bool matches = viewport && viewport->ViewportId() == wanted && viewport->DocumentRuntimeSerialNumber() == document.RuntimeSerialNumber();
            return values::present(matches ? viewport : find_detail_viewport(), values::Rhino_error::missing);
        });
}

auto viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<const CRhinoViewport>, values::Rhino_error> {
    return values::require_main_thread().and_then([document] { return values::document_of(document); }).and_then(std::bind_back(viewport_in, std::cref(id)));
}

auto writable_viewport_at(std::uint32_t document, const rhino_uuid& id) -> std::expected<std::reference_wrapper<CRhinoViewport>, values::Rhino_error> {
    return viewport_at(document, id).and_then([](const CRhinoViewport& view) static { return values::present(viewport_of(view.RuntimeSerialNumber()), values::Rhino_error::missing); });
}

// --- [VISIBILITY]

namespace {

auto rectangle(const rhino_region& area) -> std::expected<ON_4iRect, values::Rhino_error> {
    return values::filled(ON_4iRect{area.x, area.y, 0, 0}, values::Rhino_error::invalid, [&](ON_4iRect& rect) {
        return area.width > 0 && area.height > 0 && !ckd_add(&rect.right, area.x, area.width) && !ckd_add(&rect.bottom, area.y, area.height);
    });
}

auto visible_objects(CRhinoView& view, std::optional<const rhino_region&> region) -> std::expected<std::vector<rhino_uuid>, values::Rhino_error> {
    ON_4iRect client = ON_4iRect::Zero;
    view.GetClientRect(client);
    return values::decode_optional(region, rectangle).transform([&](const std::optional<ON_4iRect>& requested) {
        ON_4iRect clipped = client;
        ON_SimpleArray<const CRhinoObject*> objects{};
        const bool search = !client.IsRectEmpty() && (!requested || clipped.IntersectRect(client, *requested));
        const int appended = search ? view.GetVisibleObjects(clipped, objects) : 0;
        return objects
               | std::views::take(std::max(appended, 0))
               | std::views::transform(values::borrowed<const CRhinoObject>)
               | std::views::join
               | std::views::transform([](const CRhinoObject& found) static { return values::identity_of(found).id; })
               | std::ranges::to<std::vector>();
    });
}

auto read_hits(CRhinoView& view, std::span<const rhino_screen_point> locations, std::span<rhino_object_component> output) -> std::expected<void, values::Rhino_error> {
    const auto missed = rhino_object_component{.object = {}, .component = std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)};
    const auto read = [&](CRhinoDisplayPipeline& pipeline) -> std::expected<void, values::Rhino_error> {
        ON_4iRect client = ON_4iRect::Zero;
        view.GetClientRect(client);
        const auto in_client = [&](rhino_screen_point point) { return client.PtInRect({point.x, point.y}); };
        const auto sample = [&](const CRhinoDib& map) {
            const auto width = map.Width();
            const auto height = map.Height();
            return values::require(width > 0 && height > 0 && std::in_range<int>(width) && std::in_range<int>(height), values::Rhino_error::declined).transform([&] {
                const ON_2iSize logical{client.Width(), client.Height()};
                const ON_2iSize frame{static_cast<int>(width), static_cast<int>(height)};
                const auto saved = values::disjoint(locations, output) ? std::vector<rhino_screen_point>{} : std::vector{std::from_range, locations};
                std::ranges::transform(saved.empty() ? locations : std::span{saved}, output.begin(), [&](rhino_screen_point point) {
                    ON_COMPONENT_INDEX component = ON_COMPONENT_INDEX::UnsetComponentIndex;
                    const auto pixel = in_client(point) ? mapped_pixel({point.x - client.left, point.y - client.top}, logical, frame) : std::nullopt;
                    return pixel.and_then([&](ON_2iPoint at) { return values::borrowed(pipeline.GetObjectAt(at.x, at.y, component)); })
                        .transform(
                            [&](const CRhinoObject& object) { return rhino_object_component{.object = values::identity_of(object), .component = std::bit_cast<rhino_component_index>(component)}; })
                        .value_or(missed);
                });
            });
        };
        return std::ranges::none_of(locations, in_client) ? values::all().transform([&] { std::ranges::fill(output, missed); })
                                                          : values::require(!pipeline.GeneratingSelectionMap(), values::Rhino_error::declined)
                                                                .and_then([&] { return values::present(pipeline.GetSelectionMap(), values::Rhino_error::declined); })
                                                                .and_then(sample);
    };
    return values::require(view.RhinoViewType() == CRhinoView::rhino_view_type, values::Rhino_error::unsupported)
        .and_then([&] { return values::present(view.DisplayPipeline(), values::Rhino_error::missing); })
        .and_then(read);
}

}

extern "C" rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids) noexcept {
    return values::boundary(
        [view, region](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([view] { return values::view_of(view); })
                .and_then([region](CRhinoView& found) { return visible_objects(found, values::borrowed(region)); })
                .transform([&receiver](const std::vector<rhino_uuid>& found) { values::deliver(receiver, found); });
        },
        values::receiver_of(ids));
}

extern "C" rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] { return values::build_from(read_hits, values::view_of(view), values::elements_of(points, count), values::elements_of(hits, count)); });
    });
}

// --- [CAMERAS]

namespace {

auto set_camera(CRhinoViewport& viewport, ON_Viewport camera, const ON_UUID& id, const ON_3dPoint& target, bool record) -> std::expected<void, values::Rhino_error> {
    camera.ChangeViewportId(id);
    return values::require(viewport.SetVP(camera, BOOL32{0}, static_cast<BOOL32>(record)), values::Rhino_error::declined).transform([&] { viewport.SetTarget(target, BOOL32{0}, BOOL32{0}); });
}

auto match_perspective(std::uint32_t serial, std::span<const rhino_point> world, std::span<const rhino_screen_point> screen) -> std::expected<ON_Viewport, values::Rhino_error> {
    return values::require(screen.size() >= 6U, values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [](CRhinoView& view, const ON_SimpleArray<POINT>& pixels, const ON_SimpleArray<ON_3dPoint>& points) static -> std::expected<ON_Viewport, values::Rhino_error> {
                return values::require(std::ranges::all_of(points, &ON_3dPoint::IsValid), values::Rhino_error::invalid).and_then([&] {
                    return values::filled(ON_3dmView{}, values::Rhino_error::declined, [&](ON_3dmView& matched) {
                        return RhinoPerspectiveMatch(&view, pixels, points, matched);
                    }).transform([](const ON_3dmView& matched) static { return matched.m_vp; });
                });
            },
            values::view_of(serial),
            values::simple_array_of(screen, [](const rhino_screen_point& point) static { return POINT{.x = point.x, .y = point.y}; }),
            values::simple_array_of(world, [](const rhino_point& point) static { return std::bit_cast<ON_3dPoint>(point); }));
    });
}

}

extern "C" rhino_status rhino_perspective_match(uint32_t view, const rhino_point* world, const rhino_screen_point* screen, size_t count, void* viewport) noexcept {
    return values::boundary(
        [=](ON_Viewport& target) {
            return values::require_main_thread()
                .and_then([=] { return values::build_from(std::bind_front<match_perspective>(view), values::elements_of(world, count), values::elements_of(screen, count)); })
                .transform([&target](const ON_Viewport& matched) { target = matched; });
        },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

extern "C" rhino_status rhino_viewport_camera_set(uint32_t document, rhino_uuid viewport, const void* projection, bool record) noexcept {
    return values::boundary(
        [=](const ON_Viewport& camera) {
            return writable_viewport_at(document, viewport).and_then([&](CRhinoViewport& target) {
                return values::require(camera.IsValid() && camera.TargetPoint().IsValid(), values::Rhino_error::invalid)
                    .and_then([&] { return set_camera(target, camera, target.ViewportId(), camera.TargetPoint(), record); });
            });
        },
        values::borrowed(static_cast<const ON_Viewport*>(projection)));
}

extern "C" rhino_status rhino_viewport_state_restore(void* viewport, const void* snapshot) noexcept {
    return values::boundary(
        [](CRhinoViewport& target, const CRhinoViewport& source) static {
            return values::require_main_thread().and_then([&] { return values::require(source.View().m_vp.IsValid(), values::Rhino_error::invalid); }).and_then([&] {
                const ON_UUID identity = target.ViewportId();
                ON_3dmView state{source.View()};
                state.m_vp.ChangeViewportId(identity);
                target.SetView(state);
                return values::require(target.ViewportId() == identity, values::Rhino_error::mismatched);
            });
        },
        values::borrowed(static_cast<CRhinoViewport*>(viewport)),
        values::borrowed(static_cast<const CRhinoViewport*>(snapshot)));
}

// --- [CONSTRUCTION_PLANES]

extern "C" rhino_status rhino_construction_z_axis_set(void* viewport, bool visible) noexcept {
    return values::boundary(
        [visible](CRhinoViewport& target) {
            return values::require_main_thread().and_then([&] {
                const auto apply = [&] {
                    ON_3dmView changed{target.View()};
                    changed.m_bShowConstructionZAxis = visible;
                    target.SetView(changed);
                    return target.View().m_bShowConstructionZAxis == visible;
                };
                return values::require(target.View().m_bShowConstructionZAxis == visible || apply(), values::Rhino_error::declined);
            });
        },
        values::borrowed(static_cast<CRhinoViewport*>(viewport)));
}

// --- [CAPTURES]

auto Offscreen::draw(CRhinoDoc& document,
    const CRhinoViewport& source,
    const ON_Viewport& camera,
    const CDisplayPipelineAttributes& attributes,
    std::optional<const ObjectArray&> subjects,
    std::span<const ON_PlaneEquation> sections,
    std::optional<const rhino_frame_mask&> mask,
    std::function<std::expected<void, values::Rhino_error>(CRhinoDisplayPipeline&)> capture) -> std::expected<std::reference_wrapper<CRhinoDib>, values::Rhino_error> {
    const auto size = camera.ScreenPortSize();
    const auto render = [&](const ON_ClassId& requested) {
        CDisplayPipelineAttributes style{attributes};
        style.m_bDisableConduits = !capture;
        style.m_bIgnoreHighlights = !subjects || style.m_bIgnoreHighlights;
        CRhinoViewport posed;
        posed.CopyFrom(source, true, false);
        const auto cut = [&] {
            ON_3dmView view = posed.View();
            return values::each(sections, [&view](const ON_PlaneEquation& equation) {
                auto& clip = view.m_clipping_planes.AppendNew();
                clip.m_plane_equation = equation;
                clip.m_bEnabled = true;
                return values::require(ON_CreateUuid(clip.m_plane_id), values::Rhino_error::failed);
            }).transform([&] { posed.SetView(view); });
        };
        const auto point = camera.TargetPoint();
        const auto parent = values::borrowed(source.DisplayPipeline());
        const bool clone = parent && parent->GetRhinoVP() == &source && parent->ClassId() == &requested;
        std::unique_ptr<CRhinoDisplayPipeline> active;
        const auto release = boost::scope::make_scope_exit([this] noexcept {
            values::contain([this] { target_.AttachPipeline(nullptr); });
            values::contain([this] { target_.CopyFrom(CRhinoViewport{}, true, true); });
        });
        const auto prepare = [&] {
            posed.SetScreenSize(size.cx, size.cy);
            target_.CopyFrom(source, true, true);
            target_.CopyFrom(posed, true, false);
            const bool reuse = clone && pipeline_ && pipeline_->ClassId() == &requested && pipeline_->ClonedFrom() == parent->RuntimeSerialNumber();
            const auto acquire = [&] {
                pipeline_.reset();
                return std::unique_ptr<CRhinoDisplayPipeline>{clone ? parent->ClonePipeline(target_) : style.NewDisplayPipeline()};
            };
            active = reuse ? std::move(pipeline_) : acquire();
            return values::present(active.get(), values::Rhino_error::missing);
        };
        const auto paint = [&](CRhinoDisplayPipeline& drawing) {
            const auto bind = [&] {
                const auto window = values::borrowed(source.ParentView()).or_else([&] {
                    return values::borrowed(CRhinoDetailViewObject::Cast(CRhinoObject::FromId(document.RuntimeSerialNumber(), source.ViewportId())))
                        .and_then([](const CRhinoDetailViewObject& detail) static { return values::borrowed<CRhinoView>(detail.ParentPageView()); });
                });
                return window && drawing.SetRenderTarget(*window);
            };
            const auto* const prior = target_.DisplayPipeline() == &drawing ? &drawing : target_.AttachPipeline(&drawing);
            const ObjectArray all;
            const auto clear = boost::scope::make_scope_exit([&drawing, &all] noexcept {
                values::contain([&] { drawing.SetCustomDrawList(all); });
                values::contain([&drawing] { drawing.SetGeometrySource(nullptr); });
            });
            const bool ready = clone || bind();
            drawing.SetGeometrySource(&document);
            std::ranges::for_each(parent, [&drawing](const CRhinoDisplayPipeline& shown) { drawing.SetDpiScale(shown.DpiScale()); });
            drawing.SetCustomDrawList(subjects ? *subjects : all);
            drawing.ForceFrameBufferUpdate();
            return values::require(ready && drawing.GeometrySource() == &document && (prior == nullptr || prior == &drawing) && drawing.GetRhinoVP() == &target_ && drawing.ClassId() == &requested,
                values::Rhino_error::mismatched)
                .and_then([&] { return values::present(drawing.Engine(true), values::Rhino_error::unsupported); })
                .and_then([&](const CRhinoDisplayEngine& engine) {
                    return values::require(sections.empty() || std::ranges::count(target_.View().m_clipping_planes, true, &ON_ClippingPlaneInfo::m_bEnabled) <= engine.MaxClipPlanesSupported(),
                        values::Rhino_error::unsupported);
                })
                .and_then([&] {
                    const auto paint_frame = [&] {
                        return mask ? draw_mask(drawing, bitmap_, style, size, *mask)
                                    : values::require(bitmap_.ReuseDib(size.cx, size.cy, std::numeric_limits<std::uint32_t>::digits, false) && drawing.DrawToDib(bitmap_, size.cx, size.cy, style),
                                          values::Rhino_error::declined);
                    };
                    const auto record = [&] {
                        Frame_capture observed{drawing, capture};
                        observed.Enable(document.RuntimeSerialNumber());
                        return paint_frame().and_then([&] { return observed.outcome(); });
                    };
                    return capture ? record() : paint_frame();
                });
        };
        return (sections.empty() ? values::all() : cut())
            .and_then([&] { return set_camera(posed, camera, source.ViewportId(), point.IsValid() ? point : source.Target(), false); })
            .and_then(prepare)
            .and_then(paint)
            .transform([&] {
                pipeline_ = clone ? std::move(active) : nullptr;
                return std::ref(bitmap_);
            });
    };
    return values::require(drawable(size), values::Rhino_error::out_of_range).and_then([&] { return values::present(attributes.Pipeline(), values::Rhino_error::unsupported); }).and_then(render);
}

extern "C" rhino_status rhino_viewport_capture_image(
    uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, const void* _Nullable draft, const rhino_frame_mask* _Nullable mask, rhino_rows pixels) noexcept {
    return values::boundary(
        [=](const ON_Viewport& camera, const rhino_rows& receiver) {
            return values::require_main_thread().and_then([document] { return values::document_of(document); }).and_then([&](CRhinoDoc& doc) {
                const auto capture = [&](const CRhinoViewport& source, const CDisplayPipelineAttributes& style) {
                    Offscreen target;
                    const auto size = camera.ScreenPortSize();
                    return values::require(ON_UuidIsNil(style.RealtimeDisplayId()) && style.Id() != CRhinoDisplayAttrsMgr::RaytracedModeId(), values::Rhino_error::unsupported)
                        .and_then([&] { return target.draw(doc, source, camera, style, std::nullopt, {}, values::borrowed(mask)); })
                        .and_then([&](CRhinoDib& image) { return deliver_image(image, receiver, size); });
                };
                return values::build_from(capture,
                    viewport_in(doc, viewport),
                    draft == nullptr ? values::display_attributes_of(mode)
                                     : values::present<const CDisplayPipelineAttributes>(static_cast<const DisplayAttrsMgrListDesc*>(draft)->m_pAttrs, values::Rhino_error::missing));
            });
        },
        values::borrowed(static_cast<const ON_Viewport*>(projection)),
        values::receiver_of(pixels));
}

// --- [TILES]

namespace {

auto draw_tile(const CRhinoPrintInfo& info, CDisplayPipelineAttributes used, const ON_4iRect& tile, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib dib{};
    const ON_4iRect scaled = info.GetScaledDrawRect();
    return values::require(tile.left >= 0 && tile.top >= 0 && tile.right <= scaled.Width() && tile.bottom <= scaled.Height(), values::Rhino_error::out_of_range)
        .and_then([&] { return values::present(info.GetRhinoViewport(), values::Rhino_error::missing); })
        .and_then(pipeline_of)
        .and_then([&](CRhinoDisplayPipeline& pipeline) {
            const std::unique_ptr<CRhinoViewport> page{info.CreateDeviceViewport()};
            return values::present(page.get(), values::Rhino_error::declined).and_then([&](const CRhinoViewport& viewport) {
                return values::require(info.DrawTileToDib(dib, tile, viewport, &pipeline, &used), values::Rhino_error::declined);
            });
        })
        .and_then([&] { return deliver_image(dib, receiver, ON_2iSize{tile.Width(), tile.Height()}); });
}

}

extern "C" rhino_status rhino_print_tile_draw(const void* print_info, const rhino_uuid* _Nullable mode, rhino_region tile, rhino_rows pixels) noexcept {
    return values::boundary(
        [mode, &tile](const CRhinoPrintInfo& info, const rhino_rows& receiver) {
            return values::require_main_thread().and_then([&tile] { return rectangle(tile); }).and_then([&](const ON_4iRect& area) {
                return mode == nullptr ? draw_tile(info, info.DisplayAttributes(), area, receiver)
                                       : values::display_attributes_of(*mode).and_then([&](const CDisplayPipelineAttributes& style) { return draw_tile(info, style, area, receiver); });
            });
        },
        values::borrowed(static_cast<const CRhinoPrintInfo*>(print_info)),
        values::receiver_of(pixels));
}

// --- [INDICATORS]

extern "C" rhino_status rhino_surface_indicators_set(const bool* _Nullable shown, bool* prior) noexcept {
    return values::boundary(values::borrowed(prior), [shown] {
        return values::require_main_thread().transform([shown] {
            CRhinoAppSettings& settings = RhinoApp().AppSettings();
            const auto& aids = settings.ModelAidSettings();
            const bool previous = aids.ShowUvIndicators();
            std::ranges::for_each(values::borrowed(shown), [&](bool show) {
                CRhinoAppModelAidSettings changed{aids};
                changed.SetShowUvIndicators(show);
                settings.SetModelAidSettings(changed);
            });
            return previous;
        });
    });
}

extern "C" rhino_status rhino_world_axes_icon_read(rhino_world_axes_icon* icon) noexcept {
    return values::boundary(values::borrowed(icon), [] static {
        return values::require_main_thread().transform([] static {
            const CRhinoAppSettings& settings = RhinoApp().AppSettings();
            return rhino_world_axes_icon{.axis_length = settings.WorldCoordIconAxisSize(), .label_radius = settings.WorldCoordIconLabelSize()};
        });
    });
}

// --- [CONTENT]

extern "C" rhino_status rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content) noexcept {
    return values::boundary(values::borrowed(content),
        [view] { return values::require_main_thread().and_then([view] { return values::view_of(view); }).transform([](CRhinoView& found) static { return (__bridge void*)found.OSXView(); }); });
}

}
