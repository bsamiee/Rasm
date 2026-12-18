#pragma once

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <mdspan>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/geometry.hpp"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive::hosts {

struct Widgets;
struct Grips;
struct Overlays;

}

namespace rhino::interactive::picks {

struct Pick_filters;

}

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Operand : std::uint8_t { leaf, component, placed, part, binary };

enum class Program : std::uint8_t { unread, relative, shared };

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(rhino_place) / sizeof(rhino_scalar));

inline constexpr std::uint32_t plane_components = 3U * coordinates;

inline constexpr std::uint32_t pair = 2U;

// --- [MODELS] --------------------------------------------------------------------------

// --- [PRIMITIVES]

struct Primitive {
    double hatch_pitch{};
    double hatch_angle{};
    rhino_range fill{};
    std::variant<rhino_geometry_primitive, rhino_place, rhino_sector, rhino_path, rhino_ruler, rhino_shape, rhino_label, rhino_image, rhino_uuid, rhino_field, rhino_burst, rhino_inset> shape;
    std::shared_ptr<const void> resource{};
};

// --- [ROWS]

struct Part_facts {
    std::vector<std::uint32_t> reads;
    std::vector<std::uint32_t> writes;
    std::vector<std::uint32_t> members{};
    std::vector<std::uint32_t> points{};
    std::vector<std::uint32_t> strokes{};
    std::vector<std::uint32_t> repeated{};
    std::uint64_t drawn{};
    bool locked{};
    bool responsive{};
    bool field{};

    auto strokes_on(std::uint32_t copy) const -> std::span<const std::uint32_t> { return copy == 0U ? strokes : repeated; }

    auto primitives_on(std::uint32_t copy) const { return std::views::concat(std::span<const std::uint32_t>{points}, strokes_on(copy)); }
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
    std::vector<Font> fonts;
    std::vector<Geometry> geometries;
    std::flat_map<std::array<std::uint32_t, 3U>, std::shared_ptr<viewport::Drawing>> drawings{};
    ankerl::unordered_dense::map<std::uint64_t, ON_wString> strings;
    std::vector<std::uint32_t> owners;
    std::vector<Program> programs{};
    std::vector<std::uint32_t> rulers{};
    std::vector<std::uint32_t> ranked{};
    std::vector<std::uint32_t> nearby{};
    std::vector<std::uint32_t> sighted{};
    std::vector<std::array<std::uint32_t, 2>> places{};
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

    static constexpr auto drawing_key(rhino_handle handle) noexcept { return std::array{handle.pool, handle.generation, handle.index}; }

    auto drawing(rhino_handle handle) const noexcept -> std::optional<viewport::Drawing&> {
        const auto found = drawings.find(drawing_key(handle));
        return found == drawings.end() ? std::nullopt : std::optional<viewport::Drawing&>{*found->second};
    }
};

// --- [VALUES]

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed{};
    rhino_transition transition{};
    double duration{};
};

struct Active_edit {
    std::flat_set<std::uint32_t> parts;
    std::flat_multiset<std::uint32_t> components;
};

struct Press {
    std::uint32_t part;
    bool faulted;

    auto operator==(const Press&) const -> bool = default;
};

struct Interaction {
    std::optional<ON_2dPoint> pointer{};
    std::optional<ON_3dPoint> station{};
    std::uint32_t modifiers{};
    std::optional<std::uint32_t> hovered{};
    unsigned int hover_viewport{};
    std::optional<std::uint32_t> focused{};
    std::optional<Press> pressed{};

    auto held() const noexcept -> std::optional<std::uint32_t> {
        return pressed.transform([](const Press& press) { return press.part; });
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
};

struct List_snapshot {
    std::shared_ptr<const Rows> rows{};
    std::vector<Value> values{};
    std::vector<Change> changes{};
    std::vector<Mark_state> marked{};
    std::uint64_t revision{};
    std::uint64_t defined{};
    Clock::time_point settled{};
    std::flat_map<std::uint32_t, Clock::time_point> bursts{};
    std::optional<Clock::time_point> left{};
    Interaction interaction{};
};

struct Departure {
    List_snapshot snapshot;
    std::deque<Evaluation> evaluations;
    std::vector<std::uint32_t> parts;
    Clock::time_point until;
};

struct Drag_base {
    List_snapshot snapshot{};
    Evaluation evaluation{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Host : public values::Protected_region::Retire_node {
public:
    explicit Host(rhino_handle list) noexcept
        : list_{list} {}

    Host(Host&&) = delete("host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its list");
    virtual ~Host();

    auto list() const noexcept -> rhino_handle { return list_; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto extends(const CRhinoViewport&) const -> bool { return false; }

    virtual auto excludes(const CRhinoViewport&) const -> bool { return false; }

    virtual auto outputs(const CRhinoDisplayPipeline&) const -> bool { return false; }

    virtual auto overlaid() const noexcept -> bool { return false; }

    virtual auto rebind(const CRhinoViewport&, const CRhinoViewport&) -> std::expected<void, values::Rhino_error> { return std::unexpected{values::Rhino_error::mismatched}; }

    virtual auto redefined(Clock::time_point) -> void {}

private:
    rhino_handle list_;
};

struct Scene;

struct List : values::Protected_region::Retire_node, List_snapshot {
    List(values::Registration<rhino_display_callbacks> callbacks, std::weak_ptr<Scene> owner, rhino_handle id, std::shared_ptr<const Rows> initial_rows) noexcept
        : List_snapshot{.rows = std::move(initial_rows)}, registration{std::move(callbacks)}, state{std::move(owner)}, handle{id} {}

    values::Registration<rhino_display_callbacks> registration;
    std::weak_ptr<Scene> state{};
    std::deque<Evaluation> evaluations{};
    std::vector<Departure> departures{};
    std::shared_ptr<const Rows> pending{};
    std::weak_ptr<Active_edit> editing{};
    rhino_handle handle{};

    auto current(std::uint64_t definition) const noexcept -> bool { return !pending && defined == definition; }

    auto evaluation(unsigned int viewport) [[clang::lifetimebound]] -> std::optional<Evaluation&> {
        const auto found = std::ranges::find_if(evaluations, [viewport](const Evaluation& held) { return held.viewport == viewport && !held.complete; });
        return found == evaluations.end() ? std::nullopt : std::optional<Evaluation&>{*found};
    }
};

struct Shaders;

struct Animation_request {
    unsigned int parent;
    unsigned int frame;
    unsigned int hint;
};

struct Scene : std::enable_shared_from_this<Scene> {
    std::shared_ptr<Shaders> shaders{};
    Scene(std::shared_ptr<viewport::Displays> viewport_state, std::uint32_t list_serial, std::uint32_t host_serial) noexcept;

    std::shared_ptr<viewport::Displays> viewport;
    data::handles::Slot_map<std::shared_ptr<List>, rhino_handle, values::Rhino_error> lists;
    data::handles::Slot_map<std::shared_ptr<Host>, rhino_handle, values::Rhino_error> hosts;
    std::unique_ptr<CRhinoDisplayConduit> conduit{};
    std::once_flag conducted{};
    std::flat_map<ON_Arrowhead::arrow_type, std::optional<double>> arrowhead_bases{};
    std::optional<Animation_request> animated{};
};

struct List_access {
    std::shared_ptr<Scene> state;
    std::shared_ptr<List> list;

    auto draw(CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) const -> void;
};

}

namespace rhino::interactive {

struct State {
    static constexpr std::uint32_t pool_count{3U};

    State(const ON_UUID& product, std::shared_ptr<viewport::Displays> viewport, std::uint32_t first_pool);
    ~State();

    auto release(rhino_handle handle) const noexcept -> std::expected<void, values::Rhino_error>;
    auto close() const noexcept -> void;

    std::shared_ptr<hosts::Widgets> widgets;
    std::shared_ptr<hosts::Grips> grips;
    std::shared_ptr<scene::Scene> scene;
    std::shared_ptr<hosts::Overlays> overlays;
    std::unique_ptr<picks::Pick_filters> filters;
};

}

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto Reader::rows() const noexcept -> const Rows& { return *list().rows; }

inline auto Reader::row() const noexcept -> const rhino_part& { return rows().parts[part_]; }

inline auto Reader::cache(std::uint32_t primitive) const noexcept -> Primitive_cache& {
    return source_ == Source::initial ? evaluation().ghosted[primitive - row().primitives.first] : evaluation().built[primitive];
}

inline auto Reader::value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double {
    const Value& stated = list().values[component];
    const std::span<const double> sampled = evaluation().components;
    return source_ == Source::initial ? stated.initial : sampled.empty() || evaluation().sampled_revision != list().revision ? stated.current : sampled[component];
}

// --- [TABLES]

template <typename Row, std::size_t Count, typename Kind>
consteval auto indexed(const std::array<Row, Count>& rows, Kind Row::* kind) -> bool {
    return Count == magic_enum::enum_count<Kind>() && std::ranges::all_of(std::views::indices(Count), [&](std::size_t index) { return std::cmp_equal(std::to_underlying(rows[index].*kind), index); });
}

template <auto Decode, std::integral Integer>
auto from_unsigned(Integer value) -> std::expected<std::invoke_result_t<decltype(Decode), unsigned int>, values::Rhino_error> {
    return values::require(std::in_range<unsigned int>(value), values::Rhino_error::invalid).and_then([value] {
        const auto host = Decode(static_cast<unsigned int>(value));
        return values::require(std::cmp_equal(std::to_underlying(host), value), values::Rhino_error::invalid).transform([host] { return host; });
    });
}

// --- [NUMBERS]

template <typename Value>
    requires std::is_trivially_copyable_v<Value> && (sizeof(Value) % sizeof(std::uint64_t) == 0U)
constexpr auto identical(const Value& left, const Value& right) noexcept -> bool {
    return std::bit_cast<std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>>(left) == std::bit_cast<std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>>(right);
}

constexpr auto equal(double left, double right) noexcept [[clang::nonallocating]] -> bool {
    const double gap = std::fabs(left - right);
    return gap <= ON_ZERO_TOLERANCE || gap <= (std::fabs(left) + std::fabs(right)) * ON_SQRT_EPSILON;
}

inline auto scale_of(const rhino_component& component) -> Scale {
    return {.range = std::bit_cast<ON_Interval>(component.range), .curve = component.curve, .mirrored = magic_enum::enum_flags_test(component.flags, rhino_component_flags_mirrored)};
}

// --- [ROWS]

constexpr auto holds(std::size_t size, rhino_range range) noexcept -> bool { return range.first <= size && range.count <= size - range.first; }

constexpr auto contains(rhino_range range, std::uint32_t index) noexcept [[clang::nonallocating]] -> bool { return index - range.first < range.count; }

constexpr auto last_of(rhino_range range) noexcept [[clang::nonallocating]] -> std::size_t { return std::size_t{range.first} + range.count - 1U; }

constexpr auto indices_of(rhino_range range) noexcept { return std::views::iota(range.first, range.first + range.count); }

constexpr auto indices_of(const std::ranges::sized_range auto& rows) noexcept { return std::views::indices(static_cast<std::uint32_t>(std::ranges::size(rows))); }

template <std::ranges::contiguous_range Pool>
constexpr auto slice(Pool& pool [[clang::lifetimebound]], rhino_range range) noexcept [[clang::nonallocating]] {
    return std::span{pool}.subspan(range.first, range.count);
}

template <rhino_display_pool Pool, typename Element>
auto pool_of(const rhino_display_list& list [[clang::lifetimebound]]) noexcept -> std::expected<std::span<const Element>, values::Rhino_error> {
    const rhino_span& span = list.pools[Pool];
    return values::elements_of(static_cast<const Element*>(span.data), span.count);
}

inline auto places_of(Reader reader, rhino_range places) {
    const auto scalars = slice(reader.rows().scalars, places);
    const std::mdspan<const rhino_scalar, std::extents<std::size_t, std::dynamic_extent, coordinates>> points{scalars.data(), scalars.size() / coordinates};
    return std::views::indices(points.extent(0))
           | std::views::transform([reader, points](std::size_t at) { return place_of(reader, rhino_place{.x = points[at, 0], .y = points[at, 1], .z = points[at, 2]}); });
}

inline auto inset_clip(const Rows& rows [[clang::lifetimebound]], const rhino_inset& inset) -> std::optional<const ON_Curve&> {
    return inset.clip == 0U ? std::nullopt : as<ON_Curve>(rows.geometries[inset.clip - 1U]);
}

inline auto inset_anchor(const Reader& reader, const rhino_inset& inset) -> ON_3dPoint {
    const auto places = places_of(reader, inset.anchor);
    return places.empty() ? place_of(reader, inset.center) : places.front();
}

inline auto drag_of(const Rows& rows [[clang::lifetimebound]], std::optional<std::uint32_t> part) -> std::optional<const rhino_drag&> {
    return part.and_then([&rows](std::uint32_t index) {
        const rhino_input& input = rows.parts[index].input;
        return input.kind == rhino_input_kind_hold ? std::optional<const rhino_drag&>{rows.drags[input.drag]} : std::nullopt;
    });
}

template <typename Element>
auto drag_slice(const Rows& rows, std::optional<std::uint32_t> part, const std::vector<Element>& pool [[clang::lifetimebound]], rhino_range rhino_drag::* range) -> std::span<const Element> {
    return slice(pool, drag_of(rows, part).transform([range](const rhino_drag& drag) { return drag.*range; }).value_or(rhino_range{}));
}

inline auto values_of(const List_snapshot& list, double Value::* field) -> std::vector<double> { return list.values | std::views::transform(field) | std::ranges::to<std::vector>(); }

inline auto is_locked(const Rows& rows, std::uint32_t component) noexcept -> bool { return magic_enum::enum_flags_test(rows.components[component].flags, rhino_component_flags_locked); }

template <typename Shape>
constexpr auto as(const Primitive& primitive [[clang::lifetimebound]]) -> std::optional<const Shape&> {
    return primitive.shape.visit(
        values::Overloaded{[](const Shape& held [[clang::lifetimebound]]) static { return std::optional<const Shape&>{held}; }, [](const auto&) static { return std::optional<const Shape&>{}; }});
}

inline auto frame_of(const rhino_plane& plane) -> ON_Plane {
    return ON_Plane{std::bit_cast<ON_3dPoint>(plane.origin), std::bit_cast<ON_3dVector>(plane.xaxis), std::bit_cast<ON_3dVector>(plane.yaxis)};
}

constexpr auto rides(const rhino_motion& motion) noexcept -> bool { return motion.kind == rhino_motion_kind_along || motion.kind == rhino_motion_kind_outward; }

constexpr auto moves_plane(const rhino_motion& motion) noexcept -> bool { return !rides(motion) && motion.components.count >= plane_components; }

auto plane_at(std::invocable<std::size_t> auto component) -> ON_Plane {
    const auto at = [&component](std::size_t first) { return ON_3dVector{component(first), component(first + 1U), component(first + 2U)}; };
    return ON_Plane{ON_3dPoint{at(0U)}, at(3U), at(6U)};
}

// --- [SCALARS]

template <std::invocable<const rhino_scalar&> Visit>
struct Scalar_walk {
    std::reference_wrapper<const Rows> rows;
    Visit visit;

    Scalar_walk(const Rows& source [[clang::lifetimebound]], Visit action)
        : rows{source}, visit{std::move(action)} {}

    auto operator()(const auto&... nodes) const -> void
        requires(sizeof...(nodes) > 1U)
    {
        ((*this)(nodes), ...);
    }

    auto operator()(const std::ranges::input_range auto& nodes) const -> void { std::ranges::for_each(nodes, std::cref(*this)); }

    auto operator()(const rhino_scalar& scalar) const -> void { std::invoke(visit, scalar); }

    auto operator()(const rhino_range& scalars) const -> void { (*this)(slice(rows.get().scalars, scalars)); }

    auto operator()(const rhino_place& place) const -> void { (*this)(place.x, place.y, place.z); }

    auto operator()(const rhino_join& join) const -> void { (*this)(join.when); }

    auto operator()(const rhino_part& part) const -> void { (*this)(part.origin, part.repeat_offset, part.shown, part.repeat, part.repeat_rotation); }

    auto operator()(const rhino_rail& rail) const -> void { (*this)(rail.from, rail.to, rail.places); }

    auto operator()(const rhino_motion& motion) const -> void {
        (*this)(motion.origin, motion.spans, slice(rows.get().rails, rides(motion) ? rhino_range{.first = motion.rail, .count = 1U} : rhino_range{}));
    }

    auto operator()(const rhino_readout_run& run) const -> void { (*this)(run.value, run.unless, run.refused, run.accent, run.size); }

    auto operator()(const rhino_graduation& graduation) const -> void { (*this)(graduation.marks); }

    auto operator()(const rhino_stop& stop) const -> void { (*this)(stop.position, stop.color_components); }

    auto operator()(const rhino_paint& paint) const -> void { (*this)(paint.at, paint.color_components, slice(rows.get().stops, paint.stops)); }

    auto operator()(const rhino_gradient& gradient) const -> void { (*this)(gradient.from, gradient.to, gradient.repeat, slice(rows.get().stops, gradient.stops)); }

    auto operator()(const rhino_state_style& styled) const -> void {
        (*this)(styled.fill, styled.stroke, styled.ink, styled.halo, styled.width, styled.opacity, styled.extent, styled.inner, styled.font_size);
    }

    auto operator()(const rhino_style& style) const -> void { (*this)(style.preview, style.states); }

    auto operator()(const rhino_sector& sector) const -> void { (*this)(sector.origin, sector.inner, sector.outer, sector.from, sector.to); }

    auto operator()(const rhino_path& path) const -> void { (*this)(path.places, path.samples, path.spans); }

    auto operator()(const rhino_ruler& ruler) const -> void { (*this)(ruler.drawn_from, ruler.drawn_to, rows.get().rails[ruler.rail], slice(rows.get().graduations, ruler.graduations)); }

    auto operator()(const rhino_label& label) const -> void { (*this)(label.at, label.along, slice(rows.get().rails, label.rail), slice(rows.get().readout_runs, label.readout)); }

    auto operator()(const rhino_field& field) const -> void { (*this)(field.scalars); }

    auto operator()(const rhino_burst& burst) const -> void { (*this)(burst.at); }

    auto operator()(const rhino_inset& inset) const -> void { (*this)(inset.center, inset.anchor, inset.zoom, inset.radius, inset.edge, inset.minimum, inset.section, inset.camera_axes); }

    auto operator()(const rhino_image& image) const -> void { (*this)(image.at, image.width, image.height); }

    auto operator()(const values::One_of<rhino_geometry_primitive, rhino_shape, rhino_uuid> auto&) const -> void {}

    auto operator()(const Primitive& primitive) const -> void {
        (*this)(slice(rows.get().gradients, primitive.fill));
        primitive.shape.visit(std::cref(*this));
    }
};

template <typename Visit>
Scalar_walk(const Rows&, Visit) -> Scalar_walk<Visit>;

inline auto digest_of(const Reader& reader, const auto&... nodes) -> std::uint64_t {
    std::uint64_t digest = 0U;
    const Scalar_walk walk{reader.rows(), [&](const rhino_scalar& scalar) { digest = mixed(digest, std::bit_cast<std::uint64_t>(evaluate(reader, scalar))); }};
    (walk(nodes), ...);
    return digest;
}

// --- [TEXT]

inline auto style_of(const Reader& reader, std::uint32_t style) noexcept -> const rhino_style& {
    const Rows& rows = reader.rows();
    return rows.styles[reader.evaluation().dark == magic_enum::enum_flags_test(rows.presence, rhino_presence_flags_dark) || rows.alternate == 0U ? style : style + rows.alternate];
}

inline auto spans_of(const Rows& rows, const rhino_style& style) noexcept -> const Style_spans& { return rows.style_spans[static_cast<std::size_t>(&style - rows.styles.data())]; }

inline auto lettering_of(const Reader& reader) -> const Lettering& { return reader.evaluation().refreshed->values.lettering; }

// --- [HOSTS]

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
    return state.hosts.add(std::move(make)).transform([&state](rhino_handle handle) {
        const std::shared_ptr<Host> host = state.hosts.find(handle)->get();
        values::contain([&] {
            const values::Protected_region region;
            redraw(*host);
        });
        return handle;
    });
}

// --- [LISTS]

constexpr auto refused_in(rhino_display_pool pool, std::uint32_t row = 0U) noexcept {
    return [pool, row](values::Rhino_error error) noexcept { return Refusal{.error = error, .pool = pool, .row = row}; };
}

constexpr auto error_of(const Refusal& refusal) noexcept -> values::Rhino_error { return refusal.error; }

auto operand_of(rhino_operation_kind kind) noexcept -> Operand;

auto validate_list_rows(const decltype(viewport::Displays::drawings)& drawings, const rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal>;

auto define(List& list, Rows rows, Clock::time_point now) -> void;

auto transition_of(const rhino_transition& transition) -> std::expected<rhino_transition, values::Rhino_error>;

auto same(const Rows& rows, const rhino_motion& left, const rhino_motion& right) -> bool;

auto same(const Rows& rows, const rhino_rail& from, const rhino_rail& to) -> bool;

auto access_of(const std::weak_ptr<Scene>& display, rhino_handle list) -> std::optional<List_access>;

auto settle(List& list, Clock::time_point now) -> void;

auto release(Scene& state, rhino_handle handle) -> std::expected<void, values::Rhino_error>;

auto add_list(Scene& state, const rhino_display_list& spec, rhino_display_callbacks callbacks, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error>;

auto define_list(Scene& state, rhino_handle handle, const rhino_display_list& spec, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto read_refusal(const Scene& state, const rhino_display_list& spec) -> std::expected<rhino_refused_row, values::Rhino_error>;

auto set_list_values(Scene& state, rhino_handle handle, std::uint32_t first, std::span<const double> given, rhino_transition transition, Clock::time_point now)
    -> std::expected<void, values::Rhino_error>;

auto read_list_bounds(Scene& state, rhino_handle handle, Clock::time_point now) -> std::expected<rhino_bounding_box, values::Rhino_error>;

auto draw_list(Scene& state, rhino_handle handle, CRhinoDisplayPipeline& target, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rhino_transition& transition, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto hold(List& list) noexcept -> void;

auto base_of(const List& list, const Evaluation& evaluation) -> Drag_base;

auto restore(List& list) noexcept -> void;

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void;

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

auto redraw(const List& list) -> void;

// --- [PICKING]

inline auto selected(List& list, Evaluation& evaluation, const Selection& selection) {
    return indices_of(parts_of(list, selection))
           | std::views::transform([&list, &evaluation](std::uint32_t part) { return Reader{list, evaluation, part}; })
           | std::views::filter([selection](const Reader& reader) { return is_selected(reader, selection) && !is_disabled(reader.list(), reader.part()); });
}

}
