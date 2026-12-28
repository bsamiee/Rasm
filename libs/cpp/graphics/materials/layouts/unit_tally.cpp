#include "unit_tally.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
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

struct Pairing {
    std::size_t first;
    std::size_t last;
    std::uint32_t units;
};

struct Share {
    material_unit_tally tally;
    std::vector<float> offcuts;
    float stock;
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
    const auto enclosed = [&](float held, std::size_t index) {
        const auto& from = outline[index];
        const auto& to = outline[(index + 1U) % outline.size()];
        const auto chord = std::hypot(to.place.x - from.place.x, to.place.y - from.place.y);
        return held + 0.5F * (from.place.x * to.place.y - from.place.y * to.place.x) + segment(chord, from.bulge);
    };
    return outline.empty()
               ? Extent{.length = unit.size.x, .height = unit.size.y, .area = unit.size.x * unit.size.y}
               : Extent{
                     .length = spanned(unit.along.x, unit.along.y), .height = spanned(-unit.along.y, unit.along.x), .area = std::ranges::fold_left(std::views::indices(outline.size()), 0.0F, enclosed)
                 };
}

// --- [ORDERS]

auto paired(std::vector<float> lengths, float stock, float saw) -> std::uint32_t {
    std::ranges::sort(lengths);
    const auto taken = [&](Pairing held, std::size_t) {
        const auto fits = held.first + 1U < held.last && lengths[held.first] + lengths[held.last - 1U] + saw <= stock;
        return held.first < held.last ? Pairing{.first = held.first + static_cast<std::size_t>(fits), .last = held.last - 1U, .units = held.units + 1U} : held;
    };
    return std::ranges::fold_left(std::views::indices(lengths.size()), Pairing{.first = 0U, .last = lengths.size(), .units = 0U}, taken).units;
}

}

auto counted(std::span<const material_set_unit> units, std::span<const material_set_corner> corners, float saw) -> Unit_count {
    constexpr auto uncut = 0.999F;
    constexpr auto none = std::numeric_limits<float>::infinity();
    const auto batch = [](const material_set_unit& unit) static { return std::tuple{unit.kind, unit.lot}; };
    const auto sorted = [&] {
        auto held = std::ranges::to<std::vector<std::reference_wrapper<const material_set_unit>>>(units);
        std::ranges::sort(held, {}, [&](const material_set_unit& unit) { return std::tuple_cat(batch(unit), std::tuple{unit.element, unit.piece, -unit.size.x}); });
        return held;
    }();
    const auto added = [&](Share held, auto&& faces) {
        const material_set_unit& unit = *std::ranges::begin(faces);
        const auto pieces =
            static_cast<std::uint32_t>(std::ranges::distance(faces | std::views::chunk_by([](const material_set_unit& a, const material_set_unit& b) static { return a.piece == b.piece; })));
        const auto cut = std::ranges::any_of(faces, [](const material_set_unit& face) static { return face.sawn != 0U; });
        const auto extent = measured(unit, corners);
        const auto offcut = cut && pieces == 1U && extent.height >= uncut * unit.size.y;
        held.tally.whole += cut ? 0U : 1U;
        held.tally.cut += cut ? pieces : 0U;
        held.tally.ordered += offcut ? 0U : 1U;
        held.tally.area += std::ranges::fold_left(faces | std::views::transform([&](const material_set_unit& face) { return measured(face, corners).area; }), 0.0F, std::plus{});
        held.stock = std::min(held.stock, unit.size.x);
        held.length = cut ? std::min(held.length, extent.length) : held.length;
        held.height = cut ? std::min(held.height, extent.height) : held.height;
        held.offcuts.append_range(std::views::repeat(extent.length, offcut ? 1 : 0));
        return held;
    };
    const auto shared = [&](auto&& rows) {
        const material_set_unit& unit = *std::ranges::begin(rows);
        auto share = std::ranges::fold_left(rows | std::views::chunk_by([](const material_set_unit& a, const material_set_unit& b) static { return a.element == b.element; }),
            Share{.tally = {.kind = unit.kind, .lot = unit.lot, .whole = 0U, .cut = 0U, .ordered = 0U, .area = 0.0F}, .offcuts = {}, .stock = none, .length = none, .height = none},
            added);
        share.tally.ordered += paired(share.offcuts, share.stock, saw);
        return share;
    };
    const auto shares =
        sorted | std::views::chunk_by([&](const material_set_unit& a, const material_set_unit& b) { return batch(a) == batch(b); }) | std::views::transform(shared) | std::ranges::to<std::vector>();
    const auto least = [&](auto member) {
        const auto found = std::ranges::fold_left(shares | std::views::transform(member), none, [](float a, float b) static { return std::min(a, b); });
        return std::isfinite(found) ? found : 0.0F;
    };
    return {.tallies = shares | std::views::transform(&Share::tally) | std::ranges::to<std::vector>(), .narrowest = {least(&Share::length), least(&Share::height)}};
}

}

#pragma clang assume_nonnull end
