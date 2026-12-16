#include "rhino/viewport/views.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISIBILITY]

auto visible(CRhinoView& view, std::optional<const rasm_rhino_region&> region) -> std::expected<std::vector<rasm_rhino_uuid>, values::Rhino_error> {
    ON_4iRect client = ON_4iRect::Zero;
    view.GetClientRect(client);
    return values::require(!region || (region->width > 0 && region->height > 0), values::Rhino_error::invalid).transform([&] {
        const ON_4iRect rect = region
                                   .transform([&client](const rasm_rhino_region& area) {
                                       return ON_4iRect{
                                           std::max(area.x, client.left),
                                           std::max(area.y, client.top),
                                           static_cast<int>(std::min(std::int64_t{area.x} + area.width, std::int64_t{client.right})),
                                           static_cast<int>(std::min(std::int64_t{area.y} + area.height, std::int64_t{client.bottom}))
                                       };
                                   })
                                   .value_or(client);
        ON_SimpleArray<const CRhinoObject*> objects;
        const int appended = rect.right > rect.left && rect.bottom > rect.top ? view.GetVisibleObjects(region ? rect : ON_4iRect::Zero, objects) : 0;
        return std::views::counted(objects.Array(), appended)
               | std::views::transform([](const CRhinoObject* object) static { return values::borrowed(object); })
               | std::views::join
               | std::views::transform([](const CRhinoObject& found) static { return std::bit_cast<rasm_rhino_uuid>(found.ModelObjectId()); })
               | std::ranges::to<std::vector>();
    });
}

auto hit(CRhinoDisplayPipeline& pipeline, const ON_4iRect& client, const rasm_rhino_screen_point& point) -> rasm_rhino_object_component {
    ON_COMPONENT_INDEX component = ON_COMPONENT_INDEX::UnsetComponentIndex;
    const CRhinoObject* const object = client.PtInRect(ON_2iPoint{point.x, point.y}) ? pipeline.GetObjectAt(point.x, point.y, component) : nullptr;
    return values::borrowed(object)
        .transform(
            [&component](const CRhinoObject& found) { return rasm_rhino_object_component{.object = values::identity_of(found), .component = std::bit_cast<rasm_rhino_component_index>(component)}; })
        .value_or(rasm_rhino_object_component{.object = {}, .component = std::bit_cast<rasm_rhino_component_index>(ON_COMPONENT_INDEX::UnsetComponentIndex)});
}

auto read_hits(CRhinoView& view, std::span<const rasm_rhino_screen_point> locations, std::span<rasm_rhino_object_component> output) -> std::expected<void, values::Rhino_error> {
    return values::require(view.RhinoViewType() == CRhinoView::rhino_view_type, values::Rhino_error::unsupported)
        .and_then([&] { return values::present(view.DisplayPipeline(), values::Rhino_error::missing); })
        .transform([&](CRhinoDisplayPipeline& pipeline) {
            ON_4iRect client = ON_4iRect::Zero;
            view.GetClientRect(client);
            const auto _ = std::ranges::transform(locations, output.begin(), [&](const rasm_rhino_screen_point& point) { return hit(pipeline, client, point); });
        });
}

// --- [CAMERAS]

auto world_points_of(std::span<const rasm_rhino_point> world) -> std::expected<ON_SimpleArray<ON_3dPoint>, values::Rhino_error> {
    constexpr auto decoded = [](const rasm_rhino_point& point) static { return std::bit_cast<ON_3dPoint>(point); };
    return values::require(std::ranges::all_of(world, &ON_3dPoint::IsValid, decoded), values::Rhino_error::invalid).and_then([&] { return values::simple_array_of(world, decoded); });
}

auto match_perspective(std::uint32_t serial, std::span<const rasm_rhino_point> world, std::span<const rasm_rhino_screen_point> screen) -> std::expected<ON_Viewport, values::Rhino_error> {
    return values::require(screen.size() >= 6U, values::Rhino_error::out_of_range).and_then([&] {
        return values::build_from(
            [](CRhinoView& view, const ON_SimpleArray<POINT>& pixels, const ON_SimpleArray<ON_3dPoint>& points) static -> std::expected<ON_Viewport, values::Rhino_error> {
                return values::filled(ON_3dmView{}, values::Rhino_error::declined, [&](ON_3dmView& matched) {
                    return RhinoPerspectiveMatch(&view, pixels, points, matched);
                }).transform([](const ON_3dmView& matched) static { return matched.m_vp; });
            },
            values::view_of(serial),
            values::simple_array_of(screen, [](const rasm_rhino_screen_point& point) static { return POINT{.x = point.x, .y = point.y}; }),
            world_points_of(world));
    });
}

// --- [TILES]

auto draw_tile(const CRhinoPrintInfo& info, CDisplayPipelineAttributes& used, const rasm_rhino_region& tile, const rasm_rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    CRhinoDib dib;
    const std::int64_t right = std::int64_t{tile.x} + tile.width;
    const std::int64_t bottom = std::int64_t{tile.y} + tile.height;
    return values::require(tile.width > 0 && tile.height > 0 && std::in_range<int>(right) && std::in_range<int>(bottom), values::Rhino_error::invalid)
        .and_then([&info] { return values::present(info.GetRhinoViewport(), values::Rhino_error::missing); })
        .and_then([&](const CRhinoViewport& viewport) {
            return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing).and_then([&](CRhinoDisplayPipeline& pipeline) {
                return values::require(
                    info.DrawTileToDib(dib, ON_4iRect{tile.x, tile.y, static_cast<int>(right), static_cast<int>(bottom)}, viewport, &pipeline, &used), values::Rhino_error::declined);
            });
        })
        .and_then([&dib] { return values::pixels_of(dib); })
        .transform([&receiver](const rasm_rhino_pixels& block) { values::deliver(receiver, std::array{block}); });
}

// --- [INDICATORS]

auto set_surface_indicators(std::optional<const bool&> shown) -> bool {
    CRhinoAppSettings& settings = RhinoApp().AppSettings();
    const bool prior = settings.ModelAidSettings().ShowUvIndicators();
    std::ranges::for_each(shown, [&settings](bool show) {
        CRhinoAppModelAidSettings changed{settings.ModelAidSettings()};
        changed.SetShowUvIndicators(show);
        settings.SetModelAidSettings(changed);
    });
    return prior;
}

auto world_axes_icon() -> rasm_rhino_world_axes_icon {
    const CRhinoAppSettings& settings = RhinoApp().AppSettings();
    return rasm_rhino_world_axes_icon{.axis_length = settings.WorldCoordIconAxisSize(), .label_radius = settings.WorldCoordIconLabelSize()};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_visible_objects_read(uint32_t view, const rasm_rhino_region* _Nullable region, rasm_rhino_rows ids) noexcept {
    return values::boundary([view, region, &ids] {
        return values::view_of(view).and_then([region](CRhinoView& found) { return visible(found, values::borrowed(region)); }).transform([&ids](const std::vector<rasm_rhino_uuid>& found) {
            values::deliver(ids, found);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_screen_hits_read(uint32_t view, const rasm_rhino_screen_point* points, rasm_rhino_object_component* hits, size_t count) noexcept {
    return values::boundary([=] { return values::build_from(read_hits, values::view_of(view), values::elements_of(points, count), values::elements_of(hits, count)); });
}

extern "C" rasm_rhino_status rasm_rhino_perspective_match(uint32_t view, const rasm_rhino_point* world, const rasm_rhino_screen_point* screen, size_t count, void* viewport) noexcept {
    return values::boundary(
        [=](ON_Viewport& target) {
            return values::build_from(std::bind_front(match_perspective, view), values::elements_of(world, count), values::elements_of(screen, count)).transform([&target](const ON_Viewport& matched) {
                target = matched;
            });
        },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

extern "C" rasm_rhino_status rasm_rhino_print_tile_draw(const void* print_info, const rasm_rhino_uuid* _Nullable mode, rasm_rhino_region tile, rasm_rhino_rows pixels) noexcept {
    return values::boundary(
        [mode, &tile, &pixels](const CRhinoPrintInfo& info) {
            return (mode == nullptr ? std::expected<CDisplayPipelineAttributes, values::Rhino_error>{info.DisplayAttributes()}
                                    : values::display_attributes_of(*mode).transform([](const CDisplayPipelineAttributes& found) static { return CDisplayPipelineAttributes{found}; }))
                .and_then([&](CDisplayPipelineAttributes used) { return draw_tile(info, used, tile, pixels); });
        },
        values::borrowed(static_cast<const CRhinoPrintInfo*>(print_info)));
}

extern "C" rasm_rhino_status rasm_rhino_surface_indicators_set(const bool* _Nullable shown, bool* prior) noexcept {
    return values::boundary(values::borrowed(prior), [shown] { return std::expected<bool, values::Rhino_error>{set_surface_indicators(values::borrowed(shown))}; });
}

extern "C" rasm_rhino_status rasm_rhino_world_axes_icon_read(rasm_rhino_world_axes_icon* icon) noexcept {
    return values::boundary(values::borrowed(icon), [] { return std::expected<rasm_rhino_world_axes_icon, values::Rhino_error>{world_axes_icon()}; });
}

extern "C" rasm_rhino_status rasm_rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content) noexcept {
    return values::boundary(values::borrowed(content), [view] { return values::view_of(view).transform([](CRhinoView& found) static { return (__bridge void*)found.OSXView(); }); });
}

}
