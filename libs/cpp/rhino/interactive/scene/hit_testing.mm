#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICKING]

auto selected(List& list, Evaluation& evaluation, const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter(
               [selection](const Reader& reader) { return is_selected(reader, selection) && state_of(reader.list(), reader.part(), reader.list().interaction) != rasm_rhino_style_state_disabled; });
}

auto placed_context(const CRhinoPickContext& original, const ON_Xform& placed) -> std::optional<CRhinoPickContext> {
    CRhinoPickContext context = original;
    const ON_Xform inverse = placed.Inverse();
    const ON_Xform model = context.m_bModelXformIsIdentity ? placed : context.m_model_xform * placed;
    const auto updated = [&] {
        std::ranges::for_each(
            std::span{context.m_pick_region.m_clip_plane}.first(static_cast<std::size_t>(context.m_pick_region.m_clip_plane_count)), [&](ON_PlaneEquation& plane) { plane.Transform(inverse); });
        context.m_bSetClippingPlanes = false;
        context.m_pick_line.Transform(inverse);
        context.m_model_xform = model;
        context.m_bModelXformIsIdentity = model.IsIdentity();
        context.m_model_xform_det = model.Determinant();
        return std::optional{context};
    };
    return placed.IsIdentity() ? std::optional{context} : context.m_pick_region.SetObjectToClipTransformation(context.m_pick_region.ObjectToClipTransformation() * placed) ? updated() : std::nullopt;
}

auto placed_parts(const Reader& reader) {
    return std::views::indices(reader.placement().copies) | std::views::transform([reader](std::uint32_t copy) { return reader.placement().sized * copy_of(reader.placement(), copy); });
}

auto nearer(std::optional<Hit> left, std::optional<Hit> right) -> std::optional<Hit> {
    return right && (!left || right->distance < left->distance || (!(left->distance < right->distance) && right->selection_depth > left->selection_depth)) ? right : left;
}

auto point_context(const CRhinoViewport& viewport, ON_2dPoint pointer, double radius, const CRhinoPickContext& original) -> std::optional<CRhinoPickContext> {
    const auto pixel = [](double coordinate) {
        return static_cast<int>(std::clamp(coordinate, static_cast<double>(std::numeric_limits<int>::min()), static_cast<double>(std::numeric_limits<int>::max())));
    };
    CRhinoPickContext context = original;
    ON_Xform pick;
    const ON_4iRect box{pixel(std::floor(pointer.x - radius)), pixel(std::floor(pointer.y - radius)), pixel(std::ceil(pointer.x + radius)), pixel(std::ceil(pointer.y + radius))};
    return viewport.GetPickXform(box, pick) && context.m_pick_region.SetObjectToClipTransformation(pick) && viewport.VP().GetFrustumLine(pointer.x, pointer.y, context.m_pick_line)
               ? std::optional{context}
               : std::nullopt;
}

auto pick_point(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, const CRhinoPickContext& original) -> std::optional<Hit> {
    const auto projection = [&](ON::coordinate_system system) -> std::optional<ON_Xform> {
        ON_Xform transform;
        return viewport.VP().GetXform(ON::world_cs, system, transform) ? std::optional{transform} : std::nullopt;
    };
    const auto evaluation = list.evaluation(viewport.RuntimeSerialNumber());
    if (!evaluation) {
        return std::nullopt;
    }
    const auto device = projection(ON::screen_cs);
    const auto camera = projection(ON::camera_cs);
    const auto near_part = [&](const Reader& reader) -> std::optional<Hit> {
        const double radius = style_of(reader, reader.row().style).pickbox_radius;
        const double pixels = std::max(radius * evaluation->dpi, 1.0);
        const Placement& placement = reader.placement();
        if (reader.row().frame_kind == rasm_rhino_frame_kind_screen) {
            return cell_device_of(reader, viewport, selection.port).and_then([&](const ON_Xform& transform) -> std::optional<Hit> {
                const ON_BoundingBox box = screen_box_of(reader, transform);
                const double distance = box.IsValid() ? box.MinimumDistanceTo(ON_3dPoint{pointer.x, pointer.y, 0.0}) : std::numeric_limits<double>::infinity();
                return distance <= pixels ? std::optional{Hit{
                                                .distance = distance / evaluation->dpi,
                                                .depth = 0.0,
                                                .origin = placement.origin,
                                                .part = reader.part(),
                                                .selection_distance = distance / pixels,
                                                .selection_depth = 1.0,
                                                .selection_point = placement.origin,
                                            }}
                                          : std::nullopt;
            });
        }
        const auto context = point_context(viewport, pointer, pixels, original);
        if (!context) {
            return std::nullopt;
        }
        const auto near_copy = [&](std::uint32_t copy) -> std::optional<Hit> {
            const ON_Xform repeated = copy_of(placement, copy);
            const ON_Xform placed = placement.sized * repeated;
            const auto local = placed_context(*context, placed);
            if (!local) {
                return std::nullopt;
            }
            const auto closest = [&](std::optional<Pick_sample> nearest, std::uint32_t primitive) {
                const auto hit = pick_sample(reader, primitive, *local, placed, device, pointer, pixels);
                return hit && (!nearest || hit->precedes(*nearest)) ? hit : nearest;
            };
            const auto hit = std::ranges::fold_left(indices_of(reader.row().primitives), std::optional<Pick_sample>{}, closest);
            return hit.transform([&](const Pick_sample& picked) {
                const ON_3dPoint origin = placement.xform * repeated * ON_3dPoint::Origin;
                return Hit{
                    .distance = picked.distance * pixels / evaluation->dpi,
                    .depth = camera ? -(*camera * origin).z : 0.0,
                    .origin = origin,
                    .part = reader.part(),
                    .selection_distance = picked.distance,
                    .selection_depth = picked.depth,
                    .selection_point = picked.point ? placed * *picked.point : origin,
                };
            });
        };
        return std::ranges::fold_left(std::views::indices(placement.copies) | std::views::transform(near_copy), std::optional<Hit>{}, nearer);
    };
    return std::ranges::fold_left(selected(list, *evaluation, selection) | std::views::transform(near_part), std::optional<Hit>{}, nearer);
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
            auto drawn = placed.IsValid() && placed.Transform(transform) ? std::optional{placed} : std::nullopt;
            std::ranges::for_each(drawn, [&](const ON_BoundingBox& bounds) {
                const double across = height && viewport->VP().GetWorldToScreenScale(bounds.Center(), &pixels) && pixels > 0.0 ? *height / pixels : 0.0;
                const ON_3dVector reach{across, across, across};
                box.Union(ON_BoundingBox{bounds.m_min - reach, bounds.m_max + reach});
            });
            return box;
        });
    });
}

auto list_bounds(List& list, Evaluation& evaluation, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden);
    auto visible = indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t index) {
        return !hidden && evaluation.placements[index].shown > 0.0 && !list.marked[index].hidden && list.rows->parts[index].frame_kind != rasm_rhino_frame_kind_screen
               && !list.rows->facts[index].in_cell;
    });
    return std::ranges::fold_left(visible, ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox box, std::uint32_t part) {
        box.Union(part_bounds(Reader{list, evaluation, part}, viewport, now));
        return box;
    });
}

}

// --- [PARTS]

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit> {
    CRhinoPickContext context;
    context.m_view = viewport.ParentView();
    context.UpdateClippingPlanes();
    return pick_point(list, viewport, pointer, selection, context);
}

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit> {
    const auto viewport = borrowed(context.m_view).transform([](const CRhinoView& view) { return std::cref(view.ActiveViewport()); });
    return viewport.and_then([&](std::reference_wrapper<const CRhinoViewport> held) {
        ON_Xform screen;
        const bool projected = held.get().VP().GetXform(ON::world_cs, ON::screen_cs, screen);
        CRhinoPickContext clipped = context;
        std::ranges::for_each(clipped.m_bSetClippingPlanes ? std::optional<CRhinoPickContext&>{clipped} : std::nullopt, [](CRhinoPickContext& current) { current.UpdateClippingPlanes(); });
        return projected ? pick_point(list, held, ON_2dPoint{screen * context.m_pick_line.from}, selection, clipped) : std::nullopt;
    });
}

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int {
    if (context.m_pick_style == CRhinoPickContext::point_pick) {
        const auto hit = pick(list, context, selection);
        if (!hit) {
            return 0;
        }
        CRhinoObjRef reference{&object, context};
        reference.SetSelectionPoint(hit->selection_point);
        reference.SetSelectionDepth(hit->selection_depth);
        reference.SetSelectionDistance(hit->selection_distance);
        picked.Append(reference);
        return 1;
    }
    const bool window = context.m_pick_style == CRhinoPickContext::window_pick;
    if (!window && context.m_pick_style != CRhinoPickContext::crossing_pick) {
        return 0;
    }
    const auto shown = borrowed(context.m_view).and_then([&](const CRhinoView& view) { return list.evaluation(view.ActiveViewport().RuntimeSerialNumber()); });
    Evaluation& evaluation = shown ? *shown : viewless(list, now);
    CRhinoPickContext clipped = context;
    if (clipped.m_bSetClippingPlanes) {
        clipped.UpdateClippingPlanes();
    }
    auto placed = selected(list, evaluation, selection)
                  | std::views::transform([](const Reader& reader) { return placed_parts(reader) | std::views::transform([reader](const ON_Xform& xform) { return std::pair{reader, xform}; }); })
                  | std::views::join;
    const auto picked_part = [&](const auto& placed_part) {
        const auto& [reader, xform] = placed_part;
        const auto local = placed_context(clipped, xform);
        if (!local) {
            return false;
        }
        const auto primitives = indices_of(reader.row().primitives);
        const auto crossed = [&](std::uint32_t primitive) {
            bool inside = false;
            return local->PickBox(bounds_of(reader, primitive), &inside) && (inside || pick_sample(reader, primitive, *local, xform, {}, {}, 1.0).has_value());
        };
        return window ? !primitives.empty() && std::ranges::all_of(primitives, crossed) : std::ranges::any_of(primitives, crossed);
    };
    const bool found = window ? placed.begin() != placed.end() && std::ranges::all_of(placed, picked_part) : std::ranges::any_of(placed, picked_part);
    if (!found) {
        return 0;
    }
    picked.Append(CRhinoObjRef{&object, context});
    return 1;
}

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const std::optional<const CRhinoDisplayPipeline&> pipeline = viewport.and_then([](const CRhinoViewport& held) { return borrowed<const CRhinoDisplayPipeline>(held.DisplayPipeline()); });
    return pipeline ? bounds_of(list, *pipeline, now) : list_bounds(list, viewless(list, now), viewport, now);
}

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox {
    return prepare_frame(list, pipeline, {}, now)
        .transform([&](Evaluation& evaluation) { return list_bounds(list, evaluation, borrowed(pipeline.GetRhinoVP()), evaluation.frame->at); })
        .value_or(ON_BoundingBox::EmptyBoundingBox);
}

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool {
    const auto viewport = borrowed<const CRhinoViewport>(CRhinoViewport::FromViewportId(context.m_snap_viewport_id)).or_else([&] {
        return borrowed<const CRhinoViewport>(context.m_view == nullptr ? nullptr : &context.m_view->ActiveViewport());
    });
    return viewport
        .and_then([&](const CRhinoViewport& active) {
            return list.evaluation(active.RuntimeSerialNumber()).or_else([&] -> std::optional<Evaluation&> {
                return borrowed(active.DisplayPipeline()).and_then(view_of).and_then([&](const View& view) -> std::optional<Evaluation&> { return prepare(list, view, now); });
            });
        })
        .transform([&](Evaluation& evaluation) {
            return std::ranges::count_if(selected(list, evaluation, selection), [&](const Reader& reader) {
                return std::ranges::count_if(placed_parts(reader), [&](const ON_Xform& transform) { return snap_parts(reader, object, context, event, transform); }) != 0;
            }) != 0;
        })
        .value_or(false);
}

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double> {
    const std::optional<Evaluation&> found = list.evaluation(viewport.RuntimeSerialNumber());
    return (part < list.rows->parts.size() ? found : std::nullopt).and_then([&](Evaluation& evaluation) -> std::optional<double> {
        const Reader reader{list, evaluation, part};
        const ON_Xform logical = ON_Xform::DiagonalTransformation(1.0 / evaluation.dpi, 1.0 / evaluation.dpi, 1.0);
        const std::optional<ON_Xform> device = reader.row().frame_kind == rasm_rhino_frame_kind_screen
                                                   ? cell_device_of(reader, viewport, port).transform([&logical](const ON_Xform& cell) { return logical * cell; })
                                                   : std::optional{evaluation.screen};
        const ON_BoundingBox box = device ? screen_box_of(reader, *device) : ON_BoundingBox::EmptyBoundingBox;
        const double extent = box.IsValid() ? std::max(box.m_max.x - box.m_min.x, box.m_max.y - box.m_min.y) : 0.0;
        return extent > 0.0 ? std::optional{extent} : std::nullopt;
    });
}

}
