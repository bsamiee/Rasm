#pragma once

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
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
#include <vector>

#include "rhino/display/lists.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Depth : std::uint8_t {
    every,
    tested,
    front,
};

enum class Source : std::uint8_t {
    current,
    initial,
};

enum class Parse_error : std::uint8_t {
    invalid,
    divide_by_zero,
    overflow,
};

using Host_query = auto (Host::*)(const CRhinoViewport&) const -> bool;

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr auto coordinates = static_cast<std::uint32_t>(sizeof(rasm_rhino_place) / sizeof(rasm_rhino_scalar));

inline constexpr std::uint32_t plane_components = 9U;

inline constexpr Correspondence point_styles{
    Row{.encoded = rasm_rhino_point_style{0}, .decoded = RPS_SQUARE},
    Row{.encoded = rasm_rhino_point_style{1}, .decoded = RPS_CONTROL_POINT},
    Row{.encoded = rasm_rhino_point_style{2}, .decoded = RPS_ACTIVE_POINT},
    Row{.encoded = rasm_rhino_point_style{3}, .decoded = RPS_X},
    Row{.encoded = rasm_rhino_point_style{4}, .decoded = RPS_CIRCLE},
    Row{.encoded = rasm_rhino_point_style{5}, .decoded = RPS_ROUND_CONTROL_POINT},
    Row{.encoded = rasm_rhino_point_style{6}, .decoded = RPS_ROUND_ACTIVE_POINT},
    Row{.encoded = rasm_rhino_point_style{7}, .decoded = RPS_TRIANGLE},
    Row{.encoded = rasm_rhino_point_style{8}, .decoded = RPS_HEART},
    Row{.encoded = rasm_rhino_point_style{9}, .decoded = RPS_CHEVRON},
    Row{.encoded = rasm_rhino_point_style{10}, .decoded = RPS_CLOVER},
    Row{.encoded = rasm_rhino_point_style{11}, .decoded = RPS_TAG},
    Row{.encoded = rasm_rhino_point_style{12}, .decoded = RPS_ASTERISK},
    Row{.encoded = rasm_rhino_point_style{13}, .decoded = RPS_PIN},
    Row{.encoded = rasm_rhino_point_style{14}, .decoded = RPS_ARROW_TAIL_OFF_POINT},
    Row{.encoded = rasm_rhino_point_style{15}, .decoded = RPS_ARROW_TIP_OFF_POINT},
    Row{.encoded = rasm_rhino_point_style{16}, .decoded = RPS_DIAMOND},
    Row{.encoded = rasm_rhino_point_style{17}, .decoded = RPS_DIAMOND_CONTROL_POINT},
    Row{.encoded = rasm_rhino_point_style{50}, .decoded = RPS_VARIABLE_DOT},
    Row{.encoded = rasm_rhino_point_style{51}, .decoded = RPS_ROUND_DOT},
    Row{.encoded = rasm_rhino_point_style{1000}, .decoded = RPS_SQUARE},
};

// --- [MODELS] --------------------------------------------------------------------------

struct Look {
    std::reference_wrapper<const rasm_rhino_style> row;
    ON_Color fill;
    ON_Color stroke;
    ON_Color ink;
    ON_Color halo;
    double width;
    double opacity;
    double extent;
    double inner;
    double corner;
    double font_size;
    double dpi;
    double halo_width;
    double dash_on;
    double dash_off;
};

struct View {
    std::optional<const ON_Viewport&> viewport{};
    std::optional<const CRhinoDoc&> document{};
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_SHA1_Hash projection{};
    ON_4iRect port{};
    double dpi;
    double point_size{};
    unsigned int serial{};
    bool dark{};
};

struct Margin {
    ON_2dPoint at;
    ON_2dVector outward;
    ON_Interval extent;
    double reach;
};

struct View_canvas {
    ON_Xform prefix;
    ON_Xform device;
    std::reference_wrapper<const View> view;
};

class Reader {
public:
    // --- [LIFETIME]

    Reader(const List& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], std::uint32_t part, Source source = Source::current) noexcept
        : list_{list}, evaluation_{evaluation}, part_{part}, source_{source} {}

    auto at(Source source) const noexcept -> Reader { return {list_, evaluation_, part_, source}; }

    auto at(std::uint32_t part) const noexcept -> Reader { return {list_, evaluation_, part, source_}; }

private:
    std::reference_wrapper<const List> list_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::uint32_t part_;
    Source source_;

public:
    // --- [READING]

    auto list() const noexcept -> const List& { return list_; }

    auto rows() const noexcept -> const Rows& { return list().rows; }

    auto row() const noexcept -> const rasm_rhino_part& { return rows().parts[part_]; }

    auto evaluation() const noexcept -> Evaluation& { return evaluation_; }

    auto placement() const noexcept -> const Placement& { return evaluation().placements[part_]; }

    auto cache(std::uint32_t primitive) const noexcept -> Primitive_cache& { return (source_ == Source::initial ? evaluation().ghosted : evaluation().built)[primitive]; }

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto source() const noexcept -> Source { return source_; }
};

struct Selection {
    std::optional<ON_4iRect> port{};
    std::optional<std::uint32_t> inputs{};
    std::optional<rasm_rhino_range> parts{};
    Depth depth{};
    bool responsive{};
};

struct Hit {
    double distance;
    double depth;
    ON_3dPoint origin;
    std::uint32_t part;
};

struct List_access {
    std::shared_ptr<State> state;
    std::shared_ptr<List> list;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

inline auto values_of(const List& list, double Value::* field) -> std::vector<double> { return list.values | std::views::transform(field) | std::ranges::to<std::vector>(); }

inline auto is_locked(const Rows& rows, std::uint32_t component) noexcept -> bool { return magic_enum::enum_flags_test(rows.components[component].flags, rasm_rhino_component_flags_locked); }

constexpr auto program_key(rasm_rhino_range program) noexcept -> std::uint64_t { return (std::uint64_t{program.first} << 32U) | std::uint64_t{program.count}; }

template <typename Shape>
constexpr auto as(const Primitive& primitive) noexcept -> std::optional<const Shape&> {
    return primitive.shape.visit(Overloaded{
        [](const Shape& found) noexcept -> std::optional<const Shape&> { return found; },
        [](const auto&) noexcept -> std::optional<const Shape&> { return std::nullopt; },
    });
}

inline auto accepted_labels(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive) {
    return reader.evaluation().candidates
           | std::views::filter([primitive](const Candidate& held) { return held.claim == Claim::label && held.primitive == primitive && held.verdict == Verdict::accepted; });
}

inline auto written_by(const List& list [[clang::lifetimebound]]) -> std::span<const std::uint32_t> {
    const std::optional<std::uint32_t> held = list.interaction.held();
    return held ? std::span<const std::uint32_t>{list.rows.facts[*held].writes} : std::span<const std::uint32_t>{};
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

// --- [LOOKS]

inline auto with_opacity(ON_Color color, double opacity) -> ON_Color {
    color.SetFractionalAlpha(1.0 - ((1.0 - color.FractionAlpha()) * std::clamp(opacity, 0.0, 1.0)));
    return color;
}

inline auto visible(const ON_Color& color) -> bool { return color.FractionAlpha() < 1.0; }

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

auto validate_list_rows(const Pool<Image>& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto prepare_list_parts(Rows rows) -> std::expected<Rows, Refusal>;

auto decode(const Pool<Image>& images, const rasm_rhino_display_list& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto define(List& list, Rows rows) -> void;

auto transition_of(const rasm_rhino_transition& transition) -> std::expected<rasm_rhino_transition, Refusal>;

auto same(const Rows& rows, const rasm_rhino_motion& left, const rasm_rhino_motion& right) -> bool;

auto access_of(const std::weak_ptr<State>& display, rasm_rhino_handle list) -> std::optional<List_access>;

// --- [PARTS]

auto parts_of(const List& list, const Selection& selection) noexcept -> rasm_rhino_range;

auto is_selected(const Reader& reader, const Selection& selection) -> bool;

auto is_flat(const rasm_rhino_part& part) noexcept -> bool;

auto is_animating(const List& list, const Evaluation& evaluation, Clock::time_point now) -> bool;

auto state_of(const List& list, std::uint32_t part, const Interaction& interaction) -> rasm_rhino_style_state;

auto record(List& list, std::uint32_t part, rasm_rhino_style_state from, rasm_rhino_style_state to, Clock::time_point now) -> void;

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View>;

auto empty_view() -> View;

auto projection_of(const Reader& reader, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport;

auto prefix_of(const rasm_rhino_part& part, const ON_4iRect& cell, double dpi) -> ON_Xform;

auto device_of(const ON_Viewport& projection, const ON_Xform& prefix) -> std::optional<ON_Xform>;

auto cell_device_of(const Reader& reader, const CRhinoViewport& viewport, std::optional<ON_4iRect> cell) -> std::optional<ON_Xform>;

auto part_frame_of(const Reader& reader, const View& view) -> ON_Xform;

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform;

auto evaluation_for(List& list, unsigned int viewport) -> Evaluation&;

auto fit_to_port(List& list, Evaluation& evaluation, const Selection& selection, double dpi) -> void;

auto refresh(List& list, Evaluation& evaluation, const View& view, Clock::time_point now) -> void;

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation&;

auto evaluate(const Reader& reader, const rasm_rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double;

auto place_of(const Reader& reader, const rasm_rhino_place& place) -> ON_3dPoint;

auto frame_at(const Reader& reader, const rasm_rhino_plane& axes, const rasm_rhino_place& origin) -> ON_Plane;

auto motion_value_of(const Reader& reader, const rasm_rhino_motion& motion, std::size_t index, double value) -> double;

auto motion_of(const Reader& reader, const rasm_rhino_motion& motion, std::span<const double> values) -> ON_Xform;

auto framing_of(const Reader& reader) -> ON_Xform;

auto color_at(const Reader& reader, rasm_rhino_range components, rasm_rhino_color color) -> ON_Color;

auto evaluation_of(List& list [[clang::lifetimebound]], const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation&;

auto viewless(List& list [[clang::lifetimebound]], Clock::time_point now) -> Evaluation&;

auto look_of(const Reader& reader, Clock::time_point now) -> Look;

auto look_with(const Reader& reader, std::uint32_t style, rasm_rhino_style_state state, Clock::time_point now) -> Look;

auto readout_look_of(const Reader& reader, Clock::time_point now) -> Look;

auto fade(Look look, double opacity) -> Look;

auto style_look_of(const List& list, Evaluation& evaluation, std::uint32_t style, rasm_rhino_style_state state) -> Look;

auto screen_box_of(const Reader& reader, const ON_Xform& device) -> ON_BoundingBox;

auto add_candidates(const Reader& reader, CRhinoDisplayPipeline& pipeline, const View_canvas& canvas, const Look& look, double depth, Verdict verdict) -> void;

auto declutter(const State& state, const List& drawing, CRhinoDisplayPipeline& pipeline, const CRhinoViewport& viewport, const View& view, Clock::time_point now, unsigned int frame) -> void;

auto draw_labels(const List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline, const View& view, const Selection& selection, Clock::time_point now) -> void;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const rasm_rhino_transition& transition, Clock::time_point now) -> std::expected<void, Refusal>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto hold(List& list) noexcept -> void;

auto base_of(const List& list, const Evaluation& evaluation) -> List;

auto restore(List& list) noexcept -> void;

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, Mark_state marked) noexcept -> void;

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void;

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit>;

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit>;

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked) -> int;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox;

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double>;

auto redraw(const List& list) -> void;

// --- [PRIMITIVES]

auto document_of(const Evaluation& evaluation) -> std::optional<const CRhinoDoc&>;

auto object_of(std::optional<const CRhinoDoc&> document, const rasm_rhino_uuid& id) -> std::optional<const CRhinoObject&>;

auto snaps_of(const rasm_rhino_shape& shape) noexcept -> eRhSnapGeom;

auto image_box_of(const Reader& reader, const rasm_rhino_image& image, const ON_Xform& screen) -> ON_BoundingBox;

auto places_of(const Reader& reader, rasm_rhino_range places) -> ON_3dPointArray;

auto curve_of(const Reader& reader, rasm_rhino_range places, int degree, rasm_rhino_path_flags flags) -> std::unique_ptr<ON_Curve>;

auto build(const Reader& reader, std::uint32_t primitive) -> void;

auto draw(List& list, State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void;

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox;

auto distance_of(const Reader& reader, std::uint32_t primitive, const CRhinoViewport& viewport, ON_2dPoint pointer, const ON_Xform& placed) -> std::optional<double>;

auto snap(const Reader& reader, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool;

// --- [RULERS]

auto sample(const Reader& reader, const rasm_rhino_rail& rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents) -> void;

auto ruler_curve_of(const Reader& reader, const rasm_rhino_ruler& ruler) -> std::unique_ptr<ON_Curve>;

auto marks_of(const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, const CRhinoDisplayPipeline& pipeline, std::span<const std::optional<ON_Interval>> spans)
    -> const Marks&;

auto margin_of(const Reader& reader, std::uint32_t primitive, const View& view, const std::optional<ON_3dPoint>& handle, double radius) -> std::optional<Margin>;

// --- [FORMATS]

auto formatting_of(std::optional<const CRhinoDoc&> document) -> ON_SHA1_Hash;

auto format(const List& list, const rasm_rhino_format& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto parse(const List& list, const rasm_rhino_format& format, const ON_wString& text, std::optional<const CRhinoDoc&> document) -> std::expected<double, Parse_error>;

auto typed_value(const rasm_rhino_format& format, double number) -> double;

auto tick_label_of(const List& list, const rasm_rhino_graduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto readout_text_of(const Reader& reader, rasm_rhino_range readout, std::optional<const CRhinoDoc&> document) -> ON_wString;

// --- [SCREEN]

auto measure(ON_wString text, const Rows& rows, const rasm_rhino_style& row, double size, double dpi) -> Run;

inline auto dpi_of(const CRhinoDisplayPipeline& pipeline) -> double { return static_cast<double>(pipeline.DpiScale()); }

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect;

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect;

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto shade(State& state, const CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto write(const CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> void;

auto anchor_of(const Run& run, ON_2dPoint at, double angle, const rasm_rhino_style& row, double dpi) -> Anchor;

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Anchor& anchor, const Look& look, bool focused) -> void;

auto blit(List& list, State& state, const rasm_rhino_image& image, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

// --- [CONDUITS]

auto extents_of(State& state) -> std::unique_ptr<CRhinoDisplayConduit>;

}
