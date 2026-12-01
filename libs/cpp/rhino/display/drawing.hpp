#pragma once

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "rhino/display/drawing.h"
#include "rhino/display/state.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [TYPES] ---------------------------------------------------------------------------

using Clock = std::chrono::steady_clock;

enum class Depth : std::uint8_t {
    Every,
    Tested,
    Front,
};

class Host {
public:
    Host() = default;
    Host(const Host&) = delete("a host owns the SDK object drawing its list");
    Host(Host&&) = delete("a host owns the SDK object drawing its list");
    auto operator=(const Host&) -> Host& = delete("a host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("a host owns the SDK object drawing its list");
    virtual ~Host() = default;

    [[nodiscard]] virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    [[nodiscard]] virtual auto extends(const CRhinoViewport& viewport) const -> bool = 0;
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
    std::vector<RasmRhinoReadingRun> readings;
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
    std::vector<std::uint32_t> order;
    std::vector<std::vector<std::uint32_t>> reads;
    std::size_t stack;
    double refresh;
    double scale;
    RasmRhinoRange singular;
    RasmRhinoRange plural;
    RasmRhinoPresenceFlags presence;
    std::uint32_t alternate;
    bool dark;
};

// --- [VALUES]

struct Value {
    double current;
    double initial;
    double requested;
    double from;
    Clock::time_point changed;
    RasmRhinoTransition transition;
};

struct Interaction {
    std::optional<std::uint32_t> hovered;
    std::optional<std::uint32_t> pressed;
    std::optional<std::uint32_t> focused;
    std::uint32_t modifiers;
    bool faulted;
};

struct Change {
    Clock::time_point at;
    RasmRhinoStyleState from;
    RasmRhinoStyleState to;
};

// --- [BUILDS]

struct Run {
    ON_wString text;
    std::reference_wrapper<const ON_Font> font;
    std::vector<ON_2dPoint> positions;
    ON_2dPoint min;
    ON_2dPoint max;
    double height;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    CRhinoCacheHandle cache;
    ON_Color color;
};

struct Built {
    std::vector<Stroke> strokes;
    std::vector<Run> runs;
    std::optional<ON_Hatch> fill;
    CRhinoCacheHandle filled;
    std::uint64_t digest;
};

struct Mark {
    ON_2dPoint at;
    double angle;
    double fade;
    std::uint32_t run;
};

struct Marks {
    std::vector<ON_Line> lines;
    std::vector<Run> runs;
    std::vector<Mark> labels;
    std::vector<double> values;
    std::uint64_t digest;
};

// --- [EVALUATIONS]

struct Placement {
    ON_Xform xform;
    ON_Xform sized;
    ON_3dPoint origin;
    ON_3dVector offset;
    double turn;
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
    bool accepted;
};

struct Evaluation {
    std::vector<double> results;
    std::vector<std::uint64_t> stamps;
    std::vector<double> stack;
    std::vector<Placement> placements;
    std::vector<Marks> marks;
    std::vector<Candidate> candidates;
    ON_SHA1_Hash projection;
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
    float dash_on;
    float dash_off;
};

// --- [SELECTIONS]

struct Selection {
    std::optional<ON_4iRect> port;
    RasmRhinoRange parts;
    std::uint32_t inputs;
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
    std::vector<Built> built;
    std::vector<Evaluation> evaluations;
    std::flat_map<std::uint64_t, Image> images;
    std::vector<std::unique_ptr<Host>> hosts;
    std::optional<Rows> pending;
    Interaction interaction;
    std::uint64_t revision;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TEXT]

constexpr auto key_of(RasmRhinoRange range) noexcept -> std::uint64_t { return range.count == 0U ? std::uint64_t{0} : (std::uint64_t{range.first} << 32U) | range.count; }

inline auto text_of(const Rows& rows [[clang::lifetimebound]], RasmRhinoRange range) -> const ON_wString& { return rows.strings.find(key_of(range))->second; }

// --- [LOOKS]

inline auto faded(ON_Color color, double opacity) -> ON_Color {
    color.SetFractionalAlpha(1.0 - ((1.0 - color.FractionAlpha()) * std::clamp(opacity, 0.0, 1.0)));
    return color;
}

inline auto visible(const ON_Color& color) -> bool { return color.FractionAlpha() < 1.0; }

// --- [DECODING]

auto decode(const RasmRhinoDisplayList& face, std::optional<const Rows&> prior) -> std::expected<Rows, Refusal>;

auto define(List& list, Rows rows, Clock::time_point now) -> void;

auto release(State& state, RasmRhinoHandle handle) -> std::expected<void, Refusal>;

// --- [PARTS]

auto evaluate(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoScalar& scalar) noexcept [[clang::nonallocating]] -> double;

auto paint_of(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoPaint& paint) noexcept [[clang::nonallocating]] -> ON_Color;

auto evaluation_of(List& list, CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation&;

auto look_of(const List& list, Evaluation& evaluation, std::uint32_t part, Clock::time_point now) -> Look;

auto ease(List& list, std::uint32_t first, std::span<const double> values, const RasmRhinoTransition& transition, Clock::time_point now) -> std::expected<void, Refusal>;

auto track(List& list, std::uint32_t component, double current, double requested) noexcept -> void;

auto hold(List& list) noexcept -> void;

auto restore(List& list) noexcept -> void;

auto enter(List& list, const Interaction& next, Clock::time_point now) -> void;

auto draw(List& list, State& state, CRhinoDisplayPipeline& pipeline, const Selection& selection) -> void;

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit>;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport) -> ON_BoundingBox;

// --- [PRIMITIVES]

auto build(const List& list, Evaluation& evaluation, std::uint32_t primitive, Built& built) -> void;

auto draw(List& list, State& state, Evaluation& evaluation, std::uint32_t primitive, const Look& look, CRhinoDisplayPipeline& pipeline) -> void;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void;

auto bounds_of(const List& list, Evaluation& evaluation, std::uint32_t primitive) -> ON_BoundingBox;

auto distance_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoViewport& viewport, ON_2dPoint pointer) -> std::optional<double>;

auto snap(const List& list, Evaluation& evaluation, std::uint32_t primitive, const CRhinoSnapContext& context, CRhinoSnapEvent& event) -> bool;

// --- [RULERS]

auto sample(const List& list, Evaluation& evaluation, std::uint32_t part, const RasmRhinoRail& rail, std::span<const double> values, std::span<ON_3dPoint> points, std::span<ON_3dVector> tangents)
    -> void;

auto marks_of(const List& list, Evaluation& evaluation, std::uint32_t primitive, const Look& look, CRhinoDisplayPipeline& pipeline) -> const Marks&;

auto format(const List& list, const RasmRhinoFormat& format, double value, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto reading_of(const List& list, Evaluation& evaluation, std::uint32_t part, RasmRhinoRange readings, std::optional<const CRhinoDoc&> document) -> ON_wString;

auto measure(ON_wString text, const ON_Font& font, double height, float tracking) -> Run;

// --- [PANELS]

auto fill(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto outline(CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> void;

auto shade(State& state, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle, const Look& look) -> std::expected<void, Refusal>;

auto write(CRhinoDisplayPipeline& pipeline, const Run& run, ON_2dPoint at, double angle, const Look& look) -> std::expected<void, Refusal>;

auto blit(List& list, State& state, std::uint32_t primitive, CRhinoDisplayPipeline& pipeline, const ON_4fRect& rectangle) -> std::expected<void, Refusal>;

// --- [CONDUITS]

auto extents_of(const std::shared_ptr<State>& state) -> std::unique_ptr<CRhinoDisplayConduit>;

}
