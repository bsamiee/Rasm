#pragma once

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
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "rhino/enumerations.hxx"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/slot_map.hxx"
#include "rhino/widgets/text/lettering.hxx"

#include "display_lists.h"

namespace rhino::viewport {

struct Drawing;

}

namespace rhino::widgets {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(rhino_place) / sizeof(rhino_scalar));
inline constexpr std::uint32_t plane_components = 3U * coordinates;
inline constexpr std::uint32_t pair = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Geometry : std::variant<std::shared_ptr<const ON_Curve>,
                      std::shared_ptr<const ON_Hatch>,
                      std::shared_ptr<const ON_PointCloud>,
                      std::shared_ptr<const ON_Mesh>,
                      std::shared_ptr<const ON_Brep>,
                      std::shared_ptr<const ON_Surface>,
                      std::shared_ptr<const ON_SubD>,
                      std::shared_ptr<const ON_Annotation>,
                      std::shared_ptr<const ON_TextDot>,
                      std::shared_ptr<const ON_Light>,
                      std::shared_ptr<const ON_NurbsCage>> {
    template <std::derived_from<ON_Geometry> Shape>
    explicit Geometry(std::shared_ptr<const Shape> shape)
        : variant{shape}, content_{content_of(*shape)} {}

    static auto content_of(const ON_Geometry& shape) -> std::uint64_t { return (static_cast<std::uint64_t>(shape.ObjectType()) << 32U) | shape.DataCRC(0U); }

    auto content() const noexcept -> std::uint64_t { return content_; }

private:
    std::uint64_t content_;
};

// --- [ROWS]

struct Primitive {
    double hatch_pitch{};
    double hatch_angle{};
    rhino_range fill{};
    std::variant<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_ruler, rhino_shape, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset, rhino_picture>
        shape;
    id resource{};
};

struct Part_facts {
    std::vector<std::uint32_t> reads;
    std::vector<std::uint32_t> writes;
    std::vector<std::uint32_t> members{};
    std::vector<std::uint32_t> points{};
    std::vector<std::uint32_t> strokes{};
    std::vector<std::uint32_t> repeated{};
    std::uint64_t drawn{};
    std::optional<std::uint32_t> menu{};
    bool locked{};
    bool responsive{};
    bool field{};
    bool picture{};
    bool pinned{};

    auto strokes_on(std::uint32_t copy) const& noexcept [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return copy == 0U ? strokes : repeated; }

    auto primitives_on(std::uint32_t copy) const& [[clang::lifetimebound]] { return std::views::concat(std::span{points}, strokes_on(copy)); }
};

struct Refusal {
    values::Rhino_error error;
    rhino_display_pool pool;
    std::uint32_t row;
};

struct Refresh_rows {
    std::vector<std::uint32_t> frames{};
    std::vector<std::uint32_t> presences{};
    std::vector<std::uint32_t> primitives{};
};

struct Style_spans {
    std::array<double, std::extent_v<decltype(rhino_style::states)>> states;
    double leave;
};

struct Rows {
    std::vector<rhino_component> components;
    std::vector<rhino_detent> detents;
    std::vector<double> values;
    std::vector<rhino_operation> operations;
    std::vector<rhino_scalar> scalars;
    std::vector<rhino_piece> pieces;
    std::vector<rhino_format> formats;
    std::vector<rhino_graduation> graduations;
    std::vector<rhino_stop> stops;
    std::vector<rhino_gradient> gradients;
    std::vector<rhino_style> styles;
    std::vector<Style_spans> style_spans;
    std::vector<rhino_readout_run> readout_runs;
    std::vector<rhino_label_place> label_places;
    std::vector<rhino_track> tracks;
    std::vector<rhino_track_map> track_maps;
    std::vector<rhino_motion> motions;
    std::vector<rhino_join> joins;
    std::vector<rhino_snap_curve> snap_curves;
    std::vector<rhino_drag> drags;
    std::vector<Primitive> primitives;
    std::vector<rhino_part> parts;
    std::vector<rhino_range> texts;
    std::vector<ON_UUID> objects;
    std::vector<rhino_inset_layer> inset_layers;
    std::vector<std::uint32_t> inset_geometry;
    std::vector<double> dashes;
    std::vector<Font> fonts;
    std::vector<Geometry> geometries;
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> part_ids;
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> component_ids;
    std::flat_map<std::array<std::uint32_t, 3U>, std::shared_ptr<viewport::Drawing>> drawings{};
    ankerl::unordered_dense::map<std::uint64_t, ON_wString> strings;
    std::vector<std::uint32_t> owners;
    ankerl::unordered_dense::set<std::uint64_t> programs{};
    std::vector<std::uint32_t> rulers{};
    std::vector<std::uint32_t> pictures{};
    std::vector<std::uint32_t> ranked{};
    std::vector<std::uint32_t> nearby{};
    std::vector<std::uint32_t> sighted{};
    std::flat_set<std::array<std::uint32_t, 2>> places{};
    std::vector<std::uint32_t> anchors{};
    std::vector<Part_facts> facts;
    Refresh_rows defined{};
    Refresh_rows valued{};
    Refresh_rows viewed{};
    Refresh_rows sighting{};
    std::size_t stack{};
    double longest_transition{};
    double scale{};
    rhino_range singular{};
    rhino_range plural{};
    rhino_range frame{};
    rhino_presence_flags presence{};
    std::uint32_t alternate{};
    bool referencing{};
    bool tracks_pointer{};

    auto part_index(std::uint64_t id) const noexcept -> std::optional<std::uint32_t> { return data::outcomes::find(part_ids, id); }

    auto component_index(std::uint64_t id) const noexcept -> std::optional<std::uint32_t> { return data::outcomes::find(component_ids, id); }

    auto part_at(std::optional<std::uint32_t> part) const& noexcept [[clang::lifetimebound, clang::nonallocating]] -> std::optional<const rhino_part&> {
        return data::outcomes::borrowed(part && *part < parts.size() ? &parts[*part] : nullptr);
    }

    auto dash_of(rhino_range range) const& noexcept [[clang::lifetimebound]] -> std::optional<std::span<const double>> {
        return range.count != 0U ? std::optional{std::span{dashes}.subspan(range.first, range.count)} : range.first != 0U ? std::optional{std::span<const double>{}} : std::nullopt;
    }

    static constexpr auto drawing_key(rhino_handle handle) noexcept { return std::array{handle.pool, handle.generation, handle.index}; }

    auto drawing(rhino_handle handle) const& noexcept [[clang::lifetimebound]] -> std::optional<viewport::Drawing&> {
        const auto found = drawings.find(drawing_key(handle));
        return data::outcomes::borrowed(found == drawings.end() ? nullptr : found->second.get());
    }
};

// --- [PRIMITIVES]

struct Primitive_key {
    std::uint64_t defined;
    std::uint64_t values;
    std::uint32_t primitive;

    auto operator==(const Primitive_key&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::derived_from<ON_Geometry> Derived>
auto as(const Geometry& geometry [[clang::lifetimebound]]) -> std::optional<const Derived&> {
    return data::outcomes::alternative<std::shared_ptr<const Derived>>(geometry).and_then([](const auto& held) static { return data::outcomes::borrowed(held.get()); });
}

template <typename Row, std::size_t Count, typename Kind>
consteval auto indexed(const std::array<Row, Count>& rows, Kind Row::* kind) -> bool {
    return Count == magic_enum::enum_count<Kind>() && std::ranges::all_of(std::views::indices(Count), [&](std::size_t index) { return std::cmp_equal(std::to_underlying(rows[index].*kind), index); });
}

inline constexpr data::outcomes::Overloaded word_of{
    [](double value) static noexcept { return std::bit_cast<std::uint64_t>(value); },
    [](float value) static noexcept -> std::uint64_t { return std::bit_cast<std::uint32_t>(value); },
    []<typename Value>(Value value) static noexcept
        requires(std::integral<Value> || std::is_enum_v<Value>)
    { return static_cast<std::uint64_t>(value); }
    };

template <typename Row>
    requires(std::has_unique_object_representations_v<Row> || std::floating_point<Row>
             || data::outcomes::One_of<Row, rhino_interval, rhino_sweep, rhino_bounding_box, rhino_vector, rhino_line, rhino_arc, rhino_circle, rhino_plane, rhino_sphere, rhino_cylinder>)
constexpr auto identical(const Row& left, const Row& right) noexcept -> bool {
    return std::bit_cast<std::array<std::byte, sizeof(Row)>>(left) == std::bit_cast<std::array<std::byte, sizeof(Row)>>(right);
}

template <std::floating_point Number, std::size_t Size>
constexpr auto identical(const std::array<Number, Size>& left, const std::array<Number, Size>& right) noexcept -> bool {
    return std::ranges::equal(left, right, {}, word_of, word_of);
}

constexpr auto identical(const rhino_scale_curve& left, const rhino_scale_curve& right) noexcept -> bool { return left.kind == right.kind && identical(left.parameter, right.parameter); }

constexpr auto identical(const rhino_transition& left, const rhino_transition& right) noexcept -> bool {
    const auto parameters = [](const rhino_transition& row) static { return std::array{row.seconds, row.x1, row.y1, row.x2, row.y2, row.bounce, row.velocity, row.rest}; };
    return left.easing == right.easing && identical(parameters(left), parameters(right));
}

constexpr auto equal(double left, double right) noexcept [[clang::nonallocating]] -> bool {
    return std::isfinite(left) && std::isfinite(right)
               ? std::fabs(std::midpoint(left, -right)) <= 0.5 * std::max(ON_ZERO_TOLERANCE, (std::fabs(left) * ON_SQRT_EPSILON) + (std::fabs(right) * ON_SQRT_EPSILON))
               : std::equal_to{}(left, right);
}

inline auto mixed(std::uint64_t digest, std::uint64_t word) noexcept -> std::uint64_t { return ankerl::unordered_dense::hash<std::tuple<std::uint64_t, std::uint64_t>>{}({digest, word}); }

// --- [ROWS]

constexpr auto holds(std::size_t size, rhino_range range) noexcept -> bool { return range.first <= size && range.count <= size - range.first; }

constexpr auto contains(rhino_range range, std::uint32_t index) noexcept [[clang::nonallocating]] -> bool { return index - range.first < range.count; }

constexpr auto indices_of(rhino_range range) noexcept { return std::views::iota(range.first, range.first + range.count); }

constexpr auto indices_of(const std::ranges::sized_range auto& rows) noexcept { return std::views::indices(static_cast<std::uint32_t>(std::ranges::size(rows))); }

inline auto components_of(std::span<const rhino_motion> motions) {
    return motions | std::views::transform([](const rhino_motion& motion) static { return indices_of(motion.components); }) | std::views::join;
}

template <std::ranges::contiguous_range Pool>
constexpr auto slice(Pool& pool [[clang::lifetimebound]], rhino_range range) noexcept [[clang::nonallocating]] {
    return std::span{pool}.subspan(range.first, range.count);
}

inline auto inset_clip(const Rows& rows [[clang::lifetimebound]], const rhino_inset& inset) -> std::optional<const ON_Curve&> {
    return inset.clip == 0U ? std::nullopt : as<ON_Curve>(rows.geometries[inset.clip - 1U]);
}

template <typename Cases>
constexpr auto visit_source(const rhino_inset& inset, const Cases& cases) -> std::invoke_result_t<const Cases&, const rhino_inset_model&> {
    switch (inset.source) {
    case rhino_inset_source_model:
        return std::invoke(cases, inset.data.model);
    case rhino_inset_source_drawing:
        return std::invoke(cases, inset.data.drawing);
    case rhino_inset_source_texture:
        return std::invoke(cases, inset.data.texture);
    }
    __builtin_verbose_trap("widgets", "inset source outside rhino_inset_source");
}

inline auto drag_of(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::optional<const rhino_drag&> {
    return rows.part_at(part).and_then([&rows](const rhino_part& row) { return data::outcomes::borrowed(row.input.kind == rhino_input_kind_hold ? &rows.drags[row.input.drag] : nullptr); });
}

template <typename Element>
auto drag_slice(const Rows& rows, std::optional<std::uint32_t> part, const std::vector<Element>& pool [[clang::lifetimebound]], rhino_range rhino_drag::* range) -> std::span<const Element> {
    return slice(pool, drag_of(rows, part).transform(range).value_or(rhino_range{}));
}

inline auto is_locked(const Rows& rows, std::uint32_t component) noexcept -> bool { return magic_enum::enum_flags_test(rows.components[component].flags, rhino_component_flags_locked); }

inline auto menu_backdrop(const rhino_part& part) noexcept -> bool {
    return part.input.kind == rhino_input_kind_passive && part.click.count != 0U && magic_enum::enum_flags_test(part.flags, rhino_part_flags_menu);
}

inline constexpr auto outputs = [](const rhino_part& part) static noexcept { return magic_enum::enum_flags_test(part.flags, rhino_part_flags_output); };

template <typename Shape>
constexpr auto as(const Primitive& primitive [[clang::lifetimebound]]) -> std::optional<const Shape&> {
    return data::outcomes::alternative<Shape>(primitive.shape);
}

template <typename... Shapes>
inline constexpr auto is_shape = [](const Primitive& primitive) static { return primitive.shape.visit([](const auto& shape) static { return data::outcomes::One_of<decltype(shape), Shapes...>; }); };

inline auto in_group(const Rows& rows, std::uint32_t group, std::optional<std::uint32_t> part) noexcept [[clang::nonallocating]] -> bool {
    const auto row = rows.part_at(part);
    return row && row->group == group;
}

inline auto text_of(const Rows& rows [[clang::lifetimebound]], rhino_range range) -> const ON_wString& { return rows.strings.find(range_key(range))->second; }

constexpr auto refused_in(rhino_display_pool pool, std::uint32_t row = 0U) noexcept {
    return [pool, row](values::Rhino_error error, std::size_t at = 0U) noexcept { return Refusal{.error = error, .pool = pool, .row = row + static_cast<std::uint32_t>(at)}; };
}

auto validate_list_rows(const values::Slot_map<std::shared_ptr<viewport::Drawing>>& drawings, const rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal>;

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool;

auto same(const Rows& rows, const rhino_track& from, const rhino_track& to) -> bool;

// --- [STATES]

inline auto belongs_to(const rhino_part& part, const ON_UUID& view) -> bool {
    const auto viewport = std::bit_cast<ON_UUID>(part.viewport);
    return ON_UuidIsNil(viewport) || viewport == view;
}

// --- [STYLES]

inline auto themes_of(const Rows& rows [[clang::lifetimebound]], std::uint32_t style) {
    return std::views::indices(rows.alternate == 0U ? 1U : 2U)
           | std::views::transform([&rows, style](std::uint32_t theme) -> const rhino_style& { return rows.styles[style + (theme * rows.alternate)]; });
}

inline auto themes_of(const Rows& rows [[clang::lifetimebound]], const rhino_part& part) {
    const bool separate = part.readout.count != 0U && part.style != part.readout_style;
    return std::array{part.style, part.readout_style} | std::views::take(separate ? 2 : 1) | std::views::transform([&rows](std::uint32_t style) { return themes_of(rows, style); }) | std::views::join;
}

inline auto spans_of(const Rows& rows [[clang::lifetimebound]], const rhino_style& style) noexcept -> const Style_spans& {
    return rows.style_spans[static_cast<std::size_t>(&style - rows.styles.data())];
}

}
