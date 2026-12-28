#include "rows.hpp"

#import <Metal/Metal.h>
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
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "rhino/arguments.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/motion/motions.hpp"
#include "rhino/widgets/motion/rails.hpp"
#include "rhino/widgets/primitives/geometry.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "rhino/widgets/text/lettering.hpp"

using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr std::uint32_t hsva = 4U;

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
    column<rhino_display_pool_primitives, &Rows::primitives, rhino_primitive>,
    column<rhino_display_pool_parts, &Rows::parts>,
    column<rhino_display_pool_texts, &Rows::texts>,
    column<rhino_display_pool_objects, &Rows::objects, rhino_uuid>,
    column<rhino_display_pool_inset_layers, &Rows::inset_layers>,
    column<rhino_display_pool_inset_geometry, &Rows::inset_geometry>,
    column<rhino_display_pool_dashes, &Rows::dashes>,
    column<rhino_display_pool_rail_maps, &Rows::rail_maps>
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static_assert(std::extent_v<decltype(rhino_style::states)> == magic_enum::enum_count<rhino_style_state>());

struct Pool_column {
    auto (*copy)(const rhino_display_list& list, Rows& rows) -> std::expected<void, Refusal>;
    auto (*prepare)(Rows& rows, const decltype(viewport::Displays::drawings)& drawings) -> std::expected<void, Refusal>;
};

}

// --- [CHECKS]

namespace {

auto finite_positive(double value) noexcept -> bool { return value > 0.0 && std::isfinite(value); }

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
    return values::all(
        within(rows.scalars.size(), graduation.marks), within(rows.formats.size(), graduation.format), graduation.marks.count != 0U ? values::all() : values::all(values::positive(graduation.step)));
}

auto check(const Rows& rows, const rhino_stop& stop) -> std::expected<void, values::Rhino_error> { return either(rows.scalars.size(), stop.color_components, hsva); }

auto check(const Rows& rows, const rhino_inset_layer& layer) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.objects.size(), layer.objects), within(rows.inset_geometry.size(), layer.geometry));
}

auto check(const Rows& rows, std::uint32_t geometry) -> std::expected<void, values::Rhino_error> { return within(rows.geometries.size(), geometry); }

auto check(const Rows& rows, const rhino_paint& paint) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.stops.size(), paint.stops), either(rows.scalars.size(), paint.color_components, hsva));
}

auto check_dash(const Rows& rows, rhino_range range) -> std::expected<void, values::Rhino_error> {
    return range.count == 0U ? values::require(range.first <= 1U, values::Rhino_error::invalid) : within(rows.dashes.size(), range, pair).and_then([&] {
        return values::require(finite_positive(std::ranges::fold_left(slice(rows.dashes, range), 0.0, std::plus{})), values::Rhino_error::invalid);
    });
}

auto check(const Rows& rows, const rhino_state_style& surface) -> std::expected<void, values::Rhino_error> {
    const auto length = [](double value) { return values::require(std::isfinite(value) && value >= 0.0, values::Rhino_error::invalid); };
    return values::all(check(rows, surface.fill),
        check(rows, surface.stroke),
        check(rows, surface.ink),
        check(rows, surface.halo),
        values::require(surface.font <= rows.fonts.size(), values::Rhino_error::out_of_range),
        transition_of(surface.transition),
        each(surface.corners, length),
        length(surface.halo_width),
        check_dash(rows, surface.dash));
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
        check_dash(rows, style.occluded_dash),
        transition_of(style.leave),
        each(style.states, [&rows](const rhino_state_style& surface) { return check(rows, surface); }));
}

auto check(const Rows& rows, const rhino_gradient& gradient) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.stops.size(), gradient.stops), values::enumerator_of(static_cast<ON_GradientType>(gradient.type)));
}

auto check(const Rows& rows, const rhino_readout_run& run) -> std::expected<void, values::Rhino_error> {
    return values::all(either(rows.fonts.size(), run.font, 1U), either(rows.components.size(), run.field, 1U))
        .and_then([&run] { return values::enumerator_of(run.kind); })
        .and_then([&rows, &run](rhino_readout_kind kind) { return kind == rhino_readout_kind_value ? within(rows.formats.size(), run.format) : values::all(); });
}

auto check(const Rows&, const rhino_label_place& place) -> std::expected<void, values::Rhino_error> {
    return values::all(from_unsigned<&ON::TextHorizontalAlignmentFromUnsigned>(place.horizontal),
        from_unsigned<&ON::TextVerticalAlignmentFromUnsigned>(place.vertical),
        values::require(std::isfinite(place.cost), values::Rhino_error::invalid));
}

auto check(const Rows&, const rhino_rail_map& map) -> std::expected<void, values::Rhino_error> { return check(map.curve); }

auto check(const Rows& rows, const rhino_curve& curve) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.scalars.size(), curve.places, coordinates), values::flag_set_of(curve.flags));
}

auto check(const Rows& rows, const rhino_rail& rail) -> std::expected<void, values::Rhino_error> {
    return values::all(check(rows, rail.path), within(rows.rail_maps.size(), rail.mappings), check(rail.curve)).and_then([&rows, &rail] {
        return rail.path.places.count != 0U ? values::require(rail.path.places.count >= pair * coordinates && rail.path.degree >= 1, values::Rhino_error::invalid)
                                            : within(rows.geometries.size(), rail.geometry).and_then([&rows, &rail] {
                                                  return values::require(as<ON_Curve>(rows.geometries[rail.geometry]).has_value(), values::Rhino_error::mismatched);
                                              });
    });
}

auto check(const Rows& rows, const rhino_motion& motion) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.scalars.size(), motion.spans, pair),
        within(rows.components.size(), motion.components),
        values::require(motion.spans.count == 0U || motion.spans.count / pair == motion.components.count, values::Rhino_error::invalid),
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
        return kind == rhino_constraint_kind_geometry ? within(rows.geometries.size(), constraint.data.geometry) : values::all();
    });
}

auto check(const Rows& rows, const rhino_snap_curve& curve) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.rails.size(), curve.rail), values::enumerator_of(curve.extent), values::flag_set_of(curve.flags), values::flag_set_of(curve.inference));
}

auto check(const Rows& rows, const rhino_guide& guide) -> std::expected<void, values::Rhino_error> { return values::all(check(rows, guide.constraint), values::flag_set_of(guide.flags)); }

auto check(const Rows& rows, const rhino_drag& drag) -> std::expected<void, values::Rhino_error> {
    const std::size_t scalars = rows.scalars.size();
    return values::all(check(rows, drag.guide),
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

auto check(const Rows& rows, const rhino_input& input) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.joins.size(), input.joins), within(rows.scalars.size(), input.places, coordinates)).and_then([&] {
        return values::visit_enumerator(input.kind,
            Overloaded{
                [](values::One_of<magic_enum::enum_constant<rhino_input_kind_passive>, magic_enum::enum_constant<rhino_input_kind_press>> auto) static { return values::all(); },
                [&](magic_enum::enum_constant<rhino_input_kind_choose>) { return within(rows.components.size(), input.component); },
                [&](magic_enum::enum_constant<rhino_input_kind_hold>) { return within(rows.drags.size(), input.drag); },
                [&](magic_enum::enum_constant<rhino_input_kind_enclose>) { return values::require(input.places.count / coordinates == input.joins.count, values::Rhino_error::invalid); },
                [&](magic_enum::enum_constant<rhino_input_kind_carry>) { return check_style(rows, input.candidate_style); }
            });
    });
}

auto check(const Rows& rows, const rhino_path& path) -> std::expected<void, values::Rhino_error> {
    const std::size_t scalars = rows.scalars.size();
    const bool sampled = path.samples.count != 0U;
    return values::all(check(rows, path.curve),
        within(scalars, path.samples),
        either(scalars, path.spans, pair * pair),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.start_arrow),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.end_arrow),
        values::require(
            path.curve.degree >= 1 && (sampled ? path.curve.places.count == 0U && path.samples.count >= pair && path.spans.count == pair * pair : path.curve.places.count >= pair * coordinates),
            values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_ruler& ruler) -> std::expected<void, values::Rhino_error> {
    return values::all(magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) ? values::all(values::plane_of(ruler.plane)) : values::all(),
        either(rows.components.size(), ruler.component, 1U),
        values::require(!magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_grid)
                            || (magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) && ON_Interval{ruler.across.t0, ruler.across.t1}.IsIncreasing()
                                && finite_positive(ruler.minor_width) && finite_positive(ruler.major_reach) && finite_positive(ruler.minor_reach)),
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

auto check(const Rows&, const rhino_shape& shape) -> std::expected<void, values::Rhino_error> {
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
        values::require(label.places.count != 0U && !std::isnan(label.most), values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_geometry_primitive& geometry) -> std::expected<void, values::Rhino_error> {
    return values::all(within(rows.geometries.size(), geometry.geometry),
        values::enumerator_of(geometry.display),
        values::enumerator_of(geometry.lighting),
        values::require(geometry.gloss >= 0.0F && geometry.gloss <= 1.0F, values::Rhino_error::out_of_range),
        values::require(geometry.display != rhino_geometry_display_features || (geometry.feature_angle > 0.0 && geometry.feature_angle <= ON_PI), values::Rhino_error::out_of_range));
}

auto check(const Rows&, const values::One_of<rhino_place, rhino_uuid> auto&) -> std::expected<void, values::Rhino_error> { return {}; }

auto check(const Rows&, const rhino_sector& sector) -> std::expected<void, values::Rhino_error> {
    return values::all(values::plane_of(sector.plane), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.start_arrow), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.end_arrow));
}

auto check(const Rows& rows, const rhino_field& field) -> std::expected<void, values::Rhino_error> {
    return values::all(values::plane_of(field.plane),
        within(rows.scalars.size(), field.scalars),
        values::require(field.program != nullptr && [(__bridge id<MTLFunction>)field.program functionType] == MTLFunctionTypeFragment && std::isfinite(field.right - field.left)
                            && std::isfinite(field.top - field.bottom) && std::islessgreater(field.right, field.left) && std::islessgreater(field.top, field.bottom),
            values::Rhino_error::invalid));
}

auto check(const Rows&, const rhino_picture& picture) -> std::expected<void, values::Rhino_error> {
    const auto increases = [](const rhino_interval& interval) static { return ON_Interval{interval.t0, interval.t1}.IsIncreasing(); };
    const auto shares = [&](const rhino_interval& crop) { return increases(crop) && crop.t0 >= 0.0 && crop.t1 <= 1.0; };
    const auto finite = [](const rhino_vector2d& at) static { return ON_2dPoint{at.x, at.y}.IsValid(); };
    return values::all(values::plane_of(picture.camera),
        values::enumerator_of(picture.projection),
        values::require(increases(picture.across) && increases(picture.up) && finite_positive(picture.depth) && finite_positive(picture.meters_per_unit) && shares(picture.crop_across)
                            && shares(picture.crop_down) && finite(picture.edge_from) && finite(picture.edge_to) && picture.width != 0U && picture.height != 0U && picture.columns != 0U
                            && picture.rows != 0U && picture.columns <= std::numeric_limits<std::uint32_t>::max() / 6U / picture.rows && picture.largest_jump >= 0.0,
            values::Rhino_error::invalid),
        values::require(picture.opacity >= 0.0F && picture.opacity <= 1.0F && picture.fallback_opacity >= 0.0F && picture.fallback_opacity <= 1.0F, values::Rhino_error::out_of_range));
}

auto check(const Rows&, const rhino_burst& burst) -> std::expected<void, values::Rhino_error> {
    return values::require(burst.count != 0U && burst.count <= rhino_burst_most_points && finite_positive(burst.span), values::Rhino_error::invalid);
}

auto check(const Rows& rows, const rhino_inset& inset) -> std::expected<void, values::Rhino_error> {
    const auto surface = (__bridge id<MTLTexture>)inset.texture;
    const bool bitmap = inset.image != rhino_handle{};
    const bool annotations = magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_annotations);
    const bool picture = surface != nil || (bitmap && !annotations);
    const bool readable = surface == nil
                          || (surface.textureType == MTLTextureType2D && !surface.framebufferOnly && surface.storageMode != MTLStorageModeMemoryless
                              && (surface.usage == MTLTextureUsageUnknown || (surface.usage & MTLTextureUsageShaderRead) != 0U));
    const bool model = inset.objects.count != 0U || inset.layers.count != 0U || inset.geometry.count != 0U || inset.section.count != 0U || inset.edge.count != 0U || inset.camera_axes.count != 0U
                       || magic_enum::enum_flags_test(inset.flags, rhino_inset_flags_selection) || !ON_UuidIsNil(std::bit_cast<ON_UUID>(inset.mode))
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
        within(rows.scalars.size(), inset.section, pair * coordinates),
        inset.clip == 0U ? values::all() : outline(),
        values::require(readable && (surface == nil || !bitmap) && (!annotations || bitmap) && !(picture && model), values::Rhino_error::mismatched),
        values::enumerator_of(inset.filter),
        values::flag_set_of(inset.flags),
        values::require(ON_Interval::ZeroToOne.Includes(inset.sample.x) && ON_Interval::ZeroToOne.Includes(inset.sample.y), values::Rhino_error::out_of_range));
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

auto check(const Rows& rows) -> std::expected<void, Refusal> {
    return values::require(rows.values.size() == rows.components.size(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_values))
        .and_then([&rows] {
            return values::all(values::require(rows.alternate == 0U || rows.styles.size() == pair * std::size_t{rows.alternate}, values::Rhino_error::invalid), values::positive(rows.scale))
                .transform_error(refused_in(rhino_display_pool_styles));
        })
        .and_then([&rows] { return either(rows.components.size(), rows.frame, plane_components).transform_error(refused_in(rhino_display_pool_components, rows.frame.first)); })
        .and_then([&rows] { return values::all(values::flag_set_of(rows.presence)).transform_error(refused_in(rhino_display_pool_parts)); });
}

}

// --- [PREPARATION]

namespace {

auto retain_drawing(Rows& rows, const decltype(viewport::Displays::drawings)& drawings, const values::One_of<rhino_image, rhino_shadow, rhino_inset> auto& source)
    -> std::expected<void, values::Rhino_error> {
    constexpr bool image = values::One_of<decltype(source), rhino_image>;
    const auto accept = [](const viewport::Drawing& drawing) static { return values::require(image || drawing.bitmap(), values::Rhino_error::mismatched); };
    const auto retain = [&] {
        const auto held = rows.drawing(source.image);
        return held ? accept(*held) : drawings.find(source.image).and_then([&](const std::shared_ptr<viewport::Drawing>& drawing) {
            return accept(*drawing).transform([&] { rows.drawings.try_emplace(Rows::drawing_key(source.image), drawing); });
        });
    };
    return source.image == rhino_handle{} ? values::require(!image, values::Rhino_error::missing) : retain();
}

auto prepare(Rows& rows, const decltype(viewport::Displays::drawings)& drawings, const Primitive& primitive) -> std::expected<void, values::Rhino_error> {
    const Overloaded shape{
        [&](const rhino_image& image) { return retain_drawing(rows, drawings, image); },
        [&](const rhino_inset& inset) { return check(rows, inset).and_then([&] { return retain_drawing(rows, drawings, inset); }); },
        [&](const auto& value) { return check(rows, value); }
    };
    return values::all(either(rows.gradients.size(), primitive.fill, 1U),
        values::require(primitive.hatch_pitch >= 0.0 && std::isfinite(primitive.hatch_pitch) && std::isfinite(primitive.hatch_angle), values::Rhino_error::invalid))
        .and_then([&] { return primitive.shape.visit(shape); });
}

template <rhino_display_pool Pool, auto Column>
auto prepare(Rows& rows, const decltype(viewport::Displays::drawings)& drawings) -> std::expected<void, Refusal> {
    const auto index = [&rows](auto& ids, const auto& value, std::uint32_t row) {
        return check(rows, value).and_then([&] { return values::require(value.id == 0U || ids.try_emplace(value.id, row).second, values::Rhino_error::invalid); });
    };
    const Overloaded prepare_row{
        [](double value, std::uint32_t) static { return values::require(std::isfinite(value) && (Pool != rhino_display_pool_dashes || value >= 0.0), values::Rhino_error::invalid); },
        [&](const rhino_part& value, std::uint32_t row) { return index(rows.part_ids, value, row); },
        [&](const rhino_component& value, std::uint32_t row) { return index(rows.component_ids, value, row); },
        [&](const rhino_style& style, std::uint32_t) {
            return check(rows, style).and_then([&] { return retain_drawing(rows, drawings, style.shadow); }).transform([&] {
                Style_spans spans{.states = {}, .leave = span_of(style.leave)};
                std::ranges::transform(style.states, spans.states.begin(), [](const rhino_state_style& surface) static { return span_of(surface.transition); });
                rows.longest_transition = std::max(rows.longest_transition, std::ranges::max(spans.states));
                rows.style_spans.push_back(spans);
            });
        },
        [&](const Primitive& primitive, std::uint32_t) { return prepare(rows, drawings, primitive); },
        [&](const auto& value, std::uint32_t) { return check(rows, value); }
    };
    const Overloaded prepare_pool{
        [&]<typename Row>(const std::vector<Row>& pool) { return each(indices_of(pool), [&](std::uint32_t row) { return prepare_row(pool[row], row).transform_error(refused_in(Pool, row)); }); },
        []<values::One_of<rhino_operation, rhino_scalar, rhino_range, ON_UUID> Row>(const std::vector<Row>&) static -> std::expected<void, Refusal> { return {}; }
    };
    return prepare_pool(rows.*Column);
}

}

// --- [POOLS]

namespace {

auto decode(const rhino_primitive& raw) -> std::expected<Primitive, values::Rhino_error> {
    const auto make = [&raw](const auto& shape, const void* held = nullptr) -> std::expected<Primitive, values::Rhino_error> {
        return Primitive{
            .hatch_pitch = raw.hatch_pitch,
            .hatch_angle = raw.hatch_angle,
            .fill = raw.fill,
            .shape = shape,
            .resource = held != nullptr ? std::shared_ptr<const void>{CFRetain(held), &CFRelease} : nullptr
        };
    };
    const auto& data = raw.data;
    return values::visit_enumerator(raw.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_primitive_kind_geometry>) { return make(data.geometry); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_point>) { return make(data.point); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_sector>) { return make(data.sector); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_path>) { return make(data.path); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_ruler>) { return make(data.ruler); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_shape>) { return make(data.shape); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_label>) { return make(data.label); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_image>) { return make(data.image); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_object>) { return make(data.object); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_field>) { return make(data.field, data.field.program); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_burst>) { return make(data.burst); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_inset>) { return make(data.inset, data.inset.texture); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_picture>) { return make(data.picture); }
        });
}

constexpr Overloaded decode_pool{
    [](std::span<const rhino_primitive> raw) static {
        return traverse(indices_of(raw), [raw](std::uint32_t index) { return decode(raw[index]).transform_error(refused_in(rhino_display_pool_primitives, index)); });
    },
    [](std::span<const rhino_uuid> ids) static -> std::expected<std::vector<ON_UUID>, Refusal> {
        return ids | std::views::transform([](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    },
    []<typename Row>(std::span<const Row> raw) static -> std::expected<std::vector<Row>, Refusal> { return std::vector<Row>{std::from_range, raw}; }
};

template <rhino_display_pool Pool, auto Column, typename Element = std::ranges::range_value_t<decltype(std::declval<const Rows&>().*Column)>>
constexpr Pool_column column{
    .copy =
        [](const rhino_display_list& list, Rows& rows) static {
            return pool_of<Pool, Element>(list).transform_error(refused_in(Pool)).and_then(decode_pool).transform([&rows](auto values) { rows.*Column = std::move(values); });
        },
    .prepare = prepare<Pool, Column>
};

auto copy_pools(const rhino_display_list& list) -> std::expected<Rows, Refusal> {
    Rows rows{};
    rows.scale = list.scale;
    rows.singular = list.singular;
    rows.plural = list.plural;
    rows.frame = list.frame;
    rows.presence = list.presence;
    rows.alternate = list.alternate;
    return each(columns, [&](const Pool_column& pool) { return pool.copy(list, rows); }).transform([&rows] { return std::move(rows); });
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
        .and_then([&drawings](Rows rows) {
            rows.style_spans.reserve(rows.styles.size());
            return check(rows).and_then([&] { return each(columns, [&](const Pool_column& pool) { return pool.prepare(rows, drawings); }); }).transform([&] { return std::move(rows); });
        });
}

}
