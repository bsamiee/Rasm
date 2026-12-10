#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICKING]

auto copy_hit_of(const Reader& reader, const CRhinoViewport& viewport, const ON_Xform& camera, ON_2dPoint pointer, std::uint32_t copy) -> std::optional<Hit> {
    const Placement& placement = reader.placement();
    const ON_Xform copy_xform = copy_of(placement, copy);
    const ON_Xform placed = placement.sized * copy_xform;
    const ON_3dPoint origin = placement.xform * copy_xform * ON_3dPoint::Origin;
    return std::ranges::fold_left(indices_of(reader.row().primitives), std::optional<Hit>{}, [&](std::optional<Hit> current, std::uint32_t primitive) {
        const std::optional<double> distance = distance_of(reader, primitive, viewport, pointer, placed);
        if (!distance) {
            return current;
        }
        const Hit candidate{.distance = *distance, .depth = -(camera * origin).z, .origin = origin, .part = reader.part()};
        return !current || candidate.distance < current->distance || (!(current->distance < candidate.distance) && candidate.depth < current->depth) ? std::optional{candidate} : current;
    });
}

auto hit_of(const Reader& reader, const CRhinoViewport& viewport, const ON_Xform& camera, const Selection& selection, ON_2dPoint pointer) -> std::optional<Hit> {
    const rasm_rhino_part& part = reader.row();
    const Placement& placement = reader.placement();
    if (part.frame_kind != rasm_rhino_frame_kind_screen) {
        return std::ranges::fold_left(std::views::iota(0U, placement.copies), std::optional<Hit>{}, [&](std::optional<Hit> best, std::uint32_t copy) {
            const std::optional<Hit> hit = copy_hit_of(reader, viewport, camera, pointer, copy);
            return hit && (!best || hit->distance < best->distance || (!(best->distance < hit->distance) && hit->depth < best->depth)) ? hit : best;
        });
    }
    const ON_3dPoint& origin = placement.origin;
    return cell_device_of(reader, viewport, selection.port).and_then([&](const ON_Xform& transform) -> std::optional<Hit> {
        const ON_BoundingBox box = screen_box_of(reader, transform);
        const double distance = box.IsValid() ? box.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) / reader.evaluation().dpi : std::numeric_limits<double>::infinity();
        return distance <= style_of(reader, part.style).pickbox_radius ? std::optional{Hit{.distance = distance, .depth = 0.0, .origin = origin, .part = reader.part()}} : std::nullopt;
    });
}

// --- [BOUNDS]

auto part_bounds(const Reader& reader, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const auto copies = std::views::iota(0U, placement.copies) | std::views::transform([&placement](std::uint32_t copy) { return placement.sized * copy_of(placement, copy); });
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t primitive) {
        const ON_BoundingBox local = bounds_of(reader, primitive);
        const std::optional<double> height =
            !viewport ? std::nullopt
                      : reader.rows().primitives[primitive].shape.visit(Overloaded{
                            [&](const rasm_rhino_ruler& ruler) -> std::optional<double> { return look_with(reader, ruler.label_style, placement.state, now).font_size * reader.evaluation().dpi; },
                            [&](const rasm_rhino_label&) -> std::optional<double> { return look_with(reader, reader.row().style, placement.state, now).font_size * reader.evaluation().dpi; },
                            [](const auto&) -> std::optional<double> { return std::nullopt; },
                        });
        return std::ranges::fold_left(copies, joined, [&](ON_BoundingBox box, const ON_Xform& transform) {
            ON_BoundingBox placed = local;
            double pixels = 0.0;
            if (placed.IsValid() && placed.Transform(transform)) {
                const double across = height && viewport->VP().GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0 ? *height / pixels : 0.0;
                const ON_3dVector reach{across, across, across};
                box.Union(ON_BoundingBox{placed.m_min - reach, placed.m_max + reach});
            }
            return box;
        });
    });
}

}

// --- [PARTS]

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit> {
    const std::optional<Evaluation&> found = list.evaluation(viewport.RuntimeSerialNumber());
    ON_Xform camera;
    if (!found || magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden) || !viewport.VP().GetXform(ON::world_cs, ON::camera_cs, camera)) {
        return std::nullopt;
    }
    Evaluation& evaluation = *found;
    return std::ranges::fold_left(indices_of(parts_of(list, selection)) | std::views::transform([&list, &evaluation](std::uint32_t index) {
                                      return Reader{list, evaluation, index};
                                  }) | std::views::filter([&selection](const Reader& reader) {
                                      return is_selected(reader, selection) && state_of(reader.list(), reader.part(), reader.list().interaction) != rasm_rhino_style_state_disabled
                                             && reader.placement().visible;
                                  }),
                                  std::optional<Hit>{},
                                  [&](std::optional<Hit> best, const Reader& reader) {
                                      const std::optional<Hit> hit = hit_of(reader, viewport, camera, selection, pointer);
                                      return hit && (!best || hit->distance < best->distance || (!(best->distance < hit->distance) && hit->depth < best->depth)) ? hit : best;
                                  });
}

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit> {
    const CRhinoViewport* const viewport = context.m_view == nullptr ? nullptr : &context.m_view->ActiveViewport();
    ON_Xform screen;
    if (viewport == nullptr || !viewport->VP().GetXform(ON::world_cs, ON::screen_cs, screen)) {
        return std::nullopt;
    }
    const ON_3dPoint pointer = screen * context.m_pick_line.from;
    return pick(list, *viewport, ON_2dPoint{pointer.x, pointer.y}, selection);
}

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked) -> int {
    return pick(list, context, selection)
        .transform([&](const Hit& hit) {
            CRhinoObjRef reference{&object, context};
            reference.SetSelectionPoint(hit.origin);
            reference.SetSelectionDepth(hit.depth);
            reference.SetSelectionDistance(hit.distance);
            picked.Append(reference);
            return 1;
        })
        .value_or(0);
}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const std::optional<Evaluation&> found = viewport.and_then([&list](const CRhinoViewport& held) { return list.evaluation(held.RuntimeSerialNumber()); });
    Evaluation& evaluation = found ? *found : viewless(list, now);
    return std::ranges::fold_left(indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t index) {
                                      return evaluation.placements[index].shown > 0.0 && list.rows->parts[index].frame_kind != rasm_rhino_frame_kind_screen;
                                  }),
                                  ON_BoundingBox::EmptyBoundingBox,
                                  [&](ON_BoundingBox box, std::uint32_t index) {
                                      box.Union(part_bounds(Reader{list, evaluation, index}, viewport, now));
                                      return box;
                                  });
}

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double> {
    const std::optional<Evaluation&> found = list.evaluation(viewport.RuntimeSerialNumber());
    if (!found || part >= list.rows->parts.size()) {
        return std::nullopt;
    }
    Evaluation& evaluation = *found;
    const Reader reader{list, evaluation, part};
    const ON_Xform logical = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0);
    const std::optional<ON_Xform> device = reader.row().frame_kind == rasm_rhino_frame_kind_screen
                                               ? cell_device_of(reader, viewport, port).transform([&logical](const ON_Xform& cell) { return logical * cell; })
                                               : std::optional{evaluation.screen};
    const ON_BoundingBox box = device ? screen_box_of(reader, *device) : ON_BoundingBox::EmptyBoundingBox;
    const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) : 0.0;
    return extent > 0.0 ? std::optional{extent} : std::nullopt;
}

}
