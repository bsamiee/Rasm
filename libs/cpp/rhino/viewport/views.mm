#include "rhino/viewport/views.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGIONS]

auto rectangle(const rhino_region& area) -> std::expected<ON_4iRect, values::Rhino_error> {
    const auto right = std::int64_t{area.x} + area.width;
    const auto bottom = std::int64_t{area.y} + area.height;
    return values::require(area.width > 0 && area.height > 0 && std::in_range<int>(right) && std::in_range<int>(bottom), values::Rhino_error::invalid).transform([&] {
        return ON_4iRect{area.x, area.y, static_cast<int>(right), static_cast<int>(bottom)};
    });
}

// --- [VISIBILITY]

auto visible(CRhinoView& view, std::optional<const rhino_region&> region) -> std::expected<std::vector<rhino_uuid>, values::Rhino_error> {
    ON_4iRect client = ON_4iRect::Zero;
    view.GetClientRect(client);
    return values::decode_optional(region, rectangle).transform([&](const std::optional<ON_4iRect>& requested) {
        ON_4iRect clipped = ON_4iRect::Zero;
        ON_SimpleArray<const CRhinoObject*> objects{};
        const bool search = requested.transform([&](const ON_4iRect& area) { return clipped.IntersectRect(client, area); }).value_or(!client.IsRectEmpty());
        const int appended = search ? view.GetVisibleObjects(clipped, objects) : 0;
        return std::views::counted(objects.Array(), std::clamp(appended, 0, objects.Count()))
               | std::views::transform([](const CRhinoObject* object) static { return values::borrowed(object); })
               | std::views::join
               | std::views::transform([](const CRhinoObject& found) static { return std::bit_cast<rhino_uuid>(found.ModelObjectId()); })
               | std::ranges::to<std::vector>();
    });
}

auto read_hits(CRhinoView& view, std::span<const rhino_screen_point> locations, std::span<rhino_object_component> output) -> std::expected<void, values::Rhino_error> {
    return values::require(view.RhinoViewType() == CRhinoView::rhino_view_type, values::Rhino_error::unsupported)
        .and_then([&] { return values::present(view.DisplayPipeline(), values::Rhino_error::missing); })
        .transform([&](CRhinoDisplayPipeline& pipeline) {
            ON_4iRect client = ON_4iRect::Zero;
            view.GetClientRect(client);
            std::ranges::transform(locations, output.begin(), [&](const rhino_screen_point& point) {
                ON_COMPONENT_INDEX component = ON_COMPONENT_INDEX::UnsetComponentIndex;
                const auto found = client.PtInRect(ON_2iPoint{point.x, point.y}) ? values::borrowed(pipeline.GetObjectAt(point.x, point.y, component)) : std::nullopt;
                return found
                    .transform([&component](
                                   const CRhinoObject& object) { return rhino_object_component{.object = values::identity_of(object), .component = std::bit_cast<rhino_component_index>(component)}; })
                    .value_or(rhino_object_component{.object = {}, .component = std::bit_cast<rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)});
            });
        });
}

// --- [CAMERAS]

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

// --- [CAPTURES]

auto capture(CRhinoViewport& source, const ON_Viewport& camera, const CDisplayPipelineAttributes& attributes, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    const auto size = camera.ScreenPortSize();
    CRhinoViewport target{};
    target.CopyFrom(source, true, true);
    CRhinoDib dib{};
    // Rhino recognizes technical display modes by the identity of these attributes.
    CDisplayPipelineAttributes style{attributes};
    style.m_bDisableConduits = true;
    style.m_bIgnoreHighlights = true;
    return values::require(size.cx > 0 && size.cy > 0 && target.SetVP(camera, BOOL32{1}, BOOL32{0}), values::Rhino_error::declined)
        .and_then([&] { return values::present(source.DisplayPipeline(), values::Rhino_error::missing); })
        .and_then([&](CRhinoDisplayPipeline& parent) {
            const std::unique_ptr<CRhinoDisplayPipeline> pipeline{parent.ClonePipeline(target)};
            return values::present(pipeline.get(), values::Rhino_error::missing).and_then([&](CRhinoDisplayPipeline& cloned) {
                return values::require(cloned.DrawToDib(dib, size.cx, size.cy, style) && dib.Width() == size.cx && dib.Height() == size.cy, values::Rhino_error::declined);
            });
        })
        .and_then([&] { return values::pixels_of(dib); })
        .transform([&](const rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

// --- [TILES]

auto draw_tile(const CRhinoPrintInfo& info, CDisplayPipelineAttributes& used, const ON_4iRect& tile, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib dib{};
    return values::present(info.GetRhinoViewport(), values::Rhino_error::missing)
        .and_then([&](const CRhinoViewport& viewport) {
            return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing).and_then([&](CRhinoDisplayPipeline& pipeline) {
                return values::require(info.DrawTileToDib(dib, tile, viewport, &pipeline, &used), values::Rhino_error::declined);
            });
        })
        .and_then([&dib] { return values::pixels_of(dib); })
        .transform([&receiver](const rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids) noexcept {
    return values::boundary(
        [view, region](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([view] { return values::view_of(view); })
                .and_then([region](CRhinoView& found) { return visible(found, values::borrowed(region)); })
                .transform([&receiver](const std::vector<rhino_uuid>& found) { values::deliver(receiver, found); });
        },
        values::receiver_of(ids));
}

extern "C" rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] { return values::build_from(read_hits, values::view_of(view), values::elements_of(points, count), values::elements_of(hits, count)); });
    });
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

static auto capture_viewport(uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, const DisplayAttrsMgrListDesc* _Nullable draft, rhino_rows pixels) noexcept
    -> rhino_status {
    return values::boundary(
        [=](const ON_Viewport& camera, const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([=] { return values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(viewport)), values::Rhino_error::missing); })
                .and_then([&](CRhinoViewport& source) {
                    return values::require(source.DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched)
                        .and_then([&] {
                            return draft == nullptr ? values::display_attributes_of(mode)
                                                    : values::present(static_cast<const CDisplayPipelineAttributes*>(draft->m_pAttrs), values::Rhino_error::missing);
                        })
                        .and_then([&](const CDisplayPipelineAttributes& style) {
                            return values::require(ON_UuidIsNil(style.RealtimeDisplayId()) && style.Id() != CRhinoDisplayAttrsMgr::RaytracedModeId(), values::Rhino_error::unsupported).and_then([&] {
                                return capture(source, camera, style, receiver);
                            });
                        });
                });
        },
        values::borrowed(static_cast<const ON_Viewport*>(projection)),
        values::receiver_of(pixels));
}

extern "C" rhino_status rhino_viewport_capture(uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, rhino_rows pixels) noexcept {
    return capture_viewport(document, viewport, projection, mode, nullptr, pixels);
}

extern "C" rhino_status rhino_viewport_capture_draft(uint32_t document, rhino_uuid viewport, const void* projection, rhino_uuid mode, const void* draft, rhino_rows pixels) noexcept {
    return capture_viewport(document, viewport, projection, mode, static_cast<const DisplayAttrsMgrListDesc*>(draft), pixels);
}

extern "C" rhino_status rhino_print_tile_draw(const void* print_info, const rhino_uuid* _Nullable mode, rhino_region tile, rhino_rows pixels) noexcept {
    return values::boundary(
        [mode, &tile](const CRhinoPrintInfo& info, const rhino_rows& receiver) {
            return values::require_main_thread().and_then([&tile] { return rectangle(tile); }).and_then([&](const ON_4iRect& area) {
                return (mode == nullptr ? std::expected<CDisplayPipelineAttributes, values::Rhino_error>{info.DisplayAttributes()}
                                        : values::display_attributes_of(*mode).transform([](const CDisplayPipelineAttributes& found) static { return CDisplayPipelineAttributes{found}; }))
                    .and_then([&](CDisplayPipelineAttributes used) { return draw_tile(info, used, area, receiver); });
            });
        },
        values::borrowed(static_cast<const CRhinoPrintInfo*>(print_info)),
        values::receiver_of(pixels));
}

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

extern "C" rhino_status rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content) noexcept {
    return values::boundary(values::borrowed(content),
        [view] { return values::require_main_thread().and_then([view] { return values::view_of(view); }).transform([](CRhinoView& found) static { return (__bridge void*)found.OSXView(); }); });
}

}
