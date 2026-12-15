#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Reach {
    Reader reader;
    double pixels;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICKING]

auto selected(List& list, Evaluation& evaluation, const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter([selection](const Reader& reader) { return is_selected(reader, selection) && !is_disabled(reader.list(), reader.part()); });
}

auto shown_in(List& list, const CRhinoViewport& viewport, std::optional<Clock::time_point> unseen = std::nullopt) -> std::optional<Evaluation&> {
    const auto held = list.evaluation(viewport.RuntimeSerialNumber());
    const auto renewed = [&](Clock::time_point at) {
        return borrowed(viewport.DisplayPipeline()).and_then(view_of).and_then([&](const View& view) -> std::optional<Evaluation&> { return prepare(list, view, at); });
    };
    const auto defined = held.and_then([](const Evaluation& evaluation) { return evaluation.refreshed.transform([](const Refresh_key& key) static { return key.values.lettering.defined; }); });
    return defined == list.defined ? held : held.transform([](const Evaluation& evaluation) { return evaluation.at; }).or_else([&] { return unseen; }).and_then(renewed);
}

auto placed_parts(const Reader& reader) {
    return std::views::indices(reader.placement().copies) | std::views::transform([&placement = reader.placement()](std::uint32_t copy) { return placement.frame.sized * copy_of(placement, copy); });
}

auto clipped_context(CRhinoPickContext context) -> CRhinoPickContext {
    const auto updated = [&] {
        context.UpdateClippingPlanes();
        return std::move(context);
    };
    return context.m_bSetClippingPlanes ? updated() : std::move(context);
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
            const ON_3dPoint origin = reader.placement().frame.origin;
            return distance <= pixels ? std::optional{Hit{
                                            .distance = distance / evaluation.dpi,
                                            .depth = 0.0,
                                            .origin = origin,
                                            .part = reader.part(),
                                            .selection_distance = distance / pixels,
                                            .selection_depth = 1.0,
                                            .selection_point = origin
                                        }}
                                      : std::nullopt;
        });
    };
    const auto model_hit = [&](const Reader& reader, const CRhinoPickContext& context, double pixels) {
        const Placement& placement = reader.placement();
        const auto near_copy = [&](std::uint32_t copy) -> std::optional<Hit> {
            const ON_Xform repeated = copy_of(placement, copy);
            Copy_pick picking{.world = context, .placed = placement.frame.sized * repeated};
            const auto sample = [&](std::uint32_t primitive) { return pick_sample(reader, primitive, picking, device, pointer, pixels); };
            const auto nearest = nearest_of(indices_of(reader.row().primitives), sample);
            return nearest.transform([&](const Pick_sample& picked) {
                const ON_3dPoint origin = placement.frame.xform * repeated * ON_3dPoint::Origin;
                return Hit{
                    .distance = picked.distance * pixels / evaluation.dpi,
                    .depth = camera ? -(*camera * origin).z : 0.0,
                    .origin = origin,
                    .part = reader.part(),
                    .selection_distance = picked.distance,
                    .selection_depth = picked.selection_depth,
                    .selection_point = picked.point ? picking.placed * *picked.point : origin
                };
            });
        };
        return nearest_of(std::views::indices(placement.copies), near_copy);
    };
    const auto in_screen = [](const Reach& reach) static { return reach.reader.row().frame_kind == rasm_rhino_frame_kind_screen; };
    const auto context_within = [&](double pixels) {
        const std::array edges{std::floor(pointer.x - pixels), std::floor(pointer.y - pixels), std::ceil(pointer.x + pixels), std::ceil(pointer.y + pixels)};
        return (chord ? pixels_of(edges) : std::nullopt).and_then([&](const ON_4iRect& box) -> std::optional<CRhinoPickContext> {
            CRhinoPickContext context = original;
            context.m_pick_line = pick_line;
            ON_Xform clip;
            return viewport.GetPickXform(box, clip) && context.m_pick_region.SetObjectToClipTransformation(clip) ? std::optional{std::move(context)} : std::nullopt;
        });
    };
    const auto near_parts = [&](std::span<const Reach> alike) {
        const double pixels = alike.front().pixels;
        const auto context = std::ranges::all_of(alike, in_screen) ? std::nullopt : context_within(pixels);
        return nearest_of(
            alike, [&](const Reach& reach) { return in_screen(reach) ? screen_hit(reach.reader, pixels) : context.and_then([&](const auto& held) { return model_hit(reach.reader, held, pixels); }); });
    };
    const auto parts =
        selected(list, evaluation, selection)
        | std::views::transform([&evaluation](const Reader& reader) { return Reach{.reader = reader, .pixels = std::max(style_of(reader, reader.row().style).pickbox_radius * evaluation.dpi, 1.0)}; })
        | std::views::filter([](const Reach& reach) static { return ON_IsValidPositiveNumber(reach.pixels); })
        | std::ranges::to<std::vector>();
    return nearest_of(parts | std::views::chunk_by([](const Reach& left, const Reach& right) static { return identical(left.pixels, right.pixels); }), near_parts);
}

auto pick_point(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, const CRhinoPickContext& original) -> std::optional<Hit> {
    const auto evaluation = pointer.IsValid() ? shown_in(list, viewport) : std::nullopt;
    return evaluation && ON_IsValidPositiveNumber(evaluation->dpi) ? pick_point(list, *evaluation, viewport, pointer, selection, original) : std::nullopt;
}

// --- [BOUNDS]

auto part_bounds(const Reader& reader, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const Placement& placement = reader.placement();
    const auto copies = placed_parts(reader);
    return std::ranges::fold_left(indices_of(reader.row().primitives), ON_BoundingBox::EmptyBoundingBox, [&](const ON_BoundingBox& joined, std::uint32_t primitive) {
        const ON_BoundingBox local = bounds_of(reader, primitive);
        const auto lettered = [&](const Look& look) { return std::optional{look.font_size * reader.evaluation().dpi}; };
        const auto height =
            !viewport ? std::nullopt
                      : reader.rows().primitives[primitive].shape.visit(Overloaded{
                            [&](const rasm_rhino_ruler& ruler) { return lettered(look_with(reader, ruler.label_style, placement.state, now)); },
                            [&](const rasm_rhino_label&) { return lettered(look_with(reader, reader.row().style, placement.state, now)); },
                            [](const One_of<rasm_rhino_geometry_primitive, rasm_rhino_place, rasm_rhino_sector, rasm_rhino_path, rasm_rhino_shape, rasm_rhino_image, rasm_rhino_uuid> auto&) static {
                                return std::optional<double>{};
                            }
                        });
        return std::ranges::fold_left(copies, joined, [&](ON_BoundingBox box, const ON_Xform& transform) {
            ON_BoundingBox placed = local;
            double pixels = 0.0;
            const auto joined_box = [&] {
                const double across = height && viewport->VP().GetWorldToScreenScale(placed.Center(), &pixels) && pixels > 0.0 ? *height / pixels : 0.0;
                const ON_3dVector reach{across, across, across};
                box.Union(ON_BoundingBox{placed.m_min - reach, placed.m_max + reach});
                return box;
            };
            return placed.IsValid() && placed.Transform(transform) ? joined_box() : box;
        });
    });
}

auto list_bounds(List& list, Evaluation& evaluation, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox {
    const bool hidden = magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_hidden);
    const auto measured = [&] {
        auto visible = indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t index) {
            return evaluation.placements[index].shown > 0.0 && !list.marked[index].hidden && list.rows->parts[index].frame_kind != rasm_rhino_frame_kind_screen && !list.rows->facts[index].in_cell;
        });
        return std::ranges::fold_left(visible, ON_BoundingBox::EmptyBoundingBox, [&](ON_BoundingBox box, std::uint32_t part) {
            box.Union(part_bounds(Reader{list, evaluation, part}, viewport, now));
            return box;
        });
    };
    const bool held = !list.rows->referencing && evaluation.viewport == (viewport ? viewport->RuntimeSerialNumber() : 0U);
    return hidden ? ON_BoundingBox::EmptyBoundingBox : held && evaluation.bounds ? *evaluation.bounds : held ? evaluation.bounds.emplace(measured()) : measured();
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
        const auto shown = borrowed(context.m_view).and_then([&](const CRhinoView& view) { return shown_in(list, view.ActiveViewport()); });
        Evaluation& evaluation = shown ? *shown : viewless(list, now);
        const CRhinoPickContext clipped = clipped_context(context);
        auto parts = selected(list, evaluation, selection);
        const auto matches = [window](auto&& range, auto test) { return window ? !std::ranges::empty(range) && std::ranges::all_of(range, test) : std::ranges::any_of(range, test); };
        const auto picked_copy = [&](const Reader& reader, const ON_Xform& placed) {
            Copy_pick picking{.world = clipped, .placed = placed};
            return matches(indices_of(reader.row().primitives), [&](std::uint32_t primitive) { return pick_sample(reader, primitive, picking, {}, {}, 1.0).has_value(); });
        };
        const bool found = matches(parts, [&](const Reader& reader) { return matches(placed_parts(reader), [&](const ON_Xform& xform) { return picked_copy(reader, xform); }); });
        return found ? std::optional{CRhinoObjRef{&object, context}} : std::nullopt;
    };
    const ON_PickType type = context.PickType();
    const auto hit = type == ON_PickType::PointPick ? pick(list, context, selection).transform(point) : type == ON_PickType::Unset ? std::nullopt : region(type);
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
    return viewport.and_then([&](const CRhinoViewport& active) { return shown_in(list, active, now); })
        .transform([&](Evaluation& evaluation) {
            return std::ranges::count_if(selected(list, evaluation, selection), [&](const Reader& reader) {
                return std::ranges::count_if(placed_parts(reader), [&](const ON_Xform& transform) { return snap_parts(reader, object, context, event, transform); }) != 0;
            }) != 0;
        })
        .value_or(false);
}

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double> {
    return (part < list.rows->parts.size() ? shown_in(list, viewport) : std::nullopt).and_then([&](Evaluation& evaluation) -> std::optional<double> {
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
