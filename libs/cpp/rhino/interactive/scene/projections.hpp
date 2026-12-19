#pragma once

#include <optional>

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

inline auto screen_line(const ON_Xform& screen, const ON_Line& line) -> std::optional<ON_Line> {
    return screen_point(screen, line.from).and_then([&](const ON_2dPoint& from) {
        return screen_point(screen, line.to).transform([&from](const ON_2dPoint& to) { return ON_Line{ON_3dPoint{from}, ON_3dPoint{to}}; });
    });
}

inline auto crossing_of(const ON_Line& line, const ON_Plane& plane) -> std::optional<ON_3dPoint> {
    double along = 0.0;
    return ON_Intersect(line, plane, &along) && ON_Interval::ZeroToOne.Includes(along) ? std::optional{line.PointAt(along)} : std::nullopt;
}

inline auto pixel_length(const Look& look, double length) -> float { return static_cast<float>(length * look.dpi); }

}
