#import <Metal/MTLLibrary.h>
#import <Metal/MTLTexture.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/geometry.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t hsva = 4U;

static_assert(std::extent_v<decltype(rhino_style::states)> == magic_enum::enum_count<rhino_style_state>());

// --- [MODELS] --------------------------------------------------------------------------

struct Input_row {
    rhino_input_kind kind;
    auto (*check)(const Rows& rows, const rhino_input& input) -> std::expected<void, values::Rhino_error>;
};

struct Pool_column {
    rhino_display_pool pool;
    auto (*copy)(const rhino_display_list& list, Rows& rows) -> std::expected<void, values::Rhino_error>;
    auto (*validate)(const Rows& rows) -> std::expected<void, Refusal>;
};

struct Shape_row {
    rhino_primitive_kind kind;
    auto (*decode)(const rhino_primitive& raw) -> Primitive;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

auto within(std::size_t size, std::uint32_t index) -> std::expected<void, values::Rhino_error> { return values::require(index < size, values::Rhino_error::out_of_range); }

auto within(std::size_t size, rhino_range range) -> std::expected<void, values::Rhino_error> { return values::require(holds(size, range), values::Rhino_error::out_of_range); }

auto within(std::size_t size, rhino_range range, std::uint32_t step) -> std::expected<void, values::Rhino_error> {
    return within(size, range).and_then([range, step] { return values::require(range.count % step == 0U, values::Rhino_error::invalid); });
}

auto either(std::size_t size, rhino_range range, std::uint32_t count) -> std::expected<void, values::Rhino_error> {
    return within(size, range).and_then([range, count] { return values::require(range.count == 0U || range.count == count, values::Rhino_error::invalid); });
}

auto check_style(const Rows& rows, std::uint32_t style) -> std::expected<void, values::Rhino_error> { return within(rows.alternate == 0U ? rows.styles.size() : std::size_t{rows.alternate}, style); }

auto check(const rhino_scale_curve& curve) -> std::expected<void, values::Rhino_error> {
    return values::enumerator_of(curve.kind).and_then([&curve](rhino_scale_curve_kind kind) {
        const bool stated =
            kind == rhino_scale_curve_kind_linear || kind == rhino_scale_curve_kind_logarithmic || (std::isnormal(curve.parameter) && (curve.parameter > 0.0 || kind == rhino_scale_curve_kind_power));
        return values::require(stated, values::Rhino_error::invalid);
    });
}

auto check(const Rows& rows, const rhino_component& component) -> std::expected<void, values::Rhino_error> {
    return values::all(either(rows.scalars.size(), component.rest, 1U),
        within(rows.landmarks.size(), component.landmarks),
        within(rows.formats.size(), component.format),
        values::flag_set_of(component.flags),
        check(component.curve),
        values::require(std::isfinite(component.whole), values::Rhino_error::invalid),
        values::require(!scale_of(component).mirrored || (component.range.t0 >= 0.0 && component.range.t1 >= component.range.t0), values::Rhino_error::invalid));
}

auto check(const Rows&, const rhino_landmark& landmark) -> std::expected<void, values::Rhino_error> { return values::require(std::isfinite(landmark.at), values::Rhino_error::invalid); }

auto check(const Rows&, const rhino_piece& piece) -> std::expected<void, values::Rhino_error> {
    return values::all(values::positive(piece.radix), values::require(piece.padding >= 0, values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_format& format) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.texts.size(), format.items),
        within(rows.pieces.size(), format.pieces),
        values::enumerator_of(format.kind),
        from_unsigned<&ON_DimStyle::AngleFormatFromUnsigned>(format.angle),
        values::require(format.dimension >= 0 && std::cmp_less_equal(format.dimension, coordinates), values::Rhino_error::invalid),
        values::require(std::isnormal(format.factor), values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_graduation& graduation) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.scalars.size(), graduation.marks),
        within(rows.formats.size(), graduation.format),
        graduation.marks.count != 0U ? std::expected<double, values::Rhino_error>{graduation.step} : values::positive(graduation.step));
}

auto check(const Rows& rows, const rhino_stop& stop) -> std::expected<void, values::Rhino_error> { return either(rows.scalars.size(), stop.color_components, hsva); }

auto check(const Rows& rows, const rhino_inset_layer& layer) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.objects.size(), layer.objects), within(rows.inset_geometry.size(), layer.geometry));
}

auto check(const Rows& rows, std::uint32_t geometry) -> std::expected<void, values::Rhino_error> {
    return within(rows.geometries.size(), geometry).and_then([&rows, geometry] {
        const bool supported = rows.geometries[geometry].visit(
            []<typename Shape>(const std::shared_ptr<const Shape>&) static { return values::One_of<Shape, ON_Curve, ON_PointCloud, ON_Mesh, ON_Brep, ON_Surface, ON_SubD>; });
        return values::require(supported, values::Rhino_error::unsupported);
    });
}

auto check(const Rows& rows, const rhino_paint& paint) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.stops.size(), paint.stops), either(rows.scalars.size(), paint.color_components, hsva));
}

auto check(const Rows& rows, const rhino_state_style& surface) -> std::expected<void, values::Rhino_error> {
    const auto length = [](double value) { return values::require(std::isfinite(value) && value >= 0.0, values::Rhino_error::invalid); };
    return values::all(check(rows, surface.fill),
        check(rows, surface.stroke),
        check(rows, surface.ink),
        check(rows, surface.halo),
        values::require(surface.font <= rows.fonts.size(), values::Rhino_error::out_of_range),
        transition_of(surface.transition),
        values::each(surface.corners, length),
        length(surface.halo_width),
        length(surface.dash_on),
        length(surface.dash_off));
}

auto check(const Rows& rows, const rhino_style& style) -> std::expected<void, values::Rhino_error> {
    return values::all(check(rows, style.preview),
        within(rows.fonts.size(), style.font),
        point_styles.decode(style.point_style),
        values::flag_set_of(style.flags),
        values::require(!magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper)
                            || (style.taper_position >= 0.0F && style.taper_position <= 1.0F && style.taper_thickness >= 0.0F && style.end_thickness >= 0.0F && std::isfinite(style.taper_thickness)
                                && std::isfinite(style.end_thickness)),
            values::Rhino_error::invalid),
        values::enumerator_of(style.reveal),
        values::require(style.approach.t0 >= 0.0 && style.approach.t1 >= style.approach.t0 && std::isfinite(style.approach.t1) && std::isfinite(style.cover), values::Rhino_error::invalid),
        values::require(style.occluded_dash.t0 >= 0.0 && style.occluded_dash.t1 >= 0.0 && std::isfinite(style.occluded_dash.t0) && std::isfinite(style.occluded_dash.t1), values::Rhino_error::invalid),
        transition_of(style.leave),
        values::each(style.states, [&rows](const rhino_state_style& surface) { return check(rows, surface); }));
}

auto check(const Rows& rows, const rhino_gradient& gradient) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.stops.size(), gradient.stops), values::enumerator_of(static_cast<ON_GradientType>(gradient.type)));
}

auto check(const Rows& rows, const rhino_readout_run& run) -> std::expected<void, values::Rhino_error> {
    return values::all(either(rows.fonts.size(), run.font, 1U), either(rows.components.size(), run.field, 1U))
        .and_then([&run] { return values::enumerator_of(run.kind); })
        .and_then([&rows, &run](rhino_readout_kind kind) { return kind == rhino_readout_kind_value ? within(rows.formats.size(), run.format) : std::expected<void, values::Rhino_error>{}; });
}

auto check(const Rows&, const rhino_label_place& place) -> std::expected<void, values::Rhino_error> {
    return values::all(from_unsigned<&ON::TextHorizontalAlignmentFromUnsigned>(place.horizontal),
        from_unsigned<&ON::TextVerticalAlignmentFromUnsigned>(place.vertical),
        values::require(std::isfinite(place.cost), values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_rail& rail) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.scalars.size(), rail.places, coordinates), values::flag_set_of(rail.flags), check(rail.curve)).and_then([&rows, &rail] {
        return rail.places.count != 0U ? values::require(rail.places.count >= pair * coordinates && rail.degree >= 1, values::Rhino_error::invalid)
                                       : within(rows.geometries.size(), rail.geometry).and_then([&rows, &rail] {
                                             return values::require(as<ON_Curve>(rows.geometries[rail.geometry]).has_value(), values::Rhino_error::mismatched);
                                         });
    });
}

auto check(const Rows& rows, const rhino_motion& motion) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.scalars.size(), motion.spans, pair),
        within(rows.components.size(), motion.components),
        values::require(motion.spans.count == 0U || motion.spans.count == pair * motion.components.count, values::Rhino_error::invalid),
        values::require(motion.components.count != 0U && motion.axes < (1U << coordinates), values::Rhino_error::invalid),
        values::plane_of(motion.plane),
        values::flag_set_of(motion.flags),
        values::enumerator_of(motion.kind).and_then([&rows, &motion](rhino_motion_kind kind) {
            return rides(motion) ? within(rows.rails.size(), motion.rail)
                                 : values::require(std::cmp_less_equal(std::popcount(motion.axes), motion.components.count) || (kind == rhino_motion_kind_scale && motion.components.count == 1U),
                                       values::Rhino_error::invalid);
        }));
}

auto check(const Rows& rows, const rhino_join& join) -> std::expected<void, values::Rhino_error> { return within(rows.components.size(), join.component); }

auto check(const Rows& rows, const rhino_constraint& constraint) -> std::expected<void, values::Rhino_error> {
    return values::enumerator_of(constraint.kind).and_then([&rows, &constraint](rhino_constraint_kind kind) {
        return kind == rhino_constraint_kind_geometry ? within(rows.geometries.size(), constraint.data.geometry) : std::expected<void, values::Rhino_error>{};
    });
}

auto check(const Rows& rows, const rhino_snap_curve& curve) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.rails.size(), curve.rail), values::enumerator_of(curve.extent), values::flag_set_of(curve.flags), values::flag_set_of(curve.inference));
}

auto check(const Rows& rows, const rhino_drag& drag) -> std::expected<void, values::Rhino_error> {
    const std::size_t scalars = rows.scalars.size();
    return values::all(check(rows, drag.constraint),
        either(scalars, drag.base, coordinates),
        either(scalars, drag.distance, 1U),
        within(rows.motions.size(), drag.motions),
        within(rows.joins.size(), drag.joins),
        within(scalars, drag.snap_points, coordinates),
        within(rows.snap_curves.size(), drag.snap_curves),
        within(scalars, drag.construction_points, coordinates),
        within(rows.objects.size(), drag.previews),
        either(rows.components.size(), drag.pressure, 1U),
        values::flag_set_of(drag.flags));
}

constexpr std::array inputs{
    Input_row{.kind = rhino_input_kind_passive, .check = [](const Rows&, const rhino_input&) static -> std::expected<void, values::Rhino_error> { return {}; }},
    Input_row{.kind = rhino_input_kind_press, .check = [](const Rows&, const rhino_input&) static -> std::expected<void, values::Rhino_error> { return {}; }},
    Input_row{.kind = rhino_input_kind_choose, .check = [](const Rows& rows, const rhino_input& input) static { return within(rows.components.size(), input.component); }},
    Input_row{.kind = rhino_input_kind_hold, .check = [](const Rows& rows, const rhino_input& input) static { return within(rows.drags.size(), input.drag); }},
    Input_row{
        .kind = rhino_input_kind_enclose,
        .check = [](const Rows&, const rhino_input& input) static { return values::require(input.places.count == coordinates * input.joins.count, values::Rhino_error::invalid); }
    },
    Input_row{.kind = rhino_input_kind_carry, .check = [](const Rows& rows, const rhino_input& input) static { return check_style(rows, input.candidate_style); }}
};
static_assert(indexed(inputs, &Input_row::kind));

auto check(const Rows& rows, const rhino_input& input) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.joins.size(), input.joins), within(rows.scalars.size(), input.places, coordinates))
        .and_then([&input] { return values::enumerator_of(input.kind); })
        .and_then([&rows, &input](rhino_input_kind kind) { return inputs[std::to_underlying(kind)].check(rows, input); });
}

auto check(const Rows& rows, const rhino_path& path) -> std::expected<void, values::Rhino_error> {
    const std::size_t scalars = rows.scalars.size();
    const bool sampled = path.samples.count != 0U;
    return values::all(within(scalars, path.places, coordinates),
        within(scalars, path.samples),
        either(scalars, path.spans, pair * pair),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.start_arrow),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.end_arrow),
        values::flag_set_of(path.flags),
        values::require(path.degree >= 1 && (sampled ? path.places.count == 0U && path.samples.count >= pair && path.spans.count == pair * pair : path.places.count >= pair * coordinates),
            values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_ruler& ruler) -> std::expected<void, values::Rhino_error> {
    return values::all(
        magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) ? values::plane_of(ruler.plane).transform([](const ON_Plane&) {}) : std::expected<void, values::Rhino_error>{},
        either(rows.components.size(), ruler.component, 1U),
        values::require(
            !magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_grid)
                || (magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) && ON_Interval{ruler.across.t0, ruler.across.t1}.IsIncreasing() && std::isfinite(ruler.minor_width)
                    && ruler.minor_width > 0.0 && std::isfinite(ruler.major_reach) && ruler.major_reach > 0.0 && std::isfinite(ruler.minor_reach) && ruler.minor_reach > 0.0),
            values::Rhino_error::invalid),
        within(rows.graduations.size(), ruler.graduations),
        within(rows.rails.size(), ruler.rail),
        check_style(rows, ruler.label_style),
        values::positive(ruler.spacing),
        values::positive(ruler.tick_spacing),
        values::require(
            ruler.reach >= 0.0 && ruler.length >= 0.0 && ruler.strength >= 0.0 && ruler.strength <= 1.0 && std::isfinite(ruler.reach) && std::isfinite(ruler.length), values::Rhino_error::invalid),
        values::flag_set_of(ruler.flags));
}

auto check(const rhino_shape& shape) -> std::expected<void, values::Rhino_error> {
    const rhino_sweep& sweep = shape.sweep;
    const auto lines = [](std::int32_t count) { return count >= 0 && count != 1; };
    return values::all(values::enumerator_of(shape.kind),
        values::flag_set_of(shape.flags),
        values::require(lines(sweep.latitudes) && lines(sweep.longitudes) && sweep.latitude_highlight >= 0 && sweep.longitude_highlight >= 0, values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_label& label) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.readout_runs.size(), label.readout),
        either(rows.scalars.size(), label.along, coordinates),
        either(rows.rails.size(), label.rail, 1U),
        within(rows.label_places.size(), label.places),
        values::require(label.places.count != 0U && !std::isnan(label.most), values::Rhino_error::invalid),
        values::flag_set_of(label.flags));
}

auto check(const Rows& rows, const Primitive& primitive) -> std::expected<void, values::Rhino_error> {
    return values::all(either(rows.gradients.size(), primitive.fill, 1U),
        values::require(primitive.hatch_pitch >= 0.0 && std::isfinite(primitive.hatch_pitch) && std::isfinite(primitive.hatch_angle), values::Rhino_error::invalid))
        .and_then([&rows, &primitive] -> std::expected<void, values::Rhino_error> {
            return primitive.shape.visit(values::Overloaded{
                [&rows](const rhino_geometry_primitive& geometry) {
                    return values::all(within(rows.geometries.size(), geometry.geometry),
                        values::enumerator_of(geometry.display),
                        values::enumerator_of(geometry.lighting),
                        values::require(geometry.gloss >= 0.0F && geometry.gloss <= 1.0F, values::Rhino_error::out_of_range),
                        values::require(geometry.display != rhino_geometry_display_features || (geometry.feature_angle > 0.0 && geometry.feature_angle <= ON_PI), values::Rhino_error::out_of_range));
                },
                [](const values::One_of<rhino_place, rhino_image, rhino_uuid> auto&) -> std::expected<void, values::Rhino_error> { return {}; },
                [](const rhino_sector& sector) {
                    return values::all(
                        values::plane_of(sector.plane), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.start_arrow), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.end_arrow));
                },
                [&rows](const rhino_path& path) { return check(rows, path); },
                [&rows](const rhino_ruler& ruler) { return check(rows, ruler); },
                [](const rhino_shape& shape) { return check(shape); },
                [&rows](const rhino_field& field) {
                    return values::all(values::plane_of(field.plane),
                        within(rows.scalars.size(), field.scalars),
                        values::require(field.program != nullptr && [(__bridge id<MTLFunction>)field.program functionType] == MTLFunctionTypeFragment && std::isfinite(field.right - field.left)
                                            && std::isfinite(field.top - field.bottom) && std::islessgreater(field.right, field.left) && std::islessgreater(field.top, field.bottom),
                            values::Rhino_error::invalid));
                },
                [](const rhino_burst& burst) { return values::require(burst.count != 0U && std::isfinite(burst.span) && burst.span > 0.0, values::Rhino_error::invalid); },
                [&rows](const rhino_inset& inset) {
                    const auto surface = (__bridge id<MTLTexture>)inset.texture;
                    const bool bitmap = inset.image != rhino_handle{};
                    const bool annotations = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_annotations);
                    const bool picture = surface != nil || (bitmap && !annotations);
                    const bool readable = surface == nil
                                          || (surface.textureType == MTLTextureType2D && !surface.framebufferOnly && surface.storageMode != MTLStorageModeMemoryless
                                              && (surface.usage == MTLTextureUsageUnknown || (surface.usage & MTLTextureUsageShaderRead) != 0U));
                    const bool model = inset.objects.count != 0U || inset.layers.count != 0U || inset.geometry.count != 0U || inset.section.count != 0U || inset.edge.count != 0U
                                       || inset.camera_axes.count != 0U || magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_selection) || !ON_UuidIsNil(std::bit_cast<ON_UUID>(inset.mode))
                                       || !ON_UuidIsNil(std::bit_cast<ON_UUID>(inset.viewport));
                    const auto outline = [&] {
                        return within(rows.geometries.size(), inset.clip - 1U).and_then([&] {
                            const auto curve = inset_clip(rows, inset);
                            ON_BoundingBox bounds;
                            return values::require(curve && curve->IsClosed() && curve->IsInPlane(ON_xy_plane) && curve->GetTightBoundingBox(bounds) && bounds.m_min.x >= 0.0 && bounds.m_min.y >= 0.0
                                                       && bounds.m_max.x <= 1.0 && bounds.m_max.y <= 1.0,
                                values::Rhino_error::invalid);
                        });
                    };
                    return values::all(within(rows.label_places.size(), inset.places),
                        within(rows.objects.size(), inset.objects),
                        within(rows.inset_geometry.size(), inset.geometry),
                        within(rows.inset_layers.size(), inset.layers),
                        either(rows.scalars.size(), inset.anchor, coordinates),
                        either(rows.scalars.size(), inset.edge, coordinates),
                        either(rows.scalars.size(), inset.camera_axes, pair * coordinates),
                        values::require(inset.camera_axes.count == 0U || inset.edge.count == 0U, values::Rhino_error::mismatched),
                        within(rows.scalars.size(), inset.section),
                        values::require(
                            inset.section.count % (pair * coordinates) == 0U && inset.section.count / (pair * coordinates) <= static_cast<std::uint32_t>(ON_ClippingRegion::max_clip_plane_count),
                            values::Rhino_error::out_of_range),
                        inset.clip == 0U ? std::expected<void, values::Rhino_error>{} : outline(),
                        values::require(readable && (surface == nil || !bitmap) && (!annotations || bitmap) && !(picture && model), values::Rhino_error::mismatched),
                        values::require(
                            inset.filter <= rhino_inset_filter_linear && (inset.flags == rhino_inset_flags_none || magic_enum::enum_flags_contains(inset.flags)), values::Rhino_error::invalid),
                        values::require(ON_Interval::ZeroToOne.Includes(inset.sample.x) && ON_Interval::ZeroToOne.Includes(inset.sample.y), values::Rhino_error::out_of_range));
                },
                [&rows](const rhino_label& label) { return check(rows, label); }
            });
        });
}

auto check(const Rows& rows, const rhino_part& part) -> std::expected<void, values::Rhino_error> {
    return values::all(check(rows, part.input),
        within(rows.primitives.size(), part.primitives),
        within(rows.motions.size(), part.motions),
        within(rows.readout_runs.size(), part.readout),
        either(rows.components.size(), part.step, 1U),
        either(rows.components.size(), part.scroll, 1U),
        values::require(part.secondary.count <= 1U && part.click.count <= 1U, values::Rhino_error::invalid),
        within(rows.parts.size(), part.group),
        within(rows.parts.size(), part.negative_y),
        within(rows.parts.size(), part.positive_y),
        check_style(rows, part.style),
        check_style(rows, part.readout_style),
        values::plane_of(part.frame),
        values::flag_set_of(part.flags),
        values::enumerator_of(part.frame_kind));
}

auto check(const Rows&, double value) -> std::expected<void, values::Rhino_error> { return values::require(std::isfinite(value), values::Rhino_error::invalid); }

auto check(const Rows& rows) -> std::expected<void, Refusal> {
    return values::require(rows.values.size() == rows.components.size(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_values))
        .and_then([&rows] {
            return values::require(rows.alternate == 0U || rows.styles.size() == pair * std::size_t{rows.alternate}, values::Rhino_error::invalid)
                .and_then([&rows] { return values::positive(rows.scale).transform([](double) static {}); })
                .transform_error(refused_in(rhino_display_pool_styles));
        })
        .and_then([&rows] { return either(rows.components.size(), rows.frame, plane_components).transform_error(refused_in(rhino_display_pool_components, rows.frame.first)); })
        .and_then([&rows] { return values::flag_set_of(rows.presence).transform([](auto) static {}).transform_error(refused_in(rhino_display_pool_parts)); });
}

template <rhino_display_pool Pool, auto Column>
auto validate(const Rows& rows) -> std::expected<void, Refusal> {
    const values::Overloaded each{
        [&rows]<typename Row>(
            const std::vector<Row>& pool) { return values::each(indices_of(pool), [&rows, &pool](std::uint32_t row) { return check(rows, pool[row]).transform_error(refused_in(Pool, row)); }); },
        []<values::One_of<rhino_operation, rhino_scalar, rhino_range, ON_UUID> Row>(const std::vector<Row>&) static -> std::expected<void, Refusal> { return {}; }
    };
    return each(rows.*Column);
}

auto check_images(const decltype(viewport::Displays::drawings)& drawings, Rows rows) -> std::expected<Rows, Refusal> {
    const auto retain = [&](rhino_handle image, bool bitmap) -> std::expected<void, values::Rhino_error> {
        const auto check = [bitmap](const viewport::Drawing& drawing) {
            return drawing.visit(values::Overloaded{
                [](const viewport::Bitmap&) static -> std::expected<void, values::Rhino_error> { return {}; },
                [bitmap](const viewport::Path&) { return values::require(!bitmap, values::Rhino_error::mismatched); }
            });
        };
        const auto owned = rows.drawing(image);
        return image == rhino_handle{} ? std::expected<void, values::Rhino_error>{}
               : owned ? check(*owned)
                       : drawings.find(image).and_then(
                             [&](const std::shared_ptr<viewport::Drawing>& drawing) { return check(*drawing).transform([&] { rows.drawings.try_emplace(Rows::drawing_key(image), drawing); }); });
    };
    const auto style = [&](std::uint32_t row) { return retain(rows.styles[row].shadow.image, true).transform_error(refused_in(rhino_display_pool_styles, row)); };
    const auto primitive = [&](std::uint32_t row) {
        const Primitive& drawn = rows.primitives[row];
        const auto image = as<rhino_image>(drawn);
        return (image ? values::require(image->image != rhino_handle{}, values::Rhino_error::missing).and_then([&] { return retain(image->image, false); })
                      : retain(as<rhino_inset>(drawn).transform(&rhino_inset::image).value_or(rhino_handle{}), true))
            .transform_error(refused_in(rhino_display_pool_primitives, row));
    };
    return values::each(indices_of(rows.styles), style).and_then([&] { return values::each(indices_of(rows.primitives), primitive); }).transform([&rows] { return std::move(rows); });
}

// --- [POOLS]

template <rhino_display_pool Pool, auto Column, typename Element = std::ranges::range_value_t<decltype(std::declval<const Rows&>().*Column)>>
constexpr Pool_column column{
    .pool = Pool,
    .copy =
        [](const rhino_display_list& list, Rows& rows) static {
            return pool_of<Pool, Element>(list).transform([&rows](std::span<const Element> elements) {
                rows.*Column = elements
                               | std::views::transform([](const Element& element) static { return std::bit_cast<std::ranges::range_value_t<decltype(rows.*Column)>>(element); })
                               | std::ranges::to<std::vector>();
            });
        },
    .validate = validate<Pool, Column>
};

template <auto Field>
constexpr auto retained = [](const auto& shape) static {
    const void* const held = shape.*Field;
    return held != nullptr ? std::shared_ptr<const void>{CFRetain(held), &CFRelease} : nullptr;
};

template <auto Member, auto Resource = [](const auto&) static { return std::shared_ptr<const void>{}; }>
auto shaped(const rhino_primitive& raw) -> Primitive {
    const auto& shape = raw.data.*Member;
    return {.hatch_pitch = raw.hatch_pitch, .hatch_angle = raw.hatch_angle, .fill = raw.fill, .shape = shape, .resource = std::invoke(Resource, shape)};
}

constexpr std::array shapes{
    Shape_row{.kind = rhino_primitive_kind_geometry, .decode = &shaped<&rhino_primitive_data::geometry>},
    Shape_row{.kind = rhino_primitive_kind_point, .decode = &shaped<&rhino_primitive_data::point>},
    Shape_row{.kind = rhino_primitive_kind_sector, .decode = &shaped<&rhino_primitive_data::sector>},
    Shape_row{.kind = rhino_primitive_kind_path, .decode = &shaped<&rhino_primitive_data::path>},
    Shape_row{.kind = rhino_primitive_kind_ruler, .decode = &shaped<&rhino_primitive_data::ruler>},
    Shape_row{.kind = rhino_primitive_kind_shape, .decode = &shaped<&rhino_primitive_data::shape>},
    Shape_row{.kind = rhino_primitive_kind_label, .decode = &shaped<&rhino_primitive_data::label>},
    Shape_row{.kind = rhino_primitive_kind_image, .decode = &shaped<&rhino_primitive_data::image>},
    Shape_row{.kind = rhino_primitive_kind_object, .decode = &shaped<&rhino_primitive_data::object>},
    Shape_row{.kind = rhino_primitive_kind_field, .decode = &shaped<&rhino_primitive_data::field, retained<&rhino_field::program>>},
    Shape_row{.kind = rhino_primitive_kind_burst, .decode = &shaped<&rhino_primitive_data::burst>},
    Shape_row{.kind = rhino_primitive_kind_inset, .decode = &shaped<&rhino_primitive_data::inset, retained<&rhino_inset::texture>>}
};
static_assert(indexed(shapes, &Shape_row::kind));

auto decode_primitive(const rhino_primitive& raw) -> std::expected<Primitive, values::Rhino_error> {
    return values::enumerator_of(raw.kind).transform([&raw](rhino_primitive_kind kind) { return shapes[std::to_underlying(kind)].decode(raw); });
}

auto copy_primitives(const rhino_display_list& list, Rows& rows) -> std::expected<void, values::Rhino_error> {
    return pool_of<rhino_display_pool_primitives, rhino_primitive>(list).and_then(
        [&rows](std::span<const rhino_primitive> raw) { return values::traverse(raw, decode_primitive).transform([&rows](std::vector<Primitive> decoded) { rows.primitives = std::move(decoded); }); });
}

constexpr std::array columns{
    column<rhino_display_pool_components, &Rows::components>,
    column<rhino_display_pool_landmarks, &Rows::landmarks>,
    column<rhino_display_pool_values, &Rows::values>,
    column<rhino_display_pool_operations, &Rows::operations>,
    column<rhino_display_pool_scalars, &Rows::scalars>,
    column<rhino_display_pool_pieces, &Rows::pieces>,
    column<rhino_display_pool_formats, &Rows::formats>,
    column<rhino_display_pool_graduations, &Rows::graduations>,
    column<rhino_display_pool_stops, &Rows::stops>,
    column<rhino_display_pool_gradients, &Rows::gradients>,
    column<rhino_display_pool_styles, &Rows::styles>,
    column<rhino_display_pool_readout_runs, &Rows::readout_runs>,
    column<rhino_display_pool_label_places, &Rows::label_places>,
    column<rhino_display_pool_rails, &Rows::rails>,
    column<rhino_display_pool_motions, &Rows::motions>,
    column<rhino_display_pool_joins, &Rows::joins>,
    column<rhino_display_pool_snap_curves, &Rows::snap_curves>,
    column<rhino_display_pool_drags, &Rows::drags>,
    Pool_column{.pool = rhino_display_pool_primitives, .copy = copy_primitives, .validate = validate<rhino_display_pool_primitives, &Rows::primitives>},
    column<rhino_display_pool_parts, &Rows::parts>,
    column<rhino_display_pool_texts, &Rows::texts>,
    column<rhino_display_pool_objects, &Rows::objects, rhino_uuid>,
    column<rhino_display_pool_inset_layers, &Rows::inset_layers>,
    column<rhino_display_pool_inset_geometry, &Rows::inset_geometry>
};

auto check_rows(Rows rows) -> std::expected<Rows, Refusal> {
    return check(rows).and_then([&rows] { return values::each(columns, [&rows](const Pool_column& pool) { return pool.validate(rows); }); }).transform([&rows] {
        rows.style_spans = rows.styles | std::views::transform([](const rhino_style& style) {
            Style_spans spans{.states = {}, .leave = span_of(style.leave)};
            std::ranges::transform(style.states, spans.states.begin(), [](const rhino_state_style& surface) { return span_of(surface.transition); });
            return spans;
        }) | std::ranges::to<std::vector>();
        rows.longest_transition = std::ranges::fold_left(rows.style_spans | std::views::transform(&Style_spans::states) | std::views::join, 0.0, std::ranges::max);
        return std::move(rows);
    });
}

auto copy_pools(const rhino_display_list& list) -> std::expected<Rows, Refusal> {
    Rows rows{};
    return values::each(columns, [&](const Pool_column& pool) { return pool.copy(list, rows).transform_error(refused_in(pool.pool)); }).transform([&list, &rows] {
        rows.scale = list.scale;
        rows.singular = list.singular;
        rows.plural = list.plural;
        rows.frame = list.frame;
        rows.presence = list.presence;
        rows.alternate = list.alternate;
        return std::move(rows);
    });
}

}

auto validate_list_rows(const decltype(viewport::Displays::drawings)& drawings, const rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return copy_pools(list)
        .and_then([&list, prior](Rows rows) {
            return geometries_of(list, prior ? std::span<const Geometry>{prior->geometries} : std::span<const Geometry>{}).transform([&rows](std::vector<Geometry> geometries) {
                rows.geometries = std::move(geometries);
                return std::move(rows);
            });
        })
        .and_then([&list](Rows rows) { return decode_text(std::move(rows), list); })
        .and_then(check_rows)
        .and_then([&drawings](Rows rows) { return check_images(drawings, std::move(rows)); });
}

}
