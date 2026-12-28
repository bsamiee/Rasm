#include "rows.hxx"

#import <Metal/Metal.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "display_lists.h"
#include "motions.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/text.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/text/lettering.hxx"
#include "scalars.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr std::uint32_t hsva = 4U;

constexpr auto where = [](auto test) static { return std::views::filter(std::move(test)) | std::ranges::to<std::vector>(); };

// --- [TYPES] ---------------------------------------------------------------------------

struct Part_reads {
    Program_reads frame;
    Program_reads presence;
    Program_reads lettering;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename... Class>
auto geometry_of(const ON_Geometry& source, std::type_identity<std::variant<std::shared_ptr<const Class>...>>) -> std::expected<Geometry, values::Rhino_error> {
    const Overloaded duplicate{
        [](const ON_Curve& curve) static { return curve.DuplicateCurve(); },
        [](const ON_Surface& surface) static { return surface.DuplicateSurface(); },
        [](const auto& held) static { return held.Duplicate(); }
    };
    const auto own = [&duplicate]<typename Kind>(const Kind& typed) -> std::expected<Geometry, values::Rhino_error> {
        std::unique_ptr<ON_Object> copy{duplicate(typed)};
        return present(Kind::Cast(copy.get()), values::Rhino_error::declined).transform([&copy](const Kind& held) {
            return Geometry{std::shared_ptr<const Kind>{std::shared_ptr<ON_Object>{std::move(copy)}, &held}};
        });
    };
    const Overloaded adopt_as{
        [] -> std::expected<Geometry, values::Rhino_error> { return std::unexpected{values::Rhino_error::unsupported}; },
        [&source, &own]<typename Kind, typename... Rest>(this const auto& self, std::type_identity<Kind>, std::type_identity<Rest>... rest) -> std::expected<Geometry, values::Rhino_error> {
            const auto typed = borrowed(Kind::Cast(&source));
            return typed ? own(*typed) : self(rest...);
        }
    };
    return adopt_as(std::type_identity<Class>{}...);
}

auto geometry_of(const ON_Geometry& source) -> std::expected<Geometry, values::Rhino_error> {
    const auto beam = borrowed(ON_Extrusion::Cast(&source));
    const auto converted = [&](const ON_Extrusion& extrusion) -> std::expected<Geometry, values::Rhino_error> {
        std::unique_ptr<const ON_Brep> form{extrusion.BrepForm()};
        return require(form != nullptr, values::Rhino_error::declined).transform([&] { return Geometry{std::shared_ptr<const ON_Brep>{std::move(form)}}; });
    };
    return beam ? converted(*beam) : geometry_of(source, std::type_identity<Geometry::variant>{});
}

auto geometries_of(const rhino_display_list& list, std::span<const Geometry> prior) -> std::expected<std::vector<Geometry>, Refusal> {
    return pool_of<rhino_display_pool_geometries, const void*>(list).transform_error(refused_in(rhino_display_pool_geometries)).and_then([prior](std::span<const void* const> pointers) {
        return traverse(
            indices_of(pointers),
            [&](std::uint32_t index) {
                const auto pointer = borrowed(static_cast<const ON_Geometry*>(pointers[index]));
                const auto inherited = [&] { return index < prior.size() ? std::expected<Geometry, values::Rhino_error>{prior[index]} : std::unexpected{values::Rhino_error::out_of_range}; };
                return pointer ? geometry_of(*pointer) : inherited();
            },
            refused_in(rhino_display_pool_geometries));
    });
}

static_assert(std::extent_v<decltype(rhino_style::states)> == magic_enum::enum_count<rhino_style_state>());

struct Pool_column {
    auto (*copy)(const rhino_display_list& list, Rows& rows) -> std::expected<void, Refusal>;
    auto (*prepare)(Rows& rows, const decltype(viewport::Displays::drawings)& drawings) -> std::expected<void, Refusal>;
};

// --- [CHECKS]

template <auto Decode>
auto from_unsigned(std::integral auto value) -> std::expected<std::invoke_result_t<decltype(Decode), unsigned int>, values::Rhino_error> {
    return require(std::in_range<unsigned int>(value), values::Rhino_error::invalid).and_then([value] {
        const auto host = Decode(static_cast<unsigned int>(value));
        return require(std::cmp_equal(std::to_underlying(host), value), values::Rhino_error::invalid).transform([host] { return host; });
    });
}

auto finite_positive(double value) noexcept -> bool { return value > 0.0 && std::isfinite(value); }

auto within(std::size_t size, std::uint32_t index) -> std::expected<void, values::Rhino_error> { return require(index < size, values::Rhino_error::out_of_range); }

auto within(std::size_t size, rhino_range range) -> std::expected<void, values::Rhino_error> { return require(holds(size, range), values::Rhino_error::out_of_range); }

auto within(std::size_t size, rhino_range range, std::uint32_t step) -> std::expected<void, values::Rhino_error> {
    return within(size, range).and_then([range, step] { return require(range.count % step == 0U, values::Rhino_error::invalid); });
}

auto either(std::size_t size, rhino_range range, std::uint32_t count) -> std::expected<void, values::Rhino_error> {
    return within(size, range).and_then([range, count] { return require(range.count == 0U || range.count == count, values::Rhino_error::invalid); });
}

auto check_style(const Rows& rows, std::uint32_t style) -> std::expected<void, values::Rhino_error> { return within(rows.alternate == 0U ? rows.styles.size() : std::size_t{rows.alternate}, style); }

auto check(const rhino_scale_curve& curve) -> std::expected<void, values::Rhino_error> {
    return values::enumerator_of(curve.kind).and_then([&curve](rhino_scale_curve_kind kind) {
        const bool stated =
            kind == rhino_scale_curve_kind_linear || kind == rhino_scale_curve_kind_logarithmic || (std::isnormal(curve.parameter) && (curve.parameter > 0.0 || kind == rhino_scale_curve_kind_power));
        return require(stated, values::Rhino_error::invalid);
    });
}

auto check(const Rows& rows, const rhino_component& component) -> std::expected<void, values::Rhino_error> {
    return all(either(rows.scalars.size(), component.rest, 1U),
        within(rows.detents.size(), component.detents),
        within(rows.formats.size(), component.format),
        values::flag_set_of(component.flags),
        check(component.curve),
        require(std::isfinite(component.whole), values::Rhino_error::invalid),
        require(!scale_of(component).mirrored || (component.range.t0 >= 0.0 && component.range.t1 >= component.range.t0), values::Rhino_error::invalid));
}

auto check(const Rows&, const rhino_detent& detent) -> std::expected<void, values::Rhino_error> { return require(std::isfinite(detent.at), values::Rhino_error::invalid); }

auto check(const Rows&, const rhino_piece& piece) -> std::expected<void, values::Rhino_error> { return all(values::positive(piece.radix), require(piece.padding >= 0, values::Rhino_error::invalid)); }

auto check(const Rows& rows, const rhino_format& format) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.texts.size(), format.items),
        within(rows.pieces.size(), format.pieces),
        values::enumerator_of(format.kind),
        from_unsigned<&ON_DimStyle::AngleFormatFromUnsigned>(format.angle),
        require(ON_IsValidUnicodeCodePoint(format.zero) != 0 && ON_IsValidUnicodeCodePoint(format.zero + 9U) != 0, values::Rhino_error::invalid),
        require(format.dimension >= 0 && std::cmp_less_equal(format.dimension, coordinates), values::Rhino_error::invalid),
        require(format.kind != rhino_format_kind_number || std::isnormal(format.factor), values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_graduation& graduation) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.scalars.size(), graduation.marks),
        within(rows.formats.size(), graduation.format),
        graduation.marks.count != 0U ? all<values::Rhino_error>() : all(values::positive(graduation.step)));
}

auto check(const Rows& rows, const rhino_stop& stop) -> std::expected<void, values::Rhino_error> { return either(rows.scalars.size(), stop.color_components, hsva); }

auto check(const Rows& rows, const rhino_inset_layer& layer) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.objects.size(), layer.objects), within(rows.inset_geometry.size(), layer.geometry));
}

auto check(const Rows& rows, std::uint32_t geometry) -> std::expected<void, values::Rhino_error> { return within(rows.geometries.size(), geometry); }

auto check(const Rows& rows, const rhino_paint& paint) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.stops.size(), paint.stops), either(rows.scalars.size(), paint.color_components, hsva));
}

auto check_dash(const Rows& rows, rhino_range range) -> std::expected<void, values::Rhino_error> {
    return range.count == 0U ? require(range.first <= 1U, values::Rhino_error::invalid) : within(rows.dashes.size(), range, pair).and_then([&] {
        return require(finite_positive(std::ranges::fold_left(slice(rows.dashes, range), 0.0, std::plus{})), values::Rhino_error::invalid);
    });
}

auto check(const Rows& rows, const rhino_state_style& surface) -> std::expected<void, values::Rhino_error> {
    const auto length = [](double value) { return require(std::isfinite(value) && value >= 0.0, values::Rhino_error::invalid); };
    return all(check(rows, surface.fill),
        check(rows, surface.stroke),
        check(rows, surface.ink),
        check(rows, surface.halo),
        require(surface.font <= rows.fonts.size(), values::Rhino_error::out_of_range),
        transition_of(surface.transition),
        each(surface.corners, length),
        length(surface.halo_width),
        check_dash(rows, surface.dash));
}

auto check(const Rows& rows, const rhino_style& style) -> std::expected<void, values::Rhino_error> {
    return all(check(rows, style.preview),
        within(rows.fonts.size(), style.font),
        point_styles.decode(style.point_style),
        values::flag_set_of(style.flags),
        require(!magic_enum::enum_flags_test(style.flags, rhino_style_flags_taper)
                    || (style.taper_position >= 0.0F && style.taper_position <= 1.0F && style.taper_thickness >= 0.0F && style.end_thickness >= 0.0F && std::isfinite(style.taper_thickness)
                        && std::isfinite(style.end_thickness)),
            values::Rhino_error::invalid),
        values::enumerator_of(style.reveal),
        require(style.approach.t0 >= 0.0 && style.approach.t1 >= style.approach.t0 && std::isfinite(style.approach.t1) && std::isfinite(style.cover), values::Rhino_error::invalid),
        check_dash(rows, style.occluded_dash),
        transition_of(style.leave),
        each(style.states, [&rows](const rhino_state_style& surface) { return check(rows, surface); }));
}

auto check(const Rows& rows, const rhino_gradient& gradient) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.stops.size(), gradient.stops), values::enumerator_of(static_cast<ON_GradientType>(gradient.type)));
}

auto check(const Rows& rows, const rhino_readout_run& run) -> std::expected<void, values::Rhino_error> {
    return all(either(rows.fonts.size(), run.font, 1U), either(rows.components.size(), run.field, 1U))
        .and_then([&run] { return values::enumerator_of(run.kind); })
        .and_then([&rows, &run](rhino_readout_kind kind) { return kind == rhino_readout_kind_value ? within(rows.formats.size(), run.format) : all<values::Rhino_error>(); });
}

auto check(const Rows&, const rhino_label_place& place) -> std::expected<void, values::Rhino_error> {
    return all(from_unsigned<&ON::TextHorizontalAlignmentFromUnsigned>(place.horizontal),
        from_unsigned<&ON::TextVerticalAlignmentFromUnsigned>(place.vertical),
        require(std::isfinite(place.cost), values::Rhino_error::invalid));
}

auto check(const Rows&, const rhino_track_map& map) -> std::expected<void, values::Rhino_error> { return check(map.curve); }

auto check(const Rows& rows, const rhino_curve& curve) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.scalars.size(), curve.places, coordinates), values::flag_set_of(curve.flags));
}

auto check(const Rows& rows, const rhino_track& track) -> std::expected<void, values::Rhino_error> {
    return all(check(rows, track.path), within(rows.track_maps.size(), track.mappings), check(track.curve)).and_then([&rows, &track] {
        return track.path.places.count != 0U ? require(track.path.places.count >= pair * coordinates && track.path.degree >= 1, values::Rhino_error::invalid)
                                             : within(rows.geometries.size(), track.geometry).and_then([&rows, &track] {
                                                   return require(as<ON_Curve>(rows.geometries[track.geometry]).has_value(), values::Rhino_error::mismatched);
                                               });
    });
}

auto check(const Rows& rows, const rhino_motion& motion) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.scalars.size(), motion.spans, pair),
        within(rows.components.size(), motion.components),
        require(motion.spans.count == 0U || motion.spans.count / pair == motion.components.count, values::Rhino_error::invalid),
        require(motion.components.count != 0U && motion.axes < (1U << coordinates), values::Rhino_error::invalid),
        values::plane_of(motion.plane),
        values::flag_set_of(motion.flags),
        values::enumerator_of(motion.kind).and_then([&rows, &motion](rhino_motion_kind kind) {
            return rides(motion) ? within(rows.tracks.size(), motion.track)
                                 : require(std::cmp_less_equal(std::popcount(motion.axes), motion.components.count) || (kind == rhino_motion_kind_scale && motion.components.count == 1U),
                                       values::Rhino_error::invalid);
        }));
}

auto check(const Rows& rows, const rhino_join& join) -> std::expected<void, values::Rhino_error> { return within(rows.components.size(), join.component); }

auto check(const Rows& rows, const rhino_constraint& constraint) -> std::expected<void, values::Rhino_error> {
    return values::enumerator_of(constraint.kind).and_then([&rows, &constraint](rhino_constraint_kind kind) {
        return kind == rhino_constraint_kind_geometry ? within(rows.geometries.size(), constraint.data.geometry) : all<values::Rhino_error>();
    });
}

auto check(const Rows& rows, const rhino_snap_curve& curve) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.tracks.size(), curve.track), values::enumerator_of(curve.extent), values::flag_set_of(curve.flags), values::flag_set_of(curve.inference));
}

auto check(const Rows& rows, const rhino_guide& guide) -> std::expected<void, values::Rhino_error> { return all(check(rows, guide.constraint), values::flag_set_of(guide.flags)); }

auto check(const Rows& rows, const rhino_drag& drag) -> std::expected<void, values::Rhino_error> {
    const std::size_t scalars = rows.scalars.size();
    return all(check(rows, drag.guide),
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
    return all(within(rows.joins.size(), input.joins), within(rows.scalars.size(), input.places, coordinates)).and_then([&] {
        return values::visit_enumerator(input.kind,
            Overloaded{
                [](One_of<magic_enum::enum_constant<rhino_input_kind_passive>, magic_enum::enum_constant<rhino_input_kind_press>> auto) static { return all<values::Rhino_error>(); },
                [&](magic_enum::enum_constant<rhino_input_kind_choose>) { return within(rows.components.size(), input.component); },
                [&](magic_enum::enum_constant<rhino_input_kind_hold>) { return within(rows.drags.size(), input.drag); },
                [&](magic_enum::enum_constant<rhino_input_kind_enclose>) { return require(input.places.count / coordinates == input.joins.count, values::Rhino_error::invalid); },
                [&](magic_enum::enum_constant<rhino_input_kind_carry>) { return check_style(rows, input.candidate_style); }
            });
    });
}

auto check(const Rows& rows, const rhino_path& path) -> std::expected<void, values::Rhino_error> {
    const std::size_t scalars = rows.scalars.size();
    const bool sampled = path.samples.count != 0U;
    return all(check(rows, path.curve),
        within(scalars, path.samples),
        either(scalars, path.spans, pair * pair),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.start_arrow),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.end_arrow),
        require(path.curve.degree >= 1 && (sampled ? path.curve.places.count == 0U && path.samples.count >= pair && path.spans.count == pair * pair : path.curve.places.count >= pair * coordinates),
            values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_ruler& ruler) -> std::expected<void, values::Rhino_error> {
    return all(magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) ? all(values::plane_of(ruler.plane)) : all<values::Rhino_error>(),
        either(rows.components.size(), ruler.component, 1U),
        require(!(ruler.across.t0 < ruler.across.t1)
                    || (magic_enum::enum_flags_test(ruler.flags, rhino_ruler_flags_faces_plane) && finite_positive(ruler.minor_width) && finite_positive(ruler.major_reach)
                        && finite_positive(ruler.minor_reach)),
            values::Rhino_error::invalid),
        within(rows.graduations.size(), ruler.graduations),
        within(rows.tracks.size(), ruler.track),
        check_style(rows, ruler.label_style),
        values::positive(ruler.spacing),
        values::positive(ruler.tick_spacing),
        require(ruler.reach >= 0.0 && ruler.length >= 0.0 && ruler.strength >= 0.0 && ruler.strength <= 1.0 && std::isfinite(ruler.reach) && std::isfinite(ruler.length), values::Rhino_error::invalid),
        values::flag_set_of(ruler.flags));
}

auto check(const Rows&, const rhino_shape& shape) -> std::expected<void, values::Rhino_error> {
    const rhino_sweep& sweep = shape.sweep;
    const auto lines = [](std::int32_t count) { return count >= 0 && count != 1; };
    return all(values::enumerator_of(shape.kind),
        values::flag_set_of(shape.flags),
        require(lines(sweep.latitudes) && lines(sweep.longitudes) && sweep.latitude_highlight >= 0 && sweep.longitude_highlight >= 0, values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_label& label) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.readout_runs.size(), label.readout),
        either(rows.scalars.size(), label.along, coordinates),
        either(rows.tracks.size(), label.track, 1U),
        within(rows.label_places.size(), label.places),
        require(label.places.count != 0U && !std::isnan(label.most), values::Rhino_error::invalid));
}

auto check(const Rows& rows, const rhino_geometry_primitive& geometry) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.geometries.size(), geometry.geometry),
        values::enumerator_of(geometry.display),
        values::enumerator_of(geometry.lighting),
        require(geometry.gloss >= 0.0F && geometry.gloss <= 1.0F, values::Rhino_error::out_of_range),
        require(geometry.display != rhino_geometry_display_features || (geometry.feature_angle > 0.0 && geometry.feature_angle <= ON_PI), values::Rhino_error::out_of_range));
}

auto check(const Rows&, const One_of<rhino_place, rhino_uuid> auto&) -> std::expected<void, values::Rhino_error> { return {}; }

auto spanned(const rhino_vector& xaxis, const rhino_vector& yaxis) -> std::expected<ON_Plane, values::Rhino_error> {
    const ON_3dVector normal = ON_CrossProduct(std::bit_cast<ON_3dVector>(xaxis), std::bit_cast<ON_3dVector>(yaxis));
    return values::plane_of({.origin = {}, .xaxis = xaxis, .yaxis = yaxis, .zaxis = std::bit_cast<rhino_vector>(normal), .equation = {}});
}

auto check(const Rows&, const rhino_sector& sector) -> std::expected<void, values::Rhino_error> {
    return all(spanned(sector.xaxis, sector.yaxis), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.start_arrow), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.end_arrow));
}

auto check(const Rows& rows, const rhino_field& field) -> std::expected<void, values::Rhino_error> {
    return all(values::plane_of(field.plane),
        within(rows.scalars.size(), field.scalars),
        require(field.program != nullptr && [(__bridge id<MTLFunction>)field.program functionType] == MTLFunctionTypeFragment && std::isfinite(field.right - field.left)
                    && std::isfinite(field.top - field.bottom) && std::islessgreater(field.right, field.left) && std::islessgreater(field.top, field.bottom),
            values::Rhino_error::invalid));
}

auto check(const Rows&, const rhino_picture& picture) -> std::expected<void, values::Rhino_error> {
    const auto increases = [](const rhino_interval& interval) static { return ON_Interval{interval.t0, interval.t1}.IsIncreasing(); };
    const auto shares = [&](const rhino_interval& crop) { return increases(crop) && crop.t0 >= 0.0 && crop.t1 <= 1.0; };
    const auto finite = [](const rhino_vector2d& at) static { return ON_2dPoint{at.x, at.y}.IsValid(); };
    return all(values::plane_of(picture.camera),
        values::enumerator_of(picture.projection),
        require(increases(picture.across) && increases(picture.up) && finite_positive(picture.depth) && shares(picture.crop_across) && shares(picture.crop_down) && finite(picture.edge_from)
                    && finite(picture.edge_to) && picture.width != 0U && picture.height != 0U && picture.columns != 0U && picture.rows != 0U
                    && picture.columns <= std::numeric_limits<std::uint32_t>::max() / 6U / picture.rows && picture.largest_jump >= 0.0,
            values::Rhino_error::invalid),
        require(picture.opacity >= 0.0F && picture.opacity <= 1.0F && picture.fallback_opacity >= 0.0F && picture.fallback_opacity <= 1.0F, values::Rhino_error::out_of_range));
}

auto check(const Rows&, const rhino_burst& burst) -> std::expected<void, values::Rhino_error> {
    return require(burst.count != 0U && burst.count <= rhino_burst_most_points && finite_positive(burst.span), values::Rhino_error::invalid);
}

auto check(const Rows& rows, const rhino_inset_model& model) -> std::expected<void, values::Rhino_error> {
    return all(within(rows.objects.size(), model.objects),
        within(rows.inset_geometry.size(), model.geometry),
        within(rows.inset_layers.size(), model.layers),
        either(rows.scalars.size(), model.edge, coordinates),
        either(rows.scalars.size(), model.camera_axes, pair * coordinates),
        require(model.camera_axes.count == 0U || model.edge.count == 0U, values::Rhino_error::mismatched),
        within(rows.scalars.size(), model.section, pair * coordinates));
}

auto check(const Rows&, const One_of<rhino_inset_drawing, rhino_inset_texture> auto& picture) -> std::expected<void, values::Rhino_error> {
    constexpr Overloaded readable{
        [](const rhino_inset_drawing&) static { return true; },
        [](const rhino_inset_texture& held) static {
            const auto texture = (__bridge id<MTLTexture>)held.texture;
            return texture != nil && texture.textureType == MTLTextureType2D && !texture.framebufferOnly && texture.storageMode != MTLStorageModeMemoryless
                   && (texture.usage == MTLTextureUsageUnknown || (texture.usage & MTLTextureUsageShaderRead) != 0U);
        }
    };
    return all(require(readable(picture), values::Rhino_error::mismatched),
        require(ON_Interval::ZeroToOne.Includes(picture.sample.x) && ON_Interval::ZeroToOne.Includes(picture.sample.y), values::Rhino_error::out_of_range));
}

auto check(const Rows& rows, const rhino_inset& inset) -> std::expected<void, values::Rhino_error> {
    const auto outline = [&] {
        return within(rows.geometries.size(), inset.clip - 1U).and_then([&] {
            const auto curve = inset_clip(rows, inset);
            ON_BoundingBox bounds;
            return require(curve && curve->IsClosed() && curve->IsInPlane(ON_xy_plane) && curve->GetTightBoundingBox(bounds) && bounds.m_min.x >= 0.0 && bounds.m_min.y >= 0.0 && bounds.m_max.x <= 1.0
                               && bounds.m_max.y <= 1.0,
                values::Rhino_error::invalid);
        });
    };
    const auto scale = [&] {
        return within(rows.formats.size(), inset.format).and_then([&] {
            const rhino_format& format = rows.formats[inset.format];
            return require(format.dimension <= 1 && format.kind != rhino_format_kind_angle && format.kind != rhino_format_kind_item, values::Rhino_error::mismatched);
        });
    };
    return all(within(rows.label_places.size(), inset.places),
        either(rows.scalars.size(), inset.anchor, coordinates),
        inset.clip == 0U ? all<values::Rhino_error>() : outline(),
        inset.source == rhino_inset_source_model ? scale() : all<values::Rhino_error>(),
        values::enumerator_of(inset.filter),
        values::enumerator_of(inset.source))
        .and_then([&] { return visit_source(inset, [&rows](const auto& source) { return check(rows, source); }); });
}

auto check(const Rows& rows, const rhino_part& part) -> std::expected<void, values::Rhino_error> {
    return all(check(rows, part.input),
        within(rows.primitives.size(), part.primitives),
        within(rows.motions.size(), part.motions),
        within(rows.readout_runs.size(), part.readout),
        either(rows.components.size(), part.step, 1U),
        either(rows.components.size(), part.scroll, 1U),
        require(part.secondary.count <= 1U && part.click.count <= 1U, values::Rhino_error::invalid),
        within(rows.parts.size(), part.group),
        within(rows.parts.size(), part.negative_y),
        within(rows.parts.size(), part.positive_y),
        check_style(rows, part.style),
        check_style(rows, part.readout_style),
        spanned(part.xaxis, part.yaxis),
        values::flag_set_of(part.flags),
        values::enumerator_of(part.frame_kind));
}

auto check(const Rows& rows) -> std::expected<void, Refusal> {
    return require(rows.values.size() == rows.components.size(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_values))
        .and_then([&rows] {
            return all(require(rows.alternate == 0U || rows.styles.size() == pair * std::size_t{rows.alternate}, values::Rhino_error::invalid), values::positive(rows.scale))
                .transform_error(refused_in(rhino_display_pool_styles));
        })
        .and_then([&rows] { return either(rows.components.size(), rows.frame, plane_components).transform_error(refused_in(rhino_display_pool_components, rows.frame.first)); })
        .and_then([&rows] { return all(values::flag_set_of(rows.presence)).transform_error(refused_in(rhino_display_pool_parts)); });
}

// --- [PREPARATION]

auto retain_drawing(Rows& rows, const decltype(viewport::Displays::drawings)& drawings, rhino_handle drawing, bool bitmap) -> std::expected<void, values::Rhino_error> {
    const auto accept = [bitmap](const viewport::Drawing& held) { return require(!bitmap || held.bitmap(), values::Rhino_error::mismatched); };
    const auto held = rows.drawing(drawing);
    return held ? accept(*held) : drawings.find(drawing).and_then([&](const std::shared_ptr<viewport::Drawing>& found) {
        return accept(*found).transform([&] { rows.drawings.try_emplace(Rows::drawing_key(drawing), found); });
    });
}

auto prepare(Rows& rows, const decltype(viewport::Displays::drawings)& drawings, const Primitive& primitive) -> std::expected<void, values::Rhino_error> {
    const Overloaded retain{
        [&](const rhino_inset_model& model) { return model.annotations == rhino_handle{} ? all<values::Rhino_error>() : retain_drawing(rows, drawings, model.annotations, true); },
        [&](const rhino_inset_drawing& picture) { return retain_drawing(rows, drawings, picture.drawing, true); },
        [](const rhino_inset_texture&) static { return all<values::Rhino_error>(); }
    };
    const Overloaded shape{
        [&](const rhino_image& image) { return retain_drawing(rows, drawings, image.image, false); },
        [&](const rhino_inset& inset) { return check(rows, inset).and_then([&] { return visit_source(inset, retain); }); },
        [&](const auto& value) { return check(rows, value); }
    };
    return all(either(rows.gradients.size(), primitive.fill, 1U),
        require(primitive.hatch_pitch >= 0.0 && std::isfinite(primitive.hatch_pitch) && std::isfinite(primitive.hatch_angle), values::Rhino_error::invalid))
        .and_then([&] { return primitive.shape.visit(shape); });
}

template <rhino_display_pool Pool, auto Column>
auto prepare(Rows& rows, const decltype(viewport::Displays::drawings)& drawings) -> std::expected<void, Refusal> {
    const auto index = [&rows](auto& ids, const auto& value, std::uint32_t row) {
        return check(rows, value).and_then([&] { return require(value.id == 0U || ids.try_emplace(value.id, row).second, values::Rhino_error::invalid); });
    };
    const Overloaded prepare_row{
        [](double value, std::uint32_t) static { return require(std::isfinite(value) && (Pool != rhino_display_pool_dashes || value >= 0.0), values::Rhino_error::invalid); },
        [&](const rhino_part& value, std::uint32_t row) { return index(rows.part_ids, value, row); },
        [&](const rhino_component& value, std::uint32_t row) { return index(rows.component_ids, value, row); },
        [&](const rhino_style& style, std::uint32_t) {
            const rhino_handle shadow = style.shadow.image;
            return check(rows, style).and_then([&] { return shadow == rhino_handle{} ? all<values::Rhino_error>() : retain_drawing(rows, drawings, shadow, true); }).transform([&] {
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
        [&]<typename Row>(const std::vector<Row>& pool) { return each(indices_of(pool), [&](std::uint32_t row) { return prepare_row(pool[row], row); }, refused_in(Pool)); },
        []<One_of<rhino_operation, rhino_scalar, rhino_range, ON_UUID> Row>(const std::vector<Row>&) static -> std::expected<void, Refusal> { return {}; }
    };
    return prepare_pool(rows.*Column);
}

// --- [POOLS]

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
            [&](magic_enum::enum_constant<rhino_primitive_kind_inset>) { return make(data.inset, data.inset.source == rhino_inset_source_texture ? data.inset.data.texture.texture : nullptr); },
            [&](magic_enum::enum_constant<rhino_primitive_kind_picture>) { return make(data.picture); }
        });
}

constexpr Overloaded decode_pool{
    [](std::span<const rhino_primitive> raw) static { return traverse(raw, decode, refused_in(rhino_display_pool_primitives)); },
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

constexpr std::array columns{
    column<rhino_display_pool_components, &Rows::components>,
    column<rhino_display_pool_detents, &Rows::detents>,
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
    column<rhino_display_pool_tracks, &Rows::tracks>,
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
    column<rhino_display_pool_track_maps, &Rows::track_maps>
};

auto ranges_of(const Rows& rows, std::span<const rhino_font> fonts) -> std::vector<rhino_range> {
    std::vector<rhino_range> ranges{rhino_range{}, rows.singular, rows.plural};
    const auto append = [&ranges](const auto& pool, auto... fields) { (ranges.append_range(pool | std::views::transform(fields)), ...); };
    append(rows.texts, std::identity{});
    append(rows.detents, &rhino_detent::name);
    append(rows.components, &rhino_component::low_refusal, &rhino_component::high_refusal);
    append(rows.pieces, &rhino_piece::separator);
    append(rows.formats, &rhino_format::suffix, &rhino_format::unset);
    append(fonts, &rhino_font::family);
    append(rows.readout_runs, &rhino_readout_run::text);
    append(rows.parts, &rhino_part::tooltip);
    ranges.append_range(rows.primitives | std::views::transform(as<rhino_geometry_primitive>) | std::views::join | std::views::transform(&rhino_geometry_primitive::texture));
    return ranges;
}

auto strings_of(std::span<const std::uint16_t> characters, std::span<const rhino_range> ranges) -> std::expected<decltype(Rows::strings), values::Rhino_error> {
    decltype(Rows::strings) strings;
    strings.reserve(ranges.size());
    const auto hold = [&](rhino_range range) {
        const std::span<const std::uint16_t> units = characters.subspan(range.first, range.count);
        return values::wide_text({.units = units.data(), .count = units.size()}).transform([&strings, range](ON_wString text) { strings.emplace(range_key(range), std::move(text)); });
    };
    return require(std::ranges::all_of(ranges, std::bind_front(holds, characters.size())), values::Rhino_error::out_of_range)
        .and_then([&] { return each(ranges, [&](rhino_range range) { return strings.contains(range_key(range)) ? std::expected<void, values::Rhino_error>{} : hold(range); }); })
        .transform([&strings] { return std::move(strings); });
}

auto font_of(const Rows& rows, const rhino_font& font) -> std::expected<Font, values::Rhino_error> {
    return build_from(
        [&rows, &font](ON_Font::Weight weight, ON_Font::Style style, ON_Font::Stretch stretch) {
            const wchar_t* name = text_of(rows, font.family).Array();
            const ON_FontList& installed = ON_Font::InstalledFontList();
            const ON_Font* const managed = borrowed(installed.FamilyMemberWithWeightStretchStyle(name, weight, stretch, style))
                                               .or_else([&] { return borrowed(installed.FromPostScriptName(name)); })
                                               .or_else([&] { return borrowed(ON_Font::Default.InstalledFamilyMemberWithWeightStretchStyle(weight, stretch, style)); })
                                               .value_or(ON_Font::Default)
                                               .ManagedFont();
            return present(managed, values::Rhino_error::invalid);
        },
        from_unsigned<&ON_Font::FontWeightFromUnsigned>(font.weight),
        from_unsigned<&ON_Font::FontStyleFromUnsigned>(font.style),
        from_unsigned<&ON_Font::FontStretchFromUnsigned>(font.stretch))
        .transform([](const ON_Font& face) static { return Font{.face = face}; });
}

auto decode_text(Rows rows, const rhino_display_list& list) -> std::expected<Rows, Refusal> {
    return pool_of<rhino_display_pool_fonts, rhino_font>(list)
        .transform_error(refused_in(rhino_display_pool_fonts))
        .and_then([&rows, &list](std::span<const rhino_font> fonts) {
            return pool_of<rhino_display_pool_characters, std::uint16_t>(list)
                .and_then([&rows, fonts](std::span<const std::uint16_t> characters) { return strings_of(characters, ranges_of(rows, fonts)); })
                .transform_error(refused_in(rhino_display_pool_characters))
                .and_then([&rows, fonts](decltype(Rows::strings) strings) {
                    rows.strings = std::move(strings);
                    return traverse(fonts, [&rows](const rhino_font& font) { return font_of(rows, font); }, refused_in(rhino_display_pool_fonts));
                });
        })
        .transform([&rows](std::vector<Font> resolved) {
            rows.fonts = std::move(resolved);
            return std::move(rows);
        });
}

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

// --- [READS]

namespace {

auto reads_in(const Rows& rows, const Programs& programs, const auto&... nodes) -> Program_reads {
    Program_reads reads{};
    Scalar_walk{rows, [&](const rhino_scalar& scalar) {
                    const Program_reads& source = programs.reads.at(std::bit_cast<std::uint64_t>(scalar.program));
                    reads.parts.insert_range(std::sorted_unique, source.parts);
                    reads.components.insert_range(std::sorted_unique, source.components);
                    reads.sights = reads.sights || source.sights;
                    reads.measures = reads.measures || source.measures;
                    reads.pins = reads.pins || source.pins;
                    reads.varies = reads.varies || source.varies;
                }}(nodes...);
    return reads;
}

auto components_of(std::span<const rhino_motion> motions) {
    return motions | std::views::transform([](const rhino_motion& motion) static { return indices_of(motion.components); }) | std::views::join;
}

auto components_of(std::span<const rhino_join> joins) { return joins | std::views::transform(&rhino_join::component); }

auto part_reads(const Rows& rows, const Programs& programs, const rhino_part& part) -> Part_reads {
    const std::span<const rhino_motion> motions = slice(rows.motions, part.motions);
    const auto labels = slice(rows.primitives, part.primitives) | std::views::transform([&rows](const Primitive& primitive) {
        return as<rhino_ruler>(primitive).transform([&rows](const rhino_ruler& ruler) { return themes_of(rows, ruler.label_style); });
    });
    Program_reads frame = reads_in(rows, programs, part.origin, part.repeat_offset, part.repeat_rotation, motions);
    frame.components.insert_range(components_of(motions));
    return {
        .frame = std::move(frame),
        .presence = reads_in(rows, programs, part.shown, part.repeat, themes_of(rows, part.style)),
        .lettering = reads_in(rows, programs, labels, themes_of(rows, part.readout_style), slice(rows.readout_runs, part.readout))
    };
}

auto order_of(std::span<const Part_reads> parts) -> std::expected<std::vector<std::uint32_t>, Refusal> {
    std::vector<std::vector<std::uint32_t>> readers(parts.size());
    std::ranges::for_each(indices_of(parts), [&](std::uint32_t reader) { std::ranges::for_each(parts[reader].frame.parts, [&](std::uint32_t source) { readers[source].push_back(reader); }); });
    auto waiting = parts | std::views::transform([](const Part_reads& part) static { return part.frame.parts.size(); }) | std::ranges::to<std::vector>();
    const auto ready = std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; });
    auto order = indices_of(parts) | ready | std::ranges::to<std::vector>();
    order.reserve(parts.size());
    const auto pending = indices_of(parts) | std::views::take_while([&order](std::uint32_t next) { return next < order.size(); });
    std::ranges::for_each(pending, [&](std::uint32_t next) {
        const auto& dependents = readers[order[next]];
        std::ranges::for_each(dependents, [&waiting](std::uint32_t reader) { --waiting[reader]; });
        order.append_range(dependents | ready);
    });
    const auto looped = static_cast<std::uint32_t>(std::ranges::distance(waiting.begin(), std::ranges::find_if(waiting, [](std::size_t reads) static { return reads != 0U; })));
    return require(order.size() == parts.size(), values::Rhino_error::circular).transform([&order] { return std::move(order); }).transform_error(refused_in(rhino_display_pool_parts, looped));
}

auto reads_of(const Rows& rows, std::span<const Part_reads> parts, std::span<const Program_reads> primitives, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    std::vector<std::flat_set<std::uint32_t>> frames(parts.size());
    const auto merge = [&frames](std::flat_set<std::uint32_t>& held, const Program_reads& reads) {
        held.insert_range(std::sorted_unique, reads.components);
        std::ranges::for_each(reads.parts, [&](std::uint32_t source) { held.insert_range(std::sorted_unique, frames[source]); });
    };
    std::ranges::for_each(order, [&](std::uint32_t part) { merge(frames[part], parts[part].frame); });
    return indices_of(parts) | std::views::transform([&](std::uint32_t part) {
        auto read = frames[part];
        merge(read, parts[part].presence);
        merge(read, parts[part].lettering);
        std::ranges::for_each(slice(primitives, rows.parts[part].primitives), std::bind_front(merge, std::ref(read)));
        return std::move(read).extract();
    }) | std::ranges::to<std::vector>();
}

// --- [REFRESHES]

auto with_refreshes(Rows rows, const Programs& programs, std::span<const Part_reads> parts, std::span<const Program_reads> primitives, std::vector<std::uint32_t> order) -> Rows {
    const auto every = indices_of(rows.parts) | std::ranges::to<std::vector>();
    std::vector<bool> moving(parts.size());
    const auto follows = [&moving](const Program_reads& reads) { return reads.measures || std::ranges::any_of(reads.parts, [&moving](std::uint32_t source) -> bool { return moving[source]; }); };
    std::ranges::for_each(order, [&](std::uint32_t part) { moving[part] = follows(parts[part].frame); });
    const auto turns = [&](std::uint32_t part) { return moving[part] || rows.parts[part].frame_kind == rhino_frame_kind_facing || rows.parts[part].frame_kind == rhino_frame_kind_sized; };
    const auto reframes = [&](std::uint32_t part) { return turns(part) || programs.measured.contains(part); };
    const auto fades = [&rows](std::uint32_t part) {
        return std::ranges::any_of(themes_of(rows, rows.parts[part].style), [](const rhino_style& style) static { return std::bit_cast<ON_Interval>(style.fade).IsIncreasing(); });
    };
    const auto nears = [&rows](std::uint32_t part) { return std::ranges::contains(themes_of(rows, rows.parts[part]), rhino_reveal_near, &rhino_style::reveal); };
    const auto crowds = [&rows](std::uint32_t part) { return rows.parts[rows.parts[part].group].rank != 0U; };
    const bool crowding = std::ranges::any_of(every, [&](std::uint32_t part) { return rows.parts[part].rank != 0U && parts[part].presence.sights; });
    rows.valued = {.frames = order | where([&](std::uint32_t part) { return reframes(part) || rows.parts[part].motions.count != 0U || parts[part].frame.varies; }), .presences = every};
    rows.viewed = {
        .frames = order | where(reframes), .presences = every | where([&](std::uint32_t part) { return turns(part) || fades(part) || nears(part) || crowds(part) || follows(parts[part].presence); })
    };
    rows.sighting = {.presences = every | where([&](std::uint32_t part) { return parts[part].presence.sights || (crowding && crowds(part)); })};
    rows.ranked = every | where([&rows](std::uint32_t part) { return rows.parts[part].rank != 0U; });
    rows.defined = {.frames = std::move(order), .presences = every};
    rows.rulers.clear();
    rows.pictures.clear();
    rows.referencing = false;
    std::ranges::for_each(indices_of(rows.primitives), [&](std::uint32_t index) {
        const auto& primitive = rows.primitives[index];
        const auto& read = primitives[index];
        const auto ruler = as<rhino_ruler>(primitive);
        const bool build = !is_shape<rhino_uuid, rhino_field, rhino_picture>(primitive);
        const bool varying = build && read.varies;
        const auto chosen = [index](bool included) { return included ? std::optional{index} : std::nullopt; };
        rows.defined.primitives.append_range(chosen(build));
        rows.valued.primitives.append_range(chosen(varying));
        rows.viewed.primitives.append_range(chosen(varying && (follows(read) || (!read.parts.empty() && turns(rows.owners[index])))));
        rows.sighting.primitives.append_range(chosen(varying && read.sights));
        rows.rulers.append_range(chosen(ruler.has_value()));
        rows.pictures.append_range(chosen(is_shape<rhino_picture>(primitive)));
        rows.referencing = rows.referencing || is_shape<rhino_uuid>(primitive);
        rows.tracks_pointer = rows.tracks_pointer || is_shape<rhino_field, rhino_inset>(primitive) || (ruler && (ruler->reach > 0.0 || ruler->major_reach > 0.0 || ruler->minor_reach > 0.0));
    });
    rows.nearby = rows.tracks_pointer ? std::vector<std::uint32_t>{} : every | where(nears);
    return rows;
}

// --- [FACTS]

template <typename Row>
constexpr auto words_of(const Row& row) noexcept {
    return std::bit_cast<std::array<std::uint64_t, sizeof(Row) / sizeof(std::uint64_t)>>(row);
}

auto drawn_of(const Rows& rows, const Programs& programs, const rhino_part& part) -> std::uint64_t {
    std::uint64_t digest = std::to_underlying(part.frame_kind);
    const Overloaded word{
        [](double value) static { return std::bit_cast<std::uint64_t>(value); },
        [](float value) static -> std::uint64_t { return std::bit_cast<std::uint32_t>(value); },
        [](auto value) static { return static_cast<std::uint64_t>(value); }
    };
    const auto add = [&](auto... values) { digest = std::ranges::fold_left(std::array{word(values)...}, digest, mixed); };
    const auto form = [&](const auto& row) { digest = std::ranges::fold_left(words_of(row), digest, mixed); };
    const auto geometry = [&](std::uint32_t index) { add(rows.geometries[index].content()); };
    const auto track = [&](const rhino_track& row) {
        add(row.path.degree,
            row.by_length,
            row.path.flags,
            row.curve.kind,
            row.curve.parameter,
            row.mappings.count,
            row.path.places.count,
            row.path.places.count == 0U ? rows.geometries[row.geometry].content() : 0U);
        std::ranges::for_each(slice(rows.track_maps, row.mappings), [&](const rhino_track_map& map) { add(map.curve.kind, map.curve.parameter, map.domain.t0, map.domain.t1); });
    };
    const Scalar_walk walk{rows, [&](const rhino_scalar& scalar) { add(scalar.constant, programs.reads.at(std::bit_cast<std::uint64_t>(scalar.program)).digest); }};
    const auto text = [&](rhino_range range) { add(text_of(rows, range).DataCRC(0U)); };
    const auto label_runs = [&](rhino_range range) {
        std::ranges::for_each(slice(rows.readout_runs, range), [&](const rhino_readout_run& run) {
            add(run.kind, run.field.count);
            text(run.text);
        });
    };
    const auto placements = [&](rhino_range range) {
        std::ranges::for_each(slice(rows.label_places, range), [&](const rhino_label_place& place) { add(place.offset.x, place.offset.y, place.cost, place.horizontal, place.vertical); });
    };
    const auto sources = [&](rhino_range objects, rhino_range detached) {
        std::ranges::for_each(slice(rows.objects, objects), form);
        std::ranges::for_each(slice(rows.inset_geometry, detached), geometry);
    };
    const Overloaded shape_of{
        [&](const rhino_geometry_primitive& shape) {
            add(shape.display, shape.pattern, shape.lighting, shape.gloss, shape.feature_angle);
            geometry(shape.geometry);
            text(shape.texture);
        },
        [](const rhino_place&) static {},
        [&](const rhino_picture& shape) { add(shape.projection); },
        [&](const rhino_sector& shape) {
            form(shape.xaxis);
            form(shape.yaxis);
            add(shape.start_arrow, shape.end_arrow);
        },
        [&](const rhino_path& shape) { add(shape.curve.degree, shape.curve.flags, shape.start_arrow, shape.end_arrow, shape.screen_rectangle, shape.curve.places.count, shape.samples.count); },
        [&](const rhino_ruler& shape) {
            form(shape.plane);
            form(shape.across);
            add(shape.flags,
                shape.spacing,
                shape.tick_spacing,
                shape.major,
                shape.medium,
                shape.minor,
                shape.reach,
                shape.length,
                shape.strength,
                shape.minor_width,
                shape.major_reach,
                shape.minor_reach);
            track(rows.tracks[shape.track]);
            std::ranges::for_each(slice(rows.graduations, shape.graduations), [&](const rhino_graduation& stop) { add(stop.step, stop.marks.count); });
        },
        [&](const One_of<rhino_shape, rhino_uuid> auto& shape) { form(shape); },
        [&](const rhino_label& shape) {
            add(shape.leads, shape.priority, shape.most);
            placements(shape.places);
            label_runs(shape.readout);
            std::ranges::for_each(slice(rows.tracks, shape.track), track);
        },
        [&](const rhino_image& shape) { add(shape.image.pool, shape.image.index, shape.image.generation); },
        [&](const rhino_field& shape) {
            form(shape.plane);
            add(shape.left, shape.bottom, shape.right, shape.top, std::bit_cast<std::uintptr_t>(shape.program));
        },
        [&](const rhino_burst& shape) { add(shape.seed, shape.span, shape.count); },
        [&](const rhino_inset& shape) {
            add(shape.source, shape.filter, shape.clip != 0U, shape.clip == 0U ? 0U : rows.geometries[shape.clip - 1U].content());
            placements(shape.places);
            visit_source(shape,
                Overloaded{
                    [&](const rhino_inset_model& model) {
                        add(model.selection, model.annotations.pool, model.annotations.index, model.annotations.generation);
                        form(model.viewport);
                        form(model.mode);
                        sources(model.objects, model.geometry);
                        std::ranges::for_each(slice(rows.inset_layers, model.layers), [&](const rhino_inset_layer& layer) {
                            form(layer.mode);
                            add(layer.ink.argb);
                            sources(layer.objects, layer.geometry);
                        });
                    },
                    form
                });
        }
    };
    form(part.xaxis);
    form(part.yaxis);
    form(part.viewport);
    const auto motions = slice(rows.motions, part.motions);
    walk(part.origin, part.repeat, part.repeat_offset, part.repeat_rotation, motions);
    std::ranges::for_each(motions, [&](const rhino_motion& motion) {
        form(motion.plane);
        add(motion.kind, motion.axes, motion.flags, motion.components.count);
        std::ranges::for_each(indices_of(motion.components), [&](std::uint32_t index) {
            const auto id = rows.components[index].id;
            add(id != 0U, id == 0U ? index : id);
        });
        std::ranges::for_each(stated_track_of(rows, motion), track);
    });
    std::ranges::for_each(slice(rows.primitives, part.primitives), [&](const Primitive& primitive) {
        add(primitive.shape.index(), primitive.hatch_pitch, primitive.hatch_angle);
        primitive.shape.visit(shape_of);
        std::ranges::for_each(slice(rows.gradients, primitive.fill), [&](const rhino_gradient& gradient) {
            add(gradient.type, gradient.stops.count);
            std::ranges::for_each(slice(rows.stops, gradient.stops), [&](const rhino_stop& stop) { add(stop.color.argb); });
        });
        walk(primitive);
    });
    return digest;
}

auto facts_of(const Rows& rows, const Programs& programs, std::uint32_t index, std::vector<std::uint32_t> reads) -> Part_facts {
    const rhino_part& part = rows.parts[index];
    const rhino_input& input = part.input;
    const rhino_range chosen = input.kind == rhino_input_kind_choose ? rhino_range{.first = input.component, .count = 1U} : rhino_range{};
    std::flat_set<std::uint32_t> writes{std::from_range, indices_of(chosen)};
    writes.insert_range(components_of(drag_motions(rows, index)));
    writes.insert_range(components_of(slice(rows.joins, input.kind == rhino_input_kind_enclose ? input.joins : rhino_range{})));
    const bool locked = std::ranges::any_of(writes, [&rows](std::uint32_t component) { return is_locked(rows, component); });
    writes.insert_range(components_of(drag_slice(rows, index, rows.joins, &rhino_drag::joins)));
    writes.insert_range(drag_of(rows, index).transform([](const rhino_drag& drag) { return indices_of(drag.pressure); }).value_or(indices_of(rhino_range{})));
    Part_facts facts{
        .reads = std::move(reads),
        .writes = std::move(writes).extract(),
        .drawn = drawn_of(rows, programs, part),
        .locked = locked,
        .responsive = input.kind != rhino_input_kind_passive || part.step.count != 0U || part.scroll.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U
    };
    std::ranges::for_each(indices_of(part.primitives), [&](std::uint32_t at) {
        const auto& primitive = rows.primitives[at];
        const bool point = is_shape<rhino_place>(primitive);
        (point ? facts.points : facts.strokes).push_back(at);
        facts.repeated.append_range(!point && !is_shape<rhino_label, rhino_ruler, rhino_picture>(primitive) ? std::optional{at} : std::nullopt);
        facts.field = facts.field || is_shape<rhino_field>(primitive);
        facts.picture = facts.picture || is_shape<rhino_picture>(primitive);
    });
    return facts;
}

// --- [PREPARATION]

auto own_primitives(Rows rows) -> std::expected<Rows, Refusal> {
    const auto unowned = static_cast<std::uint32_t>(rows.parts.size());
    rows.owners.assign(rows.primitives.size(), unowned);
    return each(indices_of(rows.parts), [&](std::uint32_t part) {
        return each(
            slice(rows.owners, rows.parts[part].primitives),
            [&](std::uint32_t& owner) { return require(std::exchange(owner, part) == unowned, values::Rhino_error::invalid); },
            refused_in(rhino_display_pool_primitives, rows.parts[part].primitives.first));
    }).and_then([&] {
        const auto missing = std::ranges::find(rows.owners, unowned);
        return require(missing == rows.owners.end(), values::Rhino_error::invalid)
            .transform_error(refused_in(rhino_display_pool_primitives, static_cast<std::uint32_t>(missing - rows.owners.begin())))
            .transform([&] { return std::move(rows); });
    });
}

auto order_parts(Rows rows, const Programs& programs) -> std::expected<Rows, Refusal> {
    const auto parts = rows.parts | std::views::transform(std::bind_front(part_reads, std::cref(rows), std::cref(programs))) | std::ranges::to<std::vector>();
    const auto primitives = rows.primitives | std::views::transform([&](const Primitive& primitive) { return reads_in(rows, programs, primitive); }) | std::ranges::to<std::vector>();
    const auto sighting = std::ranges::find_if(parts, [](const Part_reads& part) static { return part.frame.sights; });
    return require(sighting == parts.end(), values::Rhino_error::invalid)
        .transform_error(refused_in(rhino_display_pool_parts, static_cast<std::uint32_t>(std::ranges::distance(parts.begin(), sighting))))
        .and_then([&] { return order_of(parts); })
        .transform([&](std::vector<std::uint32_t> order) {
            auto reads = reads_of(rows, parts, primitives, order);
            rows.facts =
                std::views::zip_transform(
                    [&](std::uint32_t index, std::vector<std::uint32_t> read) { return facts_of(rows, programs, index, std::move(read)); }, indices_of(rows.parts), reads | std::views::as_rvalue)
                | std::ranges::to<std::vector>();
            std::optional<std::uint32_t> menu;
            std::ranges::for_each(indices_of(rows.parts), [&](std::uint32_t part) {
                const auto& row = rows.parts[part];
                rows.facts[row.group].members.push_back(part);
                menu = menu_backdrop(row) ? std::optional{part} : magic_enum::enum_flags_test(row.flags, rhino_part_flags_menu) ? menu : std::nullopt;
                rows.facts[part].menu = menu;
            });
            std::ranges::for_each(order, [&](std::uint32_t part) {
                const Program_reads& frame = parts[part].frame;
                rows.facts[part].pinned = frame.pins || std::ranges::any_of(frame.parts, [&rows](std::uint32_t source) { return rows.facts[source].pinned; });
            });
            return with_refreshes(std::move(rows), programs, parts, primitives, std::move(order));
        });
}

}

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal> {
    return own_primitives(std::move(rows)).and_then([](Rows owned) { return measure_programs(owned).and_then([&](const Programs& programs) { return order_parts(std::move(owned), programs); }); });
}

}
