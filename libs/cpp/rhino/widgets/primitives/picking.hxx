#pragma once

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/lists/evaluations.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct List;
class Reader;
struct Selection;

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
    std::optional<ON_Xform> pictured{};

    auto precedes(const Hit& other) const noexcept -> bool {
        constexpr auto rank = [](const Hit& hit) static { return std::tuple{hit.background, hit.passive, hit.priority, hit.distance, hit.depth, hit.identity}; };
        return rank(*this) < rank(other);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto nearer = [](const auto& left, const auto& right) static noexcept { return right && (!left || right->precedes(*left)) ? right : left; };

auto nearest_of(std::ranges::input_range auto&& elements, auto sample) {
    auto hits = std::forward<decltype(elements)>(elements) | std::views::transform(std::move(sample)) | std::views::join;
    return std::ranges::fold_left_first(hits, [](const auto& left, const auto& right) static { return right.precedes(left) ? right : left; });
}

auto enclosed(const Reader& reader, const CRhinoPickContext& context) -> std::vector<ON_COMPONENT_INDEX>;

auto pick(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, Clock::time_point now, View_source source = View_source::sampled) -> std::optional<Hit>;

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection, Clock::time_point now) -> std::optional<Hit>;

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int;

auto snap(List& list, const CRhinoObject& object, const CRhinoSnapContext& context, CRhinoSnapEvent& event, const Selection& selection, Clock::time_point now) -> bool;

}
