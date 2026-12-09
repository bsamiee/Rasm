#include "rhino/display/lists.h"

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
#include <flat_map>
#include <flat_set>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/display/lists.hpp"
#include "rhino/display/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Operand : std::uint8_t {
    leaf,
    component,
    placed,
    state,
    binary,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(rasm_rhino_place) / sizeof(rasm_rhino_scalar));

constexpr std::uint32_t pair = 2U;

constexpr std::uint32_t hsva = 4U;

static_assert(std::extent_v<decltype(rasm_rhino_style::states)> == magic_enum::enum_count<rasm_rhino_style_state>());

// --- [MODELS] --------------------------------------------------------------------------

struct Stack {
    std::size_t current;
    std::size_t deepest;
};

struct Reads {
    std::vector<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

Host::~Host() = default;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

namespace {

auto locks(const Rows& rows, const rasm_rhino_input& input) -> bool {
    const auto any = [&rows](rasm_rhino_range components) { return std::ranges::any_of(indices_of(components), std::bind_front(is_locked, std::cref(rows))); };
    switch (input.kind) {
    case rasm_rhino_input_kind_passive:
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_carry:
        return false;
    case rasm_rhino_input_kind_choose:
        return is_locked(rows, input.component);
    case rasm_rhino_input_kind_hold:
        return std::ranges::any_of(slice(rows.motions, rows.drags[input.drag].motions), [&any](const rasm_rhino_motion& motion) { return any(motion.components); });
    case rasm_rhino_input_kind_enclose:
        return std::ranges::any_of(slice(rows.joins, input.joins), std::bind_front(is_locked, std::cref(rows)), &rasm_rhino_join::component);
    }
    unreachable_enumerator();
}

template <std::ranges::input_range Elements, std::invocable<std::ranges::range_reference_t<const Elements>> Check>
auto each(const Elements& elements, Check check) -> std::expected<void, Refusal> {
    return std::ranges::fold_left(elements, std::expected<void, Refusal>{}, [&check](std::expected<void, Refusal> checked, const auto& element) {
        return checked.and_then([&check, &element] { return std::invoke(check, element); });
    });
}

auto within(std::size_t size, std::uint32_t index) -> std::expected<void, Refusal> { return require(index < size, Refusal::out_of_range); }

auto within(std::size_t size, rasm_rhino_range range) -> std::expected<void, Refusal> { return require(holds(size, range), Refusal::out_of_range); }

auto within(std::size_t size, rasm_rhino_range range, std::uint32_t step) -> std::expected<void, Refusal> {
    return within(size, range).and_then([range, step] { return require(range.count % step == 0U, Refusal::invalid); });
}

auto either(std::size_t size, rasm_rhino_range range, std::uint32_t count) -> std::expected<void, Refusal> {
    return within(size, range).and_then([range, count] { return require(range.count == 0U || range.count == count, Refusal::invalid); });
}

auto check_style(const Rows& rows, std::uint32_t style) -> std::expected<void, Refusal> { return within(rows.alternate == 0U ? rows.styles.size() : std::size_t{rows.alternate}, style); }

template <auto Decode, std::integral Integer>
auto from_unsigned(Integer value) -> std::expected<std::invoke_result_t<decltype(Decode), unsigned int>, Refusal> {
    return require(std::in_range<unsigned int>(value), Refusal::invalid).and_then([value] {
        const auto host = Decode(static_cast<unsigned int>(value));
        return require(std::cmp_equal(std::to_underlying(host), value), Refusal::invalid).transform([host] { return host; });
    });
}

auto check(const Rows& rows, const rasm_rhino_component& component) -> std::expected<void, Refusal> {
    return all(either(rows.scalars.size(), component.rest, 1U), within(rows.formats.size(), component.format), flag_set_of(component.flags));
}

auto check(const Rows&, const rasm_rhino_piece& piece) -> std::expected<void, Refusal> { return all(positive(piece.radix)); }

auto check(const Rows& rows, const rasm_rhino_format& format) -> std::expected<void, Refusal> {
    return all(within(rows.texts.size(), format.items),
               within(rows.pieces.size(), format.pieces),
               enumerator_of(format.kind),
               from_unsigned<&ON_DimStyle::AngleFormatFromUnsigned>(format.angle),
               require(format.dimension >= 0 && std::cmp_less_equal(format.dimension, coordinates), Refusal::invalid));
}

auto check(const Rows& rows, const rasm_rhino_graduation& graduation) -> std::expected<void, Refusal> {
    return all(within(rows.scalars.size(), graduation.marks),
               within(rows.formats.size(), graduation.format),
               graduation.marks.count != 0U ? std::expected<double, Refusal>{graduation.step} : positive(graduation.step));
}

auto check(const Rows& rows, const rasm_rhino_stop& stop) -> std::expected<void, Refusal> { return either(rows.scalars.size(), stop.color_components, hsva); }

auto check(const Rows& rows, const rasm_rhino_paint& paint) -> std::expected<void, Refusal> {
    return all(within(rows.stops.size(), paint.stops), either(rows.scalars.size(), paint.color_components, hsva));
}

auto check(const Rows& rows, const rasm_rhino_state_style& surface) -> std::expected<void, Refusal> {
    const auto length = [](double value) { return require(std::isfinite(value) && value >= 0.0, Refusal::invalid); };
    return all(check(rows, surface.fill),
               check(rows, surface.stroke),
               check(rows, surface.ink),
               check(rows, surface.halo),
               transition_of(surface.transition),
               length(surface.halo_width),
               length(surface.dash_on),
               length(surface.dash_off));
}

auto check(const Rows& rows, const rasm_rhino_style& style) -> std::expected<void, Refusal> {
    return all(check(rows, style.preview),
               within(rows.fonts.size(), style.font),
               point_styles.decode(style.point_style),
               flag_set_of(style.flags),
               each(style.states, [&rows](const rasm_rhino_state_style& surface) { return check(rows, surface); }));
}

auto check(const Rows& rows, const rasm_rhino_gradient& gradient) -> std::expected<void, Refusal> {
    return all(within(rows.stops.size(), gradient.stops), enumerator_of(static_cast<ON_GradientType>(gradient.type)));
}

auto check(const Rows& rows, const rasm_rhino_readout_run& run) -> std::expected<void, Refusal> {
    return enumerator_of(run.kind).and_then(
        [&rows, &run](rasm_rhino_readout_kind kind) { return kind == rasm_rhino_readout_kind_value ? within(rows.formats.size(), run.format) : std::expected<void, Refusal>{}; });
}

auto check(const Rows& rows, const rasm_rhino_rail& rail) -> std::expected<void, Refusal> {
    return all(within(rows.scalars.size(), rail.places, coordinates), flag_set_of(rail.flags)).and_then([&rows, &rail] {
        return rail.places.count != 0U
                   ? require(rail.places.count >= pair * coordinates && rail.degree >= 1, Refusal::invalid)
                   : within(rows.geometries.size(), rail.geometry).and_then([&rows, &rail] { return cast<ON_Curve>(rows.geometries[rail.geometry]).transform([](const ON_Curve&) {}); });
    });
}

auto check(const Rows& rows, const rasm_rhino_motion& motion) -> std::expected<void, Refusal> {
    return all(within(rows.scalars.size(), motion.spans, pair),
               within(rows.components.size(), motion.components),
               require(motion.spans.count == 0U || motion.spans.count == pair * motion.components.count, Refusal::invalid),
               require(motion.axes < (1U << coordinates), Refusal::invalid),
               plane_of(motion.plane),
               flag_set_of(motion.flags),
               enumerator_of(motion.kind).and_then([&rows, &motion](rasm_rhino_motion_kind kind) {
                   return kind == rasm_rhino_motion_kind_along ? within(rows.rails.size(), motion.rail)
                                                               : require(std::cmp_less_equal(std::popcount(motion.axes), motion.components.count), Refusal::invalid);
               }));
}

auto check(const Rows& rows, const rasm_rhino_join& join) -> std::expected<void, Refusal> { return within(rows.components.size(), join.component); }

auto check(const Rows& rows, const rasm_rhino_constraint& constraint) -> std::expected<void, Refusal> {
    return enumerator_of(constraint.kind).and_then([&rows, &constraint](rasm_rhino_constraint_kind kind) {
        return kind == rasm_rhino_constraint_kind_geometry ? within(rows.geometries.size(), constraint.data.geometry) : std::expected<void, Refusal>{};
    });
}

auto check(const Rows& rows, const rasm_rhino_drag& drag) -> std::expected<void, Refusal> {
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
               flag_set_of(drag.flags));
}

auto check(const Rows& rows, const rasm_rhino_input& input) -> std::expected<void, Refusal> {
    return all(within(rows.joins.size(), input.joins), within(rows.scalars.size(), input.places, coordinates)).and_then([&rows, &input] -> std::expected<void, Refusal> {
        switch (input.kind) {
        case rasm_rhino_input_kind_passive:
        case rasm_rhino_input_kind_press:
            return {};
        case rasm_rhino_input_kind_carry:
            return check_style(rows, input.candidate_style);
        case rasm_rhino_input_kind_choose:
            return within(rows.components.size(), input.component);
        case rasm_rhino_input_kind_hold:
            return within(rows.drags.size(), input.drag);
        case rasm_rhino_input_kind_enclose:
            return require(input.places.count == coordinates * input.joins.count, Refusal::invalid);
        }
        return std::unexpected{Refusal::invalid};
    });
}

auto check(const Rows& rows, const rasm_rhino_path& path) -> std::expected<void, Refusal> {
    const std::size_t scalars = rows.scalars.size();
    const bool sampled = path.samples.count != 0U;
    return all(
        within(scalars, path.places, coordinates),
        within(scalars, path.samples),
        either(scalars, path.spans, pair * pair),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.start_arrow),
        from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(path.end_arrow),
        flag_set_of(path.flags),
        require(path.degree >= 1 && (sampled ? path.places.count == 0U && path.samples.count >= pair && path.spans.count == pair * pair : path.places.count >= pair * coordinates), Refusal::invalid));
}

auto check(const Rows& rows, const rasm_rhino_ruler& ruler) -> std::expected<void, Refusal> {
    return all(magic_enum::enum_flags_test(ruler.flags, rasm_rhino_ruler_flags_faces_plane) ? plane_of(ruler.plane).transform([](const ON_Plane&) {}) : std::expected<void, Refusal>{},
               within(rows.graduations.size(), ruler.graduations),
               within(rows.rails.size(), ruler.rail),
               check_style(rows, ruler.label_style),
               positive(ruler.spacing),
               flag_set_of(ruler.flags));
}

auto check(const rasm_rhino_shape& shape) -> std::expected<void, Refusal> {
    const rasm_rhino_sweep& sweep = shape.sweep;
    const auto lines = [](std::int32_t count) { return count >= 0 && count != 1; };
    return all(enumerator_of(shape.kind),
               flag_set_of(shape.flags),
               require(lines(sweep.latitudes) && lines(sweep.longitudes) && sweep.latitude_highlight >= 0 && sweep.longitude_highlight >= 0, Refusal::invalid));
}

auto check(const Rows& rows, const rasm_rhino_label& label) -> std::expected<void, Refusal> {
    return all(within(rows.readout_runs.size(), label.readout),
               either(rows.scalars.size(), label.along, coordinates),
               from_unsigned<&ON::TextHorizontalAlignmentFromUnsigned>(label.horizontal),
               from_unsigned<&ON::TextVerticalAlignmentFromUnsigned>(label.vertical));
}

auto check(const Rows& rows, const rasm_rhino_primitive& primitive) -> std::expected<void, Refusal> {
    const rasm_rhino_primitive_data& data = primitive.data;
    return either(rows.gradients.size(), primitive.fill, 1U).and_then([&rows, &primitive, &data] -> std::expected<void, Refusal> {
        switch (primitive.kind) {
        case rasm_rhino_primitive_kind_geometry:
            return within(rows.geometries.size(), data.geometry.geometry).and_then([&rows, &data] {
                return require(!cast<ON_Viewport>(rows.geometries[data.geometry.geometry]).has_value(), Refusal::unsupported);
            });
        case rasm_rhino_primitive_kind_point:
        case rasm_rhino_primitive_kind_image:
        case rasm_rhino_primitive_kind_object:
            return {};
        case rasm_rhino_primitive_kind_sector:
            return all(
                plane_of(data.sector.plane), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(data.sector.start_arrow), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(data.sector.end_arrow));
        case rasm_rhino_primitive_kind_path:
            return check(rows, data.path);
        case rasm_rhino_primitive_kind_ruler:
            return check(rows, data.ruler);
        case rasm_rhino_primitive_kind_shape:
            return check(data.shape);
        case rasm_rhino_primitive_kind_label:
            return check(rows, data.label);
        }
        return std::unexpected{Refusal::invalid};
    });
}

auto check(const Rows& rows, const rasm_rhino_part& part) -> std::expected<void, Refusal> {
    return all(check(rows, part.input),
               within(rows.primitives.size(), part.primitives),
               within(rows.motions.size(), part.motions),
               within(rows.readout_runs.size(), part.readout),
               either(rows.components.size(), part.step, 1U),
               require(part.secondary.count <= 1U, Refusal::invalid),
               either(rows.geometries.size(), part.projection, 1U),
               within(rows.parts.size(), part.group),
               check_style(rows, part.style),
               check_style(rows, part.readout_style),
               plane_of(part.frame),
               flag_set_of(part.flags),
               enumerator_of(part.frame_kind));
}

auto check(const Rows& rows, const rasm_rhino_cell& cell) -> std::expected<void, Refusal> {
    return all(within(rows.parts.size(), cell.parts), within(rows.panels.size(), cell.panel), check_style(rows, cell.style)).and_then([&rows, &cell] -> std::expected<void, Refusal> {
        switch (cell.kind) {
        case rasm_rhino_cell_kind_row:
        case rasm_rhino_cell_kind_entry:
            return {};
        case rasm_rhino_cell_kind_drawn:
            return within(rows.components.size(), rasm_rhino_range{.first = cell.component, .count = pair});
        case rasm_rhino_cell_kind_list:
            return within(rows.components.size(), cell.component);
        }
        return std::unexpected{Refusal::invalid};
    });
}

auto check(const Rows& rows, const rasm_rhino_panel& panel) -> std::expected<void, Refusal> {
    return all(either(rows.scalars.size(), panel.tracked, coordinates),
               flag_set_of(panel.flags),
               require(panel.dismissed.count <= 1U, Refusal::invalid),
               check_style(rows, panel.style),
               enumerator_of(static_cast<ControlHorizontalAlignment>(panel.horizontal)),
               enumerator_of(static_cast<ControlVerticalAlignment>(panel.vertical)));
}

auto check(const Rows& rows) -> std::expected<void, Refusal> {
    return all(require(rows.values.size() == rows.components.size() && std::ranges::all_of(rows.values, [](double value) { return std::isfinite(value); }), Refusal::invalid),
               require(rows.alternate == 0U || rows.styles.size() == pair * std::size_t{rows.alternate}, Refusal::invalid),
               flag_set_of(rows.presence),
               either(rows.components.size(), rows.frame, plane_components),
               require(std::isfinite(rows.refresh) && rows.refresh >= 0.0, Refusal::invalid),
               positive(rows.scale));
}

auto check_rows(Rows rows) -> std::expected<Rows, Refusal> {
    const auto valid = [&rows](const auto& row) { return check(rows, row); };
    return all(check(rows),
               each(rows.components, valid),
               each(rows.pieces, valid),
               each(rows.formats, valid),
               each(rows.graduations, valid),
               each(rows.stops, valid),
               each(rows.gradients, valid),
               each(rows.styles, valid),
               each(rows.readout_runs, valid),
               each(rows.rails, valid),
               each(rows.motions, valid),
               each(rows.joins, valid),
               each(rows.drags, valid),
               each(rows.primitives, valid),
               each(rows.parts, valid),
               each(rows.cells, valid),
               each(rows.panels, valid))
        .transform([&rows] { return std::move(rows); });
}

auto check_image(const Pool<Image>& images, const rasm_rhino_style& style) -> std::expected<void, Refusal> {
    return style.shadow.image.pool == 0U ? std::expected<void, Refusal>{} : images.find(style.shadow.image).and_then([](const Image& image) {
        return image.visit(Overloaded{
            [](const Bitmap&) { return std::expected<void, Refusal>{}; },
            [](const Svg&) -> std::expected<void, Refusal> { return std::unexpected{Refusal::mismatched}; },
        });
    });
}

auto check_image(const Pool<Image>& images, const rasm_rhino_primitive& primitive) -> std::expected<void, Refusal> {
    return primitive.kind != rasm_rhino_primitive_kind_image || primitive.data.image.svg.count != 0U ? std::expected<void, Refusal>{}
                                                                                                     : images.find(primitive.data.image.image).transform([](const Image&) {});
}

auto check_images(const Pool<Image>& images, Rows rows) -> std::expected<Rows, Refusal> {
    const auto found = [&images](const auto& row) { return check_image(images, row); };
    return all(each(rows.styles, found), each(rows.primitives, found)).transform([&rows] { return std::move(rows); });
}

// --- [POOLS]

template <auto Elements, auto Count, auto Column>
auto copy(const rasm_rhino_display_list& list, Rows& rows) -> std::expected<void, Refusal> {
    return elements_of(list.*Elements, list.*Count).transform([&rows](auto elements) {
        rows.*Column = elements
                       | std::views::transform([](const auto& element) { return std::bit_cast<std::ranges::range_value_t<std::remove_reference_t<decltype(rows.*Column)>>>(element); })
                       | std::ranges::to<std::vector>();
    });
}

auto copy_pools(const rasm_rhino_display_list& list) -> std::expected<Rows, Refusal> {
    Rows rows{};
    return all(copy<&rasm_rhino_display_list::components, &rasm_rhino_display_list::component_count, &Rows::components>(list, rows),
               copy<&rasm_rhino_display_list::values, &rasm_rhino_display_list::value_count, &Rows::values>(list, rows),
               copy<&rasm_rhino_display_list::operations, &rasm_rhino_display_list::operation_count, &Rows::operations>(list, rows),
               copy<&rasm_rhino_display_list::scalars, &rasm_rhino_display_list::scalar_count, &Rows::scalars>(list, rows),
               copy<&rasm_rhino_display_list::pieces, &rasm_rhino_display_list::piece_count, &Rows::pieces>(list, rows),
               copy<&rasm_rhino_display_list::formats, &rasm_rhino_display_list::format_count, &Rows::formats>(list, rows),
               copy<&rasm_rhino_display_list::graduations, &rasm_rhino_display_list::graduation_count, &Rows::graduations>(list, rows),
               copy<&rasm_rhino_display_list::stops, &rasm_rhino_display_list::stop_count, &Rows::stops>(list, rows),
               copy<&rasm_rhino_display_list::gradients, &rasm_rhino_display_list::gradient_count, &Rows::gradients>(list, rows),
               copy<&rasm_rhino_display_list::styles, &rasm_rhino_display_list::style_count, &Rows::styles>(list, rows),
               copy<&rasm_rhino_display_list::readout_runs, &rasm_rhino_display_list::readout_run_count, &Rows::readout_runs>(list, rows),
               copy<&rasm_rhino_display_list::rails, &rasm_rhino_display_list::rail_count, &Rows::rails>(list, rows),
               copy<&rasm_rhino_display_list::motions, &rasm_rhino_display_list::motion_count, &Rows::motions>(list, rows),
               copy<&rasm_rhino_display_list::joins, &rasm_rhino_display_list::join_count, &Rows::joins>(list, rows),
               copy<&rasm_rhino_display_list::drags, &rasm_rhino_display_list::drag_count, &Rows::drags>(list, rows),
               copy<&rasm_rhino_display_list::primitives, &rasm_rhino_display_list::primitive_count, &Rows::primitives>(list, rows),
               copy<&rasm_rhino_display_list::parts, &rasm_rhino_display_list::part_count, &Rows::parts>(list, rows),
               copy<&rasm_rhino_display_list::cells, &rasm_rhino_display_list::cell_count, &Rows::cells>(list, rows),
               copy<&rasm_rhino_display_list::panels, &rasm_rhino_display_list::panel_count, &Rows::panels>(list, rows),
               copy<&rasm_rhino_display_list::keys, &rasm_rhino_display_list::key_count, &Rows::keys>(list, rows),
               copy<&rasm_rhino_display_list::texts, &rasm_rhino_display_list::text_count, &Rows::texts>(list, rows),
               copy<&rasm_rhino_display_list::objects, &rasm_rhino_display_list::object_count, &Rows::objects>(list, rows))
        .transform([&list, &rows] {
            rows.longest_transition = std::ranges::fold_left(rows.styles | std::views::transform(&rasm_rhino_style::states) | std::views::join,
                                                             0.0,
                                                             [](double held, const rasm_rhino_state_style& surface) { return std::max(held, surface.transition.seconds); });
            rows.refresh = list.refresh;
            rows.scale = list.scale;
            rows.singular = list.singular;
            rows.plural = list.plural;
            rows.frame = list.frame;
            rows.presence = list.presence;
            rows.alternate = list.alternate;
            return std::move(rows);
        });
}

template <typename... Class>
auto adopt(const ON_Geometry& source, std::type_identity<std::variant<std::shared_ptr<const Class>...>>) -> std::expected<Geometry, Refusal> {
    std::expected<Geometry, Refusal> adopted = std::unexpected{Refusal::unsupported};
    const auto take = [&source, &adopted]<typename Kind>(std::type_identity<Kind>) {
        const Kind* const typed = Kind::Cast(&source);
        if (typed != nullptr) {
            std::unique_ptr<const Kind, std::default_delete<const ON_Object>> duplicate{typed->Duplicate()};
            adopted = duplicate ? std::expected<Geometry, Refusal>{std::shared_ptr<const Kind>{std::move(duplicate)}} : std::unexpected{Refusal::declined};
        }
        return typed != nullptr;
    };
    static_cast<void>((take(std::type_identity<Class>{}) || ...));
    return adopted;
}

auto adopt_geometries(Rows rows, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return elements_of(list.geometries, list.geometry_count)
        .and_then([prior](std::span<const void* const> pointers) {
            return decode_each(std::views::indices(pointers.size()), [prior, pointers](std::size_t index) {
                return pointers[index] != nullptr                  ? adopt(*static_cast<const ON_Geometry*>(pointers[index]), std::type_identity<Geometry>{})
                       : prior && index < prior->geometries.size() ? std::expected<Geometry, Refusal>{prior->geometries[index]}
                                                                   : std::unexpected{Refusal::out_of_range};
            });
        })
        .transform([&rows](std::vector<Geometry> geometries) {
            rows.geometries = std::move(geometries);
            return std::move(rows);
        });
}

// --- [TEXT]

auto widen(std::span<const std::uint16_t> utf16) -> std::expected<ON_wString, Refusal> {
    return require(std::in_range<int>(utf16.size()), Refusal::out_of_range).transform([utf16] {
        const std::vector<wchar_t> text = transcoded(ON_ConvertUTF16ToWideChar, utf16);
        return ON_wString{text.data(), static_cast<int>(text.size())};
    });
}

auto ranges_of(const Rows& rows, std::span<const rasm_rhino_font> fonts) -> std::vector<rasm_rhino_range> {
    const auto kind = [](rasm_rhino_primitive_kind wanted) { return [wanted](const rasm_rhino_primitive& primitive) { return primitive.kind == wanted; }; };
    std::vector<rasm_rhino_range> ranges{rasm_rhino_range{}, rows.singular, rows.plural};
    ranges.append_range(rows.texts);
    ranges.append_range(rows.pieces | std::views::transform(&rasm_rhino_piece::separator));
    ranges.append_range(rows.formats | std::views::transform(&rasm_rhino_format::suffix));
    ranges.append_range(rows.formats | std::views::transform(&rasm_rhino_format::unset));
    ranges.append_range(fonts | std::views::transform(&rasm_rhino_font::family));
    ranges.append_range(rows.readout_runs | std::views::transform(&rasm_rhino_readout_run::text));
    ranges.append_range(rows.parts | std::views::transform(&rasm_rhino_part::tooltip));
    ranges.append_range(rows.cells | std::views::transform(&rasm_rhino_cell::text));
    ranges.append_range(rows.cells | std::views::transform(&rasm_rhino_cell::caption));
    ranges.append_range(rows.cells | std::views::transform(&rasm_rhino_cell::placeholder));
    ranges.append_range(
        rows.primitives | std::views::filter(kind(rasm_rhino_primitive_kind_geometry)) | std::views::transform([](const rasm_rhino_primitive& primitive) { return primitive.data.geometry.texture; }));
    ranges.append_range(
        rows.primitives | std::views::filter(kind(rasm_rhino_primitive_kind_image)) | std::views::transform([](const rasm_rhino_primitive& primitive) { return primitive.data.image.svg; }));
    return ranges;
}

auto strings_of(std::span<const std::uint16_t> characters, std::vector<rasm_rhino_range> ranges) -> std::expected<std::flat_map<std::uint64_t, ON_wString>, Refusal> {
    return require(std::ranges::all_of(ranges, std::bind_front(holds, characters.size())), Refusal::out_of_range)
        .and_then([characters, &ranges] {
            std::ranges::sort(ranges, {}, key_of);
            const auto [first, last] = std::ranges::unique(ranges, {}, key_of);
            ranges.erase(first, last);
            return decode_each(ranges, [characters](rasm_rhino_range range) { return widen(characters.subspan(range.first, range.count)); });
        })
        .transform([&ranges](std::vector<ON_wString> texts) {
            return std::flat_map<std::uint64_t, ON_wString>{std::sorted_unique, ranges | std::views::transform(key_of) | std::ranges::to<std::vector>(), std::move(texts)};
        });
}

auto font_of(const Rows& rows, const rasm_rhino_font& font) -> std::expected<std::reference_wrapper<const ON_Font>, Refusal> {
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
                           Refusal::invalid);
        },
        from_unsigned<&ON_Font::FontWeightFromUnsigned>(font.weight),
        from_unsigned<&ON_Font::FontStyleFromUnsigned>(font.style),
        from_unsigned<&ON_Font::FontStretchFromUnsigned>(font.stretch));
}

auto decode_text(Rows rows, const rasm_rhino_display_list& list) -> std::expected<Rows, Refusal> {
    return elements_of(list.fonts, list.font_count)
        .and_then([&rows, &list](std::span<const rasm_rhino_font> fonts) {
            return elements_of(list.characters, list.character_count)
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

constexpr auto operand_of(rasm_rhino_operation_kind kind) noexcept -> std::optional<Operand> {
    switch (kind) {
    case rasm_rhino_operation_kind_constant:
    case rasm_rhino_operation_kind_modifier:
    case rasm_rhino_operation_kind_point_size:
        return Operand::leaf;
    case rasm_rhino_operation_kind_component:
    case rasm_rhino_operation_kind_initial:
    case rasm_rhino_operation_kind_requested:
        return Operand::component;
    case rasm_rhino_operation_kind_placed:
        return Operand::placed;
    case rasm_rhino_operation_kind_state:
        return Operand::state;
    case rasm_rhino_operation_kind_add:
    case rasm_rhino_operation_kind_subtract:
    case rasm_rhino_operation_kind_multiply:
    case rasm_rhino_operation_kind_divide:
    case rasm_rhino_operation_kind_power:
    case rasm_rhino_operation_kind_logarithm:
    case rasm_rhino_operation_kind_minimum:
    case rasm_rhino_operation_kind_maximum:
    case rasm_rhino_operation_kind_less:
    case rasm_rhino_operation_kind_equal:
    case rasm_rhino_operation_kind_cosine:
    case rasm_rhino_operation_kind_sine:
    case rasm_rhino_operation_kind_arctangent:
        return Operand::binary;
    }
    return std::nullopt;
}

auto operand_of(const Rows& rows, const rasm_rhino_operation& operation) -> std::expected<Operand, Refusal> {
    const auto names = [&operation](std::size_t pool, Operand named) { return within(pool, operation.component).transform([named] { return named; }); };
    const auto checked = [&rows, &operation, &names](Operand classified) -> std::expected<Operand, Refusal> {
        switch (classified) {
        case Operand::leaf:
        case Operand::binary:
            return classified;
        case Operand::component:
            return names(rows.components.size(), classified);
        case Operand::placed:
            return require(operation.axis < coordinates, Refusal::invalid).and_then([&rows, &names, classified] { return names(rows.parts.size(), classified); });
        case Operand::state:
            return names(rows.parts.size(), classified);
        }
        unreachable_enumerator();
    };
    const std::optional<Operand> operand = operand_of(operation.kind);
    return operand ? checked(*operand) : std::unexpected{Refusal::invalid};
}

auto advance(Stack stack, Operand operand) -> std::expected<Stack, Refusal> {
    return operand != Operand::binary ? std::expected<Stack, Refusal>{Stack{.current = stack.current + 1U, .deepest = std::max(stack.deepest, stack.current + 1U)}}
           : stack.current < pair     ? std::unexpected{Refusal::invalid}
                                      : std::expected<Stack, Refusal>{Stack{.current = stack.current - 1U, .deepest = stack.deepest}};
}

auto depth_of(const Rows& rows, const rasm_rhino_scalar& scalar) -> std::expected<std::size_t, Refusal> {
    const auto step = [&rows](std::expected<Stack, Refusal> stack, const rasm_rhino_operation& operation) {
        return stack.and_then([&rows, &operation](Stack held) { return operand_of(rows, operation).and_then(std::bind_front(advance, held)); });
    };
    return within(rows.operations.size(), scalar.program)
        .and_then([&rows, &scalar, &step] { return std::ranges::fold_left(slice(rows.operations, scalar.program), std::expected<Stack, Refusal>{Stack{}}, step); })
        .and_then([&scalar](Stack stack) { return require(stack.current == std::min<std::size_t>(scalar.program.count, 1U), Refusal::invalid).transform([stack] { return stack.deepest; }); });
}

auto scalars_of(const rasm_rhino_place& place) { return std::array{place.x, place.y, place.z}; }

auto scalars_of(const rasm_rhino_stop& stop) { return std::array{stop.position}; }

auto scalars_of(const rasm_rhino_gradient& gradient) { return std::array{gradient.from.x, gradient.from.y, gradient.from.z, gradient.to.x, gradient.to.y, gradient.to.z, gradient.repeat}; }

auto scalars_of(const rasm_rhino_state_style& surface) {
    return std::array{
        surface.fill.at,
        surface.stroke.at,
        surface.ink.at,
        surface.halo.at,
        surface.width,
        surface.opacity,
        surface.extent,
        surface.inner,
        surface.corner,
        surface.font_size,
    };
}

auto scalars_of(const rasm_rhino_style& style) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held =
        style.states | std::views::transform([](const rasm_rhino_state_style& surface) { return scalars_of(surface); }) | std::views::join | std::ranges::to<std::vector>();
    held.push_back(style.preview.at);
    return held;
}

auto scalars_of(const rasm_rhino_readout_run& run) { return std::array{run.value}; }

auto scalars_of(const rasm_rhino_rail& rail) { return std::array{rail.from, rail.to}; }

auto scalars_of(const rasm_rhino_join& join) { return std::array{join.when}; }

auto scalars_of(const rasm_rhino_motion& motion) { return scalars_of(motion.origin); }

auto scalars_of(const rasm_rhino_primitive& primitive) -> std::vector<rasm_rhino_scalar> {
    const rasm_rhino_primitive_data& data = primitive.data;
    switch (primitive.kind) {
    case rasm_rhino_primitive_kind_geometry:
    case rasm_rhino_primitive_kind_path:
    case rasm_rhino_primitive_kind_shape:
    case rasm_rhino_primitive_kind_object:
        return {};
    case rasm_rhino_primitive_kind_point:
        return {std::from_range, scalars_of(data.point)};
    case rasm_rhino_primitive_kind_sector:
        return {data.sector.origin.x, data.sector.origin.y, data.sector.origin.z, data.sector.inner, data.sector.outer, data.sector.from, data.sector.to};
    case rasm_rhino_primitive_kind_ruler:
        return {data.ruler.drawn_from, data.ruler.drawn_to};
    case rasm_rhino_primitive_kind_label:
        return {std::from_range, scalars_of(data.label.at)};
    case rasm_rhino_primitive_kind_image:
        return {data.image.at.x, data.image.at.y, data.image.at.z, data.image.width, data.image.height};
    }
    unreachable_enumerator();
}

auto scalars_of(const rasm_rhino_part& part) {
    return std::array{part.origin.x, part.origin.y, part.origin.z, part.repeat_offset.x, part.repeat_offset.y, part.repeat_offset.z, part.shown, part.repeat, part.repeat_rotation};
}

auto scalars_of(const rasm_rhino_cell& cell) { return std::array{cell.shown, cell.extent}; }

template <typename... Pools>
auto every_scalar(const std::vector<rasm_rhino_scalar>& scalars, const Pools&... pools) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> every{std::from_range, scalars};
    (every.append_range(pools | std::views::transform([](const auto& row) { return scalars_of(row); }) | std::views::join), ...);
    return every;
}

auto relative_of(const Rows& rows, std::span<const rasm_rhino_scalar> scalars) -> std::vector<std::uint8_t> {
    std::vector<std::uint8_t> relative(rows.operations.size(), 0U);
    for (const rasm_rhino_scalar& scalar : scalars | std::views::filter([](const rasm_rhino_scalar& held) { return held.program.count != 0U; })) {
        relative[scalar.program.first] = std::ranges::contains(slice(rows.operations, scalar.program), rasm_rhino_operation_kind_placed, &rasm_rhino_operation::kind) ? 1U : 0U;
    }
    return relative;
}

auto measure_programs(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<rasm_rhino_scalar> every =
        every_scalar(rows.scalars, rows.stops, rows.gradients, rows.styles, rows.readout_runs, rows.rails, rows.motions, rows.joins, rows.primitives, rows.parts, rows.cells);
    return std::ranges::fold_left(every,
                                  std::expected<std::size_t, Refusal>{0U},
                                  [&rows](std::expected<std::size_t, Refusal> deepest, const rasm_rhino_scalar& scalar) {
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

auto reach(const Rows& rows, const rasm_rhino_stop& stop) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{stop.position};
    held.append_range(slice(rows.scalars, stop.color_components));
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_paint& paint) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{paint.at};
    held.append_range(slice(rows.scalars, paint.color_components));
    held.append_range(slice(rows.stops, paint.stops) | std::views::transform([&rows](const rasm_rhino_stop& stop) { return reach(rows, stop); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_state_style& surface) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(surface)};
    held.append_range(
        std::array{surface.fill, surface.stroke, surface.ink, surface.halo} | std::views::transform([&rows](const rasm_rhino_paint& paint) { return reach(rows, paint); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_style& style) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held = reach(rows, style.preview);
    held.append_range(style.states | std::views::transform([&rows](const rasm_rhino_state_style& surface) { return reach(rows, surface); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_gradient& gradient) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(gradient)};
    held.append_range(slice(rows.stops, gradient.stops) | std::views::transform([&rows](const rasm_rhino_stop& stop) { return reach(rows, stop); }) | std::views::join);
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_rail& rail) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(rail)};
    held.append_range(slice(rows.scalars, rail.places));
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_motion& motion) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held{std::from_range, scalars_of(motion)};
    held.append_range(slice(rows.scalars, motion.spans));
    held.append_range(motion.kind == rasm_rhino_motion_kind_along ? reach(rows, rows.rails[motion.rail]) : std::vector<rasm_rhino_scalar>{});
    return held;
}

auto reach(const Rows& rows, const rasm_rhino_primitive& primitive) -> std::vector<rasm_rhino_scalar> {
    const rasm_rhino_primitive_data& data = primitive.data;
    std::vector<rasm_rhino_scalar> held = scalars_of(primitive);
    held.append_range(slice(rows.gradients, primitive.fill) | std::views::transform([&rows](const rasm_rhino_gradient& gradient) { return reach(rows, gradient); }) | std::views::join);
    switch (primitive.kind) {
    case rasm_rhino_primitive_kind_geometry:
    case rasm_rhino_primitive_kind_point:
    case rasm_rhino_primitive_kind_sector:
    case rasm_rhino_primitive_kind_shape:
    case rasm_rhino_primitive_kind_image:
    case rasm_rhino_primitive_kind_object:
        return held;
    case rasm_rhino_primitive_kind_path:
        held.append_range(
            std::array{data.path.places, data.path.samples, data.path.spans} | std::views::transform([&rows](rasm_rhino_range range) { return slice(rows.scalars, range); }) | std::views::join);
        return held;
    case rasm_rhino_primitive_kind_ruler:
        held.append_range(reach(rows, rows.rails[data.ruler.rail]));
        held.append_range(slice(rows.graduations, data.ruler.graduations)
                          | std::views::transform([&rows](const rasm_rhino_graduation& graduation) { return slice(rows.scalars, graduation.marks); })
                          | std::views::join);
        return held;
    case rasm_rhino_primitive_kind_label:
        held.append_range(slice(rows.scalars, data.label.along));
        held.append_range(slice(rows.readout_runs, data.label.readout) | std::views::transform(&rasm_rhino_readout_run::value));
        return held;
    }
    unreachable_enumerator();
}

auto style_scalars(const Rows& rows, std::uint32_t style) -> std::vector<rasm_rhino_scalar> {
    std::vector<rasm_rhino_scalar> held = reach(rows, rows.styles[style]);
    held.append_range(rows.alternate == 0U ? std::vector<rasm_rhino_scalar>{} : reach(rows, rows.styles[style + rows.alternate]));
    return held;
}

auto reads_in(const Rows& rows, std::span<const rasm_rhino_scalar> scalars) -> Reads {
    const auto operands = [&rows, scalars](Operand operand) {
        return scalars
               | std::views::transform([&rows](const rasm_rhino_scalar& scalar) { return slice(rows.operations, scalar.program); })
               | std::views::join
               | std::views::filter([operand](const rasm_rhino_operation& operation) { return operand_of(operation.kind) == operand; })
               | std::views::transform(&rasm_rhino_operation::component);
    };
    return Reads{.parts = operands(Operand::placed) | std::ranges::to<std::vector>(), .components = std::flat_set<std::uint32_t>{std::from_range, operands(Operand::component)}};
}

auto check_panel_styles(Rows rows) -> std::expected<Rows, Refusal> {
    const auto unplaced = [&rows](std::uint32_t style) { return reads_in(rows, style_scalars(rows, style)).parts.empty(); };
    return require(std::ranges::all_of(rows.panels, unplaced, &rasm_rhino_panel::style) && std::ranges::all_of(rows.cells, unplaced, &rasm_rhino_cell::style), Refusal::invalid).transform([&rows] {
        return std::move(rows);
    });
}

auto placement_reads(const Rows& rows, const rasm_rhino_part& part) -> Reads {
    const std::span<const rasm_rhino_motion> motions = slice(rows.motions, part.motions);
    std::vector<rasm_rhino_scalar> scalars{std::from_range, scalars_of(part)};
    scalars.append_range(motions | std::views::transform([&rows](const rasm_rhino_motion& motion) { return reach(rows, motion); }) | std::views::join);
    scalars.append_range(style_scalars(rows, part.style));
    Reads held = reads_in(rows, scalars);
    held.components.insert_range(motions | std::views::transform([](const rasm_rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join);
    return held;
}

auto drawing_reads(const Rows& rows, const rasm_rhino_part& part) -> Reads {
    std::vector<rasm_rhino_scalar> scalars = slice(rows.primitives, part.primitives)
                                             | std::views::transform([&rows](const rasm_rhino_primitive& primitive) { return reach(rows, primitive); })
                                             | std::views::join
                                             | std::ranges::to<std::vector>();
    scalars.append_range(style_scalars(rows, part.readout_style));
    scalars.append_range(slice(rows.readout_runs, part.readout) | std::views::transform(&rasm_rhino_readout_run::value));
    return reads_in(rows, scalars);
}

auto check_frames(const Rows& rows, std::span<const Reads> placements, std::span<const Reads> drawings) -> std::expected<void, Refusal> {
    const auto screen = [&rows](std::uint32_t part) { return rows.parts[part].frame_kind == rasm_rhino_frame_kind_screen; };
    return require(std::ranges::all_of(std::views::zip(rows.parts, placements, drawings),
                                       [&screen](const auto& reader) {
                                           const auto& [part, placement, drawing] = reader;
                                           return part.frame_kind == rasm_rhino_frame_kind_screen || (std::ranges::none_of(placement.parts, screen) && std::ranges::none_of(drawing.parts, screen));
                                       }),
                   Refusal::invalid);
}

auto order_of(std::span<const Reads> placements) -> std::expected<std::vector<std::uint32_t>, Refusal> {
    const auto parts = indices_of(placements);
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
    return require(order.size() == placements.size(), Refusal::invalid).transform([&order] { return std::move(order); });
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
    return std::views::zip(moving, drawings)
           | std::views::transform([&moved](const auto& part) {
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
    std::vector<std::uint32_t> holding = indices_of(rows.parts) | std::views::filter([&range](std::uint32_t part) { return range(part).count != 0U; }) | std::ranges::to<std::vector>();
    std::ranges::sort(holding, {}, [&range](std::uint32_t part) { return range(part).first; });
    const std::optional<std::uint32_t> end = std::ranges::fold_left(holding, std::optional{0U}, [&range](std::optional<std::uint32_t> next, std::uint32_t part) {
        return next.and_then([held = range(part)](std::uint32_t at) { return held.first == at ? std::optional{at + held.count} : std::nullopt; });
    });
    return require(end.transform([&rows](std::uint32_t at) { return std::cmp_equal(at, rows.primitives.size()); }).value_or(false), Refusal::invalid).transform([&rows, &range, &holding] {
        rows.owners = holding | std::views::transform([&range](std::uint32_t part) { return std::views::repeat(part, range(part).count); }) | std::views::join | std::ranges::to<std::vector>();
        return std::move(rows);
    });
}

auto writes_of(const Rows& rows, const rasm_rhino_input& input) -> std::flat_set<std::uint32_t> {
    const auto joined = [&rows](rasm_rhino_range joins) { return slice(rows.joins, joins) | std::views::transform(&rasm_rhino_join::component); };
    switch (input.kind) {
    case rasm_rhino_input_kind_passive:
    case rasm_rhino_input_kind_press:
    case rasm_rhino_input_kind_carry:
        return {};
    case rasm_rhino_input_kind_choose:
        return {input.component};
    case rasm_rhino_input_kind_enclose:
        return std::flat_set<std::uint32_t>{std::from_range, joined(input.joins)};
    case rasm_rhino_input_kind_hold: {
        const rasm_rhino_drag& drag = rows.drags[input.drag];
        std::flat_set<std::uint32_t> held{std::from_range,
                                          slice(rows.motions, drag.motions) | std::views::transform([](const rasm_rhino_motion& motion) { return indices_of(motion.components); }) | std::views::join};
        held.insert_range(joined(drag.joins));
        held.insert_range(indices_of(drag.pressure));
        return held;
    }
    }
    unreachable_enumerator();
}

auto order_parts(Rows rows) -> std::expected<Rows, Refusal> {
    const std::vector<Reads> placements = rows.parts | std::views::transform(std::bind_front(placement_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    const std::vector<Reads> drawings = rows.parts | std::views::transform(std::bind_front(drawing_reads, std::cref(rows))) | std::ranges::to<std::vector>();
    return check_frames(rows, placements, drawings).and_then([&placements] { return order_of(placements); }).and_then([&rows, &placements, &drawings](std::vector<std::uint32_t> order) {
        const std::vector<std::vector<std::uint32_t>> reads = reads_of(placements, drawings, order);
        const std::flat_set<std::uint32_t> celled{std::from_range, rows.cells | std::views::transform([](const rasm_rhino_cell& cell) { return indices_of(cell.parts); }) | std::views::join};
        rows.order = std::move(order);
        return decode_each(indices_of(rows.parts),
                           [&rows, &reads, &celled](std::uint32_t index) {
                               const rasm_rhino_part& part = rows.parts[index];
                               return (part.projection.count == 0U
                                           ? std::expected<std::optional<ON_Viewport>, Refusal>{}
                                           : cast<ON_Viewport>(rows.geometries[part.projection.first]).transform([](const ON_Viewport& viewport) { return std::optional{viewport}; }))
                                   .transform([&rows, &reads, &celled, &part, index](std::optional<ON_Viewport> projection) {
                                       return Part_facts{
                                           .reads = reads[index],
                                           .writes = writes_of(rows, part.input).extract(),
                                           .projection = std::move(projection),
                                           .in_cell = celled.contains(index),
                                           .locked = locks(rows, part.input),
                                           .responsive = part.input.kind != rasm_rhino_input_kind_passive || part.step.count != 0U || part.tooltip.count != 0U || part.secondary.count != 0U,
                                       };
                                   });
                           })
            .transform([&rows](std::vector<Part_facts> facts) {
                rows.facts = std::move(facts);
                return std::move(rows);
            });
    });
}

// --- [VALUES]

auto keeps(const Rows& live, const Rows& next, std::uint32_t held) -> bool {
    if (held >= next.parts.size()) {
        return false;
    }
    const rasm_rhino_part& prior = live.parts[held];
    const rasm_rhino_part& part = next.parts[held];
    const auto motions = [](const Rows& rows, const rasm_rhino_input& input) { return slice(rows.motions, rows.drags[input.drag].motions); };
    const auto motion = [](const rasm_rhino_motion& from, const rasm_rhino_motion& to) { return from.kind == to.kind && from.axes == to.axes && identical(from.components, to.components); };
    return prior.input.kind == part.input.kind && identical(prior.step, part.step) && live.facts[held].writes == next.facts[held].writes
           && (prior.input.kind != rasm_rhino_input_kind_hold || std::ranges::equal(motions(live, prior.input), motions(next, part.input), motion));
}

auto values_of(std::span<const Value> live, std::span<const double> values, std::optional<std::span<const std::uint32_t>> writes) -> std::vector<Value> {
    const auto defined = [live, shaped = live.size() == values.size(), writes](const auto& row) -> Value {
        const auto& [index, value] = row;
        if (writes && std::ranges::binary_search(*writes, index)) {
            return live[index];
        }
        if (!shaped) {
            return {.current = value, .initial = value, .requested = value, .from = value};
        }
        const Value& shown = live[index];
        const bool targeted = identical(shown.requested, value);
        return {
            .current = targeted ? shown.current : value,
            .initial = writes ? shown.initial : value,
            .requested = value,
            .from = targeted ? shown.from : value,
            .changed = targeted ? shown.changed : Clock::time_point{},
            .transition = targeted ? shown.transition : rasm_rhino_transition{},
        };
    };
    return std::views::zip(std::views::iota(0U), values) | std::views::transform(defined) | std::ranges::to<std::vector>();
}

// --- [ENDINGS]

auto take_host(State& state, rasm_rhino_handle handle) -> std::expected<std::shared_ptr<void>, Refusal> {
    return state.hosts.take(handle).transform([](std::unique_ptr<Host> taken) {
        redraw(*taken);
        return std::shared_ptr<void>{std::move(taken)};
    });
}

auto take_list(State& state, rasm_rhino_handle handle) -> std::expected<std::shared_ptr<void>, Refusal> {
    const std::vector<rasm_rhino_handle> hosts = hosts_of(state, handle) | std::views::transform([](const auto host) { return host.handle; }) | std::ranges::to<std::vector>();
    return state.lists.take(handle).transform([&state, &hosts](std::shared_ptr<List> taken) {
        for (const rasm_rhino_handle host : hosts) {
            if (!take_host(state, host).transform(&Protected_region::end)) {
                verbose_abort("listed host left its pool before its list");
            }
        }
        return std::shared_ptr<void>{std::move(taken)};
    });
}

}

// --- [DECODING]

auto transition_of(const rasm_rhino_transition& transition) -> std::expected<rasm_rhino_transition, Refusal> {
    const auto unit = [](double value) { return value >= 0.0 && value <= 1.0; };
    return require(std::isfinite(transition.seconds) && transition.seconds >= 0.0 && unit(transition.x1) && unit(transition.x2) && std::isfinite(transition.y1) && std::isfinite(transition.y2),
                   Refusal::invalid)
        .transform([&transition] { return transition; });
}

auto same(const Rows& rows, const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool {
    const auto operation = [](const rasm_rhino_operation& from, const rasm_rhino_operation& to) {
        return from.kind == to.kind && from.component == to.component && from.axis == to.axis && identical(from.constant, to.constant);
    };
    const auto scalar = [&rows, operation](const rasm_rhino_scalar& from, const rasm_rhino_scalar& to) {
        return identical(from.constant, to.constant) && std::ranges::equal(slice(rows.operations, from.program), slice(rows.operations, to.program), operation);
    };
    const auto scalars = [&rows, scalar](rasm_rhino_range from, rasm_rhino_range to) { return std::ranges::equal(slice(rows.scalars, from), slice(rows.scalars, to), scalar); };
    const auto rail = [&](const rasm_rhino_rail& from, const rasm_rhino_rail& to) {
        return from.degree == to.degree && from.flags == to.flags && scalar(from.from, to.from) && scalar(from.to, to.to) && scalars(from.places, to.places)
               && (from.places.count != 0U || rows.geometries[from.geometry] == rows.geometries[to.geometry]);
    };
    return left.kind == right.kind && left.axes == right.axes && left.flags == right.flags && identical(left.components, right.components) && identical(left.plane, right.plane)
           && std::ranges::equal(scalars_of(left), scalars_of(right), scalar) && scalars(left.spans, right.spans)
           && (left.kind != rasm_rhino_motion_kind_along || rail(rows.rails[left.rail], rows.rails[right.rail]));
}

auto decode(const Pool<Image>& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return copy_pools(list)
        .and_then([&list, prior](Rows rows) { return adopt_geometries(std::move(rows), list, prior); })
        .and_then([&list](Rows rows) { return decode_text(std::move(rows), list); })
        .and_then(check_rows)
        .and_then([&images](Rows rows) { return check_images(images, std::move(rows)); })
        .and_then(own_primitives)
        .and_then(measure_programs)
        .and_then(check_panel_styles)
        .and_then(order_parts);
}

auto define(List& list, Rows rows) -> void {
    const std::optional<std::uint32_t> held = list.interaction.held();
    if (held && !keeps(list.rows, rows, *held)) {
        list.pending = std::move(rows);
        return;
    }
    const auto remaining = [count = rows.parts.size()](std::optional<std::uint32_t> part) {
        return part.and_then([count](std::uint32_t at) { return at < count ? std::optional{at} : std::nullopt; });
    };
    list.values = values_of(list.values, rows.values, held.transform([&list](std::uint32_t part) { return std::span<const std::uint32_t>{list.rows.facts[part].writes}; }));
    list.changes.resize(rows.parts.size());
    list.marked.resize(rows.parts.size());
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
    std::erase_if(list.evaluations, [&rows](const Evaluation& evaluation) {
        return evaluation.placements.size() != rows.parts.size() || evaluation.results.size() != rows.operations.size() || evaluation.built.size() != rows.primitives.size()
               || evaluation.stack.size() < rows.stack;
    });
    list.interaction.hovered = remaining(list.interaction.hovered);
    list.interaction.focused = remaining(list.interaction.focused);
    list.rows = std::move(rows);
    list.pending.reset();
    list.revision += 1U;
    list.defined += 1U;
    if (const std::shared_ptr<const State> state = list.state.lock()) {
        for (const auto host : hosts_of(*state, list.handle)) {
            host.value.get()->redefined();
        }
    }
}

auto access_of(const std::weak_ptr<State>& display, rasm_rhino_handle list) -> std::optional<List_access> {
    std::shared_ptr<State> state = display.lock();
    const auto found = state == nullptr ? std::unexpected{Refusal::missing} : state->lists.find(list);
    return found ? std::optional{List_access{.state = std::move(state), .list = found->get()}} : std::nullopt;
}

auto release(State& state, rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    const auto mismatched = [](const std::expected<std::shared_ptr<void>, Refusal>& taken) { return !taken && taken.error() == Refusal::mismatched; };
    const std::expected<std::shared_ptr<void>, Refusal> list = take_list(state, handle);
    const std::expected<std::shared_ptr<void>, Refusal> taken = mismatched(list) ? take_host(state, handle) : list;
    return mismatched(taken) ? state.images.remove(handle) : taken.transform(&Protected_region::end);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    const std::shared_ptr<State>& state = session->display;
    return status_of(decode(state->images, *list, std::nullopt)
                         .and_then([&state, callbacks](Rows rows) {
                             return state->lists.add([&rows, &state, callbacks](rasm_rhino_handle added) {
                                 std::shared_ptr<List> made = std::make_shared<List>(List{.registration = Registration{callbacks}, .state = state, .handle = added});
                                 define(*made, std::move(rows));
                                 return made;
                             });
                         })
                         .transform([&state](rasm_rhino_handle added) {
                             if (!state->extents) {
                                 state->extents = extents_of(*state);
                             }
                             return added;
                         }),
                     *handle);
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    const State& state = *session->display;
    return status_of(state.lists.find(handle).and_then([&state, list](const std::shared_ptr<List>& found) {
        List& target = *found;
        const Rows& prior = target.pending ? *target.pending : target.rows;
        return decode(state.images, *list, prior).transform([&target](Rows rows) { define(target, std::move(rows)); });
    }));
}

}
