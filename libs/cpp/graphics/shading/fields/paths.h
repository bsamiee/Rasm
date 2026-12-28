#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/bezier.h"
#else
#include <stddef.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { field_none = ~0U, field_tree_children = 4U, field_tree_levels = 12U, field_tree_leaf_limit = 1U << (2U * field_tree_levels) };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STROKES]

typedef struct SUBJECT(form) field_waypoint {
    packed_float3 position PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place on the path, in the units distances are asked in");
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Half width of the stroke there");
    packed_float3 facing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Outward normal of the surface the path lies on, 0, 0, 1 on a page. 0 for a path on no surface, which has no sides");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the hand");
    uint32_t from MEANING("Earlier waypoint the path runs here from, field_none where a path begins. Several name the same one where a path forks");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A corner at 0, a curve through the place at 1");
} field_waypoint;

ROWS(field_waypoint);

typedef enum __attribute__((enum_extensibility(closed))) field_stroke_reading : uint32_t {
    field_stroke_reading_place MEANING("Distance past the edge of the stroke, distance along it, pressure, and the place across it from -1 on the left to 1"),
    field_stroke_reading_extent MEANING("Length of the path to its farthest end, the distance left to that end, the distance along to the nearest corner, and the turn there, positive to the left"),
    field_stroke_reading_heading MEANING("Unit direction of the path in three lanes, then the number of the path")
} field_stroke_reading;

// --- [BRANCHES]

typedef struct field_branch_station {
    packed_float3 position MEANING("Place in the scene in meters, or on a sheet with z 0");
    float radius MEANING("Half the width there. 0 ends a branch in a point");
    float distance MEANING("Way from the start to here along the branches");
    float arrival MEANING("Seconds after the start at which growth came here. 0 throughout for a tree drawn at once");
    uint32_t parent
        MEANING("Row it grew from, counted from 1 and earlier than its own. 0 where a tree starts. A row that names the one before it goes on with the same path, any other opens a new one");
    uint32_t order MEANING("0 on the way that reached its target, one more at each fork off it. Rows of order 0 come first");
} field_branch_station;

typedef struct SUBJECT(form) field_branch_bends {
    float displacement PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Sway of a piece at its middle over its length") USUAL(0.0F, 0.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that sway each further halving keeps. 0 leaves one bend, 0.5 a smooth wander, 1 a ragged line") USUAL(0.3F, 0.8F);
    uint32_t depth PARAMETER(parameter_unit_one, 0, 12, "Times each piece is halved") USUAL(2, 7);
    float drift PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place in a slow change of the bends, which pass from one draw to the next between whole numbers. 0 holds them still")
        USUAL(0.0F, 8.0F);
    packed_float3 facing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the bends keep out of, as 0, 0, 1 on a sheet. 0 bends to every side");
    metal_seed_parameters seed;
} field_branch_bends;

typedef struct SUBJECT(form) field_branch_girth {
    float tip PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Radius of a growing tip");
    float widest PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Radius no branch grows beyond");
    float power PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Radii raised to this power add up at a fork. 2 keeps the area of the cut, as trees do, and 3 the effort of the flow, as vessels do")
        USUAL(1.8F, 3.0F);
    float thickening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius gained for each meter back from the tip") USUAL(0.0F, 0.01F);
} field_branch_girth;

// --- [TREE]

typedef struct field_tree {
    uint32_t leaf_count;
    uint32_t node_count;
    uint32_t level_count;
    uint32_t waypoint_count MEANING("0 for the outline of a shape, whose inside lies on its left");
    float seam MEANING("Distance within which two ends count as one, and the edges of two shapes as a border they share");
    uint32_t first_node MEANING("First node of each level, from the one over the leaves to the root")[field_tree_levels];
} field_tree;

typedef struct field_tree_node {
    packed_float4 low MEANING("Least place of the four children along each axis")[3];
    packed_float4 high[3];
    packed_float4 width MEANING("Widest half width in each child");
} field_tree_node;

typedef struct field_tree_leaf {
    packed_float3 start;
    float start_along;
    packed_float3 control;
    float end_along;
    packed_float3 end;
    uint32_t source MEANING("Waypoint the path runs to, or the shape an outline belongs to. field_none leaves the piece out");
    packed_float2 widths MEANING("Half width at both ends");
    packed_float2 shares MEANING("Share of the way to its waypoint at both ends");
    uint32_t contour;
} field_tree_leaf;

typedef struct field_path_extent {
    float length MEANING("From the start of the path to the farthest end past this waypoint");
    packed_float2 before MEANING("Distance along the path of the nearest corner behind, then its turn");
    packed_float2 after;
} field_path_extent;

typedef struct field_nearest {
    packed_float3 direction MEANING("Unit direction in which the distance grows: out of a shape, to the right across a path, and away from a path on no surface");
    float distance MEANING("To the middle line of a path or the edge of a shape. Negative on the left of a path and inside a shape");
    packed_float3 heading MEANING("Unit direction of the path there");
    float along MEANING("Distance along the path from its start");
    float width MEANING("Half width there");
    float pressure;
    float share MEANING("Share of the way to source from the waypoint before it");
    uint32_t source MEANING("Waypoint the path runs to, or the shape an edge belongs to. field_none beyond the reach");
    uint32_t contour MEANING("Path, numbered in the order they begin. field_none for the edge of a shape");
} field_nearest;

static_assert(sizeof(field_waypoint) == 40U && alignof(field_waypoint) == 4U);
static_assert(sizeof(field_branch_station) == 32U && alignof(field_branch_station) == 4U && __builtin_offsetof(field_branch_station, parent) == 24U);
static_assert(sizeof(field_branch_bends) == 40U && alignof(field_branch_bends) == 4U && __builtin_offsetof(field_branch_bends, seed) == 28U);
static_assert(sizeof(field_branch_girth) == 16U && alignof(field_branch_girth) == 4U);
static_assert(sizeof(field_tree) == 68U && alignof(field_tree) == 4U && __builtin_offsetof(field_tree, first_node) == 20U);
static_assert(sizeof(field_tree_node) == 112U && alignof(field_tree_node) == 4U);
static_assert(sizeof(field_tree_leaf) == 68U && alignof(field_tree_leaf) == 4U && __builtin_offsetof(field_tree_leaf, widths) == 48U);
static_assert(sizeof(field_path_extent) == 20U && alignof(field_path_extent) == 4U);
static_assert(sizeof(field_nearest) == 52U && alignof(field_nearest) == 4U && __builtin_offsetof(field_nearest, width) == 32U);

#ifdef __METAL_VERSION__

struct Path_search {
    float reach = INFINITY;
    float body = 0.0F;
    float3 facing = 0.0F;
};

struct Path_place {
    float distance;
    float leaning;
    float side;
    float parameter;
    uint leaf;

    static auto beyond(const float reach) -> Path_place { return {reach, INFINITY, 0.0F, 0.0F, field_none}; }

    auto found() const -> bool { return leaf != field_none; }

    auto ended() const -> bool { return parameter <= 0.0F || parameter >= 1.0F; }
};

struct Space_arc {
    float3 start;
    float3 control;
    float3 end;

    static auto of(const field_tree_leaf leaf) -> Space_arc { return {float3(leaf.start), float3(leaf.control), float3(leaf.end)}; }

    auto at(const float t, const float3 origin) const -> Quadratic_sample<float3> { return Quadratic_arc::sampled(float3(t), start, control, end, origin); }

    auto heading(const float3 tangent) const -> float3 {
        const float3 chord = end - start;
        return safe_normalize(metal::length_squared(tangent) > FLT_EPSILON * metal::length_squared(chord) ? tangent : chord);
    }

    auto closest(const float3 point) const -> float {
        constexpr float flat = 0x1p-36F;
        const float3 chord = end - start;
        const float3 rise = control - start;
        const float3 reach = point - start;
        const float3 across = safe_normalize(metal::any(chord != 0.0F) ? chord : rise);
        const float3 bulge = rise - metal::dot(rise, across) * across;
        const float3 up = safe_normalize(bulge, metal::max(flat * metal::length_squared(rise), FLT_MIN));
        return Quadratic_arc{float2(0.0F), float2(metal::dot(rise, across), metal::dot(bulge, up)), float2(metal::dot(chord, across), 0.0F)}
            .closest(float2(metal::dot(reach, across), metal::dot(reach, up)))
            .parameter;
    }

    auto traveled(const float t) const -> float {
        constexpr float3 nodes(0.1127016654F, 0.5F, 0.8872983346F);
        constexpr float3 weights(5.0F / 18.0F, 8.0F / 18.0F, 5.0F / 18.0F);
        const auto speed = [&](const float at) { return metal::length(metal::mix(control - start, end - control, at)); };
        const auto until = [&](const float last) { return last * metal::dot(weights, float3(speed(last * nodes.x), speed(last * nodes.y), speed(last * nodes.z))); };
        return safe_div(until(t), until(1.0F), t);
    }
};

struct Path_end {
    float3 place;
    float3 reach;
    float3 far;
    float onward;

    static auto of(const Space_arc arc, const float t, const float3 point) -> Path_end {
        const bool leaving = t < 0.5F;
        const float3 end = leaving ? arc.start : arc.end;
        const float3 far = (leaving ? arc.end : arc.start) - end;
        const float3 reach = arc.control - end;
        return {end - point, metal::length_squared(reach) > FLT_EPSILON * metal::length_squared(far) ? reach : 0.5F * far, far, leaving ? 1.0F : -1.0F};
    }
};

struct Path_tree {
    const device field_tree* held;

    auto nodes() const -> const device field_tree_node* { return reinterpret_cast<const device field_tree_node*>(held + 1); }

    MEANING("Widest half width of any path, 0 for bare lines") auto widest() const -> float {
        const auto root = [&] { return float4(nodes()[held->first_node[held->level_count - 1U]].width); };
        const float4 most = held->level_count > 0U ? root() : float4(0.0F);
        return metal::max(metal::max3(most.x, most.y, most.z), most.w);
    }

    auto leaves() const -> const device field_tree_leaf* { return reinterpret_cast<const device field_tree_leaf*>(nodes() + held->node_count); }

    auto waypoints() const -> const device field_waypoint* { return reinterpret_cast<const device field_waypoint*>(leaves() + held->leaf_count); }

    auto extents() const -> const device field_path_extent* { return reinterpret_cast<const device field_path_extent*>(waypoints() + held->waypoint_count); }

    auto facing(const field_tree_leaf leaf, const float share) const -> float3 {
        const auto surface = [&] {
            const field_waypoint to = waypoints()[leaf.source];
            return metal::mix(float3(waypoints()[to.from].facing), float3(to.facing), share);
        };
        return held->waypoint_count > 0U ? surface() : float3(0.0F, 0.0F, 1.0F);
    }

    template <typename State, typename Bound, typename Limit, typename Step>
    [[gnu::always_inline]] auto walked(const State start, const Bound bound, const Limit limit, const Step step) const -> State {
        constexpr uint level_bit = 28U;
        constexpr uint children = field_tree_children;

        struct Branch {
            float bound;
            uint place;
        };

        struct Cursor {
            uint waiting;
            State state;
        };

        const field_tree tree = *held;
        metal::array<Branch, (children - 1U) * field_tree_levels + 1U> branches;
        branches[0] = {-INFINITY, tree.level_count << level_bit};
        const auto opened = [&](const Cursor cursor, const uint level, const uint index) {
            const float4 bounds = bound(nodes()[tree.first_node[level - 1U] + index]);
            const auto child = [&](const uint at) { return Branch{bounds[at], ((level - 1U) << level_bit) | (children * index + at)}; };
            metal::array<Branch, children> next{{child(0U), child(1U), child(2U), child(3U)}};
            const auto ordered = [&](const uint one, const uint other) {
                const Branch first = next[one];
                const Branch second = next[other];
                const bool swapped = first.bound < second.bound;
                next[one] = swapped ? second : first;
                next[other] = swapped ? first : second;
            };
            ordered(0U, 1U);
            ordered(2U, 3U);
            ordered(0U, 2U);
            ordered(1U, 3U);
            ordered(1U, 2U);
            const float most = limit(cursor.state);
            const uint waiting = fold(Steps<children>(), cursor.waiting - 1U, [&](const uint at, const uint depth) {
                const bool reached = next[at].bound < most;
                reached ? void(branches[depth] = next[at]) : void();
                return depth + uint(reached);
            });
            return Cursor{waiting, cursor.state};
        };
        return fold(
            Steps<2U * field_tree_leaf_limit>(tree.node_count + tree.leaf_count),
            Cursor{uint(tree.level_count > 0U), start},
            [&](const uint, const Cursor cursor) {
                const Branch branch = branches[cursor.waiting - 1U];
                const uint level = branch.place >> level_bit;
                const uint index = metal::extract_bits(branch.place, 0U, level_bit);
                const auto visited = [&] { return Cursor{cursor.waiting - 1U, step(leaves()[index], index, cursor.state)}; };
                return branch.bound >= limit(cursor.state) ? Cursor{cursor.waiting - 1U, cursor.state} : level > 0U ? opened(cursor, level, index) : visited();
            },
            [](const Cursor cursor) { return cursor.waiting > 0U; })
            .state;
    }

    auto apart(const device field_tree_node& node, const float3 point, const float body = 0.0F) const -> float4 {
        const auto squared = [&](const uint axis) {
            const float at = point[axis];
            const float4 gap = metal::max(metal::max(float4(node.low[axis]) - at, at - float4(node.high[axis])), 0.0F);
            return gap * gap;
        };
        return metal::sqrt(squared(0U) + squared(1U) + squared(2U)) - body * float4(node.width);
    }

    auto preferred(const float3 point, const Path_place place, const Path_place best) const -> Path_place {
        constexpr float rounding = 0x1p-20F;
        const float seam = held->seam;
        const field_tree_leaf leaf = leaves()[place.leaf];
        const field_tree_leaf rival = leaves()[best.leaf];
        const Space_arc arc = Space_arc::of(leaf);
        const Space_arc other = Space_arc::of(rival);
        const float3 at = arc.at(place.parameter, point).position;
        const float apart = metal::distance(at, other.at(best.parameter, point).position);
        const float3 up = facing(leaf, metal::mix(leaf.shares.x, leaf.shares.y, place.parameter));
        const bool own = held->waypoint_count > 0U || leaf.source == rival.source;
        const bool joined = apart <= seam;
        const bool closer = place.distance < best.distance;
        const auto leaner = [&] {
            const float gone = metal::length(at);
            const float lead = best.leaning - place.leaning;
            const bool tied = !joined || metal::abs(lead) * gone <= apart + rounding * gone;
            const bool shared = !own && (joined || metal::max(place.leaning, best.leaning) == 0.0F) && place.side != best.side;
            return (!tied ? lead > 0.0F : shared ? place.side < best.side : closer) ? place : best;
        };
        const auto cornered = [&] {
            const Path_end one = Path_end::of(arc, place.parameter, point);
            const Path_end two = Path_end::of(other, best.parameter, point);
            const auto turn = [&](const float3 from, const float3 to) { return metal::dot(metal::cross(from, to), up); };
            const float2 reaches(metal::length(one.reach), metal::length(two.reach));
            const float2 shares = safe_div(float2(metal::min(reaches.x, reaches.y)), reaches);
            const float opening = safe_div(turn(one.reach, two.reach), metal::max(reaches.x, reaches.y));
            const float2 bends = 0.25F * safe_div(shares * shares * float2(turn(one.reach, one.far), turn(two.reach, two.far)), reaches);
            const float2 aside = safe_div(float2(turn(one.reach, one.place), turn(two.reach, two.place)), reaches);
            const auto parted = [&] { return (aside.x < 0.0F ? opening < 0.0F : opening > 0.0F) ? place : best; };
            const auto along = [&] {
                const float side = aside.x + aside.y < 0.0F ? -1.0F : 1.0F;
                const float spread = opening + bends.y - bends.x;
                const float offset = safe_div(turn(two.reach, two.place - one.place), reaches.y);
                const float lead = side * (own ? spread + offset : metal::abs(spread) > seam ? spread : 0.0F);
                const bool first = lead != 0.0F ? lead > 0.0F : own ? closer : side * one.onward < side * two.onward;
                return with<&Path_place::side>(first ? place : best, side * (first ? one : two).onward);
            };
            return metal::abs(opening) <= seam && metal::dot(one.reach, two.reach) > 0.0F ? along() : aside.x * aside.y > 0.0F ? parted() : leaner();
        };
        return joined && place.ended() && best.ended() && metal::any(up != 0.0F) ? cornered() : leaner();
    }

    MEANING("Whether a piece was drawn on another side of the body than the one that looks out this way") auto turned_away(const field_tree_leaf leaf, const float3 outward) const -> bool {
        const float3 up = facing(leaf, 0.5F * (leaf.shares.x + leaf.shares.y));
        return metal::any(up != 0.0F) && metal::dot(up, outward) <= 0x1p-10F;
    }

    auto nearer(const float3 point, const Path_search search, const field_tree_leaf leaf, const uint index, const Path_place best) const -> Path_place {
        const auto met = [&] {
            const float seam = held->seam;
            const Space_arc arc = Space_arc::of(leaf);
            const float t = arc.closest(point);
            const Quadratic_sample<float3> place = arc.at(t, point);
            const float gone = metal::length(place.position);
            const float distance = gone - search.body * metal::mix(leaf.widths.x, leaf.widths.y, t);
            const float gap = distance - best.distance;
            const auto compared = [&] {
                const float3 up = facing(leaf, metal::mix(leaf.shares.x, leaf.shares.y, t));
                const float3 heading = arc.heading(place.tangent);
                const Path_place reached{distance, 0.0F, metal::sign(metal::dot(metal::cross(heading, place.position), up)), t, index};
                const Path_place found = reached.ended() ? with<&Path_place::leaning>(reached, safe_div(metal::abs(metal::dot(heading, place.position)), gone)) : reached;
                return best.found() && metal::abs(gap) <= seam ? preferred(point, found, best) : gap < 0.0F ? found : best;
            };
            return gap <= seam ? compared() : best;
        };
        return leaf.source == field_none || (metal::any(search.facing != 0.0F) && turned_away(leaf, search.facing)) ? best : met();
    }

    auto nearest(const float3 point, const Path_search search, const Path_place start) const -> Path_place {
        const float seam = held->seam;
        return walked(
            start,
            [&](const device field_tree_node& node) { return apart(node, point, search.body); },
            [&](const Path_place best) { return best.distance + seam; },
            [&](const field_tree_leaf leaf, const uint index, const Path_place best) { return nearer(point, search, leaf, index, best); });
    }

    auto answer(const float3 point, const Path_place place) const -> field_nearest {
        const auto found = [&] {
            const field_tree_leaf leaf = leaves()[place.leaf];
            const Space_arc arc = Space_arc::of(leaf);
            const Quadratic_sample<float3> at = arc.at(place.parameter, point);
            const float3 heading = arc.heading(at.tangent);
            const float traveled = arc.traveled(place.parameter);
            const float share = metal::mix(leaf.shares.x, leaf.shares.y, traveled);
            const float apart = metal::length(at.position);
            const float3 right = safe_normalize(metal::cross(heading, facing(leaf, share)));
            const bool beside = apart > held->seam || metal::all(right == 0.0F);
            const float3 direction = beside ? (place.side < 0.0F ? at.position : -at.position) * safe_div(1.0F, apart) : right;
            const auto pressed = [&] {
                const field_waypoint to = waypoints()[leaf.source];
                return metal::mix(waypoints()[to.from].pressure, to.pressure, share);
            };
            return field_nearest{
                packed_float3(direction),
                place.side < 0.0F ? -apart : apart,
                packed_float3(heading),
                metal::mix(leaf.start_along, leaf.end_along, traveled),
                metal::mix(leaf.widths.x, leaf.widths.y, traveled),
                held->waypoint_count > 0U ? pressed() : 0.0F,
                share,
                leaf.source,
                leaf.contour
            };
        };
        return place.found() ? found() : field_nearest{packed_float3(0.0F), place.distance, packed_float3(0.0F), 0.0F, 0.0F, 0.0F, 0.0F, field_none, field_none};
    }

    MEANING("Change of half width and of pressure in a unit of the way, at a place that was found") auto swelling(const Path_place place) const -> float2 {
        const field_tree_leaf leaf = leaves()[place.leaf];
        const auto eased = [&] {
            const field_waypoint to = waypoints()[leaf.source];
            return (to.pressure - waypoints()[to.from].pressure) * (leaf.shares.y - leaf.shares.x);
        };
        return safe_div(float2(leaf.widths.y - leaf.widths.x, held->waypoint_count > 0U ? eased() : 0.0F), float2(leaf.end_along - leaf.start_along));
    }
};

struct Stroke_place {
    float3 point MEANING("Point asked about, in the copy of the tile the stroke found lies in");
    Path_place place;
};

struct Drawn_stroke {
    Dual<2> edge MEANING("Units past the edge of what is drawn, below 0 inside it") = INFINITY;
    Dual<2> across MEANING("Units from the line to its right") = 0.0F;
    Dual<2> along = 0.0F;
    Dual<2> breadth MEANING("Half the width of the stroke, infinite for what a closed one encloses") = INFINITY;
    Dual<2> pressure = 1.0F;
    float upright MEANING("Cosine between the way out of the body here and where it was drawn, 1 for a stroke drawn on no surface") = 1.0F;
    Stroke_place seen{};
    field_nearest line{};
};

#endif

// --- [FIELD]

typedef struct SUBJECT(form) field_stroke {
    field_waypoint_rows waypoints MEANING("Places along every stroke, in meters");
    float width PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on the width of every waypoint. 0 hides strokes that have a width, and bare lines keep the distance to them") USUAL(0.25F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance past the edge at which a stroke is no longer felt") USUAL(0.0F, 0.5F);
    float corner PARAMETER(parameter_unit_radian, 0.0F, 3.14159265F, "Least turn that counts as a corner") USUAL(0.1F, 1.0F);
    packed_float2 period PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width and height of the tile the strokes repeat on, 0 for none");
    field_stroke_reading reading;
    uint32_t enclosed PARAMETER(parameter_unit_one, 0, 1, "1 for what closed strokes have on their left, as a letter drawn by its outline, 0 for the strokes themselves");
    uint32_t reserved;

#ifdef __METAL_VERSION__
    auto tree() const -> Path_tree { return {reinterpret_cast<const device field_tree*>(waypoints.first)}; }

    [[gnu::always_inline]] auto drawn(const Path_tree tree, const Surface_location at, const float within) const -> Drawn_stroke {
        const bool enclosing = enclosed != 0U;
        const float2 repeat(period);
        const bool2 repeated = repeat > 0.0F;
        const float2 cell = metal::select(at.point.xy, at.point.xy - repeat * metal::floor(at.point.xy / repeat), repeated);
        const float3 outward = at.normal();
        const Path_search search{enclosing ? INFINITY : within, width, outward};
        const Stroke_place seen = fold(Steps<9U>(metal::any(repeated) ? 9U : 1U),
            Stroke_place{float3(cell, at.point.z), Path_place::beyond(search.reach)},
            [&](const uint index, const Stroke_place held) __attribute__((always_inline)) {
                const uint middle = (index + 4U) % 9U;
                const int2 step = int2(uint2(middle % 3U, middle / 3U)) - 1;
                const auto image = [&]() __attribute__((always_inline)) {
                    const float3 point(cell + float2(step) * repeat, at.point.z);
                    const Path_place place = tree.nearest(point, search, Path_place::beyond(held.place.distance));
                    return place.found() ? Stroke_place{point, place} : held;
                };
                return metal::any(step != 0 && !repeated) ? held : image();
            });
        const auto found = [&]() __attribute__((always_inline)) -> Drawn_stroke {
            const field_nearest line = tree.answer(seen.point, seen.place);
            const float2 change = tree.swelling(seen.place);
            const float2 run = at.differential(float3(line.heading));
            const Dual<2> across(line.distance, at.differential(float3(line.direction)));
            const Dual<2> half_width(width * line.width, (width * change.x) * run);
            const float3 up = safe_normalize(tree.facing(tree.leaves()[seen.place.leaf], line.share));
            return {
                .edge = enclosing ? across : abs(across) - half_width,
                .across = across,
                .along = Dual<2>(line.along, run),
                .breadth = enclosing ? Dual<2>(INFINITY) : half_width,
                .pressure = Dual<2>(line.pressure, change.y * run),
                .upright = metal::any(up != 0.0F) && metal::any(outward != 0.0F) ? metal::saturate(metal::dot(up, outward)) : 1.0F,
                .seen = seen,
                .line = line
            };
        };
        return seen.place.found() ? found() : Drawn_stroke{.edge = within, .seen = seen};
    }

    template <typename Read>
    [[gnu::always_inline]] auto operator()(const Field_site at, const Read read) const -> Field_sample {
        const Path_tree tree{reinterpret_cast<const device field_tree*>(read.rows(waypoints))};
        const Drawn_stroke stroke = drawn(tree, at.location(), reach);
        const bool shown = enclosed != 0U || width > 0.0F || tree.widest() <= 0.0F;
        const auto placed = [&] {
            const Dual<2> beside = safe_div(stroke.across, stroke.breadth);
            return Field_sample(min(stroke.edge, reach), stroke.along, stroke.pressure, max(min(beside, 1.0F), -1.0F));
        };
        const auto extended = [&] {
            const field_path_extent extent = tree.extents()[stroke.line.source];
            const float2 gap(stroke.line.along - extent.before.x, extent.after.x - stroke.line.along);
            const bool behind = gap.x <= gap.y;
            const float nearest = behind ? gap.x : gap.y;
            const bool cornered = nearest < extent.length;
            return Field_sample(Dual<2>(extent.length),
                extent.length - stroke.along,
                Dual<2>(cornered ? nearest : extent.length, stroke.along.slope * (cornered ? (behind ? 1.0F : -1.0F) : 0.0F)),
                Dual<2>(cornered ? (behind ? extent.before.y : extent.after.y) : 0.0F));
        };
        const auto answered = [&] {
            switch (reading) {
            case field_stroke_reading_place:
                return placed();
            case field_stroke_reading_extent:
                return extended();
            case field_stroke_reading_heading:
                return Field_sample(float4(float3(stroke.line.heading), float(stroke.line.contour)));
            }
        };
        return shown && stroke.seen.place.found() ? answered() : Field_sample(float4(reading == field_stroke_reading_place ? reach : 0.0F, 0.0F, 0.0F, 0.0F));
    }
#endif
} field_stroke;

static_assert(sizeof(field_stroke) == 48U && alignof(field_stroke) == 8U && __builtin_offsetof(field_stroke, period) == 28U && __builtin_offsetof(field_stroke, enclosed) == 40U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

static inline field_waypoint field_branch_waypoint(const field_branch_station station) {
    const field_waypoint waypoint = {station.position, station.radius, {0.0F, 0.0F, 0.0F}, 1.0F, station.parent > 0U ? station.parent - 1U : field_none, 0.0F};
    return waypoint;
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Draw from -1 to 1 that one use makes of one node of a row, and that changes with the drift") float field_branch_draw(
    const field_branch_bends* _Nonnull bends, uint32_t row, uint32_t node, uint32_t use);

[[gnu::nothrow]]
MEANING("Unit direction that turns off a heading by an angle, to a side the second angle picks around it. On the sheet the bends keep to, the sign of the first picks the side") packed_float3
field_branch_turned(const field_branch_bends* _Nonnull bends, packed_float3 heading, float turn, float around);

[[gnu::nothrow]] MEANING("Puts the bends of every piece between its two ends, which stay where they are. Gives the rows that takes, and writes them where capacity holds that many") size_t
field_branches_bend(const field_branch_station* _Nullable stations, size_t count, const field_branch_bends* _Nonnull bends, field_branch_station* _Nullable bent, size_t capacity);

[[gnu::nothrow]] MEANING("Trims trees back to a moment. A piece its tip was on ends where the tip was, and what came later goes. A girth gives each place the radius it has by then, without one it "
                         "keeps its own. Gives "
                         "the rows that takes, never more than there were, and writes them where capacity holds that many") size_t
field_branches_trim(const field_branch_station* _Nullable stations, size_t count, float time, const field_branch_girth* _Nullable girth, field_branch_station* _Nullable trimmed, size_t capacity);

[[gnu::nothrow]] MEANING("Bytes of the tree over these waypoints, 0 where they need more than field_tree_leaf_limit leaves") size_t field_tree_size(
    const field_waypoint* _Nullable waypoints, uint32_t count);

[[gnu::nothrow]] MEANING("Writes the tree a stroke is read through, of any 4-byte alignment and with no addresses in it. corner is the least turn that counts as a corner, in "
                         "radians") void
field_tree_write(const field_waypoint* _Nullable waypoints, uint32_t count, float corner, field_tree* _Nonnull tree);

[[gnu::nothrow]] MEANING("Bytes of the tree over the outline of a shape") size_t field_outline_tree_size(uint32_t leaf_count);

[[gnu::nothrow]] MEANING("Start of the tree over the outline of a shape, whose nodes and leaves follow it") field_tree field_outline_tree_layout(uint32_t leaf_count, float seam);

[[gnu::nothrow]] MEANING("Writes the tree over the pieces of an outline, in any order with the inside on their left, none of them lying on another of its own shape. Two leaves hold the halves of "
                         "each piece and stay neighbors in the "
                         "tree") void
field_outline_tree_write(const field_tree_leaf* _Nullable leaves, uint32_t leaf_count, float seam, field_tree* _Nonnull tree);

#ifdef __cplusplus
}
#endif
#endif
