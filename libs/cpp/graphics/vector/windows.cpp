#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "drawings.h"
#include "drawings.hpp"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.h"
#include "paints.h"
#include "paths.h"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::counts;
using graphics::scheduling::each_row;
using graphics::scheduling::every;
using graphics::scheduling::includes;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sorted;
using graphics::scheduling::summed;
using graphics::scheduling::texture;
using graphics::scheduling::within;
using graphics::vector::Block;
using graphics::vector::Box;
using graphics::vector::Plane;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_scratch = std::uint64_t{64} << 20U;
constexpr auto instance_limit = std::uint64_t{1} << 28U;
constexpr auto spread_limit = 0x1p15F;
constexpr auto edge_seam = 0x1p-7F;
constexpr auto simd_group = std::uint32_t{vector_strip_tiles};

// --- [TYPES] ---------------------------------------------------------------------------

class Projective {
public:
    explicit Projective(const metal_packed_float3x3& matrix)
        : columns_{{{wide(matrix.c0.x), wide(matrix.c0.y), wide(matrix.c0.z)}, {wide(matrix.c1.x), wide(matrix.c1.y), wide(matrix.c1.z)}, {wide(matrix.c2.x), wide(matrix.c2.y), wide(matrix.c2.z)}}} {}

    auto from(double x, double y) const -> Projective {
        auto moved = *this;
        std::ranges::for_each(moved.columns_, [=](std::array<double, 3>& column) {
            column[0] -= x * column[2];
            column[1] -= y * column[2];
        });
        return moved;
    }

    auto on(const Plane& space) const -> Projective {
        auto placed = *this;
        const auto combined = [this](double x, double y, double z) {
            std::array<double, 3> column{};
            std::ranges::transform(std::views::indices(3UZ), column.begin(), [&](std::size_t row) { return columns_[0][row] * x + columns_[1][row] * y + columns_[2][row] * z; });
            return column;
        };
        placed.columns_ = {combined(space.across[0], space.across[1], 0.0), combined(space.down[0], space.down[1], 0.0), combined(space.origin[0], space.origin[1], 1.0)};
        return placed;
    }

    auto around(const Box& drawn) const -> Box {
        const auto& [across, down, origin] = columns_;
        return placed({{{across[0], down[0], origin[0]}, {across[1], down[1], origin[1]}, {across[2], down[2], origin[2]}}}, drawn);
    }

    auto before(const Box& pixels) const -> Box {
        const auto& [across, down, origin] = columns_;
        const auto cross = [](const std::array<double, 3>& u, const std::array<double, 3>& v) static {
            return std::array{u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]};
        };
        return placed({cross(down, origin), cross(origin, across), cross(across, down)}, pixels);
    }

    auto even() const -> bool {
        const auto& [across, down, origin] = columns_;
        const auto squared = across[0] * across[0] + across[1] * across[1];
        const auto skew = std::max(std::abs(across[0] * down[0] + across[1] * down[1]), std::abs(squared - down[0] * down[0] - down[1] * down[1]));
        return across[2] == 0.0 && down[2] == 0.0 && origin[2] > 0.0 && skew <= 0x1p-20 * squared;
    }

    auto packed() const -> metal_packed_float3x3 {
        const auto column = [](const std::array<double, 3>& values) static { return packed_float3{static_cast<float>(values[0]), static_cast<float>(values[1]), static_cast<float>(values[2])}; };
        return {.c0 = column(columns_[0]), .c1 = column(columns_[1]), .c2 = column(columns_[2])};
    }

private:
    static constexpr auto wide(float value) -> double { return static_cast<double>(value); }

    static auto placed(const std::array<std::array<double, 3>, 3>& rows, const Box& box) -> Box {
        const auto corners = box.corners() | std::views::transform([&](const std::array<double, 2>& corner) {
            const auto dotted = [&](const std::array<double, 3>& row) { return row[0] * corner[0] + row[1] * corner[1] + row[2]; };
            return std::array{dotted(rows[0]), dotted(rows[1]), dotted(rows[2])};
        });
        const auto [low, high] = std::ranges::minmax(corners | std::views::transform([](const std::array<double, 3>& corner) static { return corner[2]; }));
        const auto joined = [](const Box& held, const std::array<double, 3>& corner) static {
            const auto x = corner[0] / corner[2];
            const auto y = corner[1] / corner[2];
            return held.joined({x, y, x, y});
        };
        return box.empty() ? box : low * high > 0.0 ? std::ranges::fold_left(corners, Box{}, joined) : Box::endless();
    }

    std::array<std::array<double, 3>, 3> columns_;
};

struct Window {
    vector_window record;
    std::vector<vector_batch> batches;
    std::vector<vector_measured_instance> measured;
    std::vector<vector_span> spans;
    vector_distance_part part;
    std::uint32_t view;
    std::uint32_t curves;
    std::uint32_t tiles;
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
    std::uint64_t offset;
    scheduling_access access{scheduling_access_read};

    auto written() const -> Slice { return {.resource = resource, .offset = offset, .access = scheduling_access_written}; }

    auto updated() const -> Slice { return {.resource = resource, .offset = offset, .access = scheduling_access_updated}; }
};

struct Shared_buffer {
    vector_picture_role role;
    std::vector<std::uint64_t> offsets{};
    std::vector<std::uint64_t> sizes{};
    std::uint64_t bytes{};
    bool empty{true};

    template <std::ranges::input_range Sizes>
    Shared_buffer(vector_picture_role held, const Sizes& stated)
        : role{held} {
        std::ranges::for_each(stated, [this](std::uint64_t size) {
            offsets.push_back(bytes);
            sizes.push_back(size);
            empty = empty && size == 0U;
            bytes += (std::max(size, std::uint64_t{1}) + vector_block_alignment - 1U) / vector_block_alignment * vector_block_alignment;
        });
    }

    auto content(bool zeroed = false) const -> scheduling_resource { return buffer(bytes, zeroed); }
};

// --- [WINDOWS]

auto cell_ranges(const vector_batch& batch, const Box& visible) -> std::array<Box, 2> {
    const Box one{batch.bounds};
    const Box moves{visible.left - one.right, visible.top - one.bottom, visible.right - one.left, visible.bottom - one.top};
    const std::array column{static_cast<double>(batch.column.x), static_cast<double>(batch.column.y)};
    const std::array stated{static_cast<double>(batch.row.x), static_cast<double>(batch.row.y)};
    const auto area = [&](const std::array<double, 2>& row) { return column[0] * row[1] - column[1] * row[0]; };
    const bool rowed = area(stated) != 0.0;
    const auto row = rowed ? stated : std::array{-column[1], column[0]};
    const auto scale = 1.0 / area(row);
    const Plane inverse{{row[1] * scale, -column[1] * scale}, {-row[0] * scale, column[0] * scale}, {}};
    const auto cells = inverse.around(moves);
    const auto shift = static_cast<double>(batch.row_shift);
    return {Box{cells.left - std::max(shift, 0.0), 0.0, cells.right - std::min(shift, 0.0), 0.0}, rowed ? Box{cells.top, 0.0, cells.bottom, 0.0} : Box{0.0, 0.0, 0.0, 0.0}};
}

auto repeated(vector_batch batch, const Projective& view, const Box& pixels) -> std::expected<vector_batch, scheduling_refusal> {
    const bool endless = batch.column.x != 0.0F || batch.column.y != 0.0F;
    const auto visible = [&] {
        const auto reached = pixels.grown(static_cast<double>(batch.margin));
        const auto drawn = view.on(Plane{batch.transform}).before(reached);
        const auto clip = Plane{batch.transform}.around(Box{batch.bounds}).empty() ? Box{} : Box{batch.clip};
        const auto clipped = view.before(reached).shared(clip);
        const Plane space{batch.transform};
        const auto determinant = space.across[0] * space.down[1] - space.across[1] * space.down[0];
        const Plane turned{{space.down[1] / determinant, -space.across[1] / determinant}, {-space.down[0] / determinant, space.across[0] / determinant}, {}};
        const auto [x, y] = turned.turned(-space.origin[0], -space.origin[1]);
        return determinant == 0.0 ? Box{} : drawn.shared(Plane{turned.across, turned.down, {x, y}}.around(clipped));
    };
    const auto counted = [&]() -> std::expected<vector_batch, scheduling_refusal> {
        const auto seen = visible();
        const auto ranges = seen.empty() ? std::array<Box, 2>{Box{1.0, 0.0, 0.0, 0.0}, Box{0.0, 0.0, 0.0, 0.0}} : cell_ranges(batch, seen);
        const auto first = [](const Box& range) static { return std::floor(range.left); };
        const auto count = [&](const Box& range) { return std::max(std::ceil(range.right) - first(range) + 1.0, 0.0); };
        const auto across = seen.empty() ? 0.0 : count(ranges[0]);
        const auto down = count(ranges[1]);
        return within("instances.column", across * down, 0.0, static_cast<double>(instance_limit)).transform([&] {
            batch.cell[0] = static_cast<std::int32_t>(first(ranges[0]));
            batch.cell[1] = static_cast<std::int32_t>(first(ranges[1]));
            batch.cells[0] = std::max(static_cast<std::uint32_t>(across), 1U);
            batch.cells[1] = across > 0.0 ? static_cast<std::uint32_t>(down) : 0U;
            return batch;
        });
    };
    return endless ? counted() : std::expected<vector_batch, scheduling_refusal>{batch};
}

auto copies_of(const vector_batch& batch) -> std::uint64_t { return std::uint64_t{batch.cells[0]} * batch.cells[1] * std::max(batch.placement_count, 1U); }

auto place_in(const vector_batch& batch, std::uint32_t copy, std::span<const vector_placement> placements) -> Plane {
    const auto each = std::max(batch.placement_count, 1U);
    const auto repeat = copy / each;
    const auto x = static_cast<double>(batch.cell[0]) + (repeat % batch.cells[0]);
    const auto y = static_cast<double>(batch.cell[1]) + (repeat / batch.cells[0]);
    const auto column = x + std::abs(std::fmod(y, 2.0)) * static_cast<double>(batch.row_shift);
    const Plane moved{
        {1.0, 0.0},
        {0.0, 1.0},
        {column * static_cast<double>(batch.column.x) + y * static_cast<double>(batch.row.x), column * static_cast<double>(batch.column.y) + y * static_cast<double>(batch.row.y)}
    };
    const auto own = batch.placement_count > 0U ? Plane{placements[batch.first_placement + copy % each].transform} : Plane{};
    return Plane{batch.transform} * moved * own;
}

auto measure(Window& window, const Block& block, const Projective& view) -> void {
    const auto& header = block.header();
    const auto items = block.rows<vector_item>(header.items);
    const auto curves = block.rows<vector_curve>(header.curves);
    const auto contours = block.rows<vector_contour>(header.contours);
    const auto spans = block.rows<vector_span>(header.spans);
    const auto placements = block.rows<vector_placement>(header.placements);
    const auto named = block.rows<std::uint32_t>(header.measured);
    std::ranges::for_each(window.batches, [&](const vector_batch& batch) {
        const auto first = std::ranges::lower_bound(named, batch.first_item);
        const auto own = std::ranges::subrange(first, std::ranges::lower_bound(first, named.end(), batch.first_item + batch.item_count));
        std::ranges::for_each(std::views::indices(own.empty() ? 0U : static_cast<std::uint32_t>(copies_of(batch))), [&](std::uint32_t copy) {
            const auto placed = view.on(place_in(batch, copy, placements));
            const auto space_of = [&](std::uint32_t row) { return placed.on(Plane{items[row].transform}); };
            std::ranges::for_each(own | std::views::filter([&](std::uint32_t row) { return items[row].curve_count > 0U && !space_of(row).even(); }), [&](std::uint32_t row) {
                const auto& item = items[row];
                const auto place = window.spans.size();
                const auto matrix = space_of(row).packed();
                const auto last = spans[item.first_curve + item.curve_count - 1U].contour + 1U;
                window.measured.push_back({.instance = batch.first_instance + copy * batch.item_count + row - batch.first_item, .first_span = static_cast<std::uint32_t>(place)});
                window.spans.resize(place + item.curve_count);
                vector_paths_measure(
                    curves.data(), static_cast<std::uint32_t>(curves.size()), contours.data(), last, spans[item.first_curve].contour, matrix, std::span{window.spans}.subspan(place).data());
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
    const auto stated = block.rows<vector_batch>(header.batches);
    const auto items = block.rows<vector_item>(header.items);
    const Projective projection{view.transform};
    const auto margin = [&] { return static_cast<std::int64_t>(std::ceil(view.spread)); };
    const auto made = [&](std::int64_t left, std::int64_t top) -> std::expected<Window, scheduling_refusal> {
        const auto across = Window_side::cut(left, margin(), view.extent[0], view.origin[0], view.place[0]);
        const auto down = Window_side::cut(top, margin(), view.extent[1], view.origin[1], view.place[1]);
        const Box pixels{0.0, 0.0, static_cast<double>(across.extent), static_cast<double>(down.extent)};
        const auto placed = projection.from(static_cast<double>(across.origin), static_cast<double>(down.origin));
        const auto first = firsts[view.first_node];
        const auto end = firsts[view.node_count == 0U ? firsts.size() - 1U : view.first_node + view.node_count];
        Window window{};
        const auto accumulated = [&](std::expected<std::uint64_t, scheduling_refusal> before, const vector_batch& whole) {
            return std::move(before).and_then([&](std::uint64_t instances) {
                return repeated(whole, placed, pixels).and_then([&](vector_batch batch) -> std::expected<std::uint64_t, scheduling_refusal> {
                    const auto low = std::max(batch.first_item, first);
                    const auto high = std::max(std::min(batch.first_item + batch.item_count, end), low);
                    const auto copies = copies_of(batch);
                    batch.item_count = high - low;
                    batch.first_item = low;
                    batch.first_instance = static_cast<std::uint32_t>(instances);
                    batch.first_placed_level = window.record.level_count;
                    const auto own = std::ranges::fold_left(items.subspan(low, batch.item_count) | std::views::transform(&vector_item::curve_count), std::uint64_t{}, std::plus{});
                    const auto curves = std::uint64_t{window.curves} + own * copies;
                    window.record.level_count += static_cast<std::uint32_t>(copies * batch.level_count);
                    window.curves = static_cast<std::uint32_t>(std::min(curves, instance_limit));
                    window.batches.push_back(batch);
                    const auto total = instances + copies * batch.item_count;
                    return within("views", static_cast<double>(std::max(total, curves)), 0.0, static_cast<double>(instance_limit)).transform([&] { return total; });
                });
            });
        };
        return std::ranges::fold_left(stated, std::expected<std::uint64_t, scheduling_refusal>{0U}, accumulated).transform([&](std::uint64_t instances) {
            const simd_float4 color = view.background;
            auto& record = window.record;
            record.matrix = placed.packed();
            record.background = {color.x * color.w, color.y * color.w, color.z * color.w, color.w};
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
            measure(window, block, placed);
            record.span_count = static_cast<std::uint32_t>(window.measured.size());
            return std::move(window);
        });
    };
    const auto steps = [&](std::uint32_t extent) {
        const auto count = vector_steps(extent + static_cast<std::uint32_t>(2 * margin()), vector_window_side);
        return std::views::indices(count) | std::views::transform([before = margin()](std::uint32_t at) { return std::int64_t{at} * vector_window_side - before; });
    };
    std::vector<Window> windows{};
    const auto gather = [&] {
        return std::ranges::fold_left(steps(view.extent[1]), std::expected<void, scheduling_refusal>{}, [&](auto held, std::int64_t top) {
            return std::ranges::fold_left(steps(view.extent[0]), std::move(held), [&](auto before, std::int64_t left) {
                return std::move(before).and_then([&] { return made(left, top); }).transform([&](Window window) { windows.push_back(std::move(window)); });
            });
        });
    };
    const auto nodes = static_cast<double>(firsts.size() - 1U);
    return every(within("views.first_node", view.first_node, 0.0, nodes),
        within("views.node_count", static_cast<double>(view.first_node) + view.node_count, 0.0, nodes),
        within("views.regions", view.regions, 0.0, vector_sample_rows * vector_sample_columns),
        within("views.spread", view.spread, includes(wanted, vector_picture_role_distance) ? std::numeric_limits<float>::min() : 0.0F, spread_limit),
        within("views.strokes", view.strokes, includes(wanted, vector_picture_role_stroke) ? 1U : 0U, 1U))
        .and_then(gather)
        .transform([&] { return std::move(windows); })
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
    Kept_buffer{vector_picture_role_counts, [](const Window&) static { return std::uint64_t{sizeof(vector_totals)}; }},
    Kept_buffer{vector_picture_role_levels, [](const Window& window) static { return std::uint64_t{window.record.level_count} * sizeof(vector_level); }},
    Kept_buffer{vector_picture_role_placed, room_of<&vector_room::placed, vector_placed>},
    Kept_buffer{vector_picture_role_strips, room_of<&vector_room::strips, vector_strip>},
    Kept_buffer{vector_picture_role_tiles, room_of<&vector_room::tiles, vector_tile>},
    Kept_buffer{vector_picture_role_arcs, room_of<&vector_room::arcs, vector_arc>},
    Kept_buffer{vector_picture_role_crowded, room_of<&vector_room::crowded, vector_crowded_tile>},
    Kept_buffer{vector_picture_role_lists, [](const Window& window) static { return std::uint64_t{window.tiles} * (sizeof(vector_tile_list) + sizeof(std::uint32_t)); }},
    Kept_buffer{vector_picture_role_references, room_of<&vector_room::references, vector_reference>},
    Kept_buffer{vector_picture_role_segments, room_of<&vector_room::segments, vector_segment>},
    Kept_buffer{vector_picture_role_middles, room_of<&vector_room::middles, vector_edge>},
    Kept_buffer{vector_picture_role_edges, room_of<&vector_room::edges, vector_edge>}
};

static_assert(std::ranges::all_of(std::views::indices(kept_buffers.size()), [](std::size_t at) static { return kept_buffers[at].role == vector_picture_role_counts + at; }));

struct Tree_kind {
    vector_picture_role result;
    const char* function;
    vector_picture_role rows;
    std::uint32_t vector_room::* count;
    bool (*grows)(const vector_view&);
};

constexpr std::array tree_kinds{
    Tree_kind{vector_picture_role_distance, "vector_distances", vector_picture_role_edges, &vector_room::edges, [](const vector_view& view) static { return view.spread > 0.0F; }},
    Tree_kind{vector_picture_role_stroke, "vector_stroke_places", vector_picture_role_middles, &vector_room::middles, [](const vector_view& view) static { return view.strokes != 0U; }}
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

// --- [PASSES] --------------------------------------------------------------------------

class Picture_plan {
public:
    Picture_plan(Plan& plan, const Block& block, const vector_viewing& viewing, std::span<const Window> windows)
        : plan_{std::ref(plan)}, block_{block}, viewing_{viewing}, windows_{windows}, drawing_{plan.supplied(vector_picture_role_drawing, buffer(block.bytes.size()))} {
        std::ranges::transform(kept_buffers, std::back_inserter(kept_), [&](const Kept_buffer& held) { return Shared_buffer{held.role, windows | std::views::transform(held.bytes)}; });
    }

    // --- [COUNTING]

    auto count() -> void {
        const auto resources = kept_ | std::views::transform([this](const Shared_buffer& held) { return made(held); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(windows_.size()), [&](std::size_t at) { count(windows_[at], kept(resources, at)); });
    }

    // --- [RESULTS]

    auto draw(std::span<const vector_totals> totals, std::span<const std::uint64_t> leaves, const scheduling_request& request) -> void {
        const auto resources = kept_ | std::views::transform([this](const Shared_buffer& held) {
            return held.role == vector_picture_role_counts ? Resource::none : held.empty ? made(held) : plan_.get().required(held.role, held.content());
        }) | std::ranges::to<std::vector>();
        const Shared_buffer areas{
            vector_picture_role_areas, totals | std::views::transform([](const vector_totals& held) static { return std::uint64_t{held.areas} * vector_tile_pixels * sizeof(std::uint32_t); })
        };
        const Shared_buffer trees{vector_picture_role_trees, std::views::indices(leaves.size()) | std::views::transform([&](std::size_t tree) {
                                      const auto& view = borrowed(viewing_.views, viewing_.view_count)[tree / tree_kinds.size()];
                                      return tree_kinds[tree % tree_kinds.size()].grows(view) ? std::uint64_t{field_outline_tree_size(static_cast<std::uint32_t>(leaves[tree]))} : 0U;
                                  })};
        const bool filled = areas.empty || plan_.get().holds(areas.role);
        const bool grown = trees.empty || plan_.get().holds(trees.role);
        const auto area_rows = made(areas);
        const auto tree_rows = made(trees);
        const auto ramps = ramp_rows();
        const auto results = results_of(request);
        const auto shows = [this](std::size_t at) { return windows_[at].record.drawn[0] > 0U && windows_[at].record.drawn[1] > 0U; };
        const auto seen = std::views::indices(windows_.size()) | std::views::filter(shows) | std::ranges::to<std::vector>();
        std::ranges::for_each(
            std::views::indices(filled ? 0UZ : windows_.size()), [&](std::size_t at) { fill(windows_[at], totals[at], kept(resources, at), slice(area_rows, areas, at)); });
        std::ranges::for_each(std::views::indices(grown ? 0UZ : leaves.size()) | std::views::filter([&](std::size_t tree) { return trees.sizes[tree] > 0U; }),
            [&](std::size_t tree) { grow(tree, static_cast<std::uint32_t>(leaves[tree]), totals, resources, slice(tree_rows, trees, tree)); });
        std::ranges::for_each(std::span{seen}.first(results.empty() ? 0UZ : seen.size()),
            [&](std::size_t at) { composite(windows_[at], totals[at], kept(resources, at), slice(area_rows, areas, at), ramps, results, request); });
        std::ranges::for_each(std::views::enumerate(tree_kinds) | std::views::filter([this](const auto& row) { return plan_.get().wants(std::get<1>(row).result); }), [&](const auto& row) {
            const auto& [number, kind] = row;
            const auto target = plan_.get().result(kind.result, plane(scheduling_format_any, request.width, request.height));
            std::ranges::for_each(seen, [&](std::size_t at) {
                const auto tree = windows_[at].view * tree_kinds.size() + static_cast<std::size_t>(number);
                search(kind.function, windows_[at], kept(resources, at), slice(tree_rows, trees, tree), target);
            });
        });
        std::ranges::for_each(std::views::repeat(viewing_.query, plan_.get().wants(vector_picture_role_hits) ? 1 : 0), [&](const vector_query& query) { answer(query, totals, resources); });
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

    static auto of(const auto& rows, const auto& fallback) -> Record { return rows.empty() ? Record{fallback} : Record{rows}; }

    static auto over(const char* function, std::uint32_t width, std::uint32_t height = 1U) -> scheduling_pass {
        return {.function = function, .grid = {width, height, 1U}, .cut = scheduling_axis_flags_all};
    }

    static auto in_groups(const char* function, std::uint32_t width, std::uint32_t height = 1U) -> scheduling_pass {
        return {.function = function, .grid = {width, height, 1U}, .unit = scheduling_unit_groups, .group = {simd_group, 1U, 1U}, .cut = scheduling_axis_flags_all};
    }

    static auto bound(std::span<const Slice> slices, std::span<const std::uint32_t> slots = {}) -> std::vector<scheduling_argument> {
        return std::views::indices(slices.size()) | std::views::transform([=](std::size_t at) {
            return scheduling_argument{
                .kind = scheduling_argument_kind_buffer,
                .slot = slots.empty() ? static_cast<std::uint32_t>(at) : slots[at],
                .resource = std::to_underlying(slices[at].resource),
                .access = slices[at].access,
                .offset = slices[at].offset,
            };
        }) | std::ranges::to<std::vector>();
    }

    auto state(const scheduling_pass& pass, std::initializer_list<Slice> slices, const std::vector<Record>& records) -> void {
        const bool stated = pass.grid[0] > 0U && pass.grid[1] > 0U;
        std::ranges::for_each(std::views::repeat(pass, stated ? 1 : 0), [&](const scheduling_pass& held) { plan_.get().add(held, bound(slices), Reads{.records = records}); });
    }

    auto count(const Window& window, const std::array<Slice, kept_buffers.size()>& rows) -> void {
        const auto& [totals, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const auto& record = window.record;
        const auto& room = record.room;
        const Slice drawing{.resource = drawing_, .offset = 0U};
        const auto instances = record.instance_count;
        const auto grid = std::array{vector_steps(record.extent[0], vector_tile_side), vector_steps(record.extent[1], vector_tile_side)};
        const auto tally = [&] { return Slice{.resource = plan_.get().scratch(counts(instances)), .offset = 0U}; };
        const std::array sums{tally(), tally(), tally()};
        const auto& [places, strip_sums, curve_sums] = sums;
        const Slice pieces{.resource = plan_.get().scratch(buffer(std::uint64_t{room.pieces} * sizeof(vector_piece))), .offset = 0U};
        const Slice row_table{.resource = plan_.get().scratch(buffer(std::uint64_t{grid[1]} * sizeof(vector_row_shapes))), .offset = 0U};
        const Slice row_shapes{.resource = plan_.get().scratch(buffer(std::uint64_t{room.row_shapes} * sizeof(std::uint32_t))), .offset = 0U};
        const Record stated{record};
        const Record batches{window.batches};
        const auto measured = of(window.measured, vector_measured_instance{});
        const auto spans = of(window.spans, vector_span{});
        const Slice deep{.resource = lists.resource, .offset = lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};

        // --- [PLACING]

        state(over("vector_window_open", 1U), {totals.written()}, {stated});
        state(over("vector_place_levels", record.level_count), {drawing, levels.written()}, {stated, batches});
        state(over("vector_place_counts", instances), {drawing, places.written(), strip_sums.written(), curve_sums.written()}, {stated, batches});
        std::ranges::for_each(std::span{sums}.first(instances > 0U ? sums.size() : 0U), [&](const Slice& held) { summed(plan_, held.resource, instances); });
        state(over("vector_place", instances),
            {drawing, places, strip_sums, curve_sums, placed.written(), strips.written(), levels.updated(), totals.updated()},
            {stated, batches, measured});

        // --- [OUTLINES]

        const auto traced = instances > 0U ? 1U : 0U;
        state(over("vector_pieces", traced * room.curves), {drawing, placed, pieces.written(), totals.updated()}, {stated, spans});
        state(over("vector_arcs", traced * room.pieces), {drawing, placed, pieces, arcs.written(), totals.updated()}, {stated, spans});
        state(over("vector_middles", window.stroked ? traced * room.pieces : 0U), {drawing, levels, placed, pieces, middles.written(), totals.updated()}, {stated, Record{window.part}, spans});

        // --- [TILES]

        state(over("vector_crossings", traced * room.arcs), {placed, arcs, strips.updated(), totals}, {stated});
        state(over("vector_tile_rows", traced * room.strips), {strips.updated(), tiles.written(), totals.updated()}, {stated});
        state(over("vector_tile_counts", traced * room.arcs), {placed, arcs, strips, tiles.updated(), totals}, {stated});
        state(over("vector_tile_windings", traced * room.strips), {drawing, placed, strips.updated(), tiles.updated(), crowded.written(), totals.updated()}, {stated});
        state(over("vector_segments", traced * room.arcs), {placed, arcs, strips, tiles.updated(), segments.written(), totals}, {stated});

        // --- [LISTS]

        state(in_groups("vector_row_lists", grid[1]), {drawing, placed, row_table.written(), row_shapes.written(), totals.updated()}, {stated});
        state(in_groups("vector_tile_lists", vector_steps(grid[0], vector_strip_tiles), grid[1]),
            {drawing, placed, strips, levels, row_table, row_shapes, lists.written(), deep.written(), references.written(), totals.updated()},
            {stated});

        // --- [EDGES]

        state(over("vector_edges", window.reaches() ? traced * room.arcs : 0U),
            {drawing, levels, placed, strips, tiles, arcs, segments, lists, references, edges.written(), totals.updated()},
            {stated});
    }

    auto made(const Shared_buffer& held) -> Resource {
        return held.empty ? plan_.get().scratch(held.content(true)) : plan_.get().holds(held.role) ? plan_.get().supplied(held.role, held.content()) : plan_.get().result(held.role, held.content());
    }

    auto ramp_rows() -> std::array<Slice, 3> {
        const auto& header = block_.header();
        const Shared_buffer ramps{
            vector_picture_role_ramps,
            std::array{
                std::uint64_t{header.mixed_stops} * sizeof(vector_ramp_stop),
                std::uint64_t{header.mixed_points} * sizeof(vector_mesh_point),
                std::uint64_t{header.mixed_points} * vector_boxes_a_point * sizeof(packed_float4),
            }
        };
        const auto held = made(ramps);
        const std::array rows{slice(held, ramps, 0U), slice(held, ramps, 1U), slice(held, ramps, 2U)};
        const auto paints = block_.rows<vector_paint>(header.paints);
        const Slice drawing{.resource = drawing_, .offset = 0U};
        const auto mixing = [&](scheduling_pass pass) {
            pass.origin[1] > 0U ? state(pass, {drawing, rows[0].updated(), rows[1].updated()}, {}) : state(pass, {drawing, rows[0].written(), rows[1].written()}, {});
        };
        const auto mixed = plan_.get().holds(ramps.role) || ramps.empty ? 0U : static_cast<std::uint32_t>(paints.size());
        mixing(over("vector_ramps", mixed));
        std::ranges::for_each(std::views::indices(mixed), [&](std::uint32_t paint) {
            std::ranges::for_each(std::views::indices(vector_ramp_continuations(paints[paint])), [&](std::uint32_t part) {
                auto pass = over("vector_ramps", 1U);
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
            state(over("vector_mesh_boxes_over", vector_mesh_boxes(most, level), mixed), {drawing, boxes}, {Record{level}});
        });
        return rows;
    }

    auto fill(const Window& window, const vector_totals& totals, const std::array<Slice, kept_buffers.size()>& rows, const Slice& areas) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const Record stated{window.record};
        const Slice drawing{.resource = drawing_, .offset = 0U};
        const Slice checkpoints{
            .resource =
                plan_.get().scratch(buffer(std::max(std::uint64_t{totals.partitioned}, std::uint64_t{1}) * vector_tile_pixels * vector_sample_rows * vector_sample_columns * sizeof(std::int32_t))),
            .offset = 0U
        };
        const auto cover = [&](std::uint32_t count, const vector_dense_request& request) {
            state(over("vector_dense_areas", vector_tile_pixels, count), {drawing, placed, tiles, segments, crowded, areas.updated(), checkpoints.updated()}, {stated, Record{request}});
        };
        cover(totals.dense, {.chunk = 0U, .tail = 0U});
        std::ranges::for_each(std::views::indices(totals.partitioned > 0U ? vector_steps(totals.most, vector_dense_segments) : 0U),
            [&](std::uint32_t chunk) { cover(totals.partitioned, {.chunk = chunk, .tail = window.record.room.crowded}); });
    }

    auto grow(std::size_t tree, std::uint32_t leaves, std::span<const vector_totals> totals, std::span<const Resource> resources, const Slice& made) -> void {
        const auto& kind = tree_kinds[tree % tree_kinds.size()];
        const auto capacity = std::max(leaves, 1U);
        const Slice pairs{.resource = plan_.get().scratch(buffer(std::uint64_t{capacity} * 2U * sizeof(std::uint32_t), leaves == 0U)), .offset = 0U};
        const Slice gathered{.resource = plan_.get().scratch(buffer(std::uint64_t{capacity} * sizeof(vector_edge), leaves == 0U)), .offset = 0U};
        std::ranges::for_each(std::views::indices(windows_.size()) | std::views::filter([&](std::size_t at) { return windows_[at].view == tree / tree_kinds.size(); }),
            [&, part = vector_distance_part{}](std::size_t at) mutable {
                const auto count = totals[at].found.*kind.count;
                part.corner = windows_[at].part.corner;
                part.extent = windows_[at].part.extent;
                state(over("vector_tree_keys", count), {kept(resources, at)[kind.rows - vector_picture_role_counts], pairs.written(), gathered.written()}, {Record{part}});
                part.first += count;
            });
        const auto ordered = leaves > 1U ? sorted(plan_, pairs.resource, {.capacity = leaves, .first = 0U, .last = 32U, .descending = 0U}) : pairs.resource;
        const auto layout = field_outline_tree_layout(leaves, edge_seam);
        const Record stated{layout};
        state(over("vector_tree_leaves", capacity), {Slice{.resource = ordered, .offset = 0U}, gathered, made.written()}, {stated});
        const auto firsts = std::span{layout.first_node}.first(layout.level_count);
        std::ranges::for_each(std::views::indices(layout.level_count), [&](std::uint32_t level) {
            const auto end = level + 1U < layout.level_count ? firsts[level + 1U] : layout.node_count;
            state(over("vector_tree_nodes", end - firsts[level]), {made.updated()}, {stated, Record{level}});
        });
    }

    auto search(const char* function, const Window& window, const std::array<Slice, kept_buffers.size()>& rows, const Slice& tree, Resource target) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        auto arguments = bound(std::array{tree, Slice{.resource = drawing_, .offset = 0U}, levels, placed, strips, tiles, segments, lists, references});
        arguments.push_back(texture(0U, target, scheduling_access_updated));
        plan_.get().add(over(function, window.record.drawn[0], window.record.drawn[1]), std::move(arguments), {.records = {Record{window.record}, Record{window.part}}});
    }

    auto answer(const vector_query& query, std::span<const vector_totals> totals, std::span<const Resource> resources) -> void {
        const auto own = std::views::indices(windows_.size()) | std::views::filter([&](std::size_t at) { return windows_[at].view == query.view; }) | std::ranges::to<std::vector>();
        const auto rows = std::uint64_t{query.point_count} * query.hit_count;
        const Slice drawing{.resource = drawing_, .offset = 0U};
        const Slice points{.resource = plan_.get().required(vector_picture_role_points, buffer(std::uint64_t{query.point_count} * sizeof(packed_float2))), .offset = 0U};
        const Slice hits{.resource = plan_.get().result(vector_picture_role_hits, buffer(rows * sizeof(vector_hit))), .offset = 0U};
        const Slice found{.resource = plan_.get().scratch(buffer(rows * own.size() * sizeof(vector_found))), .offset = 0U};
        const auto part = [&](std::size_t rank) {
            return vector_query_part{
                .query = query, .window = static_cast<std::uint32_t>(rank), .window_count = static_cast<std::uint32_t>(own.size()), .placed_count = totals[own[rank]].found.placed
            };
        };
        std::ranges::for_each(std::views::indices(own.size()), [&](std::size_t rank) {
            const auto& window = windows_[own[rank]];
            const auto [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = kept(resources, own[rank]);
            state(in_groups("vector_query_window", query.point_count),
                {drawing, levels, placed, strips, tiles, segments, points, found.written()},
                {Record{window.record}, Record{window.batches}, Record{part(rank)}});
        });
        state(over("vector_query_hits", query.point_count), {found, hits.written()}, {Record{part(0UZ)}});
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
        const vector_totals& totals,
        const std::array<Slice, kept_buffers.size()>& rows,
        const Slice& areas,
        const std::array<Slice, 3>& ramps,
        std::span<const Result> results,
        const scheduling_request& request) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const std::array read{Slice{.resource = drawing_, .offset = 0U}, levels, placed, strips, tiles, segments, areas, lists, references, ramps[0], ramps[1], ramps[2]};
        const Record stated{window.record};
        const Record batches{window.batches};
        const auto constants = std::array{vector_result_constant_color, vector_result_constant_coverage, vector_result_constant_identity}
                               | std::views::transform([&](vector_result_constant index) { return constant(index, std::ranges::contains(results, std::uint32_t{index}, &Result::slot)); })
                               | std::ranges::to<std::vector>();
        const auto textures = [&](std::vector<scheduling_argument> arguments) {
            std::ranges::transform(results, std::back_inserter(arguments), [](const Result& result) static { return texture(result.slot, result.resource, scheduling_access_updated); });
            return arguments;
        };
        const auto held = block_.header().depth + 1U;
        const auto pixel_bytes = std::uint64_t{vector_progress_bytes} + std::uint64_t{held} * vector_held_bytes;
        const auto scratch = viewing_.scratch != 0U ? viewing_.scratch : usual_scratch;
        const auto batch = std::min(static_cast<std::uint32_t>(std::clamp(scratch / (pixel_bytes * vector_tile_pixels), std::uint64_t{1}, std::uint64_t{vector_none})), std::max(totals.deep, 1U));
        const auto saved = [&](std::uint64_t bytes) { return Slice{.resource = plan_.get().scratch(buffer(std::uint64_t{batch} * vector_tile_pixels * bytes)), .offset = 0U}; };
        const Slice progress = saved(vector_progress_bytes);
        const Slice open_levels = saved(std::uint64_t{held} * vector_held_bytes);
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
        constexpr std::array continued_slots{14U, 15U, 16U};
        const auto written = [&] {
            plan_.get().add(over("vector_composite", window.record.drawn[0], window.record.drawn[1]), textures(bound(read)), {.records = {stated, batches}, .constants = constants});
            each_round([&](const vector_deep_request& asked, std::uint32_t count) {
                auto arguments = bound(read);
                arguments.append_range(bound(continued, continued_slots));
                plan_.get().add(over("vector_composite_deep", vector_tile_pixels, count), textures(std::move(arguments)), {.records = {stated, batches, Record{asked}}, .constants = constants});
            });
        };
        const auto blended = [&] {
            const scheduling_target target{.resource = std::to_underlying(results.front().resource), .access = scheduling_access_updated};
            const auto drawn = [&](const char* fragment, std::uint32_t count, vector_deep_request asked) {
                asked.page = {static_cast<float>(request.width), static_cast<float>(request.height)};
                const scheduling_draw draw{.vertex = "vector_tile_vertex", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip};
                auto arguments = bound(read);
                arguments.append_range(bound(continued, continued_slots));
                auto seen = bound(std::array{lists, deep}, std::array{7U, 14U});
                std::ranges::for_each(seen, [](scheduling_argument& argument) static { argument.stage = scheduling_stage_vertex; });
                arguments.append_range(seen);
                plan_.get().add({.function = fragment, .draw = &draw, .grid = {4U, count, 1U}},
                    std::move(arguments),
                    {.records = {
                         Record{window.record}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                         batches,
                         Record{asked}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                     }});
            };
            drawn("vector_tile_fragment", window.tiles, {});
            each_round([&](const vector_deep_request& asked, std::uint32_t count) { drawn("vector_deep_tile_fragment", count, asked); });
        };
        viewing_.blended != 0U ? blended() : written();
    }

    std::reference_wrapper<Plan> plan_;
    Block block_;
    vector_viewing viewing_;
    std::span<const Window> windows_;
    Resource drawing_;
    std::vector<Shared_buffer> kept_{};
};

auto makeable(const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto bit = [](vector_picture_role role) static { return std::uint64_t{1} << role; };
    constexpr auto results = (bit(vector_picture_role_identity) << 1U) - 1U;
    constexpr auto made = bit(vector_picture_role_color) | bit(vector_picture_role_coverage) | bit(vector_picture_role_distance) | bit(vector_picture_role_stroke) | bit(vector_picture_role_identity);
    return within("request.wanted", request.wanted & results & ~made, 0U, 0U);
}

auto answerable(const vector_viewing& viewing, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& query = viewing.query;
    const auto checked = [&] {
        return every(within("query.view", query.view, 0.0, static_cast<double>(viewing.view_count) - 1.0),
            within("query.point_count", query.point_count, 1U, std::uint32_t{vector_item_limit}),
            within("query.hit_count", query.hit_count, 1U, 4096U),
            within("query.reach", query.reach, 0.0F, 1024.0F));
    };
    return includes(request.wanted, vector_picture_role_hits) ? checked() : std::expected<void, scheduling_refusal>{};
}

auto planned(const vector_viewing& viewing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const Block block{viewing.drawing};
    const auto views = borrowed(viewing.views, viewing.view_count);
    std::vector<Window> windows{};
    const auto gather = [&] {
        return each_row(views, [&](const vector_view& view, std::uint32_t row) {
            return windowed(block, view, row, request.wanted).transform([&](std::vector<Window> made) { std::ranges::move(made, std::back_inserter(windows)); });
        });
    };
    return makeable(request).and_then([&] { return answerable(viewing, request); }).and_then(gather).and_then([&]() -> std::expected<Plan, scheduling_refusal> {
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
            constexpr auto kept = ((std::uint64_t{1} << vector_picture_role_areas) - 1U) & ~((std::uint64_t{1} << vector_picture_role_counts) - 1U);
            constexpr auto tables = std::uint64_t{1} << vector_picture_role_areas | std::uint64_t{1} << vector_picture_role_trees | std::uint64_t{1} << vector_picture_role_ramps;
            asked.wanted = counted ? request.wanted | (tables & ~request.held) : kept;
            asked.held = (counted ? request.held : request.held & ~(kept | tables)) | std::uint64_t{1} << vector_picture_role_drawing;
            Plan plan{asked, vector_picture_role_color};
            Picture_plan picture{plan, block, viewing, windows};
            counted ? picture.draw(found, leaves, request) : picture.count();
            return plan;
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

std::size_t vector_picture_plan(
    const vector_viewing* const viewing, const scheduling_request* const request, void* _Nullable const storage, const std::size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return graphics::scheduling::stated([&] { return planned(*viewing, *request); }, storage, size, refusal);
}

vector_view vector_view_changed(vector_view view, const vector_change change) noexcept {
    const std::span origin{view.origin};
    const std::span extent{view.extent};
    const std::span place{view.place};
    const auto [left, top, right, bottom] = std::bit_cast<std::array<float, 4>>(change.bounds);
    const auto beside = std::ceil(static_cast<double>(change.margin) + static_cast<double>(view.spread)) + 1.0;
    const auto shown = Projective{view.transform}
                           .from(static_cast<double>(origin[0]), static_cast<double>(origin[1]))
                           .around({static_cast<double>(left), static_cast<double>(top), static_cast<double>(right), static_cast<double>(bottom)})
                           .grown(beside)
                           .shared({0.0, 0.0, static_cast<double>(extent[0]), static_cast<double>(extent[1])});
    const auto cut = [&](std::size_t axis, double low, double high) {
        const auto first = shown.empty() ? 0U : static_cast<std::uint32_t>(std::floor(low));
        const auto end = shown.empty() ? 0U : static_cast<std::uint32_t>(std::ceil(high));
        origin[axis] += first;
        place[axis] += first;
        extent[axis] = end - first;
    };
    cut(0U, shown.left, shown.right);
    cut(1U, shown.top, shown.bottom);
    return view;
}
