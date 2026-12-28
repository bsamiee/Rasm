#include "pages.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <iterator>
#include <ranges>
#include <utility>

#pragma clang unsafe_buffer_usage begin

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto rounding = 1.0e-6;

// --- [TYPES] ---------------------------------------------------------------------------

struct Run {
    std::uint32_t first;
    std::uint32_t last;

    auto count() const -> std::uint32_t { return last - first + 1U; }
};

struct Level_axis {
    float texel;
    std::uint32_t pages;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto axis_of(double size, double wanted, bool repeats) -> Level_axis {
    const auto texels = std::max(repeats ? std::round(size / wanted) : std::ceil(size / wanted - rounding), 1.0);
    return {.texel = static_cast<float>(repeats ? size / texels : wanted), .pages = static_cast<std::uint32_t>(std::ceil(texels / static_cast<double>(material_page_side)))};
}

auto level_of(const material_domain& domain, std::uint32_t level, std::uint32_t before) -> Material_level {
    const auto finest = static_cast<double>(domain.placement.texel);
    const auto wanted = std::ldexp(finest, static_cast<int>(level));
    const auto across = axis_of(finest * domain.width, wanted, domain.across == metal_wrap_mode_code_periodic);
    const auto down = axis_of(finest * domain.height, wanted, domain.down == metal_wrap_mode_code_periodic);
    return {.texel = {across.texel, down.texel}, .pages = {.x = across.pages, .y = down.pages}, .before = before, .reserved = 0U};
}

auto run_over(std::uint32_t page, float texel, float size, float wanted, std::uint32_t pages) -> Run {
    const auto side = static_cast<double>(material_page_side) * static_cast<double>(texel);
    const auto broad = static_cast<double>(material_page_side) * static_cast<double>(wanted);
    const auto start = std::floor(page * side / broad + rounding);
    const auto stop = std::ceil(std::min((page + 1.0) * side, static_cast<double>(size)) / broad - rounding) - 1.0;
    const auto within = [&](double at) { return static_cast<std::uint32_t>(std::clamp(at, 0.0, pages - 1.0)); };
    return {.first = within(start), .last = within(std::max(start, stop))};
}

}

// --- [LEVELS]

Page_levels::Page_levels(const material_domain& domain) {
    const auto& [origin, texel, turn] = domain.placement;
    const auto length = std::sqrt(turn.x * turn.x + turn.y * turn.y + turn.z * turn.z + turn.w * turn.w);
    const auto levels = std::ranges::fold_left(std::views::indices(std::uint32_t{material_page_levels}), std::vector<Material_level>{}, [&](std::vector<Material_level> held, std::uint32_t level) {
        const auto before = held.empty() ? 0U : held.back().before + held.back().pages.x * held.back().pages.y;
        const bool whole = !held.empty() && held.back().pages.x == 1U && held.back().pages.y == 1U;
        held.insert(held.end(), whole ? 0U : 1U, level_of(domain, level, before));
        return held;
    });
    const auto& last = levels.back();
    table = {
        .turn = length > 0.0F ? metal_packed_quaternion{turn.x / length, turn.y / length, turn.z / length, turn.w / length} : metal_packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F},
        .origin = origin,
        .texel = texel,
        .size = {texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)},
        .across = domain.across,
        .down = domain.down,
        .levels = static_cast<std::uint32_t>(levels.size()),
        .columns = 32U,
        .count = last.before + last.pages.x * last.pages.y,
        .bias = usual_bias,
        .closing = {0.0F, 0.0F},
        .level = {}
    };
    std::ranges::copy(levels, std::begin(table.level));
}

auto Page_levels::closes() const -> bool {
    const auto& last = table.level[table.levels - 1U];
    return last.pages.x == 1U && last.pages.y == 1U;
}

// --- [PAGES]

auto Page_levels::page_of(std::uint32_t key) const -> Page {
    const auto number = key - 1U;
    const auto within = number % table.count;
    const auto levels = std::span{table.level}.first(table.levels);
    const auto finer = std::ranges::upper_bound(levels, within, {}, &Material_level::before) - levels.begin() - 1;
    const auto& level = levels[static_cast<std::size_t>(finer)];
    return {.object = number / table.count, .level = static_cast<std::uint32_t>(finer), .x = (within - level.before) % level.pages.x, .y = (within - level.before) / level.pages.x};
}

auto Page_levels::covering(const Page& page, std::uint32_t level) const -> std::vector<Page> {
    const auto& own = table.level[page.level];
    const auto& wanted = table.level[level];
    const auto across = run_over(page.x, own.texel.x, table.size.x, wanted.texel.x, wanted.pages.x);
    const auto down = run_over(page.y, own.texel.y, table.size.y, wanted.texel.y, wanted.pages.y);
    return std::views::indices(across.count() * down.count()) | std::views::transform([&](std::uint32_t index) {
        return Page{.object = page.object, .level = level, .x = across.first + index % across.count(), .y = down.first + index / across.count()};
    }) | std::ranges::to<std::vector>();
}

auto Page_levels::closing(const Page& page) const -> std::uint32_t {
    const auto meets = [](std::uint32_t at, float texel, float size, float strip) static {
        const auto first = (static_cast<float>(at) * material_page_side - material_page_border) * texel;
        return strip > 0.0F && (first < strip || first + material_page_slot * texel > size);
    };
    const auto& texel = table.level[page.level].texel;
    return static_cast<std::uint32_t>(meets(page.x, texel.x, table.size.x, table.closing.x)) | static_cast<std::uint32_t>(meets(page.y, texel.y, table.size.y, table.closing.y)) << 1U;
}

auto Page_levels::needed(std::span<const Page> seen, std::uint32_t bias) const -> std::set<Page> {
    const auto top = table.levels - 1U;
    const auto coarser = [&](std::set<Page> held, const Page& page, std::uint32_t level) {
        held.insert_range(level > page.level ? covering(page, level) : std::vector{page});
        return held;
    };
    const auto shown = std::ranges::fold_left(seen, std::set<Page>{}, [&](std::set<Page> held, const Page& page) { return coarser(std::move(held), page, std::min(page.level + bias, top)); });
    return std::ranges::fold_left(std::views::indices(top), shown, [&](std::set<Page> held, std::uint32_t level) {
        const auto own = held | std::views::filter([=](const Page& page) { return page.level == level; }) | std::ranges::to<std::vector>();
        return std::ranges::fold_left(own, std::move(held), [&](std::set<Page> joined, const Page& page) { return coarser(std::move(joined), page, level + 1U); });
    });
}

auto page_record(const Page_levels& levels, const Page& page, std::uint32_t entry, std::uint32_t slot) -> Material_page {
    const auto columns = levels.table.columns;
    const auto corner = std::array{slot % columns * material_page_slot, slot / columns * material_page_slot};
    const auto first = [](std::uint32_t at) static { return static_cast<std::int32_t>(at * material_page_side) - material_page_border; };
    return {.texel = levels.table.level[page.level].texel, .x = first(page.x), .y = first(page.y), .level = page.level, .object = entry, .corner = corner[0] | corner[1] << 16U, .reserved = 0U};
}

// --- [SLOTS]

auto Page_slots::take(const std::set<Page>& needed, std::uint64_t turn) -> std::vector<std::uint32_t> {
    std::ranges::for_each(needed | std::views::filter([this](const Page& page) { return places.contains(page); }), [&](const Page& page) { used[places.at(page)] = turn; });
    const auto missing = needed | std::views::filter([this](const Page& page) { return !places.contains(page); }) | std::ranges::to<std::vector>();
    auto free = std::views::indices(static_cast<std::uint32_t>(held.size())) | std::views::filter([&](std::uint32_t slot) { return used[slot] < turn; }) | std::ranges::to<std::vector>();
    std::ranges::sort(free, {}, [this](std::uint32_t slot) { return used[slot]; });
    free.resize(std::min(free.size(), missing.size()));
    std::ranges::for_each(std::views::zip(missing, free), [&](const auto& pair) {
        const auto& [page, slot] = pair;
        std::ranges::for_each(held[slot], [this](const Page& earlier) { places.erase(earlier); });
        held[slot] = page;
        used[slot] = turn;
        places.emplace(page, slot);
    });
    return free;
}

auto Page_slots::listing(const Page_levels& levels, const std::set<Page>& needed, std::span<const std::uint32_t> objects) const -> Page_listing {
    constexpr Run none{.first = 1U, .last = 0U};
    const auto joined = [](Run run, std::uint32_t at) static { return run.count() == 0U ? Run{.first = at, .last = at} : Run{.first = std::min(run.first, at), .last = std::max(run.last, at)}; };
    const auto listed = [&](Page_listing made, std::uint32_t object, std::uint32_t level) {
        const auto own = std::ranges::subrange(needed.lower_bound({.object = object, .level = level}), needed.lower_bound({.object = object, .level = level + 1U}));
        const auto across = std::ranges::fold_left(own | std::views::transform(&Page::x), none, joined);
        const auto down = std::ranges::fold_left(own | std::views::transform(&Page::y), none, joined);
        const auto entry = made.slots.size();
        made.listed.push_back({.first = {.x = across.first, .y = down.first}, .pages = {.x = across.count(), .y = down.count()}, .entry = static_cast<std::uint32_t>(entry), .reserved = 0U});
        made.slots.resize(entry + std::size_t{across.count()} * down.count());
        std::ranges::for_each(own, [&](const Page& page) { made.slots[entry + std::size_t{page.y - down.first} * across.count() + page.x - across.first] = places.at(page) + 1U; });
        return made;
    };
    return std::ranges::fold_left(objects, Page_listing{}, [&](Page_listing made, std::uint32_t object) {
        return std::ranges::fold_left(std::views::indices(levels.table.levels), std::move(made), [&](Page_listing begun, std::uint32_t level) { return listed(std::move(begun), object, level); });
    });
}

}

#pragma clang unsafe_buffer_usage end
