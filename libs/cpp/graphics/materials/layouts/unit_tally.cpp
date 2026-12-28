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

#include "graphics/shading/primitives.h"
#include "unit_list.h"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Extent {
    float length;
    float height;
    float area;
};

struct Sawing {
    float length;
    std::uint32_t strips;
};

struct Item {
    std::uint32_t lot;
    std::uint32_t kind;
    std::array<float, 3U> stock;
    Sawing sawing;
};

struct Stock {
    std::multiset<float> rooms{};
    std::uint32_t opened{};
};

struct Share {
    material_unit_tally tally;
    float length;
    float height;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTLINES]

auto segment(float chord, float bulge) -> float {
    constexpr auto flat = 0.002F;
    const auto curved = [&] {
        const auto radius = 0.25F * chord * (1.0F + bulge * bulge) / std::abs(bulge);
        const auto turn = 4.0F * std::atan(bulge);
        return 0.5F * radius * radius * (turn - std::sin(turn));
    };
    return std::abs(bulge) > flat ? curved() : chord * chord * bulge / 3.0F;
}

auto measured(const material_set_unit& unit, std::span<const material_set_corner> corners) -> Extent {
    const auto outline = corners.subspan(unit.first_corner, unit.corner_count);
    const auto spanned = [&](float x, float y) {
        const auto [least, most] = std::ranges::minmax(outline | std::views::transform([=](const material_set_corner& corner) { return corner.place.x * x + corner.place.y * y; }));
        return most - least;
    };
    const auto enclosed = [](auto&& ring) static {
        const auto swept = [](float held, const auto& side) static {
            const material_set_corner& from = std::get<0>(side);
            const material_set_corner& to = std::get<1>(side);
            const auto chord = std::hypot(to.place.x - from.place.x, to.place.y - from.place.y);
            return held + 0.5F * (from.place.x * to.place.y - from.place.y * to.place.x) + segment(chord, from.bulge);
        };
        return std::ranges::fold_left(std::views::zip(ring, std::views::concat(ring | std::views::drop(1), ring | std::views::take(1))), 0.0F, swept);
    };
    const auto rings = outline | std::views::chunk_by([](const material_set_corner& a, const material_set_corner& b) static { return a.ring == b.ring; });
    return outline.empty() ? Extent{.length = unit.size.x, .height = unit.size.y, .area = unit.size.x * unit.size.y}
                           : Extent{
                                 .length = spanned(unit.along.x, unit.along.y),
                                 .height = spanned(-unit.along.y, unit.along.x),
                                 .area = std::ranges::fold_left(rings | std::views::transform(enclosed), 0.0F, std::plus{})
                             };
}

// --- [ORDERS]

constexpr auto fit = 1.001F;

auto held_across(float side, float stock, float saw) -> std::uint32_t {
    constexpr auto most = 4096.0F;
    const auto times = side > 0.0F ? std::floor((fit * stock + saw) / (side + saw)) : 1.0F;
    return side > fit * stock ? 0U : static_cast<std::uint32_t>(std::clamp(times, 1.0F, most));
}

auto sawn(const std::array<float, 3U>& sides, const std::array<float, 3U>& stock, float saw) -> std::optional<Sawing> {
    constexpr std::array<std::array<std::size_t, 3U>, 6U> turns{{{0U, 1U, 2U}, {0U, 2U, 1U}, {1U, 0U, 2U}, {1U, 2U, 0U}, {2U, 0U, 1U}, {2U, 1U, 0U}}};
    const auto cost = [=](const Sawing& held) { return (held.length + saw) / static_cast<float>(held.strips); };
    return std::ranges::fold_left(turns, std::optional<Sawing>{}, [&](const std::optional<Sawing>& best, const std::array<std::size_t, 3U>& turn) {
        const auto [along, over, through] = turn;
        const auto strips = held_across(sides[over], stock[1U], saw) * held_across(sides[through], stock[2U], saw);
        const Sawing next{.length = sides[along], .strips = strips};
        return sides[along] <= fit * stock[0U] && strips > 0U && (!best || cost(next) < cost(*best)) ? std::optional{next} : best;
    });
}

auto opened(auto&& items, float saw) -> std::uint32_t {
    const auto whole = fit * std::ranges::begin(items)->stock[0U] + saw;
    return std::ranges::fold_left(items, Stock{}, [&](Stock held, const Item& item) {
        const auto taken = item.sawing.length + saw;
        const auto found = held.rooms.lower_bound(taken);
        const bool reused = found != held.rooms.end();
        const auto left = (reused ? held.rooms.extract(found).value() : whole) - taken;
        held.opened += reused ? 0U : 1U;
        held.rooms.insert_range(std::views::repeat(left, left > saw ? 1 : 0));
        return held;
    }).opened;
}

auto ordered(std::vector<Item> items, float saw) -> std::vector<material_unit_order> {
    const auto bought = [](const Item& item) static { return std::tuple{item.lot, item.kind}; };
    std::ranges::sort(items, {}, [&](const Item& item) { return std::tuple_cat(bought(item), std::tuple{item.sawing.strips, -item.sawing.length}); });
    const auto units = [&](std::uint32_t held, auto&& strips) {
        const auto each = std::ranges::begin(strips)->sawing.strips;
        return held + (opened(strips, saw) + each - 1U) / each;
    };
    const auto order = [&](auto&& rows) {
        const auto& first = *std::ranges::begin(rows);
        const auto alike = [](const Item& a, const Item& b) static { return a.sawing.strips == b.sawing.strips; };
        return material_unit_order{
            .lot_name = nullptr,
            .kind_name = nullptr,
            .size = {first.stock[0U], first.stock[1U], first.stock[2U]},
            .kind = first.kind,
            .lot = first.lot,
            .count = std::ranges::fold_left(rows | std::views::chunk_by(alike), 0U, units)
        };
    };
    return items | std::views::chunk_by([&](const Item& a, const Item& b) { return bought(a) == bought(b); }) | std::views::transform(order) | std::ranges::to<std::vector>();
}

}

auto counted(std::span<const material_set_unit> units, std::span<const material_set_corner> corners, float saw) -> Unit_count {
    constexpr auto none = std::numeric_limits<float>::infinity();
    const auto batch = [](const material_set_unit& unit) static { return std::tuple{unit.kind, unit.lot}; };
    const auto sorted = [&] {
        auto held = std::ranges::to<std::vector<std::reference_wrapper<const material_set_unit>>>(units);
        std::ranges::sort(held, {}, [&](const material_set_unit& unit) { return std::tuple_cat(batch(unit), std::tuple{unit.element, unit.piece, -unit.size.x}); });
        return held;
    }();
    const auto of_unit = std::views::chunk_by([](const material_set_unit& a, const material_set_unit& b) static { return a.element == b.element; });
    const auto of_piece = std::views::chunk_by([](const material_set_unit& a, const material_set_unit& b) static { return a.piece == b.piece; });
    const auto counted_in = [&](Share held, auto&& faces) {
        const auto pieces = static_cast<std::uint32_t>(std::ranges::distance(faces | of_piece));
        const auto cut = std::ranges::any_of(faces, [&](const material_set_unit& face) {
            return std::ranges::any_of(corners.subspan(face.first_corner, face.corner_count), [](const material_set_corner& corner) static { return corner.sawn != 0U; });
        });
        const auto extent = measured(*std::ranges::begin(faces), corners);
        held.tally.whole += cut ? 0U : 1U;
        held.tally.cut += cut ? pieces : 0U;
        held.tally.area += std::ranges::fold_left(faces | std::views::transform([&](const material_set_unit& face) { return measured(face, corners).area; }), 0.0F, std::plus{});
        held.length = cut ? std::min(held.length, extent.length) : held.length;
        held.height = cut ? std::min(held.height, extent.height) : held.height;
        return held;
    };
    const auto shared = [&](auto&& rows) {
        const material_set_unit& unit = *std::ranges::begin(rows);
        const Share none_yet{
            .tally = {.kind_name = nullptr, .lot_name = nullptr, .kind = unit.kind, .lot = unit.lot, .whole = 0U, .cut = 0U, .area = 0.0F, .reserved = 0U}, .length = none, .height = none
        };
        return std::ranges::fold_left(rows | of_unit, none_yet, counted_in);
    };
    const auto bought = [&](auto&& faces) {
        const material_set_unit& unit = *std::ranges::begin(faces);
        const auto extent = measured(unit, corners);
        const bool parted = std::ranges::any_of(faces, [&](const material_set_unit& face) { return face.piece != unit.piece; });
        const std::array sides{parted ? unit.size.x : extent.length, parted ? unit.size.y : extent.height, unit.depth};
        const auto longest_first = [](std::array<float, 3U> held) static {
            std::ranges::sort(held, std::ranges::greater{});
            return held;
        };
        const auto stock = longest_first({unit.stock.x, unit.stock.y, unit.stock.z});
        const auto own = longest_first({unit.size.x, unit.size.y, unit.depth});
        const auto from_stock = stock[0U] > 0.0F ? sawn({unit.size.x, unit.size.y, unit.depth}, stock, saw).and_then([&](const Sawing&) { return sawn(sides, stock, saw); }) : std::nullopt;
        const Item whole{.lot = unit.lot, .kind = unit.kind, .stock = own, .sawing = sawn(sides, own, saw).value_or(Sawing{.length = own[0U], .strips = 1U})};
        return from_stock.transform([&](const Sawing& held) { return Item{.lot = unit.lot, .kind = 0U, .stock = stock, .sawing = held}; }).value_or(whole);
    };
    const auto shares =
        sorted | std::views::chunk_by([&](const material_set_unit& a, const material_set_unit& b) { return batch(a) == batch(b); }) | std::views::transform(shared) | std::ranges::to<std::vector>();
    const auto least = [&](auto member) {
        const auto found = std::ranges::fold_left(shares | std::views::transform(member), none, [](float a, float b) static { return std::min(a, b); });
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
