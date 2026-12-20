#pragma once

#include <algorithm>
#include <array>
#include <optional>
#include <ranges>
#include <span>

#include "rhino/interactive/scene/evaluations.hpp"

namespace rhino::interactive::scene {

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

inline auto pixel_length(const Look& look, double length) -> float { return static_cast<float>(length * look.dpi); }

}
