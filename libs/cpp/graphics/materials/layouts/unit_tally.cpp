#include "unit_tally.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <tuple>
#include <vector>

#include "graphics/materials/unit_lists.h"
#include "graphics/shading/primitives.h"
#include "unit_list.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Side {
    float x;
    float y;
    float across;
    float up;
    float bulge;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto none = std::numeric_limits<float>::infinity();

// --- [OUTLINES]

constexpr auto flat = 0.002F;

auto segment(float chord, float bulge) -> float {
    const auto curved = [&] {
        const auto radius = 0.25F * chord * (1.0F + bulge * bulge) / std::abs(bulge);
        const auto turn = 4.0F * std::atan(bulge);
        return 0.5F * radius * radius * (turn - std::sin(turn));
    };
    return std::abs(bulge) > flat ? curved() : chord * chord * bulge / 3.0F;
}

auto sides_of(std::span<const material_set_corner> outline) -> std::vector<Side> {
    const auto joined = [&](auto&& ring) {
        return std::views::zip_transform(
            [&](const material_set_corner& from, const material_set_corner& to) {
                const auto& origin = outline.front().place;
                return Side{.x = from.place.x - origin.x, .y = from.place.y - origin.y, .across = to.place.x - from.place.x, .up = to.place.y - from.place.y, .bulge = from.bulge};
            },
            ring,
            std::views::concat(ring | std::views::drop(1), ring | std::views::take(1)));
    };
    std::vector<Side> sides{};
    std::ranges::for_each(
        outline | std::views::chunk_by([](const material_set_corner& a, const material_set_corner& b) static { return a.ring == b.ring; }), [&](auto&& ring) { sides.append_range(joined(ring)); });
    return sides;
}

auto measured(const material_set_unit& unit, std::span<const material_set_corner> corners) -> Extent {
    const auto sides = sides_of(corners.subspan(unit.first_corner, unit.corner_count));
    const auto reach = [&](float x, float y) {
        return std::ranges::fold_left(sides, -none, [=](float held, const Side& side) {
            const auto start = side.x * x + side.y * y;
            const auto chord = std::hypot(side.across, side.up);
            const auto facing = side.up * x - side.across * y;
            const auto square = side.bulge * side.bulge;
            const auto round = [&] { return start + 0.5F * (side.across * x + side.up * y + side.bulge * facing) + 0.25F * (1.0F + square) / side.bulge * (chord - facing); };
            return std::max(held, side.bulge > flat && facing * (1.0F + square) >= chord * (1.0F - square) ? round() : start);
        });
    };
    const auto spanned = [&](float x, float y) { return reach(x, y) + reach(-x, -y); };
    const auto swept = [](float held, const Side& side) static { return held + 0.5F * (side.x * side.up - side.y * side.across) + segment(std::hypot(side.across, side.up), side.bulge); };
    return sides.empty() ? Extent{.length = unit.size.x, .height = unit.size.y, .area = unit.size.x * unit.size.y}
                         : Extent{.length = spanned(unit.along.x, unit.along.y), .height = spanned(-unit.along.y, unit.along.x), .area = std::ranges::fold_left(sides, 0.0F, swept)};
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
        const auto alike = [](const Item& a, const Item& b) static { return a.sawing.layers == b.sawing.layers; };
        return material_unit_order{
            .lot_name = nullptr,
            .kind_name = nullptr,
            .size = {first.stock[0U], first.stock[1U], first.stock[2U]},
            .kind = first.kind,
            .lot = first.lot,
            .count = std::ranges::fold_left(rows | std::views::chunk_by(alike), 0U, units)
        };
    };
    return items | std::views::chunk_by([&](const Item& a, const Item& b) { return product(a) == product(b); }) | std::views::transform(order) | std::ranges::to<std::vector>();
}

}

auto counted(std::span<const material_set_unit> units, std::span<const material_set_corner> corners, float saw) -> Unit_count {
    const auto batch = [](const material_set_unit& unit) static { return std::tuple{unit.kind, unit.lot}; };
    const auto named = [](const material_set_unit& unit) static { return std::tuple{unit.element, unit.address[0], unit.address[1], unit.address[2]}; };
    const auto sorted = [&] {
        auto held = std::ranges::to<std::vector<std::reference_wrapper<const material_set_unit>>>(units);
        std::ranges::sort(held, {}, [&](const material_set_unit& unit) { return std::tuple_cat(batch(unit), named(unit), std::tuple{unit.piece, -unit.size.x}); });
        return held;
    }();
    const auto of_unit = std::views::chunk_by([&](const material_set_unit& a, const material_set_unit& b) { return named(a) == named(b); });
    const auto of_piece = std::views::chunk_by([](const material_set_unit& a, const material_set_unit& b) static { return a.piece == b.piece; });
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
    const auto lengths = lengths_bought(
        units | std::views::transform([](const material_set_unit& unit) static { return std::array{unit.size.x, unit.size.y, unit.depth}; }) | std::views::join | std::ranges::to<std::vector>());
    const auto nominal = [&](float side) { return *std::ranges::prev(std::ranges::upper_bound(lengths, side, std::ranges::greater{})); };
    const auto bought = [&](auto&& faces) {
        const material_set_unit& unit = *std::ranges::begin(faces);
        const auto left = extent(unit);
        const bool parted = std::ranges::any_of(faces, [&](const material_set_unit& face) { return face.piece != unit.piece; });
        const std::array whole{unit.size.x, unit.size.y, unit.depth};
        const std::array sides{parted ? whole[0U] : left.length, parted ? whole[1U] : left.height, unit.piece_depth};
        const auto stock = longest_first({unit.stock.x, unit.stock.y, unit.stock.z});
        const auto own = longest_first({nominal(whole[0U]), nominal(whole[1U]), nominal(whole[2U])});
        const auto from_stock = stock[0U] > 0.0F ? sawn(whole, stock, saw).and_then([&](const Sawing&) { return sawn(sides, stock, saw); }) : std::nullopt;
        const auto from_own = [&] { return sawn(sides, own, saw).value_or(Sawing{.length = own[0U], .width = own[1U], .layers = 1U}); };
        return from_stock ? Item{.lot = unit.lot, .kind = 0U, .stock = stock, .sawing = *from_stock} : Item{.lot = unit.lot, .kind = unit.kind, .stock = own, .sawing = from_own()};
    };
    const auto shares =
        sorted | std::views::chunk_by([&](const material_set_unit& a, const material_set_unit& b) { return batch(a) == batch(b); }) | std::views::transform(shared) | std::ranges::to<std::vector>();
    const auto least = [&](float Share::* side) {
        const auto found = std::ranges::fold_left(shares | std::views::transform(side), none, std::ranges::min);
        return std::isfinite(found) ? found : 0.0F;
    };
    return {
        .tallies = shares | std::views::transform(&Share::tally) | std::ranges::to<std::vector>(),
        .orders = ordered(sorted | of_unit | std::views::transform(bought) | std::ranges::to<std::vector>(), saw),
        .narrowest = {least(&Share::length), least(&Share::height)}
    };
}

}

#pragma clang assume_nonnull end
