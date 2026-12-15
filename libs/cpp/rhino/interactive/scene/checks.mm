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
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::scene {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t hsva = 4U;

static_assert(std::extent_v<decltype(rasm_rhino_style::states)> == magic_enum::enum_count<rasm_rhino_style_state>());

// --- [MODELS] --------------------------------------------------------------------------

struct Input_row {
    rasm_rhino_input_kind kind;
    auto (*check)(const Rows& rows, const rasm_rhino_input& input) -> std::expected<void, Refusal>;
};

struct Pool_column {
    auto (*copy)(const rasm_rhino_display_list& list, Rows& rows) -> std::expected<void, Refusal>;
    auto (*validate)(const Rows& rows) -> std::expected<void, Refusal>;
};

struct Shape_row {
    rasm_rhino_primitive_kind kind;
    auto (*decode)(const rasm_rhino_primitive& raw) -> Primitive;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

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

auto check(const Rows&, const rasm_rhino_piece& piece) -> std::expected<void, Refusal> { return all(positive(piece.radix), require(piece.padding >= 0, Refusal::invalid)); }

auto check(const Rows& rows, const rasm_rhino_format& format) -> std::expected<void, Refusal> {
    return all(within(rows.texts.size(), format.items),
        within(rows.pieces.size(), format.pieces),
        enumerator_of(format.kind),
        from_unsigned<&ON_DimStyle::AngleFormatFromUnsigned>(format.angle),
        require(format.dimension >= 0 && std::cmp_less_equal(format.dimension, coordinates), Refusal::invalid),
        require(std::isnormal(format.factor), Refusal::invalid));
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
        try_for_each(style.states, [&rows](const rasm_rhino_state_style& surface) { return check(rows, surface); }));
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
            return kind == rasm_rhino_motion_kind_along
                       ? require(motion.components.count >= 1U, Refusal::invalid).and_then([&rows, &motion] { return within(rows.rails.size(), motion.rail); })
                       : require(std::cmp_less_equal(std::popcount(motion.axes), motion.components.count) || (kind == rasm_rhino_motion_kind_scale && motion.components.count == 1U), Refusal::invalid);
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

constexpr std::array inputs{Input_row{.kind = rasm_rhino_input_kind_passive, .check = [](const Rows&, const rasm_rhino_input&) static -> std::expected<void, Refusal> { return {}; }},
    Input_row{.kind = rasm_rhino_input_kind_press, .check = [](const Rows&, const rasm_rhino_input&) static -> std::expected<void, Refusal> { return {}; }},
    Input_row{.kind = rasm_rhino_input_kind_choose, .check = [](const Rows& rows, const rasm_rhino_input& input) static { return within(rows.components.size(), input.component); }},
    Input_row{.kind = rasm_rhino_input_kind_hold, .check = [](const Rows& rows, const rasm_rhino_input& input) static { return within(rows.drags.size(), input.drag); }},
    Input_row{.kind = rasm_rhino_input_kind_enclose,
        .check = [](const Rows&, const rasm_rhino_input& input) static { return require(input.places.count == coordinates * input.joins.count, Refusal::invalid); }},
    Input_row{.kind = rasm_rhino_input_kind_carry, .check = [](const Rows& rows, const rasm_rhino_input& input) static { return check_style(rows, input.candidate_style); }}};
static_assert(indexed(inputs, &Input_row::kind));

auto check(const Rows& rows, const rasm_rhino_input& input) -> std::expected<void, Refusal> {
    return all(within(rows.joins.size(), input.joins), within(rows.scalars.size(), input.places, coordinates))
        .and_then([&input] { return enumerator_of(input.kind); })
        .and_then([&rows, &input](rasm_rhino_input_kind kind) { return inputs[std::to_underlying(kind)].check(rows, input); });
}

auto check(const Rows& rows, const rasm_rhino_path& path) -> std::expected<void, Refusal> {
    const std::size_t scalars = rows.scalars.size();
    const bool sampled = path.samples.count != 0U;
    return all(within(scalars, path.places, coordinates),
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

auto check(const Rows& rows, const Primitive& primitive) -> std::expected<void, Refusal> {
    return either(rows.gradients.size(), primitive.fill, 1U).and_then([&rows, &primitive] -> std::expected<void, Refusal> {
        return primitive.shape.visit(Overloaded{[&rows](const rasm_rhino_geometry_primitive& geometry) {
                                                    return within(rows.geometries.size(), geometry.geometry).and_then([&rows, &geometry] {
                                                        return require(!cast<ON_Viewport>(rows.geometries[geometry.geometry]).has_value(), Refusal::unsupported);
                                                    });
                                                },
            [](const One_of<rasm_rhino_place, rasm_rhino_image, rasm_rhino_uuid> auto&) -> std::expected<void, Refusal> { return {}; },
            [](const rasm_rhino_sector& sector) {
                return all(plane_of(sector.plane), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.start_arrow), from_unsigned<&ON_Arrowhead::ArrowTypeFromUnsigned>(sector.end_arrow));
            },
            [&rows](const rasm_rhino_path& path) { return check(rows, path); },
            [&rows](const rasm_rhino_ruler& ruler) { return check(rows, ruler); },
            [](const rasm_rhino_shape& shape) { return check(shape); },
            [&rows](const rasm_rhino_label& label) { return check(rows, label); }});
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
    return all(within(rows.parts.size(), cell.parts), within(rows.panels.size(), cell.panel), check_style(rows, cell.style))
        .and_then([&cell] { return enumerator_of(cell.kind); })
        .and_then([&rows, &cell](rasm_rhino_cell_kind kind) -> std::expected<void, Refusal> {
            switch (kind) {
            case rasm_rhino_cell_kind_drawn:
                return within(rows.components.size(), rasm_rhino_range{.first = cell.component, .count = pair});
            case rasm_rhino_cell_kind_list:
                return within(rows.components.size(), cell.component);
            case rasm_rhino_cell_kind_row:
            case rasm_rhino_cell_kind_entry:
                return {};
            }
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
        positive(rows.scale));
}

template <auto Column>
auto validate(const Rows& rows) -> std::expected<void, Refusal> {
    const Overloaded each{[&rows]<typename Row>(const std::vector<Row>& pool) { return try_for_each(pool, [&rows](const Row& row) { return check(rows, row); }); },
        []<One_of<double, rasm_rhino_operation, rasm_rhino_scalar, rasm_rhino_key_edit, rasm_rhino_range, ON_UUID> Row>(const std::vector<Row>&) static -> std::expected<void, Refusal> { return {}; }};
    return each(rows.*Column);
}

auto check_image(const decltype(viewport::State::images)& images, const rasm_rhino_style& style) -> std::expected<void, Refusal> {
    return style.shadow.image.pool == 0U ? std::expected<void, Refusal>{} : images.find(style.shadow.image).and_then([](const viewport::Image& image) {
        return image.visit(Overloaded{
            [](const viewport::Bitmap&) { return std::expected<void, Refusal>{}; }, [](const viewport::Svg&) -> std::expected<void, Refusal> { return std::unexpected{Refusal::mismatched}; }});
    });
}

auto check_image(const decltype(viewport::State::images)& images, const Primitive& primitive) -> std::expected<void, Refusal> {
    return primitive.shape.visit(
        Overloaded{[&images](const rasm_rhino_image& image) { return image.svg.count != 0U ? std::expected<void, Refusal>{} : images.find(image.image).transform([](const viewport::Image&) {}); },
            [](const auto&) -> std::expected<void, Refusal> { return {}; }});
}

auto check_images(const decltype(viewport::State::images)& images, Rows rows) -> std::expected<Rows, Refusal> {
    const auto found = [&images](const auto& row) { return check_image(images, row); };
    return all(try_for_each(rows.styles, found), try_for_each(rows.primitives, found)).transform([&rows] { return std::move(rows); });
}

// --- [POOLS]

template <rasm_rhino_display_pool Pool, typename Element>
auto pool_of(const rasm_rhino_display_list& list [[clang::lifetimebound]]) noexcept -> std::expected<std::span<const Element>, Refusal> {
    const rasm_rhino_span& span = list.pools[Pool];
    return elements_of(static_cast<const Element*>(span.data), span.count);
}

template <rasm_rhino_display_pool Pool, auto Column, typename Element = std::ranges::range_value_t<decltype(std::declval<const Rows&>().*Column)>>
constexpr Pool_column column{.copy =
                                 [](const rasm_rhino_display_list& list, Rows& rows) static {
                                     return pool_of<Pool, Element>(list).transform([&rows](std::span<const Element> elements) {
                                         rows.*Column = elements | std::views::transform([](const Element& element) static {
                                             return std::bit_cast<std::ranges::range_value_t<decltype(rows.*Column)>>(element);
                                         }) | std::ranges::to<std::vector>();
                                     });
                                 },
    .validate = validate<Column>};

template <auto Member>
auto shaped(const rasm_rhino_primitive& raw) -> Primitive {
    return {.fill = raw.fill, .shape = raw.data.*Member};
}

constexpr std::array shapes{Shape_row{.kind = rasm_rhino_primitive_kind_geometry, .decode = &shaped<&rasm_rhino_primitive_data::geometry>},
    Shape_row{.kind = rasm_rhino_primitive_kind_point, .decode = &shaped<&rasm_rhino_primitive_data::point>},
    Shape_row{.kind = rasm_rhino_primitive_kind_sector, .decode = &shaped<&rasm_rhino_primitive_data::sector>},
    Shape_row{.kind = rasm_rhino_primitive_kind_path, .decode = &shaped<&rasm_rhino_primitive_data::path>},
    Shape_row{.kind = rasm_rhino_primitive_kind_ruler, .decode = &shaped<&rasm_rhino_primitive_data::ruler>},
    Shape_row{.kind = rasm_rhino_primitive_kind_shape, .decode = &shaped<&rasm_rhino_primitive_data::shape>},
    Shape_row{.kind = rasm_rhino_primitive_kind_label, .decode = &shaped<&rasm_rhino_primitive_data::label>},
    Shape_row{.kind = rasm_rhino_primitive_kind_image, .decode = &shaped<&rasm_rhino_primitive_data::image>},
    Shape_row{.kind = rasm_rhino_primitive_kind_object, .decode = &shaped<&rasm_rhino_primitive_data::object>}};
static_assert(indexed(shapes, &Shape_row::kind));

auto decode_primitive(const rasm_rhino_primitive& raw) -> std::expected<Primitive, Refusal> {
    return enumerator_of(raw.kind).transform([&raw](rasm_rhino_primitive_kind kind) { return shapes[std::to_underlying(kind)].decode(raw); });
}

auto copy_primitives(const rasm_rhino_display_list& list, Rows& rows) -> std::expected<void, Refusal> {
    return pool_of<rasm_rhino_display_pool_primitives, rasm_rhino_primitive>(list).and_then(
        [&rows](std::span<const rasm_rhino_primitive> raw) { return decode_each(raw, decode_primitive).transform([&rows](std::vector<Primitive> decoded) { rows.primitives = std::move(decoded); }); });
}

constexpr std::array columns{column<rasm_rhino_display_pool_components, &Rows::components>,
    column<rasm_rhino_display_pool_values, &Rows::values>,
    column<rasm_rhino_display_pool_operations, &Rows::operations>,
    column<rasm_rhino_display_pool_scalars, &Rows::scalars>,
    column<rasm_rhino_display_pool_pieces, &Rows::pieces>,
    column<rasm_rhino_display_pool_formats, &Rows::formats>,
    column<rasm_rhino_display_pool_graduations, &Rows::graduations>,
    column<rasm_rhino_display_pool_stops, &Rows::stops>,
    column<rasm_rhino_display_pool_gradients, &Rows::gradients>,
    column<rasm_rhino_display_pool_styles, &Rows::styles>,
    column<rasm_rhino_display_pool_readout_runs, &Rows::readout_runs>,
    column<rasm_rhino_display_pool_rails, &Rows::rails>,
    column<rasm_rhino_display_pool_motions, &Rows::motions>,
    column<rasm_rhino_display_pool_joins, &Rows::joins>,
    column<rasm_rhino_display_pool_drags, &Rows::drags>,
    Pool_column{.copy = copy_primitives, .validate = validate<&Rows::primitives>},
    column<rasm_rhino_display_pool_parts, &Rows::parts>,
    column<rasm_rhino_display_pool_cells, &Rows::cells>,
    column<rasm_rhino_display_pool_panels, &Rows::panels>,
    column<rasm_rhino_display_pool_keys, &Rows::keys>,
    column<rasm_rhino_display_pool_texts, &Rows::texts>,
    column<rasm_rhino_display_pool_objects, &Rows::objects, rasm_rhino_uuid>};

auto check_rows(Rows rows) -> std::expected<Rows, Refusal> {
    return check(rows).and_then([&rows] { return try_for_each(columns, [&rows](const Pool_column& pool) { return pool.validate(rows); }); }).transform([&rows] { return std::move(rows); });
}

auto copy_pools(const rasm_rhino_display_list& list) -> std::expected<Rows, Refusal> {
    Rows rows{};
    return try_for_each(columns, [&](const Pool_column& pool) { return pool.copy(list, rows); }).transform([&list, &rows] {
        rows.longest_transition = std::ranges::fold_left(rows.styles | std::views::transform(&rasm_rhino_style::states) | std::views::join,
            0.0,
            [](double held, const rasm_rhino_state_style& surface) { return std::max(held, surface.transition.seconds); });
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
    const std::shared_ptr<const ON_Geometry> duplicate{source.Duplicate()};
    const Overloaded match{[] -> std::expected<Geometry, Refusal> { return std::unexpected{Refusal::unsupported}; },
        [&duplicate]<typename Kind, typename... Rest>(this const auto& self, std::type_identity<Kind>, std::type_identity<Rest>... rest) -> std::expected<Geometry, Refusal> {
            const Kind* const typed = Kind::Cast(duplicate.get());
            return typed ? std::expected<Geometry, Refusal>{std::shared_ptr<const Kind>{duplicate, typed}} : self(rest...);
        }};
    return duplicate ? match(std::type_identity<Class>{}...) : std::unexpected{((Class::Cast(&source) != nullptr) || ...) ? Refusal::declined : Refusal::unsupported};
}

auto adopt_geometries(Rows rows, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return pool_of<rasm_rhino_display_pool_geometries, const void*>(list)
        .and_then([prior](std::span<const void* const> pointers) {
            return decode_each(std::views::indices(pointers.size()), [prior, pointers](std::size_t index) {
                return pointers[index] != nullptr                  ? adopt(*static_cast<const ON_Geometry*>(pointers[index]), std::type_identity<Geometry::variant>{})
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
        const std::vector<wchar_t> text = transcoded<1U>(ON_ConvertUTF16ToWideChar, utf16);
        return ON_wString{text.data(), static_cast<int>(text.size())};
    });
}

auto ranges_of(const Rows& rows, std::span<const rasm_rhino_font> fonts) -> std::vector<rasm_rhino_range> {
    std::vector<rasm_rhino_range> ranges{rasm_rhino_range{}, rows.singular, rows.plural};
    const auto append = [&ranges](const auto& pool, auto... fields) { (ranges.append_range(pool | std::views::transform(fields)), ...); };
    append(rows.texts, std::identity{});
    append(rows.pieces, &rasm_rhino_piece::separator);
    append(rows.formats, &rasm_rhino_format::suffix, &rasm_rhino_format::unset);
    append(fonts, &rasm_rhino_font::family);
    append(rows.readout_runs, &rasm_rhino_readout_run::text);
    append(rows.parts, &rasm_rhino_part::tooltip);
    append(rows.cells, &rasm_rhino_cell::text, &rasm_rhino_cell::caption, &rasm_rhino_cell::placeholder);
    std::ranges::for_each(rows.primitives, [&](const Primitive& primitive) {
        primitive.shape.visit(Overloaded{[&ranges](const rasm_rhino_geometry_primitive& geometry) { ranges.push_back(geometry.texture); },
            [&ranges](const rasm_rhino_image& image) { ranges.push_back(image.svg); },
            [](const One_of<rasm_rhino_place, rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape, rasm_rhino_label, rasm_rhino_uuid> auto&) static {}});
    });
    return ranges;
}

auto strings_of(std::span<const std::uint16_t> characters, std::span<const rasm_rhino_range> ranges) -> std::expected<decltype(Rows::strings), Refusal> {
    decltype(Rows::strings) strings;
    strings.reserve(ranges.size());
    const auto hold = [&](rasm_rhino_range range) {
        return widen(characters.subspan(range.first, range.count)).transform([&strings, range](ON_wString text) { strings.emplace(key_of(range), std::move(text)); });
    };
    return require(std::ranges::all_of(ranges, std::bind_front(holds, characters.size())), Refusal::out_of_range)
        .and_then([&] { return try_for_each(ranges, [&](rasm_rhino_range range) { return strings.contains(key_of(range)) ? std::expected<void, Refusal>{} : hold(range); }); })
        .transform([&strings] { return std::move(strings); });
}

auto tabular_advance_of(const ON_Font& font) -> std::optional<int> {
    const auto advances = std::views::iota(ON__UINT32{'0'}, ON__UINT32{'9'} + 1U) | std::views::transform([&font](ON__UINT32 point) {
        return borrowed(font.CodePointGlyph(point)).transform([](const ON_FontGlyph& glyph) { return glyph.GlyphBox().m_advance.i; });
    }) | std::views::join | std::ranges::to<std::flat_set<int>>();
    return advances.size() > 1U ? std::optional{*advances.rbegin()} : std::nullopt;
}

auto font_of(const Rows& rows, const rasm_rhino_font& font) -> std::expected<Font, Refusal> {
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
        from_unsigned<&ON_Font::FontStretchFromUnsigned>(font.stretch))
        .transform([](const ON_Font& face) { return Font{.face = face, .tabular = tabular_advance_of(face)}; });
}

auto decode_text(Rows rows, const rasm_rhino_display_list& list) -> std::expected<Rows, Refusal> {
    return pool_of<rasm_rhino_display_pool_fonts, rasm_rhino_font>(list)
        .and_then([&rows, &list](std::span<const rasm_rhino_font> fonts) {
            return pool_of<rasm_rhino_display_pool_characters, std::uint16_t>(list)
                .and_then([&rows, fonts](std::span<const std::uint16_t> characters) { return strings_of(characters, ranges_of(rows, fonts)); })
                .and_then([&rows, fonts](decltype(Rows::strings) strings) {
                    rows.strings = std::move(strings);
                    return decode_each(fonts, std::bind_front(font_of, std::cref(rows)));
                });
        })
        .transform([&rows](std::vector<Font> resolved) {
            rows.fonts = std::move(resolved);
            return std::move(rows);
        });
}

}

auto validate_list_rows(const decltype(viewport::State::images)& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal> {
    return copy_pools(list)
        .and_then([&list, prior](Rows rows) { return adopt_geometries(std::move(rows), list, prior); })
        .and_then([&list](Rows rows) { return decode_text(std::move(rows), list); })
        .and_then(check_rows)
        .and_then([&images](Rows rows) { return check_images(images, std::move(rows)); });
}

}
