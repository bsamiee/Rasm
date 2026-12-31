#include "pages.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <iterator>
#include <numeric>
#include <ranges>
#include <utility>

#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/relief/heights.h"
#include "graphics/imaging/relief/sky_view.h"
#include "graphics/materials/library.hxx"
#include "graphics/scheduling/objects.hxx"

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto rounding = 1.0e-6;
constexpr auto slot_columns = 32U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Run {
    std::uint32_t first{1U};
    std::uint32_t last{0U};

    auto count() const -> std::uint32_t { return last - first + 1U; }

    auto joined(std::uint32_t at) const -> Run { return count() == 0U ? Run{.first = at, .last = at} : Run{.first = std::min(first, at), .last = std::max(last, at)}; }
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

auto level_of(const material_domain& domain, std::uint32_t level, std::uint32_t before) -> material_level {
    const auto finest = static_cast<double>(domain.placement.texel);
    const auto wanted = std::ldexp(finest, static_cast<int>(level));
    const auto across = axis_of(finest * domain.width, wanted, domain.across == shading_texture_wrap_periodic);
    const auto down = axis_of(finest * domain.height, wanted, domain.down == shading_texture_wrap_periodic);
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

auto covering(const Page_levels& levels, const Page& page, std::uint32_t level) {
    const auto& own = levels.at(page.level);
    const auto& wanted = levels.at(level);
    const auto across = run_over(page.x, own.texel.x, levels.table.size.x, wanted.texel.x, wanted.pages.x);
    const auto down = run_over(page.y, own.texel.y, levels.table.size.y, wanted.texel.y, wanted.pages.y);
    return std::views::indices(across.count() * down.count()) | std::views::transform([object = page.object, level, across, down](std::uint32_t index) {
        return Page{.object = object, .level = level, .x = across.first + index % across.count(), .y = down.first + index / across.count()};
    });
}

auto planned(const Surveys& measured, const Relief_survey& survey, float texel) -> Survey_pages {
    const auto requests = measured.requests_of(survey);
    Survey_pages made{.maps = {Page_map{.format = MTLPixelFormatR32Float}}};
    const auto place = [&](Page_map wanted) {
        const auto found = std::ranges::find_if(made.maps, [&](const Page_map& known) { return known.answers(wanted); });
        const auto index = static_cast<std::size_t>(found - made.maps.begin());
        made.maps.insert(made.maps.end(), found == made.maps.end() ? 1U : 0U, wanted);
        return index;
    };
    const auto opened = [&](const imaging_relief_sky_view& search) {
        const imaging_relief asked{.domain = {.texel_size = {texel, texel}}, .sky_view = search, .complete = 1U};
        const auto weight = Recorder::weight({.planner = scheduling::planner_of<imaging_relief_plan>, .record = &asked}, {imaging_relief_role_levels}, {imaging_relief_role_sky});
        return place({.format = MTLPixelFormatRGBA16Float, .kernel = "material_pages_opened", .settings = bytes(search), .weight = weight});
    };
    const auto curved = [&](float radius) { return place({.format = MTLPixelFormatRGBA16Float, .kernel = "material_pages_curved", .settings = bytes(imaging_relief_curvature{.radius = radius})}); };
    made.sky = requests.opens ? opened(measured.search_of(requests.search)) : 0U;
    made.fields.assign_range(survey.fields | std::views::transform([&](const Relief_field& field) { return field.shelters ? opened(measured.search_of(requests, field)) : curved(field.radius); }));
    made.maps.resize(requests.finest > 0.0F || made.maps.size() > 1U ? made.maps.size() : 0U);
    return made;
}

}

// --- [LEVELS]

Page_levels::Page_levels(const material_domain& domain) {
    const auto& [origin, texel, turn] = domain.placement;
    const auto length = std::sqrt(turn.x * turn.x + turn.y * turn.y + turn.z * turn.z + turn.w * turn.w);
    const auto through = [](const material_level& level) static { return std::saturating_add(level.before, std::saturating_mul(level.pages.x, level.pages.y)); };
    table = {
        .turn = length > 0.0F ? packed_quaternion{turn.x / length, turn.y / length, turn.z / length, turn.w / length} : packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F},
        .origin = origin,
        .texel = texel,
        .size = {texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)},
        .across = domain.across,
        .down = domain.down,
        .columns = slot_columns,
        .bias = usual_bias,
        .closing = {0.0F, 0.0F},
        .level = {}
    };
    const auto fill = [&](this const auto& next, std::uint32_t before) -> std::uint32_t {
        auto& level = std::span{table.level}[table.levels];
        level = texel > 0.0F ? level_of(domain, table.levels, before) : material_level{.pages = {.x = 1U, .y = 1U}};
        ++table.levels;
        const auto count = through(level);
        return closes() || table.levels == std::size(table.level) ? count : next(count);
    };
    table.count = fill(0U);
}

auto Page_levels::closes() const -> bool {
    const auto& pages = at(table.levels - 1U).pages;
    return pages.x == 1U && pages.y == 1U;
}

auto Page_levels::page_of(std::uint32_t key) const -> Page {
    const auto number = key - 1U;
    const auto within = number % table.count;
    const auto levels = std::span{table.level}.first(table.levels);
    const auto selected = std::prev(std::ranges::upper_bound(levels, within, {}, &material_level::before));
    const auto level = static_cast<std::uint32_t>(selected - levels.begin());
    const auto& own = *selected;
    return {.object = number / table.count, .level = level, .x = (within - own.before) % own.pages.x, .y = (within - own.before) / own.pages.x};
}

auto Page_levels::closing(const Page& page) const -> std::uint32_t {
    const auto meets = [](std::uint32_t place, float texel, float size, float strip) static {
        const auto first = static_cast<std::int64_t>(place) * material_page_side - material_page_border;
        const auto last = first + material_page_slot;
        return static_cast<std::uint32_t>(strip > 0.0F && (static_cast<float>(first) * texel < strip || static_cast<float>(last) * texel > size));
    };
    const auto& texel = at(page.level).texel;
    return meets(page.x, texel.x, table.size.x, table.closing.x) | meets(page.y, texel.y, table.size.y, table.closing.y) << 1U;
}

auto Page_levels::needed(std::span<const Page> seen, std::uint32_t bias) const -> std::set<Page> {
    const auto top = table.levels - 1U;
    std::set<Page> shown{};
    std::ranges::for_each(seen, [&](const Page& page) {
        const auto level = std::min(std::saturating_add(page.level, bias), top);
        level > page.level ? shown.insert_range(covering(*this, page, level)) : void(shown.insert(page));
    });
    auto finer = shown | std::views::filter([top](const Page& page) { return page.level < top; });
    std::ranges::for_each(finer, [&](const Page& page) { shown.insert_range(covering(*this, page, page.level + 1U)); });
    return shown;
}

// --- [SLOTS]

auto Relief_pages::slot_bytes() const -> std::size_t {
    constexpr auto texels = std::size_t{material_page_slot} * material_page_slot;
    return std::ranges::fold_left(maps(), 0UZ, [](std::size_t held, const Page_map& map) static { return held + texels * texel_bytes(map.format); });
}

auto Relief_pages::allocate() -> void {
    const auto columns = std::size_t{levels.table.columns};
    const MTLSize extent{.width = columns * material_page_slot, .height = (count() + columns - 1U) / columns * material_page_slot, .depth = 1U};
    const auto held = [&](const Page_map& map) { return map.texture != nil || count() == 0U ? map.texture : recorder.storing().image({.format = map.format, .extent = extent}); };
    std::ranges::for_each(maps(), [&](Page_map& map) {
        map.texture = held(map);
        map.done.resize(count());
    });
}

auto Relief_pages::plan(const Surveys& measured, std::span<const std::optional<std::size_t>> same) -> void {
    const auto made = [&](const Relief_survey& survey) { return planned(measured, survey, levels.table.texel); };
    const auto earlier = std::exchange(surveys, measured.held | std::views::transform(made) | std::ranges::to<std::vector>());
    std::ranges::for_each(std::views::indices(surveys.size()), [&](std::size_t index) {
        const auto source = same.empty() ? (index < earlier.size() ? std::optional{index} : std::nullopt) : same[index];
        std::ranges::for_each(source, [&](std::size_t before) {
            const auto& known = earlier[before].maps;
            std::ranges::for_each(surveys[index].maps,
                [&](Page_map& map) { std::ranges::for_each(data::outcomes::find(known, [&](const Page_map& held) { return held.answers(map); }), [&](const Page_map& held) { map = held; }); });
        });
    });
    allocate();
}

auto Relief_pages::reserve(std::size_t count) -> void {
    slots.assign(count, {});
    places.clear();
    needed.clear();
    std::ranges::for_each(maps(), [](Page_map& map) static {
        map.texture = nil;
        map.done.clear();
    });
    allocate();
}

auto Relief_pages::choose(std::span<const Page> seen, std::span<const std::uint32_t> objects, std::uint64_t turn) -> void {
    auto [bias, pages] = data::outcomes::iterate(std::pair{0U, levels.needed(seen, 0U)}, [&](const auto& choice) {
        const auto next = choice.first + 1U;
        return choice.second.size() > count() && next < levels.table.levels ? std::optional{std::pair{next, levels.needed(seen, next)}} : std::nullopt;
    });
    needed = std::move(pages);
    levels.table.bias = Page_levels::usual_bias + static_cast<float>(bias);
    std::vector<Page> missing;
    std::ranges::for_each(needed, [&](const Page& page) {
        const auto place = places.find(page);
        place == places.end() ? missing.push_back(page) : void(slots[place->second].used = turn);
    });
    const auto used = [this](std::uint32_t slot) { return slots[slot].used; };
    auto available = std::views::indices(static_cast<std::uint32_t>(missing.empty() ? 0UZ : count())) | std::views::filter([&](std::uint32_t slot) { return used(slot) < turn; });
    std::vector<std::uint32_t> free(missing.size());
    const auto selected = std::ranges::partial_sort_copy(available, free, {}, used, used);
    std::ranges::for_each(std::views::zip(missing, std::ranges::subrange(free.begin(), selected.out)), [&](const auto& pair) {
        const auto& [page, slot] = pair;
        std::ranges::for_each(slots[slot].held, [this](const Page& earlier) { places.erase(earlier); });
        slots[slot] = {.held = page, .used = turn};
        places.emplace(page, slot);
        std::ranges::for_each(maps(), [&](Page_map& map) { map.done[slot] = false; });
    });
    list(objects);
}

auto Relief_pages::drop(std::uint32_t object) -> void {
    const auto first = places.lower_bound({.object = object});
    const auto own = std::ranges::subrange(first, places.end()) | std::views::take_while([=](const auto& entry) { return entry.first.object == object; });
    std::ranges::for_each(own | std::views::values, [this](std::uint32_t slot) { std::ranges::for_each(maps(), [=](Page_map& map) { map.done[slot] = false; }); });
}

auto Relief_pages::forget() -> void {
    std::ranges::for_each(maps(), [](Page_map& map) static { std::ranges::fill(map.done, false); });
}

// --- [RECORDS]

auto Relief_pages::list(std::span<const std::uint32_t> objects) -> void {
    std::vector<material_listed> rows{};
    std::vector<std::uint32_t> entries{};
    rows.reserve(objects.size() * levels.table.levels);
    entries.reserve(needed.size());
    std::ranges::for_each(std::views::indices(objects.size() * levels.table.levels), [&](std::size_t index) {
        const auto object = objects[index / levels.table.levels];
        const auto level = static_cast<std::uint32_t>(index % levels.table.levels);
        const auto own = std::ranges::subrange(needed.lower_bound({.object = object, .level = level}), needed.lower_bound({.object = object, .level = level + 1U}));
        const auto across = std::ranges::fold_left(own | std::views::transform(&Page::x), Run{}, &Run::joined);
        const auto down = std::ranges::fold_left(own | std::views::transform(&Page::y), Run{}, &Run::joined);
        const auto entry = entries.size();
        rows.push_back({.first = {.x = across.first, .y = down.first}, .pages = {.x = across.count(), .y = down.count()}, .entry = static_cast<std::uint32_t>(entry), .reserved = 0U});
        entries.resize(entry + std::size_t{across.count()} * down.count());
        std::ranges::for_each(own, [&](const Page& page) { entries[entry + std::size_t{page.y - down.first} * across.count() + page.x - across.first] = slot_of(page) + 1U; });
    });
    listed = recorder.storing().copy(rows);
    numbers = recorder.storing().copy(entries);
}

auto Relief_pages::arguments(float bias) const -> std::vector<Argument> {
    auto table = levels.table;
    table.bias = bias;
    return {
        {.slot = material_pages_buffer, .value = bytes(table)}, {.slot = material_listed_buffer, .value = Range{.buffer = listed}}, {.slot = material_slots_buffer, .value = Range{.buffer = numbers}}
    };
}

auto Relief_pages::records(std::span<const Page> pages, const std::map<std::uint32_t, std::uint32_t>& positions) const -> id<MTLBuffer> {
    const auto first = [](std::uint32_t place) static { return static_cast<std::int32_t>(place * material_page_side) - material_page_border; };
    return recorder.storing().copy(pages | std::views::transform([&](const Page& page) {
        const auto slot = slot_of(page);
        const std::array corner{slot % levels.table.columns * material_page_slot, slot / levels.table.columns * material_page_slot};
        return material_page{
            .texel = levels.at(page.level).texel,
            .x = first(page.x),
            .y = first(page.y),
            .level = page.level,
            .object = *data::outcomes::find(positions, page.object),
            .corner = corner[0] | corner[1] << 16U,
            .reserved = 0U
        };
    }) | std::ranges::to<std::vector>());
}

// --- [PREPARING]

auto Relief_pages::unprepared(const Page_map& map) const -> std::vector<Page> {
    return needed | std::views::filter([&](const Page& page) { return !map.done[slot_of(page)]; }) | std::ranges::to<std::vector>();
}

auto Relief_pages::mark(Page_map& map, std::span<const Page> pages) const -> void {
    std::ranges::for_each(pages, [&](const Page& page) { map.done[slot_of(page)] = true; });
}

auto Relief_pages::measure(std::size_t survey, std::size_t map, id<MTLBuffer> records, std::size_t pages) const -> void {
    const auto& held = surveys[survey].maps;
    const auto& wanted = held[map];
    auto stated = arguments(levels.table.bias);
    stated.push_back({.slot = 0U, .value = wanted.settings});
    stated.push_back({.slot = 1U, .value = Range{.buffer = records}});
    recorder.enqueue({
        .kernel = {.name = wanted.kernel},
        .grid = {.width = material_page_slot, .height = pages * material_page_slot, .depth = 1U},
        .textures = {wanted.texture, held.front().texture},
        .arguments = std::move(stated),
        .weight = wanted.weight,
    });
}

}
