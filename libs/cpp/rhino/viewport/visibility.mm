#include "rhino/viewport/visibility.h"

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::viewport {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto visible(CRhinoView& view, std::optional<const rasm_rhino_region&> region) -> std::expected<ON_SimpleArray<rasm_rhino_uuid>, values::Rhino_error> {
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
        const int _ = rect.right > rect.left && rect.bottom > rect.top ? view.GetVisibleObjects(region ? rect : ON_4iRect::Zero, objects) : 0;
        ON_SimpleArray<rasm_rhino_uuid> ids{objects.UnsignedCount()};
        std::ranges::for_each(objects, [&ids](const CRhinoObject* object) {
            std::ranges::for_each(values::borrowed(object), [&ids](const CRhinoObject& found) { ids.Append(std::bit_cast<rasm_rhino_uuid>(found.ModelObjectId())); });
        });
        return ids;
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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_visible_objects_read(uint32_t view, const rasm_rhino_region* _Nullable region, rasm_rhino_rows ids) noexcept {
    return values::boundary([view, region, &ids] {
        return values::view_of(view).and_then([region](CRhinoView& found) { return visible(found, values::borrowed(region)); }).transform([&ids](const ON_SimpleArray<rasm_rhino_uuid>& found) {
            values::deliver(ids, found);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_screen_hits_read(uint32_t view, const rasm_rhino_screen_point* points, rasm_rhino_object_component* hits, size_t count) noexcept {
    return values::boundary([=] { return values::build_from(read_hits, values::view_of(view), values::elements_of(points, count), values::elements_of(hits, count)); });
}

}
