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
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "lowering.h"

#pragma clang assume_nonnull begin

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double seam = 1e-5;
constexpr std::size_t unmated = std::numeric_limits<std::size_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLANE]

struct Point {
    double x{};
    double y{};

    static auto of(const packed_float2& held) -> Point { return {held.x, held.y}; }

    static auto bearing(double angle) -> Point { return {std::cos(angle), std::sin(angle)}; }

    auto packed() const -> packed_float2 { return {static_cast<float>(x), static_cast<float>(y)}; }

    friend auto operator+(Point a, Point b) -> Point { return {a.x + b.x, a.y + b.y}; }

    friend auto operator-(Point a, Point b) -> Point { return {a.x - b.x, a.y - b.y}; }

    friend auto operator*(double scale, Point a) -> Point { return {scale * a.x, scale * a.y}; }

    auto dot(Point other) const -> double { return x * other.x + y * other.y; }

    auto cross(Point other) const -> double { return x * other.y - y * other.x; }

    auto length() const -> double { return std::hypot(x, y); }

    auto unit() const -> Point {
        const double size = length();
        return size > 0.0 ? (1.0 / size) * *this : Point{};
    }

    auto beside() const -> Point { return {-y, x}; }

    auto turned(Point by) const -> Point { return {x * by.x - y * by.y, x * by.y + y * by.x}; }
};

struct Repeat_step {
    std::int32_t along{};
    std::int32_t up{};

    friend auto operator+(Repeat_step a, Repeat_step b) -> Repeat_step { return {a.along + b.along, a.up + b.up}; }

    friend auto operator-(Repeat_step a, Repeat_step b) -> Repeat_step { return {a.along - b.along, a.up - b.up}; }

    auto packed(std::uint32_t entry) const -> std::uint32_t { return entry | (static_cast<std::uint32_t>(along) & 0xFFU) << 16U | (static_cast<std::uint32_t>(up) & 0xFFU) << 24U; }
};

struct Lattice {
    Point along;
    Point up;
    std::array<bool, 2> open;

    static auto of(Point first, Point second) -> Lattice {
        const bool no_first = first.length() == 0.0;
        const bool no_second = second.length() == 0.0;
        const Point beside = no_second ? Point{1.0, 0.0} : -1.0 * second.beside().unit();
        const Point run = no_first ? beside : first;
        return {run, no_second ? run.unit().beside() : second, {no_first, no_second}};
    }

    auto repeats() const -> bool { return !open[0] && !open[1]; }

    auto area() const -> double { return along.cross(up); }

    auto shares(Point place) const -> std::array<double, 2> { return {place.cross(up) / area(), along.cross(place) / area()}; }

    auto offset(Repeat_step step) const -> Point { return static_cast<double>(step.along) * along + static_cast<double>(step.up) * up; }

    auto home(Point place) const -> Repeat_step {
        const auto [first, second] = shares(place);
        const auto whole = [](bool once, double share) { return once ? 0 : static_cast<std::int32_t>(std::floor(share + seam)); };
        return {whole(open[0], first), whole(open[1], second)};
    }

    auto apart(Point place, Point other) const -> std::optional<Repeat_step> {
        const auto [first, second] = shares(place - other);
        const auto whole = [](bool once, double share) { return once ? 0 : static_cast<std::int32_t>(std::lround(share)); };
        const Repeat_step step{whole(open[0], first), whole(open[1], second)};
        return (place - other - offset(step)).length() < seam ? std::optional{step} : std::nullopt;
    }

    auto height(std::size_t axis) const -> double { return std::abs(area()) / (axis == 0UZ ? up : along).length(); }

    auto window(double reach) const -> std::vector<Repeat_step> {
        const auto times = [&](std::size_t axis) { return open[axis] ? 0 : static_cast<std::int32_t>(std::clamp(std::ceil(reach / height(axis)), 1.0, 100.0)); };
        const auto [columns, rows] = std::array{times(0UZ), times(1UZ)};
        return std::views::iota(-rows, rows + 1)
               | std::views::transform([=](std::int32_t row) { return std::views::iota(-columns, columns + 1) | std::views::transform([=](std::int32_t column) { return Repeat_step{column, row}; }); })
               | std::views::join
               | std::ranges::to<std::vector>();
    }
};

struct Curve {
    Point from;
    Point to;
    double bulge{};

    auto way() const -> Point { return to - from; }

    auto center() const -> Point { return 0.5 * (from + to) + (1.0 - bulge * bulge) / (4.0 * bulge) * way().beside(); }

    auto radius() const -> double { return way().length() * (1.0 + bulge * bulge) / (4.0 * std::abs(bulge)); }

    auto sweep() const -> double { return 4.0 * std::atan(bulge); }

    auto length() const -> double { return bulge == 0.0 ? way().length() : radius() * std::abs(sweep()); }

    auto at(double share) const -> Point { return bulge == 0.0 ? from + share * way() : center() + (from - center()).turned(Point::bearing(share * sweep())); }

    auto heading(double share) const -> Point { return bulge == 0.0 ? way().unit() : std::copysign(1.0, bulge) * (at(share) - center()).unit().beside(); }

    auto share(Point place) const -> double {
        const auto bent = [&] {
            const Point first = from - center();
            const Point here = place - center();
            const double turned = std::copysign(1.0, bulge) * std::atan2(first.cross(here), first.dot(here));
            const double whole = std::abs(sweep());
            return (turned < 0.5 * whole - std::numbers::pi ? turned + 2.0 * std::numbers::pi : turned) / whole;
        };
        return bulge == 0.0 ? (place - from).dot(way()) / way().dot(way()) : bent();
    }

    auto distance(Point place) const -> double {
        const double passed = share(place);
        const auto beside = [&] { return bulge == 0.0 ? std::abs(way().unit().cross(place - from)) : std::abs((place - center()).length() - radius()); };
        return passed < 0.0 || passed > 1.0 ? std::min((place - from).length(), (place - to).length()) : beside();
    }

    auto swept() const -> double { return bulge == 0.0 ? 0.0 : 0.5 * radius() * radius() * (sweep() - std::sin(sweep())); }
};

struct Crossed {
    double first;
    double second;
    Point place;
};

// --- [BANDS]

struct Side {
    Point contact;
    Point heading;
};

struct End {
    Point corner;
    Point inward{};
    double reach{};
    double skew{};
    double half_angle{};
    double level{};
    std::uint32_t joint = shading_ornament_joint_straight;

    auto at(double contact) const -> Point {
        const double sine = std::sin(contact);
        const double along = reach != 0.0 ? reach * sine / std::sin(half_angle + contact) : 0.0;
        const double across = skew != 0.0 ? skew * sine / std::cos(half_angle + contact) : 0.0;
        return corner + along * inward + across * inward.beside();
    }

    auto slides() const -> bool { return reach != 0.0 || skew != 0.0; }

    auto moved(Point offset) const -> End {
        End next = *this;
        next.corner = corner + offset;
        return next;
    }

    auto packed() const -> shading_ornament_end {
        return {
            .corner = corner.packed(),
            .inward = inward.packed(),
            .reach = static_cast<float>(reach),
            .skew = static_cast<float>(skew),
            .half_angle = static_cast<float>(half_angle),
            .level = static_cast<float>(level)
        };
    }
};

struct Owner {
    std::uint32_t piece = shading_ornament_no_piece;
    Repeat_step step{};
};

struct Band {
    End from;
    End to;
    double bulge{};
    std::array<double, 2> widths{1.0, 1.0};
    double stated{};
    std::uint32_t choice{};
    std::optional<Side> side{};
    bool leaving{};
    std::array<double, 2> freedom{};
    std::array<double, 2> along{0.0, 1.0};
    std::uint32_t strand{};
    std::array<Owner, 2> owners{};

    auto curve(double contact) const -> Curve { return {from.at(contact), to.at(contact), bulge}; }

    auto end(bool last) -> End& { return last ? to : from; }

    auto end(bool last) const -> const End& { return last ? to : from; }

    auto moved(Point offset) const -> Band {
        Band next = *this;
        next.from = from.moved(offset);
        next.to = to.moved(offset);
        next.side = side.transform([&](const Side& held) { return Side{held.contact + offset, held.heading}; });
        return next;
    }
};

struct Tile {
    std::vector<Point> corners;
    std::uint32_t kind;
    std::uint32_t skip;

    auto count() const -> std::size_t { return corners.size(); }

    auto side(std::size_t index) const -> Curve { return {corners[index % count()], corners[(index + 1UZ) % count()]}; }

    auto middle() const -> Point { return 1.0 / static_cast<double>(count()) * std::ranges::fold_left(corners, Point{}, std::plus{}); }

    auto convex() const -> bool {
        return std::ranges::all_of(std::views::indices(count()), [&](std::size_t index) { return side(index).way().unit().cross(side(index + 1UZ).way().unit()) > 1e-9; });
    }
};

struct Meeting {
    std::uint32_t turn;
    double bend;
    std::size_t tip;
};

struct Node {
    Point place;
    std::uint32_t choice;
    std::vector<Meeting> ends;
};

struct Piece {
    std::vector<Point> corners;
    std::vector<double> bulges;
    double area;
    Point middle;
    std::uint32_t kind{};

    auto side(std::size_t index) const -> Curve { return {corners[index], corners[(index + 1UZ) % corners.size()], bulges[index]}; }

    auto holds(Point place) const -> bool {
        return std::ranges::fold_left(std::views::indices(corners.size()), false, [&](bool inside, std::size_t index) {
            const Curve edge = side(index);
            const Point a = edge.from;
            const Point b = edge.to;
            const bool passed = (a.y > place.y) != (b.y > place.y) && place.x < a.x + (place.y - a.y) * (b.x - a.x) / (b.y - a.y);
            const bool beyond = edge.bulge != 0.0 && (place - edge.center()).length() < edge.radius() && edge.way().cross(place - a) * edge.bulge < 0.0;
            return (inside != passed) != beyond;
        });
    }
};

struct Net {
    Lattice lattice;
    double contact;
    std::vector<Band> bands;
    std::vector<Node> nodes;
    std::vector<std::size_t> node_of;
    std::vector<std::size_t> mates;
    std::vector<Piece> pieces;
    std::size_t clashes{};

    auto band(std::size_t tip) const -> const Band& { return bands[tip / 2UZ]; }

    auto end(std::size_t tip) -> End& { return bands[tip / 2UZ].end(tip % 2UZ != 0UZ); }

    auto away(std::size_t tip) const -> Point {
        const Curve curve = band(tip).curve(contact);
        return tip % 2UZ == 0UZ ? curve.heading(0.0) : -1.0 * curve.heading(1.0);
    }

    auto crosses(const Node& node) const -> bool {
        const auto paired = [&](std::size_t index) { return mates[node.ends[index].tip] == node.ends[index + 2UZ].tip; };
        return node.ends.size() == 4UZ && paired(0UZ) && paired(1UZ);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang unsafe_buffer_usage begin

template <typename Item>
auto records(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
    return {first, first != nullptr ? count : 0UZ};
}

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

// --- [CROSSINGS]

auto crossings(const Curve& first, const Curve& second) -> std::vector<Crossed> {
    constexpr double touching = 1e-9;
    const auto seen = [&](Point place) { return Crossed{first.share(place), second.share(place), place}; };
    const auto both = [&](Point foot, Point way, double square) {
        const double reach = std::sqrt(std::max(square, 0.0));
        return square < -touching ? std::vector<Crossed>{} : square <= touching ? std::vector{seen(foot)} : std::vector{seen(foot + reach * way), seen(foot - reach * way)};
    };
    const auto lines = [&] {
        const double turn = first.way().cross(second.way());
        const bool parallel = std::abs(turn) <= 1e-9 * first.way().length() * second.way().length();
        return parallel ? std::vector<Crossed>{} : std::vector{seen(first.from + (second.from - first.from).cross(second.way()) / turn * first.way())};
    };
    const auto mixed = [&](const Curve& line, const Curve& bend) {
        const Point way = line.way().unit();
        const Point foot = line.from + way.dot(bend.center() - line.from) * way;
        const double apart = (bend.center() - foot).length();
        return both(foot, way, bend.radius() * bend.radius() - apart * apart);
    };
    const auto arcs = [&] {
        const Point between = second.center() - first.center();
        const double span = between.length();
        const double reach = (first.radius() * first.radius() - second.radius() * second.radius() + span * span) / (2.0 * span);
        return span < seam ? std::vector<Crossed>{} : both(first.center() + reach * between.unit(), between.unit().beside(), first.radius() * first.radius() - reach * reach);
    };
    return first.bulge == 0.0 ? (second.bulge == 0.0 ? lines() : mixed(first, second)) : second.bulge == 0.0 ? mixed(second, first) : arcs();
}

auto met(const Side& leaving, const Side& reaching, double contact, Point place) -> End {
    const double turn = leaving.heading.cross(reaching.heading);
    const auto slid = [&] {
        const Point corner = leaving.contact + (reaching.contact - leaving.contact).cross(reaching.heading) / turn * leaving.heading;
        const double before = (corner - leaving.contact).dot(leaving.heading);
        const double after = (reaching.contact - corner).dot(reaching.heading);
        const Point back = -1.0 * leaving.heading;
        const double angle = std::atan2(reaching.heading.cross(back), reaching.heading.dot(back));
        const double half_angle = 0.5 * (angle < 0.0 ? angle + 2.0 * std::numbers::pi : angle);
        const double skew = 0.5 * (after - before);
        return End{
            .corner = corner,
            .inward = reaching.heading.turned(Point::bearing(half_angle)),
            .reach = 0.5 * (before + after),
            .skew = std::abs(skew) > seam * (std::abs(before) + std::abs(after)) ? skew : 0.0,
            .half_angle = half_angle
        };
    };
    const End fixed{.corner = place};
    const End held = std::abs(turn) > 1e-9 ? slid() : fixed;
    return (held.at(contact) - place).length() < seam ? held : fixed;
}

// --- [DESIGN]

struct Move {
    Point turn;
    Point line;
    Point glide;
    bool mirrored;

    auto operator()(Point place) const -> Point { return ((mirrored ? Point{place.x, -place.y}.turned(line) : place) + glide).turned(turn); }

    auto operator()(const Curve& curve) const -> Curve { return {(*this)(curve.from), (*this)(curve.to), mirrored ? -curve.bulge : curve.bulge}; }
};

auto moves(const shading_ornament_design& design) -> std::vector<Move> {
    const std::uint32_t turns = std::clamp(design.symmetry.turns, 1U, static_cast<std::uint32_t>(shading_symmetry_turns));
    const Point glide = static_cast<double>(design.symmetry.glide.x) * Point::of(design.along) + static_cast<double>(design.symmetry.glide.y) * Point::of(design.up);
    return std::views::indices(turns * (design.symmetry.mirrored != 0U ? 2U : 1U)) | std::views::transform([&](std::uint32_t index) {
        const bool mirrored = index >= turns;
        return Move{Point::bearing(2.0 * std::numbers::pi * (index % turns) / turns), Point::bearing(2.0 * design.symmetry.axis), mirrored ? glide : Point{}, mirrored};
    }) | std::ranges::to<std::vector>();
}

struct Place_drawn {
    Point offset;
    std::uint32_t choice;
};

auto drawing(const shading_ornament_design& design) -> std::vector<Place_drawn> {
    const auto choices = records(design.choices.first, design.choices.count);
    const auto placed = [&](std::size_t index) {
        const std::size_t columns = design.columns;
        return Place_drawn{static_cast<double>(index % columns) * Point::of(design.along) + static_cast<double>(index / columns) * Point::of(design.up), choices[index].choice};
    };
    return choices.empty() ? std::vector{Place_drawn{{}, 1U}} : std::views::indices(choices.size()) | std::views::transform(placed) | std::ranges::to<std::vector>();
}

auto lattice_of(const shading_ornament_design& design) -> Lattice {
    const double columns = design.choices.count > 0U ? design.columns : 1.0;
    const double rows = design.choices.count > 0U ? static_cast<double>(design.choices.count) / columns : 1.0;
    return design.single != 0U ? Lattice::of({}, {}) : Lattice::of(columns * Point::of(design.along), rows * Point::of(design.up));
}

auto listed_tiles(const shading_ornament_design& design) -> std::expected<std::vector<Tile>, field_made> {
    const auto corners = records(design.corners.first, design.corners.count);
    const auto tiles = records(design.tiles.first, design.tiles.count);
    std::vector<Tile> found;
    std::size_t first = 0UZ;
    std::optional<field_made> fault;
    std::ranges::for_each(std::views::enumerate(tiles), [&](const auto& entry) {
        const auto& [index, tile] = entry;
        const bool held = tile.corners >= 3U && first + tile.corners <= corners.size();
        fault = fault || held ? fault : std::optional{refused(shading_ornament_reason_corners, static_cast<std::size_t>(index)).error()};
        const auto own = corners.subspan(std::min(first, corners.size()), held ? tile.corners : 0U);
        found.push_back({own | std::views::transform([](const shading_ornament_corner& corner) { return Point::of(corner.place); }) | std::ranges::to<std::vector>(), tile.kind, tile.skip});
        first += tile.corners;
    });
    return fault ? std::unexpected{*fault} : std::expected<std::vector<Tile>, field_made>{std::move(found)};
}

auto spread_tiles(const std::vector<Tile>& listed, const shading_ornament_design& design) -> std::vector<Tile> {
    const Lattice repeat = Lattice::of(Point::of(design.along), Point::of(design.up));
    std::vector<Tile> own;
    std::ranges::for_each(listed, [&](const Tile& tile) {
        std::ranges::for_each(moves(design), [&](const Move& move) {
            auto corners = tile.corners | std::views::transform(move) | std::ranges::to<std::vector>();
            const double area =
                std::ranges::fold_left(std::views::indices(corners.size()), 0.0, [&](double sum, std::size_t index) { return sum + corners[index].cross(corners[(index + 1UZ) % corners.size()]); });
            const Tile next{area < 0.0 ? std::views::reverse(corners) | std::ranges::to<std::vector>() : corners, tile.kind, tile.skip};
            const bool known = std::ranges::any_of(own, [&](const Tile& held) { return held.count() == next.count() && repeat.apart(held.middle(), next.middle()).has_value(); });
            own.append_range(std::views::repeat(next, known ? 0 : 1));
        });
    });
    std::vector<Tile> spread;
    std::ranges::for_each(drawing(design) | std::views::filter([](const Place_drawn& place) { return place.choice > 0U; }), [&](const Place_drawn& place) {
        spread.append_range(own | std::views::transform([&](const Tile& tile) {
            return Tile{tile.corners | std::views::transform([&](Point corner) { return corner + place.offset; }) | std::ranges::to<std::vector>(), tile.kind, tile.skip};
        }));
    });
    return spread;
}

// --- [FORMS]

auto side_bands(const std::vector<Tile>& tiles, const Lattice& lattice) -> std::vector<Band> {
    const auto corners = tiles | std::views::transform(&Tile::corners) | std::views::join | std::ranges::to<std::vector>();
    const auto lengths = tiles | std::views::transform([](const Tile& tile) {
        return std::views::indices(tile.count()) | std::views::transform([&](std::size_t index) { return tile.side(index).length(); });
    }) | std::views::join | std::ranges::to<std::vector>();
    const double spread = corners.empty() ? 0.0 : std::ranges::max(corners | std::views::transform([&](Point corner) { return (corner - corners.front()).length(); }));
    const auto steps = lattice.window(2.0 * spread + (lengths.empty() ? 0.0 : std::ranges::max(lengths)));
    std::vector<Curve> found;
    const auto add = [&](const Curve& side) {
        std::vector<double> cuts{0.0, 1.0};
        std::ranges::for_each(corners, [&](Point corner) {
            std::ranges::for_each(steps, [&](Repeat_step step) {
                const Point place = corner + lattice.offset(step);
                const double share = side.share(place);
                const bool within = std::abs(side.way().unit().cross(place - side.from)) < seam && share > seam && share < 1.0 - seam;
                cuts.append_range(std::views::repeat(share, within ? 1 : 0));
            });
        });
        std::ranges::sort(cuts);
        std::ranges::for_each(std::views::pairwise(cuts), [&](const auto& pair) {
            const auto [first, last] = pair;
            const Curve part{side.at(first), side.at(last)};
            const bool known =
                last - first < seam
                || std::ranges::any_of(found, [&](const Curve& held) { return lattice.apart(held.at(0.5), part.at(0.5)).has_value() && std::abs(held.way().unit().cross(part.way().unit())) < seam; });
            found.append_range(std::views::repeat(part, known ? 0 : 1));
        });
    };
    std::ranges::for_each(tiles, [&](const Tile& tile) { std::ranges::for_each(std::views::indices(tile.count()), [&](std::size_t index) { add(tile.side(index)); }); });
    return found | std::views::transform([](const Curve& part) { return Band{.from = {.corner = part.from}, .to = {.corner = part.to}}; }) | std::ranges::to<std::vector>();
}

struct Paired {
    double length;
    std::size_t leaving;
    std::size_t reaching;
    Point tip;
};

auto open_side(const std::vector<Tile>& tiles, const Lattice& lattice) -> std::optional<field_made> {
    const auto met_by = [&](const Curve& side) {
        return std::ranges::any_of(tiles, [&](const Tile& tile) {
            return std::ranges::any_of(std::views::indices(tile.count()), [&](std::size_t index) {
                const Curve other = tile.side(index);
                return lattice.apart(other.at(0.5), side.at(0.5)).has_value() && (other.way() + side.way()).length() < seam;
            });
        });
    };
    const auto sides = std::views::enumerate(tiles)
                       | std::views::transform([](const auto& entry) {
                             const auto& [number, tile] = entry;
                             return std::views::indices(tile.count())
                                    | std::views::transform([number, &tile](std::size_t index) { return std::pair{std::pair{static_cast<std::size_t>(number), index}, tile.side(index)}; });
                         })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    const auto lone = std::ranges::find_if(sides, [&](const auto& side) { return !met_by(side.second); });
    return lone == sides.end() ? std::nullopt : std::optional{refused(shading_ornament_reason_open, lone->first.first, lone->first.second).error()};
}

auto strap_bands(const std::vector<Tile>& tiles, double contact, double split) -> std::expected<std::vector<Band>, field_made> {
    std::vector<Band> bands;
    std::optional<field_made> fault;
    std::ranges::for_each(std::views::enumerate(tiles), [&](const auto& entry) {
        const auto& [number, tile] = entry;
        const std::size_t count = tile.count();
        const auto touched = [&](std::size_t index, double shift) {
            const Curve side = tile.side(index);
            return Side{side.at(0.5 + shift), side.way().unit()};
        };
        const auto paired = [&](std::size_t from, std::size_t to) -> std::optional<Paired> {
            const Side leaving = touched(from, -split);
            const Side reaching = touched(to, split);
            const Point out = leaving.heading.turned(Point::bearing(contact));
            const Point back = -1.0 * reaching.heading.turned(Point::bearing(-contact));
            const Point between = reaching.contact - leaving.contact;
            const double turn = out.cross(back);
            const bool facing = std::abs(turn) < 1e-9 && std::abs(between.cross(out)) < seam && between.dot(out) > 0.0;
            const double first = facing ? 0.5 * between.length() : between.cross(back) / turn;
            const double second = facing ? first : between.cross(out) / turn;
            return facing || (std::abs(turn) >= 1e-9 && first > 0.0 && second > 0.0) ? std::optional{Paired{first + second, from, to, leaving.contact + first * out}} : std::nullopt;
        };
        const auto next = [&] {
            const std::size_t passed = std::min(std::max<std::size_t>(tile.skip, 1UZ), (count - 1UZ) / 2UZ);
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
            std::ranges::stable_sort(every, {}, &Paired::length);
            return std::ranges::fold_left(every, std::vector<Paired>{}, [](std::vector<Paired> held, const Paired& pair) {
                const bool taken = std::ranges::any_of(held, [&](const Paired& other) { return other.leaving == pair.leaving || other.reaching == pair.reaching; });
                held.append_range(std::views::repeat(pair, taken ? 0 : 1));
                return held;
            });
        };
        const auto pairs = tile.convex() ? next() : nearest();
        const auto missed = std::ranges::find_if(std::views::indices(count), [&](std::size_t index) { return !std::ranges::contains(pairs, index, &Paired::leaving); });
        fault = fault || pairs.size() == count ? fault : std::optional{refused(shading_ornament_reason_contact, static_cast<std::size_t>(number), *missed).error()};
        std::ranges::for_each(pairs, [&](const Paired& pair) {
            const Side leaving = touched(pair.leaving, -split);
            const Side reaching = touched(pair.reaching, split);
            const End tip = met(leaving, reaching, contact, pair.tip);
            bands.push_back({.from = {.corner = leaving.contact}, .to = tip, .side = leaving, .leaving = true});
            bands.push_back({.from = tip, .to = {.corner = reaching.contact}, .side = reaching});
        });
    });
    return fault ? std::unexpected{*fault} : std::expected<std::vector<Band>, field_made>{std::move(bands)};
}

auto curve_bands(const std::vector<Band>& listed, const shading_ornament_design& design) -> std::vector<Band> {
    const Lattice repeat = Lattice::of(Point::of(design.along), Point::of(design.up));
    const bool panelled = design.choosing == shading_ornament_choosing_listed;
    std::vector<Band> own;
    std::ranges::for_each(listed, [&](const Band& band) {
        std::ranges::for_each(moves(design), [&](const Move& move) {
            const Curve curve = move(band.curve(0.0));
            const bool known = std::ranges::any_of(own, [&](const Band& held) {
                const Curve other = held.curve(0.0);
                return held.choice == band.choice && repeat.apart(other.at(0.5), curve.at(0.5)).has_value() && std::abs(other.length() - curve.length()) < seam
                       && std::abs(other.heading(0.5).cross(curve.heading(0.5))) < seam;
            });
            own.append_range(std::views::repeat(
                Band{.from = {.corner = curve.from}, .to = {.corner = curve.to}, .bulge = curve.bulge, .widths = band.widths, .stated = band.stated, .choice = band.choice}, known ? 0 : 1));
        });
    });
    std::vector<Band> spread;
    std::ranges::for_each(drawing(design), [&](const Place_drawn& place) {
        const bool any = design.form == shading_ornament_form_drawn || !panelled;
        spread.append_range(own | std::views::filter([&](const Band& band) { return any ? place.choice > 0U : band.choice + 1U == place.choice; }) | std::views::transform([&](const Band& band) {
            Band next = band.moved(place.offset);
            next.choice = panelled ? 0U : band.choice;
            return next;
        }));
    });
    return spread;
}

auto join_bands(const std::vector<Tile>& tiles, const shading_ornament_design& design) -> std::expected<std::vector<Band>, field_made> {
    const auto joins = records(design.joins.first, design.joins.count);
    const auto sides = std::views::enumerate(tiles)
                       | std::views::transform([](const auto& entry) {
                             const auto& [number, tile] = entry;
                             return std::views::indices(tile.count()) | std::views::transform([number, &tile](std::size_t index) { return std::pair{number, tile.side(index).at(0.5)}; });
                         })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    const auto sound = [&](const shading_ornament_join& join) { return join.from < sides.size() && join.to < sides.size() && join.from != join.to && sides[join.from].first == sides[join.to].first; };
    const auto broken = std::ranges::find_if_not(joins, sound);
    const auto drawn = [&] {
        return joins | std::views::transform([&](const shading_ornament_join& join) {
            return Band{.from = {.corner = sides[join.from].second}, .to = {.corner = sides[join.to].second}, .bulge = join.bulge, .stated = join.level, .choice = join.choice};
        }) | std::ranges::to<std::vector>();
    };
    return broken == joins.end() ? std::expected<std::vector<Band>, field_made>{curve_bands(drawn(), design)}
                                 : refused(shading_ornament_reason_join, static_cast<std::size_t>(std::ranges::distance(joins.begin(), broken)));
}

auto arc_bands(const shading_ornament_design& design) -> std::vector<Band> {
    const auto arcs = records(design.arcs.first, design.arcs.count);
    return curve_bands(arcs | std::views::transform([](const shading_ornament_arc& arc) {
        const bool own = arc.widths.x == 0.0F && arc.widths.y == 0.0F;
        return Band{
            .from = {.corner = Point::of(arc.from)}, .to = {.corner = Point::of(arc.to)}, .bulge = arc.bulge, .widths = own ? std::array{1.0, 1.0} : std::array<double, 2>{arc.widths.x, arc.widths.y}
        };
    }) | std::ranges::to<std::vector>(),
        design);
}

// --- [NET]

auto parted(const std::vector<Band>& bands, const Lattice& lattice, double contact, bool varied) -> std::vector<Band> {
    struct Cut {
        double share;
        End end;
    };

    const auto homed =
        bands | std::views::transform([&](const Band& band) { return varied ? band : band.moved(-1.0 * lattice.offset(lattice.home(band.curve(contact).at(0.5)))); }) | std::ranges::to<std::vector>();
    const auto curves = homed | std::views::transform([&](const Band& band) { return band.curve(contact); }) | std::ranges::to<std::vector>();
    const double longest = std::ranges::fold_left(curves, 0.0, [](double most, const Curve& curve) { return std::max(most, curve.length()); });
    const auto steps = varied ? std::vector{Repeat_step{}} : lattice.window(longest);
    std::vector<Band> parts;
    std::ranges::for_each(std::views::indices(homed.size()), [&](std::size_t index) {
        const Band& band = homed[index];
        const Curve& curve = curves[index];
        std::vector<Cut> cuts;
        const auto against = [&](std::size_t other, Repeat_step step) {
            const Point offset = lattice.offset(step);
            const Curve beside{curves[other].from + offset, curves[other].to + offset, curves[other].bulge};
            const bool apart = (beside.at(0.5) - curve.at(0.5)).length() > 0.5 * (beside.length() + curve.length()) + seam || (varied && homed[other].choice != band.choice)
                               || (other == index && step.along == 0 && step.up == 0);
            const auto sliding = [&](Point place) {
                const auto own = band.side;
                const auto their = homed[other].side.transform([&](const Side& side) { return Side{side.contact + offset, side.heading}; });
                return !own || !their || band.leaving == homed[other].leaving ? End{.corner = place} : met(band.leaving ? *own : *their, band.leaving ? *their : *own, contact, place);
            };
            std::ranges::for_each(apart ? std::vector<Crossed>{} : crossings(curve, beside), [&](const Crossed& crossed) {
                const bool within = crossed.first > seam && crossed.first < 1.0 - seam && crossed.second > -seam && crossed.second < 1.0 + seam;
                cuts.append_range(std::views::repeat(Cut{crossed.first, sliding(crossed.place)}, within ? 1 : 0));
            });
        };
        std::ranges::for_each(std::views::indices(homed.size()), [&](std::size_t other) { std::ranges::for_each(steps, [&](Repeat_step step) { against(other, step); }); });
        cuts.push_back({0.0, band.from});
        cuts.push_back({1.0, band.to});
        std::ranges::stable_sort(cuts, {}, &Cut::share);
        const auto repeated = std::ranges::unique(cuts, [](const Cut& first, const Cut& second) { return second.share - first.share < seam; });
        cuts.erase(repeated.begin(), repeated.end());
        cuts.back().end = band.to;
        std::ranges::for_each(std::views::pairwise(cuts), [&](const auto& pair) {
            const auto& [first, last] = pair;
            Band part = band;
            part.from = first.end;
            part.to = last.end;
            part.bulge = std::tan(std::atan(band.bulge) * (last.share - first.share));
            part.widths = {std::lerp(band.widths[0], band.widths[1], first.share), std::lerp(band.widths[0], band.widths[1], last.share)};
            part.leaving = band.leaving && first.share == 0.0;
            parts.push_back(part);
        });
    });
    return parts;
}

auto joined(std::vector<Band> bands, const Lattice& lattice, double contact, bool varied) -> Net {
    constexpr double whole_turn = 0x1p24;
    Net net{.lattice = lattice, .contact = contact, .bands = std::move(bands)};
    net.node_of.resize(2UZ * net.bands.size());
    net.mates.resize(2UZ * net.bands.size(), unmated);
    std::ranges::for_each(std::views::indices(2UZ * net.bands.size()), [&](std::size_t tip) {
        const Band& band = net.band(tip);
        const Curve curve = band.curve(contact);
        const Point place = tip % 2UZ == 0UZ ? curve.from : curve.to;
        const auto same = [&](const Node& node) { return varied ? node.choice == band.choice && (node.place - place).length() < seam : lattice.apart(node.place, place).has_value(); };
        const auto known = std::ranges::find_if(net.nodes, same);
        const auto index = static_cast<std::size_t>(std::ranges::distance(net.nodes.begin(), known));
        net.nodes.append_range(std::views::repeat(Node{place, band.choice, {}}, known == net.nodes.end() ? 1 : 0));
        const Point away = net.away(tip);
        const double turn = std::atan2(away.y, away.x) / (2.0 * std::numbers::pi);
        const double bend = curve.bulge == 0.0 ? 0.0 : std::copysign(1.0 / curve.radius(), tip % 2UZ == 0UZ ? curve.bulge : -curve.bulge);
        net.nodes[index].ends.push_back({static_cast<std::uint32_t>(std::llround((turn - std::floor(turn)) * whole_turn)) & 0xFFFFFFU, bend, tip});
        net.node_of[tip] = index;
    });
    std::ranges::for_each(net.nodes, [&](Node& node) {
        struct Through {
            double lean;
            double change;
            std::size_t first;
            std::size_t second;
        };

        std::ranges::sort(node.ends, [](const Meeting& a, const Meeting& b) { return a.turn != b.turn ? a.turn < b.turn : a.bend < b.bend; });
        const std::size_t count = node.ends.size();
        auto ways = std::views::indices(count * count) | std::views::filter([&](std::size_t index) { return index / count < index % count; }) | std::views::transform([&](std::size_t index) {
            const Meeting& a = node.ends[index / count];
            const Meeting& b = node.ends[index % count];
            return Through{count == 2UZ ? -1.0 : std::round(net.away(a.tip).dot(net.away(b.tip)) * 1e6) * 1e-6, std::abs(a.bend + b.bend), a.tip, b.tip};
        }) | std::ranges::to<std::vector>();
        std::ranges::sort(ways, [](const Through& a, const Through& b) { return a.lean != b.lean ? a.lean < b.lean : a.change < b.change; });
        std::ranges::for_each(ways, [&](const Through& way) {
            const bool free = net.mates[way.first] == unmated && net.mates[way.second] == unmated && way.lean < -0.9;
            net.mates[way.first] = free ? way.second : net.mates[way.first];
            net.mates[way.second] = free ? way.first : net.mates[way.second];
        });
        std::ranges::for_each(node.ends, [&](const Meeting& meeting) {
            const std::size_t mate = net.mates[meeting.tip];
            End& end = net.end(meeting.tip);
            const Point halving = mate == unmated ? Point{} : net.away(meeting.tip) + net.away(mate);
            const bool mitered = halving.length() > 1e-3;
            end.inward = mitered && !end.slides() ? halving.unit() : end.inward;
            end.joint = mitered ? shading_ornament_joint_mitered : mate != unmated || (varied && count == 1UZ) ? shading_ornament_joint_straight : shading_ornament_joint_round;
        });
    });
    return net;
}

auto stranded(Net net) -> Net {
    std::vector<bool> passed(net.bands.size());
    std::uint32_t strands = 0U;
    std::ranges::for_each(std::views::indices(net.bands.size()), [&](std::size_t first) {
        struct Walk {
            std::size_t tip;
            std::size_t steps;
        };

        const auto back = [&](const Walk& walk) -> std::optional<Walk> {
            const std::size_t mate = net.mates[walk.tip];
            return mate == unmated || mate / 2UZ == first || walk.steps > net.bands.size() ? std::nullopt : std::optional{Walk{mate ^ 1UZ, walk.steps + 1UZ}};
        };
        const auto forward = [&](const Walk& walk) -> std::optional<Walk> {
            Band& band = net.bands[walk.tip / 2UZ];
            const auto count = static_cast<double>(walk.steps);
            band.strand = strands;
            band.along = walk.tip % 2UZ == 0UZ ? std::array{count, count + 1.0} : std::array{count + 1.0, count};
            passed[walk.tip / 2UZ] = true;
            const std::size_t mate = net.mates[walk.tip ^ 1UZ];
            return mate == unmated || passed[mate / 2UZ] ? std::nullopt : std::optional{Walk{mate, walk.steps + 1UZ}};
        };
        const bool fresh = !passed[first];
        const auto numbered = [&](std::size_t tip) {
            const Walk start = settled(Walk{tip, 0UZ}, back);
            settled(Walk{net.mates[start.tip] == unmated ? start.tip : tip, 0UZ}, forward);
        };
        std::ranges::for_each(std::views::repeat(2UZ * first, fresh ? 1 : 0), numbered);
        strands += fresh ? 1U : 0U;
    });
    return net;
}

auto leveled(Net net) -> Net {
    std::vector<double> levels(2UZ * net.bands.size());
    const auto crossing = net.nodes | std::views::transform([&](const Node& node) { return net.crosses(node); }) | std::ranges::to<std::vector<bool>>();
    const auto next = [&](std::size_t tip) -> std::optional<std::size_t> {
        const std::size_t reached = settled(tip ^ 1UZ, [&](std::size_t far) -> std::optional<std::size_t> {
            const std::size_t mate = net.mates[far];
            return crossing[net.node_of[far]] || mate == unmated || mate == tip ? std::nullopt : std::optional{mate ^ 1UZ};
        });
        return crossing[net.node_of[reached]] ? std::optional{reached} : std::nullopt;
    };
    const auto raised = [&](std::size_t start, double level) {
        std::vector<std::pair<std::size_t, double>> waiting{{start, level}};
        const auto visited = [&](std::size_t place) {
            const auto [tip, wanted] = waiting[place];
            const bool known = levels[tip] != 0.0;
            const auto& ends = net.nodes[net.node_of[tip]].ends;
            net.clashes += known && levels[tip] != wanted ? 1UZ : 0UZ;
            std::ranges::for_each(ends | std::views::take(known ? 0 : 4), [&](const Meeting& meeting) {
                const double own = meeting.tip == tip || meeting.tip == net.mates[tip] ? wanted : -wanted;
                levels[meeting.tip] = own;
                waiting.append_range(next(meeting.tip).transform([&](std::size_t far) { return std::pair{far, -own}; }));
            });
            return place + 1UZ;
        };
        settled(0UZ, [&](std::size_t place) { return place == waiting.size() ? std::nullopt : std::optional{visited(place)}; });
    };
    std::ranges::for_each(net.nodes | std::views::filter([&](const Node& node) { return net.crosses(node); }), [&](const Node& node) {
        const bool stated = std::ranges::any_of(node.ends, [&](const Meeting& meeting) { return net.band(meeting.tip).stated != 0.0; });
        std::ranges::for_each(node.ends | std::views::take(stated ? 4 : 0), [&](const Meeting& meeting) { levels[meeting.tip] = net.band(meeting.tip).stated; });
        const auto lead = std::ranges::find_if(node.ends, [&](const Meeting& meeting) { return meeting.tip % 2UZ == 0UZ && net.band(meeting.tip).leaving; });
        const std::size_t first = lead == node.ends.end() ? node.ends.front().tip : lead->tip;
        std::ranges::for_each(std::views::repeat(first, stated || levels[first] != 0.0 ? 0 : 1), [&](std::size_t tip) { raised(tip, 1.0); });
    });
    std::ranges::for_each(std::views::enumerate(levels), [&](const auto& entry) { net.end(static_cast<std::size_t>(std::get<0>(entry))).level = std::get<1>(entry); });
    return net;
}

auto freed(Net net) -> Net {
    constexpr double endless = std::numeric_limits<double>::infinity();
    const auto lengths = net.bands | std::views::transform([&](const Band& band) { return band.curve(net.contact).length(); }) | std::ranges::to<std::vector>();
    const auto start = std::views::indices(2UZ * net.bands.size())
                       | std::views::transform([&](std::size_t tip) { return net.nodes[net.node_of[tip]].ends.size() > 2UZ ? 0.0 : endless; })
                       | std::ranges::to<std::vector<double>>();
    const auto shortened = [&](const std::vector<double>& held) -> std::optional<std::vector<double>> {
        const auto over = [&](std::size_t tip) { return std::min(held[tip], held[tip ^ 1UZ] + lengths[tip / 2UZ]); };
        const auto shared = [&](std::size_t tip) { return net.mates[tip] == unmated ? over(tip) : std::min(over(tip), over(net.mates[tip])); };
        auto next = std::views::indices(held.size()) | std::views::transform(shared) | std::ranges::to<std::vector<double>>();
        return next == held ? std::nullopt : std::optional{std::move(next)};
    };
    const auto ways = settled(start, shortened);
    const double longest = std::ranges::fold_left(ways | std::views::filter([](double way) { return std::isfinite(way); }), 0.0, std::ranges::max);
    const auto share = [&](std::size_t tip) { return std::isfinite(ways[tip]) ? (longest > 0.0 ? ways[tip] / longest : 0.0) : 1.0; };
    std::ranges::for_each(std::views::enumerate(net.bands), [&](const auto& entry) {
        auto&& [index, band] = entry;
        band.freedom = {share(2UZ * static_cast<std::size_t>(index)), share(2UZ * static_cast<std::size_t>(index) + 1UZ)};
    });
    return net;
}

// --- [PIECES]

struct Edge_walked {
    std::size_t tip;
    Point shift;
};

struct Walked {
    std::vector<Edge_walked> edges;
    Piece piece;
    bool closed;
};

auto walks(const Net& net) -> std::vector<Walked> {
    std::vector<bool> passed(2UZ * net.bands.size());
    std::vector<Walked> found;
    const auto next = [&](std::size_t tip) {
        const auto& ends = net.nodes[net.node_of[tip ^ 1UZ]].ends;
        const auto here = static_cast<std::size_t>(std::ranges::distance(ends.begin(), std::ranges::find(ends, tip ^ 1UZ, &Meeting::tip)));
        return ends[(here + ends.size() - 1UZ) % ends.size()].tip;
    };
    std::ranges::for_each(std::views::indices(passed.size()), [&](std::size_t first) {
        struct Step {
            std::size_t tip;
            Point place;
        };

        std::vector<Edge_walked> edges;
        Piece piece{};
        const auto edge_of = [&](std::size_t tip) {
            const Curve curve = net.band(tip).curve(net.contact);
            return tip % 2UZ == 0UZ ? curve : Curve{curve.to, curve.from, -curve.bulge};
        };
        const auto advanced = [&](const Step& step) {
            const Curve edge = edge_of(step.tip);
            const Point reached = step.place + edge.way();
            passed[step.tip] = true;
            edges.push_back({step.tip, step.place - edge.from});
            piece.corners.push_back(step.place);
            piece.bulges.push_back(edge.bulge);
            piece.area += 0.5 * step.place.cross(reached) + edge.swept();
            return Step{next(step.tip), reached};
        };
        const auto walked = [&](std::size_t tip) {
            const Point start = edge_of(tip).from;
            const Step last = settled(Step{tip, start}, [&](const Step& step) { return passed[step.tip] ? std::nullopt : std::optional{advanced(step)}; });
            const bool closed = (last.place - start).length() < seam * static_cast<double>(edges.size() + 1UZ);
            const double plain =
                std::ranges::fold_left(std::views::indices(piece.corners.size()), 0.0, [&](double sum, std::size_t index) { return sum + 0.5 * piece.side(index).from.cross(piece.side(index).to); });
            const Point weighed = std::ranges::fold_left(std::views::indices(piece.corners.size()), Point{}, [&](Point sum, std::size_t index) {
                const Curve side = piece.side(index);
                return sum + side.from.cross(side.to) / 6.0 * (side.from + side.to);
            });
            piece.middle = std::abs(plain) > seam ? 1.0 / plain * weighed : piece.corners.front();
            found.push_back({std::move(edges), std::move(piece), closed});
        };
        std::ranges::for_each(std::views::repeat(first, passed[first] ? 0 : 1), walked);
    });
    return found;
}

auto pieced(Net net, const std::vector<Tile>& tiles) -> Net {
    constexpr double least = 1e-9;
    const auto found = walks(net);
    const auto encloses = [](const Walked& walk) { return walk.closed && walk.piece.area > least; };
    const auto owned = [&](const Walked& walk, std::uint32_t number, Point own) {
        std::ranges::for_each(walk.edges, [&](const Edge_walked& edge) {
            const Repeat_step step = net.lattice.apart(own - edge.shift, {}).value_or(Repeat_step{});
            net.bands[edge.tip / 2UZ].owners[edge.tip % 2UZ] = {number, step};
        });
    };
    std::ranges::for_each(found | std::views::filter(encloses), [&](const Walked& walk) {
        const Point home = -1.0 * net.lattice.offset(net.lattice.home(walk.piece.middle));
        Piece piece = walk.piece;
        piece.corners = walk.piece.corners | std::views::transform([&](Point corner) { return corner + home; }) | std::ranges::to<std::vector>();
        piece.middle = walk.piece.middle + home;
        owned(walk, static_cast<std::uint32_t>(net.pieces.size()), -1.0 * home);
        net.pieces.push_back(std::move(piece));
    });
    const std::size_t closed = net.pieces.size();
    const double ground = std::abs(net.lattice.area()) - std::ranges::fold_left(net.pieces | std::views::transform(&Piece::area), 0.0, std::plus{});
    const double widest = std::ranges::fold_left(net.pieces, 0.0, [](double most, const Piece& piece) {
        return std::max(most, std::ranges::max(piece.corners | std::views::transform([&](Point corner) { return (corner - piece.middle).length(); })));
    });
    const auto steps = net.lattice.window(2.0 * widest + net.lattice.along.length() + net.lattice.up.length());
    std::ranges::for_each(found | std::views::filter([&](const Walked& walk) { return !encloses(walk); }), [&](const Walked& walk) {
        struct Around {
            double area;
            std::size_t piece;
            Repeat_step step;
        };

        const std::size_t tip = walk.edges.front().tip;
        const Curve edge = net.band(tip).curve(net.contact);
        const Point inside = edge.at(0.5) + (tip % 2UZ == 0UZ ? 10.0 : -10.0) * seam * edge.heading(0.5).beside();
        std::optional<Around> around;
        std::ranges::for_each(std::views::indices(closed), [&](std::size_t index) {
            std::ranges::for_each(steps, [&](Repeat_step step) {
                const bool nearer = (!around || net.pieces[index].area < around->area) && net.pieces[index].holds(inside - net.lattice.offset(step));
                around = nearer ? std::optional{Around{net.pieces[index].area, index, step}} : around;
            });
        });
        const bool running = !around && net.lattice.repeats();
        net.pieces.append_range(std::views::repeat(Piece{.area = -std::max(ground, least)}, running && net.pieces.size() == closed ? 1 : 0));
        const Owner owner = around ? Owner{static_cast<std::uint32_t>(around->piece), around->step} : running ? Owner{static_cast<std::uint32_t>(closed), {}} : Owner{};
        const Point first = walk.edges.front().shift;
        std::ranges::for_each(walk.edges, [&](const Edge_walked& own) {
            const Repeat_step apart = around ? net.lattice.apart(first, own.shift).value_or(Repeat_step{}) : Repeat_step{};
            net.bands[own.tip / 2UZ].owners[own.tip % 2UZ] = {owner.piece, owner.step + apart};
        });
    });

    struct Shape {
        double area;
        std::size_t corners;
    };

    auto shapes = net.pieces | std::views::transform([](const Piece& piece) { return Shape{piece.area, piece.corners.size()}; }) | std::ranges::to<std::vector>();
    const auto alike = [](const Shape& a, const Shape& b) { return a.corners == b.corners && std::abs(a.area - b.area) < 1e-4; };
    std::ranges::stable_sort(shapes, [&](const Shape& a, const Shape& b) { return !alike(a, b) && (std::abs(a.area - b.area) < 1e-4 ? a.corners > b.corners : a.area > b.area); });
    const auto repeated = std::ranges::unique(shapes, alike);
    shapes.erase(repeated.begin(), repeated.end());
    std::ranges::for_each(net.pieces, [&](Piece& piece) {
        const auto tile = std::ranges::find_if(tiles, [&](const Tile& held) {
            const Piece outline{.corners = held.corners, .bulges = std::vector<double>(held.count()), .area = 0.0, .middle = {}};
            return piece.area > 0.0 && std::ranges::any_of(steps, [&](Repeat_step step) { return outline.holds(piece.middle + net.lattice.offset(step)); });
        });
        const auto shape = std::ranges::find_if(shapes, [&](const Shape& held) { return alike(held, {piece.area, piece.corners.size()}); });
        piece.kind = tile != tiles.end() ? tile->kind : static_cast<std::uint32_t>(std::ranges::distance(shapes.begin(), shape));
    });
    return net;
}

// --- [ROWS]

auto woven(const std::vector<Band>& bands, const Lattice& lattice, double contact, bool varied) -> Net {
    struct Widened {
        Point first;
        Point second;
        std::vector<Point> copies;
    };

    const Point a = lattice.along;
    const Point b = lattice.up;
    const std::vector<Widened> plane{{a, b, {{}}}, {a + b, b - a, {{}, a}}, {2.0 * a, b, {{}, a}}, {a, 2.0 * b, {{}, b}}, {2.0 * a, 2.0 * b, {{}, a, b, a + b}}};
    const std::vector<Widened> run{{a, {}, {{}}}, {2.0 * a, {}, {{}, a}}};
    const std::vector<Widened> once{{lattice.open[0] ? Point{} : a, lattice.open[1] ? Point{} : b, {{}}}};
    const auto made = [&](const Widened& widened) {
        const Lattice wide = Lattice::of(widened.first, widened.second);
        const auto copied = widened.copies
                            | std::views::transform([&](Point offset) { return bands | std::views::transform([=](const Band& band) { return band.moved(offset); }); })
                            | std::views::join
                            | std::ranges::to<std::vector>();
        return leveled(stranded(joined(parted(copied, wide, contact, varied), wide, contact, varied)));
    };
    const auto& tried = varied ? once : lattice.repeats() ? plane : lattice.open[1] && !lattice.open[0] ? run : once;

    struct Attempt {
        std::size_t index;
        Net net;
    };

    const auto last = settled(Attempt{0UZ, made(tried.front())}, [&](const Attempt& attempt) {
        const std::size_t next = attempt.index + 1UZ;
        return attempt.net.clashes == 0UZ || next == tried.size() ? std::nullopt : std::optional{Attempt{next, made(tried[next])}};
    });
    return last.net.clashes == 0UZ ? last.net : made(tried.front());
}

struct Entry {
    std::uint32_t band;
    Repeat_step step;
};

struct Buckets {
    std::array<double, 2> low;
    std::array<double, 2> span;
    std::uint32_t side;
    std::vector<shading_ornament_bucket> buckets;
    std::vector<std::uint32_t> entries;
};

auto pointed(const Net& net) -> double {
    constexpr double sharpest = 8.0;
    return std::ranges::fold_left(std::views::indices(net.node_of.size()), 1.0, [&](double most, std::size_t tip) {
        const End& end = net.band(tip).end(tip % 2UZ != 0UZ);
        const double across = std::abs(net.away(tip).cross(end.inward));
        return end.joint == shading_ornament_joint_mitered ? std::max(most, std::min(1.0 / std::max(across, 1.0 / sharpest), sharpest)) : most;
    });
}

auto bucketed(const Net& net, double reach, double give) -> Buckets {
    constexpr std::uint32_t parts = 3U;
    const Lattice& lattice = net.lattice;
    const auto samples = give > 0.0 ? std::vector{-give, -0.5 * give, 0.0, 0.5 * give, give} : std::vector{0.0};
    const auto curves = net.bands | std::views::transform([&](const Band& band) {
        return samples | std::views::transform([&](double shift) { return band.curve(net.contact + shift); }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>();
    const auto slack = curves | std::views::transform([](const std::vector<Curve>& held) {
        return std::ranges::fold_left(std::views::pairwise(held), 0.0, [](double most, const auto& pair) {
            const auto& [a, b] = pair;
            return std::max({most, 0.5 * (a.from - b.from).length(), 0.5 * (a.to - b.to).length()});
        });
    }) | std::ranges::to<std::vector>();
    const auto shared = curves
                        | std::views::join
                        | std::views::transform([&](const Curve& curve) { return std::array{lattice.shares(curve.from), lattice.shares(curve.at(0.5)), lattice.shares(curve.to)}; })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto bounds = [&](std::size_t axis) {
        const auto places = shared | std::views::transform([axis](const std::array<double, 2>& share) { return share[axis]; });
        const auto [least, most] = std::ranges::minmax(places);
        const double margin = reach / lattice.height(axis);
        return lattice.open[axis] ? std::array{least - margin, most - least + 2.0 * margin} : std::array{0.0, 1.0};
    };
    const std::array along = bounds(0UZ);
    const std::array up = bounds(1UZ);
    const auto side = static_cast<std::uint32_t>(std::clamp(std::ceil(std::sqrt(2.0 * static_cast<double>(net.bands.size()))), 1.0, 256.0));
    const double longest = std::ranges::fold_left(curves | std::views::join, 0.0, [](double most, const Curve& curve) { return std::max(most, curve.length()); });
    const auto steps = lattice.window(longest + reach + lattice.along.length() + lattice.up.length());
    const auto place = [&](double column, double row) { return (along[0] + along[1] * column / side) * lattice.along + (up[0] + up[1] * row / side) * lattice.up; };
    const double radius = std::max((place(1.0, 1.0) - place(0.0, 0.0)).length(), (place(1.0, 0.0) - place(0.0, 1.0)).length()) / (2.0 * parts);
    Buckets made{.low = {along[0], up[0]}, .span = {along[1], up[1]}, .side = side, .buckets = {}, .entries = {}};
    std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t bucket) {
        const auto spots = std::views::indices(parts * parts)
                           | std::views::transform([&](std::uint32_t part) { return place(bucket % side + (part % parts + 0.5) / parts, bucket / side + (part / parts + 0.5) / parts); })
                           | std::ranges::to<std::vector>();
        const Point middle = place(bucket % side + 0.5, bucket / side + 0.5);
        const double across = parts * radius;

        struct Near {
            Entry entry;
            std::array<double, parts * parts> least;
        };

        std::array<double, parts * parts> closest{};
        closest.fill(std::numeric_limits<double>::infinity());
        std::vector<Near> held;
        const auto nearest_middle = std::ranges::fold_left(std::views::indices(curves.size() * steps.size()), std::numeric_limits<double>::infinity(), [&](double least, std::size_t index) {
            const Curve& curve = curves[index / steps.size()][samples.size() / 2UZ];
            return std::min(least, (curve.at(0.5) + lattice.offset(steps[index % steps.size()]) - middle).length() + 0.5 * curve.length());
        });
        std::ranges::for_each(std::views::indices(curves.size() * steps.size()), [&](std::size_t index) {
            const std::size_t band = index / steps.size();
            const Repeat_step step = steps[index % steps.size()];
            const Point offset = lattice.offset(step);
            const Curve& own = curves[band][samples.size() / 2UZ];
            const bool far = (own.at(0.5) + offset - middle).length() - 0.5 * own.length() - 4.0 * slack[band] > std::max(reach, nearest_middle + 4.0 * slack[band]) + 2.0 * across;
            const auto kept = [&](Point shift) {
                Near next{.entry = {static_cast<std::uint32_t>(band), step}, .least = {}};
                std::ranges::for_each(std::views::indices(spots.size()), [&](std::size_t spot) {
                    const auto [least, most] = std::ranges::minmax(curves[band] | std::views::transform([&](const Curve& curve) { return curve.distance(spots[spot] - shift); }));
                    next.least[spot] = least - slack[band];
                    closest[spot] = std::min(closest[spot], most + slack[band]);
                });
                held.push_back(next);
            };
            std::ranges::for_each(std::views::repeat(offset, far ? 0 : 1), kept);
        });
        const auto first = static_cast<std::uint32_t>(made.entries.size());
        made.entries.append_range(held | std::views::filter([&](const Near& near) {
            return std::ranges::any_of(std::views::indices(spots.size()), [&](std::size_t spot) { return near.least[spot] - radius <= std::max(reach, closest[spot] + radius); });
        }) | std::views::transform([](const Near& near) { return near.entry.step.packed(near.entry.band); }));
        made.buckets.push_back({first, static_cast<std::uint32_t>(made.entries.size()) - first});
    });
    return made;
}

struct Made {
    Net net;
    std::uint32_t choices;
};

auto made_net(const shading_ornament_design& design, const shading_ornament_strap& strap) -> std::expected<Made, field_made> {
    const Point along = Point::of(design.along);
    const Point up = Point::of(design.up);
    const std::uint32_t listed = design.choices.count;
    const bool aligned = along.length() > 0.0 && up.length() > 0.0 && std::abs(along.unit().cross(up.unit())) < seam;
    const auto joins = records(design.joins.first, design.joins.count);
    const std::uint32_t choices = std::ranges::fold_left(joins, 1U, [](std::uint32_t most, const shading_ornament_join& join) { return std::max(most, join.choice + 1U); });
    const bool varied = design.form == shading_ornament_form_joins && design.choosing != shading_ornament_choosing_listed && choices > 1U;
    const auto entries = records(design.choices.first, listed);
    const auto unknown = std::ranges::find_if(entries, [&](const shading_ornament_choice& entry) { return entry.choice > choices; });
    const double contact = strap.contact;
    const auto formed = [&](const std::vector<Tile>& tiles) -> std::expected<Made, field_made> {
        const Lattice lattice = lattice_of(design);
        const auto spread = spread_tiles(tiles, design);
        const auto bands = [&]() -> std::expected<std::vector<Band>, field_made> {
            switch (design.form) {
            case shading_ornament_form_sides:
                return side_bands(spread, lattice);
            case shading_ornament_form_contact: {
                const auto open = lattice.repeats() && listed == 0U ? open_side(spread, lattice) : std::nullopt;
                return open ? std::unexpected{*open} : strap_bands(spread, contact, design.split);
            }
            case shading_ornament_form_joins:
                return join_bands(tiles, design);
            case shading_ornament_form_drawn:
                return arc_bands(design);
            }
            __builtin_verbose_trap("ornament", "a design takes a form no case names");
        };
        return bands().and_then([&](const std::vector<Band>& held) -> std::expected<Made, field_made> {
            const bool sides = design.form == shading_ornament_form_sides;
            const auto finished = [&] {
                const Net net = freed(woven(held, lattice, contact, varied));
                return varied ? net : pieced(net, sides ? spread : std::vector<Tile>{});
            };
            const auto fitted = [&](Net net) -> std::expected<Made, field_made> {
                return net.bands.size() < shading_ornament_most_bands && net.pieces.size() < shading_ornament_no_piece ? std::expected<Made, field_made>{Made{std::move(net), varied ? choices : 1U}}
                                                                                                                       : refused(shading_ornament_reason_size);
            };
            return held.empty() ? refused(shading_ornament_reason_empty) : fitted(finished());
        });
    };
    return aligned                                                                  ? refused(shading_ornament_reason_steps)
           : listed > 0U && (design.columns == 0U || listed % design.columns != 0U) ? refused(shading_ornament_reason_choice, listed)
           : unknown != entries.end()                                               ? refused(shading_ornament_reason_choice, static_cast<std::size_t>(std::ranges::distance(entries.begin(), unknown)))
                                                                                    : listed_tiles(design).and_then(formed);
}

auto packed(const Band& band) -> shading_ornament_band {
    const auto pair = [](const std::array<double, 2>& held) { return packed_float2{static_cast<float>(held[0]), static_cast<float>(held[1])}; };
    return {
        .from = band.from.packed(),
        .to = band.to.packed(),
        .bulge = static_cast<float>(band.bulge),
        .widths = pair(band.widths),
        .freedom = pair(band.freedom),
        .along = pair(band.along),
        .strand = band.strand,
        .left = band.owners[0].step.packed(band.owners[0].piece),
        .right = band.owners[1].step.packed(band.owners[1].piece),
        .joints = band.from.joint | band.to.joint << 8U | band.choice << 16U
    };
}

template <typename Row>
auto store(std::span<std::byte> bytes, std::size_t offset, const std::vector<Row>& rows) -> void {
    std::ranges::copy(std::as_bytes(std::span{rows}), bytes.subspan(offset).begin());
}

auto written(const Made& made, const shading_ornament_design& design, const shading_ornament_strap& strap, void* _Nullable block) -> field_made {
    const Net& net = made.net;
    const auto lengths = net.bands | std::views::transform([&](const Band& band) { return band.curve(net.contact).length(); }) | std::ranges::to<std::vector>();
    const double total = std::ranges::fold_left(lengths, 0.0, std::plus{}) / made.choices;
    const auto eased = [](double share) { return share * share * (3.0 - 2.0 * share); };
    const double freed_length = std::ranges::fold_left(std::views::zip(net.bands, lengths), 0.0, [&](double sum, const auto& pair) {
        const auto& [band, length] = pair;
        return sum + length * 0.5 * (eased(band.freedom[0]) + eased(band.freedom[1]));
    }) / made.choices;
    const double shared = std::ranges::fold_left(net.nodes | std::views::filter([&](const Node& node) { return net.crosses(node); }), 0.0, [&](double sum, const Node& node) {
        return sum + 1.0 / std::max(std::abs(net.away(node.ends[0].tip).cross(net.away(node.ends[1].tip))), 0.1);
    }) / made.choices;
    const double widest = std::ranges::fold_left(net.bands, 1.0, [](double most, const Band& band) { return std::max({most, band.widths[0], band.widths[1]}); });
    const auto placed = [&](double area) {
        const double half_width = 0.5 * strap.width * widest * (1.0 + strap.swell) + design.give.y;
        const double finest = 0.25 * area / std::max(total, seam);
        return bucketed(net, half_width * pointed(net) + strap.gap + strap.inner + 4.0 * strap.wander + finest, design.give.x);
    };
    const Buckets rough = placed(std::abs(net.lattice.area()));
    const double area = std::abs(net.lattice.area()) * rough.span[0] * rough.span[1];
    const auto bands = net.bands | std::views::transform(packed) | std::ranges::to<std::vector>();
    const auto pieces = net.pieces
                        | std::views::transform([](const Piece& piece) { return shading_ornament_piece{.middle = piece.middle.packed(), .area = static_cast<float>(piece.area), .kind = piece.kind}; })
                        | std::ranges::to<std::vector>();
    const std::size_t entries_at = sizeof(shading_ornament_rows) + rough.buckets.size() * sizeof(shading_ornament_bucket);
    const std::size_t bands_at = entries_at + rough.entries.size() * sizeof(std::uint32_t);
    const std::size_t pieces_at = bands_at + bands.size() * sizeof(shading_ornament_band);
    const std::size_t length = pieces_at + pieces.size() * sizeof(shading_ornament_piece);
    const shading_ornament_rows rows{
        .along = net.lattice.along.packed(),
        .up = net.lattice.up.packed(),
        .low = {static_cast<float>(rough.low[0]), static_cast<float>(rough.low[1])},
        .span = {static_cast<float>(rough.span[0]), static_cast<float>(rough.span[1])},
        .open = (net.lattice.open[0] ? 1U : 0U) | (net.lattice.open[1] ? 2U : 0U),
        .side = rough.side,
        .band_count = static_cast<std::uint32_t>(bands.size()),
        .piece_count = static_cast<std::uint32_t>(pieces.size()),
        .buckets = sizeof(shading_ornament_rows),
        .entries = static_cast<std::uint32_t>(entries_at),
        .bands = static_cast<std::uint32_t>(bands_at),
        .pieces = static_cast<std::uint32_t>(pieces_at),
        .choices = made.choices,
        .second = made.choices > 1U ? design.second : 0U,
        .choosing = design.choosing,
        .length = static_cast<float>(total / area),
        .freed = static_cast<float>(freed_length / area),
        .crossings = static_cast<float>(shared / area),
        .reserved = {}
    };
    const auto room = records(static_cast<std::byte*>(block), length);
    const auto stored = [&](std::span<std::byte> bytes) {
        store(bytes, 0UZ, std::vector{rows});
        store(bytes, sizeof(shading_ornament_rows), rough.buckets);
        store(bytes, entries_at, rough.entries);
        store(bytes, bands_at, bands);
        store(bytes, pieces_at, pieces);
    };
    std::ranges::for_each(std::views::repeat(room, room.empty() ? 0 : 1), stored);
    return {.bytes = length, .reason = 0U, .entry = 0U, .part = 0U, .reserved = 0U};
}

auto outlined(const Net& net, shading_ornament_cell& cell) -> field_made {
    const auto listed = net.pieces | std::views::filter([](const Piece& piece) { return piece.area > 0.0; }) | std::ranges::to<std::vector>();
    const auto kept = [](const Piece& piece) {
        const std::size_t count = piece.corners.size();
        return std::views::indices(count) | std::views::filter([&piece, count](std::size_t index) {
            const Curve before = piece.side((index + count - 1UZ) % count);
            const Curve after = piece.side(index);
            return before.bulge != 0.0 || after.bulge != 0.0 || std::abs(before.way().unit().cross(after.way().unit())) > 1e-4;
        }) | std::views::transform([&piece](std::size_t index) {
            const packed_float2 place = piece.corners[index].packed();
            return shading_ornament_cell_corner{.reach = {place.x, 0.0F, place.y, 0.0F}, .bulge = static_cast<float>(piece.bulges[index])};
        }) | std::ranges::to<std::vector>();
    };
    const auto outlines = listed | std::views::transform(kept) | std::ranges::to<std::vector>();
    const auto corners = outlines | std::views::join | std::ranges::to<std::vector>();
    const auto parts =
        std::views::zip_transform(
            [](const Piece& piece, const std::vector<shading_ornament_cell_corner>& outline) { return shading_ornament_cell_part{static_cast<std::uint32_t>(outline.size()), piece.kind}; },
            listed,
            outlines)
        | std::ranges::to<std::vector>();
    const bool asked = cell.corners == nullptr || cell.parts == nullptr;
    const bool fits = !asked && cell.corner_count >= corners.size() && cell.part_count >= parts.size();
    std::ranges::copy(corners | std::views::take(fits ? std::numeric_limits<std::ptrdiff_t>::max() : 0), records(cell.corners, cell.corner_count).begin());
    std::ranges::copy(parts | std::views::take(fits ? std::numeric_limits<std::ptrdiff_t>::max() : 0), records(cell.parts, cell.part_count).begin());
    const packed_float2 along = (net.lattice.open[0] ? Point{} : net.lattice.along).packed();
    const packed_float2 up = (net.lattice.open[1] ? Point{} : net.lattice.up).packed();
    cell.corner_count = corners.size();
    cell.part_count = parts.size();
    cell.along = {along.x, 0.0F, along.y, 0.0F};
    cell.up = {up.x, 0.0F, up.y, 0.0F};
    return asked || fits ? field_made{.bytes = corners.size() * sizeof(shading_ornament_cell_corner), .reason = 0U, .entry = 0U, .part = 0U, .reserved = 0U}
                         : refused(shading_ornament_reason_space).error();
}

template <typename Finish>
auto built(const shading_ornament_design& design, const shading_ornament_strap& strap, Finish finish) noexcept -> field_made try {
    const auto made = made_net(design, strap);
    return made ? finish(*made) : made.error();
} catch (const std::bad_alloc&) {
    return refused(shading_ornament_reason_memory).error();
}

}

// --- [EXPORTED]

auto shading_ornament_build(const shading_ornament_design* const design, const shading_ornament_strap* const strap, void* _Nullable const block) noexcept -> field_made {
    return built(*design, *strap, [&](const Made& made) { return written(made, *design, *strap, block); });
}

auto shading_ornament_cell_build(const shading_ornament_design* const design, const shading_ornament_strap* const strap, shading_ornament_cell* const cell) noexcept -> field_made {
    return built(*design, *strap, [&](const Made& made) { return outlined(made.net, *cell); });
}

auto field_ornament_made(const void* const record, void* _Nullable const block) noexcept -> field_made {
    const auto held = loaded<field_ornament>(record);
    return shading_ornament_build(&held.design, &held.strap, block);
}

#pragma clang assume_nonnull end
