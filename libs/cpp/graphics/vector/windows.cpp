#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "drawings.h"
#include "drawings.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.hxx"
#include "paints.h"
#include "paths.h"
#include "paths.hxx"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::counts;
using graphics::scheduling::each_row;
using graphics::scheduling::every;
using graphics::scheduling::includes;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::role_mask;
using graphics::scheduling::sorted;
using graphics::scheduling::storage;
using graphics::scheduling::summed;
using graphics::scheduling::texture;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;
using graphics::vector::Block;
using graphics::vector::Box;
using graphics::vector::measure;
using graphics::vector::Projective;
using graphics::vector::wide;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_scratch = std::uint64_t{64} << 20U;
constexpr auto instance_limit = std::uint64_t{1} << 28U;
constexpr auto spread_limit = 0x1p15F;
constexpr auto edge_seam = 0x1p-7F;
constexpr auto simd_group = std::uint32_t{vector_strip_tiles};
constexpr std::array distances{vector_picture_role_distance, vector_picture_role_multichannel_distance};
constexpr std::array stroke_places{vector_picture_role_stroke};

// --- [TYPES] ---------------------------------------------------------------------------

struct Window {
    std::vector<vector_batch> batches;
    std::vector<vector_measured_instance> measured;
    std::vector<vector_span> spans;
    std::uint32_t view;
    std::uint32_t curves;
    std::uint32_t tiles;
    vector_distance_part part;
    vector_window record;
    bool stroked;

    auto reaches() const -> bool { return part.reach > 0.0F; }
};

struct Window_side {
    std::uint32_t extent;
    std::uint32_t first;
    std::uint32_t drawn;
    std::uint32_t place;
    std::int64_t origin;

    static auto cut(std::int64_t corner, std::int64_t margin, std::uint32_t extent, std::uint32_t origin, std::uint32_t place) -> Window_side {
        const auto whole = std::min(std::int64_t{extent} + margin - corner, std::int64_t{vector_window_side});
        const auto first = std::clamp(-corner, std::int64_t{0}, whole);
        const auto end = std::clamp(std::int64_t{extent} - corner, first, whole);
        return {
            .extent = static_cast<std::uint32_t>(whole),
            .first = static_cast<std::uint32_t>(first),
            .drawn = static_cast<std::uint32_t>(end - first),
            .place = place + static_cast<std::uint32_t>(std::max(corner, std::int64_t{0})),
            .origin = std::int64_t{origin} + corner,
        };
    }
};

struct Slice {
    Resource resource;
    scheduling_access access{scheduling_access_read};
    std::uint64_t offset{};

    auto written() const -> Slice { return {.resource = resource, .access = scheduling_access_written, .offset = offset}; }

    auto updated() const -> Slice { return {.resource = resource, .access = scheduling_access_updated, .offset = offset}; }
};

struct Shared_buffer {
    std::vector<std::uint64_t> offsets{};
    std::uint64_t bytes{};
    vector_picture_role role;
    bool empty{true};

    Shared_buffer(vector_picture_role held, std::ranges::sized_range auto&& stated)
        : role{held} {
        offsets.reserve(std::ranges::size(stated));
        std::ranges::for_each(stated, [this](std::uint64_t size) {
            offsets.push_back(bytes);
            empty = empty && size == 0U;
            bytes += (std::max(size, std::uint64_t{1}) + vector_block_alignment - 1U) / vector_block_alignment * vector_block_alignment;
        });
    }

    auto content() const -> scheduling_resource { return buffer(bytes); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WINDOWS]

auto viewport_of(const vector_view& view) -> packed_float2 {
    return view.viewport.x > 0.0F && view.viewport.y > 0.0F ? view.viewport : packed_float2{static_cast<float>(view.extent[0]), static_cast<float>(view.extent[1])};
}

auto repeated(const vector_batch& source, const Projective& view, const Box& pixels, packed_float2 viewport) -> std::expected<vector_batch, scheduling_refusal> {
    auto batch = source;
    const bool endless = batch.column.x != 0.0F || batch.column.y != 0.0F;
    const auto shown = [&] {
        const auto space = Projective::of(batch.transform);
        const auto reached = pixels.grown(static_cast<double>(batch.margin + batch.viewport_margin * std::max(viewport.x, viewport.y)));
        const auto drawing = view.before(reached).shared(Box::of(batch.clip)).grown(static_cast<double>(batch.drawing_margin));
        return std::is_eq(space.determinant() <=> 0.0) ? Box{} : batch.drawing_margin > 0.0F ? space.before(drawing) : (view * space).before(reached).shared(space.before(drawing));
    };
    const auto counted = [&](const Box& seen) {
        const auto one = Box::of(batch.bounds);
        const auto column = wide(batch.column);
        const auto row = wide(batch.row);
        const bool rowed = std::abs(column.x * row.y - column.y * row.x) > 0;
        const Projective lattice{.across = graphics::shading::Vector3::of(column, 0), .down = graphics::shading::Vector3::of(rowed ? row : simd_double2{-column.y, column.x}, 0)};
        const auto cells = lattice.before({.low = seen.low - one.high, .high = seen.high - one.low});
        const auto shift = static_cast<double>(batch.row_shift);
        const auto left = std::floor(cells.low.x - std::max(shift, 0.0));
        const auto top = rowed ? std::floor(cells.low.y) : 0.0;
        const auto across = std::max(std::ceil(cells.high.x - std::min(shift, 0.0)) - left + 1, 0.0);
        const auto down = rowed ? std::max(std::ceil(cells.high.y) - top + 1, 0.0) : 1.0;
        return within("instances.column", across * down, 0.0, static_cast<double>(instance_limit)).transform([&] {
            batch.cell[0] = static_cast<std::int32_t>(left);
            batch.cell[1] = static_cast<std::int32_t>(top);
            batch.cells[0] = std::max(static_cast<std::uint32_t>(across), 1U);
            batch.cells[1] = static_cast<std::uint32_t>(down);
            return batch;
        });
    };
    const auto seen = endless ? shown() : Box{};
    batch.cells[1] = endless ? 0U : batch.cells[1];
    return seen.empty() ? std::expected<vector_batch, scheduling_refusal>{batch} : counted(seen);
}

auto copies_of(const vector_batch& batch) -> std::uint64_t { return std::uint64_t{batch.cells[0]} * batch.cells[1] * std::max(batch.placement_count, 1U); }

auto place_in(const vector_batch& batch, std::uint32_t copy, std::span<const vector_placement> placements) -> Projective {
    const auto each = std::max(batch.placement_count, 1U);
    const auto repeat = copy / each;
    const auto across = static_cast<double>(batch.cell[0]) + (repeat % batch.cells[0]);
    const auto row = repeat / batch.cells[0];
    const auto down = static_cast<double>(batch.cell[1]) + row;
    const auto shifted = across + std::abs(std::fmod(down, 2.0)) * static_cast<double>(batch.row_shift);
    auto own = batch.placement_count > 0U ? Projective::of(placements[batch.first_placement + copy % each].transform) : Projective{};
    own.origin = own.origin + graphics::shading::Vector3::of(shifted * wide(batch.column) + down * wide(batch.row), 0);
    return Projective::of(batch.transform) * own;
}

MEANING("Measures in the view the strokes no single scale gives the lengths of") auto measure_in(Window& window, const Block& block, const Projective& view) -> void {
    const auto& header = block.header();
    const auto items = block.rows<vector_item>(header.items);
    const auto contours = block.rows<vector_contour>(header.contours);
    const auto spans = block.rows<vector_span>(header.spans);
    std::ranges::for_each(window.batches, [&](const vector_batch& batch) {
        const auto inside = [&](const vector_rows& rows) {
            const auto named = block.rows<std::uint32_t>(rows);
            const auto first = std::ranges::lower_bound(named, batch.first_item);
            return std::ranges::subrange(first, std::ranges::lower_bound(first, named.end(), batch.first_item + batch.item_count));
        };
        const auto own = inside(header.measured);
        const auto uneven = inside(header.uneven);
        std::ranges::for_each(std::views::indices(own.empty() ? 0U : static_cast<std::uint32_t>(copies_of(batch))), [&](std::uint32_t copy) {
            const auto drawing = place_in(batch, copy, block.rows<vector_placement>(header.placements));
            const auto placed = view * drawing;
            std::ranges::for_each(placed.even() ? uneven : own, [&](std::uint32_t row) {
                const auto& item = items[row];
                const auto place = window.spans.size();
                const auto last = spans[item.first_curve + item.curve_count - 1U].contour;
                window.measured.push_back({.instance = batch.first_instance + copy * batch.item_count + row - batch.first_item, .first_span = static_cast<std::uint32_t>(place)});
                window.spans.resize(place + item.curve_count);
                measure(block.rows<vector_curve>(header.curves),
                    contours.first(last + 1U),
                    spans[item.first_curve].contour,
                    (block.rows<vector_stroke>(header.strokes)[item.stroke].unit == vector_unit_drawing ? drawing : placed) * Projective::of(item.transform),
                    std::span{window.spans}.subspan(place));
            });
        });
    });
    std::ranges::sort(window.measured, std::ranges::less{}, &vector_measured_instance::instance);
}

auto root_of(const Block& block, const vector_view& view) -> std::uint32_t {
    const auto& header = block.header();
    const auto firsts = block.rows<std::uint32_t>(header.nodes);
    const auto items = block.rows<vector_item>(header.items);
    const auto levels = block.rows<vector_level>(header.levels);
    const auto first = firsts[view.first_node];
    const auto whole = view.first_node == 0U || first >= items.size();
    const auto around = [&] {
        const auto& item = items[first];
        return item.paint == vector_none ? levels[item.level].parent : item.level;
    };
    return whole ? std::uint32_t{vector_none} : around();
}

auto windowed(const Block& block, const vector_view& view, std::uint32_t row, std::uint64_t wanted) -> std::expected<std::vector<Window>, scheduling_refusal> {
    const auto& header = block.header();
    const auto firsts = block.rows<std::uint32_t>(header.nodes);
    const auto drawn = block.rows<std::uint64_t>(header.drawn);
    const auto projection = Projective::of(view.transform);
    const auto margin = [&] { return static_cast<std::int64_t>(std::ceil(view.spread)); };
    const auto count = [&](std::uint32_t extent) { return vector_steps(extent + static_cast<std::uint32_t>(2 * margin()), vector_window_side); };
    const auto made = [&](std::uint32_t at) -> std::expected<Window, scheduling_refusal> {
        const auto left = std::int64_t{at % count(view.extent[0])} * vector_window_side - margin();
        const auto top = std::int64_t{at / count(view.extent[0])} * vector_window_side - margin();
        const auto across = Window_side::cut(left, margin(), view.extent[0], view.origin[0], view.place[0]);
        const auto down = Window_side::cut(top, margin(), view.extent[1], view.origin[1], view.place[1]);
        const Box pixels{.low = {0, 0}, .high = {static_cast<double>(across.extent), static_cast<double>(down.extent)}};
        const auto placed = projection.from(simd_double2{static_cast<double>(across.origin), static_cast<double>(down.origin)});
        const auto first = firsts[view.first_node];
        const auto end = firsts[view.node_count == 0U ? firsts.size() - 1U : view.first_node + view.node_count];
        Window window{};
        const auto accumulated = [&](std::uint64_t instances, const vector_batch& whole) {
            return repeated(whole, placed, pixels, viewport_of(view)).and_then([&](vector_batch batch) {
                const auto low = std::max(batch.first_item, first);
                const auto high = std::max(std::min(batch.first_item + batch.item_count, end), low);
                const auto copies = copies_of(batch);
                const auto curves = window.curves + (drawn[high] - drawn[low]) * copies;
                const auto total = instances + copies * (high - low);
                batch.item_count = high - low;
                batch.first_item = low;
                batch.first_instance = static_cast<std::uint32_t>(instances);
                batch.first_placed_level = window.record.level_count;
                return within("views", std::max(total, curves), 0U, instance_limit).transform([&] {
                    window.record.level_count += static_cast<std::uint32_t>(copies * batch.level_count);
                    window.curves = static_cast<std::uint32_t>(curves);
                    window.batches.push_back(batch);
                    return total;
                });
            });
        };
        return data::outcomes::fold(block.rows<vector_batch>(header.batches), std::uint64_t{}, accumulated).transform([&](std::uint64_t instances) {
            const auto& color = view.background;
            auto& record = window.record;
            record.matrix = placed.packed();
            record.viewport = viewport_of(view);
            record.background = header.inks == 0U ? packed_float4{color.x * color.w, color.y * color.w, color.z * color.w, color.w} : packed_float4{color.w, color.w, color.w, color.w};
            std::ranges::copy(std::array{static_cast<std::uint32_t>(across.origin), static_cast<std::uint32_t>(down.origin)}, std::begin(record.origin));
            std::ranges::copy(std::array{across.extent, down.extent}, std::begin(record.extent));
            std::ranges::copy(std::array{across.first, down.first}, std::begin(record.first));
            std::ranges::copy(std::array{across.drawn, down.drawn}, std::begin(record.drawn));
            std::ranges::copy(std::array{across.place, down.place}, std::begin(record.place));
            record.root = root_of(block, view);
            record.batch_count = static_cast<std::uint32_t>(window.batches.size());
            record.instance_count = static_cast<std::uint32_t>(instances);
            record.regions = std::max(view.regions, 2U);
            record.flatness = view.flatness;
            record.dither = view.dither;
            record.encoding = header.encoding;
            window.part = {
                .corner = {static_cast<float>(left + margin()), static_cast<float>(top + margin())},
                .extent = static_cast<float>(std::max(view.extent[0], view.extent[1]) + 2 * margin()),
                .reach = view.spread,
                .first = 0U,
            };
            window.view = row - 1U;
            window.stroked = view.strokes != 0U;
            window.tiles = vector_steps(across.extent, vector_tile_side) * vector_steps(down.extent, vector_tile_side);
            measure_in(window, block, placed);
            record.span_count = static_cast<std::uint32_t>(window.measured.size());
            return std::move(window);
        });
    };
    const auto nodes = static_cast<double>(firsts.size() - 1U);
    return every(within("views.first_node", view.first_node, 0.0, nodes),
        within("views.node_count", static_cast<double>(view.first_node) + view.node_count, 0.0, nodes),
        within("views.regions", view.regions, 0.0, vector_sample_rows * vector_sample_columns),
        within("views.spread", view.spread, std::ranges::any_of(distances, [wanted](auto role) { return includes(wanted, role); }) ? std::numeric_limits<float>::min() : 0.0F, spread_limit),
        within("views.strokes", view.strokes, includes(wanted, vector_picture_role_stroke) ? 1U : 0U, 1U))
        .and_then([&] { return data::outcomes::traverse(std::views::indices(count(view.extent[0]) * count(view.extent[1])), made); })
        .transform_error([row](scheduling_refusal refusal) {
            refusal.row = refusal.row == 0U ? row : refusal.row;
            return refusal;
        });
}

// --- [ROOM]

auto guessed(const Window& window, std::size_t windows) -> vector_room {
    const auto share = [&](std::uint32_t whole) { return whole / static_cast<std::uint32_t>(windows) + 1024U; };
    const auto pieces = share(window.curves);
    const auto arcs = 2U * pieces;
    const auto strips = 4U * share(window.record.instance_count);
    const vector_room room{
        .placed = window.record.instance_count,
        .curves = window.curves,
        .pieces = pieces,
        .arcs = arcs,
        .strips = strips,
        .tiles = arcs,
        .crowded = 1024U,
        .row_shapes = strips,
        .references = 4U * strips,
        .segments = arcs,
        .middles = window.stroked ? arcs : 0U,
        .edges = window.reaches() ? arcs : 0U,
    };
    return window.record.instance_count > 0U ? room : vector_room{};
}

auto fields(const vector_room& room) { return std::bit_cast<std::array<std::uint32_t, sizeof(vector_room) / sizeof(std::uint32_t)>>(room); }

auto fits(const vector_totals& totals) -> bool {
    return std::ranges::all_of(std::views::zip(fields(totals.found), fields(totals.room)), [](const auto& pair) static { return std::get<0>(pair) <= std::get<1>(pair); });
}

auto widened(const vector_totals& totals) -> vector_room {
    auto room = fields(totals.room);
    std::ranges::transform(fields(totals.found), room, room.begin(), [](std::uint32_t found, std::uint32_t held) static { return found > held ? found + found / 4U : held; });
    return std::bit_cast<vector_room>(room);
}

auto eased(const vector_totals& totals) -> vector_room {
    auto room = fields(totals.found);
    std::ranges::for_each(room, [](std::uint32_t& found) static { found += found / 4U + 1024U; });
    return std::bit_cast<vector_room>(room);
}

// --- [BUFFERS]

struct Kept_buffer {
    vector_picture_role role;
    std::uint64_t (*bytes)(const Window&);
};

template <auto Count, typename Row>
constexpr auto room_of = [](const Window& window) static { return std::uint64_t{window.record.room.*Count} * sizeof(Row); };

constexpr std::array kept_buffers{
    Kept_buffer{.role = vector_picture_role_counts, .bytes = [](const Window&) static { return std::uint64_t{sizeof(vector_totals)}; }},
    Kept_buffer{.role = vector_picture_role_levels, .bytes = [](const Window& window) static { return std::uint64_t{window.record.level_count} * sizeof(vector_level); }},
    Kept_buffer{.role = vector_picture_role_placed, .bytes = room_of<&vector_room::placed, vector_placed>},
    Kept_buffer{.role = vector_picture_role_strips, .bytes = room_of<&vector_room::strips, vector_strip>},
    Kept_buffer{.role = vector_picture_role_tiles, .bytes = room_of<&vector_room::tiles, vector_tile>},
    Kept_buffer{.role = vector_picture_role_arcs, .bytes = room_of<&vector_room::arcs, vector_arc>},
    Kept_buffer{.role = vector_picture_role_crowded, .bytes = room_of<&vector_room::crowded, vector_crowded_tile>},
    Kept_buffer{.role = vector_picture_role_lists, .bytes = [](const Window& window) static { return std::uint64_t{window.tiles} * (sizeof(vector_tile_list) + sizeof(std::uint32_t)); }},
    Kept_buffer{.role = vector_picture_role_references, .bytes = room_of<&vector_room::references, vector_reference>},
    Kept_buffer{.role = vector_picture_role_segments, .bytes = room_of<&vector_room::segments, vector_segment>},
    Kept_buffer{.role = vector_picture_role_middles, .bytes = room_of<&vector_room::middles, vector_edge>},
    Kept_buffer{.role = vector_picture_role_edges, .bytes = room_of<&vector_room::edges, vector_edge>}
};

static_assert(std::ranges::all_of(std::views::indices(kept_buffers.size()), [](std::size_t at) static { return kept_buffers[at].role == vector_picture_role_counts + at; }));

struct Tree_kind {
    std::span<const vector_picture_role> results;
    vector_picture_role rows;
    const char* function;
    std::uint32_t vector_room::* count;
    bool (*grows)(const vector_view&);
};

constexpr std::array tree_kinds{
    Tree_kind{
        .results = distances,
        .rows = vector_picture_role_edges,
        .function = "vector_distances",
        .count = &vector_room::edges,
        .grows = [](const vector_view& view) static { return view.spread > 0.0F; }
    },
    Tree_kind{.results = stroke_places, .rows = vector_picture_role_middles, .function = "vector_stroke_places", .count = &vector_room::middles, .grows = [](const vector_view& view) static {
                  return view.strokes != 0U;
              }}
};

auto leaves_of(std::span<const Window> windows, std::span<const vector_totals> totals, std::size_t views) -> std::vector<std::uint64_t> {
    std::vector<std::uint64_t> leaves(views * tree_kinds.size());
    std::ranges::for_each(std::views::zip(windows, totals), [&](const auto& row) {
        const auto& [window, held] = row;
        const auto own = std::span{leaves}.subspan(window.view * tree_kinds.size(), tree_kinds.size());
        std::ranges::transform(own, tree_kinds, own.begin(), [&](std::uint64_t before, const Tree_kind& kind) { return before + held.found.*kind.count; });
    });
    return leaves;
}

// --- [PASSES]

class Picture_plan {
public:
    Picture_plan(Plan& plan, const Block& block, const vector_viewing& viewing, std::span<const Window> windows [[clang::lifetimebound]])
        : plan_{std::ref(plan)}, block_{block}, viewing_{viewing}, windows_{windows}, drawing_{.resource = plan.supplied(vector_picture_role_drawing, buffer(block.bytes.size()))} {
        kept_.reserve(kept_buffers.size());
        std::ranges::transform(kept_buffers, std::back_inserter(kept_), [&](const Kept_buffer& held) { return Shared_buffer{held.role, windows | std::views::transform(held.bytes)}; });
    }

    // --- [COUNTING]

    auto count() -> void {
        const auto resources = kept_ | std::views::transform([this](const Shared_buffer& held) { return made(held); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(windows_.size()), [&](std::size_t at) { count(windows_[at], kept(resources, at)); });
    }

    // --- [RESULTS]

    auto draw(std::span<const vector_totals> totals, std::span<const std::uint64_t> leaves, const scheduling_request& request, std::optional<const vector_query&> query) -> void {
        const auto resources = kept_ | std::views::transform([this](const Shared_buffer& held) {
            return held.role == vector_picture_role_counts ? Resource::none : held.empty ? made(held) : plan_.get().required(held.role, held.content());
        }) | std::ranges::to<std::vector>();
        const Shared_buffer areas{
            vector_picture_role_areas, totals | std::views::transform([](const vector_totals& held) static { return std::uint64_t{held.areas} * vector_tile_pixels * sizeof(std::uint32_t); })
        };
        const auto views = borrowed(viewing_.views, viewing_.view_count);
        const auto grows = [&](std::size_t tree) { return tree_kinds[tree % tree_kinds.size()].grows(views[tree / tree_kinds.size()]); };
        const auto tree_size = [&](std::size_t tree) { return grows(tree) ? std::uint64_t{field_outline_tree_size(static_cast<std::uint32_t>(leaves[tree]))} : 0U; };
        const Shared_buffer trees{vector_picture_role_trees, std::views::indices(leaves.size()) | std::views::transform(tree_size)};
        const bool filled = areas.empty || plan_.get().holds(areas.role);
        const bool grown = trees.empty || plan_.get().holds(trees.role);
        const auto area_rows = made(areas);
        const auto tree_rows = made(trees);
        const auto ramps = ramp_rows();
        const auto results = results_of(request);
        const auto film = [&](vector_picture_role role) { return plan_.get().wants(role) ? plan_.get().result(role, plane(scheduling_format_any, request.width, request.height)) : Resource::none; };
        const std::array films{film(vector_picture_role_inks), film(vector_picture_role_later_inks)};
        const auto shows = [this](std::size_t at) { return windows_[at].record.drawn[0] > 0U && windows_[at].record.drawn[1] > 0U; };
        const auto seen = std::views::indices(windows_.size()) | std::views::filter(shows) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(filled ? 0UZ : windows_.size()), [&](std::size_t at) { fill(windows_[at], totals[at], kept(resources, at), slice(area_rows, areas, at)); });
        std::ranges::for_each(std::views::indices(grown ? 0UZ : leaves.size()) | std::views::filter(grows),
            [&](std::size_t tree) { grow(tree, static_cast<std::uint32_t>(leaves[tree]), totals, resources, slice(tree_rows, trees, tree)); });
        const auto draw_window = [&](std::size_t at, const vector_window& record, std::span<const Result> targets) {
            composite(windows_[at], record, totals[at], kept(resources, at), slice(area_rows, areas, at), ramps, targets, request);
        };
        std::ranges::for_each(std::span{seen}.first(results.empty() ? 0UZ : seen.size()), [&](std::size_t at) { draw_window(at, windows_[at].record, results); });
        auto plates = std::views::indices(films.size()) | std::views::filter([&](std::size_t index) { return films[index] != Resource::none; });
        const bool separates = !plates.empty();
        std::ranges::for_each(std::span{seen}.first(separates ? seen.size() : 0UZ), [&](std::size_t at) {
            const auto& window = windows_[at];
            const auto inks = std::uint32_t{block_.header().inks};
            std::array<Resource, (vector_ink_limit + 2U) / 3U> layers{};
            const auto needed = [&](std::uint32_t row) { return (row < 2U && films.front() != Resource::none) || (row > 0U && films.back() != Resource::none); };
            std::ranges::for_each(std::views::indices(vector_steps(inks, 3U)) | std::views::filter(needed), [&](std::uint32_t row) {
                auto record = window.record;
                record.first_ink = 3U * row;
                std::ranges::fill(record.place, 0U);
                layers[row] = plan_.get().scratch(plane(scheduling_format_rgba32_float, record.drawn[0], record.drawn[1]));
                draw_window(at, record, std::array{Result{.slot = vector_result_constant_color, .resource = layers[row]}});
            });
            std::ranges::for_each(plates, [&](std::size_t index) {
                auto record = window.record;
                record.first_ink = static_cast<std::uint32_t>(index) * 4U;
                const auto next = layers[index + 1U] == Resource::none ? layers[index] : layers[index + 1U];
                plan_.get().add(over({.function = "vector_films"}, record.drawn[0], record.drawn[1]),
                    {texture(0U, layers[index]), texture(1U, next), texture(2U, films[index], scheduling_access_updated)},
                    {.records = {Record{record}, Record{inks}}});
            });
        });
        const auto wanted = [this](vector_picture_role role) { return plan_.get().wants(role); };
        std::ranges::for_each(std::views::indices(tree_kinds.size()), [&](std::size_t number) {
            const auto& kind = tree_kinds[number];
            std::ranges::for_each(kind.results | std::views::filter(wanted), [&](vector_picture_role role) {
                const auto target = plan_.get().result(role, plane(scheduling_format_any, request.width, request.height));
                std::ranges::for_each(seen, [&](std::size_t at) {
                    const auto tree = windows_[at].view * tree_kinds.size() + number;
                    search(kind, windows_[at], kept(resources, at), slice(tree_rows, trees, tree), target, role);
                });
            });
        });
        std::ranges::for_each(query, [&](const vector_query& requested) { answer(requested, totals, resources); });
    }

private:
    struct Result {
        std::uint32_t slot;
        Resource resource;
    };

    static auto slice(Resource resource, const Shared_buffer& held, std::size_t at) -> Slice { return {.resource = resource, .offset = held.offsets[at]}; }

    auto kept(std::span<const Resource> resources, std::size_t window) const -> std::array<Slice, kept_buffers.size()> {
        std::array<Slice, kept_buffers.size()> slices{};
        std::ranges::transform(resources, kept_, slices.begin(), [window](Resource resource, const Shared_buffer& held) { return slice(resource, held, window); });
        return slices;
    }

    auto scratch(const scheduling_resource& content) -> Slice { return {.resource = plan_.get().scratch(content)}; }

    static auto over(scheduling_pass pass, std::uint32_t width, std::uint32_t height = 1U) -> scheduling_pass {
        std::ranges::copy(std::array{width, height, 1U}, std::begin(pass.grid));
        std::ranges::copy(pass.unit == scheduling_unit_groups ? std::array{simd_group, 1U, 1U} : std::array<std::uint32_t, 3>{}, std::begin(pass.group));
        pass.cut = scheduling_axis_flags_all;
        return pass;
    }

    static auto bound(std::span<const Slice> slices, std::span<const std::uint32_t> slots = {}) -> std::vector<scheduling_argument> {
        return std::views::indices(slices.size())
               | std::views::transform([=](std::size_t at) { return storage(slots.empty() ? static_cast<std::uint32_t>(at) : slots[at], slices[at].resource, slices[at].access, slices[at].offset); })
               | std::ranges::to<std::vector>();
    }

    auto state(const scheduling_pass& pass, std::initializer_list<Slice> slices, std::initializer_list<Record> records) -> void {
        auto arguments = pass.grid[0] > 0U && pass.grid[1] > 0U ? std::optional{bound(slices)} : std::nullopt;
        std::ranges::for_each(arguments, [&](auto& bindings) { plan_.get().add(pass, std::move(bindings), {.records = records}); });
    }

    auto count(const Window& window, const std::array<Slice, kept_buffers.size()>& rows) -> void {
        const auto& [totals, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const auto& record = window.record;
        const auto& room = record.room;
        const auto instances = record.instance_count;
        const auto grid = std::array{vector_steps(record.extent[0], vector_tile_side), vector_steps(record.extent[1], vector_tile_side)};
        const std::array counted{scratch(counts(instances)), scratch(counts(instances)), scratch(counts(instances))};
        const auto pieces = scratch(buffer(std::uint64_t{room.pieces} * sizeof(vector_piece)));
        const auto row_table = scratch(buffer(std::uint64_t{grid[1]} * sizeof(vector_row_shapes)));
        const auto row_shapes = scratch(buffer(std::uint64_t{room.row_shapes} * sizeof(std::uint32_t)));
        const Record stated{record};
        const Record batches{window.batches};
        const auto measured = listed(window.measured, vector_measured_instance{});
        const auto spans = listed(window.spans, vector_span{});
        const Slice deep{.resource = lists.resource, .offset = lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};

        // --- [PLACING]

        state(over({.function = "vector_window_open"}, 1U), {totals.written()}, {stated});
        state(over({.function = "vector_place_levels"}, record.level_count), {drawing_, levels.written()}, {stated, batches});
        state(over({.function = "vector_place_counts"}, instances), {drawing_, counted[0].written(), counted[1].written(), counted[2].written()}, {stated, batches});
        const auto before = [&](const Slice& held) -> Slice { return instances > 0U ? Slice{.resource = summed(plan_, held.resource, instances)} : held; };
        const std::array sums{before(counted[0]), before(counted[1]), before(counted[2])};
        state(
            over({.function = "vector_place"}, instances), {drawing_, sums[0], sums[1], sums[2], placed.written(), strips.written(), levels.updated(), totals.updated()}, {stated, batches, measured});

        // --- [OUTLINES]

        const auto traced = instances > 0U ? 1U : 0U;
        state(over({.function = "vector_pieces"}, traced * room.curves), {drawing_, placed, pieces.written(), totals.updated()}, {stated, spans});
        state(over({.function = "vector_arcs"}, traced * room.pieces), {drawing_, placed, pieces, arcs.written(), totals.updated()}, {stated, spans});
        state(over({.function = "vector_middles"}, window.stroked ? traced * room.pieces : 0U),
            {drawing_, levels, placed, pieces, middles.written(), totals.updated()},
            {stated, Record{window.part}, spans});

        // --- [TILES]

        state(over({.function = "vector_crossings"}, traced * room.arcs), {placed, arcs, strips.updated(), totals}, {stated});
        state(over({.function = "vector_tile_rows"}, traced * room.strips), {strips.updated(), tiles.written(), totals.updated()}, {stated});
        state(over({.function = "vector_tile_counts"}, traced * room.arcs), {placed, arcs, strips, tiles.updated(), totals}, {stated});
        state(over({.function = "vector_tile_windings"}, traced * room.strips), {drawing_, placed, strips.updated(), tiles.updated(), crowded.written(), totals.updated()}, {stated});
        state(over({.function = "vector_segments"}, traced * room.arcs), {placed, arcs, strips, tiles.updated(), segments.written(), totals}, {stated});

        // --- [LISTS]

        state(over({.function = "vector_row_lists", .unit = scheduling_unit_groups}, grid[1]), {drawing_, placed, row_table.written(), row_shapes.written(), totals.updated()}, {stated});
        state(over({.function = "vector_tile_lists", .unit = scheduling_unit_groups}, vector_steps(grid[0], vector_strip_tiles), grid[1]),
            {drawing_, placed, strips, levels, row_table, row_shapes, lists.written(), deep.written(), references.written(), totals.updated()},
            {stated});

        // --- [EDGES]

        state(over({.function = "vector_edges"}, window.reaches() ? traced * room.arcs : 0U),
            {drawing_, levels, placed, strips, tiles, arcs, segments, lists, references, edges.written(), totals.updated()},
            {stated});
    }

    auto made(const Shared_buffer& held) -> Resource {
        return held.empty ? plan_.get().scratch(held.content()) : plan_.get().holds(held.role) ? plan_.get().supplied(held.role, held.content()) : plan_.get().result(held.role, held.content());
    }

    auto ramp_rows() -> std::array<Slice, 4> {
        const auto& header = block_.header();
        const Shared_buffer ramps{
            vector_picture_role_ramps,
            std::array{
                std::uint64_t{header.mixed_stops} * sizeof(vector_ramp_stop),
                std::uint64_t{header.mixed_points} * sizeof(vector_mesh_point),
                std::uint64_t{header.mixed_points} * vector_boxes_a_point * sizeof(packed_float4),
                std::uint64_t{header.mixed_sites} * sizeof(vector_color_site),
            }
        };
        const auto held = made(ramps);
        const std::array rows{slice(held, ramps, 0U), slice(held, ramps, 1U), slice(held, ramps, 2U), slice(held, ramps, 3U)};
        const auto paints = block_.rows<vector_paint>(header.paints);
        const auto mixing = [&](scheduling_pass pass) {
            pass.origin[1] > 0U ? state(pass, {drawing_, rows[0].updated(), rows[1].updated(), rows[3].updated()}, {})
                                : state(pass, {drawing_, rows[0].written(), rows[1].written(), rows[3].written()}, {});
        };
        const auto mixed = plan_.get().holds(ramps.role) || ramps.empty ? 0U : static_cast<std::uint32_t>(paints.size());
        mixing(over({.function = "vector_ramps"}, mixed));
        std::ranges::for_each(std::views::indices(mixed), [&](std::uint32_t paint) {
            std::ranges::for_each(std::views::indices(vector_ramp_continuations(paints[paint])), [&](std::uint32_t part) {
                auto pass = over({.function = "vector_ramps"}, 1U);
                pass.origin[0] = paint;
                pass.origin[1] = part + 1U;
                mixing(pass);
            });
        });
        const auto patches =
            paints | std::views::transform([](const vector_paint& paint) static { return paint.kind == vector_paint_kind_mesh ? vector_mesh_patches(paint.count, paint.columns) : 0U; });
        const auto most = std::ranges::fold_left(patches, 0U, [](std::uint32_t greatest, std::uint32_t next) static { return std::max(greatest, next); });
        constexpr auto patch_level = std::uint32_t{2};
        const auto needed = [&](std::uint32_t level) { return level == patch_level || vector_mesh_boxes(most, level - 1U) > 1U; };
        std::ranges::for_each(std::views::iota(patch_level, vector_box_levels + 1U) | std::views::take_while(needed), [&](std::uint32_t level) {
            const auto boxes = level == patch_level ? rows[2].written() : rows[2].updated();
            state(over({.function = "vector_mesh_boxes_over"}, vector_mesh_boxes(most, level), mixed), {drawing_, boxes}, {Record{level}});
        });
        return rows;
    }

    auto fill(const Window& window, const vector_totals& totals, const std::array<Slice, kept_buffers.size()>& rows, const Slice& areas) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const Record stated{window.record};
        const auto checkpoints =
            scratch(buffer(std::max(std::uint64_t{totals.partitioned}, std::uint64_t{1}) * vector_tile_pixels * vector_sample_rows * vector_sample_columns * sizeof(std::int32_t)));
        const auto cover = [&](std::uint32_t count, const vector_dense_request& request) {
            state(over({.function = "vector_dense_areas"}, vector_tile_pixels, count), {drawing_, placed, tiles, segments, crowded, areas.updated(), checkpoints.updated()}, {stated, Record{request}});
        };
        cover(totals.dense, {.chunk = 0U, .tail = 0U});
        std::ranges::for_each(std::views::indices(totals.partitioned > 0U ? vector_steps(totals.most, vector_dense_segments) : 0U),
            [&](std::uint32_t chunk) { cover(totals.partitioned, {.chunk = chunk, .tail = window.record.room.crowded}); });
    }

    auto windows_of(std::size_t view) const {
        const auto own = std::ranges::equal_range(windows_, view, std::ranges::less{}, &Window::view);
        const auto first = static_cast<std::size_t>(own.begin() - windows_.begin());
        return std::views::iota(first, first + own.size());
    }

    auto grow(std::size_t tree, std::uint32_t leaves, std::span<const vector_totals> totals, std::span<const Resource> resources, const Slice& made) -> void {
        const auto& kind = tree_kinds[tree % tree_kinds.size()];
        const auto capacity = std::max(leaves, 1U);
        const auto pairs = scratch(buffer(std::uint64_t{capacity} * 2U * sizeof(std::uint32_t), leaves == 0U));
        const auto gathered = scratch(buffer(std::uint64_t{capacity} * sizeof(vector_edge), leaves == 0U));
        vector_distance_part part{};
        std::ranges::for_each(windows_of(tree / tree_kinds.size()), [&](std::size_t at) {
            const auto count = totals[at].found.*kind.count;
            part.corner = windows_[at].part.corner;
            part.extent = windows_[at].part.extent;
            state(over({.function = "vector_tree_keys"}, count), {kept(resources, at)[kind.rows - vector_picture_role_counts], pairs.written(), gathered.written()}, {Record{part}});
            part.first += count;
        });
        const auto ordered = leaves > 1U ? sorted(plan_, pairs.resource, {.capacity = leaves, .first = 0U, .last = 32U, .descending = 0U}) : pairs.resource;
        const auto layout = field_outline_tree_layout(leaves, edge_seam);
        const Record stated{layout};
        state(over({.function = "vector_tree_leaves"}, capacity), {Slice{.resource = ordered}, gathered, made.written()}, {stated});
        const auto firsts = std::span{layout.first_node}.first(layout.level_count);
        std::ranges::for_each(std::views::indices(layout.level_count), [&](std::uint32_t level) {
            const auto end = level + 1U < layout.level_count ? firsts[level + 1U] : layout.node_count;
            state(over({.function = "vector_tree_nodes"}, end - firsts[level]), {made.updated()}, {stated, Record{level}});
        });
    }

    auto search(const Tree_kind& kind, const Window& window, const std::array<Slice, kept_buffers.size()>& rows, const Slice& tree, Resource target, vector_picture_role role) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        auto arguments = bound(std::array{tree, drawing_, levels, placed, strips, tiles, segments, lists, references});
        arguments.push_back(texture(0U, target, scheduling_access_updated));
        Reads reads{.records = {Record{window.record}, Record{window.part}}};
        reads.constants.resize(role == vector_picture_role_multichannel_distance ? 1UZ : 0UZ, constant(vector_result_constant_multichannel, true));
        plan_.get().add(over({.function = kind.function}, window.record.drawn[0], window.record.drawn[1]), std::move(arguments), reads);
    }

    auto answer(const vector_query& query, std::span<const vector_totals> totals, std::span<const Resource> resources) -> void {
        const auto own = windows_of(query.view);
        const auto rows = std::uint64_t{query.point_count} * query.hit_count;
        const Slice points{.resource = plan_.get().required(vector_picture_role_points, buffer(std::uint64_t{query.point_count} * sizeof(packed_float2)))};
        const Slice hits{.resource = plan_.get().result(vector_picture_role_hits, buffer(rows * sizeof(vector_hit)))};
        const auto found = scratch(buffer(rows * own.size() * sizeof(vector_found)));
        const auto count = static_cast<std::uint32_t>(own.size());
        std::ranges::for_each(own, [&](std::size_t at) {
            const auto& window = windows_[at];
            const auto [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = kept(resources, at);
            const vector_query_part part{.query = query, .window = static_cast<std::uint32_t>(at - own.front()), .window_count = count, .placed_count = totals[at].found.placed};
            state(over({.function = "vector_query_window", .unit = scheduling_unit_groups}, query.point_count),
                {drawing_, levels, placed, strips, tiles, segments, points, found.written(), lists, references},
                {Record{window.record}, Record{window.batches}, Record{part}});
        });
        state(over({.function = "vector_query_hits"}, query.point_count), {found, hits.written()}, {Record{vector_query_part{.query = query, .window_count = count}}});
    }

    auto results_of(const scheduling_request& request) -> std::vector<Result> {
        constexpr std::array roles{
            std::pair{vector_result_constant_color, vector_picture_role_color},
            std::pair{vector_result_constant_coverage, vector_picture_role_coverage},
            std::pair{vector_result_constant_identity, vector_picture_role_identity}
        };
        return roles | std::views::filter([this](const auto& held) { return plan_.get().wants(held.second); }) | std::views::transform([&](const auto& held) {
            return Result{.slot = held.first, .resource = plan_.get().result(held.second, plane(scheduling_format_any, request.width, request.height))};
        }) | std::ranges::to<std::vector>();
    }

    auto composite(const Window& window,
        const vector_window& record,
        const vector_totals& totals,
        const std::array<Slice, kept_buffers.size()>& rows,
        const Slice& areas,
        const std::array<Slice, 4>& ramps,
        std::span<const Result> results,
        const scheduling_request& request) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const std::array read{drawing_, levels, placed, strips, tiles, segments, areas, lists, references, ramps[0], ramps[1], ramps[2], ramps[3]};
        const Record stated{record};
        const Record batches{window.batches};
        const auto constants = std::array{vector_result_constant_color, vector_result_constant_coverage, vector_result_constant_identity}
                               | std::views::transform([&](vector_result_constant index) { return constant(index, std::ranges::contains(results, std::uint32_t{index}, &Result::slot)); })
                               | std::ranges::to<std::vector>();
        const auto textures = [&](std::vector<scheduling_argument> arguments, bool first) {
            std::ranges::transform(results, std::back_inserter(arguments), [&](const Result& result) {
                const bool film = block_.header().inks != 0U && result.slot == vector_result_constant_color;
                return texture(result.slot, result.resource, first && film ? scheduling_access_written : scheduling_access_updated);
            });
            return arguments;
        };
        const auto held = block_.header().depth + 1U;
        const auto pixel_bytes = std::uint64_t{vector_progress_bytes} + std::uint64_t{held} * vector_held_bytes;
        const auto memory = viewing_.scratch != 0U ? viewing_.scratch : usual_scratch;
        const auto batch = std::min(static_cast<std::uint32_t>(std::clamp(memory / (pixel_bytes * vector_tile_pixels), std::uint64_t{1}, std::uint64_t{vector_none})), std::max(totals.deep, 1U));
        const auto saved = [&](std::uint64_t bytes) { return scratch(buffer(std::uint64_t{batch} * vector_tile_pixels * bytes)); };
        const auto progress = saved(vector_progress_bytes);
        const auto open_levels = saved(std::uint64_t{held} * vector_held_bytes);
        const Slice deep{.resource = lists.resource, .offset = lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};
        const auto rounds = vector_steps(totals.steps, vector_composite_steps);
        const auto each_round = [&](const auto& drawn) {
            std::ranges::for_each(std::views::indices(vector_steps(totals.deep, batch)), [&](std::uint32_t part) {
                std::ranges::for_each(std::views::indices(std::max(rounds, 1U)), [&](std::uint32_t round) {
                    const vector_deep_request asked{.first = part * batch, .round = round, .held = held};
                    std::invoke(drawn, asked, std::min(batch, totals.deep - asked.first));
                });
            });
        };
        const std::array continued{deep, progress.updated(), open_levels.updated()};
        constexpr std::array continued_slots{15U, 16U, 17U};
        const auto written = [&] {
            plan_.get().add(
                over({.function = "vector_composite"}, window.record.drawn[0], window.record.drawn[1]), textures(bound(read), true), {.records = {stated, batches}, .constants = constants});
            each_round([&](const vector_deep_request& asked, std::uint32_t count) {
                auto arguments = bound(read);
                arguments.append_range(bound(continued, continued_slots));
                plan_.get().add(over({.function = "vector_composite_deep"}, vector_tile_pixels, count),
                    textures(std::move(arguments), false),
                    {.records = {stated, batches, Record{asked}}, .constants = constants});
            });
        };
        const auto blended = [&] {
            const scheduling_target target{.resource = std::to_underlying(results.front().resource), .access = scheduling_access_updated};
            const scheduling_draw draw{
                .vertex = "vector_tile_vertex", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            const auto drawn = [&](const scheduling_pass& pass, vector_deep_request asked) {
                asked.page = {static_cast<float>(request.width), static_cast<float>(request.height)};
                auto arguments = bound(read);
                arguments.append_range(bound(continued, continued_slots));
                auto seen = bound(std::array{lists, deep}, std::array{7U, 15U});
                std::ranges::for_each(seen, [](scheduling_argument& argument) static { argument.stage = scheduling_stage_vertex; });
                arguments.append_range(seen);
                plan_.get().add(pass,
                    std::move(arguments),
                    {.records = {
                         Record{record}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                         batches,
                         Record{asked}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                     }});
            };
            drawn({.function = "vector_tile_fragment", .draw = &draw, .grid = {4U, window.tiles, 1U}}, {});
            each_round([&](const vector_deep_request& asked, std::uint32_t count) { drawn({.function = "vector_deep_tile_fragment", .draw = &draw, .grid = {4U, count, 1U}}, asked); });
        };
        viewing_.blended != 0U ? blended() : written();
    }

    std::reference_wrapper<Plan> plan_;
    Block block_;
    vector_viewing viewing_;
    std::span<const Window> windows_;
    Slice drawing_;
    std::vector<Shared_buffer> kept_{};
};

auto makeable(const vector_block& block, const vector_viewing& viewing, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto results = role_mask(vector_picture_role_drawing) - 1U;
    constexpr auto common = role_mask(vector_picture_role_coverage, vector_picture_role_distance, vector_picture_role_multichannel_distance, vector_picture_role_stroke, vector_picture_role_identity);
    const auto colors = block.inks == 0U  ? role_mask(vector_picture_role_color)
                        : block.inks > 4U ? role_mask(vector_picture_role_inks, vector_picture_role_later_inks)
                                          : role_mask(vector_picture_role_inks);
    return every(within("request.wanted", request.wanted & results & ~(common | colors), 0U, 0U), within("blended", viewing.blended, 0U, block.inks == 0U ? 1U : 0U));
}

auto planned(const vector_viewing& viewing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const Block block{*static_cast<const vector_block*>(viewing.drawing)};
    const auto views = borrowed(viewing.views, viewing.view_count);
    const auto query = includes(request.wanted, vector_picture_role_hits) ? std::optional<const vector_query&>{viewing.query} : std::nullopt;
    const auto answerable = [&](const vector_query& requested) {
        return every(within("query.view", requested.view, 0.0, static_cast<double>(viewing.view_count) - 1.0),
            within("query.point_count", requested.point_count, 1U, std::uint32_t{vector_item_limit}),
            within_limits(viewing, requested.hit_count, requested.reach));
    };
    std::vector<Window> windows{};
    const auto gather = [&] {
        return each_row(views, [&](const vector_view& view, std::uint32_t row) {
            return windowed(block, view, row, request.wanted).transform([&](std::vector<Window> made) { std::ranges::move(made, std::back_inserter(windows)); });
        });
    };
    return makeable(block.header(), viewing, request).and_then([&] { return data::outcomes::each(query, answerable); }).and_then(gather).and_then([&] -> std::expected<Plan, scheduling_refusal> {
        static_assert(sizeof(vector_totals) % vector_block_alignment == 0U);
        const auto stated = borrowed(static_cast<const vector_totals*>(viewing.counts), viewing.counts_size / sizeof(vector_totals));
        const auto found = stated.size() == windows.size() ? stated : std::span<const vector_totals>{};
        const bool counted = !found.empty() && includes(request.held, vector_picture_role_lists) && std::ranges::all_of(found, fits);
        const auto fullest = std::ranges::fold_left(found | std::views::transform(&vector_totals::most), 0U, [](std::uint32_t most, std::uint32_t next) static { return std::max(most, next); });
        const auto room_at = [&](std::size_t at) { return counted ? found[at].room : fits(found[at]) ? eased(found[at]) : widened(found[at]); };
        std::ranges::for_each(std::views::indices(windows.size()), [&](std::size_t at) { windows[at].record.room = found.empty() ? guessed(windows[at], windows.size()) : room_at(at); });
        const auto leaves = leaves_of(windows, found, views.size());
        const auto measured = each_row(leaves, [](std::uint64_t held, std::uint32_t) static { return within("views", held, 0U, std::uint32_t{field_tree_leaf_limit}); });
        return every(within("views", fullest, 0.0, static_cast<double>(vector_none) - 1.0), measured).transform([&] {
            auto asked = request;
            constexpr auto kept = role_mask(vector_picture_role_areas) - role_mask(vector_picture_role_counts);
            constexpr auto tables = role_mask(vector_picture_role_areas, vector_picture_role_trees, vector_picture_role_ramps);
            asked.wanted = counted ? request.wanted | (tables & ~request.held) : kept;
            asked.held = (counted ? request.held : request.held & ~(kept | tables)) | role_mask(vector_picture_role_drawing);
            Plan plan{asked, block.header().inks == 0U ? vector_picture_role_color : vector_picture_role_inks};
            Picture_plan picture{plan, block, viewing, windows};
            counted ? picture.draw(found, leaves, request, query) : picture.count();
            return plan;
        });
    });
}

}

// --- [INTERFACE]

std::size_t vector_picture_plan(
    const vector_viewing* const viewing, const scheduling_request* const request, void* _Nullable const storage, const std::size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return graphics::scheduling::stated([&] { return planned(*viewing, *request); }, storage, size, refusal);
}

vector_view vector_view_changed(vector_view view, const vector_change change) noexcept {
    view.viewport = viewport_of(view);
    const std::span origin{view.origin};
    const std::span extent{view.extent};
    const std::span place{view.place};
    const auto shown = Projective::of(view.transform)
                           .from(simd_double2{static_cast<double>(origin[0]), static_cast<double>(origin[1])})
                           .around(Box::of(change.bounds))
                           .grown(std::ceil(static_cast<double>(change.margin + change.viewport_margin * std::max(view.viewport.x, view.viewport.y)) + static_cast<double>(view.spread)) + 1.0)
                           .shared({.low = {0, 0}, .high = {static_cast<double>(extent[0]), static_cast<double>(extent[1])}});
    const auto cut = [&](std::size_t axis, double low, double high) {
        const auto first = shown.empty() ? 0U : static_cast<std::uint32_t>(std::floor(low));
        const auto end = shown.empty() ? 0U : static_cast<std::uint32_t>(std::ceil(high));
        origin[axis] += first;
        place[axis] += first;
        extent[axis] = end - first;
    };
    cut(0U, shown.low.x, shown.high.x);
    cut(1U, shown.low.y, shown.high.y);
    return view;
}
