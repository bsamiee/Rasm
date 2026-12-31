#include "paths.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.hxx"

namespace {

using data::outcomes::borrowed;
using graphics::shading::Vector3;

// --- [TYPES] ---------------------------------------------------------------------------

struct Quadratic {
    Vector3 start;
    Vector3 control;
    Vector3 end;

    auto length() const -> double;
};

struct Box {
    static constexpr float far = std::numeric_limits<float>::infinity();
    simd_float4 low{far, far, far, far};
    simd_float4 high{-far, -far, -far, 0.0F};

    static auto of(const field_tree_leaf& leaf) -> Box {
        const auto at = [](packed_float3 place, float width) static { return simd_make_float4(place.x, place.y, place.z, width); };
        const auto start = at(leaf.start, leaf.widths.x);
        const auto control = at(leaf.control, leaf.widths.x);
        const auto end = at(leaf.end, leaf.widths.y);
        return {.low = simd_min(simd_min(start, control), end), .high = simd_max(simd_max(start, control), end)};
    }

    auto joined(const Box& other) const -> Box { return {.low = simd_min(low, other.low), .high = simd_max(high, other.high)}; }
};

struct Paths {
    struct Link {
        std::uint32_t root{};
        std::uint32_t contour{};
        std::uint32_t before = field_none;
        std::uint32_t after = field_none;
    };

    std::span<const field_waypoint> rows;
    std::vector<Link> links;
    bool closed{};

    explicit Paths(std::span<const field_waypoint> waypoints [[clang::lifetimebound]]);

    auto indices() const -> decltype(std::views::indices(std::uint32_t{})) { return std::views::indices(static_cast<std::uint32_t>(rows.size())); }

    auto place(std::uint32_t row) const -> Vector3 { return Vector3::of(rows[row].position); }

    auto chord(std::uint32_t row) const -> Vector3 { return place(row) - place(rows[row].from); }

    auto ends(std::uint32_t joint, std::uint32_t onward) const -> std::array<Vector3, 2>;
    auto turn(std::uint32_t joint, std::uint32_t onward) const -> double;

    auto halves(std::uint32_t row) const -> std::array<Quadratic, 2> {
        const auto start = place(rows[row].from);
        const auto end = place(row);
        const auto span = end - start;
        const auto third = span.length() / 3.0;
        const auto leaving = third * ends(rows[row].from, row)[1];
        const auto arriving = third * ends(row, links[row].after)[0];
        const auto middle = 0.5 * (start + end) + 0.375 * (leaving - arriving);
        return {
            Quadratic{.start = start, .control = start + 0.03125 * (21.0 * leaving - 3.0 * arriving + 2.0 * span), .end = middle},
            Quadratic{.start = middle, .control = end - 0.03125 * (21.0 * arriving - 3.0 * leaving + 2.0 * span), .end = end}
        };
    }
};

struct Bends {
    field_branch_bends held;
    std::uint32_t field;

    explicit Bends(const field_branch_bends& bends)
        : held{bends}, field{shading_seed_hashed(bends.seed)} {}

    auto halvings() const -> std::uint32_t { return std::min(held.depth, 12U); }

    auto draw(std::uint32_t row, std::uint32_t node, std::uint32_t use) const -> float {
        const auto root = shading_mixed_word(shading_mixed_word(shading_mixed_word(field ^ row) ^ node) ^ use);
        const auto drift = std::isfinite(held.drift) ? held.drift : 0.0F;
        const auto knot = std::floor(drift);
        const auto share = drift - knot;
        const auto first = static_cast<std::uint32_t>(static_cast<std::int64_t>(std::fmod(knot, 0x1p32F)));
        const auto drawn = [root](std::uint32_t place) { return std::ldexp(static_cast<float>(shading_mixed_word(root ^ place) >> 8U), -23) - 1.0F; };
        return std::lerp(drawn(first), drawn(first + 1U), share * share * (3.0F - 2.0F * share));
    }

    auto sway(std::uint32_t row, std::uint32_t node, std::uint32_t side) const -> double {
        return std::ranges::fold_left(std::views::indices(halvings()), std::pair{0.0, held.displacement}, [&](std::pair<double, float> state, std::uint32_t halving) {
            const auto [sum, scale] = state;
            const auto half = 1U << (halvings() - halving - 1U);
            const auto middle = node / (2U * half) * (2U * half) + half;
            const auto near = 1.0F - std::abs(static_cast<float>(node) - static_cast<float>(middle)) / static_cast<float>(half);
            return std::pair{sum + double{near * scale * draw(row, middle, side)}, scale * held.roughness};
        }).first;
    }

    auto aside(Vector3 way) const -> std::array<Vector3, 2>;
    auto turned(Vector3 heading, double turn, double around) const -> Vector3;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto unit(Vector3 way) -> Vector3 {
    const auto length = way.length();
    return length > 0.0 ? way / length : Vector3{};
}

auto mixed(Vector3 from, Vector3 to, double share) -> Vector3 { return from + share * (to - from); }

auto Quadratic::length() const -> double {
    constexpr std::array gauss{std::pair{0.0, 0.5688888888888889}, std::pair{0.5384693101056831, 0.4786286704993665}, std::pair{0.9061798459386640, 0.2369268850561891}};
    const auto speed = [this](double at) { return mixed(control - start, end - control, at).length(); };
    return std::ranges::fold_left(gauss, 0.0, [&](double sum, const auto& node) {
        const auto [reach, weight] = node;
        return sum + weight * (reach > 0.0 ? speed(0.5 - 0.5 * reach) + speed(0.5 + 0.5 * reach) : speed(0.5));
    });
}

auto joined(std::span<const field_waypoint> rows, std::uint32_t row) -> bool { return rows[row].from < row; }

// --- [TREE]

auto layout_of(std::uint32_t leaves, std::uint32_t waypoints, float seam) -> field_tree {
    const auto levels = leaves > 0U ? std::max((static_cast<std::uint32_t>(std::bit_width(leaves - 1U)) + 1U) / 2U, 1U) : 0U;
    return std::ranges::fold_left(std::views::indices(levels),
        field_tree{.leaf_count = leaves, .node_count = 0U, .level_count = levels, .waypoint_count = waypoints, .seam = seam, .first_node = {}},
        [leaves](field_tree held, std::uint32_t level) {
            std::span{held.first_node}[level] = held.node_count;
            held.node_count += ((leaves - 1U) >> (2U * (level + 1U))) + 1U;
            return held;
        });
}

auto tree_bytes(std::size_t leaves, std::size_t waypoints) -> std::size_t {
    const auto nodes = [&] { return std::size_t{layout_of(static_cast<std::uint32_t>(leaves), 0U, 0.0F).node_count}; };
    return leaves > field_tree_leaf_limit
               ? 0UZ
               : sizeof(field_tree) + nodes() * sizeof(field_tree_node) + leaves * sizeof(field_tree_leaf) + waypoints * (sizeof(field_waypoint) + sizeof(field_path_extent));
}

auto spread(std::uint64_t cell) -> std::uint64_t {
    constexpr std::array steps{
        std::pair{32U, 0x1F00000000FFFFULL}, std::pair{16U, 0x1F0000FF0000FFULL}, std::pair{8U, 0x100F00F00F00F00FULL}, std::pair{4U, 0x10C30C30C30C30C3ULL}, std::pair{2U, 0x1249249249249249ULL}
    };
    return std::ranges::fold_left(steps, cell, [](std::uint64_t held, const auto& step) static { return (held | (held << step.first)) & step.second; });
}

auto along_curve(std::span<const Box> hulls) {
    constexpr auto cells = 0x1p21;
    const auto pieces = std::views::indices(hulls.size() / 2UZ);
    const auto whole = std::ranges::fold_left(hulls.first(2UZ * pieces.size()), Box{}, &Box::joined);
    const auto code = [&](const Box& box) {
        return std::ranges::fold_left(std::views::indices(3UZ), std::uint64_t{}, [&](std::uint64_t held, std::size_t axis) {
            const auto low = double{whole.low[axis]};
            const auto extent = double{whole.high[axis]} - low;
            const auto share = extent > 0.0 ? (0.5 * (double{box.low[axis]} + double{box.high[axis]}) - low) / extent : 0.0;
            return held | (spread(static_cast<std::uint64_t>(std::clamp(share * cells, 0.0, cells - 1.0))) << axis);
        });
    };
    auto codes = pieces | std::views::transform([&](std::size_t piece) {
        const auto first = 2UZ * piece;
        return std::pair{code(hulls[first].joined(hulls[first + 1UZ])), first};
    }) | std::ranges::to<std::vector>();
    std::ranges::sort(codes);
    return std::move(codes) | std::views::values;
}

auto node_over(const auto& children, std::size_t node, field_tree_node& target) -> Box {
    std::array<Box, field_tree_children> held{};
    std::ranges::copy(children | std::views::drop(static_cast<std::ptrdiff_t>(node * field_tree_children)) | std::views::take(field_tree_children), held.begin());
    const auto lanes = [&](auto value) { return packed_float4{value(held[0]), value(held[1]), value(held[2]), value(held[3])}; };
    const auto axis = [&](std::size_t lane, auto bound) { return lanes([lane, bound](const Box& box) { return (box.*bound)[lane]; }); };
    target = {
        .low = {axis(0UZ, &Box::low), axis(1UZ, &Box::low), axis(2UZ, &Box::low)},
        .high = {axis(0UZ, &Box::high), axis(1UZ, &Box::high), axis(2UZ, &Box::high)},
        .width = lanes([](const Box& box) static { return box.high.w; })
    };
    return std::ranges::fold_left(held, Box{}, &Box::joined);
}

template <typename Item, typename Held>
auto beyond(std::span<Held> held, std::size_t count) noexcept -> std::span<Item> {
    return borrowed(static_cast<Item*>(__builtin_assume_aligned(held.last(0).data(), alignof(Item))), count);
}

auto write_tree(std::span<const field_tree_leaf> leaves, std::span<const field_waypoint> waypoints, std::span<const field_path_extent> extents, float seam, field_tree& tree) -> void {
    tree = layout_of(static_cast<std::uint32_t>(leaves.size()), static_cast<std::uint32_t>(waypoints.size()), seam);
    const auto nodes = beyond<field_tree_node>(std::span{&tree, 1UZ}, tree.node_count);
    const auto ordered = beyond<field_tree_leaf>(nodes, leaves.size());
    const auto rows = beyond<field_waypoint>(ordered, waypoints.size());
    const auto hulls = leaves | std::views::transform(Box::of) | std::ranges::to<std::vector>();
    const auto order = along_curve(hulls);
    const auto indices = std::views::indices(leaves.size())
                         | std::views::transform([&](std::size_t index) { return index / 2UZ < order.size() ? order[static_cast<std::ptrdiff_t>(index / 2UZ)] + index % 2UZ : index; });
    std::ranges::transform(indices, ordered.begin(), [&](std::size_t index) { return leaves[index]; });
    std::ranges::copy(waypoints, rows.begin());
    std::ranges::copy(extents, beyond<field_path_extent>(rows, extents.size()).begin());
    const auto count = [](std::size_t children) static { return (children + field_tree_children - 1UZ) / field_tree_children; };
    std::vector<Box> parents(count(indices.size()));
    const auto level = [&](const auto& children, std::size_t first) {
        const auto size = count(children.size());
        std::ranges::for_each(std::views::indices(size), [&](std::size_t node) { parents[node] = node_over(children, node, nodes[first + node]); });
        parents.resize(size);
    };
    level(indices | std::views::transform([&](std::size_t index) { return hulls[index]; }), 0UZ);
    std::ranges::for_each(std::span{tree.first_node}.first(tree.level_count) | std::views::drop(1), [&](std::uint32_t first) { level(std::span{parents}, first); });
}

// --- [PATHS]

Paths::Paths(std::span<const field_waypoint> waypoints [[clang::lifetimebound]])
    : rows{waypoints} {
    links.reserve(rows.size());
    std::uint32_t begun{};
    std::ranges::for_each(indices(), [&](std::uint32_t row) {
        const auto extended = [&] {
            auto& parent = links[rows[row].from];
            parent.after = std::min(parent.after, row);
            return Link{.root = parent.root, .contour = parent.contour, .before = row};
        };
        links.push_back(joined(rows, row) ? extended() : Link{.root = row, .contour = begun++});
    });
    const auto closes = [&](std::uint32_t row) {
        const auto& end = links[row];
        const auto& start = links[end.root];
        return end.root != row && end.after == field_none && start.before == field_none && start.after != row && (place(row) - place(end.root)).length() == 0.0;
    };
    std::ranges::for_each(indices() | std::views::filter(closes), [&](std::uint32_t row) {
        auto& start = links[links[row].root];
        start.before = row;
        links[row].after = start.after;
        closed = true;
    });
}

auto Paths::ends(std::uint32_t joint, std::uint32_t onward) const -> std::array<Vector3, 2> {
    const auto arriving = links[joint].before;
    const auto from = arriving != field_none ? chord(arriving) : Vector3{};
    const auto to = onward != field_none ? chord(onward) : Vector3{};
    const std::array straight{unit(from), unit(to)};
    const auto through = unit(to.length() * straight[0] + from.length() * straight[1]);
    const auto smooth = arriving != field_none && onward != field_none && onward == links[joint].after ? static_cast<double>(rows[joint].smoothness) : 0.0;
    return {mixed(straight[0], through, smooth), mixed(straight[1], through, smooth)};
}

auto Paths::turn(std::uint32_t joint, std::uint32_t onward) const -> double {
    const auto [in, out] = ends(joint, onward);
    const auto across = in.cross(out);
    const auto facing = unit(Vector3::of(rows[joint].facing));
    return links[joint].before == field_none || onward == field_none ? 0.0 : std::atan2(facing.dot(facing) == 0.0 ? across.length() : across.dot(facing), in.dot(out));
}

auto extents_of(const Paths& paths, std::span<const double> along, double corner) -> std::vector<field_path_extent> {
    struct Turn {
        double along;
        double angle;
    };

    constexpr auto away = std::numeric_limits<double>::infinity();
    std::vector<double> farthest(along.begin(), along.end());
    constexpr Turn first{.along = -away, .angle = 0.0};
    constexpr Turn last{.along = away, .angle = 0.0};
    std::vector<Turn> behind(along.size(), first);
    std::vector<Turn> ahead(along.size(), last);
    const auto runs = [&](std::uint32_t row) { return joined(paths.rows, row); };
    const auto met = [&](std::uint32_t joint, std::uint32_t onward, double at, const Turn& other) -> Turn {
        const auto angle = paths.turn(joint, onward);
        return angle != 0.0 && std::abs(angle) >= corner ? Turn{.along = at, .angle = angle} : other;
    };
    std::ranges::for_each(paths.indices() | std::views::reverse | std::views::filter(runs), [&](std::uint32_t row) {
        auto& earlier = farthest[paths.rows[row].from];
        earlier = std::max(earlier, farthest[row]);
    });
    std::ranges::for_each(std::views::indices(paths.closed ? 2 : 1), [&](int) {
        std::ranges::for_each(paths.indices() | std::views::filter(runs), [&](std::uint32_t row) {
            const auto from = paths.rows[row].from;
            const auto arriving = paths.links[from].before;
            const Turn wrapped = arriving == field_none ? first : arriving == from ? behind[from] : Turn{.along = behind[arriving].along - along[arriving], .angle = behind[arriving].angle};
            behind[row] = met(from, row, along[from], wrapped);
        });
        std::ranges::for_each(paths.indices() | std::views::reverse | std::views::filter(runs), [&](std::uint32_t row) {
            const auto next = paths.links[row].after;
            const Turn wrapped = next == field_none ? last : next > row ? ahead[next] : Turn{.along = ahead[next].along + along[row], .angle = ahead[next].angle};
            ahead[row] = met(row, next, along[row], wrapped);
        });
    });
    const auto pack = [](Turn t) static -> packed_float2 { return {static_cast<float>(t.along), static_cast<float>(t.angle)}; };
    return paths.indices()
           | std::views::transform([&](std::uint32_t row) { return field_path_extent{.length = static_cast<float>(farthest[row]), .before = pack(behind[row]), .after = pack(ahead[row])}; })
           | std::ranges::to<std::vector>();
}

auto joined_count(std::span<const field_waypoint> rows) -> std::size_t {
    return static_cast<std::size_t>(std::ranges::count_if(std::views::indices(static_cast<std::uint32_t>(rows.size())), [rows](std::uint32_t row) { return joined(rows, row); }));
}

// --- [BRANCHES]

auto Bends::aside(Vector3 way) const -> std::array<Vector3, 2> {
    const auto along = unit(way);
    const auto facing = Vector3::of(held.facing);
    const auto free = facing.dot(facing) == 0.0;
    const auto least = std::abs(along.x) < 0.6 ? Vector3{.x = 1.0, .y = 0.0, .z = 0.0} : Vector3{.x = 0.0, .y = 1.0, .z = 0.0};
    const auto first = unit((free ? least : facing).cross(along));
    return {first, free ? along.cross(first) : Vector3{}};
}

auto Bends::turned(Vector3 heading, double turn, double around) const -> Vector3 {
    const auto [first, second] = aside(heading);
    const auto side = second.dot(second) > 0.0 ? std::cos(around) * first + std::sin(around) * second : first;
    return std::cos(turn) * unit(heading) + std::sin(turn) * side;
}

auto standing_at(std::span<const field_branch_station> given, float time) -> std::vector<field_branch_station> {
    std::vector<field_branch_station> rows;
    std::vector<std::uint32_t> numbers(given.size());
    const auto stands = [&](std::size_t row) {
        const auto& to = given[row];
        const bool came = to.arrival <= time;
        return to.parent == 0U ? came : to.parent <= row && numbers[to.parent - 1U] > 0U && (came || given[to.parent - 1U].arrival < time);
    };
    std::ranges::for_each(std::views::indices(given.size()) | std::views::filter(stands), [&](std::size_t row) {
        const auto& to = given[row];
        const bool starts = to.parent == 0U;
        const auto& from = starts ? to : given[to.parent - 1U];
        const bool came = to.arrival <= time;
        const auto share = came ? 1.0F : (time - from.arrival) / (to.arrival - from.arrival);
        rows.push_back(
            {.position = came ? to.position : mixed(Vector3::of(from.position), Vector3::of(to.position), double{share}).packed(),
                .radius = std::lerp(from.radius, to.radius, share),
                .distance = std::lerp(from.distance, to.distance, share),
                .arrival = std::min(to.arrival, time),
                .parent = starts ? 0U : numbers[to.parent - 1U],
                .order = to.order});
        numbers[row] = static_cast<std::uint32_t>(rows.size());
    });
    return rows;
}

auto thicken(std::span<field_branch_station> rows, const field_branch_girth& girth) -> void {
    const auto power = double{girth.power};
    std::vector<double> joined(rows.size());
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::reverse, [&](std::size_t row) {
        auto& station = rows[row];
        const auto from = station.parent > 0U ? station.parent - 1UZ : row;
        station.radius = joined[row] > 0.0 ? std::min(static_cast<float>(std::pow(joined[row], 1.0 / power)), girth.widest) : girth.tip;
        joined[from] += std::pow(double{station.radius} + (double{girth.thickening} * (double{station.distance} - double{rows[from].distance})), power);
    });
}

}

// --- [INTERFACE]

float field_branch_draw(const field_branch_bends* _Nonnull const bends, const uint32_t row, const uint32_t node, const uint32_t use) noexcept { return Bends{*bends}.draw(row, node, use); }

packed_float3 field_branch_turned(const field_branch_bends* _Nonnull const bends, const packed_float3 heading, const float turn, const float around) noexcept {
    return Bends{*bends}.turned(Vector3::of(heading), double{turn}, double{around}).packed();
}

size_t field_branches_bend(const field_branch_station* _Nullable const stations [[clang::noescape]],
    const size_t count,
    const field_branch_bends* _Nonnull const bends,
    field_branch_station* _Nullable const bent [[clang::noescape]],
    const size_t capacity) noexcept {
    const auto given = borrowed(stations, std::in_range<std::uint32_t>(count) ? count : 0UZ);
    const Bends shape{*bends};
    const auto pieces = [&](const field_branch_station& station) { return station.parent > 0U ? 1UZ << shape.halvings() : 1UZ; };
    const auto needed = std::ranges::fold_left(std::views::indices(given.size()), 0UZ, [&](std::size_t sum, std::size_t index) {
        return given[index].parent <= index ? std::saturating_add(sum, pieces(given[index])) : std::numeric_limits<std::size_t>::max();
    });
    const auto total = std::in_range<std::uint32_t>(needed) ? needed : 0UZ;
    const auto rows = borrowed(bent, total <= capacity ? total : 0UZ);
    const auto writing = rows.empty() ? 0UZ : given.size();
    std::vector<std::size_t> last(rows.empty() ? 0UZ : writing + 1UZ);
    std::ranges::for_each(std::views::indices(writing), [&](std::size_t row) {
        const auto& to = given[row];
        const auto parts = pieces(to);
        const auto first = last[row];
        last[row + 1UZ] = first + parts;
        const auto before = last[to.parent];
        const auto from = to.parent > 0U ? rows[before - 1U] : to;
        const auto way = Vector3::of(to.position) - Vector3::of(from.position);
        const auto [left, up] = shape.aside(way);
        const auto number = static_cast<std::uint32_t>(row);
        std::ranges::for_each(std::views::indices(parts), [&](std::size_t piece) {
            const auto node = static_cast<std::uint32_t>(piece + 1UZ);
            const auto share = static_cast<float>(node) / static_cast<float>(parts);
            const auto displaced = [&] {
                const auto strayed = way.length() * (shape.sway(number, node, 0U) * left + shape.sway(number, node, 1U) * up);
                return (Vector3::of(from.position) + double{share} * way + strayed).packed();
            };
            const auto position = node == parts ? to.position : displaced();
            const auto& behind = piece == 0UZ ? from : rows[first + piece - 1UZ];
            rows[first + piece] = {
                .position = position,
                .radius = std::lerp(from.radius, to.radius, share),
                .distance = to.parent > 0U ? behind.distance + static_cast<float>((Vector3::of(position) - Vector3::of(behind.position)).length()) : to.distance,
                .arrival = std::lerp(from.arrival, to.arrival, share),
                .parent = static_cast<std::uint32_t>(piece > 0UZ ? first + piece : before),
                .order = to.order
            };
        });
    });
    return total;
}

size_t field_branches_trim(const field_branch_station* _Nullable const stations [[clang::noescape]],
    const size_t count,
    const float time,
    const field_branch_girth* _Nullable const girth,
    field_branch_station* _Nullable const trimmed [[clang::noescape]],
    const size_t capacity) noexcept {
    auto rows = standing_at(borrowed(stations, std::in_range<std::uint32_t>(count) ? count : 0UZ), time);
    std::ranges::for_each(borrowed(girth, 1UZ), [&](const field_branch_girth& asked) { thicken(rows, asked); });
    const auto room = borrowed(trimmed, rows.size() <= capacity ? rows.size() : 0UZ);
    std::ranges::copy(std::span{rows}.first(room.size()), room.begin());
    return rows.size();
}

size_t field_tree_size(const field_waypoint* _Nullable const waypoints [[clang::noescape]], const uint32_t count) noexcept {
    const auto rows = borrowed(waypoints, count);
    return rows.size() == count ? tree_bytes(2UZ * joined_count(rows), count) : 0UZ;
}

void field_tree_write(const field_waypoint* _Nullable const waypoints [[clang::noescape]], const uint32_t count, const float corner, field_tree* _Nonnull const tree) noexcept {
    constexpr auto rounding = 0x1p-20F;
    const auto rows = borrowed(waypoints, count);
    const auto size = 2UZ * joined_count(rows);
    const Paths paths{size <= field_tree_leaf_limit ? rows : rows.first(0UZ)};
    std::vector<double> along(paths.rows.size());
    std::vector<field_tree_leaf> leaves;
    leaves.reserve(paths.rows.empty() ? 0UZ : size);
    std::ranges::for_each(paths.indices() | std::views::filter([&](std::uint32_t row) { return joined(paths.rows, row); }), [&](std::uint32_t row) {
        const auto& to = paths.rows[row];
        const auto& from = paths.rows[to.from];
        const auto halves = paths.halves(row);
        const auto first = halves[0].length();
        const auto whole = first + halves[1].length();
        const auto share = whole > 0.0 ? static_cast<float>(first / whole) : 0.5F;
        const auto start = along[to.from];
        const auto leaf = [&](const Quadratic& piece, packed_float2 shares, double entered, double left) {
            const auto width = [&](float at) { return std::lerp(from.width, to.width, at); };
            return field_tree_leaf{
                .start = piece.start.packed(),
                .start_along = static_cast<float>(entered),
                .control = piece.control.packed(),
                .end_along = static_cast<float>(left),
                .end = piece.end.packed(),
                .source = row,
                .widths = {width(shares.x), width(shares.y)},
                .shares = shares,
                .contour = paths.links[row].contour,
            };
        };
        along[row] = start + whole;
        leaves.push_back(leaf(halves[0], packed_float2{0.0F, share}, start, start + first));
        leaves.push_back(leaf(halves[1], packed_float2{share, 1.0F}, start + first, start + whole));
    });
    const auto farthest = std::ranges::fold_left(
        paths.rows, 0.0F, [](float most, const field_waypoint& row) static { return std::max({most, std::abs(row.position.x), std::abs(row.position.y), std::abs(row.position.z)}); });
    write_tree(leaves, paths.rows, extents_of(paths, along, static_cast<double>(corner)), rounding * farthest, *tree);
}

size_t field_outline_tree_size(const uint32_t leaf_count) noexcept { return tree_bytes(leaf_count, 0UZ); }

field_tree field_outline_tree_layout(const uint32_t leaf_count, const float seam) noexcept { return leaf_count <= field_tree_leaf_limit ? layout_of(leaf_count, 0U, seam) : field_tree{}; }

void field_outline_tree_write(const field_tree_leaf* _Nullable const leaves [[clang::noescape]], const uint32_t leaf_count, const float seam, field_tree* _Nonnull const tree) noexcept {
    write_tree(borrowed(leaves, leaf_count <= field_tree_leaf_limit ? leaf_count : 0U), {}, {}, seam, *tree);
}
