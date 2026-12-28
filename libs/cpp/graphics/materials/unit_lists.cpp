#include "unit_lists.hpp"

#include <cavc/polyline.hpp>
#include <cavc/polylinecombine.hpp>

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

// --- [CUTS]

struct Shape {
    cavc::Polyline<double> outline;
    std::vector<cavc::Polyline<double>> holes{};
};

auto lines_of(std::span<const material_set_corner> corners) -> std::vector<cavc::Polyline<double>> {
    const auto line = [](auto&& ring) static {
        cavc::Polyline<double> made{};
        made.isClosed() = true;
        std::ranges::for_each(ring, [&](const material_set_corner& corner) { made.addVertex(double{corner.place.x}, double{corner.place.y}, double{corner.bulge}); });
        return made;
    };
    const auto alike = [](const material_set_corner& a, const material_set_corner& b) static { return a.ring == b.ring; };
    return corners | std::views::chunk_by(alike) | std::views::transform(line) | std::ranges::to<std::vector>();
}

auto edges_of(const Record_bytes& record, std::span<const Address> objects, std::uint32_t object) -> std::vector<material_set_corner> {
    const auto number = [&](const Address& at) { return got<material_unit_object>(record.at(at)).object; };
    const auto own = objects.size() > 1U ? std::ranges::find(objects, object, number) : objects.begin();
    const auto linked = [&](const List_link& link) { return link.block == own->list && link.offset == own->offset + offsetof(material_unit_object, edges); };
    const auto found = own != objects.end() ? std::ranges::find_if(record.links, linked) : record.links.end();
    const auto rows = [&](std::span<const std::byte> bytes) {
        return bytes | std::views::chunk(sizeof(material_set_corner)) | std::views::transform([](auto&& row) static { return got<material_set_corner>(row); }) | std::ranges::to<std::vector>();
    };
    return found != record.links.end() ? rows(record.lists[found->target - 1U]) : std::vector<material_set_corner>{};
}

auto within(const cavc::Polyline<double>& line, const cavc::Polyline<double>& inner) -> bool { return cavc::getWindingNumber(line, inner[0U].pos()) != 0; }

auto parted(const Shape& shape, const cavc::Polyline<double>& line) -> std::vector<Shape> {
    const auto box = cavc::getExtents(shape.outline);
    const cavc::Vector2<double> middle{0.5 * (box.xMin + box.xMax), 0.5 * (box.yMin + box.yMax)};
    const bool opening = cavc::getArea(line) < 0.0;
    const auto crossed = [&] {
        const auto found = cavc::combinePolylines(shape.outline, line, opening ? cavc::PlineCombineMode::Exclude : cavc::PlineCombineMode::Intersect);
        return found.remaining | std::views::transform([&](const cavc::Polyline<double>& outline) {
            const auto inside = [&](const cavc::Polyline<double>& hole) { return within(outline, hole); };
            Shape left{.outline = outline, .holes = shape.holes | std::views::filter(inside) | std::ranges::to<std::vector>()};
            left.holes.append_range(found.subtracted | std::views::filter(inside));
            return left;
        }) | std::ranges::to<std::vector>();
    };
    const bool clear = cavc::ClosestPoint<double>{line, middle}.distance() > 0.5 * std::hypot(box.xMax - box.xMin, box.yMax - box.yMin);
    const bool stays = (cavc::getWindingNumber(line, middle) != 0) != opening;
    return !clear ? crossed() : stays ? std::vector{shape} : std::vector<Shape>{};
}

auto parted(std::span<const material_set_corner> corners, std::span<const cavc::Polyline<double>> lines) -> std::vector<Shape> {
    const auto outlined = [](const cavc::Polyline<double>& line) static { return cavc::getArea(line) > 0.0; };
    const auto each_cut = [](const std::vector<Shape>& shapes, const cavc::Polyline<double>& line) {
        return shapes | std::views::transform([&](const Shape& shape) { return parted(shape, line); }) | std::views::join | std::ranges::to<std::vector>();
    };
    auto own = lines_of(corners);
    const std::vector whole{Shape{.outline = own.front(), .holes = {own.begin() + 1, own.end()}}};
    const auto outlines = lines | std::views::filter(outlined);
    const auto walled = outlines | std::views::transform([&](const cavc::Polyline<double>& line) { return each_cut(whole, line); }) | std::views::join | std::ranges::to<std::vector>();
    return std::ranges::fold_left(lines | std::views::filter(std::not_fn(outlined)), std::ranges::empty(outlines) ? whole : walled, each_cut);
}

auto corners_of(const Shape& shape, std::span<const material_set_corner> before) -> std::vector<material_set_corner> {
    const auto molded = lines_of(before);
    const auto starts = before | std::views::chunk_by([](const material_set_corner& a, const material_set_corner& b) static { return a.ring == b.ring; }) | std::views::transform([&](auto&& ring) {
        return static_cast<std::size_t>(&*std::ranges::begin(ring) - before.data());
    }) | std::ranges::to<std::vector>();
    const auto sawn = [&](const cavc::Vector2<double>& at) {
        constexpr auto touching = 0x1p-20;
        const auto kept = std::views::zip(molded, starts) | std::views::transform([&](const auto& entry) {
            const cavc::ClosestPoint<double> nearest{std::get<0>(entry), at};
            return nearest.distance() < touching ? std::optional{before[std::get<1>(entry) + nearest.index()].sawn} : std::nullopt;
        });
        const auto found = std::ranges::find_if(kept, [](const std::optional<std::uint16_t>& side) static { return side.has_value(); });
        return found != std::ranges::end(kept) ? **found : std::uint16_t{1U};
    };
    const auto written = [&](std::vector<material_set_corner> made, const auto& entry) {
        const auto& [ring, stated] = entry;
        auto line = stated;
        std::ranges::for_each(std::views::repeat(0, (cavc::getArea(line) > 0.0) != (ring == 0) ? 1 : 0), [&](int) { cavc::invertDirection(line); });
        made.append_range(std::views::indices(line.size()) | std::views::transform([&](std::size_t index) {
            const auto& from = line[index];
            const auto& to = line[(index + 1U) % line.size()];
            return material_set_corner{
                .place = {static_cast<float>(from.x()), static_cast<float>(from.y())},
                .bulge = static_cast<float>(from.bulge()),
                .ring = static_cast<std::uint16_t>(ring),
                .sawn = sawn(cavc::segMidpoint(from, to))
            };
        }));
        return made;
    };
    return std::ranges::fold_left(std::views::enumerate(std::views::concat(std::views::single(shape.outline), shape.holes)), std::vector<material_set_corner>{}, written);
}

// --- [SEARCHES]

auto reason_of(material_unit_listing listing) -> std::string_view {
    switch (listing) {
    case material_unit_listing_whole:
    case material_unit_listing_loose:
        return {};
    case material_unit_listing_undivided:
        return "the stage lays one undivided piece";
    case material_unit_listing_turned:
        return "a pattern laid at an angle is not listed yet";
    case material_unit_listing_arched:
        return "a pattern with an arch in it is not listed yet";
    case material_unit_listing_drawn:
        return "random ashlar and setts in fans are not listed yet";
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

auto layout_record(const material_design& design, std::span<const material_node> given, std::uint32_t object, std::size_t node, const std::function<bool(std::string_view)>& published)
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
            const auto objects = places("material_unit_object");
            return Layout_record{
                .stage = &stage,
                .made = made,
                .at = layout->at,
                .kernels = kernels(*layout),
                .objects = objects,
                .choices = places("material_unit_choice"),
                .edges = edges_of(made, objects, object),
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

auto faces(const Layout_record& record, const material_unit_request& request, const material_unit_measure& measure) -> std::vector<material_unit_region> {
    const auto stated = viewed(request.regions, request.region_count);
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
        .low = {from(outer[0U], measure.repeat.x), from(outer[1U], measure.repeat.y), low[2U]},
        .high = {until(outer[2U], measure.repeat.x), until(outer[3U], measure.repeat.y), high[2U]},
        .facing = {0.0F, 0.0F, -1.0F}
    };
    return stated.empty() ? std::vector{whole} : stated | std::ranges::to<std::vector>();
}

auto searches(std::span<const material_unit_region> faces, const material_unit_measure& measure, material_unit_state state) -> std::expected<std::vector<Unit_search>, Failure> {
    const auto unlisted = reason_of(measure.listing);
    const auto smallest = std::bit_cast<std::array<float, 3U>>(measure.smallest);
    const auto from = std::bit_cast<std::array<float, 3U>>(measure.low);
    const auto to = std::bit_cast<std::array<float, 3U>>(measure.high);
    const auto largest = std::bit_cast<std::array<float, 3U>>(measure.largest);
    const bool loose = measure.listing == material_unit_listing_loose;
    const auto searched = [&](std::size_t index) -> std::expected<Unit_search, Failure> {
        constexpr auto inward = 0x1p-13F;
        const auto& region = faces[index];
        const auto facing = std::bit_cast<std::array<float, 3U>>(region.facing);
        const auto depth = static_cast<std::size_t>(std::ranges::max_element(facing, {}, [](float held) static { return std::abs(held); }) - facing.begin());
        const auto across = depth == 0U ? 2UZ : 0UZ;
        const auto up = depth == 1U ? 2UZ : 1UZ;
        const auto low = std::bit_cast<std::array<float, 3U>>(region.low);
        const auto high = std::bit_cast<std::array<float, 3U>>(region.high);
        const auto beyond = [&](std::size_t axis) { return loose ? largest[axis] : 0.0F; };
        const auto first = [&](std::size_t axis) { return std::max(low[axis] - beyond(axis), from[axis] - std::max(smallest[axis], beyond(axis))); };
        const auto length = [&](std::size_t axis) { return std::max(0.0F, std::min(high[axis] + beyond(axis), to[axis] + std::max(smallest[axis], beyond(axis))) - first(axis)); };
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
                                 .state = state},
                         .columns = columns,
                         .rows = rows,
                     }};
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

auto cut_out(const Layout_record& record, const Set_units& whole, std::span<const material_unit_region> faces, const material_unit_measure& measure) -> Set_units {
    const auto box = std::array{measure.low.x, measure.low.y, measure.high.x, measure.high.y};
    const auto straight = [&] {
        const auto corner = [](float x, float y) static { return material_set_corner{.place = {x, y}, .bulge = 0.0F, .ring = 0U, .sawn = 0U}; };
        return std::vector{corner(box[0U], box[1U]), corner(box[2U], box[1U]), corner(box[2U], box[3U]), corner(box[0U], box[3U])};
    };
    const bool bounded = std::ranges::all_of(box, [](float limit) static { return std::isfinite(limit); });
    const auto lines = lines_of(!record.edges.empty() ? record.edges : bounded ? straight() : std::vector<material_set_corner>{});
    const auto cut = [&](Set_units made, const material_set_unit& unit) {
        const auto& face = faces[unit.region];
        const auto corners = std::span{whole.corners}.subspan(unit.first_corner, unit.corner_count);
        const auto shapes = parted(corners, std::abs(face.facing.z) > 0.0F ? std::span{lines} : std::span<const cavc::Polyline<double>>{});
        const auto held = [&](const Shape& shape) {
            const auto extents = cavc::getExtents(shape.outline);
            const auto x = std::clamp(double{unit.middle.x}, extents.xMin, extents.xMax);
            const auto y = std::clamp(double{unit.middle.y}, extents.yMin, extents.yMax);
            return std::abs(face.facing.z) == 0.0F || (x >= double{face.low.x} && x < double{face.high.x} && y >= double{face.low.y} && y < double{face.high.y});
        };
        return std::ranges::fold_left(std::views::enumerate(shapes | std::views::filter(held)), std::move(made), [&](Set_units next, const auto& entry) {
            const auto& [piece, shape] = entry;
            auto row = unit;
            row.first_corner = static_cast<std::uint32_t>(next.corners.size());
            row.piece = static_cast<std::uint32_t>(piece);
            next.corners.append_range(corners_of(shape, corners));
            row.corner_count = static_cast<std::uint32_t>(next.corners.size()) - row.first_corner;
            next.units.push_back(row);
            return next;
        });
    };
    return measure.listing == material_unit_listing_loose ? std::ranges::fold_left(whole.units, Set_units{}, cut) : whole;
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
    list.repeat = found.repeat;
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
