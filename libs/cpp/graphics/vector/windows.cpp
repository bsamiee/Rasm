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
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.hxx"

#include "drawings.h"
#include "drawings.hxx"
#include "paints.h"
#include "paths.h"
#include "paths.hxx"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::counts;
using graphics::scheduling::each_row;
using graphics::scheduling::entry_within_limits;
using graphics::scheduling::every;
using graphics::scheduling::finite;
using graphics::scheduling::includes;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::role_mask;
using graphics::scheduling::sorted;
using graphics::scheduling::summed;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;
using graphics::vector::Block;
using graphics::vector::Box;
using graphics::vector::measure;
using graphics::vector::Projective;
using graphics::vector::wide;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_scratch = std::uint64_t{64} << 20U;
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
            bytes = std::saturating_add(bytes, std::uint64_t{graphics::scheduling::aligned(std::max(size, std::uint64_t{1}), vector_block_alignment)});
        });
    }

    auto content() const -> scheduling_resource { return buffer(bytes); }
};

struct Kept_buffer {
    vector_picture_role role;
    std::uint64_t (*bytes)(const Window&);
};

struct Tree_kind {
    std::span<const vector_picture_role> results;
    vector_picture_role rows;
    const char* function;
    std::uint32_t vector_room::* count;
    bool (*grows)(const vector_view&);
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
        const auto reached = pixels.grown(double{batch.margin} + double{batch.viewport_margin} * double{std::max(viewport.x, viewport.y)});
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
        const auto shift = rowed ? double{batch.row_shift} : 0.0;
        const auto left = std::floor(cells.low.x - std::max(shift, 0.0));
        const auto top = rowed ? std::floor(cells.low.y) : 0.0;
        const auto across = std::max(std::ceil(cells.high.x - std::min(shift, 0.0)) - left + 1, 0.0);
        const auto down = rowed ? std::max(std::ceil(cells.high.y) - top + 1, 0.0) : 1.0;
        constexpr auto least = std::numeric_limits<std::int32_t>::lowest();
        constexpr auto most = std::numeric_limits<std::int32_t>::max();
        return every(within("instances.column", across * down, 0U, std::uint32_t{vector_instance_limit}),
            within("instances.column", std::min(left, top), least, most),
            within("instances.column", std::max(left + across - 1, top + down - 1), least, most))
            .transform([&] {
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

auto windowed(const Block& block, const vector_view& view, std::uint32_t row, std::uint64_t wanted, std::vector<Window>& windows) -> std::expected<void, scheduling_refusal> {
    const auto& header = block.header();
    const auto firsts = block.rows<std::uint32_t>(header.nodes);
    const auto drawn = block.rows<std::uint64_t>(header.drawn);
    const auto projection = Projective::of(view.transform);
    const auto margin = std::ceil(double{view.spread});
    const auto extent = simd_double(simd_uint2{view.extent[0], view.extent[1]});
    const auto page = simd_double(simd_uint2{view.origin[0], view.origin[1]});
    const auto viewport = viewport_of(view);
    constexpr auto side = double{vector_window_side};
    const auto side_count = [&](double length) { return std::ceil((length + 2 * margin) / side); };
    const auto across = side_count(extent.x);
    const auto down = side_count(extent.y);
    const auto make = [&](std::uint32_t at) {
        const auto columns = static_cast<std::uint32_t>(across);
        const auto offset = simd_double(simd_uint2{at % columns, at / columns}) * side;
        const auto corner = offset - margin;
        const auto origin = page + corner;
        const auto placed = projection.from(origin);
        const auto whole = simd_min(extent + margin - corner, simd_double2{side, side});
        const auto skip = simd_clamp(-corner, simd_double2{}, whole);
        const auto size = simd_uint(whole);
        const auto opening = simd_uint(skip);
        const auto visible = simd_uint(simd_clamp(extent - corner, skip, whole) - skip);
        const auto coordinate = [](double pixel) static { return static_cast<std::uint32_t>(static_cast<std::int64_t>(pixel)); };
        const auto place = simd_clamp(corner, simd_double2{}, extent);
        const Box pixels{.low = {0, 0}, .high = whole};
        const auto& color = view.background;
        Window window{
            .view = row - 1U,
            .tiles = vector_steps(size.x, vector_tile_side) * vector_steps(size.y, vector_tile_side),
            .part = {.corner = simd_float(offset), .extent = static_cast<float>(simd_reduce_max(extent) + 2 * margin), .reach = view.spread},
            .record =
                {
                    .viewport = viewport,
                    .matrix = placed.packed(),
                    .background = header.inks == 0U ? packed_float4{color.x * color.w, color.y * color.w, color.z * color.w, color.w} : packed_float4{color.w, color.w, color.w, color.w},
                    .origin = {coordinate(origin.x), coordinate(origin.y)},
                    .extent = {size.x, size.y},
                    .first = {opening.x, opening.y},
                    .drawn = {visible.x, visible.y},
                    .place = {view.place[0] + coordinate(place.x), view.place[1] + coordinate(place.y)},
                    .root = root_of(block, view),
                    .batch_count = header.batches.count,
                    .regions = std::max(view.regions, 2U),
                    .flatness = view.flatness,
                    .dither = view.dither,
                    .encoding = header.encoding,
                },
            .stroked = view.strokes != 0U,
        };
        auto& record = window.record;
        window.batches.reserve(record.batch_count);
        const auto first = firsts[view.first_node];
        const auto end = firsts[view.node_count == 0U ? firsts.size() - 1U : view.first_node + view.node_count];
        const auto accumulated = [&](const vector_batch& source) {
            return repeated(source, placed, pixels, viewport).and_then([&](vector_batch batch) {
                const auto low = std::max(batch.first_item, first);
                const auto high = std::max(std::min(batch.first_item + batch.item_count, end), low);
                const auto copies = copies_of(batch);
                const auto curves = drawn[high] - drawn[low];
                const auto room = [copies](std::uint32_t used, std::uint64_t count) { return count == 0U ? copies : (vector_instance_limit - used) / count; };
                batch.item_count = high - low;
                batch.first_item = low;
                batch.first_instance = record.instance_count;
                batch.first_placed_level = record.level_count;
                const auto available = std::min({room(record.instance_count, batch.item_count), room(record.level_count, batch.level_count), room(window.curves, curves)});
                return within("views", copies, 0U, available).transform([&] {
                    record.instance_count += static_cast<std::uint32_t>(copies * batch.item_count);
                    record.level_count += static_cast<std::uint32_t>(copies * batch.level_count);
                    window.curves += static_cast<std::uint32_t>(copies * curves);
                    window.batches.push_back(batch);
                });
            });
        };
        return data::outcomes::each(block.rows<vector_batch>(header.batches), accumulated).transform([&] {
            measure_in(window, block, placed);
            record.span_count = static_cast<std::uint32_t>(window.measured.size());
            windows.push_back(std::move(window));
        });
    };
    const auto nodes = static_cast<double>(firsts.size() - 1U);
    return every(within("views.extent", simd_reduce_min(extent), 1U, std::numeric_limits<std::uint32_t>::max()),
        within("views.extent", static_cast<double>(windows.size()) + across * down, 1U, std::uint32_t{vector_item_limit}),
        within("views.origin", simd_reduce_max(page + extent) + margin, 0, std::numeric_limits<std::int32_t>::max()),
        within("views.place", simd_reduce_max(simd_double(simd_uint2{view.place[0], view.place[1]}) + extent), 0U, std::numeric_limits<std::uint32_t>::max()),
        finite("views.transform", view.transform),
        finite("views.background", view.background),
        finite("views.viewport", view.viewport),
        entry_within_limits<&vector_viewing::views>(view, 0U, view.flatness, view.dither, view.spread),
        within("views.first_node", view.first_node, 0.0, nodes),
        within("views.node_count", static_cast<double>(view.first_node) + view.node_count, 0.0, nodes),
        within("views.regions", view.regions, 0.0, vector_sample_rows * vector_sample_columns),
        std::ranges::any_of(distances, [wanted](auto role) { return includes(wanted, role); })
            ? within("views.spread", view.spread, graphics::scheduling::least_normal, graphics::scheduling::greatest_finite)
            : std::expected<void, scheduling_refusal>{},
        within("views.strokes", view.strokes, includes(wanted, vector_picture_role_stroke) ? 1U : 0U, 1U))
        .and_then([&] { return data::outcomes::each(std::views::indices(static_cast<std::uint32_t>(across * down)), make); })
        .transform_error([row](scheduling_refusal refusal) {
            refusal.row = refusal.row == 0U ? row : refusal.row;
            return refusal;
        });
}

// --- [ROOM]

auto capacity(std::uint64_t rows) -> std::uint32_t { return static_cast<std::uint32_t>(std::min<std::uint64_t>(rows, vector_none - 1U)); }

auto guessed(const Window& window, std::size_t windows) -> vector_room {
    const auto share = [&](std::uint32_t whole) { return std::uint64_t{whole} / windows + 1024U; };
    const auto pieces = share(window.curves);
    const auto arcs = capacity(2U * pieces);
    const auto strips = capacity(4U * share(window.record.instance_count));
    const vector_room room{
        .placed = window.record.instance_count,
        .curves = window.curves,
        .pieces = capacity(pieces),
        .arcs = arcs,
        .strips = strips,
        .tiles = arcs,
        .crowded = 1024U,
        .row_shapes = strips,
        .references = capacity(4ULL * strips),
        .segments = arcs,
        .middles = window.stroked ? arcs : 0U,
        .edges = window.reaches() ? arcs : 0U,
    };
    return window.record.instance_count > 0U ? room : vector_room{};
}

auto capacities(const vector_room& room) { return std::bit_cast<std::array<std::uint32_t, sizeof(vector_room) / sizeof(std::uint32_t)>>(room); }

auto fits(const vector_totals& totals) -> bool { return std::ranges::all_of(std::views::zip_transform(std::less_equal{}, capacities(totals.found), capacities(totals.room)), std::identity{}); }

auto resized(const vector_totals& totals) -> vector_room {
    auto room = capacities(totals.room);
    std::ranges::transform(capacities(totals.found), room, room.begin(), [enough = fits(totals)](std::uint32_t found, std::uint32_t held) {
        const auto widened = std::uint64_t{found} + found / 4U;
        return capacity(enough ? widened + 1024U : found > held ? widened : held);
    });
    return std::bit_cast<vector_room>(room);
}

// --- [BUFFERS]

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

    auto count() -> void {
        const auto resources = kept_ | std::views::transform([this](const Shared_buffer& held) { return made(held); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(windows_.size()), [&](std::size_t at) { count(windows_[at], kept(resources, at)); });
    }

    auto draw(std::span<const vector_totals> totals, std::span<const std::uint64_t> leaves, const scheduling_request& request, std::optional<const vector_query&> query) -> void {
        const auto resources = kept_ | std::views::transform([this](const Shared_buffer& held) {
            return held.role == vector_picture_role_counts ? Resource::none : held.empty ? made(held) : plan_.get().required(held.role, held.content());
        }) | std::ranges::to<std::vector>();
        const auto& header = block_.header();
        const bool flat = header.inks == 0U && header.levels.count == 0U && std::ranges::any_of(totals, [](const vector_totals& held) static { return held.deep > 0U; })
                          && std::ranges::all_of(block_.rows<vector_item>(header.items), [](const vector_item& item) static { return item.blend_mode == shading_blend_mode_normal; })
                          && std::ranges::none_of(block_.rows<vector_paint>(header.paints), [](const vector_paint& paint) static { return paint.kind == vector_paint_kind_image; });
        const auto masks = [flat](const vector_totals& held) {
            const auto bytes = std::uint64_t{held.found.crowded} * vector_tile_pixels * vector_area_words * sizeof(std::uint32_t);
            return flat && held.deep > 0U ? std::max(bytes, std::uint64_t{vector_block_alignment}) : bytes;
        };
        const Shared_buffer areas{vector_picture_role_areas, totals | std::views::transform([&](const vector_totals& held) {
                                      return masks(held) + (flat ? std::uint64_t{held.deep} * vector_tile_pixels * sizeof(packed_float4) : 0U);
                                  })};
        const auto views = borrowed(viewing_.views, viewing_.view_count);
        const auto grows = [&](std::size_t tree) { return tree_kinds[tree % tree_kinds.size()].grows(views[tree / tree_kinds.size()]); };
        const auto tree_size = [&](std::size_t tree) { return grows(tree) ? std::uint64_t{field_outline_tree_size(static_cast<std::uint32_t>(leaves[tree]))} : 0U; };
        const Shared_buffer trees{vector_picture_role_trees, std::views::indices(leaves.size()) | std::views::transform(tree_size)};
        const bool filled = areas.empty || plan_.get().holds(areas.role);
        const bool grown = trees.empty || plan_.get().holds(trees.role);
        const auto area_rows = made(areas);
        const auto tree_rows = made(trees);
        const auto ramps = ramp_rows();
        const auto output = [this](vector_picture_role role) { return plan_.get().wanted(role, plan_.get().picture()); };
        std::array<Resource, vector_result_constant_identity + 1U> results{};
        results[vector_result_constant_color] = output(vector_picture_role_color);
        results[vector_result_constant_coverage] = output(vector_picture_role_coverage);
        results[vector_result_constant_identity] = output(vector_picture_role_identity);
        const std::array films{output(vector_picture_role_inks), output(vector_picture_role_later_inks)};
        const auto shows = [this](std::size_t at) { return windows_[at].record.drawn[0] > 0U && windows_[at].record.drawn[1] > 0U; };
        const auto seen = std::views::indices(windows_.size()) | std::views::filter(shows) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(filled ? 0UZ : windows_.size()), [&](std::size_t at) { fill(windows_[at], totals[at], kept(resources, at), slice(area_rows, areas, at)); });
        std::ranges::for_each(std::views::indices(grown ? 0UZ : leaves.size()) | std::views::filter(grows),
            [&](std::size_t tree) { grow(tree, static_cast<std::uint32_t>(leaves[tree]), totals, resources, slice(tree_rows, trees, tree)); });
        const auto draw_window = [&](std::size_t at, const vector_window& record, std::span<const Resource> targets) {
            const auto storage = slice(area_rows, areas, at);
            const auto layer = flat && totals[at].deep > 0U ? std::optional{Slice{.resource = area_rows, .offset = storage.offset + masks(totals[at])}} : std::nullopt;
            composite(windows_[at], record, totals[at], kept(resources, at), storage, ramps, targets, request, layer);
        };
        const auto deep = [&](std::size_t at) { return totals[at].deep > 0U; };
        std::ranges::for_each(std::span{seen}.first(flat && !filled ? seen.size() : 0UZ) | std::views::filter(deep), [&](std::size_t at) { draw_window(at, windows_[at].record, {}); });
        const auto draws = std::ranges::any_of(results, [](Resource target) static { return target != Resource::none; });
        std::ranges::for_each(std::span{seen}.first(draws ? seen.size() : 0UZ), [&](std::size_t at) { draw_window(at, windows_[at].record, results); });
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
                draw_window(at, record, std::array<Resource, vector_result_constant_identity + 1U>{layers[row]});
            });
            std::ranges::for_each(plates, [&](std::size_t index) {
                auto record = window.record;
                record.first_ink = static_cast<std::uint32_t>(index) * 4U;
                const auto next = layers[index + 1U] == Resource::none ? layers[index] : layers[index + 1U];
                auto& plan = plan_.get();
                plan.add(over({.function = "vector_films"}, record.drawn[0], record.drawn[1]),
                    {plan.binding(layers[index]), plan.binding(next, scheduling_access_read, 1U), plan.binding(films[index], scheduling_access_updated, 2U)},
                    {.records = {Record{record}, Record{inks}}});
            });
        });
        const auto wanted = [this](vector_picture_role role) { return plan_.get().wants(role); };
        std::ranges::for_each(std::views::indices(tree_kinds.size()), [&](std::size_t number) {
            const auto& kind = tree_kinds[number];
            std::ranges::for_each(kind.results | std::views::filter(wanted), [&](vector_picture_role role) {
                const auto target = plan_.get().result(role, plan_.get().picture());
                std::ranges::for_each(seen, [&](std::size_t at) {
                    const auto tree = windows_[at].view * tree_kinds.size() + number;
                    search(kind, windows_[at], kept(resources, at), slice(tree_rows, trees, tree), target, role);
                });
            });
        });
        std::ranges::for_each(query, [&](const vector_query& requested) { answer(requested, totals, resources); });
    }

private:
    std::reference_wrapper<Plan> plan_;
    Block block_;
    vector_viewing viewing_;
    std::span<const Window> windows_;
    Slice drawing_;
    std::vector<Shared_buffer> kept_{};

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

    auto bound(std::span<const Slice> slices, std::span<const std::uint32_t> slots = {}, scheduling_stage stage = scheduling_stage_main) const -> std::vector<scheduling_argument> {
        return std::views::indices(slices.size()) | std::views::transform([&](std::size_t at) {
            const auto& [resource, access, offset] = slices[at];
            auto argument = plan_.get().binding(resource, access, slots.empty() ? static_cast<std::uint32_t>(at) : slots[at], stage);
            argument.offset = offset;
            return argument;
        }) | std::ranges::to<std::vector>();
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
        const auto pieces = scratch(buffer<vector_piece>(room.pieces));
        const auto row_table = scratch(buffer<vector_row_shapes>(grid[1]));
        const auto row_shapes = scratch(buffer<std::uint32_t>(room.row_shapes));
        const Record stated{record};
        const Record batches{window.batches};
        const auto measured = listed(window.measured, vector_measured_instance{});
        const auto spans = listed(window.spans, vector_span{});
        const Slice deep{.resource = lists.resource, .offset = lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};

        state(over({.function = "vector_place_levels"}, record.level_count), {drawing_, levels.written()}, {stated, batches});
        state(over({.function = "vector_place_counts"}, instances), {drawing_, counted[0].written(), counted[1].written(), counted[2].written()}, {stated, batches});
        const auto before = [&](const Slice& held) -> Slice { return instances > 0U ? Slice{.resource = summed(plan_, held.resource, instances)} : held; };
        const std::array sums{before(counted[0]), before(counted[1]), before(counted[2])};
        state(over({.function = "vector_window_open"}, 1U), {totals.written(), sums[0], sums[1], sums[2]}, {stated});
        state(over({.function = "vector_place"}, instances), {drawing_, sums[0], sums[1], sums[2], placed.written(), strips.written(), levels.updated(), totals}, {stated, batches, measured});

        const auto traced = instances > 0U ? 1U : 0U;
        state(over({.function = "vector_pieces"}, traced * room.curves), {drawing_, placed, pieces.written(), totals.updated()}, {stated, spans});
        state(over({.function = "vector_arcs"}, traced * room.pieces), {drawing_, placed, pieces, arcs.written(), totals.updated()}, {stated, spans});
        state(over({.function = "vector_middles"}, window.stroked ? traced * room.pieces : 0U),
            {drawing_, levels, placed, pieces, middles.written(), totals.updated()},
            {stated, Record{window.part}, spans});

        state(over({.function = "vector_crossings"}, traced * room.arcs), {placed, arcs, strips.updated(), totals}, {stated});
        state(over({.function = "vector_tile_rows"}, traced * room.strips), {strips.updated(), tiles.written(), totals.updated()}, {stated});
        state(over({.function = "vector_tile_counts"}, traced * room.arcs), {placed, arcs, strips, tiles.updated(), totals.updated()}, {stated});
        state(over({.function = "vector_tile_windings"}, traced * room.strips), {drawing_, placed, strips.updated(), tiles.updated(), crowded.written(), totals.updated()}, {stated});
        state(over({.function = "vector_segments"}, traced * room.arcs), {placed, arcs, strips, tiles.updated(), segments.written(), totals}, {stated});

        state(over({.function = "vector_row_lists", .unit = scheduling_unit_groups}, grid[1]), {drawing_, placed, row_table.written(), row_shapes.written(), totals.updated()}, {stated});
        state(over({.function = "vector_tile_lists", .unit = scheduling_unit_groups}, vector_steps(grid[0], vector_strip_tiles), grid[1]),
            {drawing_, placed, strips, levels, row_table, row_shapes, lists.written(), deep.written(), references.written(), totals.updated()},
            {stated});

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
        const auto most = std::ranges::fold_left(patches, 0U, std::ranges::max);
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
        const auto checkpoints = scratch(buffer<std::int32_t>(std::max<std::uint64_t>(totals.partitioned, 1U) * vector_tile_pixels * vector_sample_rows * vector_sample_columns));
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
        const auto pairs = scratch(buffer<std::uint32_t>(std::uint64_t{capacity} * 2U, leaves == 0U));
        const auto gathered = scratch(buffer<vector_edge>(capacity, leaves == 0U));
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
        arguments.push_back(plan_.get().binding(target, scheduling_access_updated));
        Reads reads{.records = {Record{window.record}, Record{window.part}}};
        reads.constants.resize(role == vector_picture_role_multichannel_distance ? 1UZ : 0UZ, constant(vector_result_constant_multichannel, true));
        plan_.get().add(over({.function = kind.function}, window.record.drawn[0], window.record.drawn[1]), std::move(arguments), reads);
    }

    auto answer(const vector_query& query, std::span<const vector_totals> totals, std::span<const Resource> resources) -> void {
        const auto own = windows_of(query.view);
        const auto rows = std::uint64_t{query.point_count} * query.hit_count;
        const Slice points{.resource = plan_.get().required(vector_picture_role_points, buffer<packed_float2>(query.point_count))};
        const Slice hits{.resource = plan_.get().result(vector_picture_role_hits, buffer<vector_hit>(rows))};
        const auto found = scratch(buffer<vector_found>(rows * own.size()));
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

    auto composite(const Window& window,
        const vector_window& record,
        const vector_totals& totals,
        const std::array<Slice, kept_buffers.size()>& rows,
        const Slice& areas,
        const std::array<Slice, 4>& ramps,
        std::span<const Resource> results,
        const scheduling_request& request,
        std::optional<Slice> layer) -> void {
        const auto& [counted, levels, placed, strips, tiles, arcs, crowded, lists, references, segments, middles, edges] = rows;
        const std::array read{drawing_, levels, placed, strips, tiles, segments, areas, lists, references, ramps[0], ramps[1], ramps[2], ramps[3]};
        const Record stated{record};
        const Record batches{window.batches};
        const auto slots = std::views::indices(static_cast<std::uint32_t>(results.size()));
        const auto present = [&](std::uint32_t slot) { return results[slot] != Resource::none; };
        auto active = slots | std::views::filter(present);
        const auto constants = slots | std::views::transform([&](std::uint32_t slot) { return constant(slot, present(slot)); }) | std::ranges::to<std::vector>();
        const auto textures = [&](std::vector<scheduling_argument> arguments, bool first) {
            std::ranges::transform(active, std::back_inserter(arguments), [&](std::uint32_t slot) {
                const bool film = block_.header().inks != 0U && slot == vector_result_constant_color;
                return plan_.get().binding(results[slot], first && film ? scheduling_access_written : scheduling_access_updated, slot);
            });
            return arguments;
        };
        const auto held = block_.header().depth + 1U;
        const auto pixel_bytes = std::uint64_t{vector_progress_bytes} + std::uint64_t{held} * vector_held_bytes;
        const auto memory = viewing_.scratch != 0U ? viewing_.scratch : usual_scratch;
        const auto batch = std::min(static_cast<std::uint32_t>(std::clamp(memory / (pixel_bytes * vector_tile_pixels), std::uint64_t{1}, std::uint64_t{vector_none})), std::max(totals.deep, 1U));
        const Slice deep{.resource = lists.resource, .offset = lists.offset + std::uint64_t{window.tiles} * sizeof(vector_tile_list)};
        const auto rounds = std::max(vector_steps(totals.steps, vector_composite_steps), 1U);
        const auto each_batch = [&](const auto& drawn) {
            std::ranges::for_each(std::views::indices(vector_steps(totals.deep, batch)),
                [&](std::uint32_t part) { std::invoke(drawn, vector_deep_request{.first = part * batch, .round = rounds, .held = held}, std::min(batch, totals.deep - part * batch)); });
        };
        const auto written = [&] {
            const auto saved = [&](std::uint64_t bytes) { return scratch(buffer(std::uint64_t{batch} * vector_tile_pixels * bytes)).updated(); };
            auto continued = bound(read);
            continued.append_range(bound(std::array{deep, saved(vector_progress_bytes), saved(std::uint64_t{held} * vector_held_bytes)}, std::array{15U, 16U, 17U}));
            const bool preparing = results.empty();
            preparing
                ? continued.append_range(bound(std::array{layer->updated()}, std::array{19U}))
                : plan_.get().add(
                      over({.function = "vector_composite"}, window.record.drawn[0], window.record.drawn[1]), textures(bound(read), true), {.records = {stated, batches}, .constants = constants});
            each_batch([&](vector_deep_request asked, std::uint32_t count) {
                std::ranges::for_each(std::views::indices(rounds), [&](std::uint32_t round) {
                    asked.round = round;
                    plan_.get().add(over({.function = preparing ? "vector_layer" : "vector_composite_deep"}, vector_tile_pixels, count),
                        textures(continued, false),
                        {.records = {stated, batches, Record{asked}}, .constants = constants});
                });
            });
        };
        const auto blended = [&] {
            const scheduling_target target{.resource = std::to_underlying(results[active.front()]), .access = scheduling_access_updated};
            const scheduling_draw draw{
                .vertex = "vector_tile_vertex", .targets = &target, .target_count = 1U, .primitive = scheduling_primitive_triangle_strip, .comparison = scheduling_comparison_always
            };
            const auto drawn = [&](vector_deep_request asked, std::uint32_t count) {
                const auto prepared = asked.held != 0U ? layer : std::nullopt;
                const auto* const fragment = prepared ? "vector_layer_fragment" : asked.held != 0U ? "vector_deep_tile_fragment" : "vector_tile_fragment";
                asked.page = {static_cast<float>(request.width), static_cast<float>(request.height)};
                auto arguments = bound(read);
                arguments.append_range(bound(std::array{lists, deep}, std::array{7U, 15U}, scheduling_stage_vertex));
                arguments.append_range(bound(prepared, std::array{15U}));
                plan_.get().add({.function = fragment, .draw = &draw, .grid = {4U, count, 1U}},
                    std::move(arguments),
                    {.records = {
                         Record{record}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                         batches,
                         Record{asked}.read_by(scheduling_stage_vertex, scheduling_stage_main),
                     }});
            };
            drawn({}, window.tiles);
            each_batch(drawn);
        };
        viewing_.blended != 0U && !results.empty() ? blended() : written();
    }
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
        return every(within("query.view", requested.view, 0U, views.size() - 1UZ),
            within("query.point_count", requested.point_count, 1U, std::uint32_t{vector_item_limit}),
            within_limits(viewing, requested.hit_count, requested.reach));
    };
    std::vector<Window> windows{};
    const auto gather = [&] { return each_row(views, [&](const vector_view& view, std::uint32_t row) { return windowed(block, view, row, request.wanted, windows); }); };
    return every(makeable(block.header(), viewing, request), within("view_count", views.size(), 1U, std::uint32_t{vector_item_limit}))
        .and_then([&] { return data::outcomes::each(query, answerable); })
        .and_then(gather)
        .and_then([&] -> std::expected<Plan, scheduling_refusal> {
            static_assert(sizeof(vector_totals) % vector_block_alignment == 0U);
            const auto found = borrowed(static_cast<const vector_totals*>(viewing.counts), viewing.counts_size == windows.size() * sizeof(vector_totals) ? windows.size() : 0UZ);
            const bool counted = !found.empty() && includes(request.held, vector_picture_role_lists) && std::ranges::all_of(found, fits);
            const auto bounded = each_row(found, [&](const vector_totals& totals, std::uint32_t row) {
                return within(
                    "views", std::max({totals.most, std::ranges::max(capacities(totals.found)), std::ranges::max(capacities(totals.room))}), 0U, vector_none - 1U, windows[row - 1U].view + 1U);
            });
            const auto sized = data::outcomes::each(query, [&](const vector_query& requested) {
                const auto count = std::ranges::equal_range(windows, requested.view, std::ranges::less{}, &Window::view).size();
                const auto rows = std::uint64_t{requested.point_count} * requested.hit_count;
                return within("query.point_count", count, 0U, std::numeric_limits<std::uint64_t>::max() / sizeof(vector_found) / rows);
            });
            const auto leaves = counted ? leaves_of(windows, found, views.size()) : std::vector<std::uint64_t>{};
            const auto measured = each_row(leaves, [](std::uint64_t held, std::uint32_t row) static {
                return within("views", held, 0U, std::uint32_t{field_tree_leaf_limit}, (row - 1U) / static_cast<std::uint32_t>(tree_kinds.size()) + 1U);
            });
            return every(bounded, sized, measured).transform([&] {
                std::ranges::for_each(std::views::zip(windows, found), [counted](auto&& pair) {
                    auto& [window, totals] = pair;
                    window.record.room = counted ? totals.room : resized(totals);
                });
                std::ranges::for_each(std::span{windows}.subspan(found.size()), [&](Window& window) { window.record.room = guessed(window, windows.size()); });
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

SCHEDULING_PLAN(vector_picture, vector_viewing, viewing)

vector_view vector_view_changed(vector_view view, const vector_change change) noexcept {
    view.viewport = viewport_of(view);
    const std::span origin{view.origin};
    const std::span extent{view.extent};
    const std::span place{view.place};
    const Box whole{.low = {0, 0}, .high = {static_cast<double>(extent[0]), static_cast<double>(extent[1])}};
    const auto bounds = Box::of(change.bounds);
    const bool everywhere = bounds.holds(Box::endless());
    const auto margin = double{change.margin} + double{change.viewport_margin} * double{std::max(view.viewport.x, view.viewport.y)} + double{view.spread};
    const auto fits = [&](std::size_t axis) { return std::max(origin[axis], place[axis]) <= std::numeric_limits<std::uint32_t>::max() - extent[axis]; };
    const auto shown =
        bounds.empty() ? Box{}
        : everywhere || !fits(0U) || !fits(1U)
            ? whole
            : Projective::of(view.transform).from(simd_double2{static_cast<double>(origin[0]), static_cast<double>(origin[1])}).around(bounds).grown(std::ceil(margin) + 1.0).shared(whole);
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
