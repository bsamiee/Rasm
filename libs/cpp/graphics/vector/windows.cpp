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

using graphics::scheduling::buffer;
using graphics::scheduling::counts;
using graphics::scheduling::each_row;
using graphics::scheduling::every;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sorted;
using graphics::scheduling::summed;
using graphics::scheduling::within;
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

    auto before(const Box& pixels) const -> Box {
        const auto& [across, down, origin] = columns_;
        const auto cross = [](const std::array<double, 3>& u, const std::array<double, 3>& v) static {
            return std::array{u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]};
        };
        const auto rows = std::array{cross(down, origin), cross(origin, across), cross(across, down)};
        const auto place = [&](double x, double y) {
            const auto dotted = [&](const std::array<double, 3>& row) { return row[0] * x + row[1] * y + row[2]; };
            return std::array{dotted(rows[0]), dotted(rows[1]), dotted(rows[2])};
        };
        const auto corners = std::array{place(pixels.left, pixels.top), place(pixels.right, pixels.top), place(pixels.left, pixels.bottom), place(pixels.right, pixels.bottom)};
        const auto [low, high] = std::ranges::minmax(corners | std::views::transform([](const auto& corner) static { return corner[2]; }));
        const auto held = [&] {
            return std::ranges::fold_left(corners, Box{}, [](const Box& box, const std::array<double, 3>& corner) static {
                const auto x = corner[0] / corner[2];
                const auto y = corner[1] / corner[2];
                return box.joined({x, y, x, y});
            });
        };
        return low * high > 0.0 ? held() : Box::endless();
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

    std::array<std::array<double, 3>, 3> columns_;
};

struct Block {
    std::span<const std::byte> bytes;

    explicit Block(const void* first)
        : bytes{listed(static_cast<const std::byte*>(first), std::size_t{static_cast<const vector_block*>(first)->length} * vector_block_alignment)} {}

    auto header() const -> const vector_block& { return *static_cast<const vector_block*>(__builtin_assume_aligned(bytes.data(), alignof(vector_block))); }

    template <typename Row>
    auto rows(const vector_rows& held) const -> std::span<const Row> {
        const auto place = bytes.subspan(std::size_t{held.first} * vector_block_alignment, std::size_t{held.count} * sizeof(Row));
        return listed(static_cast<const Row*>(__builtin_assume_aligned(place.data(), alignof(Row))), held.count);
    }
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
    std::uint64_t bytes{};
    bool empty{true};

    template <std::ranges::input_range Sizes>
    Shared_buffer(vector_picture_role held, const Sizes& sizes)
        : role{held} {
        std::ranges::for_each(sizes, [this](std::uint64_t size) {
            offsets.push_back(bytes);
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
        const auto drawn = view.on(Plane{batch.transform}).before(pixels);
        const auto clip = Plane{batch.transform}.around(Box{batch.bounds}).empty() ? Box{} : Box{batch.clip};
        const auto clipped = view.before(pixels).shared(clip);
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

auto windowed(const Block& block, const vector_view& view, std::uint32_t row, bool distances) -> std::expected<std::vector<Window>, scheduling_refusal> {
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
                    const auto taken = high == batch.first_item + batch.item_count && low == batch.first_item;
                    batch.item_count = taken || copies == 1U ? high - low : 0U;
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
        within("views.spread", view.spread, distances ? std::numeric_limits<float>::min() : 0.0F, spread_limit))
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
        .edges = window.reaches() ? arcs : 0U,
    };
    return window.record.instance_count > 0U ? room : vector_room{};
}

auto fields(const vector_room& room) { return std::bit_cast<std::array<std::uint32_t, sizeof(vector_room) / sizeof(std::uint32_t)>>(room); }

auto fits(const vector_totals& totals) -> bool {
    return std::ranges::all_of(std::views::zip(fields(totals.found), fields(totals.room)), [](const auto& pair) static { return std::get<0>(pair) <= std::get<1>(pair); });
}

auto widened(const vector_totals& totals) -> vector_room {
    std::array<std::uint32_t, sizeof(vector_room) / sizeof(std::uint32_t)> room{};
    std::ranges::transform(fields(totals.found), fields(totals.room), room.begin(), [](std::uint32_t found, std::uint32_t held) static { return found > held ? found + found / 4U : held; });
    return std::bit_cast<vector_room>(room);
}

// --- [PASSES] --------------------------------------------------------------------------

template <typename Count>
auto sized(std::span<const Window> windows, std::uint64_t bytes, Count count) {
    return windows | std::views::transform([=](const Window& window) { return bytes * std::invoke(count, window); });
}

class Picture_plan {
public:
    Picture_plan(Plan& plan, const Block& block, const vector_viewing& viewing, std::span<Window> windows)
        : plan_{std::ref(plan)},
          block_{block},
          viewing_{viewing},
          windows_{windows},
          drawing_{plan.supplied(vector_picture_role_drawing, buffer(block.bytes.size()))},
          counts_{vector_picture_role_counts, sized(windows, sizeof(vector_totals), [](const Window&) static { return 1U; })},
          levels_{vector_picture_role_levels, sized(windows, sizeof(vector_level), [](const Window& window) static { return window.record.level_count; })},
          placed_{vector_picture_role_placed, sized(windows, sizeof(vector_placed), [](const Window& window) static { return window.record.room.placed; })},
          strips_{vector_picture_role_strips, sized(windows, sizeof(vector_strip), [](const Window& window) static { return window.record.room.strips; })},
          tiles_{vector_picture_role_tiles, sized(windows, sizeof(vector_tile), [](const Window& window) static { return window.record.room.tiles; })},
          arcs_{vector_picture_role_arcs, sized(windows, sizeof(vector_arc), [](const Window& window) static { return window.record.room.arcs; })},
          crowded_{vector_picture_role_crowded, sized(windows, sizeof(vector_crowded_tile), [](const Window& window) static { return window.record.room.crowded; })},
          lists_{vector_picture_role_lists, sized(windows, sizeof(vector_tile_list) + sizeof(std::uint32_t), &Window::tiles)},
          references_{vector_picture_role_references, sized(windows, sizeof(vector_reference), [](const Window& window) static { return window.record.room.references; })},
          segments_{vector_picture_role_segments, sized(windows, sizeof(vector_segment), [](const Window& window) static { return window.record.room.segments; })},
          edges_{vector_picture_role_edges, sized(windows, sizeof(vector_arc), [](const Window& window) static { return window.record.room.edges; })} {}

    // --- [COUNTING]

    auto count() -> void {
        const auto kept = [this](const Shared_buffer& held) { return made(held); };
        const auto totals = kept(counts_);
        const auto levels = kept(levels_);
        const auto placed = kept(placed_);
        const auto strips = kept(strips_);
        const auto tiles = kept(tiles_);
        const auto arcs = kept(arcs_);
        const auto crowded = kept(crowded_);
        const auto lists = kept(lists_);
        const auto references = kept(references_);
        const auto segments = kept(segments_);
        const auto edges = kept(edges_);
        std::ranges::for_each(std::views::indices(windows_.size()), [&](std::size_t at) {
            count(windows_[at],
                {
                    .totals = slice(totals, counts_, at),
                    .levels = slice(levels, levels_, at),
                    .placed = slice(placed, placed_, at),
                    .strips = slice(strips, strips_, at),
                    .tiles = slice(tiles, tiles_, at),
                    .arcs = slice(arcs, arcs_, at),
                    .crowded = slice(crowded, crowded_, at),
                    .lists = slice(lists, lists_, at),
                    .references = slice(references, references_, at),
                    .segments = slice(segments, segments_, at),
                    .edges = slice(edges, edges_, at),
                });
        });
    }

    // --- [RESULTS]

    auto draw(std::span<const vector_totals> totals, std::span<const std::uint64_t> leaves, const scheduling_request& request) -> void {
        const auto read = [this](const Shared_buffer& held) { return held.empty ? made(held) : plan_.get().required(held.role, held.content()); };
        const auto levels = read(levels_);
        const auto placed = read(placed_);
        const auto strips = read(strips_);
        const auto tiles = read(tiles_);
        const auto arcs = read(arcs_);
        const auto crowded = read(crowded_);
        const auto lists = read(lists_);
        const auto references = read(references_);
        const auto segments = read(segments_);
        const auto edges = read(edges_);
        const Shared_buffer areas{
            vector_picture_role_areas, totals | std::views::transform([](const vector_totals& held) static { return std::uint64_t{held.areas} * vector_tile_pixels * sizeof(std::uint32_t); })
        };
        const Shared_buffer trees{
            vector_picture_role_trees,
            std::views::zip_transform(
                [](const vector_view& view, std::uint64_t held) static { return view.spread > 0.0F ? std::uint64_t{field_outline_tree_size(static_cast<std::uint32_t>(held))} : 0U; },
                listed(viewing_.views, viewing_.view_count),
                leaves)
        };
        const bool filled = areas.empty || plan_.get().holds(areas.role);
        const bool grown = trees.empty || plan_.get().holds(trees.role);
        const auto area_rows = made(areas);
        const auto tree_rows = made(trees);
        const auto ramps = ramp_rows();
        const auto results = results_of(request);
        const auto kept = [&](std::size_t at) {
            return Kept_rows{
                .totals = {},
                .levels = slice(levels, levels_, at),
                .placed = slice(placed, placed_, at),
                .strips = slice(strips, strips_, at),
                .tiles = slice(tiles, tiles_, at),
                .arcs = slice(arcs, arcs_, at),
                .crowded = slice(crowded, crowded_, at),
                .lists = slice(lists, lists_, at),
                .references = slice(references, references_, at),
                .segments = slice(segments, segments_, at),
                .edges = slice(edges, edges_, at),
            };
        };
        const auto tables = [&](std::size_t at) { return Table_rows{.areas = slice(area_rows, areas, at), .ramps = ramps}; };
        const auto shows = [this](std::size_t at) { return windows_[at].record.drawn[0] > 0U && windows_[at].record.drawn[1] > 0U; };
        const auto seen = std::views::indices(windows_.size()) | std::views::filter(shows) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(filled ? 0UZ : windows_.size()), [&](std::size_t at) { fill(windows_[at], totals[at], kept(at), tables(at)); });
        std::ranges::for_each(std::views::indices(grown ? 0UZ : leaves.size()),
            [&](std::size_t view) { grow(static_cast<std::uint32_t>(view), static_cast<std::uint32_t>(leaves[view]), totals, kept, slice(tree_rows, trees, view)); });
        std::ranges::for_each(std::span{seen}.first(results.empty() ? 0UZ : seen.size()), [&](std::size_t at) { composite(windows_[at], totals[at], kept(at), tables(at), results, request); });
        std::ranges::for_each(std::views::repeat(std::uint32_t{vector_picture_role_distance}, plan_.get().wants(vector_picture_role_distance) ? 1 : 0), [&](std::uint32_t role) {
            const auto target = plan_.get().result(role, plane(scheduling_format_any, request.width, request.height));
            std::ranges::for_each(seen, [&](std::size_t at) { distance(windows_[at], kept(at), slice(tree_rows, trees, windows_[at].view), target); });
        });
        std::ranges::for_each(std::views::repeat(viewing_.query, plan_.get().wants(vector_picture_role_hits) ? 1 : 0), [&](const vector_query& query) { answer(query, totals, kept); });
    }

private:
    struct Kept_rows {
        Slice totals;
        Slice levels;
        Slice placed;
        Slice strips;
        Slice tiles;
        Slice arcs;
        Slice crowded;
        Slice lists;
        Slice references;
        Slice segments;
        Slice edges;
    };

    struct Table_rows {
        Slice areas;
        std::array<Slice, 3> ramps;
    };

    struct Result {
        std::uint32_t slot;
        Resource resource;
    };

    static auto slice(Resource resource, const Shared_buffer& held, std::size_t window) -> Slice { return {.resource = resource, .offset = held.offsets[window]}; }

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

    auto count(const Window& window, const Kept_rows& rows) -> void {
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
        const Slice deep{.resource = rows.lists.resource, .offset = rows.lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};

        // --- [PLACING]

        state(over("vector_window_open", 1U), {rows.totals.written()}, {stated});
        state(over("vector_place_levels", record.level_count), {drawing, rows.levels.written()}, {stated, batches});
        state(over("vector_place_counts", instances), {drawing, places.written(), strip_sums.written(), curve_sums.written()}, {stated, batches});
        std::ranges::for_each(std::span{sums}.first(instances > 0U ? sums.size() : 0U), [&](const Slice& held) { summed(plan_, held.resource, instances); });
        state(over("vector_place", instances),
            {drawing, places, strip_sums, curve_sums, rows.placed.written(), rows.strips.written(), rows.levels.updated(), rows.totals.updated()},
            {stated, batches, measured});

        // --- [OUTLINES]

        const auto traced = instances > 0U ? 1U : 0U;
        state(over("vector_pieces", traced * room.curves), {drawing, rows.placed, pieces.written(), rows.totals.updated()}, {stated, spans});
        state(over("vector_arcs", traced * room.pieces), {drawing, rows.placed, pieces, rows.arcs.written(), rows.totals.updated()}, {stated, spans});

        // --- [TILES]

        state(over("vector_crossings", traced * room.arcs), {rows.placed, rows.arcs, rows.strips.updated(), rows.totals}, {stated});
        state(over("vector_tile_rows", traced * room.strips), {rows.strips.updated(), rows.tiles.written(), rows.totals.updated()}, {stated});
        state(over("vector_tile_counts", traced * room.arcs), {rows.placed, rows.arcs, rows.strips, rows.tiles.updated(), rows.totals}, {stated});
        state(over("vector_tile_windings", traced * room.strips), {drawing, rows.placed, rows.strips.updated(), rows.tiles.updated(), rows.crowded.written(), rows.totals.updated()}, {stated});
        state(over("vector_segments", traced * room.arcs), {rows.placed, rows.arcs, rows.strips, rows.tiles.updated(), rows.segments.written(), rows.totals}, {stated});

        // --- [LISTS]

        state(in_groups("vector_row_lists", grid[1]), {drawing, rows.placed, row_table.written(), row_shapes.written(), rows.totals.updated()}, {stated});
        state(in_groups("vector_tile_lists", vector_steps(grid[0], vector_strip_tiles), grid[1]),
            {drawing, rows.placed, rows.strips, rows.levels, row_table, row_shapes, rows.lists.written(), deep.written(), rows.references.written(), rows.totals.updated()},
            {stated});

        // --- [EDGES]

        state(over("vector_edges", window.reaches() ? traced * room.arcs : 0U),
            {drawing, rows.levels, rows.placed, rows.strips, rows.tiles, rows.arcs, rows.segments, rows.lists, rows.references, rows.edges.written(), rows.totals.updated()},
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

    auto fill(const Window& window, const vector_totals& totals, const Kept_rows& rows, const Table_rows& tables) -> void {
        const Record stated{window.record};
        const Slice drawing{.resource = drawing_, .offset = 0U};
        const Slice checkpoints{
            .resource =
                plan_.get().scratch(buffer(std::max(std::uint64_t{totals.partitioned}, std::uint64_t{1}) * vector_tile_pixels * vector_sample_rows * vector_sample_columns * sizeof(std::int32_t))),
            .offset = 0U
        };
        const auto areas = [&](std::uint32_t tiles, const vector_dense_request& request) {
            state(over("vector_dense_areas", vector_tile_pixels, tiles),
                {drawing, rows.placed, rows.tiles, rows.segments, rows.crowded, tables.areas.updated(), checkpoints.updated()},
                {stated, Record{request}});
        };
        areas(totals.dense, {.chunk = 0U, .tail = 0U});
        std::ranges::for_each(std::views::indices(totals.partitioned > 0U ? vector_steps(totals.most, vector_dense_segments) : 0U),
            [&](std::uint32_t chunk) { areas(totals.partitioned, {.chunk = chunk, .tail = window.record.room.crowded}); });
    }

    auto grow(std::uint32_t view, std::uint32_t leaves, std::span<const vector_totals> totals, const auto& kept, const Slice& tree) -> void {
        const auto capacity = std::max(leaves, 1U);
        const Slice pairs{.resource = plan_.get().scratch(buffer(std::uint64_t{capacity} * 2U * sizeof(std::uint32_t), leaves == 0U)), .offset = 0U};
        const Slice gathered{.resource = plan_.get().scratch(buffer(std::uint64_t{capacity} * sizeof(vector_arc), leaves == 0U)), .offset = 0U};
        std::ranges::for_each(std::views::indices(windows_.size()) | std::views::filter([&](std::size_t at) { return windows_[at].view == view; }),
            [&](std::size_t at) { state(over("vector_tree_keys", totals[at].found.edges), {kept(at).edges, pairs.written(), gathered.written()}, {Record{windows_[at].part}}); });
        const auto ordered = leaves > 1U ? sorted(plan_, pairs.resource, {.capacity = leaves, .first = 0U, .last = 32U, .descending = 0U}) : pairs.resource;
        const auto layout = field_outline_tree_layout(leaves, edge_seam);
        const Record stated{layout};
        state(over("vector_tree_leaves", capacity), {Slice{.resource = ordered, .offset = 0U}, gathered, tree.written()}, {stated});
        const auto firsts = std::span{layout.first_node}.first(layout.level_count);
        std::ranges::for_each(std::views::indices(layout.level_count), [&](std::uint32_t level) {
            const auto end = level + 1U < layout.level_count ? firsts[level + 1U] : layout.node_count;
            state(over("vector_tree_nodes", end - firsts[level]), {tree.updated()}, {stated, Record{level}});
        });
    }

    auto distance(const Window& window, const Kept_rows& rows, const Slice& tree, Resource target) -> void {
        const Slice drawing{.resource = drawing_, .offset = 0U};
        auto arguments = bound(std::array{drawing, rows.levels, rows.placed, rows.strips, rows.tiles, rows.segments, rows.lists, rows.references, tree});
        arguments.push_back({.kind = scheduling_argument_kind_texture, .slot = 0U, .resource = std::to_underlying(target), .access = scheduling_access_updated});
        plan_.get().add(over("vector_distances", window.record.drawn[0], window.record.drawn[1]), std::move(arguments), {.records = {Record{window.record}, Record{window.part}}});
    }

    auto answer(const vector_query& query, std::span<const vector_totals> totals, const auto& kept) -> void {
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
            const auto held = kept(own[rank]);
            state(over("vector_query_window", query.point_count),
                {drawing, held.levels, held.placed, held.strips, held.tiles, held.segments, points, found.written()},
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

    auto composite(const Window& window, const vector_totals& totals, const Kept_rows& rows, const Table_rows& tables, std::span<const Result> results, const scheduling_request& request) -> void {
        const Slice drawing{.resource = drawing_, .offset = 0U};
        const std::array read{drawing, rows.levels, rows.placed, rows.strips, rows.tiles, rows.segments, tables.areas, rows.lists, rows.references, tables.ramps[0], tables.ramps[1], tables.ramps[2]};
        const Record stated{window.record};
        const Record batches{window.batches};
        const auto constants = std::array{vector_result_constant_color, vector_result_constant_coverage, vector_result_constant_identity} | std::views::transform([&](vector_result_constant index) {
            return scheduling_constant{.index = index, .value = std::ranges::contains(results, std::uint32_t{index}, &Result::slot) ? 1U : 0U, .type = scheduling_constant_type_bool};
        }) | std::ranges::to<std::vector>();
        const auto pass_of = [&](const char* function, std::uint32_t width, std::uint32_t height) {
            auto pass = over(function, width, height);
            pass.constants = constants.data();
            pass.constant_count = constants.size();
            return pass;
        };
        const auto textures = [&](std::vector<scheduling_argument> arguments) {
            std::ranges::transform(results, std::back_inserter(arguments), [](const Result& result) static {
                return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = result.slot, .resource = std::to_underlying(result.resource), .access = scheduling_access_updated};
            });
            return arguments;
        };
        const auto held = block_.header().depth + 1U;
        const auto pixel_bytes = std::uint64_t{vector_progress_bytes} + std::uint64_t{held} * vector_held_bytes;
        const auto scratch = viewing_.scratch != 0U ? viewing_.scratch : usual_scratch;
        const auto batch = std::min(static_cast<std::uint32_t>(std::clamp(scratch / (pixel_bytes * vector_tile_pixels), std::uint64_t{1}, std::uint64_t{vector_none})), std::max(totals.deep, 1U));
        const auto saved = [&](std::uint64_t bytes) { return Slice{.resource = plan_.get().scratch(buffer(std::uint64_t{batch} * vector_tile_pixels * bytes)), .offset = 0U}; };
        const Slice progress = saved(vector_progress_bytes);
        const Slice levels = saved(std::uint64_t{held} * vector_held_bytes);
        const Slice deep{.resource = rows.lists.resource, .offset = rows.lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};
        const auto rounds = vector_steps(totals.steps, vector_composite_steps);
        const auto each_round = [&](const auto& drawn) {
            std::ranges::for_each(std::views::indices(vector_steps(totals.deep, batch)), [&](std::uint32_t part) {
                std::ranges::for_each(std::views::indices(std::max(rounds, 1U)), [&](std::uint32_t round) {
                    const vector_deep_request asked{.first = part * batch, .round = round, .held = held};
                    std::invoke(drawn, asked, std::min(batch, totals.deep - asked.first));
                });
            });
        };
        const std::array continued{deep, progress.updated(), levels.updated()};
        constexpr std::array continued_slots{14U, 15U, 16U};
        const auto written = [&] {
            plan_.get().add(pass_of("vector_composite", window.record.drawn[0], window.record.drawn[1]), textures(bound(read)), {.records = {stated, batches}});
            each_round([&](const vector_deep_request& asked, std::uint32_t tiles) {
                auto arguments = bound(read);
                arguments.append_range(bound(continued, continued_slots));
                plan_.get().add(pass_of("vector_composite_deep", vector_tile_pixels, tiles), textures(std::move(arguments)), {.records = {stated, batches, Record{asked}}});
            });
        };
        const auto blended = [&] {
            const scheduling_target target{.resource = std::to_underlying(results.front().resource), .access = scheduling_access_updated};
            const auto drawn = [&](const char* fragment, std::uint32_t tiles, vector_deep_request asked) {
                asked.page = {static_cast<float>(request.width), static_cast<float>(request.height)};
                const scheduling_draw draw{.vertex = "vector_tile_vertex", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip};
                auto arguments = bound(read);
                arguments.append_range(bound(continued, continued_slots));
                auto seen = bound(std::array{rows.lists, deep}, std::array{7U, 14U});
                std::ranges::for_each(seen, [](scheduling_argument& argument) static { argument.stage = scheduling_stage_vertex; });
                arguments.append_range(seen);
                plan_.get().add({.function = fragment, .draw = &draw, .grid = {4U, tiles, 1U}},
                    std::move(arguments),
                    {.records = {
                         Record{window.record}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                         batches,
                         Record{asked}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                     }});
            };
            drawn("vector_tile_fragment", window.tiles, {});
            each_round([&](const vector_deep_request& asked, std::uint32_t tiles) { drawn("vector_deep_tile_fragment", tiles, asked); });
        };
        viewing_.blended != 0U ? blended() : written();
    }

    std::reference_wrapper<Plan> plan_;
    Block block_;
    vector_viewing viewing_;
    std::span<Window> windows_;
    Resource drawing_;
    Shared_buffer counts_;
    Shared_buffer levels_;
    Shared_buffer placed_;
    Shared_buffer strips_;
    Shared_buffer tiles_;
    Shared_buffer arcs_;
    Shared_buffer crowded_;
    Shared_buffer lists_;
    Shared_buffer references_;
    Shared_buffer segments_;
    Shared_buffer edges_;
};

auto edges_before(std::span<Window> windows, std::span<const vector_totals> totals, std::size_t views) -> std::vector<std::uint64_t> {
    std::vector<std::uint64_t> leaves(views);
    std::ranges::for_each(std::views::indices(totals.size()), [&](std::size_t at) {
        auto& held = leaves[windows[at].view];
        windows[at].part.first = static_cast<std::uint32_t>(std::min(held, std::uint64_t{field_tree_leaf_limit}));
        held += totals[at].found.edges;
    });
    return leaves;
}

auto makeable(const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto bit = [](vector_picture_role role) static { return std::uint64_t{1} << role; };
    constexpr auto results = (bit(vector_picture_role_identity) << 1U) - 1U;
    constexpr auto made = bit(vector_picture_role_color) | bit(vector_picture_role_coverage) | bit(vector_picture_role_distance) | bit(vector_picture_role_identity);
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
    return (request.wanted >> vector_picture_role_hits & 1U) != 0U ? checked() : std::expected<void, scheduling_refusal>{};
}

auto planned(const vector_viewing& viewing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const Block block{viewing.drawing};
    const auto views = listed(viewing.views, viewing.view_count);
    const bool distances = (request.wanted >> vector_picture_role_distance & 1U) != 0U;
    std::vector<Window> windows{};
    const auto gather = [&] {
        return each_row(views, [&](const vector_view& view, std::uint32_t row) {
            return windowed(block, view, row, distances).transform([&](std::vector<Window> made) { std::ranges::move(made, std::back_inserter(windows)); });
        });
    };
    return makeable(request).and_then([&] { return answerable(viewing, request); }).and_then(gather).and_then([&]() -> std::expected<Plan, scheduling_refusal> {
        static_assert(sizeof(vector_totals) % vector_block_alignment == 0U);
        const auto found = listed(static_cast<const vector_totals*>(viewing.counts), viewing.counts != nullptr ? windows.size() : 0UZ);
        const bool counted = !found.empty() && std::ranges::all_of(found, fits);
        const auto fullest = std::ranges::fold_left(found | std::views::transform(&vector_totals::most), 0U, [](std::uint32_t most, std::uint32_t next) static { return std::max(most, next); });
        std::ranges::for_each(std::views::indices(windows.size()), [&](std::size_t at) {
            windows[at].record.room = found.empty() ? guessed(windows[at], windows.size()) : counted ? found[at].room : widened(found[at]);
        });
        const auto leaves = edges_before(windows, found, views.size());
        const auto measured = each_row(leaves, [](std::uint64_t held, std::uint32_t row) static { return within("views", held, 0U, std::uint32_t{field_tree_leaf_limit}, row); });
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
