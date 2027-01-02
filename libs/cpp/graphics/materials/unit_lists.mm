#include "unit_lists.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <map>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include <cavc/polyline.hpp>
#include <cavc/polylinecombine.hpp>
#include <cavc/staticspatialindex.hpp>
#include <cavc/vector2.hpp>
#include <glaze/core/meta.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/ceramics/fired_clay.h"
#include "graphics/materials/layouts/bonds.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/layouts/zones.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/fields/section.h"

#include "catalog.hxx"
#include "design.h"
#include "design.hxx"
#include "following.hxx"
#include "library.h"
#include "library.hxx"
#include "records.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::traverse;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;

namespace graphics::materials {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto none = std::numeric_limits<float>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

struct Shown_stage {
    std::size_t surface;
    std::size_t kiln;
};

struct Firing {
    const Definition* stage;
    Record_bytes made;
};

struct Layout_record {
    std::reference_wrapper<const Library> library;
    const Definition* stage;
    Record_bytes made;
    Address at;
    std::string kernels;
    std::vector<Address> objects;
    std::vector<Address> choices;
    std::vector<material_set_corner> edges;

    std::map<std::uint32_t, const char* _Nullable> names;
    std::vector<std::uint32_t> joints;
    std::vector<std::uint32_t> molded;
    std::optional<Firing> firing{};

    auto divided() const -> bool {
        const auto units = got<material_units>(made.at(at));
        return units.size.x > 0.0F && units.size.y > 0.0F && (units.bond.divisions.count > 0U || units.bond.tiling.outlines.count > 0U || material_interlocking(units.bond.tiling));
    }
};

struct Unit_search {
    material_unit_search window;
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Set_units {
    packed_float2 repeat{};
    std::vector<material_set_unit> units{};
    std::vector<material_set_corner> corners{};
    std::vector<material_set_joint> joints{};
    std::vector<material_unit_zone> zones{};
};

struct Unit_lists {
    Set_units nominal;
    std::optional<Set_units> placed{};

    auto faces() const [[clang::lifetimebound]] -> const Set_units& { return placed ? *placed : nominal; }
};

struct Unit_count {
    std::vector<material_unit_tally> tallies;
    std::vector<material_unit_order> orders;
    packed_float2 narrowest;
};

struct Extent {
    float length;
    float height;
    float area;
};

struct Sawing {
    float length;
    float width;
    std::uint32_t layers;
};

struct Item {
    std::uint32_t lot;
    std::uint32_t kind;
    std::array<float, 3U> stock;
    Sawing sawing;
};

struct Bars {
    std::multiset<float> rooms{};
    std::vector<std::size_t> openers{};
};

struct Share {
    material_unit_tally tally;
    double area;
    float length;
    float height;
};

struct Shape {
    cavc::Polyline<double> outline;
    std::vector<cavc::Polyline<double>> holes{};

    auto united(const Shape& other) const -> std::optional<Shape> {
        auto joined = cavc::combinePolylines(outline, other.outline, cavc::PlineCombineMode::Union);
        const auto exposed = [&](const Shape& from, const Shape& over) {
            bool nested = false;
            std::ranges::for_each(from.holes, [&](const cavc::Polyline<double>& hole) {
                auto cut = cavc::combinePolylines(hole, over.outline, cavc::PlineCombineMode::Exclude);
                nested = nested || !cut.subtracted.empty();
                joined.subtracted.append_range(cut.remaining | std::views::as_rvalue);
            });
            return !nested;
        };
        const auto combined = [&] {
            std::ranges::for_each(holes, [&](const cavc::Polyline<double>& hole) {
                std::ranges::for_each(other.holes, [&](const cavc::Polyline<double>& next) {
                    joined.subtracted.append_range(cavc::combinePolylines(hole, next, cavc::PlineCombineMode::Intersect).remaining | std::views::as_rvalue);
                });
            });
            return Shape{.outline = std::move(joined.remaining.front()), .holes = std::move(joined.subtracted)};
        };
        return joined.remaining.size() == 1U && exposed(*this, other) && exposed(other, *this) ? std::optional{combined()} : std::nullopt;
    }
};

struct Zone_line {
    cavc::Polyline<double> line;
    std::uint32_t zone;
    std::uint32_t order;
    std::uint32_t region;
    bool inside;
    bool panel;
};

struct Joint_side {
    simd_double2 from;
    simd_double2 along;
    double length;
    double bulge;
    std::size_t unit;
    std::size_t before;
    std::size_t after;
    std::uint8_t joint;
    double gap{std::numeric_limits<double>::infinity()};

    auto outward() const -> simd_double2 { return {along.y, -along.x}; }

    auto to() const -> simd_double2 { return from + along * length; }

    auto swept() const -> double { return 4.0 * std::atan(std::abs(bulge)); }

    auto center() const -> simd_double2 { return 0.5 * (from + to()) - outward() * (0.25 * length * (1.0 - bulge * bulge) / bulge); }
};

struct Joint_pair {
    std::size_t first{};
    std::size_t second{};
    double gap{};
    double low{};
    double high{};
};

struct Reach {
    float least;
    float most;
};

struct Bound_layout {
    std::reference_wrapper<const scheduling::Queue> queue;
    std::string_view kernels;
    Range record;
    Range firing;
    std::vector<id<MTLAllocation>> pictures;
    material_unit_site site;

    auto pass(std::string_view kernel, MTLSize grid, std::vector<id<MTLAllocation>> written, auto... values) const -> Pass {
        std::vector<scheduling::Argument> arguments{};
        arguments.reserve(2U + sizeof...(values));
        arguments.push_back({.slot = 0U, .value = record});
        arguments.push_back({.slot = 1U, .value = bytes(site)});
        (arguments.push_back({.slot = arguments.size(), .value = std::move(values)}), ...);
        return {.kernel = {.name = std::format("{}{}", kernels, kernel)}, .grid = grid, .arguments = std::move(arguments), .reached = pictures, .written = std::move(written)};
    }

    auto run(std::span<const Pass> passes) const -> std::expected<void, Failure> {
        return queue.get().submit([&](Schedule& schedule) { return schedule.run(passes); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

auto same_ring(const material_set_corner& first, const material_set_corner& second) -> bool { return first.ring == second.ring; }

auto sides_of(std::span<const material_set_corner> ring [[clang::lifetimebound]]) {
    return std::views::zip(std::views::indices(ring.size()), ring, std::views::concat(ring.subspan(1U), ring.first(1U)));
}

auto measured(const material_set_unit& unit, std::span<const material_set_corner> corners) -> Extent {
    const auto outline = corners.subspan(unit.first_corner, unit.corner_count);

    struct Bounds {
        float left{-none};
        float right{-none};
        float bottom{-none};
        float top{-none};
        float area{};
    };

    const auto swept = [&](Bounds held, const auto& edge) {
        const auto& [_, from, to] = edge;
        const auto x = from.place.x - outline.front().place.x;
        const auto y = from.place.y - outline.front().place.y;
        const auto across = to.place.x - from.place.x;
        const auto up = to.place.y - from.place.y;
        const auto chord = std::hypot(across, up);
        const auto square = from.bulge * from.bulge;
        const auto reach = [&](float previous, float along, float vertical) {
            const auto start = x * along + y * vertical;
            const auto facing = up * along - across * vertical;
            const auto round = [&] { return start + 0.5F * (across * along + up * vertical + from.bulge * facing) + 0.25F * (1.0F + square) / from.bulge * (chord - facing); };
            return std::max(previous, from.bulge > material_flat_bulge && facing * (1.0F + square) >= chord * (1.0F - square) ? round() : start);
        };
        const auto axis = unit.along;
        return Bounds{
            reach(held.left, -axis.x, -axis.y),
            reach(held.right, axis.x, axis.y),
            reach(held.bottom, axis.y, -axis.x),
            reach(held.top, -axis.y, axis.x),
            held.area + 0.5F * (x * up - y * across) + material_segment_area(chord * chord, from.bulge)
        };
    };
    const auto bounds = std::ranges::fold_left(outline | std::views::chunk_by(same_ring) | std::views::transform(sides_of) | std::views::join, Bounds{}, swept);
    return outline.empty() ? Extent{.length = unit.size.x, .height = unit.size.y, .area = unit.size.x * unit.size.y}
                           : Extent{.length = bounds.right + bounds.left, .height = bounds.top + bounds.bottom, .area = bounds.area};
}

// --- [SAWING]

constexpr auto room(float stock) -> float { return stock + std::max(0.001F * stock, 0x1p-13F); }

auto held_across(float side, float stock, float saw) -> std::uint32_t {
    constexpr auto most = 4096.0F;
    const auto times = side > 0.0F ? std::floor((room(stock) + saw) / (side + saw)) : 1.0F;
    return side > room(stock) ? 0U : static_cast<std::uint32_t>(std::clamp(times, 1.0F, most));
}

auto sawn(const std::array<float, 3U>& sides, const std::array<float, 3U>& stock, float saw) -> std::optional<Sawing> {
    constexpr std::array<std::array<std::size_t, 3U>, 6U> turns{{{0U, 1U, 2U}, {0U, 2U, 1U}, {1U, 0U, 2U}, {1U, 2U, 0U}, {2U, 0U, 1U}, {2U, 1U, 0U}}};
    const auto cost = [&](const Sawing& held) { return (held.length + saw) / static_cast<float>(held_across(held.width, stock[1U], saw) * held.layers); };
    return std::ranges::fold_left(turns, std::optional<Sawing>{}, [&](const std::optional<Sawing>& best, const std::array<std::size_t, 3U>& turn) {
        const auto [along, over, through] = turn;
        const Sawing next{.length = sides[along], .width = sides[over], .layers = held_across(sides[through], stock[2U], saw)};
        const bool fits = next.length <= room(stock[0U]) && next.width <= room(stock[1U]) && next.layers > 0U;
        return fits && (!best || cost(next) < cost(*best)) ? std::optional{next} : best;
    });
}

auto opening(auto&& lengths, float bar, float saw) -> std::vector<std::size_t> {
    return std::ranges::fold_left(std::views::enumerate(lengths), Bars{}, [whole = room(bar) + saw, saw](Bars held, const auto& entry) {
        const auto& [index, length] = entry;
        const auto taken = length + saw;
        const auto found = held.rooms.lower_bound(taken);
        const bool reused = found != held.rooms.end();
        const auto left = (reused ? held.rooms.extract(found).value() : whole) - taken;
        held.openers.append_range(std::views::repeat(static_cast<std::size_t>(index), reused ? 0 : 1));
        held.rooms.insert_range(std::views::repeat(left, left > saw ? 1 : 0));
        return held;
    }).openers;
}

// --- [ORDERS]

auto longest_first(std::array<float, 3U> sides) -> std::array<float, 3U> {
    std::ranges::sort(sides, std::ranges::greater{});
    return sides;
}

auto lengths_bought(std::vector<float> sides) -> std::vector<float> {
    std::ranges::sort(sides, std::ranges::greater{});
    return std::ranges::fold_left(sides, std::vector<float>{}, [](std::vector<float> held, float side) static {
        held.append_range(std::views::repeat(side, held.empty() || room(side) < held.back() ? 1 : 0));
        return held;
    });
}

auto ordered(std::vector<Item> items, float saw) -> std::vector<material_unit_order> {
    const auto product = [](const Item& item) static { return std::tuple{item.lot, item.kind, item.stock}; };
    std::ranges::sort(items, {}, [&](const Item& item) { return std::tuple_cat(product(item), std::tuple{item.sawing.layers, -item.sawing.width, -item.sawing.length}); });
    const auto units = [&](std::uint32_t held, auto&& pieces) {
        const Item& first = *std::ranges::begin(pieces);
        const auto strips = opening(pieces | std::views::transform([](const Item& item) static { return item.sawing.length; }), first.stock[0U], saw);
        const auto widths = strips | std::views::transform([&](std::size_t index) { return pieces[static_cast<std::ranges::range_difference_t<decltype(pieces)>>(index)].sawing.width; });
        const auto opened = static_cast<std::uint32_t>(opening(widths, first.stock[1U], saw).size());
        return held + (opened + first.sawing.layers - 1U) / first.sawing.layers;
    };
    const auto order = [&](auto&& rows) {
        const Item& first = *std::ranges::begin(rows);
        const auto alike = [](const Item& left, const Item& right) static { return left.sawing.layers == right.sawing.layers; };
        return material_unit_order{
            .lot_name = nullptr,
            .kind_name = nullptr,
            .size = {.x = first.stock[0U], .y = first.stock[1U], .z = first.stock[2U]},
            .kind = first.kind,
            .lot = first.lot,
            .count = std::ranges::fold_left(rows | std::views::chunk_by(alike), 0U, units)
        };
    };
    return items | std::views::chunk_by([&](const Item& left, const Item& right) { return product(left) == product(right); }) | std::views::transform(order) | std::ranges::to<std::vector>();
}

// --- [TALLIES]

auto counted(const Unit_lists& lists, std::span<const std::uint32_t> molded, float saw) -> Unit_count {
    const std::span corners{lists.faces().corners};
    const std::span units{lists.nominal.units};
    const auto batch = [](const material_set_unit& unit) static { return std::tuple{unit.kind, unit.lot}; };
    const auto named = [](const material_set_unit& unit) static { return std::tuple{unit.element, unit.zone, unit.address[0], unit.address[1], unit.address[2]}; };
    const auto sorted = [&](std::span<const material_set_unit> rows) {
        auto held = std::ranges::to<std::vector<std::reference_wrapper<const material_set_unit>>>(rows);
        std::ranges::sort(held, {}, [&](const material_set_unit& unit) { return std::tuple_cat(batch(unit), named(unit), std::tuple{unit.piece, -unit.size.x}); });
        return held;
    };
    const auto stock_units = sorted(units);
    const auto of_unit = std::views::chunk_by([&](const material_set_unit& left, const material_set_unit& right) { return named(left) == named(right); });
    const auto of_piece = std::views::chunk_by([](const material_set_unit& left, const material_set_unit& right) static { return left.piece == right.piece; });
    const auto extent = [&](const material_set_unit& face) { return measured(face, corners); };
    const auto counted_in = [&](Share held, auto&& faces) {
        const auto cut = std::ranges::any_of(faces, [&](const material_set_unit& face) {
            const auto outline = corners.subspan(face.first_corner, face.corner_count);
            return face.piece_depth < face.depth || std::ranges::any_of(outline, [](const material_set_corner& corner) static { return corner.sawn != 0U; });
        });
        const auto fronts = faces | of_piece | std::views::transform([&](auto&& piece) { return extent(*std::ranges::begin(piece)); }) | std::ranges::to<std::vector>();
        const auto least = [&](float narrowest, float Extent::* side) { return cut ? std::ranges::fold_left(fronts | std::views::transform(side), narrowest, std::ranges::min) : narrowest; };
        const auto areas = faces | std::views::transform([&](const material_set_unit& face) { return extent(face).area; });
        held.tally.whole += cut ? 0U : 1U;
        held.tally.cut += cut ? static_cast<std::uint32_t>(fronts.size()) : 0U;
        held.area = std::ranges::fold_left(areas, held.area, std::plus{});
        held.length = least(held.length, &Extent::length);
        held.height = least(held.height, &Extent::height);
        return held;
    };
    const auto summed = [](Share held) static {
        held.tally.area = static_cast<float>(held.area);
        return held;
    };
    const auto shared = [&](auto&& rows) {
        const material_set_unit& unit = *std::ranges::begin(rows);
        const Share none_yet{
            .tally = {.kind_name = nullptr, .lot_name = nullptr, .kind = unit.kind, .lot = unit.lot, .whole = 0U, .cut = 0U, .area = 0.0F, .reserved = 0U}, .area = 0.0, .length = none, .height = none
        };
        return summed(std::ranges::fold_left(rows | of_unit, none_yet, counted_in));
    };
    const auto gained = [](const material_set_unit& unit) static {
        return std::array{unit.covered.x + std::max(0.0F, unit.splay.x) + std::max(0.0F, unit.splay.y), unit.covered.y + std::max(0.0F, unit.splay.z) + std::max(0.0F, unit.splay.w)};
    };
    const auto widest = [&](const material_set_unit& unit) {
        const auto extra = gained(unit);
        return std::array{unit.size.x + extra[0U], unit.size.y + extra[1U], unit.depth};
    };
    const auto lengths = lengths_bought(units | std::views::transform(widest) | std::views::join | std::ranges::to<std::vector>());
    const auto nominal = [&](float side) { return *std::ranges::prev(std::ranges::upper_bound(lengths, side, std::ranges::greater{})); };
    const auto bought = [&](auto&& faces) {
        const material_set_unit& unit = *std::ranges::begin(faces);
        const auto left = measured(unit, lists.nominal.corners);
        const bool parted = std::ranges::any_of(faces, [&](const material_set_unit& face) { return face.piece != unit.piece; });
        const auto whole = widest(unit);
        const auto extra = gained(unit);
        const std::array sides{parted ? whole[0U] : left.length + extra[0U], parted ? whole[1U] : left.height + extra[1U], unit.piece_depth};
        const auto stock = longest_first({unit.stock.x, unit.stock.y, unit.stock.z});
        const auto own = longest_first({nominal(whole[0U]), nominal(whole[1U]), nominal(whole[2U])});
        const auto from_stock = stock[0U] > 0.0F && sawn(whole, stock, saw) ? sawn(sides, stock, saw) : std::nullopt;
        const auto from_own = [&] { return sawn(sides, own, saw).value_or(Sawing{.length = own[0U], .width = own[1U], .layers = 1U}); };
        const bool itself = unit.address[2] != material_leaf_voussoir && std::ranges::contains(molded, unit.kind);
        return from_stock ? Item{.lot = unit.lot, .kind = itself ? unit.kind : 0U, .stock = stock, .sawing = *from_stock}
                          : Item{.lot = unit.lot, .kind = unit.kind, .stock = own, .sawing = from_own()};
    };
    const auto shares_of = [&](const auto& pieces) {
        return pieces
               | std::views::chunk_by([&](const material_set_unit& left, const material_set_unit& right) { return batch(left) == batch(right); })
               | std::views::transform(shared)
               | std::ranges::to<std::vector>();
    };
    const auto shares = lists.placed ? shares_of(sorted(lists.placed->units)) : shares_of(stock_units);
    const auto least = [&](float Share::* side) {
        const auto found = std::ranges::fold_left(shares | std::views::transform(side), none, std::ranges::min);
        return std::isfinite(found) ? found : 0.0F;
    };
    return {
        .tallies = shares | std::views::transform(&Share::tally) | std::ranges::to<std::vector>(),
        .orders = ordered(stock_units | of_unit | std::views::transform(bought) | std::ranges::to<std::vector>(), saw),
        .narrowest = {least(&Share::length), least(&Share::height)}
    };
}

// --- [STAGES]

auto shown(const Graph& graph, std::size_t node_number) -> std::vector<Shown_stage> {
    struct Reached {
        std::vector<std::optional<std::size_t>> kilns;
        std::vector<Shown_stage> surfaces{};
    };

    const auto count = graph.nodes.size();
    const auto step = [&](Reached held, std::size_t surface) {
        const auto& node = graph.nodes[surface - 1U];
        const auto visit = [&](std::size_t kiln) {
            const auto next = node.stage().name == glz::name_v<material_fired_clay> ? surface : kiln;
            const auto follow = [&](std::size_t input) {
                const auto other = held.kilns[input].value_or(0U);
                held.kilns[input] = other > 0U && next > 0U ? std::min(other, next) : std::max(other, next);
            };
            follow(node.before);
            follow(node.second);
            held.surfaces.push_back({.surface = surface, .kiln = kiln});
        };
        std::ranges::for_each(held.kilns[surface], visit);
        return held;
    };
    Reached start{.kilns = std::vector<std::optional<std::size_t>>(count + 1U)};
    start.kilns[node_number != 0U ? node_number : count] = 0U;
    return std::ranges::fold_left(std::views::iota(1UZ, count + 1U) | std::views::reverse, std::move(start), step).surfaces;
}

// --- [CUTS]

auto lines_of(std::span<const material_set_corner> corners) -> std::vector<cavc::Polyline<double>> {
    const auto line = [](std::span<const material_set_corner> ring) static {
        cavc::Polyline<double> made{};
        made.isClosed() = true;
        made.vertexes().reserve(ring.size());
        std::ranges::for_each(ring, [&](const material_set_corner& corner) { made.addVertex(double{corner.place.x}, double{corner.place.y}, double{corner.bulge}); });
        return made;
    };
    return corners | std::views::chunk_by(same_ring) | std::views::transform(line) | std::ranges::to<std::vector>();
}

auto rows_of(const Record_bytes& record [[clang::lifetimebound]], const Address& at, std::size_t member) -> std::span<const std::byte> {
    const auto target = record.list_at({.list = at.list, .offset = at.offset + member});
    return target != 0U ? std::span<const std::byte>{record.lists[target - 1U]} : std::span<const std::byte>{};
}

auto edges_of(const Record_bytes& record, std::span<const Address> objects, std::uint32_t object) -> std::vector<material_set_corner> {
    const auto number = [&](const Address& at) { return got<material_unit_object>(record.at(at)).object; };
    const auto own = objects.size() > 1U ? std::ranges::find(objects, object, number) : objects.begin();
    const auto rows = [&](std::span<const std::byte> bytes) {
        return std::views::indices(bytes.size() / sizeof(material_set_corner))
               | std::views::transform([=](std::size_t index) { return got<material_set_corner>(bytes.subspan(index * sizeof(material_set_corner))); })
               | std::ranges::to<std::vector>();
    };
    return own != objects.end() ? rows(rows_of(record, *own, offsetof(material_unit_object, edges))) : std::vector<material_set_corner>{};
}

auto joined(std::vector<Shape> pieces, Shape piece) -> std::vector<Shape> {
    auto first = pieces.size();
    std::ranges::for_each(std::views::indices(pieces.size()), [&](std::size_t index) {
        std::ranges::for_each(pieces[index].united(piece), [&](Shape& combined) {
            first = std::min(first, index);
            piece = std::move(combined);
            pieces[index] = {};
        });
    });
    std::erase_if(pieces, [](const Shape& shape) static { return shape.outline.size() == 0U; });
    pieces.insert(pieces.begin() + static_cast<std::ptrdiff_t>(first), std::move(piece));
    return pieces;
}

auto orient(cavc::Polyline<double>& line, bool positive) -> void {
    const auto reversed = data::outcomes::borrowed((cavc::getArea(line) > 0.0) != positive ? &line : nullptr);
    std::ranges::for_each(reversed, cavc::invertDirection<double>);
}

auto parted(const Shape& shape, const cavc::Polyline<double>& line) -> std::vector<Shape> {
    const auto box = cavc::getExtents(shape.outline);
    const cavc::Vector2<double> middle{0.5 * (box.xMin + box.xMax), 0.5 * (box.yMin + box.yMax)};
    const bool opening = cavc::getArea(line) < 0.0;
    const auto crossed = [&] {
        auto found = cavc::combinePolylines(shape.outline, line, opening ? cavc::PlineCombineMode::Exclude : cavc::PlineCombineMode::Intersect);
        const auto solid = [](cavc::Polyline<double> outline) static { return Shape{.outline = std::move(outline)}; };
        auto pieces = found.remaining | std::views::as_rvalue | std::views::transform(solid) | std::ranges::to<std::vector>();
        const auto enclosed = [&] {
            auto holes = joined(shape.holes | std::views::transform(solid) | std::ranges::to<std::vector>(), solid(std::move(found.subtracted.front())));
            pieces.front().holes = holes | std::views::transform(&Shape::outline) | std::views::as_rvalue | std::ranges::to<std::vector>();
            pieces.append_range(holes | std::views::transform(&Shape::holes) | std::views::join | std::views::as_rvalue | std::views::transform(solid));
        };
        const auto removed = [](const std::vector<Shape>& parts, const cavc::Polyline<double>& hole) static {
            const auto cut = [&](const Shape& part) {
                auto cutout = cavc::combinePolylines(part.outline, hole, cavc::PlineCombineMode::Exclude);
                return cutout.remaining | std::views::as_rvalue | std::views::transform([&](cavc::Polyline<double> outline) {
                    const auto inside = [&](const cavc::Polyline<double>& inner) { return cavc::getWindingNumber(outline, inner[0U].pos()) != 0; };
                    auto held = part.holes | std::views::filter(inside) | std::ranges::to<std::vector>();
                    held.append_range(cutout.subtracted);
                    return Shape{.outline = std::move(outline), .holes = std::move(held)};
                }) | std::ranges::to<std::vector>();
            };
            return parts | std::views::transform(cut) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
        };
        const auto opened = [&] {
            shape.holes.empty() ? pieces.front().holes.swap(found.subtracted) : enclosed();
            return std::move(pieces);
        };
        return found.subtracted.empty() ? std::ranges::fold_left(shape.holes, std::move(pieces), removed) : opened();
    };
    const bool clear = cavc::ClosestPoint<double>{line, middle}.distance() > 0.5 * std::hypot(box.xMax - box.xMin, box.yMax - box.yMin);
    const bool stays = (cavc::getWindingNumber(line, middle) != 0) != opening;
    return !clear ? crossed() : stays ? std::vector{shape} : std::vector<Shape>{};
}

auto cut_along(const std::vector<Shape>& shapes, const cavc::Polyline<double>& line) -> std::vector<Shape> {
    return shapes | std::views::transform([&](const Shape& shape) { return parted(shape, line); }) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
}

auto molded_in(std::span<const material_set_corner> corners [[clang::lifetimebound]]) -> std::span<const material_set_corner> {
    const auto trims = std::ranges::find_if(corners, [](const material_set_corner& corner) static { return corner.ring >= material_corner_trimming; });
    return corners.first(static_cast<std::size_t>(trims - corners.begin()));
}

auto is_line(const material_set_unit& unit) -> bool { return unit.address[2] == material_leaf_line; }

auto zones_of(const Set_units& whole) -> std::vector<material_unit_zone> {
    const auto zone = [](const material_set_unit& unit) static { return material_unit_zone{.name = nullptr, .named = unit.kind, .zone = unit.zone, .place = unit.element, .copy = unit.lot}; };
    const auto order = [](const material_unit_zone& row) static { return std::pair{row.place, row.copy}; };
    auto rows = whole.units | std::views::filter(is_line) | std::views::transform(zone) | std::ranges::to<std::vector>();
    std::ranges::sort(rows, {}, order);
    const auto again = std::ranges::unique(rows, {}, order);
    rows.erase(again.begin(), again.end());
    return rows;
}

auto zone_lines(const Set_units& whole) -> std::vector<Zone_line> {
    constexpr auto line_units = std::views::filter(is_line);
    const auto named = [](const material_set_unit& unit) static { return std::pair{unit.kind, unit.address[1]}; };
    std::map<std::pair<std::uint32_t, std::int32_t>, std::uint32_t> first{};
    std::ranges::for_each(whole.units | line_units | std::views::filter(&material_set_unit::kind), [&](const material_set_unit& unit) {
        auto& held = first.try_emplace(named(unit), unit.element).first->second;
        held = std::min(held, unit.element);
    });
    const auto line = [&](const material_set_unit& unit) {
        const auto corners = std::span{whole.corners}.subspan(unit.first_corner, unit.corner_count);
        const auto molded = molded_in(corners);
        auto curve = lines_of(molded).front();
        const bool inside = unit.address[0] != 0;
        orient(curve, true);
        const auto pieces = std::ranges::fold_left(lines_of(corners.subspan(molded.size())), std::vector{Shape{.outline = std::move(curve)}}, cut_along);
        return pieces | std::views::transform([&](Shape shape) {
            orient(shape.outline, inside);
            return Zone_line{
                .line = std::move(shape.outline),
                .zone = unit.zone,
                .order = data::outcomes::find(first, named(unit)).value_or(unit.element),
                .region = unit.region,
                .inside = inside,
                .panel = unit.address[1] != 0
            };
        }) | std::ranges::to<std::vector>();
    };
    auto lines = whole.units | line_units | std::views::transform(line) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(lines, {}, [](const Zone_line& held) static { return std::tuple{held.region, held.order, held.inside}; });
    return lines;
}

auto zoned(std::vector<Shape> shapes, const material_set_unit& unit, std::uint32_t order, std::span<const Zone_line> lines) -> std::vector<Shape> {
    const auto met = std::ranges::equal_range(lines, unit.region, {}, &Zone_line::region);
    const auto same_zone = [](const Zone_line& left, const Zone_line& right) static { return left.order == right.order; };
    return std::ranges::fold_left(met | std::views::chunk_by(same_zone), std::move(shapes), [&](const std::vector<Shape>& before, auto&& zone) {
        const Zone_line& first = *std::ranges::begin(zone);
        const bool own = first.panel && order == first.order;
        const bool enters = !first.panel || order > first.order;
        const auto passed = [](const std::vector<Shape>& held, const Zone_line& next) static { return next.inside ? held : cut_along(held, next.line); };
        const auto entered = [&](std::vector<Shape> held, const Zone_line& next) {
            held.append_range(next.inside && (own ? unit.zone == next.zone : enters) ? cut_along(before, next.line) : std::vector<Shape>{});
            return held;
        };
        return unit.address[2] == material_leaf_voussoir && first.order <= order ? before
                                                                                 : std::ranges::fold_left(zone, own ? std::vector<Shape>{} : std::ranges::fold_left(zone, before, passed), entered);
    });
}

auto append_corners(std::vector<material_set_corner>& made, Shape& shape, std::span<const material_set_corner> before, std::span<const cavc::Polyline<double>> molded) -> void {
    auto rings = before | std::views::chunk_by(same_ring);
    const auto stated = [&](const cavc::Vector2<double>& at) {
        constexpr auto touching = 0x1p-20;
        const auto side = [&](const cavc::Polyline<double>& line, std::span<const material_set_corner> ring) {
            const cavc::ClosestPoint<double> nearest{line, at};
            return std::pair{nearest.distance(), ring[nearest.index()]};
        };
        const auto found = std::ranges::min(std::views::zip_transform(side, molded, std::ranges::ref_view{rings}), {}, &std::pair<double, material_set_corner>::first);
        return found.first < touching ? found.second : material_set_corner{.sawn = 1U};
    };
    const auto written = [&](auto&& entry) {
        auto& [ring, line] = entry;
        orient(line, ring == 0);
        made.append_range(std::views::indices(line.size()) | std::views::transform([&](std::size_t index) {
            const auto& from = line[index];
            const auto& to = line[(index + 1U) % line.size()];
            const auto side = stated(cavc::segMidpoint(from, to));
            return material_set_corner{
                .place = {static_cast<float>(from.x()), static_cast<float>(from.y())},
                .bulge = static_cast<float>(from.bulge()),
                .ring = static_cast<std::uint16_t>(ring),
                .sawn = side.sawn,
                .joint = side.joint
            };
        }));
    };
    std::ranges::for_each(std::views::enumerate(std::views::concat(std::span{&shape.outline, 1UZ}, shape.holes)), written);
}

// --- [LISTINGS]

auto reason_of(material_unit_listing listing) -> std::string_view {
    switch (listing) {
    case material_unit_listing_whole:
    case material_unit_listing_loose:
        return {};
    case material_unit_listing_undivided:
        return "the stage lays one undivided piece";
    }
    __builtin_verbose_trap("material_unit_listing", "the listing is no enumerator");
}

// --- [FACES]

auto extent_of(const Set_units& found, const material_set_unit& unit, std::size_t lane) -> Reach {
    const auto corners = std::span{found.corners}.subspan(unit.first_corner, unit.corner_count);
    const auto [least, most] = std::ranges::minmax(corners | std::views::transform([=](const material_set_corner& corner) { return std::bit_cast<std::array<float, 2U>>(corner.place)[lane]; }));
    return {.least = least, .most = most};
}

// --- [RECORDS]

auto layout_record(const material_design& design, std::span<const material_node> given, std::uint32_t object, std::size_t node, const Library& library) -> std::expected<Layout_record, Failure> {
    const auto& graph = design.graph;
    const auto laid = [&](std::span<const field_node> fields, const Node& held, std::size_t surface, const Followed_stage& followed) -> std::expected<std::optional<Layout_record>, Failure> {
        const auto kernels = [](const Part& part) static { return part.definition->name + "_units"; };
        const auto& stage = held.stage();
        return settled(fields, followed.settled, held.made).transform([&](const Record_bytes& made) {
            const auto parts = parts_of(stage, made);
            const auto layout = std::ranges::find_if(parts, [&](const Part& part) { return library.queue->library(kernels(part) + "_listed") != nil; });
            const auto found = [&] {
                const auto inner = parts_of(*layout->definition, made, layout->at);
                const auto places = [&](std::string_view record) {
                    return inner | std::views::filter([=](const Part& part) { return part.definition->name == record; }) | std::views::transform(&Part::at) | std::ranges::to<std::vector>();
                };
                const auto objects = places(glz::name_v<material_unit_object>);
                const auto joint = [&](const Address& at) { return got<material_joint_width>(made.at(at)).name; };
                const auto kind = [&](const Address& at) { return got<material_unit_kind>(made.at(at)).name; };
                const auto molded = [&](const Address& at) { return rows_of(made, at, offsetof(material_unit_kind, section.corners)).size() >= 2U * sizeof(field_section_corner); };
                const auto entries = data::outcomes::borrowed(design.graph.described[surface - 1U].entries, design.graph.described[surface - 1U].entry_count);
                return Layout_record{
                    .library = library,
                    .stage = &stage,
                    .made = made,
                    .at = layout->at,
                    .kernels = kernels(*layout),
                    .objects = objects,
                    .choices = places(glz::name_v<material_unit_choice>),
                    .edges = edges_of(made, objects, object),
                    .names = entries | std::views::filter(&material_entry::name) | std::views::transform([](const material_entry& entry) static {
                        return std::pair<const std::uint32_t, const char* _Nullable>{word_number(text_of(entry.name)), entry.name};
                    }) | std::ranges::to<std::map<std::uint32_t, const char* _Nullable>>(),
                    .joints = places(glz::name_v<material_joint_width>) | std::views::transform(joint) | std::ranges::to<std::vector>(),
                    .molded = places(glz::name_v<material_unit_kind>) | std::views::filter(molded) | std::views::transform(kind) | std::ranges::to<std::vector>(),
                };
            };
            return layout != parts.end() ? std::optional{found()} : std::nullopt;
        });
    };
    const auto searched = [&](const Built& built) {
        const auto fields = field_nodes(built.fields);
        return plan_fields(fields, built.nodes)
            .transform_error([&](const field_lowered& answer) { return field_failure(built.fields, answer); })
            .and_then([&](const Field_plan& plan) {
                const auto first = [&](std::optional<Layout_record> held, Shown_stage stage) -> std::expected<std::optional<Layout_record>, Failure> {
                    const auto earlier = [&] {
                        const auto index = stage.surface - 1U;
                        return laid(fields, built.nodes[index], stage.surface, plan.stages[index])
                            .and_then([&](std::optional<Layout_record> found) -> std::expected<std::optional<Layout_record>, Failure> {
                                const auto fired = [&] {
                                    const auto& kiln = built.nodes[stage.kiln - 1U];
                                    const auto& definition = kiln.stage();
                                    return settled(fields, plan.stages[stage.kiln - 1U].settled, kiln.made).transform([&](Record_bytes made) {
                                        found->firing = Firing{.stage = &definition, .made = std::move(made)};
                                        return std::move(found);
                                    });
                                };
                                return found && found->divided() && stage.kiln != 0U && found->stage->name != glz::name_v<material_fired_clay>
                                           ? fired()
                                           : std::expected<std::optional<Layout_record>, Failure>{found ? std::move(found) : std::move(held)};
                            });
                    };
                    return (held ? held->divided() : node != 0U && stage.surface != node) ? std::expected<std::optional<Layout_record>, Failure>{std::move(held)} : earlier();
                };
                return data::outcomes::fold(shown(graph, node), std::optional<Layout_record>{}, first);
            })
            .and_then([&](std::optional<Layout_record> found) -> std::expected<Layout_record, Failure> {
                return found ? std::expected<Layout_record, Failure>{*std::move(found)}
                             : failure(Cause::missing, node != 0U ? graph.nodes[node - 1U].place + " lays no units that can be listed" : "no stage of the design lays units that can be listed");
            });
    };
    return node > graph.nodes.size() ? failure(Cause::invalid, std::format("the design has {} stages, and stage {} is asked for", graph.nodes.size(), node))
                                     : composed(*library.catalog, graph, given).and_then(searched);
}

auto landed(Layout_record record, material_landing along, material_landing up) -> Layout_record {
    std::ranges::for_each(record.objects, [&](const Address& at) {
        auto object = got<material_unit_object>(record.made.at(at));
        const Address lines{.list = at.list, .offset = at.offset + offsetof(material_unit_object, lines)};
        const auto target = record.made.list_at(lines);
        auto& rows = record.made.lists[(target != 0U ? target : record.made.list(lines)) - 1U];
        const auto set = [&](material_axis axis, material_landing landing) {
            const auto indices = std::views::indices(rows.size() / sizeof(material_wall_line));
            const auto row = [&](std::size_t index) { return std::span{rows}.subspan(index * sizeof(material_wall_line)); };
            const auto found = std::ranges::find_if(indices, [&](std::size_t index) { return got<material_wall_line>(row(index)).axis == axis; });
            const auto index = static_cast<std::size_t>(found - indices.begin());
            rows.resize(std::max(rows.size(), (index + 1U) * sizeof(material_wall_line)));
            auto line = got<material_wall_line>(row(index));
            line.axis = axis;
            line.landing = landing;
            put(row(index), line);
        };
        set(material_axis_along, along);
        set(material_axis_up, up);
        object.lines.count = static_cast<std::uint32_t>(rows.size() / sizeof(material_wall_line));
        put(record.made.at(at), object);
    });
    record.made.linked();
    return record;
}

// --- [SEARCHES]

auto faces(const Layout_record& record, const material_unit_request& request, const material_unit_measure& measure) -> std::vector<material_unit_region> {
    const auto stated = data::outcomes::borrowed(request.regions, request.region_count);
    const auto low = std::bit_cast<std::array<float, 3U>>(measure.low);
    const auto high = std::bit_cast<std::array<float, 3U>>(measure.high);
    const auto outer = std::ranges::fold_left(lines_of(record.edges), std::array{low[0U], low[1U], high[0U], high[1U]}, [](std::array<float, 4U> held, const cavc::Polyline<double>& line) static {
        const auto box = cavc::getExtents(line);
        const auto wider = [](float limit, double found, auto choose) { return std::isfinite(limit) ? choose(limit, static_cast<float>(found)) : static_cast<float>(found); };
        return std::array{
            wider(held[0U], box.xMin, std::ranges::min), wider(held[1U], box.yMin, std::ranges::min), wider(held[2U], box.xMax, std::ranges::max), wider(held[3U], box.yMax, std::ranges::max)
        };
    });
    const auto ended = [](float limit, float open) static { return std::isfinite(limit) ? limit : open; };
    const auto until = [&](float limit, float repeat) { return ended(limit, repeat > 0.0F ? repeat : limit); };
    const auto from = [&](float limit, float repeat) { return ended(limit, repeat > 0.0F ? 0.0F : limit); };
    const material_unit_region whole{
        .low = {.x = from(outer[0U], measure.repeat.x), .y = from(outer[1U], measure.repeat.y), .z = low[2U]},
        .high = {.x = until(outer[2U], measure.repeat.x), .y = until(outer[3U], measure.repeat.y), .z = high[2U]},
        .facing = {.z = -1.0F}
    };
    return stated.empty() ? std::vector{whole} : stated | std::ranges::to<std::vector>();
}

auto depth_axis(packed_float3 facing) -> std::size_t {
    const std::array magnitudes{std::abs(facing.x), std::abs(facing.y), std::abs(facing.z)};
    return static_cast<std::size_t>(std::ranges::max_element(magnitudes) - magnitudes.begin());
}

auto searches(std::span<const material_unit_region> faces, const material_unit_measure& measure, material_unit_state state) -> std::expected<std::vector<Unit_search>, Failure> {
    const auto unlisted = reason_of(measure.listing);
    const auto square = std::bit_cast<std::array<float, 3U>>(measure.square);
    const auto from = std::bit_cast<std::array<float, 3U>>(measure.low);
    const auto to = std::bit_cast<std::array<float, 3U>>(measure.high);
    const auto largest = std::bit_cast<std::array<float, 3U>>(measure.largest);
    const bool loose = measure.listing == material_unit_listing_loose;
    const auto searched = [&](std::size_t index) -> std::expected<Unit_search, Failure> {
        constexpr auto inward = 0x1p-13F;
        const auto& region = faces[index];
        const auto facing = std::bit_cast<std::array<float, 3U>>(region.facing);
        const auto depth = depth_axis(region.facing);
        const auto across = depth == 0U ? 2UZ : 0UZ;
        const auto up = depth == 1U ? 2UZ : 1UZ;
        const auto low = std::bit_cast<std::array<float, 3U>>(region.low);
        const auto high = std::bit_cast<std::array<float, 3U>>(region.high);
        const auto beyond = [&](std::size_t axis) { return loose ? largest[axis] : 0.0F; };
        const auto first = [&](std::size_t axis) { return std::max(low[axis] - beyond(axis), from[axis] - std::max(square[axis], beyond(axis))); };
        const auto length = [&](std::size_t axis) { return std::max(0.0F, std::min(high[axis] + beyond(axis), to[axis] + std::max(square[axis], beyond(axis))) - first(axis)); };
        const auto cells = [&](std::size_t axis) { return length(axis) > 0.0F ? std::max(1.0, std::ceil(double{length(axis)} / double{square[axis]})) : 0.0; };
        const auto stated = [&] {
            const auto columns = static_cast<std::uint32_t>(cells(across));
            const auto rows = static_cast<std::uint32_t>(cells(up));
            std::array<float, 3U> corner{};
            corner[across] = first(across);
            corner[up] = first(up);
            corner[depth] = facing[depth] < 0.0F ? low[depth] : high[depth] - inward;
            return Unit_search{
                .window =
                    {.low = std::bit_cast<packed_float3>(corner),
                        .cell = {length(across) / static_cast<float>(std::max(columns, 1U)), length(up) / static_cast<float>(std::max(rows, 1U))},
                        .across = static_cast<std::uint32_t>(across),
                        .up = static_cast<std::uint32_t>(up),
                        .region = static_cast<std::uint32_t>(index),
                        .unit_capacity = 0U,
                        .corner_capacity = 0U,
                        .state = state},
                .columns = columns,
                .rows = rows,
            };
        };
        const auto sized = [&](std::size_t axis) { return std::isfinite(square[axis]) && square[axis] > 0.0F; };
        return std::equal_to{}(facing[depth], 0.0F)                           ? failure(Cause::invalid, std::format("region {} faces no way", index))
               : !std::isfinite(length(across)) || !std::isfinite(length(up)) ? failure(Cause::invalid, std::format("region {} and the layout run on without end. Give one of them edges", index))
               : !sized(across) || !sized(up)                                 ? failure(Cause::invalid, "the units of the layout have no size")
               : std::max(cells(across), cells(up)) > double{std::numeric_limits<std::int32_t>::max()}
                   ? failure(Cause::invalid, std::format("region {} spans more units along one side than a list numbers", index))
                   : std::expected<Unit_search, Failure>{stated()};
    };
    return unlisted.empty() ? traverse(std::views::indices(faces.size()), searched) : failure(Cause::unsupported, std::string{unlisted});
}

auto expected_units(std::span<const Unit_search> searches) -> material_unit_totals {
    constexpr auto most = std::uint64_t{1U} << 18U;
    constexpr auto corners = 4U;
    const auto squares = [](const Unit_search& search) static { return (std::uint64_t{search.columns} + 2U) * (std::uint64_t{search.rows} + 2U); };
    const auto units = static_cast<std::uint32_t>(std::min(most, std::ranges::fold_left(searches | std::views::transform(squares), std::uint64_t{}, std::plus{})));
    return {.units = units, .corners = corners * units};
}

// --- [RESULTS]

auto earlier(const material_set_unit& left, const material_set_unit& right) -> bool {
    const auto address = [](const material_set_unit& unit) static { return std::tie(unit.region, unit.address[1], unit.address[0], unit.address[2], unit.element, unit.zone); };
    return address(left) < address(right);
}

auto arranged(std::span<const material_set_unit> units, std::span<const material_set_corner> corners) -> Set_units {
    Set_units made{.units = units | std::ranges::to<std::vector>()};
    std::ranges::sort(made.units, earlier);
    made.corners.reserve(corners.size());
    std::ranges::for_each(made.units, [&](material_set_unit& unit) {
        const auto first = static_cast<std::uint32_t>(made.corners.size());
        made.corners.append_range(corners.subspan(unit.first_corner, unit.corner_count));
        unit.first_corner = first;
    });
    return made;
}

auto cut_out(const Layout_record& record, const Set_units& whole, std::span<const material_unit_region> faces, const material_unit_measure& measure) -> std::expected<Set_units, Failure> {
    const auto box = std::array{measure.low.x, measure.low.y, measure.high.x, measure.high.y};
    const auto straight = [&] {
        const auto corner = [](float x, float y) static { return material_set_corner{.place = {x, y}, .bulge = 0.0F, .ring = 0U, .sawn = 0U, .joint = 0U}; };
        return std::vector{corner(box[0U], box[1U]), corner(box[2U], box[1U]), corner(box[2U], box[3U]), corner(box[0U], box[3U])};
    };
    const bool bounded = std::ranges::all_of(box, [](float limit) static { return std::isfinite(limit); });
    auto lines = record.edges.empty() && bounded ? lines_of(straight()) : lines_of(record.edges);
    const auto openings = std::ranges::stable_partition(lines, [](const cavc::Polyline<double>& line) static { return cavc::getArea(line) > 0.0; });
    const auto outlines = std::ranges::subrange{lines.begin(), openings.begin()};
    const auto corners_in = [&](const material_set_unit& unit) { return std::span{whole.corners}.subspan(unit.first_corner, unit.corner_count); };
    const auto zones = zone_lines(whole);
    const auto orders = zones | std::views::transform([](const Zone_line& held) static { return std::pair{held.zone, held.order}; }) | std::ranges::to<std::map>();
    const auto cut = [&](Set_units made, const material_set_unit& unit) -> std::expected<Set_units, Failure> {
        const auto& face = faces[unit.region];
        const auto corners = corners_in(unit);
        const bool front = depth_axis(face.facing) == 2U;
        const auto molded = molded_in(corners);
        const auto own = lines_of(molded);
        auto trimmed = std::ranges::fold_left(lines_of(corners.subspan(molded.size())), std::vector{Shape{.outline = own.front(), .holes = {own.begin() + 1, own.end()}}}, cut_along);
        const auto bounded_by = [&] {
            const auto clipped = [&](const cavc::Polyline<double>& line) { return cut_along(trimmed, line); };
            auto remaining = outlines | std::views::drop(1) | std::views::transform(clipped) | std::views::join | std::views::as_rvalue;
            auto pieces = outlines.empty() ? std::move(trimmed) : std::ranges::fold_left(remaining, clipped(outlines.front()), joined);
            return zoned(std::ranges::fold_left(openings, std::move(pieces), cut_along), unit, data::outcomes::find(orders, unit.zone).value_or(0U), zones);
        };
        auto shapes = front ? bounded_by() : std::move(trimmed);
        const auto held = [&](const Shape& shape) {
            constexpr auto inward = 0x1p-13;
            const auto extents = cavc::getExtents(shape.outline);
            const auto x = std::clamp(double{unit.middle.x}, extents.xMin, std::max(extents.xMin, extents.xMax - inward));
            const auto y = std::clamp(double{unit.middle.y}, extents.yMin, std::max(extents.yMin, extents.yMax - inward));
            return !front || (x >= double{face.low.x} && x < double{face.high.x} && y >= double{face.low.y} && y < double{face.high.y});
        };
        return data::outcomes::fold(std::views::enumerate(shapes | std::views::filter(held)), std::move(made), [&](Set_units next, auto&& entry) {
            auto& [piece, shape] = entry;
            const auto first = next.corners.size();
            const auto end = std::ranges::fold_left(shape.holes | std::views::transform(&cavc::Polyline<double>::size),
                std::saturating_add<std::size_t>(first, shape.outline.size()),
                [](std::size_t total, std::size_t count) static { return std::saturating_add(total, count); });
            const bool numbers = std::in_range<decltype(material_set_unit::piece)>(piece) && std::in_range<std::uint32_t>(next.units.size() + 1U) && std::in_range<std::uint32_t>(end)
                                 && std::in_range<decltype(material_set_corner::ring)>(shape.holes.size());
            const auto add = [&] {
                auto row = unit;
                row.first_corner = static_cast<std::uint32_t>(first);
                row.corner_count = static_cast<std::uint32_t>(end - first);
                row.piece = static_cast<std::uint32_t>(piece);
                append_corners(next.corners, shape, molded, own);
                next.units.push_back(row);
                return std::move(next);
            };
            return data::outcomes::require(numbers, [] static { return failure(Cause::unsupported, "the cuts of the layout leave more pieces, corners or holes than a list numbers"); }).transform(add);
        });
    };
    return data::outcomes::fold(whole.units | std::views::filter(std::not_fn(is_line)), Set_units{.zones = zones_of(whole)}, cut);
}

// --- [JOINTS]

auto joint_sides(const Set_units& found) -> std::vector<Joint_side> {
    std::vector<Joint_side> sides{};
    sides.reserve(found.corners.size());
    std::ranges::for_each(std::views::enumerate(found.units), [&](const auto& entry) {
        const auto& [number, unit] = entry;
        const auto outline = std::span{found.corners}.subspan(unit.first_corner, unit.corner_count);
        std::ranges::for_each(outline | std::views::chunk_by(same_ring), [&](std::span<const material_set_corner> ring) {
            const auto first = sides.size();
            const auto count = ring.size();
            sides.append_range(sides_of(ring) | std::views::transform([&](const auto& edge) {
                const auto& [index, from, to] = edge;
                const simd_double2 start{double{from.place.x}, double{from.place.y}};
                const simd_double2 chord = simd_double2{double{to.place.x}, double{to.place.y}} - start;
                const auto length = simd_length(chord);
                return Joint_side{
                    .from = start,
                    .along = chord / std::max(length, std::numeric_limits<double>::min()),
                    .length = length,
                    .bulge = double{from.bulge},
                    .unit = static_cast<std::size_t>(number),
                    .before = first + (index + count - 1U) % count,
                    .after = first + (index + 1U) % count,
                    .joint = from.joint
                };
            }));
        });
    });
    return sides;
}

auto repeated(const std::vector<Joint_side>& own, simd_double2 repeat) -> std::vector<Joint_side> {
    constexpr std::array<simd_double2, 5U> steps{{{0.0, 0.0}, {1.0, 0.0}, {0.0, 1.0}, {1.0, 1.0}, {1.0, -1.0}}};
    const auto stands = [&](simd_double2 step) { return (step.x == 0.0 || repeat.x > 0.0) && (step.y == 0.0 || repeat.y > 0.0); };
    const auto moved = [&](const auto& entry) {
        const auto& [copy, step] = entry;
        return own | std::views::transform([first = static_cast<std::size_t>(copy) * own.size(), shift = step * repeat](Joint_side side) {
            side.from += shift;
            side.before += first;
            side.after += first;
            return side;
        });
    };
    return std::views::enumerate(steps | std::views::filter(stands) | std::ranges::to<std::vector>()) | std::views::transform(moved) | std::views::join | std::ranges::to<std::vector>();
}

auto facing(std::span<const Joint_side> sides, std::size_t own, const Set_units& found, double widest) -> std::vector<Joint_pair> {
    constexpr auto touching = 1e-6;
    constexpr auto shortest = 1e-5;
    constexpr auto opposite = -0.9999;
    constexpr auto none_near = std::numeric_limits<double>::infinity();
    const auto reach = widest + touching;
    cavc::StaticSpatialIndex<double> index{sides.size()};
    const auto box = [](const Joint_side& side) static {
        const auto bowed = 0.5 * std::abs(side.bulge) * side.length;
        const simd_double2 low = simd_min(side.from, side.to()) - bowed;
        const simd_double2 high = simd_max(side.from, side.to()) + bowed;
        return std::pair{low, high};
    };
    const auto straight = [&](const Joint_side& side, const Joint_side& other) {
        const auto across = other.from - side.from;
        const auto end = simd_dot(across, side.along);
        return Joint_pair{
            .gap = simd_dot(side.along, other.along) < opposite ? simd_dot(across, side.outward()) : none_near, .low = std::max(end - other.length, 0.0), .high = std::min(end, side.length)
        };
    };
    const auto curved = [&](const Joint_side& side, const Joint_side& other) {
        constexpr auto rounding = 1e-5;
        const auto center = side.center();
        const simd_double2 spoke = side.from - center;
        const auto radius = simd_length(spoke);
        const auto way = std::copysign(1.0, side.bulge);
        const auto apart = [&](simd_double2 place) { return way * (simd_distance(place, center) - radius); };
        const simd_double2 toward = other.to() - center;
        const auto turned = way * std::atan2(spoke.x * toward.y - spoke.y * toward.x, simd_dot(spoke, toward));
        const auto half = 0.5 * other.swept();
        const auto middle = 0.5 * side.swept() + std::remainder(turned + half - 0.5 * side.swept(), 2.0 * std::numbers::pi);
        const auto first = apart(other.from);
        const auto last = apart(other.to());
        const auto gap = 0.5 * (first + last);
        return Joint_pair{
            .gap = std::abs(first - last) > rounding + 0.1 * widest ? none_near
                   : std::abs(gap) < rounding                       ? 0.0
                                                                    : gap,
            .low = radius * std::max(middle - half, 0.0),
            .high = radius * std::min(middle + half, side.swept())
        };
    };
    std::ranges::for_each(sides, [&](const Joint_side& side) {
        const auto [low, high] = box(side);
        index.add(low.x, low.y, high.x, high.y);
    });
    index.finish();
    std::vector<Joint_pair> pairs{};
    std::vector<std::size_t> stack{};
    std::ranges::for_each(std::views::indices(own), [&](std::size_t first) {
        const auto& side = sides[first];
        const auto [low, high] = box(side);
        const auto met = [&](std::size_t second) {
            const auto& other = sides[second];
            const bool level = side.bulge == 0.0 && other.bulge == 0.0;
            const bool faces =
                first < second && (side.unit != other.unit || second >= own) && found.units[side.unit].region == found.units[other.unit].region && (level || side.bulge * other.bulge < 0.0);
            const auto pair = !faces ? Joint_pair{.gap = none_near} : level ? straight(side, other) : curved(side, other);
            const bool stands = pair.gap >= -touching && pair.gap <= reach && pair.high - pair.low > shortest;
            pairs.append_range(std::views::repeat(Joint_pair{.first = first, .second = second, .gap = std::max(pair.gap, 0.0), .low = pair.low, .high = pair.high}, stands ? 1 : 0));
            return true;
        };
        index.visitQuery(low.x - reach, low.y - reach, high.x + reach, high.y + reach, met, stack);
    });
    return pairs;
}

auto crossing_of(const Joint_side& side, simd_double2 at, simd_double2 normal) -> double {
    const simd_double2 aside{-normal.y, normal.x};
    const double span = simd_dot(aside, side.along);
    const auto straight = [&] {
        const double along = simd_dot(aside, at - side.from) / span;
        return along >= 0.0 && along <= side.length ? simd_dot(side.from + side.along * along - at, normal) : std::numeric_limits<double>::infinity();
    };
    const auto curved = [&] {
        const auto center = side.center();
        const auto radius = simd_distance(center, side.from);
        const auto offset = simd_dot(aside, center - at);
        const auto reach = std::sqrt(std::max(0.0, radius * radius - offset * offset));
        const auto way = std::copysign(1.0, side.bulge);
        const auto distance = simd_dot(center - at, normal) + way * reach;
        return std::abs(offset) <= radius && way * simd_dot(at + distance * normal - side.from, side.outward()) >= 0.0 ? distance : std::numeric_limits<double>::infinity();
    };
    return side.bulge != 0.0 ? curved() : span > 0.0 ? straight() : std::numeric_limits<double>::infinity();
}

auto joints_of(const Unit_lists& lists, const Layout_record& record, simd_double2 repeat, double widest) -> std::vector<material_set_joint> {
    const auto& found = lists.nominal;
    const auto placed = lists.placed ? joint_sides(*lists.placed) : std::vector<Joint_side>{};
    const auto placed_unit = [&](const Joint_side& side) -> const material_set_unit& { return lists.faces().units[side.unit]; };
    const auto crossing = [&](std::size_t index, simd_double2 at, simd_double2 normal) {
        struct Hit {
            double distance;
            std::size_t unit;
        };
        const auto met = std::ranges::equal_range(placed, found.units[index], earlier, placed_unit);
        const auto nearest = [&](Hit held, const Joint_side& side) {
            const auto next = crossing_of(side, at, normal);
            return std::abs(next) < std::abs(held.distance) ? Hit{.distance = next, .unit = side.unit} : held;
        };
        return std::ranges::fold_left(met, Hit{.distance = std::numeric_limits<double>::infinity(), .unit = index}, nearest);
    };
    const auto own = joint_sides(found);
    auto sides = repeated(own, repeat);
    const auto pairs = own.empty() ? std::vector<Joint_pair>{} : facing(sides, own.size(), found, widest);
    std::ranges::for_each(pairs, [&](const Joint_pair& pair) {
        auto& other = sides[pair.second % own.size()];
        sides[pair.first].gap = std::min(sides[pair.first].gap, pair.gap);
        other.gap = std::min(other.gap, pair.gap);
    });
    std::ranges::for_each(std::views::iota(own.size(), sides.size()), [&](std::size_t copy) { sides[copy].gap = sides[copy % own.size()].gap; });
    const auto middle = [&](const Joint_pair& pair) {
        constexpr auto touching = 1e-6;
        const auto& side = sides[pair.first];
        const auto& other = sides[pair.second];
        const auto start = side.from + side.outward() * (0.5 * pair.gap);
        const auto turn = simd_dot(other.from - side.from, side.along);
        const auto rounded = [&] {
            const auto center = side.center();
            const simd_double2 spoke = side.from - center;
            const auto radius = simd_length(spoke);
            const auto way = std::copysign(1.0, side.bulge);
            const auto place = [&](double along) {
                const auto angle = way * along / radius;
                const simd_double2 turned{std::cos(angle) * spoke.x - std::sin(angle) * spoke.y, std::sin(angle) * spoke.x + std::cos(angle) * spoke.y};
                const simd_double2 point = center + turned * (1.0 + 0.5 * way * pair.gap / radius);
                return packed_float2{static_cast<float>(point.x), static_cast<float>(point.y)};
            };
            const auto past = [&](bool ends, std::size_t next, std::size_t beyond) {
                const auto gap = sides[ends ? next : beyond].gap;
                return std::isfinite(gap) ? 0.5 * gap : 0.0;
            };
            const auto low = pair.low - past(pair.low <= touching, side.before, other.after);
            const auto high = pair.high + past(pair.high >= radius * side.swept() - touching, side.after, other.before);
            return std::tuple{place(low), place(high), static_cast<float>(way * std::tan(0.25 * (high - low) / radius))};
        };
        const auto met = [&](double stated, std::initializer_list<std::pair<bool, std::size_t>> beside) {
            const auto met_by = [&](const std::pair<bool, std::size_t>& candidate) -> std::optional<double> {
                const auto& next = sides[candidate.second];
                const auto area = side.along.x * next.along.y - side.along.y * next.along.x;
                const auto toward = next.from + next.outward() * (0.5 * next.gap) - start;
                const auto found_at = (toward.x * next.along.y - toward.y * next.along.x) / area;
                const bool near = std::abs(found_at - stated) <= 4.0 * std::max({pair.gap, next.gap, touching});
                return candidate.first && std::isfinite(next.gap) && std::abs(area) > 1e-3 && near ? std::optional{found_at} : std::nullopt;
            };
            const auto crossings = beside | std::views::transform(met_by);
            const auto first = std::ranges::find_if(crossings, [](const std::optional<double>& held) static { return held.has_value(); });
            return first != std::ranges::end(crossings) ? **first : stated;
        };
        const auto straight = [&] {
            const auto low = met(pair.low, {{pair.low <= touching, side.before}, {pair.low <= turn - other.length + touching, other.after}});
            const auto high = met(pair.high, {{pair.high >= side.length - touching, side.after}, {pair.high >= turn - touching, other.before}});
            const auto place = [&](double at) {
                const auto point = start + side.along * at;
                return packed_float2{static_cast<float>(point.x), static_cast<float>(point.y)};
            };
            return std::tuple{place(low), place(high), 0.0F};
        };
        const auto [from, to, bulge] = side.bulge == 0.0 ? straight() : rounded();
        const auto entry = std::size_t{std::max(side.joint, other.joint)};
        const auto number = entry > 0U && entry <= record.joints.size() ? record.joints[entry - 1U] : 0U;
        const material_set_joint drawn{
            .joint_name = data::outcomes::find(record.names, number).value_or(nullptr),
            .from = from,
            .to = to,
            .bulge = bulge,
            .width = static_cast<float>(pair.gap),
            .joint = number,
            .region = found.units[side.unit].region,
            .units = {static_cast<std::uint32_t>(side.unit), static_cast<std::uint32_t>(other.unit)}
        };
        const auto laid = [&] -> std::optional<material_set_joint> {
            const auto offset = other.from - own[pair.second % own.size()].from;
            const auto center = [&](double share) {
                const auto along = pair.low + share * (pair.high - pair.low);
                const auto turned = [&] {
                    const auto spoke = side.from - side.center();
                    const auto way = std::copysign(1.0, side.bulge);
                    const auto angle = way * along / simd_length(spoke);
                    const simd_double2 radial{std::cos(angle) * spoke.x - std::sin(angle) * spoke.y, std::sin(angle) * spoke.x + std::cos(angle) * spoke.y};
                    return std::pair{side.center() + radial, simd_normalize(radial) * way};
                };
                const auto [at, normal] = side.bulge != 0.0 ? turned() : std::pair{side.from + along * side.along, side.outward()};
                const auto left = crossing(side.unit, at, normal);
                const auto right = crossing(other.unit, at + pair.gap * normal - offset, -normal);
                struct Section {
                    double shift;
                    double gap;
                    std::size_t first;
                    std::size_t second;
                };
                return Section{.shift = 0.5 * (left.distance - right.distance), .gap = pair.gap - left.distance - right.distance, .first = left.unit, .second = right.unit};
            };
            const auto mid = center(0.5);
            const auto shifted = [&](packed_float2 end, double share) {
                const auto near = center(share);
                const auto by = std::isfinite(near.gap) && near.first == mid.first && near.second == mid.second ? near.shift : mid.shift;
                const simd_double2 point{double{end.x}, double{end.y}};
                const auto normal = side.bulge == 0.0 ? side.outward() : std::copysign(1.0, side.bulge) * simd_normalize(point - side.center());
                const auto moved = point + by * normal;
                return packed_float2{static_cast<float>(moved.x), static_cast<float>(moved.y)};
            };
            const auto joined = [&] {
                auto joint = drawn;
                joint.units[0] = static_cast<std::uint32_t>(mid.first);
                joint.units[1] = static_cast<std::uint32_t>(mid.second);
                joint.width = static_cast<float>(std::max(0.0, mid.gap));
                joint.from = shifted(drawn.from, 0.125);
                joint.to = shifted(drawn.to, 0.875);
                return joint;
            };
            return std::isfinite(mid.gap) ? std::optional{joined()} : std::nullopt;
        };
        return lists.placed ? laid() : std::optional{drawn};
    };
    return pairs | std::views::transform(middle) | std::views::join | std::ranges::to<std::vector>();
}

// --- [STARTS]

auto bounds(const Set_units& found, std::size_t lane) -> Reach {
    const auto wider = [&](Reach held, const material_set_unit& unit) {
        const auto extent = extent_of(found, unit, lane);
        return unit.region == 0U ? Reach{.least = std::min(held.least, extent.least), .most = std::max(held.most, extent.most)} : held;
    };
    return std::ranges::fold_left(found.units, Reach{.least = none, .most = -none}, wider);
}

auto strayed(const Set_units& found, std::span<const material_unit_crossing> beyond) -> packed_float4 {
    constexpr auto touching = 0x1p-12F;
    const std::array outer{bounds(found, 0U), bounds(found, 1U)};
    const auto apart = [&](material_wall_edge edge) {
        const auto across = edge == material_wall_edge_left || edge == material_wall_edge_right ? 0UZ : 1UZ;
        const auto line = edge == material_wall_edge_left || edge == material_wall_edge_foot ? outer[across].least : outer[across].most;
        const auto nearest = [&](float place) {
            const auto distance = [&](const packed_float2& end) {
                const auto at = std::bit_cast<std::array<float, 2U>>(end);
                return std::abs(at[across] - line) <= touching ? std::abs(at[1UZ - across] - place) : none;
            };
            return std::ranges::fold_left(
                found.joints, none, [&](float held, const material_set_joint& joint) { return joint.region == 0U ? std::min({held, distance(joint.from), distance(joint.to)}) : held; });
        };
        return std::ranges::fold_left(beyond, 0.0F, [&](float held, const material_unit_crossing& crossing) { return crossing.edge == edge ? std::max(held, nearest(crossing.place)) : held; });
    };
    return {apart(material_wall_edge_left), apart(material_wall_edge_right), apart(material_wall_edge_foot), apart(material_wall_edge_head)};
}

auto start_of(const Set_units& found, const Unit_count& count, material_landing along, material_landing up, std::span<const material_unit_crossing> beyond) -> material_unit_start {
    const auto edges = [&](std::size_t lane) {
        constexpr auto near = 0x1p-12F;
        const auto [low, high] = bounds(found, lane);
        const auto extents = found.units | std::views::filter([](const material_set_unit& unit) static { return unit.region == 0U; }) | std::views::transform([&](const material_set_unit& unit) {
            return extent_of(found, unit, lane);
        }) | std::ranges::to<std::vector>();
        const auto least = [&](auto touches) {
            auto lengths = extents | std::views::filter(touches) | std::views::transform([](const Reach& extent) static { return extent.most - extent.least; });
            const auto shortest = std::ranges::fold_left(lengths, none, std::ranges::min);
            return std::isfinite(shortest) ? shortest : 0.0F;
        };
        return std::pair{least([low](const Reach& extent) { return extent.least <= low + near; }), least([high](const Reach& extent) { return extent.most >= high - near; })};
    };
    const auto [left, right] = edges(0U);
    const auto [foot, head] = edges(1U);
    return {
        .along = along,
        .up = up,
        .ends = {left, right, foot, head},
        .narrowest = count.narrowest,
        .cut = std::ranges::fold_left(count.tallies | std::views::transform(&material_unit_tally::cut), 0U, std::plus{}),
        .ordered = std::ranges::fold_left(count.orders | std::views::transform(&material_unit_order::count), 0U, std::plus{}),
        .strayed = strayed(found, beyond)
    };
}

auto write(const Layout_record& record, const Set_units& found, Unit_count count, material_unit_list& list) -> void {
    const auto name = [&](auto& row) {
        row.kind_name = data::outcomes::find(record.names, row.kind).value_or(nullptr);
        row.lot_name = data::outcomes::find(record.names, row.lot).value_or(nullptr);
    };
    std::ranges::for_each(count.tallies, name);
    std::ranges::for_each(count.orders, name);
    const auto fill = [](const auto& rows, auto* _Nullable into, std::size_t capacity, std::size_t& written) static {
        std::ranges::copy(rows | std::views::take(std::min(capacity, into != nullptr ? rows.size() : 0UZ)), data::outcomes::borrowed(into, capacity).begin());
        written = rows.size();
    };
    list.repeat = found.repeat;
    fill(found.units, list.units, list.unit_capacity, list.unit_count);
    fill(found.corners, list.corners, list.corner_capacity, list.corner_count);
    fill(count.tallies, list.tallies, list.tally_capacity, list.tally_count);
    fill(count.orders, list.orders, list.order_capacity, list.order_count);
    fill(found.joints, list.joints, list.joint_capacity, list.joint_count);
    const auto titled = [&](material_unit_zone zone) {
        zone.name = data::outcomes::find(record.names, zone.named).value_or(nullptr);
        return zone;
    };
    fill(found.zones | std::views::transform(titled), list.zones, list.zone_capacity, list.zone_count);
    const auto place = [](const material_set_unit& unit) static { return std::array{unit.address[0], unit.address[1], unit.address[2], static_cast<std::int32_t>(unit.zone)}; };
    const auto laid = found.units | std::views::transform(place) | std::ranges::to<std::set>();
    list.unplaced =
        static_cast<std::size_t>(std::ranges::count_if(record.choices, [&](const Address& at) { return !laid.contains(std::to_array(got<material_unit_choice>(record.made.at(at)).address)); }));
}

// --- [LISTING]

template <typename Item>
auto read(id<MTLBuffer> buffer [[clang::lifetimebound]], std::size_t count) -> std::span<const Item> {
    return data::outcomes::borrowed(static_cast<const Item*>(buffer.contents), count);
}

auto bound_layout(const Layout_record& layout, material_unit_site site) -> std::expected<Bound_layout, Failure> {
    const auto& queue = *layout.library.get().queue;
    const auto upload = [&](const auto& stage) { return with_made_lists(*stage.stage, stage.made, {}).and_then([&](const Record_bytes& record) { return uploaded(queue.memory(), record); }); };
    return upload(layout).and_then([&](const Uploaded& held) {
        const auto fire =
            site.fired != 0U && layout.firing ? upload(*layout.firing).transform([](const Uploaded& kiln) static { return kiln.buffer; }) : std::expected<id<MTLBuffer>, Failure>{held.buffer};
        return fire.transform([&](id<MTLBuffer> firing) {
            const auto picture = [&](const Picture_slot& slot) { return scheduling::filled(texture_of(got<field_picture_slot>(layout.made.at(slot.at)))); };
            return Bound_layout{
                .queue = queue,
                .kernels = layout.kernels,
                .record = {.buffer = held.buffer, .offset = held.offset(layout.at)},
                .firing = {.buffer = firing},
                .pictures = layout.made.pictures | std::views::transform(picture) | std::views::join | std::ranges::to<std::vector<id<MTLAllocation>>>(),
                .site = site,
            };
        });
    });
}

auto measured(const Bound_layout& layout) -> std::expected<material_unit_measure, Failure> {
    return scheduling::buffer(layout.queue.get().memory(), sizeof(material_unit_measure), MTLResourceStorageModeShared).and_then([&](id<MTLBuffer> found) {
        const auto pass = layout.pass("_measured", {.width = 1U, .height = 1U, .depth = 1U}, {found, layout.record.buffer}, Range{.buffer = found});
        return layout.run(std::span{&pass, 1UZ}).transform([&] { return read<material_unit_measure>(found, 1U).front(); });
    });
}

auto placed_units(const Bound_layout& layout, material_unit_totals found, id<MTLBuffer> units, id<MTLBuffer> corners, id<MTLBuffer> seats) -> std::expected<Set_units, Failure> {
    scheduling::Storing storing{.memory = layout.queue.get().memory()};
    const auto faces = storing.room<material_set_unit>(found.units, MTLResourceStorageModeShared);
    const auto points = storing.room<material_set_corner>(found.placed, MTLResourceStorageModeShared);
    return storing.outcome
        .and_then([&] {
            const auto pass = layout.pass("_placed",
                {.width = found.units, .height = 1U, .depth = 1U},
                {faces, points},
                Range{.buffer = units},
                Range{.buffer = corners},
                Range{.buffer = seats},
                Range{.buffer = faces},
                Range{.buffer = points},
                layout.firing);
            return layout.run(std::span{&pass, 1UZ});
        })
        .transform([&] { return arranged(read<material_set_unit>(faces, found.units), read<material_set_corner>(points, found.placed)); });
}

auto found_within(const Bound_layout& layout, std::span<const Unit_search> searches, material_unit_totals room) -> std::expected<std::expected<Unit_lists, material_unit_totals>, Failure> {
    scheduling::Storing storing{.memory = layout.queue.get().memory()};
    const bool laid = !searches.empty() && searches.front().window.state == material_unit_state_laid;
    const auto seats = storing.room<material_unit_seat>(laid ? room.units : 0U);
    const auto totals = storing.copy(std::array{material_unit_totals{}});
    const auto units = storing.room<material_set_unit>(room.units, MTLResourceStorageModeShared);
    const auto corners = storing.room<material_set_corner>(room.corners, MTLResourceStorageModeShared);
    const auto searched = [&](const Unit_search& search) {
        auto window = search.window;
        window.unit_capacity = room.units;
        window.corner_capacity = room.corners;
        return layout.pass("_listed",
            {.width = search.columns, .height = search.rows, .depth = 1U},
            {totals, units, corners, seats},
            bytes(window),
            Range{.buffer = totals},
            Range{.buffer = units},
            Range{.buffer = corners},
            Range{.buffer = seats});
    };
    auto passes = searches | std::views::filter([](const Unit_search& search) static { return search.columns > 0U && search.rows > 0U; }) | std::views::transform(searched);
    return storing.outcome.and_then([&] { return layout.run(passes | std::ranges::to<std::vector>()); }).and_then([&] -> std::expected<std::expected<Unit_lists, material_unit_totals>, Failure> {
        const auto found = read<material_unit_totals>(totals, 1U).front();
        const bool fits = found.units <= room.units && found.corners <= room.corners;
        const auto lists = [&](std::optional<Set_units> placed) {
            return std::expected<Unit_lists, material_unit_totals>{
                Unit_lists{.nominal = arranged(read<material_set_unit>(units, found.units), read<material_set_corner>(corners, found.corners)), .placed = std::move(placed)}
            };
        };
        const auto placed = [&] { return placed_units(layout, found, units, corners, seats).transform(lists); };
        return (found.failure & 1U) != 0U ? failure(Cause::unsupported, "the layout has more units, corners or copies of one zone than a list numbers")
               : found.failure != 0U      ? failure(Cause::diverged, "the layout could not reserve its unit or corner rows")
               : !fits                    ? std::expected<Unit_lists, material_unit_totals>{std::unexpected{found}}
               : laid && found.units > 0U ? placed()
                                          : lists(std::nullopt);
    });
}

auto set_out(const Layout_record& record, const material_unit_request& request, std::optional<const material_instance&> instance) -> std::expected<Unit_lists, Failure> {
    const bool fired = request.state == material_unit_state_laid && (record.firing || record.stage->name == glz::name_v<material_fired_clay>);
    return bound_layout(record,
        {.object = instance ? instance->object : 0U, .stretch = request.stretch, .tile = request.tile, .instance = instance ? instance->instance : 0U, .fired = static_cast<std::uint32_t>(fired)})
        .and_then([&](const Bound_layout& layout) {
            return measured(layout).and_then([&](const material_unit_measure& measure) {
                const auto regions = faces(record, request, measure);
                return searches(regions, measure, request.state).and_then([&](const std::vector<Unit_search>& stated) {
                    return found_within(layout, stated, expected_units(stated))
                        .and_then([&](std::expected<Unit_lists, material_unit_totals> found) {
                            return std::move(found).or_else([&](material_unit_totals needed) {
                                return found_within(layout, stated, needed).and_then([](std::expected<Unit_lists, material_unit_totals> whole) static {
                                    return std::move(whole).transform_error(
                                        [](material_unit_totals) static { return Failure{.cause = Cause::diverged, .message = "a layout listed more units than it had counted a moment before"}; });
                                });
                            });
                        })
                        .and_then([&](Unit_lists cut) {
                            const auto trim = [&](Set_units& units) { return cut_out(record, units, regions, measure).transform([&](Set_units made) { units = std::move(made); }); };
                            const auto trimmed = [&] { return trim(cut.nominal).and_then([&] { return data::outcomes::each(cut.placed, trim); }); };
                            return (measure.listing == material_unit_listing_loose ? trimmed() : std::expected<void, Failure>{}).transform([&] { return std::move(cut); });
                        })
                        .transform([&](Unit_lists cut) {
                            auto& faces_cut = cut.placed ? *cut.placed : cut.nominal;
                            faces_cut.repeat = measure.repeat;
                            const bool once = request.region_count == 0U && record.edges.empty();
                            const auto across = [&](float limit, float repeat) { return once && !std::isfinite(limit) ? double{repeat} : 0.0; };
                            const simd_double2 repeat{across(measure.low.x, measure.repeat.x), across(measure.low.y, measure.repeat.y)};
                            faces_cut.joints = joints_of(cut, record, repeat, double{measure.widest});
                            return cut;
                        });
                });
            });
        });
}

auto prepared(const material_design& design, std::optional<const material_instance&> instance, const material_unit_request& request) -> std::expected<Layout_record, Failure> {
    const auto given = instance ? data::outcomes::borrowed(instance->given, instance->given_count) : std::span<const material_node>{};
    return on_device(design.library).and_then([&](const Library& library) -> std::expected<Layout_record, Failure> {
        return instance && given.size() != instance->given_count          ? failure(Cause::invalid, "the instance counts records it does not hold")
               : request.region_count != 0U && request.regions == nullptr ? failure(Cause::invalid, "the layout counts regions it does not hold")
                                                                          : layout_record(design, given, instance ? instance->object : 0U, request.node, library);
    });
}

}

// --- [INTERFACE]

extern "C" auto material_design_units_read(
    const material_design* design, const material_instance* _Nullable instance, const material_unit_request* request, material_unit_list* list, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] -> std::expected<void, Failure> {
        const auto stated = data::outcomes::borrowed(instance);
        return prepared(*design, stated, *request).and_then([&](const Layout_record& record) {
            return set_out(record, *request, stated).transform([&](const Unit_lists& found) { write(record, found.faces(), counted(found, record.molded, request->saw), *list); });
        });
    });
}

extern "C" auto material_design_starts_read(const material_design* design,
    const material_instance* _Nullable instance,
    const material_unit_request* request,
    material_unit_start* _Nullable starts,
    size_t capacity,
    size_t* count,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] -> std::expected<void, Failure> {
        constexpr std::array landings{material_landing_ends, material_landing_joint, material_landing_middle};
        const auto stated = data::outcomes::borrowed(instance);
        const auto measured = [&](const Layout_record& record) {
            const auto beside = [&](material_landing up) { return landings | std::views::transform([up](material_landing along) { return std::pair{up, along}; }); };
            return data::outcomes::traverse(landings | std::views::transform(beside) | std::views::join, [&](const auto& landing) {
                const auto [up, along] = landing;
                return set_out(landed(record, along, up), *request, stated).transform([&](const Unit_lists& found) {
                    return start_of(found.faces(), counted(found, record.molded, request->saw), along, up, data::outcomes::borrowed(request->beyond, request->beyond_count));
                });
            });
        };
        const auto walled = [&](const Layout_record& record) {
            return request->beyond_count != 0U && request->beyond == nullptr ? failure(Cause::invalid, "the layout counts crossings it does not hold")
                   : !record.objects.empty()                                 ? measured(record)
                                                                             : failure(Cause::invalid, "a layout starts somewhere only on a wall, and the instance gives none");
        };
        const auto give = [&](const std::vector<material_unit_start>& found) {
            std::ranges::copy(found | std::views::take(starts != nullptr ? capacity : 0UZ), data::outcomes::borrowed(starts, capacity).begin());
            *count = found.size();
        };
        return prepared(*design, stated, *request).and_then(walled).transform(give);
    });
}

}

#pragma clang assume_nonnull end
