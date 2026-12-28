#include "ornament.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <expected>
#include <functional>
#include <limits>
#include <new>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "field.h"
#include "graphics/shading/vectors.h"
#include "symmetry.h"

#pragma clang assume_nonnull begin

namespace {

using data::outcomes::borrowed;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double seam = 1e-4;
constexpr double whole_turn = 2.0 * std::numbers::pi;
constexpr double endless = std::numeric_limits<double>::infinity();
constexpr std::size_t unmated = std::numeric_limits<std::size_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLANE]

auto placed(packed_float2 held) -> simd_double2 { return simd_make_double2(double{held.x}, double{held.y}); }

auto packed(simd_double2 held) -> packed_float2 { return {static_cast<float>(held.x), static_cast<float>(held.y)}; }

auto bearing(double angle) -> simd_double2 { return simd_make_double2(std::cos(angle), std::sin(angle)); }

auto wedge(simd_double2 first, simd_double2 second) -> double { return first.x * second.y - first.y * second.x; }

auto beside(simd_double2 way) -> simd_double2 { return simd_make_double2(-way.y, way.x); }

auto turned(simd_double2 way, simd_double2 by) -> simd_double2 { return way.x * by + way.y * beside(by); }

auto unit(simd_double2 way) -> simd_double2 {
    const double length = simd_length(way);
    return length > 0.0 ? way / length : simd_double2{};
}

auto worded(std::size_t entry, simd_int2 step) -> std::uint32_t {
    return static_cast<std::uint32_t>(entry) | (static_cast<std::uint32_t>(step.x) & 0xFFU) << 16U | (static_cast<std::uint32_t>(step.y) & 0xFFU) << 24U;
}

struct Lattice {
    simd_double2 along;
    simd_double2 up;
    std::array<bool, 2> open;

    static auto of(simd_double2 first, simd_double2 second) -> Lattice {
        const bool no_first = simd_length(first) == 0.0;
        const bool no_second = simd_length(second) == 0.0;
        const simd_double2 run = !no_first ? first : no_second ? simd_make_double2(1.0, 0.0) : -beside(unit(second));
        return {.along = run, .up = no_second ? beside(unit(run)) : second, .open = {no_first, no_second}};
    }

    auto repeats() const -> bool { return !open[0] && !open[1]; }

    auto area() const -> double { return wedge(along, up); }

    auto shares(simd_double2 place) const -> simd_double2 { return simd_make_double2(wedge(place, up), wedge(along, place)) / area(); }

    auto offset(simd_int2 step) const -> simd_double2 { return static_cast<double>(step.x) * along + static_cast<double>(step.y) * up; }

    auto whole(simd_double2 share) const -> simd_int2 { return simd_make_int2(open[0] ? 0 : static_cast<int>(std::floor(share.x)), open[1] ? 0 : static_cast<int>(std::floor(share.y))); }

    auto homed(simd_double2 place) const -> simd_double2 { return place - offset(whole(shares(place) + seam)); }

    auto apart(simd_double2 place, simd_double2 other) const -> std::optional<simd_int2> {
        const simd_int2 step = whole(shares(place - other) + 0.5);
        return simd_distance(place, other + offset(step)) < seam ? std::optional{step} : std::nullopt;
    }

    auto height(std::size_t axis) const -> double { return std::abs(area()) / simd_length(axis == 0UZ ? up : along); }

    auto window(double reach) const -> std::vector<simd_int2> {
        const auto times = [&](std::size_t axis) { return open[axis] ? 0 : static_cast<int>(std::clamp(std::ceil(reach / height(axis)), 1.0, 100.0)); };
        const std::array most{times(0UZ), times(1UZ)};
        const auto row = [&](int y) { return std::views::iota(-most[0], most[0] + 1) | std::views::transform([y](int x) { return simd_make_int2(x, y); }); };
        return std::views::iota(-most[1], most[1] + 1) | std::views::transform(row) | std::views::join | std::ranges::to<std::vector>();
    }
};

struct Curve {
    simd_double2 from;
    simd_double2 to;
    double bulge{};

    auto way() const -> simd_double2 { return to - from; }

    auto sweep() const -> double { return 4.0 * std::atan(bulge); }

    auto length() const -> double { return simd_length(way()) * (bulge == 0.0 ? 1.0 : 0.5 * sweep() / std::sin(0.5 * sweep())); }

    auto radius() const -> double { return 0.5 * simd_length(way()) / std::sin(0.5 * std::abs(sweep())); }

    auto center() const -> simd_double2 { return 0.5 * (from + to) + (1.0 - bulge * bulge) / (4.0 * bulge) * beside(way()); }

    auto at(double share) const -> simd_double2 {
        const double passed = bulge == 0.0 ? share : std::sin(0.5 * share * sweep()) / std::sin(0.5 * sweep());
        return from + passed * turned(way(), bearing(0.5 * (share - 1.0) * sweep()));
    }

    auto heading(double share) const -> simd_double2 { return turned(unit(way()), bearing((share - 0.5) * sweep())); }

    auto share(simd_double2 place) const -> double {
        const double square = simd_length_squared(way());
        const auto bent = [&] {
            const simd_double2 facing = std::copysign(1.0, -bulge) * beside(way());
            const simd_double2 spoke = place - center();
            return 0.5 + std::atan2(wedge(facing, spoke), simd_dot(facing, spoke)) / sweep();
        };
        return bulge != 0.0 ? bent() : square > 0.0 ? simd_dot(place - from, way()) / square : -1.0;
    }

    auto distance(simd_double2 place) const -> double {
        const double passed = share(place);
        const auto across = [&] { return bulge == 0.0 ? std::abs(wedge(unit(way()), place - from)) : std::abs(simd_distance(place, center()) - radius()); };
        return passed < 0.0 || passed > 1.0 ? std::min(simd_distance(place, from), simd_distance(place, to)) : across();
    }

    auto back() const -> Curve { return {.from = to, .to = from, .bulge = -bulge}; }

    auto moved(simd_double2 offset) const -> Curve { return {.from = from + offset, .to = to + offset, .bulge = bulge}; }
};

struct Crossed {
    double first;
    double second;
    simd_double2 place;
};

struct Spot {
    double line;
    std::size_t item;
    simd_int2 step;
    simd_double2 place;
};

struct Spots {
    std::vector<Spot> rows;

    static auto projected(simd_double2 place) -> double { return simd_dot(place, simd_make_double2(0.54, 0.84)); }

    static auto of(const std::vector<simd_double2>& places, const Lattice& lattice, double reach) -> Spots {
        const auto steps = lattice.window(reach);
        auto rows = std::views::indices(places.size() * steps.size()) | std::views::transform([&](std::size_t index) {
            const simd_int2 step = steps[index % steps.size()];
            const simd_double2 place = places[index / steps.size()] + lattice.offset(step);
            return Spot{.line = projected(place), .item = index / steps.size(), .step = step, .place = place};
        }) | std::ranges::to<std::vector>();
        std::ranges::sort(rows, {}, &Spot::line);
        return {std::move(rows)};
    }

    auto near(simd_double2 place, double reach) const [[clang::lifetimebound]] {
        const auto first = std::ranges::lower_bound(rows, projected(place) - reach, {}, &Spot::line);
        const auto last = std::ranges::upper_bound(rows, projected(place) + reach, {}, &Spot::line);
        return std::ranges::subrange(first, last) | std::views::filter([=](const Spot& spot) { return simd_distance(spot.place, place) <= reach; });
    }
};

struct Move {
    simd_double2 turn{1.0, 0.0};
    simd_double2 line{1.0, 0.0};
    simd_double2 glide{};
    bool mirrored{};

    auto operator()(simd_double2 place) const -> simd_double2 { return turned((mirrored ? turned(simd_make_double2(place.x, -place.y), line) : place) + glide, turn); }
};

// --- [BANDS]

struct Side {
    simd_double2 contact{};
    simd_double2 heading{};
    double sense{};

    auto way(simd_double2 angle) const -> simd_double2 { return turned(heading, simd_make_double2(angle.x, sense * angle.y)); }
};

struct Band {
    shading_ornament_band row;
    Side side{};
    double stated{};
    std::array<std::optional<std::uint32_t>, 2> kinds{};

    auto curve(simd_double2 angle) const -> Curve {
        return {.from = placed(shading_ornament_place(row.from, packed(angle))), .to = placed(shading_ornament_place(row.to, packed(angle))), .bulge = double{row.bulge}};
    }

    auto moved(const Move& move) const -> Band {
        Band next = *this;
        next.row.from.middle = packed(move(placed(row.from.middle)));
        next.row.to.middle = packed(move(placed(row.to.middle)));
        next.row.bulge = move.mirrored ? -row.bulge : row.bulge;
        next.side.contact = move(side.contact);
        return next;
    }
};

struct Tile {
    std::vector<simd_double2> corners;
    std::uint32_t kind;
    std::uint32_t skip;

    auto count() const -> std::size_t { return corners.size(); }

    auto side(std::size_t index) const -> Curve { return {.from = corners[index % count()], .to = corners[(index + 1UZ) % count()]}; }

    auto ring() const -> std::vector<Curve> {
        return std::views::indices(count()) | std::views::transform([this](std::size_t index) { return side(index); }) | std::ranges::to<std::vector>();
    }

    auto convex() const -> bool {
        return std::ranges::all_of(std::views::indices(count()), [this](std::size_t index) { return wedge(unit(side(index).way()), unit(side(index + 1UZ).way())) > 1e-9; });
    }

    auto moved(const Move& move) const -> Tile;
};

struct Piece {
    std::vector<std::vector<Curve>> rings;
    double area;
    simd_double2 middle;
    std::optional<std::uint32_t> kind{};
};

struct Net {
    Lattice lattice;
    simd_double2 angle;
    std::vector<Band> bands;
    std::vector<std::vector<std::size_t>> nodes;
    std::vector<std::size_t> node_of;
    std::vector<std::size_t> mates;
    std::vector<Piece> pieces;
    std::size_t clashes{};

    auto tips() const { return std::views::indices(2UZ * bands.size()); }

    auto end(std::size_t tip) [[clang::lifetimebound]] -> shading_ornament_end& { return tip % 2UZ == 0UZ ? bands[tip / 2UZ].row.from : bands[tip / 2UZ].row.to; }

    auto end(std::size_t tip) const [[clang::lifetimebound]] -> const shading_ornament_end& { return tip % 2UZ == 0UZ ? bands[tip / 2UZ].row.from : bands[tip / 2UZ].row.to; }

    auto curve(std::size_t tip) const -> Curve {
        const Curve held = bands[tip / 2UZ].curve(angle);
        return tip % 2UZ == 0UZ ? held : held.back();
    }

    auto away(std::size_t tip) const -> simd_double2 { return curve(tip).heading(0.0); }

    auto crosses(const std::vector<std::size_t>& node) const -> bool { return node.size() == 4UZ && mates[node[0]] == node[2] && mates[node[1]] == node[3]; }
};

struct Made {
    Net net;
    std::uint32_t choices;
    std::array<double, 2> contact;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang unsafe_buffer_usage begin

template <typename Record>
auto loaded(const void* record) -> Record {
    Record held;
    std::memcpy(&held, record, sizeof(Record));
    return held;
}

#pragma clang unsafe_buffer_usage end

auto refused(shading_ornament_reason reason, std::size_t entry = 0UZ, std::size_t part = 0UZ) -> std::unexpected<field_made> {
    return std::unexpected{field_made{.bytes = 0UZ, .reason = std::to_underlying(reason), .entry = static_cast<std::uint32_t>(entry), .part = static_cast<std::uint32_t>(part), .reserved = 0U}};
}

template <typename State, typename Step>
auto settled(State state, Step step) -> State {
    auto next = step(state);
    while (next) {
        state = *std::move(next);
        next = step(state);
    }
    return state;
}

// --- [OUTLINES]

auto enclosed(std::span<const Curve> ring) -> double {
    return std::ranges::fold_left(ring, 0.0, [](double sum, const Curve& side) static {
        const auto bow = [&] { return 0.5 * side.radius() * side.radius() * (side.sweep() - std::sin(side.sweep())); };
        return sum + 0.5 * wedge(side.from, side.to) + (side.bulge == 0.0 ? 0.0 : bow());
    });
}

auto middle_of(std::span<const Curve> ring) -> simd_double2 {
    const double plain = std::ranges::fold_left(ring, 0.0, [](double sum, const Curve& side) static { return sum + 0.5 * wedge(side.from, side.to); });
    const simd_double2 weighed = std::ranges::fold_left(ring, simd_double2{}, [](simd_double2 sum, const Curve& side) static { return sum + wedge(side.from, side.to) / 6.0 * (side.from + side.to); });
    return std::abs(plain) > seam ? weighed / plain : ring.front().from;
}

auto holds(const Piece& piece, simd_double2 place) -> bool {
    return std::ranges::fold_left(piece.rings | std::views::join, false, [&](bool inside, const Curve& side) {
        const simd_double2 apart = place - side.from;
        const bool passed = (side.from.y > place.y) != (side.to.y > place.y) && apart.x < apart.y * side.way().x / side.way().y;
        const bool beyond = side.bulge != 0.0 && simd_distance(place, side.center()) < side.radius() && wedge(side.way(), apart) * side.bulge < 0.0;
        return (inside != passed) != beyond;
    });
}

auto Tile::moved(const Move& move) const -> Tile {
    const Tile next{.corners = corners | std::views::transform(move) | std::ranges::to<std::vector>(), .kind = kind, .skip = skip};
    return enclosed(next.ring()) < 0.0 ? Tile{.corners = next.corners | std::views::reverse | std::ranges::to<std::vector>(), .kind = kind, .skip = skip} : next;
}

// --- [CROSSINGS]

auto crossings(const Curve& first, const Curve& second) -> std::vector<Crossed> {
    const auto bent = [](const Curve& curve) static { return curve.bulge == 0.0 ? endless : curve.radius(); };
    const double touching = seam * std::min(bent(first), bent(second));
    const auto seen = [&](simd_double2 place) { return Crossed{.first = first.share(place), .second = second.share(place), .place = place}; };
    const auto both = [&](simd_double2 foot, simd_double2 way, double square) {
        const double reach = std::sqrt(std::max(square, 0.0));
        return square < -touching ? std::vector<Crossed>{} : square <= touching ? std::vector{seen(foot)} : std::vector{seen(foot + reach * way), seen(foot - reach * way)};
    };
    const auto lines = [&] {
        const double turn = wedge(first.way(), second.way());
        const bool parallel = std::abs(turn) <= 1e-9 * simd_length(first.way()) * simd_length(second.way());
        return parallel ? std::vector<Crossed>{} : std::vector{seen(first.from + wedge(second.from - first.from, second.way()) / turn * first.way())};
    };
    const auto mixed = [&](const Curve& line, const Curve& bend) {
        const simd_double2 way = unit(line.way());
        const simd_double2 foot = line.from + simd_dot(way, bend.center() - line.from) * way;
        return both(foot, way, bend.radius() * bend.radius() - simd_length_squared(bend.center() - foot));
    };
    const auto arcs = [&] {
        const simd_double2 between = second.center() - first.center();
        const double span = simd_length(between);
        const double reach = (first.radius() * first.radius() - second.radius() * second.radius() + span * span) / (2.0 * span);
        return span < seam ? std::vector<Crossed>{} : both(first.center() + reach * unit(between), beside(unit(between)), first.radius() * first.radius() - reach * reach);
    };
    return first.bulge == 0.0 ? (second.bulge == 0.0 ? lines() : mixed(first, second)) : second.bulge == 0.0 ? mixed(second, first) : arcs();
}

// --- [ENDS]

auto still(simd_double2 place, float width = 1.0F) -> shading_ornament_end {
    return {
        .middle = packed(place),
        .inward = {},
        .side = {1.0F, 0.0F},
        .across = 0.0F,
        .along = 0.0F,
        .level = 0.0F,
        .width = width,
        .freedom = 0.0F,
        .passed = 0.0F,
        .joint = shading_ornament_joint_straight
    };
}

auto met(const Side& leaving, const Side& reaching) -> shading_ornament_end {
    const simd_double2 sum = reaching.heading + leaving.heading;
    const simd_double2 change = reaching.heading - leaving.heading;
    const simd_double2 inward = simd_length_squared(sum) > simd_length_squared(change) ? beside(unit(sum)) : unit(change);
    const simd_double2 half = 0.5 * (reaching.contact - leaving.contact);
    const double along = simd_dot(half, inward);
    shading_ornament_end end = still(leaving.contact + half);
    end.inward = packed(inward);
    end.side = packed(simd_make_double2(simd_dot(inward, leaving.heading), wedge(inward, leaving.heading)));
    end.across = static_cast<float>(wedge(inward, half));
    end.along = std::abs(along) > 1e-6 ? static_cast<float>(along) : 0.0F;
    return end;
}

auto slides(const shading_ornament_end& end) -> bool { return end.across != 0.0F || end.along != 0.0F; }

auto banded(shading_ornament_end from, shading_ornament_end to, float bulge = 0.0F, std::uint32_t choice = 0U) -> shading_ornament_band {
    return {.from = from, .to = to, .bulge = bulge, .strand = 0U, .choice = choice, .left = shading_ornament_no_piece, .right = shading_ornament_no_piece};
}

// --- [DESIGN]

struct Coursed {
    std::vector<shading_ornament_corner> corners;
    std::vector<shading_ornament_tile> tiles;
    shading_ornament_design design;
};

auto coursed(shading_ornament_design design) -> Coursed {
    constexpr std::uint32_t most_tiles = 64U;
    const shading_ornament_courses courses = design.courses;
    const std::uint32_t pair = courses.alternating != 0U ? 2U : 1U;
    const std::uint32_t shifted = std::min(courses.offset_every, 16U);
    const std::uint32_t squashed = courses.squash > 0.0F ? std::min(courses.squash_every, 16U) : 0U;
    const float squash = squashed > 0U ? courses.squash : 1.0F;
    const auto fitted = [&](std::uint32_t count) { return std::max(std::round(static_cast<float>(count) / squash), 1.0F); };
    const auto counts = std::views::iota(1U, most_tiles);
    const auto met = std::ranges::find_if(counts, [&](std::uint32_t count) { return std::abs(static_cast<float>(count) / squash - fitted(count)) <= 0.005F * fitted(count); });
    const std::uint32_t across = squashed <= 1U ? 1U : met == counts.end() ? most_tiles : *met;
    const float length = static_cast<float>(pair * across) * courses.length * (squashed == 1U ? squash : 1.0F);
    const std::uint32_t rows = std::lcm(std::lcm(std::max(shifted, 1U), std::max(squashed, 1U)), pair);
    Coursed laid{.corners = {}, .tiles = {}, .design = design};
    std::ranges::for_each(std::views::indices(rows), [&](std::uint32_t row) {
        const std::uint32_t count = pair * (squashed > 1U && row % squashed == 0U ? static_cast<std::uint32_t>(fitted(across)) : across);
        const float span = length / static_cast<float>(count);
        const float start = shifted > 0U && row % shifted == 0U ? -courses.offset * span : 0.0F;
        const auto low = static_cast<float>(row);
        std::ranges::for_each(std::views::indices(count), [&](std::uint32_t place) {
            const float from = start + static_cast<float>(place) * span;
            laid.corners.append_range(std::array<shading_ornament_corner, 4>{{{{from, low}}, {{from + span, low}}, {{from + span, low + 1.0F}}, {{from, low + 1.0F}}}});
            laid.tiles.push_back({.corners = 4U, .kind = pair == 2U ? (place + row) % 2U : 0U, .skip = 0U});
        });
    });
    laid.design.corners = {laid.corners.data(), static_cast<std::uint32_t>(laid.corners.size()), 0U};
    laid.design.tiles = {laid.tiles.data(), static_cast<std::uint32_t>(laid.tiles.size()), 0U};
    laid.design.along = {length, 0.0F};
    laid.design.up = {0.0F, static_cast<float>(rows)};
    return laid;
}

auto step_of(const shading_ornament_design& design) -> Lattice { return Lattice::of(placed(design.along), placed(design.up)); }

auto lattice_of(const shading_ornament_design& design) -> Lattice {
    const double columns = design.choices.count > 0U ? design.columns : 1.0;
    const double rows = design.choices.count > 0U ? design.choices.count / columns : 1.0;
    return design.single != 0U ? Lattice::of({}, {}) : Lattice::of(columns * placed(design.along), rows * placed(design.up));
}

template <typename Item, typename Alike, typename Drawn>
auto laid_out(const std::vector<Item>& listed, const shading_ornament_design& design, Alike alike, Drawn drawn) -> std::vector<Item> {
    const std::uint32_t turns = std::clamp(design.symmetry.turns, 1U, static_cast<std::uint32_t>(shading_symmetry_turns));
    const simd_double2 glide = double{design.symmetry.glide.x} * placed(design.along) + double{design.symmetry.glide.y} * placed(design.up);
    const auto choices = borrowed(design.choices.first, design.choices.count);
    std::vector<Item> own;
    std::ranges::for_each(listed, [&](const Item& item) {
        std::ranges::for_each(std::views::indices(design.symmetry.mirrored != 0U ? 2U * turns : turns), [&](std::uint32_t index) {
            const bool mirrored = index >= turns;
            const Item next = item.moved(
                {.turn = bearing(whole_turn * (index % turns) / turns), .line = bearing(2.0 * double{design.symmetry.axis}), .glide = mirrored ? glide : simd_double2{}, .mirrored = mirrored});
            const bool known = std::ranges::any_of(own, [&](const Item& held) { return alike(held, next); });
            own.append_range(std::views::repeat(next, known ? 0 : 1));
        });
    });
    std::vector<Item> spread;
    std::ranges::for_each(std::views::indices(std::max(choices.size(), 1UZ)), [&](std::size_t index) {
        const std::size_t columns = std::max(design.columns, 1U);
        const std::uint32_t choice = choices.empty() ? 1U : choices[index].choice;
        const Move by{.glide = static_cast<double>(index % columns) * placed(design.along) + static_cast<double>(index / columns) * placed(design.up)};
        spread.append_range(own | std::views::transform([&](const Item& item) { return drawn(item.moved(by), choice); }) | std::views::join);
    });
    return spread;
}

auto listed_tiles(const shading_ornament_design& design) -> std::expected<std::vector<Tile>, field_made> {
    const auto corners = borrowed(design.corners.first, design.corners.count);
    const auto tiles = borrowed(design.tiles.first, design.tiles.count);
    std::vector<std::size_t> past(tiles.size());
    std::transform_inclusive_scan(tiles.begin(), tiles.end(), past.begin(), std::plus{}, [](const shading_ornament_tile& tile) static { return std::size_t{tile.corners}; }, 0UZ);
    const auto numbers = std::views::indices(tiles.size());
    const auto broken = std::ranges::find_if(numbers, [&](std::size_t index) { return tiles[index].corners < 3U || past[index] > corners.size(); });
    const auto listed = [&] {
        return numbers | std::views::transform([&](std::size_t index) {
            const auto own = corners.subspan(past[index] - tiles[index].corners, tiles[index].corners);
            return Tile{
                .corners = own | std::views::transform([](const shading_ornament_corner& corner) static { return placed(corner.place); }) | std::ranges::to<std::vector>(),
                .kind = tiles[index].kind,
                .skip = tiles[index].skip
            };
        }) | std::ranges::to<std::vector>();
    };
    return broken == numbers.end() ? std::expected<std::vector<Tile>, field_made>{listed()} : refused(shading_ornament_reason_corners, *broken);
}

auto spread_tiles(const std::vector<Tile>& listed, const shading_ornament_design& design) -> std::vector<Tile> {
    const auto alike = [repeat = step_of(design)](const Tile& held, const Tile& next) { return held.count() == next.count() && repeat.apart(middle_of(held.ring()), middle_of(next.ring())); };
    return laid_out(listed, design, alike, [](Tile tile, std::uint32_t choice) static {
        tile.kind += std::max(choice, 1U) - 1U;
        return choice > 0U ? std::optional{std::move(tile)} : std::nullopt;
    });
}

auto spread_bands(const std::vector<Band>& listed, const shading_ornament_design& design) -> std::vector<Band> {
    const bool panelled = design.choosing == shading_ornament_choosing_listed;
    const bool any = design.form == shading_ornament_form_drawn || !panelled;
    const auto alike = [repeat = step_of(design)](const Band& held, const Band& next) {
        const Curve own = held.curve({});
        const Curve other = next.curve({});
        return held.row.choice == next.row.choice && repeat.apart(own.at(0.5), other.at(0.5)) && std::abs(own.length() - other.length()) < seam
               && std::abs(wedge(own.heading(0.5), other.heading(0.5))) < seam;
    };
    return laid_out(listed, design, alike, [=](Band band, std::uint32_t choice) {
        const bool held = any ? choice > 0U : band.row.choice + 1U == choice;
        band.row.choice = panelled ? 0U : band.row.choice;
        return held ? std::optional{band} : std::nullopt;
    });
}

// --- [FORMS]

struct Tile_side {
    std::size_t tile;
    std::size_t index;
    Curve line;
};

auto sides_of(const std::vector<Tile>& tiles) -> std::vector<Tile_side> {
    std::vector<Tile_side> sides;
    std::ranges::for_each(std::views::indices(tiles.size()), [&](std::size_t tile) {
        sides.append_range(
            std::views::indices(tiles[tile].count()) | std::views::transform([&](std::size_t index) { return Tile_side{.tile = tile, .index = index, .line = tiles[tile].side(index)}; }));
    });
    return sides;
}

auto middles_of(const std::vector<Tile_side>& sides, const Lattice& lattice) -> Spots {
    return Spots::of(sides | std::views::transform([&](const Tile_side& side) { return lattice.homed(side.line.at(0.5)); }) | std::ranges::to<std::vector>(), lattice, seam);
}

auto side_bands(const std::vector<Tile>& tiles, const Lattice& lattice, bool merged) -> std::vector<Band> {
    const auto corners =
        tiles | std::views::transform(&Tile::corners) | std::views::join | std::views::transform([&](simd_double2 corner) { return lattice.homed(corner); }) | std::ranges::to<std::vector>();
    const auto sides = sides_of(tiles);
    const double longest = std::ranges::fold_left(sides, 0.0, [](double most, const Tile_side& side) static { return std::max(most, side.line.length()); });
    const auto spots = Spots::of(corners, lattice, longest);
    std::vector<Tile_side> parts;
    std::ranges::for_each(sides, [&](const Tile_side& side) {
        const Curve line = side.line.moved(lattice.homed(side.line.at(0.5)) - side.line.at(0.5));
        auto cuts = spots.near(line.at(0.5), 0.5 * line.length() + seam)
                    | std::views::filter([&](const Spot& spot) { return std::abs(wedge(unit(line.way()), spot.place - line.from)) < seam; })
                    | std::views::transform([&](const Spot& spot) { return std::clamp(line.share(spot.place), 0.0, 1.0); })
                    | std::ranges::to<std::vector>();
        std::ranges::sort(cuts);
        parts.append_range(
            cuts | std::views::pairwise_transform([&](double first, double last) { return Tile_side{.tile = side.tile, .index = side.index, .line = {.from = line.at(first), .to = line.at(last)}}; }));
    });
    const auto middles = middles_of(parts, lattice);
    const auto kind_of = [&](std::size_t part) { return tiles[parts[part].tile].kind; };
    const auto banded_part = [&](std::size_t index) -> std::optional<Band> {
        const Curve line = parts[index].line;
        const auto along = [&](const Spot& spot) { return spot.item != index && std::abs(wedge(unit(parts[spot.item].line.way()), unit(line.way()))) < seam && parts[spot.item].line.length() > seam; };
        auto others = middles.near(lattice.homed(line.at(0.5)), seam) | std::views::filter(along);
        const auto first = others.begin();
        const std::optional<std::uint32_t> beyond = first == others.end() ? std::nullopt : std::optional{kind_of(first->item)};
        const bool drawn = line.length() > seam && std::ranges::none_of(others, [&](const Spot& spot) { return spot.item < index; }) && !(merged && beyond == kind_of(index));
        return drawn ? std::optional{Band{.row = banded(still(line.from), still(line.to)), .kinds = {kind_of(index), beyond}}} : std::nullopt;
    };
    return std::views::indices(parts.size()) | std::views::transform(banded_part) | std::views::join | std::ranges::to<std::vector>();
}

auto closed(const std::vector<Tile>& tiles, const Lattice& lattice) -> std::expected<void, field_made> {
    const auto sides = sides_of(tiles);
    const auto middles = middles_of(sides, lattice);
    const auto lone = std::ranges::find_if(sides, [&](const Tile_side& side) {
        return std::ranges::none_of(middles.near(lattice.homed(side.line.at(0.5)), seam), [&](const Spot& spot) { return simd_length(sides[spot.item].line.way() + side.line.way()) < seam; });
    });
    return lone == sides.end() ? std::expected<void, field_made>{} : refused(shading_ornament_reason_open, lone->tile, lone->index);
}

struct Paired {
    Side leaving;
    Side reaching;
    shading_ornament_end tip;
    std::array<std::size_t, 2> sides;
    std::array<double, 2> rank;
};

auto pairs_of(const Tile& tile, simd_double2 angle, double split) -> std::vector<Paired> {
    const std::size_t count = tile.count();
    const auto touched = [&](std::size_t index, double sense) {
        const Curve side = tile.side(index);
        return Side{.contact = side.at(0.5 - sense * split), .heading = unit(side.way()), .sense = sense};
    };
    const auto paired = [&](std::size_t from, std::size_t onto) {
        const Side leaving = touched(from, 1.0);
        const Side reaching = touched(onto, -1.0);
        const shading_ornament_end tip = met(leaving, reaching);
        const simd_double2 out = placed(shading_ornament_place(tip, packed(angle))) - leaving.contact;
        const double first = simd_dot(out, leaving.way(angle));
        const double second = simd_dot(reaching.contact - leaving.contact - out, reaching.way(angle));
        const bool leaning = std::abs(wedge(leaving.way(angle), out)) > 0.1 * first;
        const auto held = [&] { return Paired{.leaving = leaving, .reaching = reaching, .tip = tip, .sides = {from, onto}, .rank = {leaning ? 1.0 : 0.0, first + second}}; };
        return first > 0.0 && second > 0.0 ? std::optional{held()} : std::nullopt;
    };
    const auto next = [&] {
        const std::size_t passed = std::clamp(std::size_t{tile.skip}, 1UZ, (count - 1UZ) / 2UZ);
        return std::views::indices(count)
               | std::views::transform([&, passed](std::size_t index) { return paired(index, (index + passed) % count); })
               | std::views::join
               | std::ranges::to<std::vector>();
    };
    const auto nearest = [&] {
        auto every = std::views::indices(count * count)
                     | std::views::filter([&](std::size_t index) { return index / count != index % count; })
                     | std::views::transform([&](std::size_t index) { return paired(index / count, index % count); })
                     | std::views::join
                     | std::ranges::to<std::vector>();
        std::ranges::stable_sort(every, {}, &Paired::rank);
        return std::ranges::fold_left(every, std::vector<Paired>{}, [](std::vector<Paired> held, const Paired& pair) static {
            const bool taken = std::ranges::any_of(held, [&](const Paired& other) { return other.sides[0] == pair.sides[0] || other.sides[1] == pair.sides[1]; });
            held.append_range(std::views::repeat(pair, taken ? 0 : 1));
            return held;
        });
    };
    return tile.convex() ? next() : nearest();
}

auto strap_bands(const std::vector<Tile>& tiles, simd_double2 angle, double split) -> std::expected<std::vector<Band>, field_made> {
    const auto pairs = tiles | std::views::transform([&](const Tile& tile) { return pairs_of(tile, angle, split); }) | std::ranges::to<std::vector>();
    const auto numbers = std::views::indices(tiles.size());
    const auto broken = std::ranges::find_if(numbers, [&](std::size_t index) { return pairs[index].size() != tiles[index].count(); });
    const auto missed = [&] {
        const auto lone = [&](std::size_t side) { return std::ranges::none_of(pairs[*broken], [&](const Paired& pair) { return pair.sides[0] == side; }); };
        return refused(shading_ornament_reason_contact, *broken, *std::ranges::find_if(std::views::indices(tiles[*broken].count()), lone));
    };
    const auto strapped = [&] {
        return pairs
               | std::views::join
               | std::views::transform([](const Paired& pair) static {
                     return std::array{
                         Band{.row = banded(still(pair.leaving.contact), pair.tip), .side = pair.leaving}, Band{.row = banded(pair.tip, still(pair.reaching.contact)), .side = pair.reaching}
                     };
                 })
               | std::views::join
               | std::ranges::to<std::vector>();
    };
    return broken == numbers.end() ? std::expected<std::vector<Band>, field_made>{strapped()} : missed();
}

auto join_bands(const std::vector<Tile>& tiles, const shading_ornament_design& design) -> std::expected<std::vector<Band>, field_made> {
    const auto joins = borrowed(design.joins.first, design.joins.count);
    const auto sides = sides_of(tiles);
    const auto sound = [&](const shading_ornament_join& join) { return join.from < sides.size() && join.to < sides.size() && join.from != join.to && sides[join.from].tile == sides[join.to].tile; };
    const auto broken = std::ranges::find_if_not(joins, sound);
    const auto drawn = [&] {
        return joins | std::views::transform([&](const shading_ornament_join& join) {
            return Band{.row = banded(still(sides[join.from].line.at(0.5)), still(sides[join.to].line.at(0.5)), join.bulge, join.choice), .stated = double{join.level}};
        }) | std::ranges::to<std::vector>();
    };
    return broken == joins.end() ? std::expected<std::vector<Band>, field_made>{spread_bands(drawn(), design)}
                                 : refused(shading_ornament_reason_join, static_cast<std::size_t>(std::ranges::distance(joins.begin(), broken)));
}

auto arc_bands(const shading_ornament_design& design) -> std::vector<Band> {
    const auto drawn = borrowed(design.arcs.first, design.arcs.count) | std::views::transform([](const shading_ornament_arc& arc) static {
        const bool own = arc.widths.x == 0.0F && arc.widths.y == 0.0F;
        return Band{.row = banded(still(placed(arc.from), own ? 1.0F : arc.widths.x), still(placed(arc.to), own ? 1.0F : arc.widths.y), arc.bulge)};
    });
    return spread_bands(drawn | std::ranges::to<std::vector>(), design);
}

auto dots(const std::vector<Tile>& tiles) -> std::vector<Band> {
    return tiles | std::views::transform([](const Tile& tile) static {
        constexpr double speck = 0x1p-11;
        const simd_double2 middle = middle_of(tile.ring());
        const simd_double2 beside_it = simd_make_double2(speck, 0.0);
        return Band{.row = banded(still(middle - beside_it), still(middle + beside_it))};
    }) | std::ranges::to<std::vector>();
}

auto bands_of(const std::vector<Tile>& listed, const std::vector<Tile>& spread, const Lattice& lattice, const shading_ornament_design& design, simd_double2 angle)
    -> std::expected<std::vector<Band>, field_made> {
    switch (design.form) {
    case shading_ornament_form_sides:
        return side_bands(spread, lattice, design.merged != 0U);
    case shading_ornament_form_contact:
        return (lattice.repeats() && design.choices.count == 0U ? closed(spread, lattice) : std::expected<void, field_made>{}).and_then([&] {
            return strap_bands(spread, angle, double{design.split});
        });
    case shading_ornament_form_joins:
        return join_bands(listed, design);
    case shading_ornament_form_drawn:
        return design.arcs.count > 0U ? arc_bands(design) : dots(spread);
    }
    __builtin_verbose_trap("ornament", "a design takes a form no case names");
}

// --- [NET]

auto parted(const std::vector<Band>& bands, const Lattice& lattice, simd_double2 angle) -> std::vector<Band> {
    struct Cut {
        double share;
        shading_ornament_end end;
    };

    const auto homed = bands | std::views::transform([&](const Band& band) {
        const simd_double2 middle = band.curve(angle).at(0.5);
        return band.moved({.glide = lattice.homed(middle) - middle});
    }) | std::ranges::to<std::vector>();
    const auto curves = homed | std::views::transform([&](const Band& band) { return band.curve(angle); }) | std::ranges::to<std::vector>();
    const double longest = std::ranges::fold_left(curves, 0.0, [](double most, const Curve& curve) static { return std::max(most, curve.length()); });
    const auto spots = Spots::of(curves | std::views::transform([](const Curve& curve) static { return curve.at(0.5); }) | std::ranges::to<std::vector>(), lattice, longest);
    std::vector<Band> parts;
    std::ranges::for_each(std::views::indices(homed.size()), [&](std::size_t index) {
        const Band& band = homed[index];
        const Curve& curve = curves[index];
        std::vector<Cut> cuts{{.share = 0.0, .end = band.row.from}, {.share = 1.0, .end = band.row.to}};
        const auto beside_it = [&](const Spot& spot) { return homed[spot.item].row.choice == band.row.choice && (spot.item != index || spot.step.x != 0 || spot.step.y != 0); };
        std::ranges::for_each(spots.near(curve.at(0.5), 0.5 * (curve.length() + longest) + seam) | std::views::filter(beside_it), [&](const Spot& spot) {
            const Band other = homed[spot.item].moved({.glide = lattice.offset(spot.step)});
            const auto sliding = [&](simd_double2 place) {
                const shading_ornament_end held = band.side.sense > 0.0 ? met(band.side, other.side) : met(other.side, band.side);
                const bool slid = band.side.sense * other.side.sense < 0.0 && simd_distance(placed(shading_ornament_place(held, packed(angle))), place) < seam;
                return slid ? held : still(place);
            };
            const auto within = [](const Crossed& at) static { return at.first > seam && at.first < 1.0 - seam && at.second > -seam && at.second < 1.0 + seam; };
            cuts.append_range(
                crossings(curve, other.curve(angle)) | std::views::filter(within) | std::views::transform([&](const Crossed& at) { return Cut{.share = at.first, .end = sliding(at.place)}; }));
        });
        std::ranges::stable_sort(cuts, {}, &Cut::share);
        const auto repeated = std::ranges::unique(cuts, [](const Cut& first, const Cut& second) static { return second.share - first.share < seam; });
        cuts.erase(repeated.begin(), repeated.end());
        parts.append_range(cuts | std::views::pairwise_transform([&](const Cut& first, const Cut& last) {
            Band part = band;
            part.row.from = first.end;
            part.row.to = last.end;
            part.row.from.width = std::lerp(band.row.from.width, band.row.to.width, static_cast<float>(first.share));
            part.row.to.width = std::lerp(band.row.from.width, band.row.to.width, static_cast<float>(last.share));
            part.row.bulge = static_cast<float>(std::tan(std::atan(double{band.row.bulge}) * (last.share - first.share)));
            return part;
        }));
    });
    return parts;
}

auto joined(std::vector<Band> bands, const Lattice& lattice, simd_double2 angle) -> Net {
    struct Through {
        std::size_t first;
        std::size_t second;
        std::array<double, 2> rank;
    };

    Net net{.lattice = lattice, .angle = angle, .bands = std::move(bands)};
    const auto homed = net.tips() | std::views::transform([&](std::size_t tip) { return lattice.homed(net.curve(tip).from); }) | std::ranges::to<std::vector>();
    const auto spots = Spots::of(homed, lattice, seam);
    const auto choice = [&](std::size_t tip) { return net.bands[tip / 2UZ].row.choice; };
    std::ranges::for_each(net.tips(), [&](std::size_t tip) {
        const std::size_t first =
            std::ranges::fold_left(spots.near(homed[tip], seam), tip, [&](std::size_t held, const Spot& spot) { return choice(spot.item) == choice(tip) ? std::min(held, spot.item) : held; });
        net.node_of.push_back(first == tip ? net.nodes.size() : net.node_of[first]);
        net.nodes.resize(std::max(net.nodes.size(), net.node_of[tip] + 1UZ));
        net.nodes[net.node_of[tip]].push_back(tip);
    });
    net.mates.resize(homed.size(), unmated);
    std::ranges::for_each(net.nodes, [&](std::vector<std::size_t>& node) {
        const auto bend = [&](std::size_t tip) {
            const Curve curve = net.curve(tip);
            return curve.bulge == 0.0 ? 0.0 : std::copysign(1.0 / curve.radius(), curve.bulge);
        };
        const auto around = [&](std::size_t tip) {
            const double turn = std::atan2(net.away(tip).y, net.away(tip).x) / whole_turn;
            return std::array{std::fmod(std::round((turn - std::floor(turn)) * 0x1p20), 0x1p20), bend(tip)};
        };
        std::ranges::stable_sort(node, {}, around);
        const std::size_t count = node.size();
        const bool strapped = count == 4UZ && std::ranges::all_of(node, [&](std::size_t tip) { return net.bands[tip / 2UZ].side.sense != 0.0; });
        auto ways = std::views::indices(count * count) | std::views::filter([&](std::size_t index) { return index / count < index % count; }) | std::views::transform([&](std::size_t index) {
            const std::size_t first = node[index / count];
            const std::size_t second = node[index % count];
            const bool through = count == 2UZ || (strapped && index % count - index / count == 2UZ);
            const double lean = through ? -1.0 : std::round(simd_dot(net.away(first), net.away(second)) * 1e6) * 1e-6;
            return Through{.first = first, .second = second, .rank = {lean, std::abs(bend(first) + bend(second))}};
        }) | std::ranges::to<std::vector>();
        std::ranges::stable_sort(ways, {}, &Through::rank);
        std::ranges::for_each(ways, [&](const Through& way) {
            const bool free = net.mates[way.first] == unmated && net.mates[way.second] == unmated && way.rank[0] < -0.6;
            net.mates[way.first] = free ? way.second : net.mates[way.first];
            net.mates[way.second] = free ? way.first : net.mates[way.second];
        });
        std::ranges::for_each(node, [&](std::size_t tip) {
            const std::size_t mate = net.mates[tip];
            const simd_double2 halving = mate == unmated ? simd_double2{} : net.away(tip) + net.away(mate);
            shading_ornament_end& end = net.end(tip);
            end.inward = slides(end) ? end.inward : packed(unit(halving));
            end.joint = simd_length(halving) > 1e-3 ? shading_ornament_joint_mitered : mate != unmated ? shading_ornament_joint_straight : shading_ornament_joint_round;
        });
    });
    return net;
}

auto stranded(Net net) -> Net {
    struct Walk {
        std::size_t tip;
        std::size_t steps;
        std::uint32_t strand;
    };

    std::vector<bool> passed(net.bands.size());
    std::uint32_t strands = 0U;
    const auto numbered = [&](std::size_t first) {
        const auto back = [&](const Walk& walk) -> std::optional<Walk> {
            const std::size_t mate = net.mates[walk.tip];
            return mate == unmated || mate / 2UZ == first || walk.steps > net.bands.size() ? std::nullopt : std::optional{Walk{.tip = mate ^ 1UZ, .steps = walk.steps + 1UZ, .strand = walk.strand}};
        };
        const auto forward = [&](const Walk& walk) -> std::optional<Walk> {
            net.bands[walk.tip / 2UZ].row.strand = walk.strand;
            net.end(walk.tip).passed = static_cast<float>(walk.steps);
            net.end(walk.tip ^ 1UZ).passed = static_cast<float>(walk.steps + 1UZ);
            passed[walk.tip / 2UZ] = true;
            const std::size_t mate = net.mates[walk.tip ^ 1UZ];
            return mate == unmated || passed[mate / 2UZ] ? std::nullopt : std::optional{Walk{.tip = mate, .steps = walk.steps + 1UZ, .strand = walk.strand}};
        };
        const Walk start = settled(Walk{.tip = 2UZ * first, .steps = 0UZ, .strand = strands}, back);
        strands = settled(Walk{.tip = net.mates[start.tip] == unmated ? start.tip : 2UZ * first, .steps = 0UZ, .strand = strands}, forward).strand + 1U;
    };
    std::ranges::for_each(std::views::indices(net.bands.size()) | std::views::filter([&](std::size_t band) { return !passed[band]; }), numbered);
    return net;
}

auto leveled(Net net) -> Net {
    struct Wanted {
        std::size_t tip;
        double level;
    };

    struct Raised {
        std::size_t place;
        std::size_t clashes;
    };

    std::vector<double> levels(net.mates.size());
    const auto crossing = net.nodes | std::views::transform([&](const auto& node) { return net.crosses(node); }) | std::ranges::to<std::vector<bool>>();
    const auto stated = [&](std::size_t tip) { return net.bands[tip / 2UZ].stated; };
    const auto next = [&](std::size_t tip) -> std::optional<std::size_t> {
        const std::size_t reached = settled(tip ^ 1UZ, [&](std::size_t far) -> std::optional<std::size_t> {
            const std::size_t mate = net.mates[far];
            return crossing[net.node_of[far]] || mate == unmated || mate == tip ? std::nullopt : std::optional{mate ^ 1UZ};
        });
        return crossing[net.node_of[reached]] ? std::optional{reached} : std::nullopt;
    };
    const auto raised = [&](std::size_t start) {
        std::vector<Wanted> waiting{{.tip = start, .level = 1.0}};
        const auto visited = [&](const Raised& held) {
            const Wanted own = waiting[held.place];
            const bool clash = levels[own.tip] * own.level < 0.0 && stated(own.tip) == 0.0;
            std::ranges::for_each(net.nodes[net.node_of[own.tip]] | std::views::take(levels[own.tip] == 0.0 ? 4 : 0), [&](std::size_t end) {
                levels[end] = end == own.tip || end == net.mates[own.tip] ? own.level : -own.level;
                waiting.append_range(next(end).transform([&](std::size_t far) { return Wanted{.tip = far, .level = -levels[end]}; }));
            });
            return Raised{.place = held.place + 1UZ, .clashes = held.clashes + (clash ? 1UZ : 0UZ)};
        };
        const auto step = [&](const Raised& held) { return held.place == waiting.size() ? std::nullopt : std::optional{visited(held)}; };
        net.clashes += settled(Raised{.place = 0UZ, .clashes = 0UZ}, step).clashes;
    };
    const auto crossed = [&](const auto& node) { return net.crosses(node); };
    std::ranges::for_each(net.nodes | std::views::filter(crossed) | std::views::join, [&](std::size_t tip) { levels[tip] = stated(tip); });
    std::ranges::for_each(net.nodes | std::views::filter(crossed), [&](const auto& node) {
        const auto lead = std::ranges::find_if(node, [&](std::size_t tip) { return tip % 2UZ == 0UZ && net.bands[tip / 2UZ].side.sense > 0.0 && !slides(net.end(tip)); });
        const std::size_t first = lead == node.end() ? node.front() : *lead;
        std::ranges::for_each(std::views::repeat(first, levels[first] == 0.0 ? 1 : 0), raised);
    });
    std::ranges::for_each(net.tips(), [&](std::size_t tip) { net.end(tip).level = static_cast<float>(levels[tip]); });
    return net;
}

auto freed(Net net) -> Net {
    const auto lengths = net.bands | std::views::transform([&](const Band& band) { return band.curve(net.angle).length(); }) | std::ranges::to<std::vector>();
    const auto start = net.tips() | std::views::transform([&](std::size_t tip) { return net.nodes[net.node_of[tip]].size() > 2UZ ? 0.0 : endless; }) | std::ranges::to<std::vector<double>>();
    const auto ways = settled(start, [&](const std::vector<double>& held) -> std::optional<std::vector<double>> {
        const auto over = [&](std::size_t tip) { return std::min(held[tip], held[tip ^ 1UZ] + lengths[tip / 2UZ]); };
        auto next =
            net.tips() | std::views::transform([&](std::size_t tip) { return std::min(over(tip), over(net.mates[tip] == unmated ? tip : net.mates[tip])); }) | std::ranges::to<std::vector<double>>();
        return next == held ? std::nullopt : std::optional{std::move(next)};
    });
    const double longest = std::ranges::fold_left(ways | std::views::filter([](double way) static { return std::isfinite(way); }), 0.0, std::ranges::max);
    std::ranges::for_each(net.tips(), [&](std::size_t tip) { net.end(tip).freedom = static_cast<float>(std::isfinite(ways[tip]) ? ways[tip] / std::max(longest, seam) : 1.0); });
    return net;
}

auto woven(const std::vector<Band>& bands, const Lattice& lattice, simd_double2 angle) -> Net {
    struct Widened {
        simd_double2 first;
        simd_double2 second;
        std::vector<simd_double2> copies;
    };

    const simd_double2 along = lattice.open[0] ? simd_double2{} : lattice.along;
    const simd_double2 up = lattice.open[1] ? simd_double2{} : lattice.up;
    const simd_double2 origin{};
    const Widened own{.first = along, .second = up, .copies = {origin}};
    const Widened doubled{.first = 2.0 * along, .second = 2.0 * up, .copies = {origin, along, up, along + up}};
    const std::vector plane{
        own,
        Widened{.first = along + up, .second = up - along, .copies = {origin, along}},
        Widened{.first = 2.0 * along, .second = up, .copies = {origin, along}},
        Widened{.first = along, .second = 2.0 * up, .copies = {origin, up}},
        doubled
    };
    const std::vector run{own, Widened{.first = doubled.first, .second = doubled.second, .copies = {origin, along + up}}};
    const auto& tried = lattice.repeats() ? plane : run;
    const auto made = [&](std::size_t index) {
        const Lattice wide = Lattice::of(tried[index].first, tried[index].second);
        const auto copied = tried[index].copies
                            | std::views::transform([&](simd_double2 offset) { return bands | std::views::transform([=](const Band& band) { return band.moved({.glide = offset}); }); })
                            | std::views::join
                            | std::ranges::to<std::vector>();
        return leveled(stranded(joined(parted(copied, wide, angle), wide, angle)));
    };
    const std::size_t most = lattice.open[0] && lattice.open[1] ? 1UZ : tried.size();

    struct Attempt {
        std::size_t index;
        Net net;
    };

    const Attempt last = settled(Attempt{.index = 0UZ, .net = made(0UZ)}, [&](const Attempt& attempt) {
        const std::size_t next = attempt.index + 1UZ;
        return attempt.net.clashes == 0UZ || next == most ? std::nullopt : std::optional{Attempt{.index = next, .net = made(next)}};
    });
    return last.net.clashes == 0UZ ? last.net : made(0UZ);
}

// --- [PIECES]

struct Edge_walked {
    std::size_t tip;
    simd_double2 shift;
};

struct Walked {
    std::vector<Edge_walked> edges;
    std::vector<Curve> ring;
    double area;
    simd_double2 middle;
};

auto walks(const Net& net) -> std::vector<Walked> {
    struct Step {
        std::size_t tip;
        simd_double2 place;
    };

    std::vector<bool> passed(net.mates.size());
    std::vector<Walked> found;
    const auto next = [&](std::size_t tip) {
        const auto& node = net.nodes[net.node_of[tip ^ 1UZ]];
        const auto here = static_cast<std::size_t>(std::ranges::distance(node.begin(), std::ranges::find(node, tip ^ 1UZ)));
        return node[(here + node.size() - 1UZ) % node.size()];
    };
    std::ranges::for_each(net.tips() | std::views::filter([&](std::size_t tip) { return !passed[tip]; }), [&](std::size_t first) {
        Walked walk{};
        const simd_double2 start = net.curve(first).from;
        const Step last = settled(Step{.tip = first, .place = start}, [&](const Step& step) {
            const auto advanced = [&] {
                const Curve edge = net.curve(step.tip);
                passed[step.tip] = true;
                walk.edges.push_back({.tip = step.tip, .shift = step.place - edge.from});
                walk.ring.push_back(edge.moved(step.place - edge.from));
                return Step{.tip = next(step.tip), .place = step.place + edge.way()};
            };
            return passed[step.tip] ? std::nullopt : std::optional{advanced()};
        });
        walk.area = simd_distance(last.place, start) < seam * static_cast<double>(walk.ring.size() + 1UZ) ? enclosed(walk.ring) : 0.0;
        walk.middle = middle_of(walk.ring);
        found.push_back(std::move(walk));
    });
    return found;
}

auto pieced(Net net) -> Net {
    struct Around {
        std::size_t piece;
        simd_int2 step;
    };

    constexpr double least = 1e-9;
    const auto found = walks(net);
    const auto encloses = [](const Walked& walk) static { return walk.area > least; };
    const auto owned = [&](const Edge_walked& edge, std::size_t piece, simd_int2 step) {
        shading_ornament_band& row = net.bands[edge.tip / 2UZ].row;
        (edge.tip % 2UZ == 0UZ ? row.left : row.right) = worded(piece, step);
    };
    const auto shifted = [](const std::vector<Curve>& ring, simd_double2 offset) static {
        return ring | std::views::transform([=](const Curve& side) { return side.moved(offset); }) | std::ranges::to<std::vector>();
    };
    std::ranges::for_each(found | std::views::filter(encloses), [&](const Walked& walk) {
        const simd_double2 home = net.lattice.homed(walk.middle) - walk.middle;
        std::ranges::for_each(walk.edges, [&](const Edge_walked& edge) { owned(edge, net.pieces.size(), net.lattice.apart(-home - edge.shift, {}).value_or(simd_int2{})); });
        const auto told = walk.edges | std::views::transform([&](const Edge_walked& edge) { return net.bands[edge.tip / 2UZ].kinds[edge.tip % 2UZ]; });
        const auto kind = std::ranges::find_if(told, [](const auto& held) static { return held.has_value(); });
        net.pieces.push_back({.rings = {shifted(walk.ring, home)}, .area = walk.area, .middle = walk.middle + home, .kind = kind == told.end() ? std::nullopt : *kind});
    });
    const std::size_t closed = net.pieces.size();
    const double ground = std::abs(net.lattice.area()) - std::ranges::fold_left(net.pieces | std::views::transform(&Piece::area), 0.0, std::plus{});
    const double widest = std::ranges::fold_left(net.pieces, 0.0, [](double most, const Piece& piece) static {
        return std::max(most, std::ranges::max(piece.rings.front() | std::views::transform([&](const Curve& side) { return simd_distance(side.from, piece.middle); })));
    });
    const auto steps = net.lattice.window(2.0 * widest + simd_length(net.lattice.along) + simd_length(net.lattice.up));
    std::ranges::for_each(found | std::views::filter(std::not_fn(encloses)), [&](const Walked& walk) {
        const Curve& edge = walk.ring.front();
        const simd_double2 inside = edge.at(0.5) + 10.0 * seam * beside(edge.heading(0.5));
        const auto held = std::views::indices(closed)
                          | std::views::transform([&](std::size_t piece) { return steps | std::views::transform([piece](simd_int2 step) { return Around{.piece = piece, .step = step}; }); })
                          | std::views::join
                          | std::views::filter([&](const Around& own) { return holds(net.pieces[own.piece], inside - net.lattice.offset(own.step)); })
                          | std::ranges::to<std::vector>();
        const auto around = std::ranges::min_element(held, {}, [&](const Around& own) { return net.pieces[own.piece].area; });
        const bool enclosed_by = around != held.end();
        const bool running = !enclosed_by && net.lattice.repeats();
        net.pieces.append_range(std::views::repeat(Piece{.rings = {}, .area = -std::max(ground, least), .middle = {}}, running && net.pieces.size() == closed ? 1 : 0));
        std::ranges::for_each(walk.edges, [&](const Edge_walked& own) {
            const simd_int2 apart = net.lattice.apart({}, own.shift).value_or(simd_int2{});
            owned(own, enclosed_by ? around->piece : running ? closed : std::size_t{shading_ornament_no_piece}, enclosed_by ? around->step + apart : simd_int2{});
        });
        std::ranges::for_each(
            std::ranges::subrange(around, held.end()) | std::views::take(1), [&](const Around& own) { net.pieces[own.piece].rings.push_back(shifted(walk.ring, -net.lattice.offset(own.step))); });
    });

    struct Shape {
        double area;
        std::size_t corners;
    };

    const auto shape_of = [](const Piece& piece) static {
        const auto summed = [](Shape sum, const std::vector<Curve>& ring) static { return Shape{.area = sum.area + enclosed(ring), .corners = sum.corners + ring.size()}; };
        return std::ranges::fold_left(piece.rings, Shape{.area = piece.rings.empty() ? piece.area : 0.0, .corners = 0UZ}, summed);
    };
    const auto alike = [](const Shape& first, const Shape& second) static { return first.corners == second.corners && std::abs(first.area - second.area) < 1e-3; };
    auto shapes = net.pieces | std::views::transform(shape_of) | std::ranges::to<std::vector>();
    std::ranges::sort(shapes, {}, [](const Shape& shape) static { return std::array{static_cast<double>(shape.corners), shape.area}; });
    const auto repeated = std::ranges::unique(shapes, alike);
    shapes.erase(repeated.begin(), repeated.end());
    std::ranges::stable_sort(shapes, std::ranges::greater{}, &Shape::area);
    std::ranges::for_each(net.pieces, [&](Piece& piece) {
        const Shape own = shape_of(piece);
        const auto shape = std::ranges::find_if(shapes, [&](const Shape& held) { return alike(held, own); });
        piece.area = own.area;
        piece.kind = piece.kind.value_or(static_cast<std::uint32_t>(std::ranges::distance(shapes.begin(), shape)));
    });
    return net;
}

// --- [ROWS]

struct Buckets {
    simd_double2 low;
    simd_double2 span;
    std::uint32_t side;
    std::vector<shading_ornament_bucket> buckets;
    std::vector<std::uint32_t> entries;
};

auto angles_of(const Made& made) -> std::vector<simd_double2> {
    const double own = std::atan2(made.net.angle.y, made.net.angle.x);
    const auto [least, most] = made.contact;
    return most > least ? std::vector{bearing(least), bearing(0.5 * (least + own)), bearing(own), bearing(0.5 * (own + most)), bearing(most)} : std::vector{bearing(own)};
}

auto pointed(const Net& net, const std::vector<simd_double2>& angles) -> double {
    constexpr double sharpest = 8.0;
    return std::ranges::fold_left(net.tips() | std::views::filter([&](std::size_t tip) { return net.end(tip).joint == shading_ornament_joint_mitered; }), 1.0, [&](double most, std::size_t tip) {
        return std::ranges::fold_left(angles, most, [&](double held, simd_double2 angle) {
            const Curve curve = net.bands[tip / 2UZ].curve(angle);
            const double across = std::abs(wedge(curve.heading(tip % 2UZ == 0UZ ? 0.0 : 1.0), placed(net.end(tip).inward)));
            return std::max(held, 1.0 / std::max(across, 1.0 / sharpest));
        });
    });
}

auto bucketed(const Net& net, const std::vector<simd_double2>& angles, double reach, double strayed) -> Buckets {
    struct Held {
        std::vector<Curve> curves;
        double slack;
    };

    struct Reach {
        double least;
        double most;
    };

    const Lattice& lattice = net.lattice;
    const auto held = net.bands | std::views::transform([&](const Band& band) {
        const auto curves = angles | std::views::transform([&](simd_double2 angle) { return band.curve(angle); }) | std::ranges::to<std::vector>();
        const auto moved = [](const Curve& first, const Curve& second) static { return 0.5 * std::max(simd_distance(first.from, second.from), simd_distance(first.to, second.to)); };
        const double slack = std::ranges::fold_left(curves | std::views::pairwise_transform(moved), 0.0, std::ranges::max);
        return Held{.curves = curves, .slack = slack};
    }) | std::ranges::to<std::vector>();
    const auto middles = held | std::views::transform([&](const Held& band) { return band.curves[angles.size() / 2UZ].at(0.5); }) | std::ranges::to<std::vector>();
    const double wide = std::ranges::fold_left(std::views::indices(held.size()), 0.0, [&](double most, std::size_t band) {
        return std::ranges::fold_left(
            held[band].curves, most, [&](double farthest, const Curve& curve) { return std::max(farthest, simd_distance(curve.at(0.5), middles[band]) + 0.5 * curve.length() + held[band].slack); });
    });
    const auto shares = held | std::views::transform(&Held::curves) | std::views::join | std::views::transform([&](const Curve& curve) {
        return std::array{lattice.shares(curve.from), lattice.shares(curve.at(0.5)), lattice.shares(curve.to)};
    }) | std::ranges::to<std::vector>();
    const simd_double2 margin = simd_make_double2(reach / lattice.height(0UZ), reach / lattice.height(1UZ));
    const simd_double2 least =
        std::ranges::fold_left(shares | std::views::join, simd_make_double2(endless, endless), [](simd_double2 first, simd_double2 second) static { return simd_min(first, second); }) - margin;
    const simd_double2 most =
        std::ranges::fold_left(shares | std::views::join, simd_make_double2(-endless, -endless), [](simd_double2 first, simd_double2 second) static { return simd_max(first, second); }) + margin;
    const simd_double2 low = simd_make_double2(lattice.open[0] ? least.x : 0.0, lattice.open[1] ? least.y : 0.0);
    const simd_double2 span = simd_make_double2(lattice.open[0] ? most.x - least.x : 1.0, lattice.open[1] ? most.y - least.y : 1.0);
    const auto side = static_cast<std::uint32_t>(std::clamp(std::ceil(std::sqrt(8.0 * static_cast<double>(held.size()))), 1.0, 1024.0));
    const simd_double2 column = span.x / side * lattice.along;
    const simd_double2 row = span.y / side * lattice.up;
    const double radius = 0.5 * std::max(simd_length(column + row), simd_length(column - row)) + strayed;
    const auto spots = Spots::of(middles, lattice, reach + wide + 2.0 * radius + simd_length(lattice.along) + simd_length(lattice.up));
    const auto distances = [&](const Spot& spot, simd_double2 middle) {
        const Held& band = held[spot.item];
        const auto [nearest, farthest] = std::ranges::minmax(band.curves | std::views::transform([&](const Curve& curve) { return curve.distance(middle - (spot.place - middles[spot.item])); }));
        return Reach{.least = nearest - band.slack, .most = farthest + band.slack};
    };
    Buckets made{.low = low, .span = span, .side = side, .buckets = {}, .entries = {}};
    std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t bucket) {
        const simd_double2 share = low + (simd_double(simd_make_uint2(bucket % side, bucket / side)) + 0.5) * span / side;
        const simd_double2 middle = share.x * lattice.along + share.y * lattice.up;
        const auto nearest = [&](double held_within) {
            return std::ranges::fold_left(spots.near(middle, held_within), endless, [&](double found, const Spot& spot) { return std::min(found, distances(spot, middle).most); });
        };
        const double seen = settled(wide + radius, [&](double within) { return std::isfinite(nearest(within)) ? std::nullopt : std::optional{2.0 * within}; });
        const double limit = std::max(reach, nearest(nearest(seen) + wide) + radius) + radius;
        const auto first = static_cast<std::uint32_t>(made.entries.size());
        made.entries.append_range(spots.near(middle, limit + wide) | std::views::filter([&](const Spot& spot) {
            return distances(spot, middle).least <= limit;
        }) | std::views::transform([](const Spot& spot) static { return worded(spot.item, spot.step); }));
        made.buckets.push_back({.first = first, .count = static_cast<std::uint32_t>(made.entries.size()) - first});
    });
    return made;
}

struct Meeting {
    double overlap;
    double crossings;
};

auto meeting(const Net& net, const std::vector<std::size_t>& node) -> Meeting {
    constexpr double flattest = 0.1;
    const std::size_t count = node.size();
    const auto width = [&](std::size_t tip) { return double{net.end(tip).width}; };
    const auto turn = [&](std::size_t index) {
        const simd_double2 own = net.away(node[index]);
        const simd_double2 next = net.away(node[(index + 1UZ) % count]);
        const double angle = std::atan2(wedge(own, next), simd_dot(own, next));
        return count == 1UZ ? whole_turn : angle < 0.0 ? angle + whole_turn : angle;
    };
    const auto shared = [&](double sum, std::size_t index) {
        const double angle = turn(index);
        const double area = angle < std::numbers::pi ? 0.25 / std::max(std::tan(0.5 * angle), flattest) : -0.125 * (angle - std::numbers::pi);
        return sum + area * width(node[index]) * width(node[(index + 1UZ) % count]);
    };
    const bool rounded = std::ranges::any_of(node, [&](std::size_t tip) { return net.end(tip).joint == shading_ornament_joint_round; });
    const auto crossed = [&] { return width(node[0]) / std::max(std::abs(std::sin(turn(0UZ))), flattest); };
    return {.overlap = rounded || count > 2UZ ? std::ranges::fold_left(std::views::indices(count), 0.0, shared) : 0.0, .crossings = net.crosses(node) ? crossed() : 0.0};
}

auto written(const Made& made, const shading_ornament_design& design, const shading_ornament_strap& strap) -> std::vector<std::byte> {
    const Net& net = made.net;
    const auto eased = [](double share) static { return share * share * (3.0 - 2.0 * share); };
    const auto weighed = [&](auto weight) {
        return std::ranges::fold_left(net.bands, 0.0, [&](double sum, const Band& band) {
            const double ends = weight(band.row.from) + weight(band.row.to);
            return sum + 0.5 * ends * band.curve(net.angle).length();
        }) / made.choices;
    };
    const double total = weighed([](const shading_ornament_end& end) static { return double{end.width}; });
    const double freed_length = weighed([&](const shading_ornament_end& end) { return double{end.width} * eased(double{end.freedom}); });
    const Meeting met = std::ranges::fold_left(net.nodes, Meeting{}, [&](Meeting sum, const auto& node) {
        const Meeting own = meeting(net, node);
        return Meeting{.overlap = sum.overlap + own.overlap / made.choices, .crossings = sum.crossings + own.crossings / made.choices};
    });
    const double widest = std::ranges::fold_left(net.tips(), 1.0, [&](double most, std::size_t tip) { return std::max(most, double{net.end(tip).width}); });
    const auto angles = angles_of(made);
    const double strayed = std::numbers::sqrt2 * double{shading_ornament_farthest_stray} * double{strap.stray};
    const double half_step = 0.5 * (simd_length(net.lattice.along) + simd_length(net.lattice.up));
    const bool closed = !net.pieces.empty() && made.contact[1] <= made.contact[0] && std::ranges::none_of(net.pieces, [](const Piece& piece) static { return piece.area < 0.0; });
    const double largest = std::ranges::fold_left(net.pieces | std::views::transform(&Piece::area), 0.0, std::ranges::max);
    const double farthest = net.lattice.repeats() ? strayed + (closed ? std::min(half_step, std::sqrt(largest / std::numbers::pi)) : half_step) : endless;
    const double half_width = std::min(0.5 * double{strap.width} * widest * (1.0 + double{strap.swell}) + double{design.give.y}, farthest);
    const double finest = 0.5 * std::abs(net.lattice.area()) / std::max(total, seam);
    const Buckets held = bucketed(net, angles, half_width * pointed(net, angles) + double{strap.gap} + double{strap.inner} + 4.0 * double{strap.wander} + std::min(finest, 1.0), strayed);
    const double area = std::abs(net.lattice.area()) * held.span.x * held.span.y;
    const auto bands = net.bands | std::views::transform(&Band::row) | std::ranges::to<std::vector>();
    const auto pieces = net.pieces | std::views::transform([](const Piece& piece) static {
        return shading_ornament_piece{.middle = packed(piece.middle), .area = static_cast<float>(piece.area), .kind = piece.kind.value_or(0U)};
    }) | std::ranges::to<std::vector>();
    const auto kinds = std::ranges::fold_left(pieces, simd_double3{}, [](simd_double3 sum, const shading_ornament_piece& piece) static {
        const double kind = piece.kind;
        return sum + std::abs(double{piece.area}) * simd_make_double3(kind, kind * kind, 1.0);
    });
    const std::size_t entries_at = sizeof(shading_ornament_rows) + held.buckets.size() * sizeof(shading_ornament_bucket);
    const std::size_t bands_at = entries_at + held.entries.size() * sizeof(std::uint32_t);
    const std::size_t pieces_at = bands_at + bands.size() * sizeof(shading_ornament_band);
    const std::vector rows{shading_ornament_rows{
        .along = packed(net.lattice.along),
        .up = packed(net.lattice.up),
        .low = packed(held.low),
        .span = packed(held.span),
        .open = (net.lattice.open[0] ? 1U : 0U) | (net.lattice.open[1] ? 2U : 0U),
        .side = held.side,
        .entries = static_cast<std::uint32_t>(entries_at),
        .bands = static_cast<std::uint32_t>(bands_at),
        .pieces = static_cast<std::uint32_t>(pieces_at),
        .choices = made.choices,
        .second = made.choices > 1U ? design.second : 0U,
        .choosing = design.choosing,
        .contact = {static_cast<float>(made.contact[0]), static_cast<float>(made.contact[1])},
        .length = static_cast<float>(total / area),
        .freed = static_cast<float>(freed_length / area),
        .overlap = static_cast<float>(met.overlap / area),
        .crossings = static_cast<float>(met.crossings / area),
        .kinds = packed(kinds.xy / std::max(kinds.z, std::numeric_limits<double>::min())),
        .farthest = static_cast<float>(farthest)
    }};
    std::vector<std::byte> bytes;
    const auto store = [&](const auto& list) { bytes.append_range(std::as_bytes(std::span{list})); };
    store(rows);
    store(held.buckets);
    store(held.entries);
    store(bands);
    store(pieces);
    return bytes;
}

auto outlined(const Net& net, shading_ornament_cell& cell) -> field_made {
    std::vector<shading_ornament_cell_corner> corners;
    std::vector<shading_ornament_cell_part> parts;
    std::ranges::for_each(net.pieces | std::views::filter([](const Piece& piece) static { return !piece.rings.empty(); }), [&](const Piece& piece) {
        const std::size_t first = corners.size();
        std::ranges::for_each(std::views::indices(piece.rings.size()), [&](std::size_t number) {
            const auto& ring = piece.rings[number];
            const auto turning = [&](std::size_t index) {
                const Curve& before = ring[(index + ring.size() - 1UZ) % ring.size()];
                const Curve& after = ring[index];
                return before.bulge != 0.0 || after.bulge != 0.0 || simd_dot(unit(before.way()), unit(after.way())) < 1.0 - 1e-8;
            };
            corners.append_range(std::views::indices(ring.size()) | std::views::filter(turning) | std::views::transform([&](std::size_t index) {
                return shading_ornament_cell_corner{.place = packed(ring[index].from), .bulge = static_cast<float>(ring[index].bulge), .ring = static_cast<std::uint32_t>(number)};
            }));
        });
        parts.push_back({.corners = static_cast<std::uint32_t>(corners.size() - first), .kind = piece.kind.value_or(0U)});
    });
    const bool asked = cell.corners == nullptr || cell.parts == nullptr;
    const bool fits = !asked && cell.corner_count >= corners.size() && cell.part_count >= parts.size();
    std::ranges::copy(corners | std::views::take(fits ? std::ranges::ssize(corners) : 0), borrowed(cell.corners, cell.corner_count).begin());
    std::ranges::copy(parts | std::views::take(fits ? std::ranges::ssize(parts) : 0), borrowed(cell.parts, cell.part_count).begin());
    cell.corner_count = corners.size();
    cell.part_count = parts.size();
    cell.along = packed(net.lattice.open[0] ? simd_double2{} : net.lattice.along);
    cell.up = packed(net.lattice.open[1] ? simd_double2{} : net.lattice.up);
    return asked || fits ? field_made{.bytes = corners.size() * sizeof(shading_ornament_cell_corner), .reason = 0U, .entry = 0U, .part = 0U, .reserved = 0U}
                         : refused(shading_ornament_reason_space).error();
}

// --- [BUILD]

auto reached(const std::vector<Tile>& tiles, const Lattice& lattice, const shading_ornament_design& design, const Net& net, double contact) -> std::array<double, 2> {
    constexpr double parts = 8.0;
    const auto count = [&](double angle) {
        return strap_bands(tiles, bearing(angle), double{design.split}).transform([&](const std::vector<Band>& bands) { return parted(bands, lattice, bearing(angle)).size(); }).value_or(0UZ);
    };
    const std::size_t own = count(contact);
    const bool stuck = std::ranges::any_of(net.tips(), [&](std::size_t tip) {
        const shading_ornament_end& end = net.end(tip);
        return !slides(end) && simd_distance(placed(end.middle), net.bands[tip / 2UZ].side.contact) > seam;
    });
    const auto far = [&](double give) {
        return contact + give / parts * settled(0.0, [&](double passed) {
            const double angle = contact + give / parts * (passed + 1.0);
            return stuck || passed >= parts || angle <= 0.0 || angle >= 0.5 * std::numbers::pi || count(angle) != own ? std::nullopt : std::optional{passed + 1.0};
        });
    };
    return {far(-double{design.give.x}), far(double{design.give.x})};
}

auto made_of(const shading_ornament_design& design, const shading_ornament_strap& strap) -> std::expected<Made, field_made> {
    const simd_double2 along = placed(design.along);
    const simd_double2 up = placed(design.up);
    const std::uint32_t listed = design.choices.count;
    const bool aligned = simd_length(along) > 0.0 && simd_length(up) > 0.0 && std::abs(wedge(unit(along), unit(up))) < seam;
    const auto joins = borrowed(design.joins.first, design.joins.count);
    const std::uint32_t choices = std::ranges::fold_left(joins, 1U, [](std::uint32_t most, const shading_ornament_join& join) static { return std::max(most, join.choice + 1U); });
    const bool varied = design.form == shading_ornament_form_joins && design.choosing != shading_ornament_choosing_listed && choices > 1U;
    const auto entries = borrowed(design.choices.first, listed);
    const auto unknown = std::ranges::find_if(entries, [&](const shading_ornament_choice& entry) { return design.form == shading_ornament_form_joins && entry.choice > choices; });
    const auto contact = double{strap.contact};
    const auto formed = [&](const std::vector<Tile>& tiles) -> std::expected<Made, field_made> {
        const Lattice lattice = lattice_of(design);
        const auto spread = spread_tiles(tiles, design);
        const auto chosen = [&](const std::vector<Band>& held) {
            Net net = freed(woven(held, Lattice::of({}, {}), bearing(contact)));
            std::ranges::for_each(net.nodes | std::views::filter([](const auto& node) static { return node.size() == 1UZ; }) | std::views::join,
                [&](std::size_t tip) { net.end(tip).joint = shading_ornament_joint_straight; });
            net.lattice = lattice;
            return Made{.net = std::move(net), .choices = choices, .contact = {contact, contact}};
        };
        const auto fixed = [&](const std::vector<Band>& held) {
            Net net = pieced(freed(woven(held, lattice, bearing(contact))));
            const bool driven = design.form == shading_ornament_form_contact && design.give.x > 0.0F;
            const std::array<double, 2> range = driven ? reached(spread, lattice, design, net, contact) : std::array{contact, contact};
            return Made{.net = std::move(net), .choices = 1U, .contact = range};
        };
        const auto fitted = [](Made made) static -> std::expected<Made, field_made> {
            return made.net.bands.size() < shading_ornament_most_bands && made.net.pieces.size() < shading_ornament_no_piece ? std::expected<Made, field_made>{std::move(made)}
                                                                                                                             : refused(shading_ornament_reason_size);
        };
        return bands_of(tiles, spread, lattice, design, bearing(contact)).and_then([&](const std::vector<Band>& held) {
            return held.empty() ? refused(shading_ornament_reason_empty) : fitted(varied ? chosen(held) : fixed(held));
        });
    };
    return aligned                                                                  ? refused(shading_ornament_reason_steps)
           : listed > 0U && (design.columns == 0U || listed % design.columns != 0U) ? refused(shading_ornament_reason_choice, listed)
           : unknown != entries.end()                                               ? refused(shading_ornament_reason_choice, static_cast<std::size_t>(std::ranges::distance(entries.begin(), unknown)))
                                                                                    : listed_tiles(design).and_then(formed);
}

template <typename Finish>
auto built(const shading_ornament_design& design, const shading_ornament_strap& strap, Finish finish) noexcept -> field_made try {
    const Coursed laid = design.courses.length > 0.0F ? coursed(design) : Coursed{.corners = {}, .tiles = {}, .design = design};
    const auto made = made_of(laid.design, strap);
    return made ? finish(*made) : made.error();
} catch (const std::bad_alloc&) {
    return refused(shading_ornament_reason_memory).error();
}

}

// --- [EXPORTED]

auto shading_ornament_build(const shading_ornament_design* const design, const shading_ornament_strap* const strap, void* _Nullable const block) noexcept -> field_made {
    return built(*design, *strap, [&](const Made& made) {
        const auto bytes = written(made, *design, *strap);
        const auto room = borrowed(static_cast<std::byte*>(block), bytes.size());
        std::ranges::copy(bytes | std::views::take(std::ranges::ssize(room)), room.begin());
        return field_made{.bytes = bytes.size(), .reason = 0U, .entry = 0U, .part = 0U, .reserved = 0U};
    });
}

auto shading_ornament_cell_build(const shading_ornament_design* const design, const shading_ornament_strap* const strap, shading_ornament_cell* const cell) noexcept -> field_made {
    return built(*design, *strap, [&](const Made& made) { return outlined(made.net, *cell); });
}

auto field_ornament_made(const void* const record, void* _Nullable const block) noexcept -> field_made {
    const auto held = loaded<field_ornament>(record);
    return shading_ornament_build(&held.design, &held.strap, block);
}

#pragma clang assume_nonnull end
