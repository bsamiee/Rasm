#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [TYPES] ---------------------------------------------------------------------------

using Clock = std::chrono::steady_clock;

enum class Depth : std::uint8_t {
    Every,
    Tested,
    Front,
};

enum class Claim : std::uint8_t {
    Label,
    Tick,
    Readout,
    Handle,
};

enum class Verdict : std::uint8_t {
    Pending,
    Accepted,
    Refused,
};

enum class Source : std::uint8_t {
    Current,
    Initial,
};

using DrawableClasses = std::tuple<ON_Curve, ON_Hatch, ON_PointCloud, ON_Mesh, ON_Brep, ON_Surface, ON_SubD, ON_Annotation, ON_TextDot, ON_Light, ON_NurbsCage>;

class Host {
public:
    explicit Host(RasmRhinoHandle list) noexcept
        : list_{list} {}
    Host(const Host&) = delete("host owns the SDK object drawing its list");
    Host(Host&&) = delete("host owns the SDK object drawing its list");
    auto operator=(const Host&) -> Host& = delete("host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its list");
    virtual ~Host() = default;

    auto list() const noexcept -> RasmRhinoHandle { return list_; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto extends(const CRhinoViewport& viewport) const -> bool = 0;

private:
    RasmRhinoHandle list_;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t plane_components = 9U;

inline constexpr Correspondence point_styles{
    Row{.encoded = RasmRhinoPointStyle{0}, .decoded = RPS_SQUARE},
    Row{.encoded = RasmRhinoPointStyle{1}, .decoded = RPS_CONTROL_POINT},
    Row{.encoded = RasmRhinoPointStyle{2}, .decoded = RPS_ACTIVE_POINT},
    Row{.encoded = RasmRhinoPointStyle{3}, .decoded = RPS_X},
    Row{.encoded = RasmRhinoPointStyle{4}, .decoded = RPS_CIRCLE},
    Row{.encoded = RasmRhinoPointStyle{5}, .decoded = RPS_ROUND_CONTROL_POINT},
    Row{.encoded = RasmRhinoPointStyle{6}, .decoded = RPS_ROUND_ACTIVE_POINT},
    Row{.encoded = RasmRhinoPointStyle{7}, .decoded = RPS_TRIANGLE},
    Row{.encoded = RasmRhinoPointStyle{8}, .decoded = RPS_HEART},
    Row{.encoded = RasmRhinoPointStyle{9}, .decoded = RPS_CHEVRON},
    Row{.encoded = RasmRhinoPointStyle{10}, .decoded = RPS_CLOVER},
    Row{.encoded = RasmRhinoPointStyle{11}, .decoded = RPS_TAG},
    Row{.encoded = RasmRhinoPointStyle{12}, .decoded = RPS_ASTERISK},
    Row{.encoded = RasmRhinoPointStyle{13}, .decoded = RPS_PIN},
    Row{.encoded = RasmRhinoPointStyle{14}, .decoded = RPS_ARROW_TAIL_OFF_POINT},
    Row{.encoded = RasmRhinoPointStyle{15}, .decoded = RPS_ARROW_TIP_OFF_POINT},
    Row{.encoded = RasmRhinoPointStyle{16}, .decoded = RPS_DIAMOND},
    Row{.encoded = RasmRhinoPointStyle{17}, .decoded = RPS_DIAMOND_CONTROL_POINT},
    Row{.encoded = RasmRhinoPointStyle{50}, .decoded = RPS_VARIABLE_DOT},
    Row{.encoded = RasmRhinoPointStyle{51}, .decoded = RPS_ROUND_DOT},
    Row{.encoded = RasmRhinoPointStyle{1000}, .decoded = RPS_SQUARE},
};

// --- [MODELS] --------------------------------------------------------------------------

// --- [ROWS]

struct Rows {
    std::vector<RasmRhinoComponent> components;
    std::vector<double> values;
    std::vector<RasmRhinoOperation> operations;
    std::vector<RasmRhinoScalar> scalars;
    std::vector<RasmRhinoPiece> pieces;
    std::vector<RasmRhinoFormat> formats;
    std::vector<RasmRhinoGraduation> graduations;
    std::vector<RasmRhinoStop> stops;
    std::vector<RasmRhinoGradient> gradients;
    std::vector<RasmRhinoStyle> styles;
    std::vector<RasmRhinoReadoutRun> readout_runs;
    std::vector<RasmRhinoRail> rails;
    std::vector<RasmRhinoMotion> motions;
    std::vector<RasmRhinoJoin> joins;
    std::vector<RasmRhinoDrag> drags;
    std::vector<RasmRhinoPrimitive> primitives;
    std::vector<RasmRhinoPart> parts;
    std::vector<RasmRhinoCell> cells;
    std::vector<RasmRhinoPanel> panels;
    std::vector<RasmRhinoKeyEdit> keys;
    std::vector<RasmRhinoRange> texts;
    std::vector<ON_UUID> objects;
    std::vector<std::reference_wrapper<const ON_Font>> fonts;
    std::vector<std::shared_ptr<const ON_Geometry>> geometries;
    std::flat_map<std::uint64_t, ON_wString> strings;
    std::vector<std::uint32_t> owners;
    std::vector<std::uint8_t> relative;
    std::vector<std::uint32_t> order;
    std::vector<std::vector<std::uint32_t>> reads;
    std::vector<std::vector<std::uint32_t>> writes;
    std::size_t stack;
    double refresh;
    double scale;
    RasmRhinoRange singular;
    RasmRhinoRange plural;
    RasmRhinoRange frame;
    RasmRhinoPresenceFlags presence;
    std::uint32_t alternate;
};

// --- [VALUES]

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed;
    RasmRhinoTransition transition{};
};

struct Press {
    std::uint32_t part;
    bool faulted;
};

struct Interaction {
    std::optional<std::uint32_t> hovered;
    std::optional<Press> pressed;
    std::optional<std::uint32_t> focused;
    std::uint32_t modifiers;
};

struct MarkState {
    bool selected;
    bool locked;

    auto operator==(const MarkState&) const -> bool = default;
};

struct Change {
    Clock::time_point at;
    RasmRhinoStyleState from{};
    RasmRhinoStyleState to{};
};

// --- [BUILDS]

struct Line {
    ON_wString text;
    std::vector<ON_2dPoint> positions;
    ON_2dVector origin;
};

struct Run {
    std::vector<Line> lines;
    std::reference_wrapper<const ON_Font> font;
    ON_2dPoint min;
    ON_2dPoint max;
    double height;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    CRhinoCacheHandle cache;
    ON_Color color;
    std::array<ON_Arrowhead::arrow_type, 2> heads;
};

struct PrimitiveCache {
    std::vector<Stroke> strokes;
    std::vector<Run> runs;
    std::optional<ON_Hatch> fill;
    std::unique_ptr<ON_Geometry> body;
    CRhinoSubDDisplay subd;
    std::optional<CDisplayPipelineMaterial> material;
    CRhinoCacheHandle filled;
    CRhinoCacheHandle wires;
    std::uint64_t digest{};
};

struct Mark {
    ON_2dPoint at;
    double angle;
    double fade;
    std::uint32_t run;
};

struct Marks {
    std::vector<ON_Line> lines;
    std::vector<ON_Line> dashes;
    std::vector<Run> runs;
    std::vector<Mark> labels;
    std::vector<double> values;
    std::uint64_t digest{};
    std::uint64_t dashed{};
};

// --- [EVALUATIONS]

struct Placement {
    ON_Xform xform;
    ON_Xform sized;
    ON_Xform inverse;
    ON_3dPoint origin;
    ON_3dVector offset;
    double rotation;
    double shown;
    double opacity;
    std::uint32_t copies;
    RasmRhinoStyleState state;
    bool visible;
};

struct Candidate {
    ON_2dPoint at;
    ON_2dPoint min;
    ON_2dPoint max;
    double angle;
    double depth;
    std::uint32_t part;
    std::uint32_t primitive;
    std::uint32_t run;
    std::int32_t priority;
    Claim claim;
    Verdict verdict;
};

struct Evaluation {
    std::vector<double> results;
    std::vector<std::uint64_t> stamps;
    std::vector<double> stack;
    std::vector<Placement> placements;
    std::vector<ON_Xform> cell_inverses;
    std::vector<PrimitiveCache> built;
    std::vector<PrimitiveCache> ghosted;
    std::vector<Marks> marks;
    std::vector<std::optional<Run>> readouts;
    std::vector<Candidate> candidates;
    std::vector<ON_3dPoint> points;
    ON_Xform screen;
    ON_SHA1_Hash projection;
    Clock::time_point at;
    std::uint64_t revision;
    double dpi;
    double point_size;
    unsigned int viewport;
    unsigned int frame;
    bool dark;
};

// --- [LOOKS]

struct Look {
    std::reference_wrapper<const RasmRhinoStyle> row;
    ON_Color fill;
    ON_Color stroke;
    ON_Color ink;
    ON_Color halo;
    double width;
    double scale;
    double opacity;
    double extent;
    double inner;
    double corner;
    double font_size;
    double dpi;
    float halo_width;
    float dash_on;
    float dash_off;
};

// --- [VIEWS]

struct View {
    std::optional<const ON_Viewport&> viewport;
    std::optional<const CRhinoDoc&> document;
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    ON_SHA1_Hash projection;
    ON_4iRect port;
    double dpi;
    double point_size;
    unsigned int serial;
    bool dark;
};

// --- [SELECTIONS]

struct Selection {
    std::optional<ON_4iRect> port;
    std::optional<std::uint32_t> inputs;
    RasmRhinoRange parts;
    Depth depth;
};

struct Hit {
    double distance;
    double depth;
    std::uint32_t part;
};

// --- [SERVICES] ------------------------------------------------------------------------

struct List {
    Rows rows;
    Registration<RasmRhinoDisplayCallbacks> registration;
    std::vector<Value> values;
    std::vector<Change> changes;
    std::vector<MarkState> marked;
    std::vector<Evaluation> evaluations;
    std::flat_map<std::uint64_t, Svg> images;
    std::optional<Rows> pending;
    Interaction interaction;
    std::uint64_t revision;
    std::uint64_t defined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

constexpr auto equal(double left, double right) noexcept [[clang::nonallocating]] -> bool {
    const double gap = std::fabs(left - right);
    return gap <= ON_ZERO_TOLERANCE || gap <= (std::fabs(left) + std::fabs(right)) * ON_RELATIVE_TOLERANCE;
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value> && (sizeof(Value) % sizeof(std::uint64_t) == 0U)
constexpr auto identical(const Value& left, const Value& right) noexcept -> bool {
    using Words = std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>;
    return std::bit_cast<Words>(left) == std::bit_cast<Words>(right);
}

inline auto fraction_of(ON_Interval range, bool logarithmic, double value) -> double {
    const auto scaled = [logarithmic](double held) { return logarithmic ? std::log(held) : held; };
    return ON_Interval{scaled(range[0]), scaled(range[1])}.NormalizedParameterAt(scaled(value));
}

inline auto digest_of(const ON_SHA1& sha1) -> std::uint64_t {
    const ON_SHA1_Hash hash = sha1.Hash();
    std::array<std::uint8_t, sizeof(std::uint64_t)> head{};
    std::ranges::copy(std::span{hash.m_digest}.first<sizeof(std::uint64_t)>(), head.begin());
    return std::bit_cast<std::uint64_t>(head) | 1U;
}

// --- [ROWS]

constexpr auto holds(std::size_t size, RasmRhinoRange range) noexcept -> bool { return range.first <= size && range.count <= size - range.first; }

constexpr auto contains(RasmRhinoRange range, std::uint32_t index) noexcept [[clang::nonallocating]] -> bool { return index - range.first < range.count; }

constexpr auto indices_of(RasmRhinoRange range) noexcept { return std::views::iota(range.first, range.first + range.count); }

template <typename Row>
constexpr auto slice(const std::vector<Row>& pool [[clang::lifetimebound]], RasmRhinoRange range) noexcept [[clang::nonallocating]] -> std::span<const Row> {
    return std::span{pool}.subspan(range.first, range.count);
}

inline auto frame_of(const RasmRhinoPlane& plane) -> ON_Plane {
    std::expected<ON_Plane, Refusal> decoded = plane_of(plane);
    if (!decoded) {
        verbose_abort("decoded plane refused by plane_of");
    }
    return *std::move(decoded);
}

// --- [TEXT]

constexpr auto key_of(RasmRhinoRange range) noexcept -> std::uint64_t { return range.count == 0U ? std::uint64_t{0} : (std::uint64_t{range.first} << 32U) | range.count; }

inline auto text_of(const Rows& rows [[clang::lifetimebound]], RasmRhinoRange range) -> const ON_wString& {
    const auto found = rows.strings.find(key_of(range));
    if (found == rows.strings.end()) {
        verbose_abort("text range missing from the interned strings");
    }
    return found->second;
}

// --- [LOOKS]

inline auto with_opacity(ON_Color color, double opacity) -> ON_Color {
    color.SetFractionalAlpha(1.0 - ((1.0 - color.FractionAlpha()) * std::clamp(opacity, 0.0, 1.0)));
    return color;
}

inline auto visible(const ON_Color& color) -> bool { return color.FractionAlpha() < 1.0; }

inline auto style_of(const List& list [[clang::lifetimebound]], const Evaluation& evaluation, std::uint32_t style) noexcept -> const RasmRhinoStyle& {
    return list.rows.styles[evaluation.dark == has_flag(list.rows.presence, RasmRhinoPresenceFlagBitsDark) || list.rows.alternate == 0U ? style : style + list.rows.alternate];
}

inline auto state_style_of(const RasmRhinoStyle& row [[clang::lifetimebound]], RasmRhinoStyleState state) noexcept -> const RasmRhinoStateStyle& {
    return std::span{row.states}[std::to_underlying(state)];
}

// --- [HOSTS]

using rhino::same;

inline auto hosts_of(const State& state [[clang::lifetimebound]], RasmRhinoHandle list) {
    return state.hosts.entries() | std::views::filter([list](const auto entry) noexcept { return same(entry.value.get()->list(), list); });
}

// --- [LISTS]

auto decode(const Pool<Image>& images, const RasmRhinoDisplayList& list, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto define(List& list, Rows rows) -> void;

auto transition_of(const RasmRhinoTransition& transition) -> std::expected<RasmRhinoTransition, Refusal>;

auto same(const Rows& left_rows, const RasmRhinoScalar& left, const Rows& right_rows, const RasmRhinoScalar& right) -> bool;

auto same(const Rows& left_rows, const RasmRhinoMotion& left, const Rows& right_rows, const RasmRhinoMotion& right) -> bool;

// --- [VIEWS]

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View>;

auto empty_view() -> View;

// --- [PARTS]

auto evaluate(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoScalar& scalar) noexcept [[clang::nonallocating]] -> double;

auto scalar_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoScalar& scalar, Source source) noexcept [[clang::nonallocating]] -> double;

auto place_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPlace& place, Source source) -> ON_3dPoint;

auto frame_at(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPlane& axes, const RasmRhinoPlace& origin, Source source) -> ON_Plane;

auto motion_value_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, std::size_t index, double value, Source source) -> double;

auto motion_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoMotion& motion, std::span<const double> values) -> ON_Xform;

auto framing_of(const List& list, Evaluation& evaluation, std::uint32_t part, Source source) -> ON_Xform;

auto color_at(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange components, RasmRhinoColor color) -> ON_Color;

auto paint_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPaint& paint) noexcept -> ON_Color;

auto evaluation_of(List& list [[clang::lifetimebound]], const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation&;

auto viewless(List& list [[clang::lifetimebound]], Clock::time_point now) -> Evaluation&;

auto look_of(const List& list, Evaluation& evaluation, std::uint32_t part, Clock::time_point now) -> Look;

auto style_look_of(const List& list, Evaluation& evaluation, std::uint32_t style, RasmRhinoStyleState state) -> Look;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const RasmRhinoTransition& transition, Clock::time_point now) -> std::expected<void, Refusal>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto hold(List& list) noexcept -> void;

auto restore(List& list) noexcept -> void;

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto mark(List& list, std::uint32_t part, MarkState marked) noexcept -> void;

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> void;

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit>;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox;

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double>;

auto redraw(const List& list) -> void;

// --- [PRIMITIVES]

inline auto is_drawable(const ON_Geometry& geometry) -> bool {
    return
        []<typename... Class>(const ON_Geometry& held, std::type_identity<std::tuple<Class...>>) { return ((Class::Cast(&held) != nullptr) || ...); }(geometry, std::type_identity<DrawableClasses>{});
}

auto places_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, Source source) -> ON_3dPointArray;

auto curve_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange places, int degree, RasmRhinoPathFlags flags, Source source) -> std::unique_ptr<ON_Curve>;

auto build(const List& list, Evaluation& evaluation, std::uint32_t primitive, Source source, PrimitiveCache& built) -> void;

auto draw(List& list, State& state, Evaluation& evaluation, std::uint32_t primitive, Source source, const Look& look, CRhinoDisplayPipeline& pipeline) -> void;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void;

auto bounds_of(const List& list, Evaluation& evaluation, std::uint32_t primitive) -> ON_BoundingBox;

auto distance_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoViewport& viewport, ON_2dPoint pointer) -> std::optional<double>;

auto snap(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool;

// --- [RULERS]

auto sample(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents)
    -> void;

auto ruler_curve_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRuler& ruler) -> std::unique_ptr<ON_Curve>;

auto marks_of(const List& list, Evaluation& evaluation [[clang::lifetimebound]], std::uint32_t primitive, const Look& look, const CRhinoDisplayPipeline& pipeline) -> const Marks&;

auto format(const List& list, const RasmRhinoFormat& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto tick_label_of(const List& list, const RasmRhinoGraduation& graduation, double value, double index, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto readout_text_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange readout, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto measure(ON_wString text, const ON_Font& font, double height, double tracking, RasmRhinoStyleFlags flags) -> Run;

// --- [SCREEN]

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect;

auto fill(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto shade(State& state, const CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto write(const CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> void;

auto label(CRhinoDisplayPipeline& pipeline, const Run& run, const Candidate& candidate, const Look& look, bool focused) -> void;

auto blit(List& list, State& state, std::uint32_t primitive, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

// --- [CONDUITS]

auto extents_of(const std::shared_ptr<State>& state) -> std::unique_ptr<CRhinoDisplayConduit>;

}
