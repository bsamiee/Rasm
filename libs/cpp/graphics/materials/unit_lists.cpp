#include "unit_lists.hpp"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <format>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <tuple>
#include <utility>

#include "catalog.hpp"
#include "data/outcomes/traversal.hpp"
#include "fields/types.hpp"
#include "following.hpp"
#include "graphics/shading/primitives.h"
#include "layouts/bonds.h"

#pragma clang assume_nonnull begin

using data::outcomes::traverse;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::viewed;

namespace graphics::materials {
namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto shown(const Graph& graph) -> std::vector<std::size_t> {
    struct Reached {
        std::vector<bool> used;
        std::vector<std::size_t> surfaces{};
    };

    const auto count = graph.nodes.size();
    const auto step = [&](Reached held, std::size_t surface) {
        const auto& node = graph.nodes[surface - 1U];
        const bool used = held.used[surface];
        held.used[node.before] = held.used[node.before] || used;
        held.used[node.second] = held.used[node.second] || used;
        held.surfaces.insert(held.surfaces.end(), used ? 1U : 0U, surface);
        return held;
    };
    Reached start{.used = std::vector<bool>(count + 1U)};
    start.used[count] = true;
    return std::ranges::fold_left(std::views::iota(1UZ, count + 1U) | std::views::reverse, std::move(start), step).surfaces;
}

auto stated_fields(const Graph& graph) -> std::vector<field_node> { return field_nodes(viewed(graph.graph.fields, graph.graph.field_count), surface_field_types); }

auto still(std::span<const field_node> fields) -> field_graph {
    field_graph made{};
    made.fields = fields.data();
    made.field_count = fields.size();
    made.added = surface_field_types.data();
    made.added_count = surface_field_types.size();
    return made;
}

auto followed_stages(const Graph& graph) -> std::expected<std::vector<Followed_stage>, Failure> {
    const auto fields = stated_fields(graph);
    return plan_fields(still(fields), viewed(graph.graph.nodes, graph.graph.count))
        .transform([](Field_plan plan) static { return std::move(plan.stages); })
        .transform_error([&](const field_lowered& answer) {
            return Failure{.cause = Cause::invalid, .message = answer.field != 0U ? graph.fields[answer.field - 1U].place + " cannot be evaluated" : "a field of the design cannot be evaluated"};
        });
}

auto named(const material_design& design, std::size_t node, std::span<const Part> parts, std::string_view record) -> std::vector<const char* _Nullable> {
    const auto entries = viewed(design.graph.described[node].entries, design.graph.described[node].entry_count);
    return parts | std::views::filter([=](const Part& part) { return part.definition->name == record; }) | std::views::transform([&](const Part& part)->const char* _Nullable {
        const auto found = std::ranges::find(entries, part.place, [](const material_entry& entry) static { return std::string_view{entry.place}; });
        return found != entries.end() ? found->name : nullptr;
    }) | std::ranges::to<std::vector>();
}

// --- [SEARCHES]

auto reason_of(material_unit_listing listing) -> std::string_view {
    switch (listing) {
    case material_unit_listing_whole:
        return {};
    case material_unit_listing_undivided:
        return "the stage lays one undivided piece";
    case material_unit_listing_turned:
        return "a pattern laid at an angle is not listed yet";
    case material_unit_listing_arched:
        return "a pattern with an arch in it is not listed yet";
    case material_unit_listing_drawn:
        return "random ashlar and setts in fans are not listed yet";
    case material_unit_listing_crossed:
        return "units that are no rectangles are listed without the edges of a wall only";
    }
    __builtin_verbose_trap("material_unit_listing", "the listing is no enumerator");
}

// --- [FACES]

auto extent_of(const Set_units& found, const material_set_unit& unit, std::size_t lane) -> std::pair<float, float> {
    const auto corners = std::span{found.corners}.subspan(unit.first_corner, unit.corner_count);
    const auto [least, most] = std::ranges::minmax(corners | std::views::transform([=](const material_set_corner& corner) { return std::bit_cast<std::array<float, 2U>>(corner.place)[lane]; }));
    return {least, most};
}

}

// --- [EXPORTED]

// --- [RECORDS]

auto layout_record(const material_design& design, std::span<const material_node> given, std::size_t node, const std::function<bool(std::string_view)>& published)
    -> std::expected<Layout_record, Failure> {
    const auto& graph = design.graph;
    const auto laid = [&](const Node& held, std::size_t surface, const Followed_stage& followed) -> std::optional<Layout_record> {
        const auto kernels = [](const Part& part) static { return part.definition->name + "_units"; };
        const auto& stage = *design.catalog->record(held.stage);
        const auto fields = stated_fields(graph);
        const auto made = settled(still(fields), followed.settled, held.made);
        const auto parts = parts_of(stage, made, {}, {});
        const auto layout = std::ranges::find_if(parts, [&](const Part& part) { return std::invoke(published, kernels(part) + "_listed"); });
        const auto found = [&] {
            const auto inner = parts_of(*layout->definition, made, layout->at, layout->place);
            const auto places = [&](std::string_view record) {
                return inner | std::views::filter([=](const Part& part) { return part.definition->name == record; }) | std::views::transform(&Part::at) | std::ranges::to<std::vector>();
            };
            const auto number = [&](const Address& at) { return got<material_lot>(made.at(at)).name; };
            return Layout_record{
                .stage = &stage,
                .made = made,
                .at = layout->at,
                .kernels = kernels(*layout),
                .objects = places("material_unit_object"),
                .choices = places("material_unit_choice"),
                .kinds = named(design, surface - 1U, inner, "material_unit_kind"),
                .lots = std::views::zip(places("material_lot") | std::views::transform(number), named(design, surface - 1U, inner, "material_lot"))
                        | std::ranges::to<std::map<std::uint32_t, const char* _Nullable>>(),
            };
        };
        return layout != parts.end() ? std::optional{found()} : std::nullopt;
    };
    const auto searched = [&](const Built& built) {
        return followed_stages(graph).and_then([&](const std::vector<Followed_stage>& followed) -> std::expected<Layout_record, Failure> {
            const auto first = [&](std::optional<Layout_record> held, std::size_t surface) { return held ? std::move(held) : laid(built.nodes[surface - 1U], surface, followed[surface - 1U]); };
            auto found = std::ranges::fold_left(node != 0U ? std::vector{node} : shown(graph), std::optional<Layout_record>{}, first);
            return found ? std::expected<Layout_record, Failure>{*std::move(found)}
                         : failure(Cause::missing, node != 0U ? graph.nodes[node - 1U].place + " lays no units that can be listed" : "no stage of the design lays units that can be listed");
        });
    };
    const auto handed = [&] {
        return composed(*design.catalog, {.nodes = graph.nodes, .fields = graph.fields, .formed = graph.graph.formed}, given).transform_error([](Failure held) static { return held; });
    };
    return node > graph.nodes.size() ? failure(Cause::invalid, std::format("the design has {} stages, and stage {} is asked for", graph.nodes.size(), node)) : handed().and_then(searched);
}

auto landed(Layout_record record, material_landing along, material_landing up) -> Layout_record {
    std::ranges::for_each(record.objects, [&](const Address& at) {
        auto object = got<material_unit_object>(record.made.at(at));
        object.along = along;
        object.up = up;
        put(record.made.at(at), object);
    });
    return record;
}

// --- [SEARCHES]

auto searches(const material_unit_request& request, const material_unit_measure& measure) -> std::expected<std::vector<Unit_search>, Failure> {
    const auto unlisted = reason_of(measure.listing);
    const auto smallest = std::bit_cast<std::array<float, 3U>>(measure.smallest);
    const auto from = std::bit_cast<std::array<float, 3U>>(measure.low);
    const auto to = std::bit_cast<std::array<float, 3U>>(measure.high);
    const material_unit_region whole{.low = measure.low, .high = measure.high, .facing = {0.0F, 0.0F, -1.0F}};
    const auto stated = viewed(request.regions, request.region_count);
    const auto regions = stated.empty() ? std::span{&whole, 1UZ} : stated;
    const auto searched = [&](std::size_t index) -> std::expected<Unit_search, Failure> {
        constexpr auto inward = 0x1p-13F;
        const auto& region = regions[index];
        const auto facing = std::bit_cast<std::array<float, 3U>>(region.facing);
        const auto depth = static_cast<std::size_t>(std::ranges::max_element(facing, {}, [](float held) static { return std::abs(held); }) - facing.begin());
        const auto across = depth == 0U ? 2UZ : 0UZ;
        const auto up = depth == 1U ? 2UZ : 1UZ;
        const auto low = std::bit_cast<std::array<float, 3U>>(region.low);
        const auto high = std::bit_cast<std::array<float, 3U>>(region.high);
        const auto first = [&](std::size_t axis) { return std::max(low[axis], from[axis] - smallest[axis]); };
        const auto length = [&](std::size_t axis) { return std::max(0.0F, std::min(high[axis], to[axis] + smallest[axis]) - first(axis)); };
        const auto count = [&](std::size_t axis) { return static_cast<std::uint32_t>(length(axis) > 0.0F ? std::max(1.0F, std::ceil(length(axis) / smallest[axis])) : 0.0F); };
        std::array<float, 3U> corner{};
        corner[across] = first(across);
        corner[up] = first(up);
        corner[depth] = facing[depth] < 0.0F ? low[depth] : high[depth] - inward;
        const auto columns = count(across);
        const auto rows = count(up);
        return std::equal_to{}(facing[depth], 0.0F)          ? failure(Cause::invalid, std::format("region {} faces no way", index))
               : !std::isfinite(length(across) * length(up)) ? failure(Cause::invalid, std::format("region {} and the layout run on without end. Give one of them edges", index))
               : !(smallest[across] > 0.0F) || !(smallest[up] > 0.0F)
                   ? failure(Cause::invalid, "the units of the layout have no size")
                   : std::expected<Unit_search, Failure>{Unit_search{
                         .window =
                             {.low = std::bit_cast<packed_float3>(corner),
                                 .cell = {length(across) / static_cast<float>(std::max(columns, 1U)), length(up) / static_cast<float>(std::max(rows, 1U))},
                                 .across = static_cast<std::uint32_t>(across),
                                 .up = static_cast<std::uint32_t>(up),
                                 .region = static_cast<std::uint32_t>(index),
                                 .unit_capacity = 0U,
                                 .corner_capacity = 0U,
                                 .state = request.state},
                         .columns = columns,
                         .rows = rows,
                     }};
    };
    return unlisted.empty() ? traverse(std::views::indices(regions.size()), searched) : failure(Cause::unsupported, std::string{unlisted});
}

auto expected_units(std::span<const Unit_search> searches) -> material_unit_totals {
    constexpr auto most = std::uint64_t{1U} << 18U;
    constexpr auto corners = 4U;
    const auto squares = [](const Unit_search& search) static { return (std::uint64_t{search.columns} + 2U) * (std::uint64_t{search.rows} + 2U); };
    const auto units = static_cast<std::uint32_t>(std::min(most, std::ranges::fold_left(searches | std::views::transform(squares), std::uint64_t{}, std::plus{})));
    return {.units = units, .corners = corners * units};
}

// --- [RESULTS]

auto arranged(std::span<const material_set_unit> units, std::span<const material_set_corner> corners) -> Set_units {
    Set_units made{.units = units | std::ranges::to<std::vector>()};
    std::ranges::sort(made.units, {}, [](const material_set_unit& unit) static {
        const auto [along, course, leaf] = std::to_array(unit.address);
        return std::tuple{unit.region, course, along, leaf, unit.element, unit.piece};
    });
    made.corners.reserve(corners.size());
    std::ranges::for_each(made.units, [&](material_set_unit& unit) {
        const auto first = static_cast<std::uint32_t>(made.corners.size());
        made.corners.append_range(corners.subspan(unit.first_corner, unit.corner_count));
        unit.first_corner = first;
    });
    return made;
}

auto start_of(const Set_units& found, const Unit_count& count, material_landing along, material_landing up) -> material_unit_start {
    const auto edges = [&](std::size_t lane) {
        constexpr auto near = 0x1p-12F;
        constexpr auto none = std::numeric_limits<float>::infinity();
        const auto extents = found.units | std::views::filter([](const material_set_unit& unit) static { return unit.region == 0U; }) | std::views::transform([&](const material_set_unit& unit) {
            return extent_of(found, unit, lane);
        }) | std::ranges::to<std::vector>();
        const auto low = std::ranges::fold_left(extents | std::views::keys, none, [](float a, float b) static { return std::min(a, b); });
        const auto high = std::ranges::fold_left(extents | std::views::values, -none, [](float a, float b) static { return std::max(a, b); });
        const auto least = [&](auto touches) {
            const auto lengths = extents | std::views::filter(touches) | std::views::transform([](const auto& extent) static { return extent.second - extent.first; });
            const auto shortest = std::ranges::fold_left(lengths, none, [](float a, float b) static { return std::min(a, b); });
            return std::isfinite(shortest) ? shortest : 0.0F;
        };
        return std::pair{least([=](const auto& extent) { return extent.first <= low + near; }), least([=](const auto& extent) { return extent.second >= high - near; })};
    };
    const auto [left, right] = edges(0U);
    const auto [foot, head] = edges(1U);
    return {
        .along = along,
        .up = up,
        .ends = {left, right, foot, head},
        .narrowest = count.narrowest,
        .cut = std::ranges::fold_left(count.tallies | std::views::transform(&material_unit_tally::cut), 0U, std::plus{}),
        .ordered = std::ranges::fold_left(count.orders | std::views::transform(&material_unit_order::count), 0U, std::plus{})
    };
}

auto write(const Layout_record& record, const Set_units& found, Unit_count count, material_unit_list& list) -> void {
    const auto name = [&](auto& row) {
        const auto lot = record.lots.find(row.lot);
        row.kind_name = row.kind > 0U && row.kind <= record.kinds.size() ? record.kinds[row.kind - 1U] : nullptr;
        row.lot_name = lot != record.lots.end() ? lot->second : nullptr;
    };
    std::ranges::for_each(count.tallies, name);
    std::ranges::for_each(count.orders, name);
    const auto fill = [](const auto& rows, auto* _Nullable into, std::size_t capacity, std::size_t& written) static {
        std::ranges::copy(rows | std::views::take(std::min(capacity, into != nullptr ? rows.size() : 0UZ)), viewed(into, capacity).begin());
        written = rows.size();
    };
    fill(found.units, list.units, list.unit_capacity, list.unit_count);
    fill(found.corners, list.corners, list.corner_capacity, list.corner_count);
    fill(count.tallies, list.tallies, list.tally_capacity, list.tally_count);
    fill(count.orders, list.orders, list.order_capacity, list.order_count);
    const auto laid = found.units | std::views::transform([](const material_set_unit& unit) static { return std::to_array(unit.address); }) | std::ranges::to<std::set>();
    list.unplaced =
        static_cast<std::size_t>(std::ranges::count_if(record.choices, [&](const Address& at) { return !laid.contains(std::to_array(got<material_unit_choice>(record.made.at(at)).address)); }));
}

}

#pragma clang assume_nonnull end
