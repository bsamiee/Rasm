#pragma once

#include <algorithm>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/overloaded.hpp"
#include "rhino/widgets/styles/transitions.hpp"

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
    std::optional<ON_2dPoint> source{};
    std::optional<ON_Xform> pictured{};
    ON_COMPONENT_INDEX component{};
    bool background{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr data::outcomes::Overloaded pick_rank{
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

auto pick(List& list, const CRhinoPickContext& context, const Selection& selection, Clock::time_point now) -> std::optional<Hit>;

auto pick(const CRhinoObject& object, List& list, const CRhinoPickContext& context, const Selection& selection, CRhinoObjRefArray& picked, Clock::time_point now) -> int;

auto pick_published(List& list, const CRhinoViewport& viewport, ON_2dPoint pointer, const Selection& selection, Clock::time_point now) -> std::optional<Hit>;

}
