#include "ornament.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <new>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "field.h"
#include "graphics/shading/vectors.hxx"
#include "symmetry.h"

#pragma clang assume_nonnull begin

namespace {

using graphics::shading::Vector3;

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using data::outcomes::require;
using data::outcomes::traverse;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double seam = 1e-4;
constexpr double whole_turn = 2.0 * std::numbers::pi;
constexpr double endless = std::numeric_limits<double>::infinity();
constexpr std::size_t unmated = std::numeric_limits<std::size_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LISTS]

template <std::ranges::viewable_range Rows, typename Make>
auto mapped(Rows&& rows, Make make) {
    return std::forward<Rows>(rows) | std::views::transform(std::move(make)) | std::ranges::to<std::vector>();
}

template <std::ranges::viewable_range Rows, typename Make>
auto gathered(Rows&& rows, Make make) {
    return std::forward<Rows>(rows) | std::views::transform(std::move(make)) | std::views::join | std::ranges::to<std::vector>();
}

template <std::ranges::viewable_range Rows, typename Measure>
auto greatest(Rows&& rows, double least, Measure measure) -> double {
    return std::ranges::fold_left(std::forward<Rows>(rows) | std::views::transform(std::move(measure)), least, std::ranges::max);
}

template <std::ranges::viewable_range Rows, typename Measure>
auto summed(Rows&& rows, Measure measure) -> double {
    return std::ranges::fold_left(std::forward<Rows>(rows) | std::views::transform(std::move(measure)), 0.0, std::plus{});
}

template <std::ranges::input_range Rows, typename Alike>
auto firsts(Rows&& rows, Alike alike) {
    return std::ranges::fold_left(std::forward<Rows>(rows), std::vector<std::ranges::range_value_t<Rows>>{}, [&]<typename Row>(std::vector<Row> held, const Row& next) {
        held.append_range(std::views::repeat(next, std::ranges::any_of(held, [&](const Row& other) { return alike(other, next); }) ? 0 : 1));
        return held;
    });
}

template <typename T, std::size_t N>
struct Bounded {
    std::array<T, N> items{};
    std::size_t count{};

    static auto of(const auto&... values) -> Bounded { return {.items = {values...}, .count = sizeof...(values)}; }

    auto span() const -> std::span<const T> { return std::span{items}.first(count); }
};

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

    auto step(std::size_t axis) const -> simd_double2 { return open[axis] ? simd_double2{} : axis == 0UZ ? along : up; }

    auto height(std::size_t axis) const -> double { return std::abs(area()) / simd_length(axis == 0UZ ? up : along); }

    auto window(double reach) const -> std::vector<simd_int2> {
        const auto times = [&](std::size_t axis) { return open[axis] ? 0 : static_cast<int>(std::clamp(std::ceil(reach / height(axis)), 1.0, 100.0)); };
        const std::array most{times(0UZ), times(1UZ)};
        return gathered(std::views::iota(-most[1], most[1] + 1), [&](int y) { return std::views::iota(-most[0], most[0] + 1) | std::views::transform([=](int x) { return simd_make_int2(x, y); }); });
    }
};

struct Bending {
    simd_double2 way{1.0, 0.0};
    double radius{};
    double least{};

    auto operator()(simd_double2 place) const -> simd_double2 { return radius * std::exp(-wedge(way, place) / radius) * bearing(simd_dot(way, place) / radius); }

    auto scale(simd_double2 place) const -> double { return radius > 0.0 ? std::max(simd_length(place), least) / radius : 1.0; }
};

struct Curve {
    simd_double2 from;
    simd_double2 to;
    double bulge{};

    static auto through(simd_double2 first, simd_double2 middle, simd_double2 last) -> Curve {
        return {.from = first, .to = last, .bulge = -2.0 * wedge(last - first, middle - 0.5 * (first + last)) / simd_length_squared(last - first)};
    }

    auto way() const -> simd_double2 { return to - from; }

    auto sweep() const -> double { return 4.0 * std::atan(bulge); }

    auto length() const -> double { return simd_length(way()) * (bulge == 0.0 ? 1.0 : (1.0 + bulge * bulge) * std::atan(bulge) / bulge); }

    auto radius() const -> double { return 0.25 * simd_length(way()) * (1.0 + bulge * bulge) / std::abs(bulge); }

    auto bend() const -> double { return bulge == 0.0 ? 0.0 : 4.0 * bulge / (simd_length(way()) * (1.0 + bulge * bulge)); }

    auto center() const -> simd_double2 { return 0.5 * (from + to) + (1.0 - bulge * bulge) / (4.0 * bulge) * beside(way()); }

    auto at(double share) const -> simd_double2 {
        const double passed = bulge == 0.0 ? share : std::sin(0.5 * share * sweep()) * (1.0 + bulge * bulge) / (2.0 * bulge);
        return from + passed * turned(way(), bearing(0.5 * (share - 1.0) * sweep()));
    }

    auto middle() const -> simd_double2 { return 0.5 * (from + to) - 0.5 * bulge * beside(way()); }

    auto leaving() const -> simd_double2 { return turned(unit(way()), simd_make_double2(1.0 - bulge * bulge, -2.0 * bulge) / (1.0 + bulge * bulge)); }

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

    auto alike(const Curve& other) const -> bool { return std::abs(length() - other.length()) < seam && std::abs(wedge(unit(way()), unit(other.way()))) < seam; }

    auto back() const -> Curve { return {.from = to, .to = from, .bulge = -bulge}; }

    auto moved(simd_double2 offset) const -> Curve { return {.from = from + offset, .to = to + offset, .bulge = bulge}; }
};

auto enclosed(std::span<const Curve> ring) -> double {
    return summed(ring, [](const Curve& side) static {
        const double square = side.bulge * side.bulge;
        const double sum = 1.0 + square;
        return 0.5 * wedge(side.from, side.to) + (square == 0.0 ? 0.0 : simd_length_squared(side.way()) * (sum * sum * std::atan(side.bulge) - side.bulge * (1.0 - square)) / (8.0 * square));
    });
}

auto middle_of(std::span<const Curve> ring) -> simd_double2 {
    const double plain = summed(ring, [](const Curve& side) static { return 0.5 * wedge(side.from, side.to); });
    const simd_double2 weighed = std::ranges::fold_left(ring, simd_double2{}, [](simd_double2 sum, const Curve& side) static { return sum + wedge(side.from, side.to) / 6.0 * (side.from + side.to); });
    return std::abs(plain) > seam ? weighed / plain : ring.front().from;
}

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

    template <std::ranges::random_access_range Places>
    static auto of(Places&& places, const Lattice& lattice, double reach) -> Spots {
        const auto steps = lattice.window(reach);
        const auto origins = std::views::all(std::forward<Places>(places));
        auto rows = mapped(std::views::indices(std::ranges::size(origins) * steps.size()), [&](std::size_t index) {
            const simd_int2 step = steps[index % steps.size()];
            const auto item = index / steps.size();
            const simd_double2 place = origins[static_cast<std::ranges::range_difference_t<Places>>(item)] + lattice.offset(step);
            return Spot{.line = projected(place), .item = item, .step = step, .place = place};
        });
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
    bool reversed{};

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

    auto rim() const -> double { return side.sense != 0.0 ? simd_length(side.contact) : std::min(simd_length(placed(row.from.middle)), simd_length(placed(row.to.middle))); }

    auto moved(const Move& move) const -> Band {
        Band next = *this;
        next.row.from.middle = packed(move(placed(row.from.middle)));
        next.row.to.middle = packed(move(placed(row.to.middle)));
        next.row.bulge = move.mirrored ? -row.bulge : row.bulge;
        next.side.contact = move(side.contact);
        next.stated = move.reversed ? -stated : stated;
        return next;
    }

    auto bent(const Bending& bending) const -> Band {
        const Curve flat = curve({});
        const Curve round = Curve::through(bending(flat.from), bending(flat.middle()), bending(flat.to));
        Band next = *this;
        next.row.from.middle = packed(round.from);
        next.row.to.middle = packed(round.to);
        next.row.bulge = static_cast<float>(round.bulge);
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
        return mapped(std::views::indices(count()), [this](std::size_t index) { return side(index); });
    }

    auto convex() const -> bool {
        return std::ranges::all_of(std::views::indices(count()), [this](std::size_t index) { return wedge(unit(side(index).way()), unit(side(index + 1UZ).way())) > 1e-9; });
    }

    auto moved(const Move& move) const -> Tile {
        Tile next{.corners = mapped(corners, move), .kind = move.reversed ? kind ^ 1U : kind, .skip = skip};
        std::ranges::reverse(next.corners | std::views::take(enclosed(next.ring()) < 0.0 ? std::ranges::ssize(next.corners) : 0));
        return next;
    }
};

struct Piece {
    std::vector<std::vector<Curve>> rings;
    double area;
    simd_double2 middle;
    std::optional<std::uint32_t> kind{};
};

struct Net {
    Lattice lattice;
    Bending bending;
    simd_double2 angle;
    std::vector<Band> bands;
    std::vector<Curve> curves;
    std::vector<std::vector<std::size_t>> nodes;
    std::vector<std::size_t> node_of;
    std::vector<std::size_t> mates;
    std::vector<Piece> pieces;
    std::size_t clashes{};

    auto tips() const { return std::views::indices(2UZ * bands.size()); }

    auto end(std::size_t tip) [[clang::lifetimebound]] -> shading_ornament_end& { return tip % 2UZ == 0UZ ? bands[tip / 2UZ].row.from : bands[tip / 2UZ].row.to; }

    auto end(std::size_t tip) const [[clang::lifetimebound]] -> const shading_ornament_end& { return tip % 2UZ == 0UZ ? bands[tip / 2UZ].row.from : bands[tip / 2UZ].row.to; }

    auto curve(std::size_t tip, simd_double2 at) const -> Curve {
        const Curve held = bands[tip / 2UZ].curve(at);
        return tip % 2UZ == 0UZ ? held : held.back();
    }

    auto curve(std::size_t tip) const -> Curve { return tip % 2UZ == 0UZ ? curves[tip / 2UZ] : curves[tip / 2UZ].back(); }

    auto away(std::size_t tip) const -> simd_double2 { return curve(tip).leaving(); }

    auto crosses(const std::vector<std::size_t>& node) const -> bool { return node.size() == 4UZ && mates[node[0]] == node[2] && mates[node[1]] == node[3]; }
};

struct Made {
    Net net;
    std::uint32_t choices;
    std::array<double, 2> contact;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto refusal(shading_ornament_reason reason, std::size_t entry = 0UZ, std::size_t part = 0UZ) -> field_made {
    return {.bytes = 0UZ, .reason = std::to_underlying(reason), .entry = static_cast<std::uint32_t>(entry), .part = static_cast<std::uint32_t>(part)};
}

auto made_in(std::size_t bytes, std::uint32_t count) -> field_made { return {.bytes = bytes, .count = count}; }

auto at_entry(field_made held, std::size_t entry) -> field_made {
    held.entry = static_cast<std::uint32_t>(entry);
    return held;
}

// --- [OUTLINES]

auto holds(const Piece& piece, simd_double2 place) -> bool {
    return std::ranges::fold_left(piece.rings | std::views::join, false, [&](bool inside, const Curve& side) {
        const simd_double2 apart = place - side.from;
        const bool passed = (side.from.y > place.y) != (side.to.y > place.y) && apart.x < apart.y * side.way().x / side.way().y;
        const bool beyond = side.bulge != 0.0 && simd_distance(place, side.center()) < side.radius() && wedge(side.way(), apart) * side.bulge < 0.0;
        return (inside != passed) != beyond;
    });
}

// --- [CROSSINGS]

auto crossings(const Curve& first, const Curve& second) -> Bounded<Crossed, 2> {
    const auto bent = [](const Curve& curve) static { return curve.bulge == 0.0 ? endless : curve.radius(); };
    const double touching = seam * std::min(bent(first), bent(second));
    const auto seen = [&](simd_double2 place) { return Crossed{.first = first.share(place), .second = second.share(place), .place = place}; };
    const auto both = [&](simd_double2 foot, simd_double2 way, double square) -> Bounded<Crossed, 2> {
        const double reach = std::sqrt(std::max(square, 0.0));
        return square < -touching ? Bounded<Crossed, 2>{} : square <= touching ? Bounded<Crossed, 2>::of(seen(foot)) : Bounded<Crossed, 2>::of(seen(foot + reach * way), seen(foot - reach * way));
    };
    const auto lines = [&] -> Bounded<Crossed, 2> {
        const double turn = wedge(first.way(), second.way());
        const bool parallel = std::abs(turn) <= 1e-9 * simd_length(first.way()) * simd_length(second.way());
        return parallel ? Bounded<Crossed, 2>{} : Bounded<Crossed, 2>::of(seen(first.from + wedge(second.from - first.from, second.way()) / turn * first.way()));
    };
    const auto mixed = [&](const Curve& line, const Curve& bend) {
        const simd_double2 way = unit(line.way());
        const simd_double2 foot = line.from + simd_dot(way, bend.center() - line.from) * way;
        return both(foot, way, bend.radius() * bend.radius() - simd_length_squared(bend.center() - foot));
    };
    const auto arcs = [&] {
        const simd_double2 origin = first.center();
        const simd_double2 between = second.center() - origin;
        const double span = simd_length(between);
        const double radius = first.radius();
        const double reach = (radius * radius - second.radius() * second.radius() + span * span) / (2.0 * span);
        const simd_double2 way = unit(between);
        return span < seam ? Bounded<Crossed, 2>{} : both(origin + reach * way, beside(way), radius * radius - reach * reach);
    };
    return first.bulge == 0.0 ? (second.bulge == 0.0 ? lines() : mixed(first, second)) : second.bulge == 0.0 ? mixed(second, first) : arcs();
}

// --- [ENDS]

auto still(simd_double2 place, float width = 1.0F) -> shading_ornament_end { return {.middle = packed(place), .side = {1.0F, 0.0F}, .width = width, .joint = shading_ornament_joint_straight}; }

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

struct Panel {
    shading_ornament_design design;
    simd_double2 along;
    simd_double2 up;

    auto choices() const -> std::span<const shading_ornament_choice> { return borrowed(design.choices.first, design.form == shading_ornament_form_midpoints ? 0U : design.choices.count); }

    auto stated() const -> std::array<std::size_t, 2> {
        const std::size_t columns = std::max(design.columns, 1U);
        return {columns, choices().empty() ? std::max(std::size_t{design.rows}, 1UZ) : choices().size() / columns};
    }

    auto reverses(shading_reversing_flags move, std::size_t times) const -> bool { return (design.symmetry.reversing & std::to_underlying(move)) != 0U && times % 2UZ != 0UZ; }

    auto size() const -> std::array<std::size_t, 2> {
        const auto [columns, rows] = stated();
        return {
            columns * (simd_length(along) > 0.0 && reverses(shading_reversing_flags_along, columns) ? 2UZ : 1UZ),
            rows * (simd_length(up) > 0.0 && reverses(shading_reversing_flags_up, rows) ? 2UZ : 1UZ)
        };
    }

    auto choice(std::size_t column, std::size_t row) const -> std::uint32_t {
        const auto [columns, rows] = stated();
        return choices().empty() ? 1U : choices()[row % rows * columns + column % columns].choice;
    }

    auto step() const -> Lattice { return Lattice::of(along, up); }

    auto round() const -> bool { return design.panel == shading_ornament_panel_round; }

    auto bending() const -> Bending { return {.way = unit(along), .radius = round() ? static_cast<double>(stated()[0]) * simd_length(along) / whole_turn : 0.0}; }

    auto lattice() const -> Lattice {
        const auto [columns, rows] = size();
        return design.panel == shading_ornament_panel_repeated ? Lattice::of(static_cast<double>(columns) * along, static_cast<double>(rows) * up) : Lattice::of({}, {});
    }
};

struct Listed {
    std::vector<Tile> tiles;
    simd_double2 along;
    simd_double2 up;
};

auto coursed(const shading_ornament_courses& courses) -> Listed {
    constexpr std::uint32_t most_tiles = 64U;
    const std::uint32_t pair = courses.alternating != 0U ? 2U : 1U;
    const std::uint32_t shifted = std::min(courses.offset_every, 16U);
    const std::uint32_t squashed = courses.squash > 0.0F ? std::min(courses.squash_every, 16U) : 0U;
    const double squash = squashed > 0U ? double{courses.squash} : 1.0;
    const auto fitted = [&](std::uint32_t count) { return std::max(std::round(count / squash), 1.0); };
    const auto counts = std::views::iota(1U, most_tiles);
    const auto whole = std::ranges::find_if(counts, [&](std::uint32_t count) { return std::abs(count / squash - fitted(count)) <= 0.005 * fitted(count); });
    const std::uint32_t across = squashed <= 1U ? 1U : whole == counts.end() ? most_tiles : *whole;
    const double length = pair * across * double{courses.length} * (squashed == 1U ? squash : 1.0);
    const std::uint32_t rows = std::lcm(std::lcm(std::max(shifted, 1U), std::max(squashed, 1U)), pair);
    const auto course = [&](std::uint32_t row) {
        const std::uint32_t count = pair * (squashed > 1U && row % squashed == 0U ? static_cast<std::uint32_t>(fitted(across)) : across);
        const double span = length / count;
        const double start = shifted > 0U && row % shifted == 0U ? -double{courses.offset} * span : 0.0;
        return mapped(std::views::indices(count), [=](std::uint32_t place) {
            const simd_double2 low = simd_make_double2(start + place * span, row);
            const simd_double2 high = low + simd_make_double2(span, 1.0);
            return Tile{.corners = {low, simd_make_double2(high.x, low.y), high, simd_make_double2(low.x, high.y)}, .kind = pair == 2U ? (place + row) % 2U : 0U, .skip = 0U};
        });
    };
    return {.tiles = gathered(std::views::indices(rows), course), .along = simd_make_double2(length, 0.0), .up = simd_make_double2(0.0, rows)};
}

auto listed_tiles(const shading_ornament_design& design) -> std::expected<Listed, field_made> {
    const auto corners = borrowed(design.corners.first, design.corners.count);
    Listed listed{.tiles = {}, .along = placed(design.along), .up = placed(design.up)};
    std::size_t taken = 0UZ;
    const auto read = [&](const shading_ornament_tile& row) {
        const std::size_t count = std::max(row.count, 1U);
        const std::size_t first = std::exchange(taken, taken + count * row.corners);
        return require(row.corners != 1U && row.corners != 2U && taken <= corners.size(), refusal(shading_ornament_reason_corners)).transform([&] {
            listed.tiles.append_range(std::views::indices(count) | std::views::transform([&](std::size_t number) {
                const auto own = corners.subspan(first + number * row.corners, row.corners);
                return Tile{.corners = mapped(own, [](const shading_ornament_corner& corner) static { return placed(corner.place); }), .kind = row.kind, .skip = row.skip};
            }));
        });
    };
    return each(borrowed(design.tiles.first, design.tiles.count), read, at_entry).transform([&] { return std::move(listed); });
}

template <typename Item, typename Alike, typename Drawn>
auto laid_out(const std::vector<Item>& listed, const Panel& panel, Alike alike, Drawn drawn) -> std::vector<Item> {
    const shading_symmetry& symmetry = panel.design.symmetry;
    const std::uint32_t turns = std::clamp(symmetry.turns, 1U, static_cast<std::uint32_t>(shading_symmetry_turns));
    const simd_double2 glide = double{symmetry.glide.x} * panel.along + double{symmetry.glide.y} * panel.up;
    const auto turned_out = [&](const Item& item) {
        return mapped(std::views::indices(symmetry.mirrored != 0U ? 2U * turns : turns), [&](std::uint32_t index) {
            const bool mirrored = index >= turns;
            return item.moved(
                {.turn = bearing(whole_turn * (index % turns) / turns),
                    .line = bearing(2.0 * double{symmetry.axis}),
                    .glide = mirrored ? glide : simd_double2{},
                    .mirrored = mirrored,
                    .reversed = panel.reverses(shading_reversing_flags_turn, index % turns) != panel.reverses(shading_reversing_flags_mirror, index / turns)});
        });
    };
    const auto own = firsts(gathered(listed, turned_out), alike);
    const auto [columns, rows] = panel.size();
    return gathered(std::views::indices(columns * rows), [&](std::size_t index) {
        const std::size_t column = index % columns;
        const std::size_t row = index / columns;
        const Move by{
            .glide = static_cast<double>(column) * panel.along + static_cast<double>(row) * panel.up,
            .reversed = panel.reverses(shading_reversing_flags_along, column) != panel.reverses(shading_reversing_flags_up, row)
        };
        return gathered(own, [&](const Item& item) { return drawn(item.moved(by), panel.choice(column, row)); });
    });
}

auto spread_tiles(const std::vector<Tile>& listed, const Panel& panel) -> std::vector<Tile> {
    const auto alike = [repeat = panel.step()](const Tile& held, const Tile& next) { return held.count() == next.count() && repeat.apart(middle_of(held.ring()), middle_of(next.ring())); };
    return laid_out(listed, panel, alike, [](Tile tile, std::uint32_t choice) static {
        tile.kind += std::max(choice, 1U) - 1U;
        return choice > 0U ? std::optional{std::move(tile)} : std::nullopt;
    });
}

auto spread_bands(const std::vector<Band>& listed, const Panel& panel) -> std::vector<Band> {
    const bool panelled = panel.design.choosing == shading_ornament_choosing_listed;
    const bool any = panel.design.form == shading_ornament_form_drawn || !panelled;
    const auto alike = [repeat = panel.step()](const Band& held, const Band& next) {
        const Curve own = held.curve({});
        const Curve other = next.curve({});
        return held.row.choice == next.row.choice && repeat.apart(own.middle(), other.middle()) && own.alike(other);
    };
    return laid_out(listed, panel, alike, [=](Band band, std::uint32_t choice) {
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
    return gathered(std::views::indices(tiles.size()), [&](std::size_t tile) {
        return std::views::indices(tiles[tile].count()) | std::views::transform([&tiles, tile](std::size_t index) { return Tile_side{.tile = tile, .index = index, .line = tiles[tile].side(index)}; });
    });
}

auto open_sides(const std::vector<Tile>& tiles, const Lattice& lattice) -> std::vector<Tile_side> {
    const auto sides = sides_of(tiles);
    const auto middles = Spots::of(sides | std::views::transform([&](const Tile_side& side) { return lattice.homed(side.line.middle()); }), lattice, seam);
    return sides | std::views::filter([&](const Tile_side& side) {
        return std::ranges::none_of(middles.near(lattice.homed(side.line.middle()), seam), [&](const Spot& spot) { return simd_length(sides[spot.item].line.way() + side.line.way()) < seam; });
    }) | std::ranges::to<std::vector>();
}

auto opening(const std::vector<Tile_side>& rim) -> std::vector<simd_double2> {
    const Curve first = std::ranges::min_element(rim, {}, [](const Tile_side& side) static { return simd_length(side.line.middle()); })->line;
    return iterate(std::vector{first.to, first.from}, [&](std::vector<simd_double2> held) -> std::optional<std::vector<simd_double2>> {
        const auto next = std::ranges::find_if(rim, [&](const Tile_side& side) { return simd_distance(side.line.to, held.back()) < seam; });
        const bool closed = next == rim.end() || held.size() > rim.size() || simd_distance(next->line.from, held.front()) < seam;
        held.append_range(std::views::repeat(closed ? simd_double2{} : next->line.from, closed ? 0 : 1));
        return closed ? std::nullopt : std::optional{std::move(held)};
    });
}

auto rounded(const std::vector<Tile>& spread, const std::vector<Tile>& listed, const Bending& bending) -> std::vector<Tile> {
    auto tiles = mapped(spread, [&](const Tile& tile) { return Tile{.corners = mapped(tile.corners, bending), .kind = tile.kind, .skip = tile.skip}; });
    const auto rim = open_sides(tiles, Lattice::of({}, {}));
    const auto eye = std::ranges::find_if(listed, [](const Tile& tile) static { return tile.corners.empty(); });
    tiles.append_range(std::ranges::subrange(eye, listed.end()) | std::views::take(rim.empty() ? 0 : 1) | std::views::transform([&](const Tile& tile) {
        return Tile{.corners = opening(rim), .kind = tile.kind, .skip = tile.skip};
    }));
    return tiles;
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
        return gathered(std::views::indices(count), [&](std::size_t index) { return paired(index, (index + passed) % count); });
    };
    const auto nearest = [&] {
        const auto other = [&](std::size_t index) { return index / count != index % count; };
        auto every = gathered(std::views::indices(count * count) | std::views::filter(other), [&](std::size_t index) { return paired(index / count, index % count); });
        std::ranges::stable_sort(every, {}, &Paired::rank);
        return firsts(every, [](const Paired& held, const Paired& pair) static { return held.sides[0] == pair.sides[0] || held.sides[1] == pair.sides[1]; });
    };
    return tile.convex() ? next() : nearest();
}

auto strap_bands(const std::vector<Tile>& tiles, simd_double2 angle, double split) -> std::expected<std::vector<Band>, field_made> {
    const auto strapped = [&](const Tile& tile) {
        const auto pairs = pairs_of(tile, angle, split);
        const auto sides = std::views::indices(tile.count());
        const auto lone = std::ranges::find_if(sides, [&](std::size_t side) { return std::ranges::none_of(pairs, [&](const Paired& pair) { return pair.sides[0] == side; }); });
        return require(lone == sides.end(), refusal(shading_ornament_reason_contact, 0UZ, static_cast<std::size_t>(std::ranges::distance(sides.begin(), lone)))).transform([&] {
            return gathered(pairs, [](const Paired& pair) static {
                return std::array{Band{.row = banded(still(pair.leaving.contact), pair.tip), .side = pair.leaving}, Band{.row = banded(pair.tip, still(pair.reaching.contact)), .side = pair.reaching}};
            });
        });
    };
    return traverse(tiles, strapped, at_entry).transform([](const auto& parts) static { return gathered(parts, std::identity{}); });
}

auto side_bands(const std::vector<Tile>& tiles, std::span<const shading_ornament_choice> levels = {}) -> std::expected<std::vector<Band>, field_made> {
    const auto triangles = static_cast<std::size_t>(std::ranges::count(tiles, 3UZ, &Tile::count));
    const auto pieces = std::ranges::fold_left(levels, 1UZ, [](std::size_t count, shading_ornament_choice) static { return std::min<std::size_t>(3UZ * count + 1UZ, shading_ornament_no_piece); });
    return require(triangles * pieces + tiles.size() - triangles < shading_ornament_no_piece, refusal(shading_ornament_reason_size)).transform([&] {
        std::vector<Band> bands;
        const auto outline = [&](const Tile& tile, std::size_t segments) {
            std::ranges::for_each(tile.ring(), [&](const Curve& edge) {
                const auto point = [&](std::size_t step) { return still(edge.at(static_cast<double>(step) / static_cast<double>(segments))); };
                std::ranges::for_each(std::views::indices(segments), [&](std::size_t step) { bands.push_back({.row = banded(point(step), point(step + 1UZ)), .kinds = {tile.kind, std::nullopt}}); });
            });
        };
        const auto divide = [&](this const auto& again, const Tile& tile, std::span<const shading_ornament_choice> rest) -> void {
            const auto split = [&] {
                const Tile center{.corners = mapped(tile.ring(), &Curve::middle), .kind = rest.front().choice, .skip = tile.skip};
                outline(center, 1UZ << (rest.size() - 1UZ));
                std::ranges::for_each(std::views::indices(tile.count()), [&](std::size_t index) {
                    again(Tile{.corners = {tile.corners[index], center.corners[index], center.corners[(index + 2UZ) % 3UZ]}, .kind = tile.kind, .skip = tile.skip}, rest.subspan(1));
                });
            };
            return rest.empty() || tile.count() != 3UZ ? outline(tile, 1UZ) : split();
        };
        std::ranges::for_each(tiles, [&](const Tile& tile) { divide(tile, levels); });
        return bands;
    });
}

auto join_bands(const std::vector<Tile>& tiles, const Panel& panel) -> std::expected<std::vector<Band>, field_made> {
    const auto sides = sides_of(tiles);
    const auto drawn = [&](const shading_ornament_join& join) {
        const bool sound = join.from < sides.size() && join.to < sides.size() && join.from != join.to && sides[join.from].tile == sides[join.to].tile;
        return require(sound, refusal(shading_ornament_reason_join)).transform([&] {
            return Band{.row = banded(still(sides[join.from].line.middle()), still(sides[join.to].line.middle()), join.bulge, join.choice), .stated = double{join.level}};
        });
    };
    return traverse(borrowed(panel.design.joins.first, panel.design.joins.count), drawn, at_entry).transform([&](const auto& bands) { return spread_bands(bands, panel); });
}

auto arc_bands(const Panel& panel) -> std::vector<Band> {
    const auto drawn = mapped(borrowed(panel.design.arcs.first, panel.design.arcs.count), [](const shading_ornament_arc& arc) static {
        const bool own = arc.widths.x == 0.0F && arc.widths.y == 0.0F;
        return Band{.row = banded(still(placed(arc.from), own ? 1.0F : arc.widths.x), still(placed(arc.to), own ? 1.0F : arc.widths.y), arc.bulge)};
    });
    return spread_bands(drawn, panel);
}

auto dots(const std::vector<Tile>& tiles) -> std::vector<Band> {
    return mapped(tiles, [](const Tile& tile) static {
        const simd_double2 speck = simd_make_double2(0x1p-11, 0.0);
        const simd_double2 middle = middle_of(tile.ring());
        return Band{.row = banded(still(middle - speck), still(middle + speck))};
    });
}

auto bands_of(const std::vector<Tile>& listed, const std::vector<Tile>& spread, const Panel& panel, simd_double2 angle) -> std::expected<std::vector<Band>, field_made> {
    const auto strapped = [&] {
        const auto rim = panel.lattice().repeats() && panel.choices().empty() ? open_sides(spread, panel.lattice()) : std::vector<Tile_side>{};
        return rim.empty() ? strap_bands(spread, angle, double{panel.design.split}) : std::unexpected{refusal(shading_ornament_reason_open, rim.front().tile, rim.front().index)};
    };
    switch (panel.design.form) {
    case shading_ornament_form_sides:
        return side_bands(spread);
    case shading_ornament_form_midpoints:
        return side_bands(spread, borrowed(panel.design.choices.first, panel.design.choices.count));
    case shading_ornament_form_contact:
        return strapped();
    case shading_ornament_form_joins:
        return join_bands(listed, panel);
    case shading_ornament_form_drawn:
        return panel.design.arcs.count > 0U ? arc_bands(panel) : dots(spread);
    }
    __builtin_verbose_trap("ornament", "a design takes a form no case names");
}

// --- [NET]

auto parted(const std::vector<Band>& bands, const Lattice& lattice, simd_double2 angle) -> std::vector<Band> {
    struct Cut {
        double share;
        shading_ornament_end end;
    };

    const auto homed = mapped(bands, [&](const Band& band) {
        const simd_double2 middle = band.curve(angle).middle();
        return band.moved({.glide = lattice.homed(middle) - middle});
    });
    const auto curves = mapped(homed, [&](const Band& band) { return band.curve(angle); });
    const double longest = greatest(curves, 0.0, &Curve::length);
    const auto spots = Spots::of(curves | std::views::transform(&Curve::middle), lattice, longest);
    std::vector<Band> parts;
    std::ranges::for_each(std::views::indices(homed.size()), [&](std::size_t index) {
        const Band& band = homed[index];
        const Curve& curve = curves[index];
        std::vector<Cut> cuts{{.share = 0.0, .end = band.row.from}, {.share = 1.0, .end = band.row.to}};
        const auto beside_it = [&](const Spot& spot) { return homed[spot.item].row.choice == band.row.choice && (spot.item != index || spot.step.x != 0 || spot.step.y != 0); };
        std::ranges::for_each(spots.near(curve.middle(), 0.5 * (curve.length() + longest) + seam) | std::views::filter(beside_it), [&](const Spot& spot) {
            const Band other = homed[spot.item].moved({.glide = lattice.offset(spot.step)});
            const auto sliding = [&](simd_double2 place) {
                const shading_ornament_end held = band.side.sense > 0.0 ? met(band.side, other.side) : met(other.side, band.side);
                const bool slid = band.side.sense * other.side.sense < 0.0 && simd_distance(placed(shading_ornament_place(held, packed(angle))), place) < seam;
                return slid ? held : still(place);
            };
            const auto within = [](const Crossed& at) static { return at.first > seam && at.first < 1.0 - seam && at.second > -seam && at.second < 1.0 + seam; };
            cuts.append_range(
                crossings(curve, other.curve(angle)).span() | std::views::filter(within) | std::views::transform([&](const Crossed& at) { return Cut{.share = at.first, .end = sliding(at.place)}; }));
        });
        std::ranges::stable_sort(cuts, {}, &Cut::share);
        parts.append_range(
            firsts(cuts, [](const Cut& held, const Cut& next) static { return next.share - held.share < seam; }) | std::views::pairwise_transform([&](const Cut& first, const Cut& last) {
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

auto distinct(const std::vector<Band>& bands, const Lattice& lattice, simd_double2 angle, bool merged) -> std::vector<Band> {
    const auto curves = mapped(bands, [&](const Band& band) { return band.curve(angle); });
    const auto middles = mapped(curves, [&](const Curve& curve) { return lattice.homed(curve.middle()); });
    const auto spots = Spots::of(middles, lattice, seam);
    return gathered(std::views::indices(bands.size()), [&](std::size_t index) {
        Band own = bands[index];
        auto twins = spots.near(middles[index], seam)
                     | std::views::filter([&](const Spot& spot) { return spot.item != index && bands[spot.item].row.choice == own.row.choice && curves[spot.item].alike(curves[index]); });
        const auto twin = twins.begin();
        own.kinds[1] = twin == twins.end() ? own.kinds[1] : bands[twin->item].kinds[0];
        const bool drawn = std::ranges::none_of(twins, [&](const Spot& spot) { return spot.item < index; }) && !(merged && own.kinds[1] && own.kinds[0] == own.kinds[1]);
        return drawn ? std::optional{own} : std::nullopt;
    });
}

auto joined(std::vector<Band> bands, const Lattice& lattice, simd_double2 angle) -> Net {
    struct Through {
        std::size_t first;
        std::size_t second;
        std::array<double, 2> rank;
    };

    Net net{.lattice = lattice, .bending = {}, .angle = angle, .bands = std::move(bands)};
    net.curves = mapped(net.bands, [&](const Band& band) { return band.curve(angle); });
    const auto homed = mapped(net.tips(), [&](std::size_t tip) { return lattice.homed(net.curve(tip).from); });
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
        const auto around = [&](std::size_t tip) {
            const double turn = std::atan2(net.away(tip).y, net.away(tip).x) / whole_turn;
            return std::array{std::fmod(std::round((turn - std::floor(turn)) * 0x1p20), 0x1p20), net.curve(tip).bend()};
        };
        std::ranges::stable_sort(node, {}, around);
        const std::size_t count = node.size();
        const bool strapped = count == 4UZ && std::ranges::all_of(node, [&](std::size_t tip) { return net.bands[tip / 2UZ].side.sense != 0.0; });
        auto ways = mapped(std::views::indices(count * count) | std::views::filter([&](std::size_t index) { return index / count < index % count; }), [&](std::size_t index) {
            const std::size_t first = node[index / count];
            const std::size_t second = node[index % count];
            const bool through = count == 2UZ || (strapped && index % count - index / count == 2UZ);
            const double lean = through ? -1.0 : std::round(simd_dot(net.away(first), net.away(second)) * 1e6) * 1e-6;
            return Through{.first = first, .second = second, .rank = {lean, std::abs(net.curve(first).bend() + net.curve(second).bend())}};
        });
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

template <typename State, typename Next>
auto follow(State first, Next next) -> void {
    std::optional<State> current{std::move(first)};
    while (current) {
        current = std::invoke(next, *current);
    }
}

auto stranded(Net net) -> Net {
    std::vector<bool> passed(net.bands.size());
    std::uint32_t strands = 0U;
    std::ranges::for_each(std::views::indices(net.bands.size()) | std::views::filter([&](std::size_t band) { return !passed[band]; }), [&](std::size_t first) {
        const auto start = iterate(std::pair{2UZ * first, 0UZ}, [&](std::pair<std::size_t, std::size_t> walk) -> std::optional<std::pair<std::size_t, std::size_t>> {
            const std::size_t mate = net.mates[walk.first];
            return mate == unmated || mate / 2UZ == first || walk.second > net.bands.size() ? std::nullopt : std::optional{std::pair{mate ^ 1UZ, walk.second + 1UZ}};
        }).first;
        const std::uint32_t strand = strands++;
        follow(std::pair{net.mates[start] == unmated ? start : 2UZ * first, 0UZ}, [&](std::pair<std::size_t, std::size_t> walk) -> std::optional<std::pair<std::size_t, std::size_t>> {
            net.bands[walk.first / 2UZ].row.strand = strand;
            net.end(walk.first).passed = static_cast<float>(walk.second);
            net.end(walk.first ^ 1UZ).passed = static_cast<float>(walk.second + 1UZ);
            passed[walk.first / 2UZ] = true;
            const std::size_t mate = net.mates[walk.first ^ 1UZ];
            return mate == unmated || passed[mate / 2UZ] ? std::nullopt : std::optional{std::pair{mate, walk.second + 1UZ}};
        });
    });
    return net;
}

auto leveled(Net net) -> Net {
    std::vector<double> levels(net.mates.size());
    const auto crossed = [&](const auto& node) { return net.crosses(node); };
    const auto stated = [&](std::size_t tip) { return net.bands[tip / 2UZ].stated; };
    const auto next = [&](std::size_t tip) -> std::optional<std::size_t> {
        const std::size_t reached = iterate(tip ^ 1UZ, [&](std::size_t far) -> std::optional<std::size_t> {
            const std::size_t mate = net.mates[far];
            return net.crosses(net.nodes[net.node_of[far]]) || mate == unmated || mate == tip ? std::nullopt : std::optional{mate ^ 1UZ};
        });
        return net.crosses(net.nodes[net.node_of[reached]]) ? std::optional{reached} : std::nullopt;
    };
    const auto raised = [&](std::size_t start) {
        std::vector<std::pair<std::size_t, double>> waiting{{start, 1.0}};
        follow(0UZ, [&](std::size_t place) -> std::optional<std::size_t> {
            const auto visited = [&] {
                const auto [tip, level] = waiting[place];
                net.clashes += levels[tip] * level < 0.0 && stated(tip) == 0.0 ? 1UZ : 0UZ;
                std::ranges::for_each(net.nodes[net.node_of[tip]] | std::views::take(levels[tip] == 0.0 ? 4 : 0), [&](std::size_t end) {
                    levels[end] = end == tip || end == net.mates[tip] ? level : -level;
                    waiting.append_range(next(end).transform([&](std::size_t far) { return std::pair{far, -levels[end]}; }));
                });
                return place + 1UZ;
            };
            return place == waiting.size() ? std::nullopt : std::optional{visited()};
        });
    };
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
    const auto lengths = mapped(net.curves, &Curve::length);
    auto ways = mapped(net.tips(), [&](std::size_t tip) { return net.nodes[net.node_of[tip]].size() > 2UZ ? 0.0 : endless; });
    std::ranges::for_each(net.tips() | std::views::filter([&](std::size_t tip) { return ways[tip] == 0.0; }), [&](std::size_t start) {
        follow(std::pair{start, 0.0}, [&](std::pair<std::size_t, double> state) -> std::optional<std::pair<std::size_t, double>> {
            const std::size_t far = state.first ^ 1UZ;
            const double next = state.second + lengths[state.first / 2UZ];
            const std::size_t mate = net.mates[far];
            ways[state.first] = state.second;
            ways[far] = std::min(ways[far], next);
            return mate != unmated && next < ways[mate] ? std::optional{std::pair{mate, next}} : std::nullopt;
        });
    });
    const auto free = mapped(net.tips(), [&](std::size_t tip) { return ways[tip] / net.bending.scale(net.curve(tip).from); });
    const double longest = greatest(free, seam, [](double way) static { return std::isfinite(way) ? way : 0.0; });
    std::ranges::for_each(net.tips(), [&](std::size_t tip) { net.end(tip).freedom = static_cast<float>(std::min(free[tip] / longest, 1.0)); });
    return net;
}

auto woven(const std::vector<Band>& bands, const Lattice& lattice, simd_double2 angle, bool merged) -> Net {
    const simd_double2 along = lattice.step(0UZ);
    const simd_double2 up = lattice.step(1UZ);
    const std::array offsets{simd_double2{}, along, up, along + up};
    const std::array own{along, up};
    const std::array doubled{2.0 * along, 2.0 * up};
    const std::vector tried = lattice.repeats() ? std::vector{own, std::array{along + up, up - along}, std::array{doubled[0], up}, std::array{along, doubled[1]}, doubled} : std::vector{own, doubled};
    const auto made = [&](std::size_t index) {
        const Lattice wide = Lattice::of(tried[index][0], tried[index][1]);
        const auto copies = firsts(offsets, [&](simd_double2 held, simd_double2 next) { return wide.apart(held, next).has_value(); });
        const auto copied = gathered(copies, [&](simd_double2 offset) { return bands | std::views::transform([=](const Band& band) { return band.moved({.glide = offset}); }); });
        return leveled(stranded(joined(distinct(parted(copied, wide, angle), wide, angle, merged), wide, angle)));
    };
    Net first = made(0UZ);
    const std::size_t most = first.clashes == 0UZ || (lattice.open[0] && lattice.open[1]) ? 1UZ : tried.size();
    auto best = iterate(std::pair{1UZ, std::optional<Net>{}}, [&](std::pair<std::size_t, std::optional<Net>> state) -> std::optional<std::pair<std::size_t, std::optional<Net>>> {
        const auto [index, held] = std::move(state);
        return index >= most || (held && held->clashes == 0UZ) ? std::nullopt : std::optional{std::pair{index + 1UZ, std::optional{made(index)}}};
    }).second;
    return best && best->clashes == 0UZ ? std::move(*best) : std::move(first);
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
        const simd_double2 end = iterate(std::pair{first, start}, [&](std::pair<std::size_t, simd_double2> step) -> std::optional<std::pair<std::size_t, simd_double2>> {
            const auto advanced = [&] {
                const Curve edge = net.curve(step.first);
                passed[step.first] = true;
                walk.edges.push_back({.tip = step.first, .shift = step.second - edge.from});
                walk.ring.push_back(edge.moved(step.second - edge.from));
                return std::pair{next(step.first), step.second + edge.way()};
            };
            return passed[step.first] ? std::nullopt : std::optional{advanced()};
        }).second;
        walk.area = simd_distance(end, start) < seam * static_cast<double>(walk.ring.size() + 1UZ) ? enclosed(walk.ring) : 0.0;
        walk.middle = middle_of(walk.ring);
        found.push_back(std::move(walk));
    });
    return found;
}

auto pieced(Net net) -> Net {
    constexpr double least = 1e-9;
    const auto found = walks(net);
    const auto encloses = [](const Walked& walk) static { return walk.area > least; };
    const auto owned = [&](const Edge_walked& edge, std::size_t piece, simd_int2 step) {
        shading_ornament_band& row = net.bands[edge.tip / 2UZ].row;
        (edge.tip % 2UZ == 0UZ ? row.left : row.right) = worded(piece, step);
    };
    const auto shifted = [](const std::vector<Curve>& ring, simd_double2 offset) static { return mapped(ring, [=](const Curve& side) { return side.moved(offset); }); };
    std::ranges::for_each(found | std::views::filter(encloses), [&](const Walked& walk) {
        const simd_double2 home = net.lattice.homed(walk.middle) - walk.middle;
        std::ranges::for_each(walk.edges, [&](const Edge_walked& edge) { owned(edge, net.pieces.size(), net.lattice.apart(-home - edge.shift, {}).value_or(simd_int2{})); });
        const auto told = walk.edges | std::views::transform([&](const Edge_walked& edge) { return net.bands[edge.tip / 2UZ].kinds[edge.tip % 2UZ]; });
        const auto kind = std::ranges::find_if(told, [](const auto& held) static { return held.has_value(); });
        net.pieces.push_back({.rings = {shifted(walk.ring, home)}, .area = walk.area, .middle = walk.middle + home, .kind = kind == told.end() ? std::nullopt : *kind});
    });
    const std::size_t closed = net.pieces.size();
    const double ground = std::abs(net.lattice.area()) - summed(net.pieces, &Piece::area);
    const double widest = greatest(
        net.pieces, 0.0, [](const Piece& piece) static { return greatest(piece.rings.front(), 0.0, [&](const Curve& side) { return simd_distance(side.from, piece.middle) + 0.5 * side.length(); }); });
    const auto middles =
        Spots::of(net.pieces | std::views::take(closed) | std::views::transform(&Piece::middle), net.lattice, 2.0 * widest + simd_length(net.lattice.along) + simd_length(net.lattice.up));
    std::ranges::for_each(found | std::views::filter(std::not_fn(encloses)), [&](const Walked& walk) {
        const Curve& edge = walk.ring.front();
        const simd_double2 inside = edge.middle() + 10.0 * seam * beside(unit(edge.way()));
        const auto held = middles.near(inside, widest + seam)
                          | std::views::filter([&](const Spot& spot) { return holds(net.pieces[spot.item], inside - net.lattice.offset(spot.step)); })
                          | std::ranges::to<std::vector>();
        const auto around = std::ranges::min_element(held, {}, [&](const Spot& spot) { return net.pieces[spot.item].area; });
        const bool enclosed_by = around != held.end();
        const bool running = !enclosed_by && net.lattice.repeats();
        net.pieces.append_range(std::views::repeat(Piece{.rings = {}, .area = -std::max(ground, least), .middle = {}}, running && net.pieces.size() == closed ? 1 : 0));
        std::ranges::for_each(walk.edges, [&](const Edge_walked& own) {
            const simd_int2 apart = net.lattice.apart({}, own.shift).value_or(simd_int2{});
            owned(own, enclosed_by ? around->item : running ? closed : std::size_t{shading_ornament_no_piece}, enclosed_by ? around->step + apart : simd_int2{});
        });
        std::ranges::for_each(
            std::ranges::subrange(around, held.end()) | std::views::take(1), [&](const Spot& own) { net.pieces[own.item].rings.push_back(shifted(walk.ring, -net.lattice.offset(own.step))); });
    });

    struct Shape {
        double area;
        std::size_t corners;
    };

    const auto shape_of = [&](const Piece& piece) {
        const double scale = net.bending.scale(piece.middle);
        return Shape{.area = piece.area / (scale * scale), .corners = std::ranges::fold_left(piece.rings, 0UZ, [](std::size_t sum, const auto& ring) static { return sum + ring.size(); })};
    };
    const auto alike = [](const Shape& first, const Shape& second) static { return first.corners == second.corners && std::abs(first.area - second.area) < 1e-3; };
    std::ranges::for_each(net.pieces | std::views::filter([](const Piece& piece) static { return !piece.rings.empty(); }), [](Piece& piece) static { piece.area = summed(piece.rings, enclosed); });
    const auto every = mapped(net.pieces, shape_of);
    auto sorted = every;
    std::ranges::stable_sort(sorted, std::ranges::greater{}, &Shape::area);
    const auto shapes = firsts(sorted, alike);
    std::ranges::for_each(std::views::indices(net.pieces.size()), [&](std::size_t index) {
        const auto shape = std::ranges::find_if(shapes, [&](const Shape& held) { return alike(held, every[index]); });
        net.pieces[index].kind = net.pieces[index].kind.value_or(static_cast<std::uint32_t>(std::ranges::distance(shapes.begin(), shape)));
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

auto angles_of(const Made& made) -> Bounded<simd_double2, 5> {
    const double own = std::atan2(made.net.angle.y, made.net.angle.x);
    const auto [least, most] = made.contact;
    return most > least ? Bounded<simd_double2, 5>::of(bearing(least), bearing(0.5 * (least + own)), bearing(own), bearing(0.5 * (own + most)), bearing(most))
                        : Bounded<simd_double2, 5>::of(bearing(own));
}

auto pointed(const Net& net, std::span<const simd_double2> angles) -> double {
    constexpr double bluntest = 0.125;
    const auto sharp = [&](std::size_t tip) { return net.end(tip).joint == shading_ornament_joint_mitered; };
    return greatest(net.tips() | std::views::filter(sharp), 1.0, [&](std::size_t tip) {
        return greatest(angles, 1.0, [&](simd_double2 angle) { return 1.0 / std::max(std::abs(wedge(net.curve(tip, angle).leaving(), placed(net.end(tip).inward))), bluntest); });
    });
}

auto bucketed(const Net& net, std::span<const simd_double2> angles, double reach, double strayed) -> Buckets {
    struct Held {
        Bounded<Curve, 5> curves;
        double slack;
        double reach;
    };

    const Lattice& lattice = net.lattice;
    const auto held = mapped(net.bands, [&](const Band& band) {
        Bounded<Curve, 5> curves{.count = angles.size()};
        std::ranges::transform(angles, curves.items.begin(), [&](simd_double2 angle) { return band.curve(angle); });
        const auto moved = [](const Curve& first, const Curve& second) static { return 0.5 * std::max(simd_distance(first.from, second.from), simd_distance(first.to, second.to)); };
        const double slack = std::ranges::fold_left(curves.span() | std::views::pairwise_transform(moved), 0.0, std::ranges::max);
        const Curve& own = curves.items[angles.size() / 2UZ];
        return Held{.curves = curves, .slack = slack, .reach = reach * std::max(net.bending.scale(own.from), net.bending.scale(own.to))};
    });
    const auto middles = mapped(held, [&](const Held& band) { return band.curves.items[angles.size() / 2UZ].middle(); });
    const double wide = greatest(std::views::indices(held.size()), 0.0, [&](std::size_t band) {
        return held[band].slack + greatest(held[band].curves.span(), 0.0, [&](const Curve& curve) { return simd_distance(curve.middle(), middles[band]) + 0.5 * curve.length(); });
    });
    const auto bounds = std::ranges::fold_left(held | std::views::transform([](const Held& band) static { return band.curves.span(); }) | std::views::join,
        std::array{simd_make_double2(endless, endless), simd_make_double2(-endless, -endless)},
        [&](std::array<simd_double2, 2> limits, const Curve& curve) {
            return std::ranges::fold_left(std::array{curve.from, curve.middle(), curve.to}, limits, [&](std::array<simd_double2, 2> kept, simd_double2 place) {
                const simd_double2 share = lattice.shares(place);
                return std::array{simd_min(kept[0], share), simd_max(kept[1], share)};
            });
        });
    const simd_double2 margin = simd_make_double2(reach / lattice.height(0UZ), reach / lattice.height(1UZ));
    const simd_double2 low = simd_make_double2(lattice.open[0] ? bounds[0].x - margin.x : 0.0, lattice.open[1] ? bounds[0].y - margin.y : 0.0);
    const simd_double2 span = simd_make_double2(lattice.open[0] ? bounds[1].x - bounds[0].x + 2.0 * margin.x : 1.0, lattice.open[1] ? bounds[1].y - bounds[0].y + 2.0 * margin.y : 1.0);
    const auto side = static_cast<std::uint32_t>(std::clamp(std::ceil(std::sqrt(8.0 * static_cast<double>(held.size()))), 1.0, 1024.0));
    const simd_double2 column = span.x / side * lattice.along;
    const simd_double2 row = span.y / side * lattice.up;
    const double radius = 0.5 * std::max(simd_length(column + row), simd_length(column - row)) + strayed;
    const auto spots = Spots::of(middles, lattice, reach + wide + 2.0 * radius + simd_length(lattice.along) + simd_length(lattice.up));
    const auto distances = [&](const Spot& spot, simd_double2 middle) {
        const Held& band = held[spot.item];
        const auto [nearest, farthest] =
            std::ranges::minmax(band.curves.span() | std::views::transform([&](const Curve& curve) { return curve.distance(middle - (spot.place - middles[spot.item])); }));
        return std::pair{nearest - band.slack, farthest + band.slack};
    };
    Buckets made{.low = low, .span = span, .side = side, .buckets = {}, .entries = {}};
    std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t bucket) {
        const simd_double2 share = low + (simd_double(simd_make_uint2(bucket % side, bucket / side)) + 0.5) * span / side;
        const simd_double2 middle = share.x * lattice.along + share.y * lattice.up;
        const auto nearest = [&](double held_within) {
            return std::ranges::fold_left(spots.near(middle, held_within), endless, [&](double found, const Spot& spot) { return std::min(found, distances(spot, middle).second); });
        };
        const auto searched = iterate(std::array{wide + radius, nearest(wide + radius)},
            [&](std::array<double, 2> step) { return std::isfinite(step[1]) ? std::nullopt : std::optional{std::array{2.0 * step[0], nearest(2.0 * step[0])}}; });
        const double limit = nearest(searched[1] + wide) + radius;
        const auto first = static_cast<std::uint32_t>(made.entries.size());
        made.entries.append_range(spots.near(middle, std::max(reach, limit) + radius + wide) | std::views::filter([&](const Spot& spot) {
            return distances(spot, middle).first <= std::max(held[spot.item].reach, limit) + radius;
        }) | std::views::transform([](const Spot& spot) static { return worded(spot.item, spot.step); }));
        made.buckets.push_back({.first = first, .count = static_cast<std::uint32_t>(made.entries.size()) - first});
    });
    return made;
}

auto meeting(const Net& net, const std::vector<std::size_t>& node) -> simd_double2 {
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
    const bool blunt = std::ranges::any_of(node, [&](std::size_t tip) { return net.end(tip).joint == shading_ornament_joint_round; });
    return simd_make_double2(
        blunt || count > 2UZ ? std::ranges::fold_left(std::views::indices(count), 0.0, shared) : 0.0, net.crosses(node) ? width(node[0]) / std::max(std::abs(std::sin(turn(0UZ))), flattest) : 0.0);
}

auto written(const Made& made, const shading_ornament_design& design, const shading_ornament_strap& strap) -> std::vector<std::byte> {
    const Net& net = made.net;
    const auto eased = [](double share) static { return share * share * (3.0 - 2.0 * share); };
    const simd_double2 lengths = std::ranges::fold_left(std::views::indices(net.bands.size()), simd_double2{}, [&](simd_double2 sum, std::size_t index) {
        const Band& band = net.bands[index];
        const auto weight = [&](const shading_ornament_end& end) { return simd_make_double2(double{end.width}, double{end.width} * eased(double{end.freedom})); };
        return sum + 0.5 * net.curves[index].length() * (weight(band.row.from) + weight(band.row.to));
    }) / static_cast<double>(made.choices);
    const simd_double2 meetings = std::ranges::fold_left(net.nodes, simd_double2{}, [&](simd_double2 sum, const auto& node) { return sum + meeting(net, node); });
    const double widest = greatest(net.tips(), 1.0, [&](std::size_t tip) { return double{net.end(tip).width}; });
    const auto angles = angles_of(made);
    const double strayed = std::numbers::sqrt2 * double{shading_ornament_farthest_stray} * double{strap.stray};
    const double half_step = 0.5 * (simd_length(net.lattice.along) + simd_length(net.lattice.up));
    const bool closed = !net.pieces.empty() && made.contact[1] <= made.contact[0] && std::ranges::none_of(net.pieces, [](const Piece& piece) static { return piece.area < 0.0; });
    const double largest = greatest(net.pieces, 0.0, &Piece::area);
    const double farthest = net.lattice.repeats() ? strayed + (closed ? std::min(half_step, std::sqrt(largest / std::numbers::pi)) : half_step) : endless;
    const double half_width = std::min(0.5 * double{strap.width} * widest * (1.0 + double{strap.swell}) + double{design.give.y}, farthest);
    const auto over_scale = [&](auto weight) { return std::max(summed(net.pieces, [&](const Piece& piece) { return std::abs(piece.area) * weight(1.0 / net.bending.scale(piece.middle)); }), seam); };
    const bool round = net.bending.radius > 0.0;
    const double spread = round ? over_scale(std::identity{}) : std::abs(net.lattice.area());
    const double finest = 0.5 * spread / std::max(lengths.x, seam);
    const Buckets held = bucketed(net, angles.span(), half_width * pointed(net, angles.span()) + double{strap.gap} + double{strap.inner} + 4.0 * double{strap.wander} + std::min(finest, 1.0), strayed);
    const double area = round ? spread : spread * held.span.x * held.span.y;
    const double met_area = round ? over_scale([](double share) static { return share * share; }) : area;
    const auto pieces =
        mapped(net.pieces, [](const Piece& piece) static { return shading_ornament_piece{.middle = packed(piece.middle), .area = static_cast<float>(piece.area), .kind = piece.kind.value_or(0U)}; });
    const auto kinds = std::ranges::fold_left(pieces, Vector3{}, [](Vector3 sum, const shading_ornament_piece& piece) static {
        const double kind = piece.kind;
        return sum + std::abs(double{piece.area}) * Vector3{.x = kind, .y = kind * kind, .z = 1.0};
    });
    std::vector<std::byte> bytes(sizeof(shading_ornament_rows));
    bytes.append_range(std::as_bytes(std::span{held.buckets}));
    const auto stored = [&](const auto& list) {
        const std::size_t first = bytes.size();
        bytes.append_range(std::as_bytes(std::span{list}));
        return static_cast<std::uint32_t>(first);
    };
    const shading_ornament_rows rows{
        .along = packed(net.lattice.along),
        .up = packed(net.lattice.up),
        .low = packed(held.low),
        .span = packed(held.span),
        .open = (net.lattice.open[0] ? 1U : 0U) | (net.lattice.open[1] ? 2U : 0U),
        .side = held.side,
        .entries = stored(held.entries),
        .bands = stored(mapped(net.bands, &Band::row)),
        .pieces = stored(pieces),
        .choices = made.choices,
        .second = made.choices > 1U ? design.second : 0U,
        .choosing = design.choosing,
        .contact = {static_cast<float>(made.contact[0]), static_cast<float>(made.contact[1])},
        .length = static_cast<float>(lengths.x / area),
        .freed = static_cast<float>(lengths.y / area),
        .overlap = static_cast<float>(meetings.x / made.choices / met_area),
        .crossings = static_cast<float>(meetings.y / made.choices / met_area),
        .kinds = packed(kinds.xy() / std::max(kinds.z, std::numeric_limits<double>::min())),
        .farthest = static_cast<float>(farthest),
        .radius = static_cast<float>(net.bending.radius),
        .least = static_cast<float>(net.bending.least)
    };
    std::ranges::copy(std::as_bytes(std::span{&rows, 1UZ}), bytes.begin());
    return bytes;
}

auto outlined(const Net& net, shading_ornament_cell& cell) -> field_made {
    const auto ringed = [&](std::size_t piece, std::size_t number) {
        const std::vector<Curve>& ring = net.pieces[piece].rings[number];
        const auto turning = [&](std::size_t index) {
            const Curve& before = ring[(index + ring.size() - 1UZ) % ring.size()];
            return before.bulge != 0.0 || ring[index].bulge != 0.0 || simd_dot(unit(before.way()), unit(ring[index].way())) < 1.0 - 1e-8;
        };
        return mapped(std::views::indices(ring.size()) | std::views::filter(turning), [&](std::size_t index) {
            return shading_ornament_cell_corner{
                .place = packed(ring[index].from),
                .bulge = static_cast<float>(ring[index].bulge),
                .piece = static_cast<std::uint32_t>(piece),
                .ring = static_cast<std::uint32_t>(number),
                .kind = net.pieces[piece].kind.value_or(0U)
            };
        });
    };
    const auto corners = gathered(std::views::indices(net.pieces.size()), [&](std::size_t piece) {
        return std::views::indices(net.pieces[piece].rings.size()) | std::views::transform([&ringed, piece](std::size_t number) { return ringed(piece, number); }) | std::views::join;
    });
    const auto room = borrowed(cell.corners, cell.count);
    const bool fits = room.size() >= corners.size();
    std::ranges::copy(corners | std::views::take(fits ? std::ranges::ssize(corners) : 0), room.begin());
    cell.count = corners.size();
    cell.along = packed(net.lattice.step(0UZ));
    cell.up = packed(net.lattice.step(1UZ));
    return fits || cell.corners == nullptr ? made_in(corners.size() * sizeof(shading_ornament_cell_corner), static_cast<std::uint32_t>(corners.size())) : refusal(shading_ornament_reason_space);
}

// --- [BUILD]

auto reached(const std::vector<Tile>& tiles, const Lattice& lattice, const shading_ornament_design& design, const Net& net, double contact) -> std::array<double, 2> {
    constexpr double parts = 8.0;
    const auto count = [&](double angle) {
        return strap_bands(tiles, bearing(angle), double{design.split}).transform([&](const std::vector<Band>& bands) { return parted(bands, lattice, bearing(angle)).size(); }).value_or(0UZ);
    };
    const bool stuck = std::ranges::any_of(net.tips(), [&](std::size_t tip) {
        const shading_ornament_end& end = net.end(tip);
        return !slides(end) && simd_distance(placed(end.middle), net.bands[tip / 2UZ].side.contact) > seam;
    });
    const std::size_t own = stuck ? 0UZ : count(contact);
    const auto far = [&](double give) {
        return contact + give / parts * iterate(0.0, [&](double passed) {
            const double angle = contact + give / parts * (passed + 1.0);
            return stuck || passed >= parts || angle <= 0.0 || angle >= 0.5 * std::numbers::pi || count(angle) != own ? std::nullopt : std::optional{passed + 1.0};
        });
    };
    return {far(-double{design.give.x}), far(double{design.give.x})};
}

auto made_of(const shading_ornament_design& design, const shading_ornament_strap& strap) -> std::expected<Made, field_made> {
    const auto contact = double{strap.contact};
    const simd_double2 angle = bearing(contact);
    const bool sliding = design.form == shading_ornament_form_contact;
    const bool joining = design.form == shading_ornament_form_joins;
    const auto joins = borrowed(design.joins.first, design.joins.count);
    const std::uint32_t choices = std::ranges::fold_left(joins, 1U, [](std::uint32_t most, const shading_ornament_join& join) static { return std::max(most, join.choice + 1U); });
    const bool varied = joining && design.choosing != shading_ornament_choosing_listed && choices > 1U;

    const auto formed = [&](const Panel& panel, const std::vector<Tile>& listed) {
        const Lattice lattice = panel.lattice();
        const auto drawn = std::ranges::to<std::vector>(listed | std::views::filter([](const Tile& tile) static { return !tile.corners.empty(); }));
        const auto spread = spread_tiles(drawn, panel);
        const auto tiles = panel.round() && sliding ? rounded(spread, listed, panel.bending()) : spread;
        const auto netted = [&](const std::vector<Band>& held, const Lattice& own) {
            const auto bands = mapped(held, [&](const Band& band) { return panel.round() && !sliding ? band.bent(panel.bending()) : band; });
            Net net = woven(bands, own, angle, design.merged != 0U);
            net.bending = panel.bending();
            net.bending.least = std::ranges::fold_left(bands | std::views::transform(&Band::rim), endless, std::ranges::min);
            return freed(std::move(net));
        };
        const auto chosen = [&](const std::vector<Band>& held) {
            Net net = netted(held, Lattice::of({}, {}));
            std::ranges::for_each(net.nodes | std::views::filter([](const auto& node) static { return node.size() == 1UZ; }) | std::views::join,
                [&](std::size_t tip) { net.end(tip).joint = shading_ornament_joint_straight; });
            net.lattice = lattice;
            return Made{.net = std::move(net), .choices = choices, .contact = {contact, contact}};
        };
        const auto fixed = [&](const std::vector<Band>& held) {
            Net net = pieced(netted(held, lattice));
            const std::array<double, 2> range = sliding && design.give.x > 0.0F ? reached(tiles, lattice, design, net, contact) : std::array{contact, contact};
            return Made{.net = std::move(net), .choices = 1U, .contact = range};
        };
        const auto fitted = [](Made made) static {
            return require(!made.net.bands.empty(), refusal(shading_ornament_reason_empty))
                .and_then([&] { return require(std::max(made.net.bands.size(), made.net.pieces.size()) < shading_ornament_no_piece, refusal(shading_ornament_reason_size)); })
                .transform([&] { return std::move(made); });
        };
        return bands_of(drawn, tiles, panel, angle).and_then([&](const std::vector<Band>& held) {
            return require(!held.empty(), refusal(shading_ornament_reason_empty)).and_then([&] { return fitted(varied ? chosen(held) : fixed(held)); });
        });
    };

    return (design.courses.length > 0.0F ? std::expected<Listed, field_made>{coursed(design.courses)} : listed_tiles(design)).and_then([&](const Listed& listed) {
        const Panel panel{.design = design, .along = listed.along, .up = listed.up};
        const auto entries = panel.choices();
        const std::size_t columns = panel.stated()[0];
        const auto unknown = std::ranges::find_if(entries, [&](const shading_ornament_choice& entry) { return joining && entry.choice > choices; });
        const bool aligned = simd_length(panel.along) > 0.0 && simd_length(panel.up) > 0.0 && std::abs(wedge(unit(panel.along), unit(panel.up))) < seam;
        const bool open = panel.round() && (columns < 3UZ || simd_length(panel.along) == 0.0);
        return require(!aligned && !open, refusal(shading_ornament_reason_steps))
            .and_then([&] { return require(entries.size() % columns == 0UZ, refusal(shading_ornament_reason_choice, entries.size())); })
            .and_then([&] { return require(unknown == entries.end(), refusal(shading_ornament_reason_choice, static_cast<std::size_t>(std::ranges::distance(entries.begin(), unknown)))); })
            .and_then([&] { return formed(panel, listed.tiles); });
    });
}

template <typename Finish>
auto built(const shading_ornament_design& design, const shading_ornament_strap& strap, Finish finish) noexcept -> field_made try {
    const auto made = made_of(design, strap);
    return made ? finish(*made) : made.error();
} catch (const std::bad_alloc&) {
    return refusal(shading_ornament_reason_memory);
}

}

// --- [EXPORTED]

auto shading_ornament_cell_build(const shading_ornament_design* const design, const shading_ornament_strap* const strap, shading_ornament_cell* const cell) noexcept -> field_made {
    return built(*design, *strap, [&](const Made& made) { return outlined(made.net, *cell); });
}

auto field_ornament_made(const void* const record, void* _Nullable const block) noexcept -> field_made {
    field_ornament held{};
    std::ranges::copy(borrowed(static_cast<const std::byte*>(record), sizeof(held)), std::as_writable_bytes(std::span{&held, 1UZ}).begin());
    return built(held.design, held.strap, [&](const Made& made) {
        const auto bytes = written(made, held.design, held.strap);
        const auto room = borrowed(static_cast<std::byte*>(block), bytes.size());
        std::ranges::copy(bytes | std::views::take(std::ranges::ssize(room)), room.begin());
        return made_in(bytes.size(), 1U);
    });
}

#pragma clang assume_nonnull end
