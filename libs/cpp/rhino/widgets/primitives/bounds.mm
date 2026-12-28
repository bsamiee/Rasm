#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cstdint>
#include <functional>
#include <optional>
#include <ranges>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "primitives.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/identities.h"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rhino/widgets/text/labels.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox {
    constexpr auto at = [](const ON_3dPoint& point) static { return ON_BoundingBox{point, point}; };
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [](const rhino_picture& picture) static {
            ON_BoundingBox sheet{ON_3dPoint::Origin, ON_3dPoint{1.0, 1.0, 0.0}};
            return !lies_flat(picture) && sheet.Transform(sheet_of(picture)) ? sheet : ON_BoundingBox::EmptyBoundingBox;
        },
        [&](const rhino_field& field) { return std::ranges::fold_left(corners_of(field) | std::views::transform(at), ON_BoundingBox::EmptyBoundingBox, united); },
        [&](const rhino_uuid& item) {
            return object_of(document_of(reader.evaluation().view), item).transform([](const CRhinoObject& object) static { return object.BoundingBox(); }).value_or(ON_BoundingBox::EmptyBoundingBox);
        },
        [&](const values::One_of<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_ruler, rhino_shape, rhino_label, rhino_image, rhino_burst, rhino_inset> auto&) {
            return reader.cache(primitive).bounds;
        }
    });
}

namespace {

auto part_bounds(const Reader& reader) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const Part_facts& facts = reader.rows().facts[reader.part()];
    const Evaluation& evaluation = reader.evaluation();
    const auto bounds_at = [&](const ON_Xform& transform, std::uint32_t primitive) {
        ON_BoundingBox placed = bounds_of(reader, primitive);
        const auto padded = [&] {
            const Primitive& stated = reader.rows().primitives[primitive];
            const auto style = as<rhino_ruler>(stated).transform([](const rhino_ruler& ruler) static { return std::uint32_t{ruler.label_style}; }).or_else([&] {
                return is_shape<rhino_label>(stated) ? std::optional{std::uint32_t{reader.row().style}} : std::nullopt;
            });
            double pixels = 0.0;
            const double extent = style && evaluation.view.viewport && evaluation.view.viewport->GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0
                                      ? resolved_style_of(reader, *style, placement.state, evaluation.at).font_size * evaluation.dpi / pixels
                                      : 0.0;
            const ON_3dVector reach{extent, extent, extent};
            return ON_BoundingBox{placed.m_min - reach, placed.m_max + reach};
        };
        return placed.IsValid() && placed.Transform(transform) ? padded() : ON_BoundingBox::EmptyBoundingBox;
    };
    return std::ranges::fold_left(std::views::indices(placement.copies), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t copy) {
        return std::ranges::fold_left(facts.primitives_on(copy) | std::views::transform(std::bind_front(bounds_at, placement.frame.placed(copy))), joined, united);
    });
}

auto measure_bounds(const List_snapshot& list, Evaluation& evaluation, std::ranges::input_range auto&& parts) -> ON_BoundingBox {
    const auto measured = [&] {
        auto boxes = parts | std::views::transform([&](std::uint32_t part) { return part_bounds(Reader{list, evaluation, part}); });
        return std::ranges::fold_left(boxes, ON_BoundingBox::EmptyBoundingBox, united);
    };
    return list.rows->referencing ? measured() : evaluation.bounds ? *evaluation.bounds : evaluation.bounds.emplace(measured());
}

auto list_bounds(const List_snapshot& list, Evaluation& evaluation) -> ON_BoundingBox {
    auto visible = indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t part) { return evaluation.placements[part].shown > 0.0 && !list.marked[part].hidden; });
    return magic_enum::enum_flags_test(list.rows->presence, rhino_presence_flags_hidden) ? ON_BoundingBox::EmptyBoundingBox : measure_bounds(list, evaluation, visible);
}

}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const std::optional<const CRhinoDisplayPipeline&> pipeline = viewport.and_then([](const CRhinoViewport& held) { return borrowed<const CRhinoDisplayPipeline>(held.DisplayPipeline()); });
    return !viewport                                          ? list.read(now, [&] { return list_bounds(list, viewless(list, now)); })
           : pipeline && pipeline->GetRhinoVP() == &*viewport ? bounds_of(list, *pipeline, now)
                                                              : ON_BoundingBox::EmptyBoundingBox;
}

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox {
    return list.read(now, [&] {
        return prepare_bounds(list, pipeline, now)
            .transform([&](Evaluation& evaluation) {
                const ON_BoundingBox current = list_bounds(list, evaluation);
                const auto departed = [&](Departure& departure) {
                    const auto held = std::ranges::find_if(departure.evaluations, [&](const Evaluation& previous) {
                        return previous.published && previous.viewport == evaluation.viewport && previous.view.id == evaluation.view.id && previous.view.document == evaluation.view.document;
                    });
                    return held == departure.evaluations.end() ? ON_BoundingBox::EmptyBoundingBox : measure_bounds(*held->published, *held, departure.parts);
                };
                return evaluation.complete ? current : std::ranges::fold_left(list.departures | std::views::transform(departed), current, united);
            })
            .value_or(ON_BoundingBox::EmptyBoundingBox);
    });
}

auto span_of(List& list, const CRhinoViewport& viewport, std::uint32_t part, Clock::time_point now) -> std::optional<double> {
    return list.read(now, [&] {
        return (part < list.rows->parts.size() ? shown_in(list, viewport) : std::nullopt).and_then([&](Evaluation& evaluation) -> std::optional<double> {
            const auto published = evaluation.published;
            const ON_BoundingBox box = screen_box_of(Reader{published ? *published : list.snapshot(), evaluation, part}, evaluation.view.device);
            const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) / evaluation.dpi : 0.0;
            return extent > 0.0 ? std::optional{extent} : std::nullopt;
        });
    });
}

}
