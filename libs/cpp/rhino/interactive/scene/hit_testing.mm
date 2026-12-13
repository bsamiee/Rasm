#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <functional>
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
    const auto transform = [&] -> std::optional<CRhinoPickContext> {
        ON_Xform inverse = placed;
        const bool valid = inverse.IsValid() && inverse.Invert() && context.m_pick_line.Transform(inverse)
                           && context.m_pick_region.SetObjectToClipTransformation(context.m_pick_region.ObjectToClipTransformation() * placed);
        return (valid ? borrowed(&context) : std::nullopt).transform([&](CRhinoPickContext& local) {
            std::ranges::for_each(
                std::span{local.m_pick_region.m_clip_plane}.first(static_cast<std::size_t>(local.m_pick_region.m_clip_plane_count)), [&](ON_PlaneEquation& plane) { plane.Transform(inverse); });
            local.m_bSetClippingPlanes = false;
            local.m_model_xform = original.m_bModelXformIsIdentity ? placed : original.m_model_xform * placed;
            local.m_bModelXformIsIdentity = local.m_model_xform.IsIdentity();
            local.m_model_xform_det = local.m_model_xform.Determinant();
            return local;
        });
    };
    return placed.IsIdentity() ? std::optional{context} : transform();
}

auto placed_parts(const Reader& reader) {
    return std::views::indices(reader.placement().copies) | std::views::transform([&placement = reader.placement()](std::uint32_t copy) { return placement.sized * copy_of(placement, copy); });
}

auto pick_rectangle(ON_2dPoint pointer, double radius) -> std::optional<ON_4iRect> {
    const double left = std::floor(pointer.x - radius);
    const double top = std::floor(pointer.y - radius);
    const double right = std::ceil(pointer.x + radius);
    const double bottom = std::ceil(pointer.y + radius);
    constexpr auto maximum = static_cast<double>(std::numeric_limits<int>::max());
    constexpr auto minimum = static_cast<double>(std::numeric_limits<int>::min());
    return left >= minimum && top >= minimum && right <= maximum && bottom <= maximum && right - left <= maximum && bottom - top <= maximum
               ? std::optional{ON_4iRect{static_cast<int>(left), static_cast<int>(top), static_cast<int>(right), static_cast<int>(bottom)}}
               : std::nullopt;
}

auto clipped_context(CRhinoPickContext context) -> CRhinoPickContext {
    std::ranges::for_each(context.m_bSetClippingPlanes ? borrowed(&context) : std::nullopt, [](CRhinoPickContext& clipped) { clipped.UpdateClippingPlanes(); });
    return context;
}

auto pick_point(List& list, Evaluation& evaluation, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, const CRhinoPickContext& original) -> std::optional<Hit> {
    const auto projection = [&](ON::coordinate_system system) -> std::optional<ON_Xform> {
        ON_Xform transform;
        return viewport.VP().GetXform(ON::world_cs, system, transform) ? std::optional{transform} : std::nullopt;
    };
    const auto device = projection(ON::screen_cs);
    const auto camera = projection(ON::camera_cs);
    ON_Line pick_line;
    const bool chord = viewport.VP().GetFrustumLine(pointer.x, pointer.y, pick_line);
    const auto screen_hit = [&](const Reader& reader, double pixels) {
        return cell_device_of(reader, viewport, selection.port).and_then([&](const ON_Xform& transform) -> std::optional<Hit> {
            const ON_BoundingBox box = screen_box_of(reader, transform);
            const double distance = box.IsValid() ? box.MinimumDistanceTo(ON_3dPoint{pointer}) : std::numeric_limits<double>::infinity();
            const ON_3dPoint origin = reader.placement().origin;
            return distance <= pixels ? std::optional{Hit{
                                            .distance = distance / evaluation.dpi,
                                            .depth = 0.0,
                                            .origin = origin,
                                            .part = reader.part(),
                                            .selection_distance = distance / pixels,
                                            .selection_depth = 1.0,
                                            .selection_point = origin,
                                        }}
                                      : std::nullopt;
        });
    };
    const auto model_hit = [&](const Reader& reader, const CRhinoPickContext& context, double pixels) {
        const Placement& placement = reader.placement();
        const auto near_copy = [&](std::uint32_t copy) -> std::optional<Hit> {
            const ON_Xform repeated = copy_of(placement, copy);
            const ON_Xform placed = placement.sized * repeated;
            const auto local = placed_context(context, placed);
            const auto sample = [&](std::uint32_t primitive) { return pick_sample(reader, primitive, *local, placed, device, pointer, pixels); };
            const auto nearest = local ? nearest_of(indices_of(reader.row().primitives), sample) : std::nullopt;
            return nearest.transform([&](const Pick_sample& picked) {
                const ON_3dPoint origin = placement.xform * repeated * ON_3dPoint::Origin;
                return Hit{
                    .distance = picked.distance * pixels / evaluation.dpi,
                    .depth = camera ? -(*camera * origin).z : 0.0,
                    .origin = origin,
                    .part = reader.part(),
                    .selection_distance = picked.distance,
                    .selection_depth = picked.selection_depth,
                    .selection_point = picked.point ? placed * *picked.point : origin,
                };
            });
        };
        return nearest_of(std::views::indices(placement.copies), near_copy);
    };
    const auto near_part = [&](const Reader& reader) -> std::optional<Hit> {
        const double radius = style_of(reader, reader.row().style).pickbox_radius;
        const double pixels = std::max(radius * evaluation.dpi, 1.0);
        const auto model = [&](const ON_4iRect& box) -> std::optional<Hit> {
            CRhinoPickContext context = original;
            context.m_pick_line = pick_line;
            ON_Xform clip;
            return viewport.GetPickXform(box, clip) && context.m_pick_region.SetObjectToClipTransformation(clip) ? model_hit(reader, context, pixels) : std::nullopt;
        };
        return !ON_IsValidPositiveNumber(pixels)                         ? std::nullopt
               : reader.row().frame_kind == rasm_rhino_frame_kind_screen ? screen_hit(reader, pixels)
               : chord                                                   ? pick_rectangle(pointer, pixels).and_then(model)
                                                                         : std::nullopt;
    };
    return nearest_of(selected(list, evaluation, selection), near_part);
}

auto pick_point(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, const CRhinoPickContext& original) -> std::optional<Hit> {
    const auto evaluation = pointer.IsValid() ? list.evaluation(viewport.RuntimeSerialNumber()) : std::nullopt;
    return evaluation && ON_IsValidPositiveNumber(evaluation->dpi) ? pick_point(list, *evaluation, viewport, pointer, selection, original) : std::nullopt;
}

// --- [BOUNDS]

auto part_bounds(const Reader& reader, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const auto copies = placed_parts(reader);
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
    context.m_pick_mode = viewport.DisplayModeIsShaded() ? CRhinoPickContext::shaded_pick : CRhinoPickContext::wireframe_pick;
    context.UpdateClippingPlanes();
    return pick_point(list, viewport, pointer, selection, context);
}

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit> {
    return borrowed(context.m_view).and_then([&](const CRhinoView& view) {
        const CRhinoViewport& viewport = view.ActiveViewport();
        ON_Xform screen;
        return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen) ? pick_point(list, viewport, ON_2dPoint{screen * context.m_pick_line.from}, selection, clipped_context(context))
                                                                           : std::nullopt;
    });
}

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int {
    const auto point = [&](const Hit& hit) {
        CRhinoObjRef reference{&object, context};
        reference.SetSelectionPoint(hit.selection_point);
        reference.SetSelectionDepth(hit.selection_depth);
        reference.SetSelectionDistance(hit.selection_distance);
        return reference;
    };
    const auto region = [&](ON_PickType type) -> std::optional<CRhinoObjRef> {
        const bool window = type == ON_PickType::WindowPick;
        const auto shown = borrowed(context.m_view).and_then([&](const CRhinoView& view) { return list.evaluation(view.ActiveViewport().RuntimeSerialNumber()); });
        Evaluation& evaluation = shown ? *shown : viewless(list, now);
        const CRhinoPickContext clipped = clipped_context(context);
        auto parts = selected(list, evaluation, selection);
        const auto matches = [window](auto&& range, auto test) { return window ? !std::ranges::empty(range) && std::ranges::all_of(range, test) : std::ranges::any_of(range, test); };
        const auto picked_copy = [&](const Reader& reader, const ON_Xform& xform) {
            const auto local = placed_context(clipped, xform);
            return local && matches(indices_of(reader.row().primitives), [&](std::uint32_t primitive) {
                bool inside = false;
                return local->PickBox(bounds_of(reader, primitive), &inside) && (inside || pick_sample(reader, primitive, *local, xform, {}, {}, 1.0).has_value());
            });
        };
        const bool found = matches(parts, [&](const Reader& reader) { return matches(placed_parts(reader), [&](const ON_Xform& xform) { return picked_copy(reader, xform); }); });
        return found ? std::optional{CRhinoObjRef{&object, context}} : std::nullopt;
    };
    const auto hit = [&] -> std::optional<CRhinoObjRef> {
        switch (const auto type = context.PickType()) {
        case ON_PickType::Unset:
            return std::nullopt;
        case ON_PickType::PointPick:
            return pick(list, context, selection).transform(point);
        case ON_PickType::WindowPick:
        case ON_PickType::CrossingPick:
            return region(type);
        }
        unreachable_enumerator();
    }();
    std::ranges::for_each(hit, [&](const CRhinoObjRef& reference) { picked.Append(reference); });
    return static_cast<int>(hit.has_value());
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
