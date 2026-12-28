#include "relief.hpp"

#include <algorithm>
#include <cmath>
#include <numbers>
#include <ranges>
#include <string>
#include <utility>

#include "data/outcomes/overloaded.hpp"
#include "graphics/imaging/pixel_format.h"
#include "graphics/scheduling/transients.hpp"

using data::outcomes::Overloaded;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto slot_texels = std::size_t{material_page_slot} * material_page_slot;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stated_bytes(const Page_measure& measure) -> std::vector<std::byte> {
    return std::visit([](const auto& settings) static { return bytes(settings); }, measure.settings);
}

auto planned_pages(const Surveys& measured, const Relief_survey& survey) -> Survey_pages {
    const auto requests = measured.requests_of(survey);
    Survey_pages made{};
    const auto place = [&](Page_measure wanted) {
        const auto found = std::ranges::find_if(made.measures, [&](const Page_measure& known) { return known.answers(wanted); });
        const auto index = static_cast<std::size_t>(found - made.measures.begin());
        made.measures.insert(made.measures.end(), found == made.measures.end() ? 1U : 0U, std::move(wanted));
        return index;
    };
    made.sky = requests.opens ? std::optional{place({.settings = measured.search_of(requests.search)})} : std::nullopt;
    made.fields.assign_range(survey.fields | std::views::transform([&](const Relief_field& field) {
        return field.shelters ? place({.settings = measured.search_of(requests, field)}) : place({.settings = Relief_curvature{.radius = field.radius}});
    }));
    made.heights = requests.finest > 0.0F || !made.measures.empty() ? std::optional{Page_map{.format = MTLPixelFormatR32Float}} : std::nullopt;
    return made;
}

}

// --- [SURVEYS]

auto Page_measure::answers(const Page_measure& other) const -> bool { return settings.index() == other.settings.index() && stated_bytes(*this) == stated_bytes(other); }

auto Survey_pages::maps() -> std::vector<std::reference_wrapper<Page_map>> {
    std::vector<std::reference_wrapper<Page_map>> held{};
    std::ranges::for_each(heights, [&](Page_map& map) { held.emplace_back(map); });
    std::ranges::for_each(measures, [&](Page_measure& measure) { held.emplace_back(measure.map); });
    return held;
}

auto Relief_pages::plan(const Surveys& measured, std::span<const std::optional<std::size_t>> same, bool surrounded) -> void {
    auto earlier = std::exchange(surveys, measured.held | std::views::transform([&](const Relief_survey& survey) { return planned_pages(measured, survey); }) | std::ranges::to<std::vector>());
    std::ranges::for_each(std::views::zip(surveys, same), [&](const auto& pair) {
        const auto& [survey, source] = pair;
        std::ranges::for_each(source, [&, &survey = survey](std::size_t index) {
            auto& known = earlier[index];
            survey.heights = survey.heights && known.heights ? std::exchange(known.heights, std::nullopt) : std::move(survey.heights);
            std::ranges::for_each(survey.measures, [&](Page_measure& measure) {
                const auto found = std::ranges::find_if(known.measures, [&](const Page_measure& held) { return held.answers(measure); });
                const bool stays = found != known.measures.end() && surrounded && survey.heights;
                measure.map = stays ? found->map : measure.map;
            });
        });
    });
    allocate();
}

// --- [SLOTS]

auto Relief_pages::extent() const -> MTLSize {
    const auto columns = std::size_t{levels.table.columns};
    return MTLSizeMake(columns * material_page_slot, (slots.held.size() + columns - 1U) / columns * material_page_slot, 1U);
}

auto Relief_pages::allocate() -> void {
    std::ranges::for_each(surveys, [this](Survey_pages& survey) {
        std::ranges::for_each(survey.maps(), [this](Page_map& map) {
            map.texture = map.texture == nil && !slots.held.empty() ? recorder.image(map.format, extent()) : map.texture;
            map.done.resize(slots.held.size());
        });
    });
}

auto Relief_pages::slot_bytes() const -> std::size_t {
    return std::ranges::fold_left(surveys, 0UZ, [](std::size_t held, Survey_pages survey) static {
        return std::ranges::fold_left(
            survey.maps(), held, [](std::size_t sum, const Page_map& map) static { return sum + slot_texels * pixel_format_layout(map.format, MTLBlitOptionNone).block.bytes; });
    });
}

auto Relief_pages::reserve(std::size_t count) -> void {
    slots = Page_slots::of(count);
    needed.clear();
    std::ranges::for_each(surveys, [](Survey_pages& survey) static { std::ranges::for_each(survey.maps(), [](Page_map& map) static { map = {.format = map.format}; }); });
    allocate();
}

auto Relief_pages::choose(std::span<const Page> seen, std::uint64_t turn) -> void {
    const auto biases = std::views::indices(levels.table.levels);
    const auto fitting = std::ranges::find_if(biases, [&](std::uint32_t bias) { return levels.needed(seen, bias).size() <= slots.held.size(); });
    const auto bias = fitting != biases.end() ? *fitting : levels.table.levels - 1U;
    needed = levels.needed(seen, bias);
    levels.table.bias = Page_levels::usual_bias + static_cast<float>(bias);
    std::ranges::for_each(slots.take(needed, turn),
        [this](std::uint32_t slot) { std::ranges::for_each(surveys, [slot](Survey_pages& survey) { std::ranges::for_each(survey.maps(), [slot](Page_map& map) { map.done[slot] = false; }); }); });
}

auto Relief_pages::unprepared(const Page_map& map) const -> std::vector<Page> {
    return needed | std::views::filter([&](const Page& page) { return !map.done[slots.places.at(page)]; }) | std::ranges::to<std::vector>();
}

auto Relief_pages::mark(Page_map& map, std::span<const Page> pages) const -> void {
    std::ranges::for_each(pages, [&](const Page& page) { map.done[slots.places.at(page)] = true; });
}

auto Relief_pages::forget() -> void {
    std::ranges::for_each(surveys, [](Survey_pages& survey) static { std::ranges::for_each(survey.maps(), [](Page_map& map) static { std::ranges::fill(map.done, false); }); });
}

// --- [RECORDS]

auto Page_tables::arguments(const Material_pages& table) const -> std::vector<Argument> {
    return {
        {.slot = material_pages_buffer, .value = bytes(table)}, {.slot = material_listed_buffer, .value = Range{.buffer = listed}}, {.slot = material_slots_buffer, .value = Range{.buffer = slots}}
    };
}

auto Relief_pages::tables(std::span<const std::uint32_t> objects) const -> Page_tables {
    const auto listing = slots.listing(levels, needed, objects);
    return {.listed = recorder.storing.copy(listing.listed), .slots = recorder.storing.copy(listing.slots)};
}

auto Relief_pages::records(std::span<const Page> pages, std::span<const std::uint32_t> objects) const -> id<MTLBuffer> {
    return recorder.storing.copy(pages | std::views::transform([&](const Page& page) {
        const auto entry = static_cast<std::uint32_t>(std::ranges::find(objects, page.object) - objects.begin());
        return page_record(levels, page, entry, slots.places.at(page));
    }) | std::ranges::to<std::vector>());
}

// --- [MEASURING]

auto Relief_pages::measure(std::size_t survey, std::size_t measure, id<MTLBuffer> records, std::size_t count, const Page_tables& listed, id<MTLTexture> _Nullable mesh) const -> void {
    const auto& own = surveys[survey];
    const auto& wanted = own.measures[measure];
    const auto opening = [&](const Relief_sky_view& search) {
        const auto distance = std::clamp(static_cast<double>(search.radius) / static_cast<double>(levels.table.texel), 1.0, static_cast<double>(relief_side));
        const auto spacing = std::log2(distance) / (search.steps - 1U);
        const auto refinements = std::ceil(std::log2(std::max(1.0, distance * spacing * std::numbers::ln2)));
        return std::pair{std::string{"material_pages_opened"}, search.slices * (1.0 + 2.0 * (search.steps + 2.0 * refinements))};
    };
    const auto [kernel, weight] = std::visit(Overloaded{opening, [](const Relief_curvature&) static { return std::pair{std::string{"material_pages_curved"}, 1.0}; }}, wanted.settings);
    auto arguments = listed.arguments(levels.table);
    arguments.push_back({.slot = 0U, .value = stated_bytes(wanted)});
    arguments.push_back({.slot = 1U, .value = Range{.buffer = records}});
    recorder.enqueue({
        .kernel = {.name = kernel},
        .grid = MTLSizeMake(material_page_slot, count * material_page_slot, 1U),
        .textures = {wanted.map.texture, own.heights->texture, mesh},
        .arguments = std::move(arguments),
        .weight = weight,
    });
}

}
