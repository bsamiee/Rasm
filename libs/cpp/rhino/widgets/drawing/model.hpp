#pragma once

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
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
#include <list>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "evaluations.hpp"
#include "geometry.hpp"
#include "lettering.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::viewport {

struct Displays;
struct Drawing;
struct Pick_filters;

}

namespace rhino::widgets::interaction {

struct Authority;

}

namespace rhino::widgets::hosts {

struct Widgets;
struct Grips;
struct Overlays;

}

namespace rhino::widgets::drawing {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(rhino_place) / sizeof(rhino_scalar));

inline constexpr std::uint32_t plane_components = 3U * coordinates;

inline constexpr std::uint32_t pair = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

struct Aperture_marker {
    std::uint64_t identity{};
};

struct Primitive {
    double hatch_pitch{};
    double hatch_angle{};
    rhino_range fill{};
    std::
        variant<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_ruler, rhino_shape, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset, Aperture_marker>
            shape;
    std::shared_ptr<const void> resource{};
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

struct Program_reads {
    std::flat_set<std::uint32_t> parts;
    std::flat_set<std::uint32_t> components;
    std::uint64_t digest{};
    bool sights{};
    bool measures{};
    bool varies{};
};

struct Programs {
    ankerl::unordered_dense::map<std::uint64_t, Program_reads> reads;
    std::flat_set<std::uint32_t> measured;
};

struct Style_spans {
    std::array<double, std::extent_v<decltype(rhino_style::states)>> states;
    double leave;
};

struct Rows {
    std::vector<rhino_component> components;
    std::vector<rhino_landmark> landmarks;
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
    std::vector<rhino_rail> rails;
    std::vector<rhino_rail_map> rail_maps;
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

    auto part_index(std::uint64_t id) const noexcept -> std::optional<std::uint32_t> { return index_of(part_ids, id); }

    auto component_index(std::uint64_t id) const noexcept -> std::optional<std::uint32_t> { return index_of(component_ids, id); }

    auto part_at(std::optional<std::uint32_t> part) const& noexcept [[clang::lifetimebound, clang::nonallocating]] -> std::optional<const rhino_part&> {
        return values::borrowed(part && *part < parts.size() ? &parts[*part] : nullptr);
    }

    auto dash_of(rhino_range range) const& noexcept [[clang::lifetimebound]] -> std::optional<std::span<const double>> {
        return range.count != 0U ? std::optional{std::span{dashes}.subspan(range.first, range.count)} : range.first != 0U ? std::optional{std::span<const double>{}} : std::nullopt;
    }

    static constexpr auto drawing_key(rhino_handle handle) noexcept { return std::array{handle.pool, handle.generation, handle.index}; }

    auto drawing(rhino_handle handle) const& noexcept [[clang::lifetimebound]] -> std::optional<viewport::Drawing&> {
        const auto found = drawings.find(drawing_key(handle));
        return values::borrowed(found == drawings.end() ? nullptr : found->second.get());
    }

private:
    static auto index_of(const ankerl::unordered_dense::map<std::uint64_t, std::uint32_t>& indices, std::uint64_t id) noexcept -> std::optional<std::uint32_t> {
        const auto found = indices.find(id);
        return found == indices.end() ? std::nullopt : std::optional{found->second};
    }
};

// --- [LISTS]

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed{};
    rhino_transition transition{};
    double duration{};
    bool external{};

    auto rested(double at) const -> Value { return {.current = at, .initial = at, .requested = at, .from = at, .changed = changed}; }

    auto accepted(double at) const -> Value { return {.current = at, .initial = initial, .requested = requested, .from = at, .changed = changed, .external = external}; }

    auto at(std::optional<double> share) const noexcept -> double {
        return duration > 0.0 ? share.transform([this](double time) { return std::lerp(from, requested, time); }).value_or(requested) : current;
    }

    auto at(Clock::time_point now) const -> double { return at(progress(transition, duration, changed, now)); }
};

struct Active_edit {
    std::flat_multiset<std::uint32_t> parts;
    std::flat_multiset<std::uint32_t> components;
};

struct Press {
    std::uint32_t part;
    bool faulted;
    std::uint64_t hold{};

    auto operator==(const Press&) const -> bool = default;
};

struct Interaction {
    struct Pointer {
        unsigned int viewport;
        ON_2dPoint at;

        auto operator==(const Pointer&) const -> bool = default;
    };

    std::optional<Pointer> pointer{};
    std::optional<ON_3dPoint> station{};
    std::uint32_t modifiers{};
    std::optional<std::uint32_t> hovered{};
    unsigned int hover_viewport{};
    std::optional<std::uint32_t> focused{};
    unsigned int focus_viewport{};
    std::optional<Press> pressed{};

    auto held(std::uint64_t hold = 0U) const noexcept -> std::optional<std::uint32_t> {
        return pressed && (hold == 0U || pressed->hold == 0U || pressed->hold == hold) ? std::optional{pressed->part} : std::nullopt;
    }

    auto operator==(const Interaction&) const -> bool = default;
};

struct Mark_state {
    bool selected{};
    bool locked{};
    bool hidden{};
    std::optional<ON_Color> tint{};

    auto operator==(const Mark_state&) const -> bool = default;
};

struct Change {
    Clock::time_point at{};
    rhino_style_state from{};
    rhino_style_state to{};
    unsigned int hover_viewport{};
};

struct List_snapshot {
    std::shared_ptr<const Rows> rows{};
    std::vector<Value> values{};
    std::vector<Change> changes{};
    std::vector<Mark_state> marked{};
    std::uint64_t revision{};
    std::uint64_t defined{};
    Clock::time_point settled{};
    std::flat_map<std::array<std::uint32_t, 2>, Clock::time_point> bursts{};
    std::optional<Clock::time_point> left{};
    Interaction interaction{};
};

struct Departure {
    std::list<Evaluation> evaluations;
    std::vector<std::uint32_t> parts;
    Clock::time_point until;
};

struct Drag_base {
    List_snapshot snapshot{};
    Evaluation evaluation{};
};

class List_readers {
    friend struct List;

    std::vector<unsigned int> retired_pipelines_{};
    std::size_t depth_{};
    bool adoption_queued_{};
};

struct List : values::Protected_region::Retire_node, List_snapshot {
    List(values::Registration<rhino_display_callbacks> callbacks, std::weak_ptr<Scene> owner, rhino_handle id, std::shared_ptr<const Rows> initial_rows) noexcept
        : List_snapshot{.rows = std::move(initial_rows)}, registration{std::move(callbacks)}, state{std::move(owner)}, handle{id} {}

    values::Registration<rhino_display_callbacks> registration;
    std::weak_ptr<Scene> state{};
    std::list<Evaluation> evaluations{};
    std::list<Evaluation> measurements{};
    std::list<Evaluation> nested_evaluations{};
    std::vector<Departure> departures{};
    std::shared_ptr<const Rows> pending{};
    std::weak_ptr<Active_edit> editing{};
    std::flat_map<std::uint64_t, std::weak_ptr<interaction::Authority>> captures{};
    std::uint64_t next_hold{};
    rhino_handle handle{};
    Clock::time_point sampled_at{};
    List_readers readers{};

    auto current(std::uint64_t definition) const noexcept -> bool { return defined == definition; }

    auto part_from(const Rows& captured, std::uint32_t part) const noexcept -> std::optional<std::uint32_t> {
        return captured.part_at(part).and_then([&](const rhino_part& row) { return rows.get() == &captured ? std::optional{part} : rows->part_index(row.id); });
    }

    auto snapshot() const& noexcept [[clang::lifetimebound]] -> const List_snapshot& { return *this; }

    auto read_depth() const noexcept -> std::size_t { return readers.depth_; }

    auto reading(Clock::time_point now) & [[clang::lifetimebound]] {
        ++readers.depth_;
        return boost::scope::make_scope_exit([this, now] noexcept { finish_read(now); });
    }

    auto read(Clock::time_point now, std::invocable auto operation) & {
        const values::Protected_region region;
        const auto held = reading(now);
        return std::invoke(std::move(operation));
    }

    auto evaluation(unsigned int serial, bool full = false) & [[clang::lifetimebound]] -> std::optional<Evaluation&>;

    auto discard_pipeline_evaluations(unsigned int serial) -> void;

private:
    auto finish_read(Clock::time_point now) noexcept -> void;
};

// --- [SCENES]

class Host : public values::Protected_region::Retire_node {
public:
    explicit Host(rhino_handle list) noexcept
        : list_{list} {}

    Host(Host&&) = delete("host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its list");
    virtual ~Host();

    auto list() const noexcept -> rhino_handle { return list_; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto attached(const CRhinoViewport& viewport) const -> bool { return shows(viewport); }

    virtual auto extends(const CRhinoViewport&) const -> bool { return false; }

    virtual auto excludes(const CRhinoViewport&) const -> bool { return false; }

    virtual auto participates(const CRhinoDisplayPipeline&) const -> bool { return true; }

    virtual auto outputs(const CRhinoDisplayPipeline&) const -> bool { return false; }

    virtual auto overlaid() const noexcept -> bool { return false; }

    virtual auto rebind(const rhino_uuid&, const rhino_uuid&) -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }

    virtual auto redefined(Clock::time_point) -> void {}

private:
    rhino_handle list_;
};

struct Shaders;

struct Animation_request {
    unsigned int parent;
    unsigned int frame;
    unsigned int hint;
};

struct Scene : std::enable_shared_from_this<Scene> {
    Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial);

    auto open() const noexcept -> bool;

    std::shared_ptr<Shaders> shaders{};
    std::shared_ptr<viewport::Displays> viewport;
    data::handles::Slot_map<std::shared_ptr<List>, rhino_handle, values::Rhino_error> lists;
    data::handles::Slot_map<std::shared_ptr<Host>, rhino_handle, values::Rhino_error> hosts;
    std::unique_ptr<CRhinoDisplayConduit> conduit{};
    std::flat_map<ON_Arrowhead::arrow_type, std::optional<double>> arrowhead_bases{};
    std::optional<Animation_request> animated{};
};

struct List_access {
    std::shared_ptr<Scene> state;
    std::shared_ptr<List> list;

    auto draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void;
};

}

namespace rhino::widgets {

struct State {
    static constexpr std::uint32_t pool_count{3U};

    State(const ON_UUID& product, const std::shared_ptr<viewport::Displays>& viewport, std::uint32_t first_pool);
    ~State();

    auto release(rhino_handle handle) const -> std::expected<void, values::Rhino_error>;

    std::shared_ptr<hosts::Widgets> widgets;
    std::shared_ptr<hosts::Grips> grips;
    std::shared_ptr<drawing::Scene> scene;
    std::shared_ptr<hosts::Overlays> overlays;
    std::unique_ptr<viewport::Pick_filters> filters;
};

}

namespace rhino::widgets::drawing {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Row, std::size_t Count, typename Kind>
consteval auto indexed(const std::array<Row, Count>& rows, Kind Row::* kind) -> bool {
    return Count == magic_enum::enum_count<Kind>() && std::ranges::all_of(std::views::indices(Count), [&](std::size_t index) { return std::cmp_equal(std::to_underlying(rows[index].*kind), index); });
}

template <auto Decode>
auto from_unsigned(std::integral auto value) -> std::expected<std::invoke_result_t<decltype(Decode), unsigned int>, values::Rhino_error> {
    return values::require(std::in_range<unsigned int>(value), values::Rhino_error::invalid).and_then([value] {
        const auto host = Decode(static_cast<unsigned int>(value));
        return values::require(std::cmp_equal(std::to_underlying(host), value), values::Rhino_error::invalid).transform([host] { return host; });
    });
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value> && (sizeof(Value) % sizeof(std::uint64_t) == 0U)
constexpr auto identical(const Value& left, const Value& right) noexcept -> bool {
    return std::bit_cast<std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>>(left) == std::bit_cast<std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>>(right);
}

constexpr auto equal(double left, double right) noexcept [[clang::nonallocating]] -> bool {
    return std::isfinite(left) && std::isfinite(right)
               ? std::fabs(std::midpoint(left, -right)) <= 0.5 * std::max(ON_ZERO_TOLERANCE, (std::fabs(left) * ON_SQRT_EPSILON) + (std::fabs(right) * ON_SQRT_EPSILON))
               : std::equal_to{}(left, right);
}

// --- [READERS]

inline Reader::Reader(const List_snapshot& list, Evaluation& evaluation, std::uint32_t part, Source source) noexcept
    : list_{evaluation.prepared && !list.left && evaluation.prepared->rows == list.rows ? *evaluation.prepared : list}, evaluation_{evaluation}, part_{part}, source_{source} {}

inline auto Reader::rows() const noexcept -> const Rows& { return *list().rows; }

inline auto Reader::row() const noexcept -> const rhino_part& { return rows().parts[part_]; }

inline auto Reader::pointer() const noexcept [[clang::nonallocating]] -> std::optional<ON_2dPoint> {
    const auto& held = list().interaction.pointer;
    return held && held->viewport == evaluation().viewport ? std::optional{held->at} : std::nullopt;
}

inline auto Reader::cache(std::uint32_t primitive) const noexcept -> Primitive_cache& {
    return source_ == Source::initial ? evaluation().ghosted[primitive - row().primitives.first] : evaluation().built[primitive];
}

inline auto Reader::value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double {
    const Value& stated = list().values[component];
    const std::span<const double> sampled = evaluation().components;
    return source_ == Source::initial ? stated.initial : sampled.empty() || evaluation().sampled_revision != list().revision ? stated.current : sampled[component];
}

// --- [ROWS]

constexpr auto holds(std::size_t size, rhino_range range) noexcept -> bool { return range.first <= size && range.count <= size - range.first; }

constexpr auto contains(rhino_range range, std::uint32_t index) noexcept [[clang::nonallocating]] -> bool { return index - range.first < range.count; }

constexpr auto indices_of(rhino_range range) noexcept { return std::views::iota(range.first, range.first + range.count); }

constexpr auto indices_of(const std::ranges::sized_range auto& rows) noexcept { return std::views::indices(static_cast<std::uint32_t>(std::ranges::size(rows))); }

template <std::ranges::contiguous_range Pool>
constexpr auto slice(Pool& pool [[clang::lifetimebound]], rhino_range range) noexcept [[clang::nonallocating]] {
    return std::span{pool}.subspan(range.first, range.count);
}

template <rhino_display_pool Pool, typename Element>
auto pool_of(const rhino_display_list& list [[clang::lifetimebound]]) noexcept -> std::expected<std::span<const Element>, values::Rhino_error> {
    const rhino_span& span = list.pools[Pool];
    return values::bounded_count<std::uint32_t>(span.count).and_then([&span](std::uint32_t count) { return values::elements_of(static_cast<const Element*>(span.data), count); });
}

inline auto places_of(Reader reader, rhino_range places) {
    const std::span<const rhino_scalar> scalars = slice(reader.rows().scalars, places);
    return std::views::indices(places.count / coordinates) | std::views::transform([reader, scalars](std::uint32_t index) {
        const std::uint32_t first = index * coordinates;
        return place_of(reader, rhino_place{.x = scalars[first], .y = scalars[first + 1U], .z = scalars[first + 2U]});
    });
}

inline auto inset_clip(const Rows& rows [[clang::lifetimebound]], const rhino_inset& inset) -> std::optional<const ON_Curve&> {
    return inset.clip == 0U ? std::nullopt : as<ON_Curve>(rows.geometries[inset.clip - 1U]);
}

inline auto drag_of(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::optional<const rhino_drag&> {
    return rows.part_at(part).and_then([&rows](const rhino_part& row) { return values::borrowed(row.input.kind == rhino_input_kind_hold ? &rows.drags[row.input.drag] : nullptr); });
}

template <typename Element>
auto drag_slice(const Rows& rows, std::optional<std::uint32_t> part, const std::vector<Element>& pool [[clang::lifetimebound]], rhino_range rhino_drag::* range) -> std::span<const Element> {
    return slice(pool, drag_of(rows, part).transform(range).value_or(rhino_range{}));
}

inline auto drag_motions(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::span<const rhino_motion> {
    return drag_slice(rows, part, rows.motions, &rhino_drag::motions);
}

inline auto scale_of(const rhino_component& component) -> Scale {
    return {.range = std::bit_cast<ON_Interval>(component.range), .curve = component.curve, .mirrored = magic_enum::enum_flags_test(component.flags, rhino_component_flags_mirrored)};
}

inline auto is_locked(const Rows& rows, std::uint32_t component) noexcept -> bool { return magic_enum::enum_flags_test(rows.components[component].flags, rhino_component_flags_locked); }

inline auto menu_backdrop(const rhino_part& part) noexcept -> bool {
    return part.input.kind == rhino_input_kind_passive && part.click.count != 0U && magic_enum::enum_flags_test(part.flags, rhino_part_flags_menu);
}

inline auto outputs(const Rows& rows, const rhino_part& part) noexcept -> bool {
    return magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_output) && magic_enum::enum_flags_test(part.flags, rhino_part_flags_output);
}

template <typename Shape>
constexpr auto as(const Primitive& primitive [[clang::lifetimebound]]) -> std::optional<const Shape&> {
    return primitive.shape.visit(
        values::Overloaded{[](const Shape& shape [[clang::lifetimebound]]) static { return std::optional<const Shape&>{shape}; }, [](const auto&) static { return std::optional<const Shape&>{}; }});
}

template <typename... Shapes>
inline constexpr auto is_shape = [](const Primitive& primitive) static { return primitive.shape.visit([](const auto& shape) static { return values::One_of<decltype(shape), Shapes...>; }); };

inline auto in_group(const Rows& rows, std::uint32_t group, std::optional<std::uint32_t> part) noexcept [[clang::nonallocating]] -> bool {
    const auto row = rows.part_at(part);
    return row && row->group == group;
}

inline auto axes_of(const ON_Plane& plane) { return std::array{plane.xaxis, plane.yaxis, plane.zaxis}; }

inline auto frame_of(const rhino_plane& plane) -> ON_Plane {
    return ON_Plane{std::bit_cast<ON_3dPoint>(plane.origin), std::bit_cast<ON_3dVector>(plane.xaxis), std::bit_cast<ON_3dVector>(plane.yaxis)};
}

constexpr auto rides(const rhino_motion& motion) noexcept -> bool { return motion.kind == rhino_motion_kind_along || motion.kind == rhino_motion_kind_outward; }

inline auto rail_of(const Rows& rows [[clang::lifetimebound]], const rhino_motion& motion) -> std::optional<const rhino_rail&> {
    return values::borrowed(rides(motion) ? &rows.rails[motion.rail] : nullptr);
}

constexpr auto moves_plane(const rhino_motion& motion) noexcept -> bool { return !rides(motion) && motion.components.count >= plane_components; }

constexpr auto turns_about_origin(const rhino_motion& motion) noexcept -> bool {
    return moves_plane(motion) && motion.kind == rhino_motion_kind_rotate && magic_enum::enum_flags_test(motion.flags, rhino_motion_flags_about_origin);
}

auto plane_at(std::invocable<std::size_t> auto component) -> ON_Plane {
    const auto at = [&component](std::size_t first) { return ON_3dVector{component(first), component(first + 1U), component(first + 2U)}; };
    return ON_Plane{ON_3dPoint{at(0U)}, at(coordinates), at(2U * coordinates)};
}

constexpr auto refused_in(rhino_display_pool pool, std::uint32_t row = 0U) noexcept {
    return [pool, row](values::Rhino_error error) noexcept { return Refusal{.error = error, .pool = pool, .row = row}; };
}

auto measure_programs(Rows& rows) -> std::expected<Programs, Refusal>;

auto same_program(const Rows& before, rhino_range left, const Rows& after, rhino_range right) -> bool;

auto validate_list_rows(
    const data::handles::Slot_map<std::shared_ptr<viewport::Drawing>, rhino_handle, values::Rhino_error>& drawings, const rhino_display_list& list, std::optional<const Rows&> prior)
    -> std::expected<Rows, Refusal>;

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal>;

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool;

auto same(const Rows& rows, const rhino_rail& from, const rhino_rail& to) -> bool;

// --- [SCALARS]

template <std::invocable<const rhino_scalar&> Visit>
struct Scalar_walk {
    Scalar_walk(const Rows& rows [[clang::lifetimebound]], Visit visit)
        : rows_{rows}, visit_{std::move(visit)} {}

    template <typename... Nodes>
        requires(sizeof...(Nodes) > 1U)
    auto operator()(const Nodes&... nodes) const -> void {
        ((*this)(nodes), ...);
    }

    auto operator()(const std::ranges::input_range auto& nodes) const -> void { std::ranges::for_each(nodes, std::cref(*this)); }

    auto operator()(const rhino_scalar& scalar) const -> void { visit_(scalar); }

    auto operator()(const rhino_range& scalars) const -> void { (*this)(slice(rows_.get().scalars, scalars)); }

    auto operator()(const values::One_of<rhino_place, rhino_join, rhino_part, rhino_readout_run, rhino_state_style, rhino_sector, rhino_burst, rhino_image, rhino_rail_map> auto& row) const -> void {
        fields_of<rhino_place, rhino_paint>(row);
    }

    auto operator()(const values::One_of<rhino_graduation, rhino_stop, rhino_path, rhino_field> auto& row) const -> void { fields_of<rhino_range>(row); }

    auto operator()(const rhino_rail& rail) const -> void { (*this)(rail.from, rail.to, rail.places, slice(rows_.get().rail_maps, rail.mappings)); }

    auto operator()(const rhino_motion& motion) const -> void { (*this)(motion.origin, motion.spans, rail_of(rows_.get(), motion)); }

    auto operator()(const rhino_paint& paint) const -> void { (*this)(paint.at, paint.color_components, slice(rows_.get().stops, paint.stops)); }

    auto operator()(const rhino_gradient& gradient) const -> void { (*this)(gradient.from, gradient.to, gradient.repeat, slice(rows_.get().stops, gradient.stops)); }

    auto operator()(const rhino_style& style) const -> void { (*this)(style.preview, style.states); }

    auto operator()(const rhino_ruler& ruler) const -> void { (*this)(ruler.drawn_from, ruler.drawn_to, rows_.get().rails[ruler.rail], slice(rows_.get().graduations, ruler.graduations)); }

    auto operator()(const rhino_label& label) const -> void { (*this)(label.at, label.along, slice(rows_.get().rails, label.rail), slice(rows_.get().readout_runs, label.readout)); }

    auto operator()(const rhino_inset& inset) const -> void { (*this)(inset.center, inset.anchor, inset.zoom, inset.radius, inset.edge, inset.minimum, inset.section, inset.camera_axes); }

    auto operator()(const values::One_of<rhino_geometry_primitive, rhino_shape, rhino_uuid, Aperture_marker> auto&) const -> void {}

    auto operator()(const Primitive& primitive) const -> void {
        (*this)(slice(rows_.get().gradients, primitive.fill));
        primitive.shape.visit(std::cref(*this));
    }

private:
    template <typename... Nested>
    auto fields_of(const auto& row) const -> void {
        const auto& [... fields, last] = row;
        const values::Overloaded descend{[this](const values::One_of<rhino_scalar, Nested...> auto& field) { (*this)(field); }, [](const auto&) static {}};
        (descend(fields), ..., descend(last));
    }

    std::reference_wrapper<const Rows> rows_;
    Visit visit_;
};

template <typename Visit>
Scalar_walk(const Rows&, Visit) -> Scalar_walk<Visit>;

inline auto digest_of(const Reader& reader, const auto& node) -> std::uint64_t {
    std::uint64_t digest = 0U;
    Scalar_walk{reader.rows(), [&](const rhino_scalar& scalar) { digest = mixed(digest, std::bit_cast<std::uint64_t>(evaluate(reader, scalar))); }}(node);
    return digest;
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

inline auto style_of(const Reader& reader [[clang::lifetimebound]], std::uint32_t style) noexcept -> const rhino_style& {
    const Rows& rows = reader.rows();
    return rows.styles[reader.evaluation().dark == magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_dark) ? style : style + rows.alternate];
}

inline auto spans_of(const Rows& rows [[clang::lifetimebound]], const rhino_style& style) noexcept -> const Style_spans& {
    return rows.style_spans[static_cast<std::size_t>(&style - rows.styles.data())];
}

inline auto lettering_of(const Reader& reader [[clang::lifetimebound]]) -> const Lettering& { return reader.evaluation().refreshed->lettering; }

// --- [LISTS]

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now, std::optional<rhino_refused_row&> detail)
    -> std::expected<rhino_handle, values::Rhino_error>;

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now, std::optional<rhino_refused_row&> detail) -> std::expected<void, values::Rhino_error>;

auto define(List& list, Rows rows, Clock::time_point now) -> void;

auto settle(List& list, Clock::time_point now) -> void;

auto transition_of(const rhino_transition& transition) -> std::expected<rhino_transition, values::Rhino_error>;

auto set_list_values(
    const Scene& state, rhino_handle handle, std::uint32_t first, std::span<const double> given, rhino_transition transition, Clock::time_point now, std::optional<const rhino_value_samples&> sampled)
    -> std::expected<void, values::Rhino_error>;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto hold(List& list) noexcept -> void;

auto hold(List& list, std::span<const std::uint32_t> components) noexcept -> void;

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base;

auto restore(List& list) noexcept -> void;

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void;

auto presentation(const List& list, const CRhinoViewport& view) -> rhino_display_presentation;

auto set_apertures(Scene& state,
    rhino_handle handle,
    std::uint64_t definition,
    CRhinoDisplayPipeline& pipeline,
    rhino_pipeline_stage_flags stage,
    std::span<const rhino_display_aperture> apertures,
    std::span<const rhino_display_aperture_vertex> vertices,
    Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto read_list_bounds(const Scene& state, rhino_handle handle, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error>;

auto read_view_bounds(Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid id, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error>;

auto read_view_presentation(const Scene& state, rhino_handle handle, std::uint32_t document, rhino_uuid id) -> std::expected<rhino_display_presentation, values::Rhino_error>;

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto redraw(const List& list) -> void;

inline auto selected(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter([selection](const Reader& reader) { return is_selected(reader, selection) && !is_disabled(reader.list(), reader.part()); });
}

// --- [SCENES]

inline auto hosts_of(const Scene& state [[clang::lifetimebound]], rhino_handle list) {
    return state.hosts.entries() | std::views::filter([list](const auto entry) noexcept { return entry.second->list() == list; });
}

inline auto hosted(const Scene& state, rhino_handle list, const CRhinoViewport& viewport, auto (Host::*query)(const CRhinoViewport&) const->bool) -> bool {
    const bool exclusive = std::ranges::any_of(state.hosts.entries() | std::views::values, [&viewport](const auto& host) { return host->excludes(viewport); });
    return std::ranges::any_of(hosts_of(state, list) | std::views::values, [&](const auto& held) {
        const Host& host = *held;
        return (!exclusive || host.excludes(viewport)) && std::invoke(query, host, viewport);
    });
}

auto redraw(const Host& host) -> void;

auto redraw_hint(const Scene& state, const List& list, const CRhinoViewport& view) -> std::optional<unsigned int>;

auto add_host(Scene& state, std::invocable<rhino_handle> auto make) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto attach = [&](rhino_handle handle) {
        return std::invoke_r<std::expected<std::shared_ptr<Host>, values::Rhino_error>>(std::move(make), handle).and_then([&state](std::shared_ptr<Host> host) {
            const auto list = host->list();
            const bool attached = state.open() && (list == rhino_handle{} || state.lists.find(list));
            return values::require(attached, values::Rhino_error::missing)
                .transform_error([&host](values::Rhino_error error) noexcept {
                    values::Protected_region::end(std::move(host));
                    return error;
                })
                .transform([&host] { return std::move(host); });
        });
    };
    return state.hosts.add(attach).and_then([&state](rhino_handle handle) {
        const auto host = *state.hosts.copy(handle);
        values::contain([&] {
            const values::Protected_region region;
            redraw(*host);
        });
        return values::require(state.open() && state.hosts.find(handle), values::Rhino_error::missing).transform([handle] { return handle; });
    });
}

auto lock_scene(const std::weak_ptr<Scene>& display) -> std::shared_ptr<Scene>;

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access>;

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error>;

}
