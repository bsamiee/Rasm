#include "rhino/runtime/decoding.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/drawing.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Operand : std::uint8_t {
    Leaf,
    Component,
    Placed,
    State,
    Binary,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(RasmRhinoPlace) / sizeof(RasmRhinoScalar));

constexpr std::uint32_t pair = 2U;

constexpr std::uint32_t hsva = 4U;

static_assert(RasmRhinoStyleStateCount == RasmRhinoStyleStateFaulted + 1);

// --- [MODELS] --------------------------------------------------------------------------

struct Stack {
    std::size_t current;
    std::size_t deepest;
};

struct Reads {
    std::vector<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

template <typename... Values>
auto all(const std::expected<Values, Refusal>&... checks) -> std::expected<void, Refusal> {
    const std::array<std::optional<Refusal>, sizeof...(Values)> refusals{(checks ? std::optional<Refusal>{} : std::optional{checks.error()})...};
    const auto refused = std::ranges::find_if(refusals, [](const std::optional<Refusal>& refusal) { return refusal.has_value(); });
    return refused == refusals.end() ? std::expected<void, Refusal>{} : std::unexpected{**refused};
}

auto within(std::size_t size, std::uint32_t index) -> std::expected<void, Refusal> { return require(index < size, Refusal::Outside); }

auto within(std::size_t size, RasmRhinoRange range) -> std::expected<void, Refusal> { return require(holds(size, range), Refusal::Outside); }

auto within(std::size_t size, RasmRhinoRange range, std::uint32_t step) -> std::expected<void, Refusal> {
    return within(size, range).and_then([range, step] { return require(range.count % step == 0U, Refusal::Invalid); });
}

auto either(std::size_t size, RasmRhinoRange range, std::uint32_t count) -> std::expected<void, Refusal> {
    return within(size, range).and_then([range, count] { return require(range.count == 0U || range.count == count, Refusal::Invalid); });
}

auto check_style(const Rows& rows, std::uint32_t style) -> std::expected<void, Refusal> { return within(rows.alternate == 0U ? rows.styles.size() : std::size_t{rows.alternate}, style); }

template <auto Decode, std::integral Face>
auto from_unsigned(Face value) -> std::expected<std::invoke_result_t<decltype(Decode), unsigned int>, Refusal> {
    return require(std::in_range<unsigned int>(value), Refusal::Invalid).and_then([value] {
        const auto host = Decode(static_cast<unsigned int>(value));
        return require(std::cmp_equal(std::to_underlying(host), value), Refusal::Invalid).transform([host] { return host; });
    });
}

auto check(const Rows& rows, const RasmRhinoComponent& component) -> std::expected<void, Refusal> {
    return all(either(rows.scalars.size(), component.rest, 1U),
               within(rows.formats.size(), component.format),
               flag_set_of<RasmRhinoComponentFlagBitsLogarithmic, RasmRhinoComponentFlagBitsAdaptive, RasmRhinoComponentFlagBitsLocked>(component.flags));
}

auto check(const Rows&, const RasmRhinoPiece& piece) -> std::expected<void, Refusal> { return all(positive(piece.radix)); }

auto check(const Rows& rows, const RasmRhinoFormat& format) -> std::expected<void, Refusal> {
    return all(within(rows.texts.size(), format.items),
               within(rows.pieces.size(), format.pieces),
               enumerator_of<RasmRhinoFormatKindLength, RasmRhinoFormatKindAngle, RasmRhinoFormatKindNumber, RasmRhinoFormatKindSplit, RasmRhinoFormatKindItem>(format.kind),
               from_unsigned<&ON_DimStyle::AngleFormatFromUnsigned>(format.angle),
               require(format.dimension >= 0 && std::cmp_less_equal(format.dimension, coordinates), Refusal::Invalid));
}

auto check(const Rows& rows, const RasmRhinoGraduation& graduation) -> std::expected<void, Refusal> {
    return all(within(rows.scalars.size(), graduation.marks),
               within(rows.formats.size(), graduation.format),
               graduation.marks.count != 0U ? std::expected<double, Refusal>{graduation.step} : positive(graduation.step));
}

auto check(const Rows& rows, const RasmRhinoStop& stop) -> std::expected<void, Refusal> { return either(rows.scalars.size(), stop.color_components, hsva); }

auto check(const Rows& rows, const RasmRhinoPaint& paint) -> std::expected<void, Refusal> {
    return all(within(rows.stops.size(), paint.stops), either(rows.scalars.size(), paint.color_components, hsva));
}

auto check(const Rows& rows, const RasmRhinoSurface& surface) -> std::expected<void, Refusal> {
    const auto length = [](float value) { return require(std::isfinite(value) && value >= 0.0F, Refusal::Invalid); };
    return all(check(rows, surface.fill),
               check(rows, surface.stroke),
               check(rows, surface.ink),
               check(rows, surface.halo),
               transition_of(surface.transition),
               length(surface.halo_width),
               length(surface.dash_on),
               length(surface.dash_off));
}

auto check(const Rows& rows, const RasmRhinoStyle& style) -> std::expected<void, Refusal> {
    return std::ranges::fold_left(style.states,
                                  all(check(rows, style.preview), within(rows.fonts.size(), style.font), point_styles.decode(style.point_style), flag_set_of<RasmRhinoStyleFlagBitsUpper>(style.flags)),
                                  [&rows](std::expected<void, Refusal> checked, const RasmRhinoSurface& surface) { return checked.and_then([&rows, &surface] { return check(rows, surface); }); });
}

auto check(const Rows& rows, const RasmRhinoGradient& gradient) -> std::expected<void, Refusal> {
    return all(within(rows.stops.size(), gradient.stops),
               enumerator_of<ON_GradientType::None, ON_GradientType::Linear, ON_GradientType::Radial, ON_GradientType::LinearDisabled, ON_GradientType::RadialDisabled>(
                   static_cast<ON_GradientType>(gradient.type)));
}

auto check(const Rows& rows, const RasmRhinoReadingRun& reading) -> std::expected<void, Refusal> {
    return enumerator_of<RasmRhinoReadingKindText, RasmRhinoReadingKindValue, RasmRhinoReadingKindDisplacement>(reading.kind).and_then([&rows, &reading](RasmRhinoReadingKind kind) {
        return kind == RasmRhinoReadingKindValue ? within(rows.formats.size(), reading.format) : std::expected<void, Refusal>{};
    });
}

auto check(const Rows& rows, const RasmRhinoRail& rail) -> std::expected<void, Refusal> {
    return all(within(rows.scalars.size(), rail.places, coordinates), flag_set_of<RasmRhinoRailFlagBitsByLength, RasmRhinoRailFlagBitsLogarithmic>(rail.flags)).and_then([&rows, &rail] {
        return rail.places.count != 0U
                   ? require(rail.places.count >= pair * coordinates && rail.degree >= 1, Refusal::Invalid)
                   : within(rows.geometries.size(), rail.geometry).and_then([&rows, &rail] { return cast<ON_Curve>(*rows.geometries[rail.geometry]).transform([](const ON_Curve&) {}); });
    });
}

auto check(const Rows& rows, const RasmRhinoMotion& motion) -> std::expected<void, Refusal> {
    return all(
        within(rows.scalars.size(), motion.spans, pair),
        within(rows.components.size(), motion.components),
        require(motion.spans.count == 0U || motion.spans.count == pair * motion.components.count, Refusal::Invalid),
        require(motion.axes < (1U << coordinates), Refusal::Invalid),
        plane_of(motion.plane),
        flag_set_of<RasmRhinoMotionFlagBitsTurns>(motion.flags),
        enumerator_of<RasmRhinoMotionKindTranslate, RasmRhinoMotionKindTurn, RasmRhinoMotionKindScale, RasmRhinoMotionKindAlong>(motion.kind).and_then([&rows, &motion](RasmRhinoMotionKind kind) {
            return kind == RasmRhinoMotionKindAlong ? within(rows.rails.size(), motion.rail) : require(std::cmp_less_equal(std::popcount(motion.axes), motion.components.count), Refusal::Invalid);
        }));
}

auto check(const Rows& rows, const RasmRhinoJoin& join) -> std::expected<void, Refusal> { return within(rows.components.size(), join.component); }

auto check(const Rows& rows, const RasmRhinoConstraint& constraint) -> std::expected<void, Refusal> {
    return enumerator_of<RasmRhinoConstraintKindNone,
                         RasmRhinoConstraintKindLine,
                         RasmRhinoConstraintKindArc,
                         RasmRhinoConstraintKindCircle,
                         RasmRhinoConstraintKindPlane,
                         RasmRhinoConstraintKindSphere,
                         RasmRhinoConstraintKindCylinder,
                         RasmRhinoConstraintKindGeometry,
                         RasmRhinoConstraintKindConstructionPlane,
                         RasmRhinoConstraintKindTargetPlane,
                         RasmRhinoConstraintKindVirtualPlane>(constraint.kind)
        .and_then([&rows, &constraint](RasmRhinoConstraintKind kind) {
            return kind == RasmRhinoConstraintKindGeometry ? within(rows.geometries.size(), constraint.data.geometry) : std::expected<void, Refusal>{};
        });
}

auto check(const Rows& rows, const RasmRhinoDrag& drag) -> std::expected<void, Refusal> {
    const std::size_t scalars = rows.scalars.size();
    return all(check(rows, drag.constraint),
               either(scalars, drag.base, coordinates),
               either(scalars, drag.distance, 1U),
               within(rows.motions.size(), drag.motions),
               within(scalars, drag.limits, pair),
               within(rows.joins.size(), drag.joins),
               within(scalars, drag.snaps),
               within(scalars, drag.snap_points, coordinates),
               within(scalars, drag.construction_points, coordinates),
               within(rows.objects.size(), drag.previews),
               either(rows.components.size(), drag.pressure, 1U),
               flag_set_of<RasmRhinoDragFlagBitsObjectSnap,
                           RasmRhinoDragFlagBitsOrtho,
                           RasmRhinoDragFlagBitsTrackingLine,
                           RasmRhinoDragFlagBitsFrom,
                           RasmRhinoDragFlagBitsTab,
                           RasmRhinoDragFlagBitsCurveMarks,
                           RasmRhinoDragFlagBitsThroughBase,
                           RasmRhinoDragFlagBitsProjectsSnaps,
                           RasmRhinoDragFlagBitsOffObject>(drag.flags));
}

auto check(const Rows& rows, const RasmRhinoInput& input) -> std::expected<void, Refusal> {
    return all(within(rows.joins.size(), input.joins), within(rows.scalars.size(), input.places, coordinates)).and_then([&rows, &input] -> std::expected<void, Refusal> {
        switch (input.kind) {
        case RasmRhinoInputKindPassive:
        case RasmRhinoInputKindPress:
            return {};
        case RasmRhinoInputKindCarry:
            return check_style(rows, input.candidate_style);
        case RasmRhinoInputKindChoose:
            return within(rows.components.size(), input.component);
        case RasmRhinoInputKindHold:
            return within(rows.drags.size(), input.drag);
        case RasmRhinoInputKindEnclose:
            return require(input.places.count == coordinates * input.joins.count, Refusal::Invalid);
        }
        return std::unexpected{Refusal::Invalid};
    });
}

auto check(const Rows& rows, const RasmRhinoPath& path) -> std::expected<void, Refusal> {
    const std::size_t scalars = rows.scalars.size();
    const bool sampled = path.samples.count != 0U;
    return all(
        within(scalars, path.places, coordinates),
        within(scalars, path.samples),
        either(scalars, path.spans, pair * pair),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.start_arrow),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.end_arrow),
        flag_set_of<RasmRhinoPathFlagBitsInterpolated, RasmRhinoPathFlagBitsClosed>(path.flags),
        require(path.degree >= 1 && (sampled ? path.places.count == 0U && path.samples.count >= pair && path.spans.count == pair * pair : path.places.count >= pair * coordinates), Refusal::Invalid));
}

auto check(const Rows& rows, const RasmRhinoRuler& ruler) -> std::expected<void, Refusal> {
    return all(has_flag(ruler.flags, RasmRhinoRulerFlagBitsFacesPlane) ? plane_of(ruler.plane).transform([](const ON_Plane&) {}) : std::expected<void, Refusal>{},
               within(rows.graduations.size(), ruler.graduations),
               within(rows.rails.size(), ruler.rail),
               check_style(rows, ruler.label_style),
               positive(static_cast<double>(ruler.spacing)),
               flag_set_of<RasmRhinoRulerFlagBitsLabels,
                           RasmRhinoRulerFlagBitsLeft,
                           RasmRhinoRulerFlagBitsRight,
                           RasmRhinoRulerFlagBitsFacesNormal,
                           RasmRhinoRulerFlagBitsFacesPlane,
                           RasmRhinoRulerFlagBitsTurned,
                           RasmRhinoRulerFlagBitsSnaps>(ruler.flags));
}

auto check(const RasmRhinoShape& shape) -> std::expected<void, Refusal> {
    const RasmRhinoSweep& sweep = shape.sweep;
    const auto lines = [](std::int32_t count) { return count >= 0 && count != 1; };
    return all(enumerator_of<RasmRhinoShapeKindBox, RasmRhinoShapeKindPlane, RasmRhinoShapeKindEllipsoid, RasmRhinoShapeKindCylinder>(shape.kind),
               flag_set_of<RasmRhinoShapeFlagBitsCapped, RasmRhinoShapeFlagBitsNormalForward, RasmRhinoShapeFlagBitsNormalBackward>(shape.flags),
               require(lines(sweep.latitudes) && lines(sweep.longitudes) && sweep.latitude_highlight >= 0 && sweep.longitude_highlight >= 0, Refusal::Invalid));
}

auto check(const Rows& rows, const RasmRhinoLabel& label) -> std::expected<void, Refusal> {
    return all(within(rows.readings.size(), label.readings),
               either(rows.scalars.size(), label.along, coordinates),
               from_unsigned<&ON::TextHorizontalAlignmentFromUnsigned>(label.horizontal),
               from_unsigned<&ON::TextVerticalAlignmentFromUnsigned>(label.vertical));
}

auto check(const Rows& rows, const RasmRhinoPrimitive& primitive) -> std::expected<void, Refusal> {
    const RasmRhinoPrimitiveData& data = primitive.data;
    return either(rows.gradients.size(), primitive.fill, 1U).and_then([&rows, &primitive, &data] -> std::expected<void, Refusal> {
        switch (primitive.kind) {
        case RasmRhinoPrimitiveKindGeometry:
            return within(rows.geometries.size(), data.geometry.geometry).and_then([&rows, &data] { return require(drawn(*rows.geometries[data.geometry.geometry]), Refusal::Unsupported); });
        case RasmRhinoPrimitiveKindPoint:
        case RasmRhinoPrimitiveKindImage:
        case RasmRhinoPrimitiveKindObject:
            return {};
        case RasmRhinoPrimitiveKindSector:
            return all(
                plane_of(data.sector.plane), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(data.sector.start_arrow), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(data.sector.end_arrow));
        case RasmRhinoPrimitiveKindPath:
            return check(rows, data.path);
        case RasmRhinoPrimitiveKindRuler:
            return check(rows, data.ruler);
        case RasmRhinoPrimitiveKindShape:
            return check(data.shape);
        case RasmRhinoPrimitiveKindLabel:
            return check(rows, data.label);
        }
        return std::unexpected{Refusal::Invalid};
    });
}

auto check(const Rows& rows, const RasmRhinoPart& part) -> std::expected<void, Refusal> {
    return all(check(rows, part.input),
               within(rows.primitives.size(), part.primitives),
               within(rows.motions.size(), part.motions),
               within(rows.readings.size(), part.readout),
               either(rows.components.size(), part.step, 1U),
               require(part.secondary.count <= 1U, Refusal::Invalid),
               either(rows.geometries.size(), part.projection, 1U),
               within(rows.parts.size(), part.group),
               check_style(rows, part.style),
               check_style(rows, part.readout_style),
               plane_of(part.frame),
               flag_set_of<RasmRhinoPartFlagBitsDisabled>(part.flags),
               enumerator_of<RasmRhinoFrameKindModel, RasmRhinoFrameKindSized, RasmRhinoFrameKindFacing, RasmRhinoFrameKindScreen>(part.frame_kind))
        .and_then(
            [&rows, &part] { return part.projection.count == 0U ? std::expected<void, Refusal>{} : cast<ON_Viewport>(*rows.geometries[part.projection.first]).transform([](const ON_Viewport&) {}); });
}

auto check(const Rows& rows, const RasmRhinoCell& cell) -> std::expected<void, Refusal> {
    return all(within(rows.parts.size(), cell.parts), within(rows.panels.size(), cell.panel), check_style(rows, cell.style)).and_then([&rows, &cell] -> std::expected<void, Refusal> {
        switch (cell.kind) {
        case RasmRhinoCellKindRow:
        case RasmRhinoCellKindEntry:
            return {};
        case RasmRhinoCellKindDrawn:
            return within(rows.components.size(), RasmRhinoRange{.first = cell.component, .count = pair});
        case RasmRhinoCellKindList:
            return within(rows.components.size(), cell.component);
        }
        return std::unexpected{Refusal::Invalid};
    });
}

auto check(const Rows& rows, const RasmRhinoPanel& panel) -> std::expected<void, Refusal> {
    return all(either(rows.scalars.size(), panel.tracked, coordinates),
               flag_set_of<RasmRhinoPanelFlagBitsFillsWidth, RasmRhinoPanelFlagBitsAtPointer>(panel.flags),
               require(panel.dismissed.count <= 1U, Refusal::Invalid),
               check_style(rows, panel.style),
               enumerator_of<ControlHorizontalAlignment::Left, ControlHorizontalAlignment::Center, ControlHorizontalAlignment::Right, ControlHorizontalAlignment::Stretch>(
                   static_cast<ControlHorizontalAlignment>(panel.horizontal)),
               enumerator_of<ControlVerticalAlignment::Top, ControlVerticalAlignment::Center, ControlVerticalAlignment::Bottom, ControlVerticalAlignment::Stretch>(
                   static_cast<ControlVerticalAlignment>(panel.vertical)));
}

auto check(const Rows& rows) -> std::expected<void, Refusal> {
    return all(require(rows.values.size() == rows.components.size() && std::ranges::all_of(rows.values, [](double value) { return std::isfinite(value); }), Refusal::Invalid),
               require(rows.alternate == 0U || rows.styles.size() == pair * std::size_t{rows.alternate}, Refusal::Invalid),
               flag_set_of<RasmRhinoPresenceFlagBitsHidden, RasmRhinoPresenceFlagBitsDisabled, RasmRhinoPresenceFlagBitsFollows, RasmRhinoPresenceFlagBitsDark>(rows.presence),
               either(rows.components.size(), rows.frame, plane_components),
               require(std::isfinite(rows.refresh) && rows.refresh >= 0.0, Refusal::Invalid),
               positive(rows.scale));
}

template <typename Row>
auto each(const Rows& rows, const std::vector<Row>& pool) -> std::expected<void, Refusal> {
    return std::ranges::fold_left(
        pool, std::expected<void, Refusal>{}, [&rows](std::expected<void, Refusal> checked, const Row& row) { return checked.and_then([&rows, &row] { return check(rows, row); }); });
}

auto check_rows(Rows rows) -> std::expected<Rows, Refusal> {
    return all(check(rows),
               each(rows, rows.components),
               each(rows, rows.pieces),
               each(rows, rows.formats),
               each(rows, rows.graduations),
               each(rows, rows.stops),
               each(rows, rows.gradients),
               each(rows, rows.styles),
               each(rows, rows.readings),
               each(rows, rows.rails),
               each(rows, rows.motions),
               each(rows, rows.joins),
               each(rows, rows.drags),
               each(rows, rows.primitives),
               each(rows, rows.parts),
               each(rows, rows.cells),
               each(rows, rows.panels))
        .transform([&rows] { return std::move(rows); });
}

auto check_image(const Pool<Image>& images, const RasmRhinoStyle& style) -> std::expected<void, Refusal> {
    return style.shadow.image.pool == 0U ? std::expected<void, Refusal>{} : images.find(style.shadow.image).and_then([](const Image& image) {
        return image.visit(Overloaded{
            [](const Bitmap&) { return std::expected<void, Refusal>{}; },
            [](const Svg&) -> std::expected<void, Refusal> { return std::unexpected{Refusal::Mismatched}; },
        });
    });
}

auto check_image(const Pool<Image>& images, const RasmRhinoPrimitive& primitive) -> std::expected<void, Refusal> {
    return primitive.kind != RasmRhinoPrimitiveKindImage || primitive.data.image.svg.count != 0U ? std::expected<void, Refusal>{}
                                                                                                 : images.find(primitive.data.image.image).transform([](const Image&) {});
}

template <typename Row>
auto each_image(const Pool<Image>& images, const std::vector<Row>& pool) -> std::expected<void, Refusal> {
    return std::ranges::fold_left(
        pool, std::expected<void, Refusal>{}, [&images](std::expected<void, Refusal> checked, const Row& row) { return checked.and_then([&images, &row] { return check_image(images, row); }); });
}

auto check_images(const Pool<Image>& images, Rows rows) -> std::expected<Rows, Refusal> {
    return all(each_image(images, rows.styles), each_image(images, rows.primitives)).transform([&rows] { return std::move(rows); });
}

// --- [POOLS]

template <auto Elements, auto Count, auto Column>
auto copy(const RasmRhinoDisplayList& face, Rows& rows) -> std::expected<void, Refusal> {
    return elements_of(face.*Elements, face.*Count).transform([&rows](auto elements) {
        rows.*Column = elements | std::views::transform([](const auto& element) { return std::bit_cast<std::ranges::range_value_t<std::remove_reference_t<decltype(rows.*Column)>>>(element); })
                       | std::ranges::to<std::vector>();
    });
}

auto copy_pools(const RasmRhinoDisplayList& face) -> std::expected<Rows, Refusal> {
    Rows rows{};
    return all(copy<&RasmRhinoDisplayList::components, &RasmRhinoDisplayList::component_count, &Rows::components>(face, rows),
               copy<&RasmRhinoDisplayList::values, &RasmRhinoDisplayList::value_count, &Rows::values>(face, rows),
               copy<&RasmRhinoDisplayList::operations, &RasmRhinoDisplayList::operation_count, &Rows::operations>(face, rows),
               copy<&RasmRhinoDisplayList::scalars, &RasmRhinoDisplayList::scalar_count, &Rows::scalars>(face, rows),
               copy<&RasmRhinoDisplayList::pieces, &RasmRhinoDisplayList::piece_count, &Rows::pieces>(face, rows),
               copy<&RasmRhinoDisplayList::formats, &RasmRhinoDisplayList::format_count, &Rows::formats>(face, rows),
               copy<&RasmRhinoDisplayList::graduations, &RasmRhinoDisplayList::graduation_count, &Rows::graduations>(face, rows),
               copy<&RasmRhinoDisplayList::stops, &RasmRhinoDisplayList::stop_count, &Rows::stops>(face, rows),
               copy<&RasmRhinoDisplayList::gradients, &RasmRhinoDisplayList::gradient_count, &Rows::gradients>(face, rows),
               copy<&RasmRhinoDisplayList::styles, &RasmRhinoDisplayList::style_count, &Rows::styles>(face, rows),
               copy<&RasmRhinoDisplayList::readings, &RasmRhinoDisplayList::reading_count, &Rows::readings>(face, rows),
               copy<&RasmRhinoDisplayList::rails, &RasmRhinoDisplayList::rail_count, &Rows::rails>(face, rows),
               copy<&RasmRhinoDisplayList::motions, &RasmRhinoDisplayList::motion_count, &Rows::motions>(face, rows),
               copy<&RasmRhinoDisplayList::joins, &RasmRhinoDisplayList::join_count, &Rows::joins>(face, rows),
               copy<&RasmRhinoDisplayList::drags, &RasmRhinoDisplayList::drag_count, &Rows::drags>(face, rows),
               copy<&RasmRhinoDisplayList::primitives, &RasmRhinoDisplayList::primitive_count, &Rows::primitives>(face, rows),
               copy<&RasmRhinoDisplayList::parts, &RasmRhinoDisplayList::part_count, &Rows::parts>(face, rows),
               copy<&RasmRhinoDisplayList::cells, &RasmRhinoDisplayList::cell_count, &Rows::cells>(face, rows),
               copy<&RasmRhinoDisplayList::panels, &RasmRhinoDisplayList::panel_count, &Rows::panels>(face, rows),
               copy<&RasmRhinoDisplayList::keys, &RasmRhinoDisplayList::key_count, &Rows::keys>(face, rows),
               copy<&RasmRhinoDisplayList::texts, &RasmRhinoDisplayList::text_count, &Rows::texts>(face, rows),
               copy<&RasmRhinoDisplayList::objects, &RasmRhinoDisplayList::object_count, &Rows::objects>(face, rows))
        .transform([&face, &rows] {
            rows.refresh = face.refresh;
            rows.scale = face.scale;
            rows.singular = face.singular;
            rows.plural = face.plural;
            rows.frame = face.frame;
            rows.presence = face.presence;
            rows.alternate = face.alternate;
            return std::move(rows);
        });
}

auto reuse(std::optional<const Rows&> prior, std::size_t index) -> std::expected<std::shared_ptr<const ON_Geometry>, Refusal> {
    return prior && index < prior->geometries.size() ? std::expected<std::shared_ptr<const ON_Geometry>, Refusal>{prior->geometries[index]} : std::unexpected{Refusal::Outside};
}

auto adopt(const ON_Geometry& source) -> std::expected<std::shared_ptr<const ON_Geometry>, Refusal> {
    return require(ON_Point::Cast(&source) == nullptr, Refusal::Invalid).and_then([&source] {
        std::unique_ptr<ON_Geometry> duplicate{source.Duplicate()};
        return duplicate ? std::expected<std::shared_ptr<const ON_Geometry>, Refusal>{std::move(duplicate)} : std::unexpected{Refusal::Declined};
    });
}

auto adopt_geometries(Rows rows, const RasmRhinoDisplayList& face, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return elements_of(face.geometries, face.geometry_count)
        .and_then([prior](std::span<const void* const> pointers) {
            const std::vector<std::size_t> indices = std::views::indices(pointers.size()) | std::ranges::to<std::vector>();
            return decode_each(std::span<const std::size_t>{indices},
                               [prior, pointers](std::size_t index) { return pointers[index] == nullptr ? reuse(prior, index) : adopt(*static_cast<const ON_Geometry*>(pointers[index])); });
        })
        .transform([&rows](std::vector<std::shared_ptr<const ON_Geometry>> geometries) {
            rows.geometries = std::move(geometries);
            return std::move(rows);
        });
}

// --- [TEXT]

auto widen(std::span<const std::uint16_t> utf16) -> std::expected<ON_wString, Refusal> {
    return utf16.empty() ? std::expected<ON_wString, Refusal>{ON_wString{}} : require(std::in_range<int>(utf16.size()), Refusal::Outside).and_then([utf16] {
        const ON_UnicodeErrorParameters& masked = ON_UnicodeErrorParameters::MaskErrors;
        const int count = static_cast<int>(utf16.size());
        const int length = ON_ConvertUTF16ToWideChar(0, utf16.data(), count, nullptr, 0, nullptr, masked.m_error_mask, masked.m_error_code_point, nullptr);
        ON_wString text;
        wchar_t* const buffer = length > 0 ? text.SetLength(static_cast<std::size_t>(length)) : nullptr;
        return require(buffer != nullptr && ON_ConvertUTF16ToWideChar(0, utf16.data(), count, buffer, length, nullptr, masked.m_error_mask, masked.m_error_code_point, nullptr) == length,
                       Refusal::Invalid)
            .transform([&text] { return std::move(text); });
    });
}

auto ranges_of(const Rows& rows, std::span<const RasmRhinoFont> fonts) -> std::vector<RasmRhinoRange> {
    const auto kind = [](RasmRhinoPrimitiveKind wanted) { return [wanted](const RasmRhinoPrimitive& primitive) { return primitive.kind == wanted; }; };
    std::vector<RasmRhinoRange> ranges{RasmRhinoRange{.first = 0U, .count = 0U}, rows.singular, rows.plural};
    ranges.append_range(rows.texts);
    ranges.append_range(rows.pieces | std::views::transform(&RasmRhinoPiece::separator));
    ranges.append_range(rows.formats | std::views::transform(&RasmRhinoFormat::suffix));
    ranges.append_range(rows.formats | std::views::transform(&RasmRhinoFormat::unset));
    ranges.append_range(fonts | std::views::transform(&RasmRhinoFont::family));
    ranges.append_range(rows.readings | std::views::transform(&RasmRhinoReadingRun::text));
    ranges.append_range(rows.parts | std::views::transform(&RasmRhinoPart::tooltip));
    ranges.append_range(rows.cells | std::views::transform(&RasmRhinoCell::text));
    ranges.append_range(rows.cells | std::views::transform(&RasmRhinoCell::caption));
    ranges.append_range(rows.cells | std::views::transform(&RasmRhinoCell::placeholder));
    ranges.append_range(rows.primitives | std::views::filter(kind(RasmRhinoPrimitiveKindGeometry))
                        | std::views::transform([](const RasmRhinoPrimitive& primitive) { return primitive.data.geometry.texture; }));
    ranges.append_range(rows.primitives | std::views::filter(kind(RasmRhinoPrimitiveKindImage)) | std::views::transform([](const RasmRhinoPrimitive& primitive) { return primitive.data.image.svg; }));
    return ranges;
}

auto strings_of(std::span<const std::uint16_t> characters, std::vector<RasmRhinoRange> ranges) -> std::expected<std::flat_map<std::uint64_t, ON_wString>, Refusal> {
    return require(std::ranges::all_of(ranges, std::bind_front(holds, characters.size())), Refusal::Outside)
        .and_then([characters, &ranges] {
            std::ranges::sort(ranges, {}, key_of);
            const auto [first, last] = std::ranges::unique(ranges, {}, key_of);
            ranges.erase(first, last);
            return decode_each(std::span<const RasmRhinoRange>{ranges}, [characters](RasmRhinoRange range) { return widen(characters.subspan(range.first, range.count)); });
        })
        .transform([&ranges](std::vector<ON_wString> texts) {
            return std::flat_map<std::uint64_t, ON_wString>{std::sorted_unique, ranges | std::views::transform(key_of) | std::ranges::to<std::vector>(), std::move(texts)};
        });
}

auto font_of(const Rows& rows, const RasmRhinoFont& font) -> std::expected<std::reference_wrapper<const ON_Font>, Refusal> {
    return build_from(
               [&rows, &font](ON_Font::Weight weight, ON_Font::Style style, ON_Font::Stretch stretch) {
                   return present(ON_Font::GetManagedFont(static_cast<const wchar_t*>(text_of(rows, font.family)),
                                                          weight,
                                                          style,
                                                          stretch,
                                                          ON_Font::Default.IsUnderlined(),
                                                          ON_Font::Default.IsStrikethrough(),
                                                          ON_FontMetrics::DefaultLineFeedRatio,
                                                          ON_Font::Default.LogfontCharSet()),
                                  Refusal::Invalid);
               },
               from_unsigned<&ON_Font::FontWeightFromUnsigned>(font.weight),
               from_unsigned<&ON_Font::FontStyleFromUnsigned>(font.style),
               from_unsigned<&ON_Font::FontStretchFromUnsigned>(font.stretch))
        .and_then(std::identity{});
}

auto decode_text(Rows rows, const RasmRhinoDisplayList& face) -> std::expected<Rows, Refusal> {
    return elements_of(face.fonts, face.font_count)
        .and_then([&rows, &face](std::span<const RasmRhinoFont> fonts) {
            return elements_of(face.characters, face.character_count)
                .and_then([&rows, fonts](std::span<const std::uint16_t> characters) { return strings_of(characters, ranges_of(rows, fonts)); })
                .and_then([&rows, fonts](std::flat_map<std::uint64_t, ON_wString> strings) {
                    rows.strings = std::move(strings);
                    return decode_each(fonts, std::bind_front(font_of, std::cref(rows)));
                });
        })
        .transform([&rows](std::vector<std::reference_wrapper<const ON_Font>> resolved) {
            rows.fonts = std::move(resolved);
            return std::move(rows);
        });
}

// --- [PROGRAMS]

constexpr auto operand_of(RasmRhinoOperationKind kind) noexcept -> std::optional<Operand> {
    switch (kind) {
    case RasmRhinoOperationKindConstant:
    case RasmRhinoOperationKindModifier:
    case RasmRhinoOperationKindPointSize:
        return Operand::Leaf;
    case RasmRhinoOperationKindComponent:
    case RasmRhinoOperationKindInitial:
    case RasmRhinoOperationKindRequested:
        return Operand::Component;
    case RasmRhinoOperationKindPlaced:
        return Operand::Placed;
    case RasmRhinoOperationKindState:
        return Operand::State;
    case RasmRhinoOperationKindAdd:
    case RasmRhinoOperationKindSubtract:
    case RasmRhinoOperationKindMultiply:
    case RasmRhinoOperationKindDivide:
    case RasmRhinoOperationKindPower:
    case RasmRhinoOperationKindLogarithm:
    case RasmRhinoOperationKindMinimum:
    case RasmRhinoOperationKindMaximum:
    case RasmRhinoOperationKindLess:
    case RasmRhinoOperationKindEqual:
    case RasmRhinoOperationKindCosine:
    case RasmRhinoOperationKindSine:
    case RasmRhinoOperationKindArctangent:
        return Operand::Binary;
    }
    return std::nullopt;
}

auto operand_of(const Rows& rows, const RasmRhinoOperation& operation) -> std::expected<Operand, Refusal> {
    const auto names = [&operation](std::size_t pool, Operand named) { return within(pool, operation.component).transform([named] { return named; }); };
    const auto checked = [&rows, &operation, &names](Operand classified) -> std::expected<Operand, Refusal> {
        switch (classified) {
        case Operand::Leaf:
        case Operand::Binary:
            return classified;
        case Operand::Component:
            return names(rows.components.size(), classified);
        case Operand::Placed:
            return require(operation.axis < coordinates, Refusal::Invalid).and_then([&rows, &names, classified] { return names(rows.parts.size(), classified); });
        case Operand::State:
            return names(rows.parts.size(), classified);
        }
        __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
    };
    const std::optional<Operand> operand = operand_of(operation.kind);
    return operand ? checked(*operand) : std::unexpected{Refusal::Invalid};
}

auto advance(Stack stack, Operand operand) -> std::expected<Stack, Refusal> {
    return operand != Operand::Binary ? std::expected<Stack, Refusal>{Stack{.current = stack.current + 1U, .deepest = std::max(stack.deepest, stack.current + 1U)}}
           : stack.current < pair     ? std::unexpected{Refusal::Invalid}
                                      : std::expected<Stack, Refusal>{Stack{.current = stack.current - 1U, .deepest = stack.deepest}};
}

auto depth_of(const Rows& rows, const RasmRhinoScalar& scalar) -> std::expected<std::size_t, Refusal> {
    const auto step = [&rows](std::expected<Stack, Refusal> stack, const RasmRhinoOperation& operation) {
        return stack.and_then([&rows, &operation](Stack held) { return operand_of(rows, operation).and_then(std::bind_front(advance, held)); });
    };
    return within(rows.operations.size(), scalar.program)
        .and_then([&rows, &scalar, &step] { return std::ranges::fold_left(slice(rows.operations, scalar.program), std::expected<Stack, Refusal>{Stack{.current = 0U, .deepest = 0U}}, step); })
        .and_then([&scalar](Stack stack) { return require(stack.current == std::min<std::size_t>(scalar.program.count, 1U), Refusal::Invalid).transform([stack] { return stack.deepest; }); });
}

auto scalars_of(const RasmRhinoPlace& place) { return std::array{place.x, place.y, place.z}; }

auto scalars_of(const RasmRhinoStop& stop) { return std::array{stop.position}; }

auto scalars_of(const RasmRhinoGradient& gradient) { return std::array{gradient.from.x, gradient.from.y, gradient.from.z, gradient.to.x, gradient.to.y, gradient.to.z, gradient.repeat}; }

auto scalars_of(const RasmRhinoSurface& surface) {
    return std::array{
        surface.fill.at,
        surface.stroke.at,
        surface.ink.at,
        surface.halo.at,
        surface.width,
        surface.scale,
        surface.opacity,
        surface.extent,
        surface.inner,
        surface.corner,
        surface.font_size,
    };
}

auto scalars_of(const RasmRhinoStyle& style) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held = style.states | std::views::transform([](const RasmRhinoSurface& surface) { return scalars_of(surface); }) | std::views::join | std::ranges::to<std::vector>();
    held.push_back(style.preview.at);
    return held;
}

auto scalars_of(const RasmRhinoReadingRun& reading) { return std::array{reading.value}; }

auto scalars_of(const RasmRhinoRail& rail) { return std::array{rail.from, rail.to}; }

auto scalars_of(const RasmRhinoJoin& join) { return std::array{join.when}; }

auto scalars_of(const RasmRhinoMotion& motion) { return scalars_of(motion.origin); }

auto scalars_of(const RasmRhinoPrimitive& primitive) -> std::vector<RasmRhinoScalar> {
    const RasmRhinoPrimitiveData& data = primitive.data;
    switch (primitive.kind) {
    case RasmRhinoPrimitiveKindGeometry:
    case RasmRhinoPrimitiveKindPath:
    case RasmRhinoPrimitiveKindShape:
    case RasmRhinoPrimitiveKindObject:
        return {};
    case RasmRhinoPrimitiveKindPoint:
        return {std::from_range, scalars_of(data.point)};
    case RasmRhinoPrimitiveKindSector:
        return {data.sector.origin.x, data.sector.origin.y, data.sector.origin.z, data.sector.inner, data.sector.outer, data.sector.from, data.sector.to};
    case RasmRhinoPrimitiveKindRuler:
        return {data.ruler.drawn_from, data.ruler.drawn_to};
    case RasmRhinoPrimitiveKindLabel:
        return {std::from_range, scalars_of(data.label.at)};
    case RasmRhinoPrimitiveKindImage:
        return {data.image.at.x, data.image.at.y, data.image.at.z, data.image.width, data.image.height};
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto scalars_of(const RasmRhinoPart& part) {
    return std::array{part.origin.x, part.origin.y, part.origin.z, part.repeat_offset.x, part.repeat_offset.y, part.repeat_offset.z, part.shown, part.repeat, part.repeat_turn};
}

auto scalars_of(const RasmRhinoCell& cell) { return std::array{cell.shown, cell.extent}; }

template <typename... Pools>
auto every_scalar(const std::vector<RasmRhinoScalar>& scalars, const Pools&... pools) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> every{std::from_range, scalars};
    (every.append_range(pools | std::views::transform([](const auto& row) { return scalars_of(row); }) | std::views::join), ...);
    return every;
}

auto relative_of(const Rows& rows, std::span<const RasmRhinoScalar> scalars) -> std::vector<std::uint8_t> {
    std::vector<std::uint8_t> relative(rows.operations.size(), 0U);
    for (const RasmRhinoScalar& scalar : scalars | std::views::filter([](const RasmRhinoScalar& held) { return held.program.count != 0U; })) {
        relative[scalar.program.first] = std::ranges::contains(slice(rows.operations, scalar.program), RasmRhinoOperationKindPlaced, &RasmRhinoOperation::kind) ? 1U : 0U;
    }
    return relative;
}

auto measure_programs(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<RasmRhinoScalar> every =
        every_scalar(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readings, rows.rails, rows.motions, rows.joins, rows.primitives, rows.parts, rows.cells);
    return std::ranges::fold_left(every,
                                  std::expected<std::size_t, Refusal>{0U},
                                  [&rows](std::expected<std::size_t, Refusal> deepest, const RasmRhinoScalar& scalar) {
                                      return deepest.and_then(
                                          [&rows, &scalar](std::size_t held) { return depth_of(rows, scalar).transform([held](std::size_t depth) { return std::max(held, depth); }); });
                                  })
        .transform([&rows, &every](std::size_t deepest) {
            rows.stack = deepest;
            rows.relative = relative_of(rows, every);
            return std::move(rows);
        });
}

// --- [PARTS]

auto reach(const Rows& rows, const RasmRhinoStop& stop) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held{stop.position};
    held.append_range(slice(rows.scalars, stop.color_components));
    return held;
}

auto reach(const Rows& rows, const RasmRhinoPaint& paint) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held{paint.at};
    held.append_range(slice(rows.scalars, paint.color_components));
    held.append_range(slice(rows.stops, paint.stops) | std::views::transform([&rows](const RasmRhinoStop& stop) { return reach(rows, stop); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const RasmRhinoSurface& surface) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held{std::from_range, scalars_of(surface)};
    held.append_range(std::array{surface.fill, surface.stroke, surface.ink, surface.halo} | std::views::transform([&rows](const RasmRhinoPaint& paint) { return reach(rows, paint); })
                      | std::views::join);
    return held;
}

auto reach(const Rows& rows, const RasmRhinoStyle& style) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held = reach(rows, style.preview);
    held.append_range(style.states | std::views::transform([&rows](const RasmRhinoSurface& surface) { return reach(rows, surface); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const RasmRhinoGradient& gradient) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held{std::from_range, scalars_of(gradient)};
    held.append_range(slice(rows.stops, gradient.stops) | std::views::transform([&rows](const RasmRhinoStop& stop) { return reach(rows, stop); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const RasmRhinoRail& rail) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held{std::from_range, scalars_of(rail)};
    held.append_range(slice(rows.scalars, rail.places));
    return held;
}

auto reach(const Rows& rows, const RasmRhinoMotion& motion) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held{std::from_range, scalars_of(motion)};
    held.append_range(slice(rows.scalars, motion.spans));
    held.append_range(motion.kind == RasmRhinoMotionKindAlong ? reach(rows, rows.rails[motion.rail]) : std::vector<RasmRhinoScalar>{});
    return held;
}

auto reach(const Rows& rows, const RasmRhinoPrimitive& primitive) -> std::vector<RasmRhinoScalar> {
    const RasmRhinoPrimitiveData& data = primitive.data;
    std::vector<RasmRhinoScalar> held = scalars_of(primitive);
    held.append_range(slice(rows.gradients, primitive.fill) | std::views::transform([&rows](const RasmRhinoGradient& gradient) { return reach(rows, gradient); }) | std::views::join);
    switch (primitive.kind) {
    case RasmRhinoPrimitiveKindGeometry:
    case RasmRhinoPrimitiveKindPoint:
    case RasmRhinoPrimitiveKindSector:
    case RasmRhinoPrimitiveKindShape:
    case RasmRhinoPrimitiveKindImage:
    case RasmRhinoPrimitiveKindObject:
        return held;
    case RasmRhinoPrimitiveKindPath:
        held.append_range(std::array{data.path.places, data.path.samples, data.path.spans} | std::views::transform([&rows](RasmRhinoRange range) { return slice(rows.scalars, range); })
                          | std::views::join);
        return held;
    case RasmRhinoPrimitiveKindRuler:
        held.append_range(reach(rows, rows.rails[data.ruler.rail]));
        held.append_range(slice(rows.graduations, data.ruler.graduations) | std::views::transform([&rows](const RasmRhinoGraduation& graduation) { return slice(rows.scalars, graduation.marks); })
                          | std::views::join);
        return held;
    case RasmRhinoPrimitiveKindLabel:
        held.append_range(slice(rows.scalars, data.label.along));
        held.append_range(slice(rows.readings, data.label.readings) | std::views::transform(&RasmRhinoReadingRun::value));
        return held;
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto style_scalars(const Rows& rows, std::uint32_t style) -> std::vector<RasmRhinoScalar> {
    std::vector<RasmRhinoScalar> held = reach(rows, rows.styles[style]);
    held.append_range(rows.alternate == 0U ? std::vector<RasmRhinoScalar>{} : reach(rows, rows.styles[style + rows.alternate]));
    return held;
}

auto reads_in(const Rows& rows, std::span<const RasmRhinoScalar> scalars) -> Reads {
    const auto operands = [&rows, scalars](Operand operand) {
        return scalars | std::views::transform([&rows](const RasmRhinoScalar& scalar) { return slice(rows.operations, scalar.program); }) | std::views::join
               | std::views::filter([operand](const RasmRhinoOperation& operation) { return operand_of(operation.kind) == operand; }) | std::views::transform(&RasmRhinoOperation::component);
    };
    return Reads{.parts = operands(Operand::Placed) | std::ranges::to<std::vector>(), .components = std::flat_set<std::uint32_t>{std::from_range, operands(Operand::Component)}};
}

auto check_panel_styles(Rows rows) -> std::expected<Rows, Refusal> {
    const auto unplaced = [&rows](std::uint32_t style) { return reads_in(rows, style_scalars(rows, style)).parts.empty(); };
    return require(std::ranges::all_of(rows.panels, unplaced, &RasmRhinoPanel::style) && std::ranges::all_of(rows.cells, unplaced, &RasmRhinoCell::style), Refusal::Invalid).transform([&rows] {
        return std::move(rows);
    });
}

auto placement_reads(const Rows& rows, const RasmRhinoPart& part) -> Reads {
    const std::span<const RasmRhinoMotion> motions = slice(rows.motions, part.motions);
    std::vector<RasmRhinoScalar> scalars{std::from_range, scalars_of(part)};
    scalars.append_range(motions | std::views::transform([&rows](const RasmRhinoMotion& motion) { return reach(rows, motion); }) | std::views::join);
    scalars.append_range(style_scalars(rows, part.style));
    Reads held = reads_in(rows, scalars);
    held.components.insert_range(motions | std::views::transform([](const RasmRhinoMotion& motion) { return indices_of(motion.components); }) | std::views::join);
    return held;
}

auto drawing_reads(const Rows& rows, const RasmRhinoPart& part) -> Reads {
    std::vector<RasmRhinoScalar> scalars = slice(rows.primitives, part.primitives) | std::views::transform([&rows](const RasmRhinoPrimitive& primitive) { return reach(rows, primitive); })
                                           | std::views::join | std::ranges::to<std::vector>();
    scalars.append_range(style_scalars(rows, part.readout_style));
    scalars.append_range(slice(rows.readings, part.readout) | std::views::transform(&RasmRhinoReadingRun::value));
    return reads_in(rows, scalars);
}

auto check_frames(const Rows& rows, std::span<const Reads> placements, std::span<const Reads> drawings) -> std::expected<void, Refusal> {
    const auto screen = [&rows](std::uint32_t part) { return rows.parts[part].frame_kind == RasmRhinoFrameKindScreen; };
    return require(std::ranges::all_of(std::views::zip(rows.parts, placements, drawings),
                                       [&screen](const auto& reader) {
                                           const auto& [part, placement, drawing] = reader;
                                           return part.frame_kind == RasmRhinoFrameKindScreen || (std::ranges::none_of(placement.parts, screen) && std::ranges::none_of(drawing.parts, screen));
                                       }),
                   Refusal::Invalid);
}

auto order_of(std::span<const Reads> placements) -> std::expected<std::vector<std::uint32_t>, Refusal> {
    const auto parts = std::views::indices(static_cast<std::uint32_t>(placements.size()));
    std::vector<std::size_t> waiting = placements | std::views::transform([](const Reads& placement) { return placement.parts.size(); }) | std::ranges::to<std::vector>();
    std::vector<std::vector<std::uint32_t>> readers(placements.size());
    for (const auto [reader, placement] : std::views::zip(parts, placements)) {
        for (const std::uint32_t source : placement.parts) {
            readers[source].push_back(reader);
        }
    }
    std::vector<std::uint32_t> order = parts | std::views::filter([&waiting](std::uint32_t part) { return waiting[part] == 0U; }) | std::ranges::to<std::vector>();
    for (std::size_t next = 0U; next < order.size(); ++next) {
        for (const std::uint32_t reader : readers[order[next]]) {
            if (--waiting[reader] == 0U) {
                order.push_back(reader);
            }
        }
    }
    return require(order.size() == placements.size(), Refusal::Invalid).transform([&order] { return std::move(order); });
}

auto reads_of(std::span<const Reads> placements, std::span<const Reads> drawings, std::span<const std::uint32_t> order) -> std::vector<std::vector<std::uint32_t>> {
    std::vector<std::flat_set<std::uint32_t>> moving(placements.size());
    const auto moved = [&moving](std::span<const std::uint32_t> sources) {
        return sources | std::views::transform([&moving](std::uint32_t source) -> const std::flat_set<std::uint32_t>& { return moving[source]; }) | std::views::join;
    };
    for (const std::uint32_t part : order) {
        std::flat_set<std::uint32_t> components = placements[part].components;
        components.insert_range(moved(placements[part].parts));
        moving[part] = std::move(components);
    }
    return std::views::zip(moving, drawings) | std::views::transform([&moved](const auto& part) {
               const auto& [placing, drawing] = part;
               std::flat_set<std::uint32_t> components = placing;
               components.insert_range(drawing.components);
               components.insert_range(moved(drawing.parts));
               return std::move(components).extract();
           })
           | std::ranges::to<std::vector>();
}

auto own_primitives(Rows rows) -> std::expected<Rows, Refusal> {
    const auto range = [&rows](std::uint32_t part) { return rows.parts[part].primitives; };
    std::vector<std::uint32_t> holding =
        std::views::indices(static_cast<std::uint32_t>(rows.parts.size())) | std::views::filter([&range](std::uint32_t part) { return range(part).count != 0U; }) | std::ranges::to<std::vector>();
    std::ranges::sort(holding, {}, [&range](std::uint32_t part) { return range(part).first; });
    const std::optional<std::uint32_t> end = std::ranges::fold_left(holding, std::optional{0U}, [&range](std::optional<std::uint32_t> next, std::uint32_t part) {
        return next.and_then([held = range(part)](std::uint32_t at) { return held.first == at ? std::optional{at + held.count} : std::nullopt; });
    });
    return require(end.transform([&rows](std::uint32_t at) { return std::cmp_equal(at, rows.primitives.size()); }).value_or(false), Refusal::Invalid).transform([&rows, &range, &holding] {
        rows.owners = holding | std::views::transform([&range](std::uint32_t part) { return std::views::repeat(part, range(part).count); }) | std::views::join | std::ranges::to<std::vector>();
        return std::move(rows);
    });
}

auto writes_of(const Rows& rows, const RasmRhinoInput& input) -> std::flat_set<std::uint32_t> {
    const auto joined = [&rows](RasmRhinoRange joins) { return slice(rows.joins, joins) | std::views::transform(&RasmRhinoJoin::component); };
    switch (input.kind) {
    case RasmRhinoInputKindPassive:
    case RasmRhinoInputKindPress:
    case RasmRhinoInputKindCarry:
        return {};
    case RasmRhinoInputKindChoose:
        return {input.component};
    case RasmRhinoInputKindEnclose:
        return std::flat_set<std::uint32_t>{std::from_range, joined(input.joins)};
    case RasmRhinoInputKindHold: {
        const RasmRhinoDrag& drag = rows.drags[input.drag];
        std::flat_set<std::uint32_t> held{std::from_range,
                                          slice(rows.motions, drag.motions) | std::views::transform([](const RasmRhinoMotion& motion) { return indices_of(motion.components); }) | std::views::join};
        held.insert_range(joined(drag.joins));
        held.insert_range(indices_of(drag.pressure));
        return held;
    }
    }
    __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<Reads> placements = rows.parts | std::views::transform(std::bind_front(placement_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    const std::vector<Reads> drawings = rows.parts | std::views::transform(std::bind_front(drawing_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    return check_frames(rows, placements, drawings).and_then([&placements] { return order_of(placements); }).transform([&rows, &placements, &drawings](std::vector<std::uint32_t> order) {
        rows.reads = reads_of(placements, drawings, order);
        rows.writes = rows.parts | std::views::transform([&rows](const RasmRhinoPart& part) { return writes_of(rows, part.input).extract(); }) | std::ranges::to<std::vector>();
        rows.order = std::move(order);
        return std::move(rows);
    });
}

// --- [VALUES]

auto keeps(const Rows& live, const Rows& next, std::uint32_t held) -> bool {
    if (held >= next.parts.size() || live.components.size() != next.components.size()) {
        return false;
    }
    const auto scalar = [&live, &next](const RasmRhinoScalar& left, const RasmRhinoScalar& right) { return same(live, left, next, right); };
    const auto geometry = [&live, &next](std::uint32_t left, std::uint32_t right) { return live.geometries[left] == next.geometries[right]; };
    const auto motions = [&live, &next](RasmRhinoRange left, RasmRhinoRange right) {
        return std::ranges::equal(slice(live.motions, left), slice(next.motions, right), [&live, &next](const RasmRhinoMotion& from, const RasmRhinoMotion& to) { return same(live, from, next, to); });
    };
    const auto constraint = [&geometry](const RasmRhinoConstraint& left, const RasmRhinoConstraint& right) -> bool {
        const RasmRhinoConstraintData& from = left.data;
        const RasmRhinoConstraintData& to = right.data;
        if (left.kind != right.kind || !identical(left.offset, right.offset) || left.wire_density != right.wire_density || left.face != right.face) {
            return false;
        }
        switch (left.kind) {
        case RasmRhinoConstraintKindNone:
        case RasmRhinoConstraintKindConstructionPlane:
        case RasmRhinoConstraintKindTargetPlane:
            return true;
        case RasmRhinoConstraintKindLine:
            return identical(from.line, to.line);
        case RasmRhinoConstraintKindArc:
            return identical(from.arc, to.arc);
        case RasmRhinoConstraintKindCircle:
            return identical(from.circle, to.circle);
        case RasmRhinoConstraintKindPlane:
        case RasmRhinoConstraintKindVirtualPlane:
            return identical(from.plane, to.plane);
        case RasmRhinoConstraintKindSphere:
            return identical(from.sphere, to.sphere);
        case RasmRhinoConstraintKindCylinder:
            return identical(from.cylinder, to.cylinder);
        case RasmRhinoConstraintKindGeometry:
            return geometry(from.geometry, to.geometry);
        }
        __builtin_verbose_trap("rasm-rhino", "an enumeration value past its cases reached a display list switch");
    };
    const auto drag = [&motions, &constraint](const RasmRhinoDrag& left, const RasmRhinoDrag& right) { return motions(left.motions, right.motions) && constraint(left.constraint, right.constraint); };
    const RasmRhinoPart& prior = live.parts[held];
    const RasmRhinoPart& part = next.parts[held];
    return prior.input.kind == part.input.kind && prior.frame_kind == part.frame_kind && identical(prior.frame, part.frame)
           && std::ranges::equal(scalars_of(prior.origin), scalars_of(part.origin), scalar) && motions(prior.motions, part.motions)
           && (prior.input.kind != RasmRhinoInputKindHold || drag(live.drags[prior.input.drag], next.drags[part.input.drag])) && live.writes[held] == next.writes[held];
}

auto values_of(std::span<const Value> live, std::span<const double> values, std::optional<std::span<const std::uint32_t>> writes) -> std::vector<Value> {
    const auto rest = [](double value) { return Value{.current = value, .initial = value, .requested = value, .from = value, .changed = {}, .transition = {}}; };
    const auto defined = [writes](const auto& row) {
        const auto& [index, shown, value] = row;
        const bool targeted = identical(shown.requested, value);
        return writes && std::ranges::binary_search(*writes, index) ? shown
                                                                    : Value{
                                                                          .current = targeted ? shown.current : value,
                                                                          .initial = writes ? shown.initial : value,
                                                                          .requested = value,
                                                                          .from = targeted ? shown.from : value,
                                                                          .changed = targeted ? shown.changed : Clock::time_point{},
                                                                          .transition = targeted ? shown.transition : RasmRhinoTransition{},
                                                                      };
    };
    return live.size() != values.size()
               ? values | std::views::transform(rest) | std::ranges::to<std::vector>()
               : std::views::zip(std::views::indices(static_cast<std::uint32_t>(values.size())), live, values) | std::views::transform(defined) | std::ranges::to<std::vector>();
}

// --- [ENDINGS]

auto take_host(State& state, RasmRhinoHandle handle) -> std::expected<std::shared_ptr<void>, Refusal> {
    return state.hosts.take(handle).transform([](std::unique_ptr<Host> taken) { return std::shared_ptr<void>{std::move(taken)}; });
}

auto take_list(State& state, RasmRhinoHandle handle) -> std::expected<std::shared_ptr<void>, Refusal> {
    const std::vector<RasmRhinoHandle> hosts = hosts_of(state, handle) | std::views::transform([](const auto host) { return host.handle; }) | std::ranges::to<std::vector>();
    return state.lists.take(handle).transform([&state, &hosts](std::shared_ptr<List> taken) {
        for (const RasmRhinoHandle host : hosts) {
            if (!take_host(state, host).transform(&ProtectedRegion::end)) {
                __builtin_verbose_trap("rasm-rhino", "a host hosts_of listed left its pool before its list ended");
            }
        }
        return std::shared_ptr<void>{std::move(taken)};
    });
}

}

// --- [DECODING]

auto transition_of(const RasmRhinoTransition& transition) -> std::expected<RasmRhinoTransition, Refusal> {
    const auto unit = [](double value) { return value >= 0.0 && value <= 1.0; };
    return require(std::isfinite(transition.seconds) && transition.seconds >= 0.0 && unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2),
                   Refusal::Invalid)
        .transform([&transition] { return transition; });
}

auto same(const Rows& left_rows, const RasmRhinoScalar& left, const Rows& right_rows, const RasmRhinoScalar& right) -> bool {
    const auto operation = [](const RasmRhinoOperation& from, const RasmRhinoOperation& to) {
        return from.kind == to.kind && from.component == to.component && from.axis == to.axis && identical(from.constant, to.constant);
    };
    return identical(left.constant, right.constant) && std::ranges::equal(slice(left_rows.operations, left.program), slice(right_rows.operations, right.program), operation);
}

auto same(const Rows& left_rows, const RasmRhinoMotion& left, const Rows& right_rows, const RasmRhinoMotion& right) -> bool {
    const auto scalar = [&](const RasmRhinoScalar& held, const RasmRhinoScalar& other) { return same(left_rows, held, right_rows, other); };
    const auto scalars = [&](RasmRhinoRange from, RasmRhinoRange to) { return std::ranges::equal(slice(left_rows.scalars, from), slice(right_rows.scalars, to), scalar); };
    const auto rail = [&](const RasmRhinoRail& from, const RasmRhinoRail& to) {
        return from.degree == to.degree && from.flags == to.flags && same(left_rows, from.from, right_rows, to.from) && same(left_rows, from.to, right_rows, to.to) && scalars(from.places, to.places)
               && (from.places.count != 0U || left_rows.geometries[from.geometry] == right_rows.geometries[to.geometry]);
    };
    return left.kind == right.kind && left.axes == right.axes && left.flags == right.flags && identical(left.components, right.components) && identical(left.plane, right.plane)
           && std::ranges::equal(scalars_of(left), scalars_of(right), scalar) && scalars(left.spans, right.spans)
           && (left.kind != RasmRhinoMotionKindAlong || rail(left_rows.rails[left.rail], right_rows.rails[right.rail]));
}

auto decode(const Pool<Image>& images, const RasmRhinoDisplayList& face, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return copy_pools(face)
        .and_then([&face, prior](Rows rows) { return adopt_geometries(std::move(rows), face, prior); })
        .and_then([&face](Rows rows) { return decode_text(std::move(rows), face); })
        .and_then(check_rows)
        .and_then([&images](Rows rows) { return check_images(images, std::move(rows)); })
        .and_then(own_primitives)
        .and_then(measure_programs)
        .and_then(check_panel_styles)
        .and_then(order_parts);
}

auto define(List& list, Rows rows) -> void {
    const std::optional<std::uint32_t> held = list.interaction.pressed.transform([](const Press& press) { return press.part; });
    if (held && !keeps(list.rows, rows, *held)) {
        list.pending = std::move(rows);
        return;
    }
    const auto remaining = [count = rows.parts.size()](std::optional<std::uint32_t> part) {
        return part.and_then([count](std::uint32_t at) { return at < count ? std::optional{at} : std::nullopt; });
    };
    list.values = values_of(list.values, rows.values, held.transform([&list](std::uint32_t part) { return std::span<const std::uint32_t>{list.rows.writes[part]}; }));
    list.changes.resize(rows.parts.size(), Change{.at = {}, .from = RasmRhinoStyleStateIdle, .to = RasmRhinoStyleStateIdle});
    list.marked.resize(rows.parts.size(), Marked{.selected = false, .locked = false});
    auto [keys, svgs] = std::move(list.images).extract();
    const auto entries = std::views::zip(keys, svgs);
    const auto stale = std::ranges::remove_if(entries, [&rows](const auto& entry) {
        const auto& [key, svg] = entry;
        const auto text = rows.strings.find(key);
        return text == rows.strings.end() || svg.text != text->second;
    });
    const std::ptrdiff_t kept = std::ranges::distance(entries.begin(), stale.begin());
    keys.erase(std::ranges::next(keys.begin(), kept), keys.end());
    svgs.erase(std::ranges::next(svgs.begin(), kept), svgs.end());
    list.images.replace(std::move(keys), std::move(svgs));
    list.interaction.hovered = remaining(list.interaction.hovered);
    list.interaction.focused = remaining(list.interaction.focused);
    list.rows = std::move(rows);
    list.pending.reset();
    list.revision += 1U;
    list.defined += 1U;
}

auto release(State& state, RasmRhinoHandle handle) -> std::expected<void, Refusal> {
    const auto mismatched = [](const std::expected<std::shared_ptr<void>, Refusal>& taken) { return !taken && taken.error() == Refusal::Mismatched; };
    const std::expected<std::shared_ptr<void>, Refusal> list = take_list(state, handle);
    const std::expected<std::shared_ptr<void>, Refusal> taken = mismatched(list) ? take_host(state, handle) : list;
    return mismatched(taken) ? state.images.remove(handle) : taken.transform(&ProtectedRegion::end);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus
rasm_rhino_display_list_add(RasmRhinoSession* _Nonnull session, const RasmRhinoDisplayList* _Nonnull list, RasmRhinoDisplayCallbacks callbacks, RasmRhinoHandle* _Nonnull handle) noexcept {
    const std::shared_ptr<State>& state = session->display;
    return status_of(decode(state->images, *list, std::nullopt)
                         .and_then([&state, callbacks](Rows rows) {
                             return state->lists.add([&rows, callbacks](RasmRhinoHandle) {
                                 std::shared_ptr<List> made = std::make_shared<List>(List{
                                     .rows = {},
                                     .registration = Registration{callbacks},
                                     .values = {},
                                     .changes = {},
                                     .marked = {},
                                     .evaluations = {},
                                     .images = {},
                                     .pending = std::nullopt,
                                     .interaction = {},
                                     .revision = 0U,
                                     .defined = 0U,
                                 });
                                 define(*made, std::move(rows));
                                 return made;
                             });
                         })
                         .transform([&state](RasmRhinoHandle added) {
                             if (!state->extents) {
                                 state->extents = extents_of(state);
                             }
                             return added;
                         }),
                     *handle);
}

extern "C" RasmRhinoStatus rasm_rhino_display_list_define(RasmRhinoSession* _Nonnull session, RasmRhinoHandle handle, const RasmRhinoDisplayList* _Nonnull list) noexcept {
    const State& state = *session->display;
    return status_of(state.lists.find(handle).and_then([&state, list](const std::shared_ptr<List>& found) {
        List& target = *found;
        const Rows& prior = target.pending ? *target.pending : target.rows;
        return decode(state.images, *list, prior).transform([&target](Rows rows) { define(target, std::move(rows)); });
    }));
}

}
