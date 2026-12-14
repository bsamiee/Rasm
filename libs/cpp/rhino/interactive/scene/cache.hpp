#pragma once

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/core/status.hpp"
#include "rhino/interactive/lists.h"

namespace rasm::rhino::scene {

// --- [TYPES] ---------------------------------------------------------------------------

struct Clock : std::chrono::steady_clock {
    static auto after(time_point since, double seconds) noexcept -> time_point { return since + std::chrono::duration_cast<duration>(std::chrono::duration<double>{seconds}); }

    static auto elapsed(time_point since, time_point now) noexcept -> double { return std::chrono::duration<double>(std::max(now - since, duration::zero())).count(); }
};

enum class Claim : std::uint8_t {
    label,
    tick,
    readout,
    handle,
};

enum class Verdict : std::uint8_t {
    pending,
    accepted,
    refused,
};

enum class Depth : std::uint8_t {
    every,
    tested,
    front,
};

enum class Source : std::uint8_t {
    current,
    initial,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Rows;
struct List_snapshot;
struct Interaction;
struct List;
struct State;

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

struct Shaft {
    std::uint64_t digest;
    std::array<std::optional<ON_Xform>, 2> heads;
    std::optional<ON_Interval> span;
};

struct Dashes {
    std::uint64_t digest;
    std::vector<ON_Line> lines;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    std::optional<ON_NurbsCurve> nurbs{};
    ON_BoundingBox bounds{};
    std::optional<double> length{};
    CRhinoCacheHandle cache{};
    std::optional<Shaft> shaft{};
    std::optional<Dashes> dashes{};
    std::array<CRhinoCacheHandle, 2> head_caches{};
    std::array<ON_Arrowhead::arrow_type, 2> heads{};
    bool inked{};
};

struct Anchor {
    ON_2dPoint at;
    double angle{};
    ON_BoundingBox box;
};

struct Mark {
    Anchor anchor;
    double reach;
    double fade;
    std::uint32_t run;
};

struct Marks {
    std::vector<ON_Line> lines{};
    std::vector<Run> runs{};
    std::vector<Mark> labels{};
    std::vector<double> values{};
    std::uint64_t digest{};
};

struct Render_form {
    std::shared_ptr<const ON_Brep> form;
    ON_SHA1_Hash parameters;
};

struct Solid {
    std::unique_ptr<ON_Annotation, std::default_delete<ON_Object>> annotation{};
    std::shared_ptr<const ON_Brep> form{};
    std::vector<ON_NurbsCurve> edges{};
    CRhinoSubDDisplay subd{};
    CRhinoCacheHandle wires{};
    std::optional<CDisplayPipelineMaterial> material{};
    std::optional<Render_form> rendered{};
};

struct Scale {
    ON_Interval range;
    bool logarithmic{};
    ON_Interval reach = logarithmic ? ON_Interval{std::log(range[0]), std::log(range[1])} : range;

    auto fraction_of(double value) const -> double { return reach.NormalizedParameterAt(logarithmic ? std::log(value) : value); }

    auto value_at(double fraction) const -> std::optional<double> {
        const double at = reach.ParameterAt(fraction);
        return std::isnormal(reach.Length()) ? std::optional{logarithmic ? std::exp(at) : at} : std::nullopt;
    }
};

struct Track {
    std::shared_ptr<const ON_Curve> curve;
    Scale scale;
    bool by_length;
    bool closed;
};

struct Primitive_cache {
    std::vector<Stroke> strokes{};
    std::vector<Run> runs{};
    std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> fill{};
    std::unique_ptr<Solid> solid{};
    CRhinoCacheHandle filled{};
    std::optional<Track> track{};
    Marks marks{};
    ON_BoundingBox bounds{};
    std::optional<std::uint64_t> digest{};
};

// --- [EVALUATIONS]

struct Part_frame {
    ON_Xform xform;
    ON_Xform sized;
    ON_Xform inverse;
    ON_3dPoint origin{};
    ON_3dVector offset{};
    double rotation{};
    bool ahead{};
};

struct Placement : Part_frame {
    double shown{};
    double opacity{};
    std::uint32_t copies{};
    rasm_rhino_style_state state{};
    bool visible{};
};

struct Candidate {
    Anchor anchor;
    double depth{};
    std::uint32_t part{};
    std::uint32_t primitive{};
    std::uint32_t run{};
    std::int32_t priority{};
    Claim claim{};
    Verdict verdict{};
};

struct View {
    std::optional<const ON_Viewport&> viewport{};
    std::optional<const CRhinoDoc&> document{};
    ON_Xform camera;
    ON_Xform device;
    ON_Xform local;
    std::uint64_t projection{};
    ON_4iRect port{};
    double dpi;
    double point_size{};
    unsigned int serial{};
    bool dark{};
};

struct Frame {
    View view;
    Clock::time_point at;
    std::uint64_t list_revision;
    unsigned int serial;
};

struct Memo {
    double value;
    std::uint64_t revision;
};

struct Evaluation {
    std::vector<Memo> memos;
    std::vector<double> stack;
    std::vector<Placement> placements;
    std::vector<ON_Xform> cell_inverses;
    std::vector<Primitive_cache> built{};
    std::vector<Primitive_cache> ghosted{};
    std::vector<std::optional<Run>> readouts{};
    std::vector<Candidate> candidates{};
    std::vector<ON_3dPoint> points{};
    std::vector<double> components{};
    std::optional<Frame> frame{};
    std::optional<ON_BoundingBox> bounds{};
    ON_Xform screen{};
    Clock::time_point at{};
    std::uint64_t defined{};
    std::uint64_t digest{};
    std::uint64_t revision{};
    std::uint64_t sampled_revision{};
    std::uint64_t cell_revision{};
    std::uint64_t labeled_revision{};
    double dpi{};
    double point_size{};
    unsigned int viewport{};
    std::optional<unsigned int> labeled_frame{};
    std::optional<unsigned int> redraw_frame{};
    ON_SHA1_Hash formatting{};
    bool dark{};
    bool complete{};
    bool fading{};
};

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

struct View_canvas {
    ON_Xform prefix;
    ON_Xform device;
    std::reference_wrapper<const View> view;
};

class Reader {
public:
    // --- [LIFETIME]

    Reader(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], std::uint32_t part, Source source = Source::current) noexcept
        : list_{list}, evaluation_{evaluation}, part_{part}, source_{source} {}

    auto at(Source source) const noexcept -> Reader { return {list_, evaluation_, part_, source}; }

    auto at(std::uint32_t part) const noexcept -> Reader { return {list_, evaluation_, part, source_}; }

private:
    std::reference_wrapper<const List_snapshot> list_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::uint32_t part_;
    Source source_;

public:
    // --- [READING]

    auto list() const noexcept -> const List_snapshot& { return list_; }

    auto rows() const noexcept -> const Rows&;

    auto row() const noexcept -> const rasm_rhino_part&;

    auto evaluation() const noexcept -> Evaluation& { return evaluation_; }

    auto placement() const noexcept -> const Placement& { return evaluation().placements[part_]; }

    auto cache(std::uint32_t primitive) const noexcept -> Primitive_cache&;

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto source() const noexcept -> Source { return source_; }

    auto value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double;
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
    double selection_distance{};
    double selection_depth{};
    ON_3dPoint selection_point{};
};

struct Pick_sample {
    double distance{};
    double selection_depth{};
    std::optional<ON_3dPoint> point{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto mixed = []<typename Value>(std::uint64_t digest, const Value& value) static noexcept -> std::uint64_t
    requires std::is_trivially_copyable_v<Value> && (sizeof(Value) % sizeof(std::uint64_t) == 0U)
{
    return std::ranges::fold_left(std::bit_cast<std::array<std::uint64_t, sizeof(Value) / sizeof(std::uint64_t)>>(value), digest, [](std::uint64_t held, std::uint64_t word) static noexcept {
        return ankerl::unordered_dense::hash<std::tuple<std::uint64_t, std::uint64_t>>{}({held, word});
    });
};

inline constexpr auto pick_rank = [](const auto& pick) static noexcept { return std::pair{pick.distance, -pick.selection_depth}; };

inline constexpr auto nearer = [](const auto& left, const auto& right) static noexcept { return right && (!left || pick_rank(*right) < pick_rank(*left)) ? right : left; };

auto nearest_of(std::ranges::input_range auto&& elements, auto sample) {
    auto candidates = std::views::transform(elements, std::move(sample));
    return std::ranges::fold_left(candidates, std::ranges::range_value_t<decltype(candidates)>{}, nearer);
}

inline constexpr auto claim_of = [](const Candidate& held) static noexcept { return std::tuple{held.claim, held.part, held.primitive}; };

inline auto accepted_labels(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive) {
    return std::ranges::equal_range(reader.evaluation().candidates, std::tuple{Claim::label, reader.part(), primitive}, {}, claim_of)
           | std::views::filter([](const Candidate& held) static { return held.verdict == Verdict::accepted; });
}

inline auto with_opacity(ON_Color color, double opacity) -> ON_Color {
    color.SetFractionalAlpha(1.0 - ((1.0 - color.FractionAlpha()) * std::clamp(opacity, 0.0, 1.0)));
    return color;
}

inline auto visible(const ON_Color& color) -> bool { return color.FractionAlpha() < 1.0; }

inline auto painted(const ON_Color& color, double opacity) -> std::optional<ON_Color> {
    const ON_Color faded = with_opacity(color, opacity);
    return visible(faded) ? std::optional{faded} : std::nullopt;
}

template <std::ranges::forward_range Range>
auto filled(Range range) -> std::optional<Range> {
    return std::ranges::empty(range) ? std::nullopt : std::optional{std::move(range)};
}

inline auto shades(const CDisplayPipelineMaterial& material, const ON_Color& fill, const ON_Xform& model) -> bool {
    return visible(fill) && (material.m_FrontMaterial.m_textures.Count() == 0 || model.IsSimilarity() != 0);
}

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rasm_rhino_range;

auto is_selected(const Reader& reader, const Selection& selection) -> bool;

auto is_flat(const rasm_rhino_part& part) noexcept -> bool;

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool;

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool;

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values = {}) -> rasm_rhino_style_state;

auto record(List& list, std::uint32_t part, rasm_rhino_style_state from, rasm_rhino_style_state to, Clock::time_point now) -> void;

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View>;

auto projection_of(const Reader& reader, const ON_4iRect& view, const ON_4iRect& cell) -> ON_Viewport;

auto prefix_of(const rasm_rhino_part& part, const ON_4iRect& cell, double dpi) -> ON_Xform;

auto device_of(const ON_Viewport& projection, const ON_Xform& prefix) -> std::optional<ON_Xform>;

auto cell_device_of(const Reader& reader, const CRhinoViewport& viewport, std::optional<ON_4iRect> cell) -> std::optional<ON_Xform>;

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame;

auto copy_of(const Placement& placement, std::uint32_t copy) -> ON_Xform;

auto evaluation_for(List& list, unsigned int viewport, bool complete = false) -> Evaluation&;

auto fit_to_port(const List& list, Evaluation& evaluation, const Selection& selection, double dpi) -> bool;

auto refresh(List& list, Evaluation& evaluation [[clang::lifetimebound]], const View& view, Clock::time_point now) -> Evaluation&;

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation&;

auto frame_serial(const CRhinoDisplayPipeline& pipeline) -> unsigned int;

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::optional<Evaluation&>;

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

auto style_look_of(const List_snapshot& list, Evaluation& evaluation, std::uint32_t style, rasm_rhino_style_state state) -> Look;

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit>;

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection) -> std::optional<Hit>;

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox;

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox;

auto span_of(List& list, const CRhinoViewport& viewport, std::optional<ON_4iRect> port, std::uint32_t part) -> std::optional<double>;

// --- [PRIMITIVES]

auto document_of(const Evaluation& evaluation) -> std::optional<const CRhinoDoc&>;

auto object_of(std::optional<const CRhinoDoc&> document, const rasm_rhino_uuid& id) -> std::optional<const CRhinoObject&>;

auto snaps_of(const rasm_rhino_shape& shape) noexcept -> eRhSnapGeom;

auto image_box_of(const Reader& reader, const rasm_rhino_image& image, const ON_Xform& screen) -> ON_BoundingBox;

auto curve_of(const Reader& reader, rasm_rhino_range places, int degree, rasm_rhino_path_flags flags) -> std::unique_ptr<ON_Curve>;

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache&;

auto render_form(Solid& solid [[clang::lifetimebound]], CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&>;

auto draw(List& list, State& state, const Reader& reader, std::uint32_t primitive, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void;

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox;

auto pick_sample(
    const Reader& reader, std::uint32_t primitive, const CRhinoPickContext& world, const ON_Xform& placed, const std::optional<ON_Xform>& device, std::optional<ON_2dPoint> pointer, double pick_radius)
    -> std::optional<Pick_sample>;

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool;

auto snap_parts(const Reader& reader, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const ON_Xform& placed) -> bool;

}
