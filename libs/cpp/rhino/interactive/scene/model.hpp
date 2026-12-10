#pragma once

#include <ankerl/unordered_dense.h>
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
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/handles.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/viewport/state.hpp"

namespace rasm::rhino::scene {

// --- [CONSTANTS] ------------------------------------------------------------------------

inline constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(rasm_rhino_place) / sizeof(rasm_rhino_scalar));

inline constexpr std::uint32_t plane_components = 9U;

// --- [MODELS] ---------------------------------------------------------------------------

// --- [PRIMITIVES]

using Primitive_shape =
    std::variant<rasm_rhino_geometry_primitive, rasm_rhino_place, rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape, rasm_rhino_label, rasm_rhino_image, rasm_rhino_uuid>;

struct Primitive {
    rasm_rhino_range fill{};
    Primitive_shape shape;
};

struct Program_slot {
    std::uint32_t slot{};
    bool relative{};
};

// --- [ROWS]

using Geometry = std::variant<std::shared_ptr<const ON_Curve>,
                              std::shared_ptr<const ON_Hatch>,
                              std::shared_ptr<const ON_PointCloud>,
                              std::shared_ptr<const ON_Mesh>,
                              std::shared_ptr<const ON_Brep>,
                              std::shared_ptr<const ON_Surface>,
                              std::shared_ptr<const ON_SubD>,
                              std::shared_ptr<const ON_Annotation>,
                              std::shared_ptr<const ON_TextDot>,
                              std::shared_ptr<const ON_Light>,
                              std::shared_ptr<const ON_NurbsCage>,
                              std::shared_ptr<const ON_Viewport>>;

struct Part_facts {
    std::vector<std::uint32_t> reads;
    std::vector<std::uint32_t> writes;
    std::optional<ON_Viewport> projection;
    bool in_cell{};
    bool locked{};
    bool responsive{};
};

struct Rows {
    std::vector<rasm_rhino_component> components;
    std::vector<double> values;
    std::vector<rasm_rhino_operation> operations;
    std::vector<rasm_rhino_scalar> scalars;
    std::vector<rasm_rhino_piece> pieces;
    std::vector<rasm_rhino_format> formats;
    std::vector<rasm_rhino_graduation> graduations;
    std::vector<rasm_rhino_stop> stops;
    std::vector<rasm_rhino_gradient> gradients;
    std::vector<rasm_rhino_style> styles;
    std::vector<rasm_rhino_readout_run> readout_runs;
    std::vector<rasm_rhino_rail> rails;
    std::vector<rasm_rhino_motion> motions;
    std::vector<rasm_rhino_join> joins;
    std::vector<rasm_rhino_drag> drags;
    std::vector<Primitive> primitives;
    std::vector<rasm_rhino_part> parts;
    std::vector<rasm_rhino_cell> cells;
    std::vector<rasm_rhino_panel> panels;
    std::vector<rasm_rhino_key_edit> keys;
    std::vector<rasm_rhino_range> texts;
    std::vector<ON_UUID> objects;
    std::vector<std::reference_wrapper<const ON_Font>> fonts;
    std::vector<Geometry> geometries;
    std::flat_map<std::uint64_t, ON_wString> strings;
    std::vector<std::uint32_t> owners;
    std::flat_map<std::uint64_t, Program_slot> programs{};
    std::vector<std::uint32_t> order;
    std::vector<Part_facts> facts;
    std::size_t stack{};
    double longest_transition{};
    double scale{};
    rasm_rhino_range singular{};
    rasm_rhino_range plural{};
    rasm_rhino_range frame{};
    rasm_rhino_presence_flags presence{};
    std::uint32_t alternate{};
};

// --- [VALUES]

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed{};
    rasm_rhino_transition transition{};
};

struct Press {
    std::uint32_t part;
    bool faulted;

    friend auto operator==(const Press&, const Press&) -> bool = default;
};

struct Interaction {
    std::optional<std::uint32_t> hovered{};
    std::optional<Press> pressed{};
    std::optional<std::uint32_t> focused{};
    std::uint32_t modifiers{};

    auto held() const noexcept -> std::optional<std::uint32_t> {
        return pressed.transform([](const Press& press) { return press.part; });
    }

    friend auto operator==(const Interaction&, const Interaction&) -> bool = default;
};

struct Mark_state {
    bool selected{};
    bool locked{};

    friend auto operator==(const Mark_state&, const Mark_state&) -> bool = default;
};

struct Change {
    Clock::time_point at{};
    rasm_rhino_style_state from{};
    rasm_rhino_style_state to{};
};

struct List_snapshot {
    std::shared_ptr<const Rows> rows{};
    std::vector<Value> values{};
    std::vector<Change> changes{};
    std::vector<Mark_state> marked{};
    std::uint64_t revision{};
    std::uint64_t defined{};
    Interaction interaction{};
};

struct Drag_base {
    List_snapshot snapshot{};
    Evaluation evaluation{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Host : public Protected_region::Retire_node {
public:
    explicit Host(rasm_rhino_handle list) noexcept
        : list_{list} {}

    Host(Host&&) = delete("host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its list");
    virtual ~Host();

    auto list() const noexcept -> rasm_rhino_handle { return list_; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto extends(const CRhinoViewport&) const -> bool { return false; }

    virtual auto redefined() -> void {}

private:
    rasm_rhino_handle list_;
};

struct State;

struct List : Protected_region::Retire_node, List_snapshot {
    List(Registration<rasm_rhino_display_callbacks> callbacks, std::weak_ptr<State> owner, rasm_rhino_handle id, std::shared_ptr<const Rows> initial_rows) noexcept
        : List_snapshot{.rows = std::move(initial_rows)}, registration{std::move(callbacks)}, state{std::move(owner)}, handle{id} {}

    Registration<rasm_rhino_display_callbacks> registration;
    std::weak_ptr<State> state{};
    std::vector<Evaluation> evaluations{};
    std::flat_map<std::uint64_t, viewport::Svg> images{};
    std::shared_ptr<const Rows> pending{};
    rasm_rhino_handle handle{};

    auto evaluation(unsigned int viewport) [[clang::lifetimebound]] -> std::optional<Evaluation&> {
        const auto found = std::ranges::find(evaluations, viewport, &Evaluation::viewport);
        return found == evaluations.end() ? std::nullopt : std::optional<Evaluation&>{*found};
    }
};

struct Cell_node {
    std::uint32_t candidate;
    std::uint32_t next;
};

static_assert(sizeof(Cell_node) == 8U);

struct Declutter_scratch {
    std::vector<std::reference_wrapper<List>> listed{};
    std::vector<std::reference_wrapper<Candidate>> board{};
    std::vector<std::uint32_t> order{};
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> heads{};
    std::vector<Cell_node> nodes{};
    std::vector<std::uint32_t> oversized{};
    std::vector<std::uint32_t> checked_epoch{};
    std::uint32_t epoch{};
};

struct State : std::enable_shared_from_this<State> {
    State(std::shared_ptr<viewport::State> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial) noexcept
        : viewport{std::move(viewport_state)}, lists{list_serial}, hosts{host_serial} {}

    std::shared_ptr<viewport::State> viewport;
    Pool<std::shared_ptr<List>> lists;
    Pool<std::shared_ptr<Host>> hosts;
    std::unique_ptr<CRhinoDisplayConduit> extents{};
    std::flat_map<ON_Arrowhead::arrow_type, std::optional<double>> arrowhead_bases{};
    Declutter_scratch declutter_scratch{};
};

struct List_access {
    std::shared_ptr<State> state;
    std::shared_ptr<List> list;
};

using Host_query = auto (Host::*)(const CRhinoViewport&) const -> bool;

// --- [OPERATIONS] -----------------------------------------------------------------------

inline auto Reader::rows() const noexcept -> const Rows& { return *list().rows; }

inline auto Reader::row() const noexcept -> const rasm_rhino_part& { return rows().parts[part_]; }

// --- [NUMBERS]

template <typename Value>
    requires std::is_trivially_copyable_v<Value> && (sizeof(Value) % sizeof(std::uint64_t) == 0U)
constexpr auto identical(const Value& left, const Value& right) noexcept -> bool {
    using Words = std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>;
    return std::bit_cast<Words>(left) == std::bit_cast<Words>(right);
}

constexpr auto equal(double left, double right) noexcept [[clang::nonallocating]] -> bool {
    const double gap = std::fabs(left - right);
    return gap <= ON_ZERO_TOLERANCE || gap <= (std::fabs(left) + std::fabs(right)) * ON_RELATIVE_TOLERANCE;
}

inline auto fraction_of(ON_Interval range, bool logarithmic, double value) -> double {
    const auto scaled = [logarithmic](double held) { return logarithmic ? std::log(held) : held; };
    return ON_Interval{scaled(range[0]), scaled(range[1])}.NormalizedParameterAt(scaled(value));
}

inline auto value_at(ON_Interval range, bool logarithmic, double fraction) -> std::optional<double> {
    const auto scaled = [logarithmic](double value) { return logarithmic ? std::log(value) : value; };
    const ON_Interval reach{scaled(range[0]), scaled(range[1])};
    return std::isnormal(reach.Length()) ? std::optional{logarithmic ? std::exp(reach.ParameterAt(fraction)) : reach.ParameterAt(fraction)} : std::nullopt;
}

inline auto fraction_of(const rasm_rhino_component& component, double value) -> double {
    return fraction_of(std::bit_cast<ON_Interval>(component.range), magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic), value);
}

inline auto value_at(const rasm_rhino_component& component, double fraction) -> std::optional<double> {
    return value_at(std::bit_cast<ON_Interval>(component.range), magic_enum::enum_flags_test(component.flags, rasm_rhino_component_flags_logarithmic), fraction);
}

// --- [ROWS]

constexpr auto holds(std::size_t size, rasm_rhino_range range) noexcept -> bool { return range.first <= size && range.count <= size - range.first; }

constexpr auto contains(rasm_rhino_range range, std::uint32_t index) noexcept [[clang::nonallocating]] -> bool { return index - range.first < range.count; }

constexpr auto indices_of(rasm_rhino_range range) noexcept { return std::views::iota(range.first, range.first + range.count); }

constexpr auto indices_of(const std::ranges::sized_range auto& rows) noexcept { return std::views::indices(static_cast<std::uint32_t>(std::ranges::size(rows))); }

template <std::ranges::contiguous_range Pool>
constexpr auto slice(Pool& pool [[clang::lifetimebound]], rasm_rhino_range range) noexcept [[clang::nonallocating]] {
    return std::span{pool}.subspan(range.first, range.count);
}

inline auto drag_of(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::optional<const rasm_rhino_drag&> {
    return part.and_then([&rows](std::uint32_t index) {
        const rasm_rhino_input& input = rows.parts[index].input;
        return input.kind == rasm_rhino_input_kind_hold ? std::optional<const rasm_rhino_drag&>{rows.drags[input.drag]} : std::nullopt;
    });
}

template <typename Element>
auto drag_slice(const Rows& rows, std::optional<std::uint32_t> part, const std::vector<Element>& pool [[clang::lifetimebound]], rasm_rhino_range rasm_rhino_drag::* range) -> std::span<const Element> {
    return drag_of(rows, part).transform([&pool, range](const rasm_rhino_drag& drag) { return slice(pool, drag.*range); }).value_or(std::span<const Element>{});
}

inline auto values_of(const List_snapshot& list, double Value::* field) -> std::vector<double> { return list.values | std::views::transform(field) | std::ranges::to<std::vector>(); }

inline auto is_locked(const Rows& rows, std::uint32_t component) noexcept -> bool { return magic_enum::enum_flags_test(rows.components[component].flags, rasm_rhino_component_flags_locked); }

constexpr auto program_key(rasm_rhino_range program) noexcept -> std::uint64_t { return (std::uint64_t{program.first} << 32U) | std::uint64_t{program.count}; }

template <typename Shape>
constexpr auto as(const Primitive& primitive) noexcept -> std::optional<const Shape&> {
    return primitive.shape.visit(Overloaded{
        [](const Shape& found) noexcept -> std::optional<const Shape&> { return found; },
        [](const auto&) noexcept -> std::optional<const Shape&> { return std::nullopt; },
    });
}

inline auto written_by(const List_snapshot& list [[clang::lifetimebound]]) -> std::span<const std::uint32_t> {
    const std::optional<std::uint32_t> held = list.interaction.held();
    return held ? std::span<const std::uint32_t>{list.rows->facts[*held].writes} : std::span<const std::uint32_t>{};
}

inline auto frame_of(const rasm_rhino_plane& plane) -> ON_Plane {
    return ON_Plane{std::bit_cast<ON_3dPoint>(plane.origin), std::bit_cast<ON_3dVector>(plane.xaxis), std::bit_cast<ON_3dVector>(plane.yaxis)};
}

constexpr auto moves_plane(const rasm_rhino_motion& motion) noexcept -> bool { return motion.kind != rasm_rhino_motion_kind_along && motion.components.count >= plane_components; }

auto plane_at(std::invocable<std::size_t> auto component) -> ON_Plane {
    const auto at = [&component](std::size_t first) { return ON_3dVector{component(first), component(first + 1U), component(first + 2U)}; };
    return ON_Plane{ON_3dPoint{at(0U)}, at(3U), at(6U)};
}

template <std::derived_from<ON_Geometry> Derived>
auto cast(const Geometry& geometry [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Derived>, Refusal> {
    return geometry.visit(Overloaded{
        [](const std::shared_ptr<const Derived>& held) { return std::expected<std::reference_wrapper<const Derived>, Refusal>{*held}; },
        [](const auto&) -> std::expected<std::reference_wrapper<const Derived>, Refusal> { return std::unexpected{Refusal::mismatched}; },
    });
}

// --- [TEXT]

constexpr auto key_of(rasm_rhino_range range) noexcept -> std::uint64_t { return range.count == 0U ? std::uint64_t{0} : (std::uint64_t{range.first} << 32U) | range.count; }

inline auto text_of(const Rows& rows [[clang::lifetimebound]], rasm_rhino_range range) -> const ON_wString& {
    const auto found = rows.strings.find(key_of(range));
    if (found == rows.strings.end()) {
        __builtin_verbose_trap("rasm-rhino", "text range missing from the interned strings");
    }
    return found->second;
}

inline auto style_of(const Reader& reader, std::uint32_t style) noexcept -> const rasm_rhino_style& {
    const Rows& rows = reader.rows();
    return rows.styles[reader.evaluation().dark == magic_enum::enum_flags_test(rows.presence, rasm_rhino_presence_flags_dark) || rows.alternate == 0U ? style : style + rows.alternate];
}

// --- [HOSTS]

inline auto hosts_of(const State& state [[clang::lifetimebound]], rasm_rhino_handle list) {
    return state.hosts.entries() | std::views::filter([list](const auto entry) noexcept { return entry.value.get()->list() == list; });
}

inline auto hosted(const State& state, rasm_rhino_handle list, const CRhinoViewport& viewport, Host_query query) -> bool {
    return std::ranges::any_of(hosts_of(state, list), [&viewport, query](const auto host) { return std::invoke(query, *host.value.get(), viewport); });
}

auto redraw(const Host& host) -> void;

template <std::invocable<rasm_rhino_handle> Make>
auto add_host(State& state, Make make) -> std::expected<rasm_rhino_handle, Refusal> {
    return state.hosts.add([&make](rasm_rhino_handle handle) {
        return std::expected<std::unique_ptr<Host>, Refusal>{std::invoke(std::move(make), handle)}.transform([](std::unique_ptr<Host>&& host) {
            redraw(*host);
            return std::move(host);
        });
    });
}

// --- [LISTS]

auto validate_list_rows(const Pool<viewport::Image>& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal>;

auto decode(const Pool<viewport::Image>& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto define(List& list, Rows rows) -> void;

auto transition_of(const rasm_rhino_transition& transition) -> std::expected<rasm_rhino_transition, Refusal>;

auto same(const Rows& rows, const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool;

auto access_of(const std::weak_ptr<State>& display, rasm_rhino_handle list) -> std::optional<List_access>;

auto define(List& list, std::shared_ptr<const Rows> rows) -> void;

auto release(State& state, rasm_rhino_handle handle) -> std::expected<void, Refusal>;

auto add_list(State& state, const rasm_rhino_display_list& spec, rasm_rhino_display_callbacks callbacks) -> std::expected<rasm_rhino_handle, Refusal>;

auto define_list(State& state, rasm_rhino_handle handle, const rasm_rhino_display_list& spec) -> std::expected<void, Refusal>;

auto add_conduit(State& state, rasm_rhino_handle list, const rasm_rhino_conduit& spec) -> std::expected<rasm_rhino_handle, Refusal>;

auto set_list_values(State& state, rasm_rhino_handle handle, std::uint32_t first, std::span<const double> given, rasm_rhino_transition transition, Clock::time_point now)
    -> std::expected<void, Refusal>;

auto read_list_bounds(State& state, rasm_rhino_handle handle, Clock::time_point now) -> std::expected<rasm_rhino_bounding_box, Refusal>;

auto draw_list(State& state, rasm_rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, Refusal>;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rasm_rhino_transition& transition, Clock::time_point now) -> std::expected<void, Refusal>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto hold(List& list) noexcept -> void;

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base;

auto restore(List& list) noexcept -> void;

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void;

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, Refusal>;

auto redraw(const List& list) -> void;

auto extents_of(State& state) -> std::unique_ptr<CRhinoDisplayConduit>;

}
