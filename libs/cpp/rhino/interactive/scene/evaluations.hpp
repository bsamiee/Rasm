#pragma once

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/pipelines.h"

namespace rhino::interactive::scene {

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows;
struct List_snapshot;
struct Interaction;
struct List;
struct Scene;
class Reader;

struct Clock : std::chrono::steady_clock {
    static auto after(time_point since, double seconds) noexcept -> time_point {
        const std::chrono::duration<double> span{seconds};
        return span < time_point::max() - since ? since + std::chrono::duration_cast<duration>(span) : time_point::max();
    }

    static auto elapsed(time_point since, time_point now) noexcept -> double { return std::chrono::duration<double>(std::max(now - since, duration::zero())).count(); }
};

enum class Occlusion : std::uint8_t { hidden, tested, front };

enum class Source : std::uint8_t { current, initial };

// --- [PRIMITIVES]

struct Shaft {
    std::array<float, 2> key;
    std::optional<ON_Interval> span;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    std::optional<ON_NurbsCurve> nurbs{};
    ON_BoundingBox bounds{};
    std::optional<double> length{};
    CRhinoCacheHandle cache{};
    std::optional<Shaft> shaft{};
    std::vector<ON_Line> segments{};
    ON_Interval segmented{ON_Interval::EmptyInterval};
    std::array<CRhinoCacheHandle, 2> head_caches{};
    std::array<ON_Arrowhead::arrow_type, 2> heads{};
    bool inked{};

    auto lines(ON_Interval span) -> std::span<const ON_Line>;
};

struct Major {
    double value;
    double index;
    std::optional<Run> run{};
};

struct Majors_key {
    Lettering lettering;
    std::array<double, 2> sizes{};
    std::uint32_t primitive{};
    std::uint32_t font{};

    auto operator==(const Majors_key&) const -> bool = default;
};

struct Lettered_majors {
    Majors_key key;
    std::vector<std::vector<Major>> graduations;
};

struct Mark {
    Anchor anchor;
    double reach;
    double fade;
    std::size_t graduation;
    std::size_t major;
};

struct Primitive_key {
    std::uint64_t defined;
    std::uint64_t values;
    std::uint32_t primitive;

    auto operator==(const Primitive_key&) const -> bool = default;
};

struct Marks_key {
    std::optional<Primitive_key> ruler;
    Majors_key majors;
    std::optional<ON_2dPoint> pointer;
    ON_Xform device;
    ON_4iRect port{};
    std::vector<ON_PlaneEquation> sections{};

    auto operator==(const Marks_key&) const -> bool = default;
};

struct Ruler_cell {
    std::array<ON_3dPoint, 4> corners;
    double along;
};

struct Ruler_station {
    double value;
    bool major;
};

struct Marks {
    std::optional<Marks_key> key{};
    std::optional<Lettered_majors> majors{};
    std::vector<ON_Line> lines{};
    std::vector<double> line_positions{};
    std::vector<bool> major{};
    std::vector<Ruler_cell> cells{};
    std::vector<Mark> labels{};
    std::optional<std::size_t> tick_graduation{};
    std::vector<Ruler_station> stations{};
};

struct Render_form {
    std::shared_ptr<const ON_Brep> form;
    ON_SHA1_Hash parameters;
};

struct Solid {
    std::unique_ptr<ON_Annotation, std::default_delete<ON_Object>> annotation{};
    std::shared_ptr<const ON_Brep> form{};
    std::vector<ON_NurbsCurve> edges{};
    std::unique_ptr<CRhinoObject> silhouette{};
    CRhinoSubDDisplay subd{};
    CRhinoCacheHandle wires{};
    std::optional<CDisplayPipelineMaterial> material{};
    std::optional<Render_form> rendered{};
};

struct Scale {
    ON_Interval range;
    rhino_scale_curve curve{};
    bool mirrored{};

    auto side_of(double value) const -> ON_Interval {
        const double low = range.Min();
        const double high = range.Max();
        return !mirrored ? range : low <= 0.0 ? ON_Interval{-high, high} : value < 0.0 ? ON_Interval{-high, -low} : ON_Interval{low, high};
    }

    auto warped(double value, bool inverse = false) const -> double {
        switch (curve.kind) {
        case rhino_scale_curve_kind_linear:
        case rhino_scale_curve_kind_periodic:
            return value;
        case rhino_scale_curve_kind_logarithmic:
            return inverse ? std::exp(value) : std::log(value);
        case rhino_scale_curve_kind_symmetric_logarithmic:
            return std::copysign(inverse ? curve.parameter * std::expm1(std::fabs(value)) : std::log1p(std::fabs(value) / curve.parameter), value);
        case rhino_scale_curve_kind_power:
            return std::copysign(std::pow(std::fabs(value), inverse ? 1.0 / curve.parameter : curve.parameter), value);
        }
        __builtin_verbose_trap("scene", "scale curve outside rhino_scale_curve_kind");
    }

    auto reach() const -> ON_Interval { return ON_Interval{warped(range[0]), warped(range[1])}; }

    auto fraction_of(double value) const -> double { return reach().NormalizedParameterAt(warped(value)); }

    auto value_at(double fraction) const -> std::optional<double> {
        const ON_Interval held = reach();
        return std::isnormal(held.Length()) ? std::optional{warped(held.ParameterAt(fraction), true)} : std::nullopt;
    }

    auto wrapped(double value) const -> double {
        const double period = curve.parameter;
        const ON_Interval side = side_of(value);
        return curve.kind == rhino_scale_curve_kind_periodic && std::isnormal(period) ? value - (period * std::floor((value - range.Min()) / period)) : std::clamp(value, side.Min(), side.Max());
    }
};

struct Rail_map {
    Scale input;
    ON_Interval output;

    auto fraction_of(double station) const -> std::optional<double>;
    auto station_at(double fraction) const -> std::optional<double>;
};

struct Track {
    std::shared_ptr<const ON_Curve> curve;
    Scale scale;
    std::vector<Rail_map> maps{};
    bool by_length;
    bool closed;

    auto fraction_of(double station) const -> std::optional<double>;
    auto station_at(double fraction) const -> std::optional<double>;
};

struct Track_key {
    std::uint64_t defined;
    std::uint64_t values;

    auto operator==(const Track_key&) const -> bool = default;
};

struct Rail_track {
    Track_key key;
    std::optional<Track> track;
};

struct Capture;

struct Primitive_cache {
    struct Gradient {
        ON_GradientType type;
        ON_SimpleArray<ON_ColorStop> stops;
        ON_3dPoint from;
        ON_3dPoint to;
        double repeat;
    };

    std::optional<Primitive_key> key{};
    std::vector<Stroke> strokes{};
    std::optional<Text> text{};
    std::unique_ptr<ON_Hatch, std::default_delete<ON_Object>> fill{};
    std::optional<Gradient> gradient{};
    std::unique_ptr<ON_HatchPattern> hatch{};
    std::unique_ptr<Solid> solid{};
    CRhinoCacheHandle filled{};
    Marks marks{};
    std::shared_ptr<Capture> capture{};
    ON_BoundingBox bounds{};
    ON_3dPoint anchor{ON_3dPoint::UnsetPoint};
    std::optional<ON_2dVector> image_half{};

    auto image_box(const ON_Xform& screen, double dpi) const -> ON_BoundingBox;
};

struct Trace {
    std::span<const ON_Line> lines;
    ON_Interval fraction{ON_Interval::ZeroToOne};
    std::optional<ON_Color> ink{};
    std::optional<const Primitive_cache::Gradient&> gradient{};
    std::optional<ON_Color> halo{};
};

// --- [EVALUATIONS]

struct Part_frame {
    ON_Xform xform;
    ON_Xform sized;
    ON_Xform inverse;
    ON_3dPoint origin{};
    ON_3dVector offset{};
    double rotation{};
    double point{};
    bool ahead{};

    auto placed(std::uint32_t copy) const -> ON_Xform;

    auto origin_at(std::uint32_t copy) const -> ON_3dPoint { return copy == 0U ? origin : sized * ON_3dPoint{static_cast<double>(copy) * offset}; }
};

struct Placement {
    double shown{};
    double opacity{};
    double entry{1.0};
    Part_frame frame;
    std::uint32_t copies{};
    rhino_style_state state{};
    rhino_style_state previous_state{};
    bool visible{};
    bool crowded{};
    bool seen{true};
    bool fits{};
};

struct Projection {
    ON_Xform camera;
    std::optional<ON_Xform> clip{};

    auto operator==(const Projection&) const -> bool = default;
};

struct View {
    std::optional<ON_Viewport> viewport{};
    unsigned int document{};
    ON_UUID id{};
    Projection projection;
    ON_Xform device;
    ON_Xform local;
    ON_4iRect port{};
    double dpi;
    double point_size{};
    unsigned int serial{};
    bool dark{};

    auto matches(const View& other) const -> bool;
};

struct Frame {
    Clock::time_point at;
    unsigned int serial;
    unsigned int pipeline{};
    ON_Xform model{ON_Xform::IdentityTransformation};
    std::vector<ON_PlaneEquation> sections{};
};

struct Memo {
    double value;
    std::uint64_t revision;
};

struct Values_key {
    Lettering lettering;
    std::uint64_t revision{};
    Clock::rep tick{};
    std::array<double, 2> sizes{};

    auto operator==(const Values_key&) const -> bool = default;
};

struct Label_key {
    std::uint64_t refreshes;
    ON_Xform model;
    std::vector<ON_PlaneEquation> sections{};

    auto operator==(const Label_key&) const -> bool = default;
};

struct Label_slot {
    std::reference_wrapper<Candidate> candidate;
    rhino_handle list;
    std::optional<const Rows&> rows{};
};

struct Panel_footprint {
    ON_BoundingBox box;
    std::array<double, 4> corners;
    rhino_handle list;
    std::uint32_t part;

    auto overlaps(ON_BoundingBox other) const -> bool;
};

struct Dash {
    std::span<const double> lengths{};
    std::span<const double> previous{};
    double transition{1.0};

    template <std::floating_point Length = float>
    auto pixels(double dpi) const {
        const bool continuous = previous.empty() || lengths.empty() || previous.size() == lengths.size();
        const double progress = std::min(std::max(transition, 0.0), 1.0);
        const auto from = progress < 1.0 && continuous ? previous : lengths;
        const auto to = continuous && progress > 0.0 ? lengths : from;
        return std::views::indices(std::max(from.size(), to.size())) | std::views::transform([from, to, progress, dpi](std::size_t index) {
            return static_cast<Length>(dpi * std::lerp(from.empty() ? 0.0 : from[index], to.empty() ? 0.0 : to[index], progress));
        });
    }
};

struct Look {
    std::reference_wrapper<const rhino_style> row;
    ON_Color fill;
    ON_Color stroke;
    ON_Color ink;
    ON_Color halo;
    double width;
    double opacity;
    double extent;
    double inner;
    std::array<double, 4> corners;
    double font_size;
    double dpi;
    double halo_width;
    Dash dash{};
};

struct Staged {
    Look look;
    std::span<const Occlusion> passes;
    std::uint32_t part;
    bool passive;
};

struct Index_hash {
    using is_avalanching = void;

    static auto operator()(const std::array<std::uint32_t, 2>& parts) noexcept -> std::uint64_t { return ankerl::unordered_dense::hash<std::uint64_t>{}(std::bit_cast<std::uint64_t>(parts)); }

    static auto operator()(const Candidate_key& key) noexcept -> std::uint64_t {
        return ankerl::unordered_dense::hash<std::tuple<std::uint64_t, std::uint64_t>>{}(
            {(std::uint64_t{std::to_underlying(key.claim)} << 32U) | key.part, (std::uint64_t{key.primitive} << 32U) | key.run});
    }
};

struct Surface_depth {
    double distance;
    std::uint32_t primitive;

    auto operator<=>(const Surface_depth&) const -> std::partial_ordering = default;
};

struct Aperture_batch {
    std::vector<rhino_display_aperture> rows;
    std::vector<rhino_display_aperture_vertex> vertices;
    rhino_pipeline_stage_flags stage;
    unsigned int channel;
};

struct Evaluation {
    struct Standing {
        ON_2dPoint at;
        double depth;
        double radius;
        std::uint32_t part;
        std::uint32_t rank;
        bool waits;
    };

    Clock::time_point at{};
    std::uint64_t refreshes{};
    std::uint64_t revision{1U};
    std::uint64_t sampled_revision{};
    double dpi{};
    std::size_t read_level{};
    std::shared_ptr<const List_snapshot> prepared{};
    std::shared_ptr<const List_snapshot> published{};
    std::vector<Memo> memos{};
    std::vector<double> stack{};
    std::vector<Placement> placements{};
    std::vector<Standing> standings{};
    std::vector<Primitive_cache> built{};
    std::vector<Primitive_cache> ghosted{};
    std::vector<Surface_depth> surface_order{};
    std::vector<Staged> staged{};
    std::vector<std::array<std::optional<Rail_track>, magic_enum::enum_count<Source>()>> tracks{};
    std::vector<std::optional<Text>> readouts{};
    std::vector<Candidate> candidates{};
    std::vector<Cover> covers{};
    std::vector<Aperture_batch> apertures{};
    std::vector<ON_3dPoint> points{};
    std::vector<double> components{};
    std::optional<ON_BoundingBox> bounds{};
    ankerl::unordered_dense::set<std::array<std::uint32_t, 2>, Index_hash> taken{};
    ankerl::unordered_dense::map<Candidate_key, std::uint32_t, Index_hash> chosen{};
    std::optional<Values_key> refreshed{};
    ON_Xform screen{};
    ON_Xform unproject{};
    std::optional<Label_key> labeled{};
    std::optional<Frame> frame{};
    Part_frame ghost{};
    View view{};
    unsigned int viewport{};
    std::optional<unsigned int> sighted{};
    bool dark{};
    bool complete{};
    bool fading{};
    bool measuring{};

    auto accepted_choices() const -> std::optional<decltype(chosen)> {
        const auto accepted = [&] {
            decltype(chosen) options;
            std::ranges::for_each(candidates | std::views::filter([](const Candidate& candidate) static { return candidate.verdict == Verdict::accepted; }),
                [&](const Candidate& candidate) { std::ranges::for_each(candidate.chosen, [&](std::uint32_t option) { options.insert_or_assign(candidate_key_of(candidate), option); }); });
            return options;
        };
        return candidates.empty() ? std::nullopt : std::optional{accepted()};
    }

    auto choices() const -> decltype(chosen) { return accepted_choices().value_or(chosen); }

    auto remember() -> void {
        std::ranges::for_each(accepted_choices(), [this](decltype(chosen)& options) { chosen = std::move(options); });
        candidates.clear();
    }
};

class Reader {
public:
    Reader(const List_snapshot& list [[clang::lifetimebound]], Evaluation& evaluation [[clang::lifetimebound]], std::uint32_t part, Source source = Source::current) noexcept;

    auto at(Source source) const noexcept -> Reader { return {list_, evaluation_, part_, source}; }

    auto at(std::uint32_t part) const noexcept -> Reader { return {list_, evaluation_, part, source_}; }

    auto list() const noexcept -> const List_snapshot& { return list_; }

    auto rows() const noexcept -> const Rows&;

    auto row() const noexcept -> const rhino_part&;

    auto pointer() const noexcept [[clang::nonallocating]] -> std::optional<ON_2dPoint>;

    auto evaluation() const noexcept -> Evaluation& { return evaluation_; }

    auto placement() const noexcept -> const Placement& { return evaluation().placements[part_]; }

    auto cache(std::uint32_t primitive) const noexcept -> Primitive_cache&;

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto source() const noexcept -> Source { return source_; }

    auto value(std::uint32_t component) const noexcept [[clang::nonallocating]] -> double;

private:
    std::reference_wrapper<const List_snapshot> list_;
    std::reference_wrapper<Evaluation> evaluation_;
    std::uint32_t part_;
    Source source_;
};

// --- [PICKING]

enum class Depth : std::uint8_t { every, tested, front };

struct Selection {
    std::optional<std::uint32_t> inputs{};
    std::span<const std::uint32_t> culled{};
    std::optional<rhino_range> parts{};
    Depth depth{};
    bool responsive{};
    bool preview{};
};

struct Aperture_map {
    ON_Triangle device;
    std::array<ON_2dPoint, 3> source;
    std::array<double, 3> reciprocal_w;
    std::uint32_t primitive;

    auto at(ON_2dPoint local_device) const -> std::optional<ON_2dPoint>;
};

struct Hit {
    double distance;
    double depth;
    double selection_distance{};
    double selection_depth{};
    ON_3dPoint origin;
    ON_3dPoint selection_point{};
    std::optional<ON_2dPoint> surface{};
    std::uint32_t part;
    ON_COMPONENT_INDEX component{};
    bool background{};
    bool passive{};
    std::uint32_t priority{std::numeric_limits<std::uint32_t>::max()};
    std::uint64_t identity{};
    std::optional<ON_2dPoint> source{};
    std::optional<ON_3dPoint> contact_world{};
    std::optional<Aperture_map> aperture{};
};

struct Copy_pick {
    std::reference_wrapper<const CRhinoPickContext> world;
    ON_Xform placed;
    std::optional<std::optional<CRhinoPickContext>> moved{};

    auto local() -> std::optional<const CRhinoPickContext&>;
};

struct Pick_sample {
    double distance{};
    double selection_depth{};
    std::optional<ON_3dPoint> point{};
    std::optional<ON_2dPoint> surface{};
    ON_COMPONENT_INDEX component{};
    bool background{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Built, typename Key>
auto current(std::optional<Built>& held [[clang::lifetimebound]], const Key& key, std::invocable<const Key&> auto build) -> Built& {
    return held && held->key == key ? *held : held.emplace(key, std::invoke(std::move(build), key));
}

inline auto mixed(std::uint64_t digest, std::uint64_t word) noexcept -> std::uint64_t { return ankerl::unordered_dense::hash<std::tuple<std::uint64_t, std::uint64_t>>{}({digest, word}); }

// --- [EVALUATIONS]

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View>;

auto document_of(const View& view) -> std::optional<const CRhinoDoc&>;

auto evaluation_for(List& list, unsigned int viewport, bool complete = false) -> Evaluation&;

auto prepare(List& list, const View& view, Clock::time_point now) -> Evaluation&;

auto output_pass(const CRhinoDisplayPipeline& pipeline) -> bool;

auto prepare_frame(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&>;

auto prepare_bounds(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> std::optional<Evaluation&>;

auto publish(List& list, Evaluation& evaluation) -> void;

auto take(const List_snapshot& list, Evaluation& evaluation, const View& view) -> void;

auto sight(const List& list, Evaluation& evaluation, CRhinoDisplayPipeline& pipeline) -> void;

auto evaluation_of(List& list [[clang::lifetimebound]], const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> Evaluation&;

auto viewless(List& list [[clang::lifetimebound]], Clock::time_point now) -> Evaluation&;

auto shown_in(List& list, const CRhinoViewport& viewport, std::optional<Clock::time_point> unseen = std::nullopt) -> std::optional<Evaluation&>;

// --- [STATES]

inline auto belongs_to(const rhino_part& part, const ON_UUID& view) -> bool {
    const auto viewport = std::bit_cast<ON_UUID>(part.viewport);
    return ON_UuidIsNil(viewport) || viewport == view;
}

auto parts_of(const List_snapshot& list, const Selection& selection) noexcept -> rhino_range;

auto is_selected(const Reader& reader, const Selection& selection) -> bool;

auto is_disabled(const List_snapshot& list, std::uint32_t part) -> bool;

auto engaged(const Reader& reader) -> bool;

auto approached(const List_snapshot& list, Evaluation& evaluation, const ON_2dPoint& pointer) -> bool;

auto state_of(const List_snapshot& list, std::uint32_t part, const Interaction& interaction, std::span<const double> values = {}) -> rhino_style_state;

auto record(List& list, std::uint32_t part, rhino_style_state from, rhino_style_state to, Clock::time_point now) -> void;

auto progress(const rhino_transition& transition, double duration, Clock::time_point since, Clock::time_point now) -> std::optional<double>;

auto span_of(const rhino_transition& transition) -> double;

auto entry_of(const Reader& reader, const rhino_style& row, rhino_style_state state, Clock::time_point now) -> std::optional<double>;

auto show(const Reader& reader, const View& view, Clock::time_point now) -> void;

auto is_animating(const List_snapshot& list, const Evaluation& evaluation, Clock::time_point now) -> bool;

// --- [MOTIONS]

auto evaluate(const Reader& reader, const rhino_scalar& scalar) noexcept [[clang::nonallocating]] -> double;

auto place_of(const Reader& reader, const rhino_place& place) -> ON_3dPoint;

auto frame_at(const Reader& reader, const rhino_plane& axes, const rhino_place& origin) -> ON_Plane;

auto station_maps(const Reader& reader, const rhino_rail& rail) -> std::vector<Rail_map>;

auto motion_value_of(const Reader& reader, const rhino_motion& motion, std::size_t index, double value) -> double;

auto station_of(const Reader& reader, const rhino_motion& motion) -> ON_Plane;

auto pull_of(const Reader& reader) -> ON_2dVector;

auto motion_of(const Reader& reader, const rhino_motion& motion, std::span<const double> values) -> ON_Xform;

auto framing_of(const Reader& reader) -> ON_Xform;

auto part_frame_of(const Reader& reader, const View& view) -> Part_frame;

auto sight_alignment(const Reader& reader, const ON_3dVector& axis) -> std::optional<double>;

auto faces_eye(const Reader& reader) -> bool;

// --- [LOOKS]

inline auto with_opacity(ON_Color color, double opacity) -> ON_Color {
    color.SetFractionalAlpha(1.0 - ((1.0 - color.FractionAlpha()) * std::clamp(opacity, 0.0, 1.0)));
    return color;
}

inline auto lerp(const ON_Color& from, const ON_Color& to, double time) -> ON_Color {
    ON_4fColor blended{from};
    blended.BlendTo(static_cast<float>(time), ON_4fColor{to});
    return static_cast<ON_Color>(blended);
}

inline auto visible(const ON_Color& color) -> bool { return color.FractionAlpha() < 1.0; }

inline auto painted(const ON_Color& color, double opacity) -> std::optional<ON_Color> {
    const ON_Color faded = with_opacity(color, opacity);
    return visible(faded) ? std::optional{faded} : std::nullopt;
}

inline auto shades(const CDisplayPipelineMaterial& material, const ON_Color& fill, const ON_Xform& model) -> bool {
    return visible(fill) && (material.m_FrontMaterial.m_textures.Count() == 0 || model.IsSimilarity() != 0);
}

auto color_at(const Reader& reader, rhino_range components, rhino_color color) -> ON_Color;

auto look_of(const Reader& reader, Clock::time_point now) -> Look;

auto look_with(const Reader& reader, std::uint32_t style, rhino_style_state state, Clock::time_point now) -> Look;

auto readout_look_of(const Reader& reader, Clock::time_point now) -> Look;

auto fade(Look look, double opacity) -> Look;

auto style_look_of(const List_snapshot& list, Evaluation& evaluation, std::uint32_t style, rhino_style_state state) -> Look;

// --- [PLACEMENT]

inline auto accepted(const Reader& reader [[clang::lifetimebound]], std::uint32_t primitive, Claim claim) {
    const Evaluation& evaluation = reader.evaluation();
    const bool drawn = reader.source() == Source::current && evaluation.labeled && evaluation.labeled->refreshes == evaluation.refreshes;
    return std::ranges::equal_range(evaluation.candidates, std::tuple{claim, reader.part(), primitive}, {}, claim_of)
           | std::views::filter([drawn](const Candidate& held) { return drawn && held.verdict == Verdict::accepted; });
}

auto resolve_candidates(std::span<Label_slot> board, std::span<const Cover> covers, std::span<const Panel_footprint> panels, const View& view) -> void;

// --- [PRIMITIVES]

auto object_of(std::optional<const CRhinoDoc&> document, const rhino_uuid& id) -> std::optional<const CRhinoObject&>;

auto snaps_of(const rhino_shape& shape) noexcept -> eRhSnapGeom;

auto curve_of(const Reader& reader, const rhino_rail& rail) -> std::shared_ptr<const ON_Curve>;

auto build(const Reader& reader, std::uint32_t primitive) -> const Primitive_cache&;

auto render_form(Solid& solid [[clang::lifetimebound]], CRhinoCacheHandle& filled, std::optional<const CRhinoDoc&> document) -> std::optional<const ON_Brep&>;

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> bool;

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> bool;

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> bool;

auto draw_stroke(Scene& state, const Trace& trace, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> bool;

auto draw(Scene& state,
    const Reader& reader,
    std::uint32_t primitive,
    std::uint32_t copy,
    const Look& look,
    Occlusion occlusion,
    const View& view,
    CRhinoDisplayPipeline& pipeline,
    std::optional<const List&> live) -> bool;

auto draw(CRhinoDisplayPipeline& pipeline, std::span<const ON_3dPoint> points, const Look& look) -> void;

// --- [BOUNDS]

inline constexpr auto united = [](ON_BoundingBox box, const ON_BoundingBox& next) static {
    box.Union(next);
    return box;
};

auto bounds_of(const Reader& reader, std::uint32_t primitive) -> ON_BoundingBox;

auto bounds_of(List& list, std::optional<const CRhinoViewport&> viewport, Clock::time_point now) -> ON_BoundingBox;

auto bounds_of(List& list, const CRhinoDisplayPipeline& pipeline, Clock::time_point now) -> ON_BoundingBox;

auto span_of(List& list, const CRhinoViewport& viewport, std::uint32_t part, Clock::time_point now) -> std::optional<double>;

// --- [PICKING]

inline constexpr values::Overloaded pick_rank{
    [](const Hit& hit) static noexcept { return std::tuple{hit.background, hit.passive, hit.priority, hit.distance, hit.depth, hit.identity}; },
    [](const Pick_sample& sample) static noexcept { return std::tuple{sample.background, sample.distance, -sample.selection_depth}; }
};

inline constexpr auto nearer = [](const auto& left, const auto& right) static noexcept { return right && (!left || pick_rank(*right) < pick_rank(*left)) ? right : left; };

auto nearest_of(std::ranges::input_range auto&& elements, auto sample) {
    auto candidates = std::views::transform(std::forward<decltype(elements)>(elements), std::move(sample));
    return std::ranges::fold_left(candidates, std::ranges::range_value_t<decltype(candidates)>{}, nearer);
}

auto enclosed(const Reader& reader, const CRhinoPickContext& context) -> std::vector<ON_COMPONENT_INDEX>;

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, Clock::time_point now) -> std::optional<Hit>;

auto pick_published(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, Clock::time_point now) -> std::optional<Hit>;

auto aperture_sample(const rhino_display_aperture& row, std::span<const rhino_display_aperture_vertex> polygon, ON_2dPoint pointer, const ON_Viewport& camera) -> std::optional<Hit>;

auto aperture_hit(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection) -> std::optional<Hit>;

auto aperture_admitted(List& list, const CRhinoViewport& viewport, std::uint32_t part) -> bool;

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection, Clock::time_point now) -> std::optional<Hit>;

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int;

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool;

}
