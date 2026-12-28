#include "candidates.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "lettering.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists/rows.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Panel_footprint::overlaps(ON_BoundingBox other) const -> bool {
    other.m_min.z = 0.0;
    other.m_max.z = 0.0;
    const auto meets = [&] {
        const ON_3dVector extent = box.Diagonal();
        const double limit = 0.5 * std::min(extent.x, extent.y);
        const std::array tips{box.m_min, ON_3dPoint{box.m_max.x, box.m_min.y, 0.0}, box.m_max, ON_3dPoint{box.m_min.x, box.m_max.y, 0.0}};
        const std::array inward{ON_3dVector{1.0, 1.0, 0.0}, ON_3dVector{-1.0, 1.0, 0.0}, ON_3dVector{-1.0, -1.0, 0.0}, ON_3dVector{1.0, -1.0, 0.0}};
        return std::ranges::none_of(std::views::zip(tips, inward, corners), [&](const auto& corner) {
            const auto& [tip, inside, radius] = corner;
            const double r = std::clamp(radius, 0.0, limit);
            const ON_3dPoint center = tip + r * inside;
            const ON_3dPoint near = other.ClosestPoint(center);
            const ON_3dVector offset = near - center;
            const bool in_corner = offset.x * inside.x <= 0.0 && offset.y * inside.y <= 0.0;
            return in_corner && std::hypot(offset.x, offset.y) > r;
        });
    };
    return other.Intersection(box) && meets();
}

auto resolve_candidates(std::span<Label_slot> board, std::span<const Cover> covers, std::span<const Panel_footprint> panels, const View& view) -> void {
    struct Priced {
        double cost;
        std::uint32_t option;
        bool blocked;
        bool obstructed;
    };

    const ON_BoundingBox room = room_of(view);
    ON_RTree taken;
    ON_RTree strokes;
    ON_RTree obstacles;
    std::ranges::for_each(indices_of(panels), [&](std::uint32_t index) {
        const auto& box = panels[index].box;
        obstacles.Insert2d(box.m_min, box.m_max, static_cast<int>(index));
    });
    std::ranges::for_each(indices_of(covers), [&](std::uint32_t index) {
        const ON_BoundingBox box = covers[index].line.BoundingBox();
        strokes.Insert2d(box.m_min, box.m_max, static_cast<int>(index));
    });
    const auto search = [](const ON_RTree& tree, const ON_BoundingBox& box, auto visit) static {
        tree.Search2d(box.m_min, box.m_max, [](void* context, ON__INT_PTR id) { return std::invoke(*static_cast<decltype(visit)*>(context), static_cast<std::size_t>(id)); }, &visit);
    };
    const auto clear = [&](const ON_BoundingBox& box) {
        bool met = false;
        search(taken, box, [&met](std::size_t) {
            met = true;
            return false;
        });
        return !met;
    };
    const auto covered = [&](const ON_BoundingBox& box) {
        double cost = 0.0;
        search(strokes, box, [&](std::size_t index) {
            const Cover& cover = covers[index];
            double from = 0.0;
            double to = 0.0;
            ON_3dPoint point;
            const bool met = box.GetClosestPoint(cover.line, point, &from, &to) == 3;
            cost += met ? cover.weight * cover.line.Length() * (to - from) : 0.0;
            return true;
        });
        return cost / view.dpi;
    };
    const auto blocked = [&](const ON_BoundingBox& box) { return !room.Includes(box) || !clear(box); };
    const auto place = [&](const Label_slot& slot) {
        Candidate& candidate = slot.candidate;
        const auto menu = slot.rows.and_then([&](const Rows& rows) { return rows.facts[candidate.part].menu; });
        const auto owns = [&](const Panel_footprint& panel) {
            return panel.part == candidate.part
                   || (menu && (panel.part == *menu || (slot.rows->facts[panel.part].menu == menu && slot.rows->parts[panel.part].group == slot.rows->parts[candidate.part].group)));
        };
        const auto obstructed = [&](const ON_BoundingBox& box) {
            bool met = false;
            search(obstacles, box, [&](std::size_t index) {
                const auto& panel = panels[index];
                met = (panel.list != slot.list || !owns(panel)) && panel.overlaps(box);
                return !met;
            });
            return met;
        };
        const auto price = [&](std::uint32_t index) {
            const Option& option = candidate.options[index];
            const auto& box = option.anchor.box;
            return box.IsValid() && std::isfinite(option.cost) ? Priced{.cost = option.cost + covered(box), .option = index, .blocked = blocked(box), .obstructed = obstructed(box)}
                                                               : Priced{.cost = std::numeric_limits<double>::infinity(), .option = index, .blocked = true, .obstructed = true};
        };
        const auto affordable = [&](double cost) { return std::isfinite(cost) && cost <= candidate.most; };
        const auto choose = [&] {
            const Priced best = std::ranges::min(indices_of(candidate.options) | std::views::transform(price), {}, [&](const Priced& option) {
                const auto& box = candidate.options[option.option].anchor.box;
                const double retained = candidate.chosen == option.option && box.IsValid() ? box.Diagonal().y / view.dpi : 0.0;
                return std::tuple{!std::isfinite(option.cost), option.obstructed, option.blocked, !candidate.stands && !affordable(option.cost), option.cost - retained};
            });
            candidate.anchor = candidate.options[best.option].anchor;
            candidate.chosen = best.option;
            return !best.obstructed && (candidate.stands ? std::isfinite(best.cost) && !room.IsDisjoint(candidate.anchor.box) : !best.blocked && affordable(best.cost));
        };
        const bool takes =
            candidate.options.empty() ? !obstructed(candidate.anchor.box) && (candidate.stands || (!blocked(candidate.anchor.box) && affordable(covered(candidate.anchor.box)))) : choose();
        candidate.verdict = takes && taken.Insert2d(candidate.anchor.box.m_min, candidate.anchor.box.m_max, 0) ? Verdict::accepted : Verdict::refused;
        auto& fields = candidate.anchor.fields;
        std::ranges::for_each(indices_of(fields), [&](std::uint32_t index) {
            fields[index].candidate = candidate_key_of(candidate);
            fields[index].occurrence = index;
        });
        std::erase_if(fields, [&](Field& field) { return !field.box.Intersection(room); });
    };
    std::ranges::stable_sort(board, {}, [](const Label_slot& slot) static {
        const Candidate& candidate = slot.candidate;
        return std::tuple{candidate.claim != Claim::handle, !candidate.stands, -std::int64_t{candidate.priority}, candidate.depth, candidate.part, candidate.primitive, candidate.run};
    });
    std::ranges::for_each(board, place);
}

}
