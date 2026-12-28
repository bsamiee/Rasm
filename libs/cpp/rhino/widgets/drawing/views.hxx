#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/errors.hxx"
#include "rhino/viewport/passes.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "styles.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
struct Scene;
struct Selection;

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
    ON_4iRect drawn{};
    double dpi;
    double point_size{};
    unsigned int serial{};
    bool dark{};

    auto matches(const View& other) const -> bool;
};

struct Draw_pass {
    std::reference_wrapper<Scene> scene;
    std::reference_wrapper<const View> view;
    std::reference_wrapper<CRhinoDisplayPipeline> pipeline;
    viewport::Depth_test::Shown shown{viewport::Depth_test::Shown::always};
    std::optional<const List&> live{};
};

struct Frame {
    Clock::time_point at;
    unsigned int serial;
    unsigned int pipeline{};
    ON_Xform model{ON_Xform::IdentityTransformation};
    std::vector<ON_PlaneEquation> sections{};
};

enum class Layer_order : std::uint8_t { pictures, passive, active };

struct Staged {
    Resolved_style style;
    std::span<const viewport::Depth_test::Shown> passes;
    std::uint32_t part;
    Layer_order layer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Point>
auto valid(const Point& point) -> std::optional<Point> {
    return point.IsValid() ? std::optional{point} : std::nullopt;
}

inline auto projected(const ON_Xform& screen, const ON_3dPoint& point) -> std::optional<ON_3dPoint> {
    const ON_4dPoint homogeneous = screen * ON_4dPoint{point};
    return point.IsValid() && homogeneous.w > 0.0 ? valid(ON_3dPoint{homogeneous}) : std::nullopt;
}

inline auto screen_point(const ON_Xform& screen, const ON_3dPoint& point) -> std::optional<ON_2dPoint> {
    return projected(screen, point).transform([](const ON_3dPoint& at) static { return ON_2dPoint{at}; });
}

inline auto rooted(const View& view, const ON_3dPoint& point) -> ON_3dPoint {
    return screen_point(view.device, point).transform([&](const ON_2dPoint& at) { return ON_3dPoint{at.x, at.y, -(view.projection.camera * point).z}; }).value_or(ON_3dPoint::UnsetPoint);
}

inline auto clip_planes(const CRhinoDisplayPipeline& pipeline, std::optional<const ON_Xform&> world_to_local = std::nullopt) -> ON_SimpleArray<ON_PlaneEquation> {
    const auto* const engine = pipeline.Engine();
    return engine != nullptr && engine->UseClipPlanes() ? engine->GetEnabledClipPlanes(world_to_local ? &*world_to_local : nullptr) : ON_SimpleArray<ON_PlaneEquation>{};
}

inline auto clip_interval(const ON_Xform& world_to_clip, const ON_Line& line, std::span<const ON_PlaneEquation> planes = {}) -> std::optional<ON_Interval> {
    const ON_4dPoint first = world_to_clip * ON_4dPoint{line.from};
    const ON_4dPoint last = world_to_clip * ON_4dPoint{line.to};
    const std::array depths{std::array{first.w - first.z, last.w - last.z}, std::array{first.w + first.z, last.w + last.z}};
    const auto restrict = [](std::optional<ON_Interval> interval, const std::array<double, 2>& distances) static {
        const auto [from, to] = distances;
        const auto crossing = [=] { return from / (from - to); };
        return interval.and_then([&](const ON_Interval& span) -> std::optional<ON_Interval> {
            return from >= 0.0 && to >= 0.0 ? interval
                   : from < 0.0 && to < 0.0
                       ? std::nullopt
                       : valid(ON_Interval{from < 0.0 ? std::max(span[0], crossing()) : span[0], to < 0.0 ? std::min(span[1], crossing()) : span[1]}).and_then([](const ON_Interval& inside) static {
                             return inside.IsIncreasing() ? std::optional{inside} : std::nullopt;
                         });
        });
    };
    const auto cut = [&](const ON_PlaneEquation& plane) { return std::array{-plane.ValueAt(line.from), -plane.ValueAt(line.to)}; };
    const auto start = first.IsValid() && last.IsValid() ? std::optional{ON_Interval::ZeroToOne} : std::nullopt;
    return std::ranges::fold_left(std::views::concat(depths, planes | std::views::transform(cut)), start, restrict);
}

inline auto screen_line(const ON_Xform& screen, const ON_Line& line, const std::optional<ON_Xform>& clip = std::nullopt) -> std::optional<ON_Line> {
    const auto span = clip.transform([&](const ON_Xform& projection) { return clip_interval(projection, line); }).value_or(ON_Interval::ZeroToOne);
    return span.and_then([&](const ON_Interval& inside) {
        return screen_point(screen, line.PointAt(inside[0])).and_then([&](const ON_2dPoint& from) {
            return screen_point(screen, line.PointAt(inside[1])).transform([&from](const ON_2dPoint& to) { return ON_Line{ON_3dPoint{from}, ON_3dPoint{to}}; });
        });
    });
}

inline auto crossing_of(const ON_Line& line, const ON_Plane& plane) -> std::optional<ON_3dPoint> {
    double along = 0.0;
    return ON_Intersect(line, plane, &along) && ON_Interval::ZeroToOne.Includes(along) ? std::optional{line.PointAt(along)} : std::nullopt;
}

// --- [OVERLAPS]

template <std::predicate<std::size_t> Goes_on>
auto visit_overlaps(const ON_RTree& tree, const ON_BoundingBox& box, Goes_on goes_on) -> void {
    tree.Search2d(box.m_min, box.m_max, [](void* context, ON__INT_PTR id) { return std::invoke(*static_cast<Goes_on*>(context), static_cast<std::size_t>(id)); }, &goes_on);
}

auto any_overlap(const ON_RTree& tree, const ON_BoundingBox& box, std::predicate<std::size_t> auto holds) -> bool {
    bool met = false;
    visit_overlaps(tree, box, [&](std::size_t index) {
        met = std::invoke(holds, index);
        return !met;
    });
    return met;
}

// --- [EVALUATIONS]

auto view_of(const CRhinoDisplayPipeline& pipeline) -> std::optional<View>;

auto document_of(const View& view) -> std::optional<const CRhinoDoc&>;

auto screen_pipeline_of(const CRhinoViewport& viewport [[clang::lifetimebound]]) -> std::optional<CRhinoDisplayPipeline&>;

// --- [COORDINATES]

auto view_in(const View& view, const ON_Xform& model) -> View;

inline auto dpi_of(const CRhinoDisplayPipeline& pipeline) -> double { return static_cast<double>(pipeline.DpiScale()); }

auto rectangle_of(const ON_BoundingBox& box) -> ON_4fRect;

auto pixels_of(std::array<double, 4> edges) -> std::optional<ON_4iRect>;

auto pixels_of(const ON_4fRect& rectangle) -> ON_4iRect;

auto screen_rate(const ON_Xform& device, const ON_3dPoint& point, const ON_3dPoint& screen, const ON_3dVector& direction) -> ON_2dVector;

// --- [READOUTS]

auto room_of(const View& view, double margin = 0.0) -> ON_BoundingBox;

// --- [DRAWING]

auto passes_of(bool always_in_front, const rhino_style& row) noexcept -> std::span<const viewport::Depth_test::Shown>;

auto draw(List& list, Scene& state, CRhinoDisplayPipeline& pipeline, const Selection& selection, Clock::time_point now) -> std::expected<void, values::Rhino_error>;

}
