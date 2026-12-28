#include "primitives.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/insets/insets.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/text/candidates.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rulers.hpp"
#include "strokes.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_cache(Scene& state, const Reader& reader, std::uint32_t primitive, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline)
    -> void {
    Primitive_cache& built = reader.cache(primitive);
    const Primitive& row = reader.rows().primitives[primitive];
    const auto engine = borrowed(pipeline.Engine());
    const bool comparative = shown == viewport::Depth_test::Shown::behind && magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_xray);
    const auto halo = halo_of(style);
    const auto ramp = ramp_of(built, style);
    const auto gradient = built.fill ? std::nullopt : ramp;
    const auto tinted = [&](double along, const ON_3dPoint& point, const std::optional<ON_Color>& plain) {
        return gradient.transform([&](const Gradient& held) { return sample_gradient(held, along, point, style.opacity); }).or_else([&] { return plain; });
    };
    const auto first_stop = [&] {
        return gradient.and_then([&](const Gradient& held) {
            auto colors = held.stops | std::views::transform([&](const ON_ColorStop& stop) { return painted(stop.m_color, style.opacity); }) | std::views::join;
            const auto first = colors.begin();
            return first == colors.end() ? std::nullopt : std::optional{*first};
        });
    };
    const Layer base{.spread = 0.0F, .stroke = painted(style.stroke, style.opacity).or_else(first_stop), .accent = painted(style.ink, style.opacity)};
    const auto ruler = as<rhino_ruler>(row);
    const bool grid = ruler && magic_enum::enum_flags_test(ruler->flags, rhino_ruler_flags_grid);
    const Evaluation& evaluation = reader.evaluation();
    const bool placed = reader.source() == Source::current && evaluation.labeled && evaluation.labeled->refreshes == evaluation.refreshes;
    const auto marks = ruler ? std::optional<const Marks&>{placed ? built.marks : marks_of(reader, primitive, view, pipeline)} : std::nullopt;
    const auto ticks = marks && !marks->lines.empty() ? engine : std::nullopt;
    const bool layered = magic_enum::enum_flags_test(style.row.get().flags, rhino_style_flags_add) || gradient || built.strokes.size() > 1U || ticks;
    const auto heads_for = [&](const Stroke& stroke) { return heads_of(state, pipeline, stroke, style.extent * style.dpi); };
    const auto draw_grid = [&](CRhinoDisplayEngine& held, const Layer& layer) {
        const ON_Xform screen = view.device * pipeline.ModelTransform();
        const auto pointer = reader.pointer();
        const double diagonal = std::hypot(view.port.Width(), view.port.Height());
        const double pitch = std::max(ruler->tick_spacing * style.dpi, 1.0);
        std::ranges::for_each(std::views::zip(marks->lines, marks->major), [&](const auto& tick) {
            const auto& [line, major] = tick;
            const double radius = (major ? ruler->major_reach : ruler->minor_reach) * style.dpi;
            const float width = pixel_length(style, major ? style.width : ruler->minor_width) + layer.spread;
            std::ranges::for_each(major ? layer.stroke : layer.accent, [&](const ON_Color& color) {
                const auto fade_line = [&] {
                    const double length = ON_2dPoint{screen * line.from}.DistanceTo(ON_2dPoint{screen * line.to});
                    const double count = std::max(1.0, std::ceil(std::min(diagonal, length) / pitch));
                    const auto at = [&](std::size_t index) { return line.PointAt(static_cast<double>(index) / count); };
                    std::ranges::for_each(std::views::indices(static_cast<std::size_t>(count) + 1U) | std::views::transform(at) | std::views::pairwise, [&](const auto& ends) {
                        const auto& [from, to] = ends;
                        const ON_Line piece{from, to};
                        const double squared = pointer->DistanceToSquared(ON_2dPoint{screen * piece.PointAt(0.5)});
                        std::ranges::for_each(painted(color, std::exp(-squared / (radius * radius))), [&](const ON_Color& tint) { held.DrawLinesNoClip(1, &piece, tint, width); });
                    });
                };
                (pointer && radius > 0.0) ? fade_line() : held.DrawLinesNoClip(1, &line, color, width);
            });
        });
    };
    const auto draw_layer = [&](const Layer& layer) {
        const auto shaded = layer.spread == 0.0F ? gradient : std::nullopt;
        const auto draw_ticks = [&](CRhinoDisplayEngine& held) {
            const float thickness = pixel_length(style, style.width) + layer.spread;
            const auto draw_shaded = [&] {
                std::ranges::for_each(std::views::zip(marks->lines, marks->line_positions), [&](const auto& entry) {
                    const auto& [line, along] = entry;
                    std::ranges::for_each(tinted(along, line.from, std::nullopt), [&](const ON_Color& tint) { held.DrawLinesNoClip(1, &line, tint, thickness); });
                });
            };
            const auto draw_plain = [&] {
                std::ranges::for_each(layer.stroke, [&](const ON_Color& color) { held.DrawLinesNoClip(static_cast<int>(marks->lines.size()), marks->lines.data(), color, thickness); });
            };
            shaded ? draw_shaded() : draw_plain();
        };
        const auto draw_stroke_layer = [&](Stroke& stroke) {
            std::ranges::for_each(stroke.inked ? layer.accent : layer.stroke, [&](const ON_Color& color) {
                const Ink ink{.color = color, .spread = layer.spread, .halo = layered ? std::nullopt : halo, .gradient = shaded};
                std::ranges::for_each(shaft_of(stroke, heads_for(stroke)), [&](const Shaft_span& shaft) { draw_outline(state, stroke, shaft, ink, style, shown, view, pipeline); });
            });
        };
        const auto draw_paths = [&] {
            std::ranges::for_each(ticks, draw_ticks);
            std::ranges::for_each(built.strokes, draw_stroke_layer);
        };
        const auto draw_lattice = [&] { std::ranges::for_each(ticks, [&](CRhinoDisplayEngine& held) { draw_grid(held, layer); }); };
        grid ? draw_lattice() : draw_paths();
    };
    const auto region = !comparative ? borrowed(built.fill.get()) : std::nullopt;
    std::ranges::for_each(region, [&](const ON_Hatch&) { (built.hatch && engine) ? draw_hatch(pipeline, built, row, ramp, style, view) : draw_fill(pipeline, built, ramp, style); });
    const auto filled_marks = comparative ? std::nullopt : marks;
    std::ranges::for_each(filled_marks | std::views::transform([](const Marks& held) static { return std::span{held.cells}; }) | std::views::join, [&](const Ruler_cell& cell) {
        const ON_3dPoint center = 0.25 * (cell.corners[0] + cell.corners[1] + cell.corners[2] + cell.corners[3]);
        std::ranges::for_each(tinted(cell.along, center, base.stroke), [&](const ON_Color& color) {
            const auto paint = [&] { pipeline.DrawPolygon(cell.corners.data(), static_cast<int>(cell.corners.size()), color, true); };
            color.Alpha() > 0 ? draw_translucent(pipeline, paint) : paint();
        });
    });
    draw_layers(pipeline, layered ? halo : std::nullopt, base, draw_layer);
    std::ranges::for_each(built.strokes | std::views::filter([](const Stroke& stroke) static { return stroke.length.has_value(); }), [&](Stroke& stroke) {
        const auto heads = heads_for(stroke);
        std::ranges::for_each(std::views::zip(std::views::indices(2), heads, stroke.heads, stroke.head_caches), [&](auto&& entry) {
            auto&& [end, held, type, cache] = entry;
            const auto tint = held ? tinted(end, stroke.curve->PointAt(stroke.curve->Domain()[end]), stroke.inked ? base.accent : base.stroke) : std::nullopt;
            std::ranges::for_each(tint, [&](const ON_Color& color) {
                ON_Arrowhead arrowhead;
                arrowhead.SetArrowheadType(type);
                pipeline.DrawAnnotationArrowhead(arrowhead, held->transform, color, &cache);
            });
        });
    });
}

auto draw(Scene& state,
    const Reader& reader,
    std::uint32_t primitive,
    std::uint32_t copy,
    const Resolved_style& style,
    viewport::Depth_test::Shown shown,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> std::expected<void, values::Rhino_error> {
    Primitive_cache& built = reader.cache(primitive);
    return reader.rows().primitives[primitive].shape.visit(Overloaded{
        [&](const rhino_geometry_primitive& geometry) {
            draw_geometry(state, reader, geometry, primitive, style, shown, view, pipeline, live);
            return values::all();
        },
        [&](const rhino_label&) {
            const auto siblings = reader.rows().facts[reader.part()].primitives_on(copy);
            const bool backed = std::ranges::any_of(siblings, [&](std::uint32_t sibling) { return fills(reader.cache(sibling), style); });
            std::ranges::for_each(accepted(reader, primitive, Claim::label) | std::views::filter([copy](const Candidate& held) { return held.run == copy; }), [&](const Candidate& candidate) {
                const Run& run = *built.text->run;
                const ON_BoundingBox& box = candidate.anchor.box;
                const auto led = candidate.origin.and_then(
                    [&](const ON_2dPoint& origin) { return box.MinimumDistanceTo(ON_3dPoint{origin}) > style.row.get().gap * style.dpi ? painted(style.ink, 0.55 * style.opacity) : std::nullopt; });
                std::ranges::for_each(led, [&](const ON_Color& color) {
                    const ON_2fPoint from{*candidate.origin};
                    const ON_2fPoint to{ON_2dPoint{box.ClosestPoint(ON_3dPoint{*candidate.origin})}};
                    pipeline.Draw2dLine(from.x, from.y, to.x, to.y, color, static_cast<float>(style.dpi), RhinoDashStyle::Solid, false);
                });
                backed ? write(pipeline, run, candidate.anchor, style) : label(pipeline, run, candidate.anchor, style, reader.list().interaction.focused == reader.part(), reader.rows());
            });
            return values::all();
        },
        [&](const rhino_field& field) { return draw_effect(state, reader, field, style, shown, view, pipeline); },
        [&](const rhino_burst& burst) { return draw_effect(state, reader, burst, built.anchor, style, pipeline); },
        [&](const rhino_inset& inset) {
            return std::ranges::fold_left(accepted(reader, primitive, Claim::inset) | std::views::filter([copy](const Candidate& held) { return held.run == copy; }),
                values::all(),
                [&](std::expected<void, values::Rhino_error> prior, const Candidate& held) {
                    const auto drawn = draw_effect(state, reader, inset, held, style, view, pipeline);
                    return prior ? drawn : prior;
                });
        },
        [&](const rhino_image& image) {
            blit(reader.rows(), image, pipeline, rectangle_of(built.image_box(view.device * pipeline.ModelTransform(), style.dpi)), style);
            return values::all();
        },
        [&](const rhino_uuid& item) {
            std::ranges::for_each(object_of(document_of(view), item), [&](const CRhinoObject& object) {
                const ON_Xform placed = pipeline.ModelTransform();
                pipeline.DrawObject(&object, &placed, painted(style.stroke, style.opacity).value_or(ON_Color::UnsetColor));
            });
            return values::all();
        },
        [&](const rhino_picture& picture) {
            return live.transform([&](const List& list) { return draw_effect(state, reader, picture, primitive, style, shown, view, pipeline, list); }).value_or(values::all());
        },
        [](const rhino_place&) static -> std::expected<void, values::Rhino_error> { __builtin_verbose_trap("drawing", "points draw in batches"); },
        [&](const rhino_path& path) {
            const auto panel = panel_box_of(path, built, style, view.device * pipeline.ModelTransform());
            panel ? draw_panel(pipeline, rectangle_of(*panel), style, reader.rows()) : draw_cache(state, reader, primitive, style, shown, view, pipeline);
            return values::all();
        },
        [&](const values::One_of<rhino_sector, rhino_ruler, rhino_shape> auto&) {
            draw_cache(state, reader, primitive, style, shown, view, pipeline);
            return values::all();
        }
    });
}

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Resolved_style& style) -> void {
    const ON_Color clear{0, 0, 0, 255};
    const auto paint = [&](const Layer& layer) {
        const auto draw_points = [&](ERhinoPointStyle shape) {
            pipeline.DrawPoints(static_cast<int>(points.size()),
                points.data(),
                shape,
                layer.stroke.value_or(clear),
                layer.accent.value_or(clear),
                pixel_length(style, style.extent) + layer.spread,
                pixel_length(style, style.width) + layer.spread,
                std::max(pixel_length(style, style.inner) - layer.spread, 0.0F),
                style.row.get().point_rotation,
                true,
                false);
        };
        std::ranges::for_each(point_style(style, layer.stroke || layer.accent), draw_points);
    };
    draw_layers(pipeline, halo_of(style), {.spread = 0.0F, .stroke = painted(style.stroke, style.opacity), .accent = painted(style.fill, style.opacity)}, paint);
}

}
