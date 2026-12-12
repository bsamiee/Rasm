#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"

namespace rasm::rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto visible(CRhinoView& view, std::optional<const rasm_rhino_viewport_rectangle&> region) -> std::expected<ON_SimpleArray<ON_UUID>, Refusal> {
    ON_4iRect client = ON_4iRect::Zero;
    view.GetClientRect(client);
    return require(!region || (region->width > 0 && region->height > 0), Refusal::invalid).transform([&] {
        const ON_4iRect rect = region
                                   .transform([&client](const rasm_rhino_viewport_rectangle& area) {
                                       return ON_4iRect{
                                           std::max(area.left, client.left),
                                           std::max(area.top, client.top),
                                           static_cast<int>(std::min(std::int64_t{area.left} + area.width, std::int64_t{client.right})),
                                           static_cast<int>(std::min(std::int64_t{area.top} + area.height, std::int64_t{client.bottom})),
                                       };
                                   })
                                   .value_or(client);
        ON_SimpleArray<const CRhinoObject*> objects;
        const int _ = rect.right > rect.left && rect.bottom > rect.top ? view.GetVisibleObjects(region ? rect : ON_4iRect::Zero, objects) : 0;
        ON_SimpleArray<ON_UUID> ids{objects.UnsignedCount()};
        std::ranges::for_each(objects, [&ids](const CRhinoObject* object) { std::ranges::for_each(borrowed(object), [&ids](const CRhinoObject& found) { ids.Append(found.ModelObjectId()); }); });
        return ids;
    });
}

auto hit(CRhinoDisplayPipeline& pipeline, const ON_4iRect& client, const rasm_rhino_screen_point& point) -> rasm_rhino_screen_hit {
    ON_COMPONENT_INDEX component = ON_COMPONENT_INDEX::UnsetComponentIndex;
    const CRhinoObject* const object = client.PtInRect(ON_2iPoint{point.x, point.y}) ? pipeline.GetObjectAt(point.x, point.y, component) : nullptr;
    return borrowed(object)
        .transform([&component](const CRhinoObject& found) {
            return rasm_rhino_screen_hit{
                .object_id = std::bit_cast<rasm_rhino_uuid>(found.ModelObjectId()),
                .component_type = static_cast<std::uint32_t>(component.m_type),
                .component_index = component.m_index,
            };
        })
        .value_or(rasm_rhino_screen_hit{});
}

auto read_hits(CRhinoView& view, std::span<const rasm_rhino_screen_point> locations, std::span<rasm_rhino_screen_hit> output) -> std::expected<void, Refusal> {
    return require(view.RhinoViewType() == CRhinoView::rhino_view_type, Refusal::unsupported)
        .and_then([&] { return present(view.DisplayPipeline(), Refusal::missing); })
        .transform([&](CRhinoDisplayPipeline& pipeline) {
            ON_4iRect client = ON_4iRect::Zero;
            view.GetClientRect(client);
            const auto _ = std::ranges::transform(locations, output.begin(), [&](const rasm_rhino_screen_point& point) { return hit(pipeline, client, point); });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_view_visible_read(uint32_t view, const rasm_rhino_viewport_rectangle* _Nullable region, void* ids) noexcept {
    return boundary(
        [view, region](ON_SimpleArray<ON_UUID>& output) {
            return present(CRhinoView::FromRuntimeSerialNumber(view), Refusal::missing)
                .and_then([region](CRhinoView& found) { return visible(found, borrowed(region)); })
                .transform([&output](ON_SimpleArray<ON_UUID> values) { output = std::move(values); });
        },
        borrowed(static_cast<ON_SimpleArray<ON_UUID>*>(ids)));
}

extern "C" rasm_rhino_status rasm_rhino_view_hits_read(uint32_t view, const rasm_rhino_screen_point* _Nullable points, rasm_rhino_screen_hit* _Nullable hits, size_t count) noexcept {
    return boundary([=] { return build_from(read_hits, present(CRhinoView::FromRuntimeSerialNumber(view), Refusal::missing), elements_of(points, count), elements_of(hits, count)); });
}

}
