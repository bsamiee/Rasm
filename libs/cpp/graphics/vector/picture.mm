#include "picture.h"

#include <objc/runtime.h>
#include <simd/simd.h>

#include <atomic>
#include <cmath>
#include <concepts>
#include <functional>
#include <memory>
#include <utility>

#include "contours.h"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "drawings.h"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/kernel.h"
#include "graphics/vector/interface_digest.h"
#include "paints.h"
#include "paths.h"
#include "tiles.h"
#include "windows.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using graphics::scheduling::Access;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Framework;
using graphics::scheduling::Pass;
using graphics::scheduling::Pipeline;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Storing;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto lanes = 32UZ;
constexpr auto tile_side = 16U;
constexpr auto tile_pixels = std::size_t{tile_side} * tile_side;

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Encoder>
concept Metal4_encoder = std::same_as<Encoder, id<MTL4RenderCommandEncoder>> || std::same_as<Encoder, id<MTL4ComputeCommandEncoder>>;

struct Picture_library {
    std::unique_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    id<MTLDepthStencilState> untested;
    scheduling_pace pace;
    std::array<std::map<std::array<std::uint32_t, sizeof(vector_attachments) / sizeof(std::uint32_t)>, id<MTLRenderPipelineState>>, 2> render_pipelines{};
    std::mutex render_pipeline_mutex{};

    auto device() const -> id<MTLDevice> { return machine->device(); }
};

}

struct vector_error {
    vector_status status;
    std::string message{};
};

struct vector_contours {
    std::vector<vector_curve> curves{};
    std::vector<vector_subpath> subpaths{};
    std::vector<uint32_t> levels{};
};

struct vector_library {
    std::shared_ptr<Picture_library> state;
};

struct vector_resources {
    std::shared_ptr<Picture_library> library;
    id<MTLResidencySet> prepared;
    id<MTLResidencySet> _Nullable scratch;
};

namespace {

enum class Buffer_slot : std::uint8_t { view, shapes, placements, tiles, segments, bins, references, paints, stops, mesh, hulls, areas, colors, request };

struct Outline_buffers {
    vector_view view;
    vector_storage storage;
    vector_totals totals;
    std::uint32_t deepest;
    bool segments_written{};
    id<MTLBuffer> placements;
    id<MTLBuffer> arcs;
    id<MTLBuffer> tiles;
    id<MTLBuffer> dense;
    id<MTLBuffer> segments;
};

struct Resolve_plan {
    std::string_view kernel;
    std::uint32_t passes;
    id<MTLBuffer> requests;
    id<MTLBuffer> origin;

    auto request(std::uint32_t pass) const -> Range { return {.buffer = requests, .offset = pass * sizeof(vector_resolve_request)}; }
};

enum class Preparation : std::uint8_t { pending, ordered, completed, failed };

struct Prepared_picture {
    vector_viewport viewport;
    Outline_buffers outlines;
    std::array<id<MTLBuffer>, std::to_underlying(Buffer_slot::colors)> bound;
    Resolve_plan resolve;
    std::vector<id<MTLTexture>> images;
    id<MTLResidencySet> resident;
    __weak id<MTLCommandBuffer> _Nullable producer;
    std::shared_ptr<std::atomic<MTLCommandBufferStatus>> status;
    bool palette_current{true};

    auto readiness(id<MTLCommandBuffer> _Nullable consumer) const -> Preparation {
        const auto command = producer;
        const auto state = command != nil ? command.status : status->load(std::memory_order_acquire);
        const auto ordered = [&] {
            const bool follows = state == MTLCommandBufferStatusScheduled || (state == MTLCommandBufferStatusCommitted && consumer.status == MTLCommandBufferStatusNotEnqueued);
            return command != nil && consumer != nil && (command == consumer || (follows && command.commandQueue == consumer.commandQueue));
        };
        return state == MTLCommandBufferStatusError ? Preparation::failed : state == MTLCommandBufferStatusCompleted ? Preparation::completed : ordered() ? Preparation::ordered : Preparation::pending;
    }
};

}

struct vector_picture {
    std::shared_ptr<Picture_library> library;
    std::vector<vector_shape> shapes{};
    std::vector<vector_stroke> strokes{};
    std::vector<vector_paint> paints{};
    std::vector<id<MTLTexture>> images{};
    std::uint32_t curve_count{};
    std::uint32_t contour_count{};
    id<MTLBuffer> curves{};
    id<MTLBuffer> contours{};
    id<MTLBuffer> spans{};
    id<MTLBuffer> stroke_records{};
    id<MTLBuffer> dashes{};
    id<MTLBuffer> widths{};
    id<MTLBuffer> stops{};
    id<MTLBuffer> mesh{};
    std::size_t dash_count{};
    std::size_t stop_count{};
    std::size_t mesh_count{};
    std::uint32_t pieces{};
    std::uint32_t arcs{};
    std::optional<Prepared_picture> prepared{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Item>
auto contents(id<MTLBuffer> held, std::size_t length) -> std::span<const Item> {
    return viewed(static_cast<const Item*>(held.contents), length);
}

template <typename Record>
auto alike(const Record& first, const Record& second) -> bool {
    return std::ranges::equal(std::as_bytes(std::span{&first, 1UZ}), std::as_bytes(std::span{&second, 1UZ}));
}

auto spans(std::size_t first, std::size_t count, std::size_t size) -> bool { return first <= size && count <= size - first; }

auto answered(std::optional<const vector_error* _Nullable&> error, std::expected<void, Failure> outcome) noexcept -> vector_status {
    constexpr std::array statuses{
        vector_status_done, vector_status_failed, vector_status_invalid, vector_status_missing, vector_status_unsupported, vector_status_out_of_memory, vector_status_stalled
    };
    return graphics::scheduling::answered(error, std::move(outcome), statuses);
}

auto rows(std::size_t count, std::size_t height = 1UZ) -> MTLSize { return MTLSizeMake(count * lanes, height, 1U); }

auto bindings(std::span<const id<MTLBuffer>> buffers, std::vector<Argument> held = {}) -> std::vector<Argument> {
    held.append_range(std::views::indices(buffers.size()) | std::views::filter([=](std::size_t slot) { return buffers[slot] != nil; }) | std::views::transform([=](std::size_t slot) {
        return Argument{.slot = slot, .value = Range{.buffer = buffers[slot]}};
    }));
    return held;
}

// --- [DRAWING]

auto hull(std::span<const vector_curve> curves) -> simd_float4 {
    constexpr simd_float4 none{INFINITY, INFINITY, -INFINITY, -INFINITY};
    return std::ranges::fold_left(curves, none, [](simd_float4 box, const vector_curve& curve) static {
        const simd_float4 first = simd_make_float4(curve.start, curve.start_control);
        const simd_float4 last = simd_make_float4(curve.end_control, curve.end);
        const simd_float4 low = simd_min(first, last);
        const simd_float4 high = simd_max(first, last);
        return simd_make_float4(simd_min(box.xy, simd_min(low.xy, low.zw)), simd_max(box.zw, simd_max(high.xy, high.zw)));
    });
}

auto united(simd_float4 first, simd_float4 second) -> simd_float4 { return simd_make_float4(simd_min(first.xy, second.xy), simd_max(first.zw, second.zw)); }

auto painted(vector_picture& picture, const vector_palette& palette) -> std::expected<void, Failure> {
    const auto inks = viewed(palette.inks, palette.ink_count);
    const auto paints = viewed(palette.paints, palette.paint_count);
    const auto stops = viewed(palette.stops, palette.stop_count);
    const auto mesh = viewed(palette.mesh_points, palette.mesh_point_count);
    const auto images = viewed(palette.images, palette.paint_count);
    const auto image = [&](std::size_t index) { return images.empty() || paints[index].kind != vector_paint_kind_image ? nil : (__bridge id<MTLTexture>)images[index]; };
    const auto stated = [&](std::size_t index) {
        const vector_paint& paint = paints[index];
        switch (paint.kind) {
        case vector_paint_kind_solid:
            return true;
        case vector_paint_kind_image: {
            const auto texture = image(index);
            return texture.device == picture.library->device() && (texture.usage == MTLTextureUsageUnknown || (texture.usage & MTLTextureUsageShaderRead) != 0U);
        }
        case vector_paint_kind_mesh:
            return spans(paint.first, paint.count, mesh.size()) && vector_mesh_drawable(paint.count, paint.columns);
        case vector_paint_kind_linear:
        case vector_paint_kind_radial:
        case vector_paint_kind_conic:
            return spans(paint.first, paint.count, stops.size()) && std::ranges::is_sorted(stops.subspan(paint.first, paint.count), std::ranges::less{}, &vector_stop::position);
        }
        return false;
    };
    const bool inked = inks.size() == picture.shapes.size() && std::ranges::all_of(inks, [&](const vector_ink& ink) { return ink.paint == vector_none || ink.paint < paints.size(); });
    const bool whole = std::max({paints.size(), stops.size(), mesh.size()}) <= vector_none && std::ranges::all_of(std::views::indices(paints.size()), stated);
    const auto store = [&] -> std::expected<void, Failure> {
        std::vector<vector_paint> records(paints.begin(), paints.end());
        const auto counts = std::ranges::fold_left(std::views::indices(paints.size()), simd_uint2{}, [&](simd_uint2 before, std::size_t index) {
            auto& paint = records[index];
            const bool ramp = vector_paint_has_ramp(paint.kind);
            const bool patches = paint.kind == vector_paint_kind_mesh;
            paint.image = std::bit_cast<metal_table_texture>(image(index).gpuResourceID);
            paint.source = paint.first;
            paint.first = patches ? before.y : before.x;
            return simd_uint2{vector_accumulated(before.x, ramp ? paint.count : 0U), vector_accumulated(before.y, patches ? paint.count : 0U)};
        });
        auto textures = std::views::indices(paints.size()) | std::views::transform([&](std::size_t index) { return filled(image(index)); }) | std::views::join | std::ranges::to<std::vector>();
        Storing storing{.device = picture.library->device()};
        const auto stop_buffer = storing.copy(stops);
        const auto mesh_buffer = storing.copy(mesh);
        return simd_reduce_max(counts) == vector_none ? failure(Cause::unsupported, "mixed colors exceed the addressable palette") : storing.outcome.transform([&] {
            picture.stops = stop_buffer;
            picture.mesh = mesh_buffer;
            picture.stop_count = counts.x;
            picture.mesh_count = counts.y;
            picture.images = std::move(textures);
            picture.paints = std::move(records);
            std::ranges::for_each(std::views::zip(picture.shapes, inks), [](auto pair) static {
                auto& [shape, ink] = pair;
                shape.paint = ink.paint;
                shape.fill_rule = ink.fill_rule;
                shape.blend_mode = ink.blend_mode;
            });
            std::ranges::for_each(picture.prepared, [](Prepared_picture& prepared) static { prepared.palette_current = false; });
        });
    };
    return !inked  ? failure(Cause::invalid, std::format("{} layers take {} inks, and each names one of {} paints or none", picture.shapes.size(), inks.size(), paints.size()))
           : whole ? store()
                   : failure(Cause::invalid, "a paint names stops or mesh points the palette lacks, or an image shaders cannot read");
}

auto assembled(const std::shared_ptr<Picture_library>& library, const vector_drawing& drawing) -> std::expected<std::unique_ptr<vector_picture>, Failure> {
    const auto curves = viewed(drawing.curves, drawing.curve_count);
    const auto subpaths = viewed(drawing.subpaths, drawing.subpath_count);
    const auto strokes = viewed(drawing.strokes, drawing.stroke_count);
    const auto layers = viewed(drawing.layers, drawing.layer_count);
    std::vector<vector_contour> contours{};
    std::uint32_t taken{};
    std::ranges::for_each(subpaths, [&](const vector_subpath& subpath) {
        contours.push_back({.first_curve = taken, .curve_count = subpath.curve_count, .closed = subpath.closed});
        taken = vector_accumulated(taken, subpath.curve_count);
    });
    const auto earlier = [&](std::uint32_t named, std::size_t limit) { return named == vector_none || named < limit; };
    const bool stroked = std::ranges::all_of(
        strokes, [&](const vector_stroke& stroke) { return spans(stroke.first_dash, stroke.dash_count, drawing.dash_count) && spans(stroke.first_width, stroke.width_count, drawing.width_count); });
    const bool layered = std::ranges::all_of(std::views::indices(layers.size()), [&](std::size_t index) {
        const vector_layer& layer = layers[index];
        return spans(layer.first_subpath, layer.subpath_count, subpaths.size()) && earlier(layer.stroke, strokes.size()) && earlier(layer.mask, index) && earlier(layer.over, layers.size())
               && layer.over != index;
    });
    const bool held = curves.size() <= vector_curve_limit && layers.size() <= vector_shape_limit && std::max({subpaths.size(), strokes.size(), drawing.dash_count, drawing.width_count}) <= vector_none;
    const auto build = [&] -> std::expected<std::unique_ptr<vector_picture>, Failure> {
        const auto hulls =
            contours | std::views::transform([&](const vector_contour& contour) { return hull(curves.subspan(contour.first_curve, contour.curve_count)); }) | std::ranges::to<std::vector>();
        std::vector<bool> referenced_layers(layers.size());
        std::ranges::for_each(layers, [&](const vector_layer& layer) {
            std::ranges::for_each(std::array{layer.mask, layer.over} | std::views::filter([](std::uint32_t named) static { return named != vector_none; }),
                [&](std::uint32_t named) { referenced_layers[named] = true; });
        });
        auto picture = std::make_unique<vector_picture>(library);
        picture->shapes = std::views::zip(layers, referenced_layers) | std::views::transform([&](const auto& pair) {
            const auto& [layer, drawn_by_another] = pair;
            const auto own = std::span{contours}.subspan(layer.first_subpath, layer.subpath_count);
            const auto count = std::ranges::fold_left(own | std::views::transform(&vector_contour::curve_count), 0U, std::plus{});
            const auto box = std::ranges::fold_left(std::span{hulls}.subspan(layer.first_subpath, layer.subpath_count), hull({}), united);
            return vector_shape{
                .transform = layer.transform,
                .bounds = count > 0U ? box : simd_float4{},
                .first_curve = count > 0U ? own.front().first_curve : 0U,
                .curve_count = count,
                .stroke = layer.stroke,
                .paint = vector_none,
                .mask = layer.mask,
                .over = layer.over,
                .fill_rule = vector_fill_rule_non_zero,
                .blend_mode = blending_mode_code_normal,
                .drawn = drawn_by_another ? 0U : 1U,
            };
        }) | std::ranges::to<std::vector>();
        picture->strokes.assign_range(strokes);
        picture->curve_count = taken;
        picture->contour_count = static_cast<std::uint32_t>(contours.size());
        std::vector<vector_span> measured(curves.size());
        vector_paths_measure(curves.data(), picture->curve_count, contours.data(), picture->contour_count, 0U, matrix_identity_float3x3, measured.data());
        Storing storing{.device = library->device()};
        picture->curves = storing.copy(curves);
        picture->contours = storing.copy(contours);
        picture->spans = storing.copy(measured);
        picture->stroke_records = storing.copy(strokes);
        picture->dashes = storing.copy(viewed(drawing.dashes, drawing.dash_count));
        picture->dash_count = drawing.dash_count;
        picture->widths = storing.copy(viewed(drawing.widths, drawing.width_count));
        return storing.outcome.and_then([&] { return painted(*picture, drawing.palette); }).transform([&] { return std::move(picture); });
    };
    return !held                    ? failure(Cause::invalid, std::format("a picture holds {} layers and {} curves", +vector_shape_limit, +vector_curve_limit))
           : taken != curves.size() ? failure(Cause::invalid, std::format("the subpaths take {} of {} curves", taken, curves.size()))
           : !(stroked && layered)  ? failure(Cause::invalid, "a layer names subpaths, strokes, dashes or widths the drawing lacks, or a mask that is no earlier layer")
                                    : build();
}

// --- [PREPARATION]

auto prepare_outlines(vector_picture& picture, const vector_viewport& viewport) -> std::expected<Outline_buffers, Failure> {
    auto& library = *picture.library;
    const vector_view view{
        .transform = viewport.transform,
        .background = viewport.background,
        .width = viewport.width,
        .height = viewport.height,
        .tile_size = tile_side,
        .shape_count = static_cast<std::uint32_t>(picture.shapes.size()),
        .segment_capacity = 0U,
        .tolerance = viewport.tolerance,
        .dither = viewport.dither,
        .encoding = viewport.encoding,
    };
    constexpr auto arcs_a_curve = 4U;
    std::vector<vector_placement> placements(picture.shapes.size());
    const auto dashes = contents<float>(picture.dashes, picture.dash_count);
    const auto storage = std::ranges::fold_left(std::views::indices(view.shape_count), vector_storage{}, [&](const vector_storage& before, std::uint32_t index) {
        return vector_arranged(view, picture.shapes.data(), picture.strokes.data(), placements.data(), before, index);
    });
    const bool drawable = vector_drawable(view, storage);
    std::vector<vector_span> placed_spans(drawable ? storage.spans : 0U);
    const auto measured = [&] {
        return vector_placed_measure(view,
            picture.shapes.data(),
            picture.strokes.data(),
            dashes.data(),
            placements.data(),
            contents<vector_curve>(picture.curves, picture.curve_count).data(),
            picture.curve_count,
            contents<vector_contour>(picture.contours, picture.contour_count).data(),
            picture.contour_count,
            contents<vector_span>(picture.spans, picture.curve_count).data(),
            placed_spans.data());
    };
    const auto count = [&](this auto&& self, std::uint32_t listed, std::uint32_t capacity) -> std::expected<Outline_buffers, Failure> {
        Storing storing{.device = library.device()};
        const auto shapes = storing.copy(picture.shapes);
        const auto placed = storing.copy(placements);
        const auto placed_lengths = storing.copy(placed_spans);
        const auto pieces = storing.room<vector_piece>(listed);
        const auto arcs = storing.room<vector_arc>(capacity);
        const auto tiles = storing.room<vector_tile>(storage.tiles + 1UZ);
        const auto dense = storing.room<vector_tile_reference>(storage.tiles + 1UZ);
        const auto totals = storing.room<vector_totals>(1U, MTLResourceStorageModeShared);
        const auto nothing = storing.room<vector_segment>(0U);
        const id<MTLBuffer> none = nil;
        const std::array listing{none, shapes, placed, totals, pieces, picture.curves, picture.contours, picture.spans, picture.stroke_records, picture.dashes, none, placed_lengths};
        const std::array tracing{none, shapes, placed, totals, arcs, picture.curves, picture.contours, picture.spans, picture.stroke_records, pieces, picture.widths, placed_lengths};
        const std::array counting{none, none, placed, tiles, nothing, arcs, totals};
        const std::array ranking{none, none, placed, tiles, totals, dense};
        const Argument viewed_whole{.slot = std::to_underlying(Buffer_slot::view), .value = bytes(view)};
        const auto run = [&] {
            Schedule schedule{*library.machine, library.queue, library.pace};
            const std::array passes{
                Pass{
                    .kernel = {.name = "vector_pieces"}, .grid = MTLSizeMake(storage.curves, 1U, 1U), .arguments = bindings(listing, {viewed_whole, {.slot = listing.size(), .value = bytes(listed)}})
                },
                Pass{.kernel = {.name = "vector_arcs"}, .grid = MTLSizeMake(listed, 1U, 1U), .arguments = bindings(tracing, {viewed_whole, {.slot = tracing.size(), .value = bytes(capacity)}})},
                Pass{.kernel = {.name = "vector_segments"}, .grid = MTLSizeMake(capacity, 1U, 1U), .arguments = bindings(counting, {viewed_whole})},
                Pass{.kernel = {.name = "vector_tiles"}, .grid = rows(placements.size()), .arguments = bindings(ranking, {{.slot = ranking.size(), .value = bytes(storage.tiles + 1U)}})},
            };
            return schedule.finish([&] { return schedule.fill({.buffer = tiles}).and_then([&] { return schedule.fill({.buffer = totals}); }).and_then([&] { return schedule.run(passes); }); });
        };
        return storing.outcome.and_then(run).and_then([&] -> std::expected<Outline_buffers, Failure> {
            const auto found = contents<vector_totals>(totals, 1U).front();
            const auto store = [&] -> std::expected<Outline_buffers, Failure> {
                const auto used = std::max(found.segments, 1U);
                const auto grid = vector_tile_grid(view);
                std::vector<std::uint32_t> changes((grid.x + 1UZ) * (grid.y + 1UZ));
                const auto segments = storing.room<vector_segment>(used);
                auto sized = view;
                sized.segment_capacity = used;
                return storing.outcome.transform([&] {
                    picture.pieces = std::max(picture.pieces, found.pieces);
                    picture.arcs = std::max(picture.arcs, found.arcs);
                    return Outline_buffers{
                        .view = sized,
                        .storage = storage,
                        .totals = found,
                        .deepest = vector_deepest_tile(view, picture.shapes.data(), placements.data(), changes.data()),
                        .placements = placed,
                        .arcs = arcs,
                        .tiles = tiles,
                        .dense = dense,
                        .segments = segments
                    };
                });
            };
            return found.most == vector_none                        ? failure(Cause::unsupported, "outline pieces, arcs or tile segments exceed the addressable range")
                   : found.pieces > listed || found.arcs > capacity ? self(std::max(found.pieces, listed), std::max(found.arcs, arcs_a_curve * std::min(found.pieces, vector_none / arcs_a_curve)))
                                                                    : store();
        });
    };
    constexpr auto pieces_expected = 1U << 16U;
    const auto drawn = [&] {
        const auto listed = std::max({picture.pieces, storage.curves, std::min(measured(), pieces_expected), 1U});
        return count(listed, std::max(picture.arcs, arcs_a_curve * listed));
    };
    return drawable ? drawn()
                    : failure(Cause::invalid,
                          std::format("a view holds {} pixels a side, {} curves in its layers and {} dashes in a pattern", vector_grid_limit * tile_side, +vector_curve_limit, +vector_dash_limit));
}

auto plan_resolve(Storing& storing, const vector_picture& picture, const Outline_buffers& outlines) -> Resolve_plan {
    constexpr std::array kernels{
        std::pair{vector_resolve_kind_plain, "vector_resolve_plain"}, std::pair{vector_resolve_kind_masked, "vector_resolve_masked"}, std::pair{vector_resolve_kind_nested, "vector_resolve_nested"}
    };
    const bool meshed = std::ranges::any_of(
        picture.paints, [](const vector_paint& paint) static { return paint.kind == vector_paint_kind_mesh && paint.count > 0U && vector_mesh_rounds(paint.count, paint.columns) == 0U; });
    const auto kind = vector_resolve_kind_of(outlines.storage, meshed);
    const auto passes = vector_resolve_passes(kind, outlines.deepest);
    return {
        .kernel = std::ranges::find(kernels, kind, &std::pair<vector_resolve_kind, const char*>::first)->second,
        .passes = passes,
        .requests = storing.copy(std::views::indices(passes) | std::views::transform([=](std::uint32_t pass) { return vector_resolve_at(kind, passes, pass); }) | std::ranges::to<std::vector>()),
        .origin = storing.copy(std::array<std::uint32_t, 3>{}),
    };
}

auto make_residency_set(id<MTLDevice> device, std::vector<id<MTLAllocation>> owned) -> std::expected<id<MTLResidencySet>, Failure> {
    NSError* error = nil;
    const auto made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    return required<id<MTLResidencySet>>(made, error, "no residency set", Cause::out_of_memory).transform([&](id<MTLResidencySet> set) {
        static constexpr char owner{};
        [set addAllocations:owned.data() count:owned.size()];
        [set commit];
        objc_setAssociatedObject(set, &owner, [NSArray arrayWithObjects:owned.data() count:owned.size()], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return set;
    });
}

auto open_on(id<MTLCommandBuffer> _Nullable commands, id<MTLDevice> device) -> bool { return commands != nil && commands.device == device && commands.status <= MTLCommandBufferStatusEnqueued; }

auto prepare_rasterization(vector_picture& picture, const vector_viewport& viewport, Outline_buffers outlines, id<MTLCommandBuffer> _Nullable commands) -> std::expected<void, Failure> {
    auto& library = *picture.library;
    auto& view = outlines.view;
    view.background = viewport.background;
    view.dither = viewport.dither;
    view.encoding = viewport.encoding;
    const auto grid = vector_tile_grid(view);
    Storing storing{.device = library.device()};
    const auto views = storing.copy(std::span{&view, 1UZ});
    const auto shapes = storing.copy(picture.shapes);
    const auto paints = storing.copy(picture.paints);
    const auto crossing = storing.room<vector_tile_row>(grid.y);
    const auto row_shapes = storing.room<std::uint32_t>(outlines.storage.row_shapes);
    const auto bins = storing.room<vector_tile_bin>(static_cast<std::size_t>(grid.x) * grid.y);
    const auto references = storing.room<vector_tile_reference>(outlines.storage.references);
    const auto stops = storing.room<vector_ramp_stop>(picture.stop_count);
    const auto mesh = storing.room<vector_mesh_point>(picture.mesh_count);
    const auto hulls = storing.room<packed_float4>(vector_hulls_a_point * picture.mesh_count);
    const bool layered = outlines.storage.mask_depth > vector_mask_window || std::ranges::any_of(picture.paints, [](const vector_paint& paint) static {
        return paint.kind == vector_paint_kind_mesh && vector_mesh_rounds(paint.count, paint.columns) > 0U;
    });
    auto placements = std::vector<vector_placement>{std::from_range, contents<vector_placement>(outlines.placements, layered ? picture.shapes.size() : 0UZ)};
    const auto planes = layered ? vector_layer_planes(view, picture.shapes.data(), picture.paints.data(), placements.data(), outlines.totals.coverage) : outlines.totals.coverage;
    const auto placed = planes == outlines.totals.coverage ? outlines.placements : storing.copy(placements);
    const auto areas = storing.room<std::uint32_t>(tile_pixels * planes);
    const auto cursors = std::ranges::fold_left(placements, 0UZ, [&](std::size_t most, const vector_placement& placement) { return std::max(most, vector_mask_scratch(view, placement)); });
    const auto checkpoints = storing.room<std::byte>(std::max(cursors, tile_pixels * vector_sample_rows * vector_sample_columns * outlines.totals.checkpoints * sizeof(std::int32_t)));
    const auto resolve = plan_resolve(storing, picture, outlines);
    const auto traced_totals = storing.copy(std::span{&outlines.totals, 1UZ});
    const id<MTLBuffer> none = nil;
    const std::array<id<MTLBuffer>, std::to_underlying(Buffer_slot::colors)> bound{views, shapes, placed, outlines.tiles, outlines.segments, bins, references, paints, stops, mesh, hulls, areas};
    const std::array storing_segments{views, none, outlines.placements, outlines.tiles, outlines.segments, outlines.arcs, traced_totals};
    const std::array covering{views, shapes, outlines.placements, outlines.tiles, outlines.segments, outlines.dense, areas, checkpoints};
    const std::array sorting{views, shapes, outlines.placements, outlines.tiles, none, bins, references, paints, crossing, row_shapes};
    const std::array mixing{views, none, none, none, none, none, none, paints, picture.stops, picture.mesh, hulls, stops, mesh};
    const auto run = [&] {
        std::vector<Pass> passes{
            Pass{.kernel = {.name = "vector_segments"}, .grid = MTLSizeMake(outlines.segments_written ? 0U : outlines.totals.arcs, 1U, 1U), .arguments = bindings(storing_segments)},
            Pass{.kernel = {.name = "vector_paint_colors"}, .grid = MTLSizeMake(picture.stop_count + picture.mesh_count > 0U ? picture.paints.size() : 0U, 1U, 1U), .arguments = bindings(mixing)},
            Pass{.kernel = {.name = "vector_tile_rows"}, .grid = rows(grid.y), .arguments = bindings(sorting)},
            Pass{.kernel = {.name = "vector_tile_bins"}, .grid = rows((grid.x + lanes - 1U) / lanes, grid.y), .arguments = bindings(sorting)},
        };
        passes.append_range(std::views::indices(picture.paints.size()) | std::views::transform([&](std::size_t index) {
            return std::views::indices(vector_ramp_continuations(picture.paints[index])) | std::views::transform([&, index](std::uint32_t part) {
                return Pass{.kernel = {.name = "vector_paint_colors"}, .grid = MTLSizeMake(1U, 1U, 1U), .origin = MTLSizeMake(index, part + 1U, 0U), .arguments = bindings(mixing)};
            });
        }) | std::views::join);
        const auto rounds = vector_dense_rounds(outlines.totals);
        passes.append_range(std::views::indices(rounds) | std::views::transform([&](std::uint32_t round) {
            const auto request = vector_dense_at(outlines.totals, outlines.storage.tiles + 1U, round);
            const auto work = vector_dense_grid(view, outlines.totals, request);
            return Pass{.kernel = {.name = "vector_dense_areas"}, .grid = MTLSizeMake(work.x, work.y, work.z), .arguments = bindings(covering, {{.slot = covering.size(), .value = bytes(request)}})};
        }));
        const auto layers = [&](bool shading) {
            const std::array inputs{views, shapes, placed, outlines.tiles, shading ? none : outlines.segments, shading ? none : checkpoints, none, paints, shading ? none : stops, mesh, hulls, areas};
            const auto images = std::span{picture.images}.first(shading ? 0UZ : picture.images.size());
            passes.append_range(std::views::indices(layered ? view.shape_count : 0U) | std::views::transform([&](std::uint32_t shape) {
                return std::views::indices(vector_layer_passes(view, placements[shape], shading)) | std::views::transform([&, shape](std::uint32_t pass) {
                    const auto request = vector_layer_at(view, placements[shape], shading, shape, pass);
                    return Pass{
                        .kernel = {.name = shading ? "vector_mesh_colors" : "vector_layer_masks"},
                        .grid = MTLSizeMake(request.extent.x, request.extent.y, 1U),
                        .arguments = bindings(inputs, {{.slot = 6U, .value = bytes(request)}}),
                        .reached = {std::from_range, images}
                    };
                });
            }) | std::views::join);
        };
        layers(true);
        layers(false);
        const auto needed = passes | std::views::filter([](const Pass& pass) static { return pass.grid.width > 0U && pass.grid.height > 0U; }) | std::ranges::to<std::vector>();
        const bool lent = commands != nil && graphics::scheduling::load(library.machine->pipelines(), needed, library.pace) <= 1.0;
        const auto status = std::make_shared<std::atomic<MTLCommandBufferStatus>>(lent ? MTLCommandBufferStatusNotEnqueued : MTLCommandBufferStatusCompleted);
        const auto here = [&] {
            Schedule schedule{*library.machine, library.queue, library.pace};
            return schedule.finish(schedule.run(needed));
        };
        const auto there = [&, status] {
            [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
                status->store(done.status, std::memory_order_release);
            }];
            return graphics::scheduling::with_encoder([commands computeCommandEncoder], "the command buffer opened no encoder", [&](id<MTLComputeCommandEncoder> encoder) {
                return graphics::scheduling::encoded(library.machine->pipelines(), needed, encoder);
            });
        };
        std::vector<id<MTLAllocation>> owned{resolve.requests, resolve.origin};
        owned.append_range(bound);
        owned.append_range(picture.images);
        return make_residency_set(library.device(), std::move(owned)).and_then([&](id<MTLResidencySet> set) {
            return (lent ? there() : here()).transform([&] {
                outlines.segments_written = true;
                picture.prepared.emplace(Prepared_picture{
                    .viewport = viewport,
                    .outlines = outlines,
                    .bound = bound,
                    .resolve = resolve,
                    .images = picture.images,
                    .resident = set,
                    .producer = lent ? commands : nil,
                    .status = status,
                });
            });
        });
    };
    return storing.outcome.and_then(run);
}

auto prepare_picture(vector_picture& picture, const vector_viewport& viewport, id<MTLCommandBuffer> _Nullable commands) -> std::expected<void, Failure> {
    const id<MTLCommandBuffer> _Nullable own = commands.retainedReferences ? commands : nil;
    const auto& held = picture.prepared;
    const auto readiness = held ? held->readiness(own) : Preparation::pending;
    const bool reachable = readiness == Preparation::completed || readiness == Preparation::ordered;
    const bool traced_before = reachable && alike(held->viewport.transform, viewport.transform) && held->viewport.width == viewport.width && held->viewport.height == viewport.height
                               && alike(held->viewport.tolerance, viewport.tolerance);
    const bool ready = traced_before && held->palette_current && alike(held->viewport, viewport);
    const auto build = [&] {
        return (traced_before && readiness == Preparation::completed ? std::expected<Outline_buffers, Failure>{held->outlines} : prepare_outlines(picture, viewport))
            .and_then([&](const Outline_buffers& outlines) { return prepare_rasterization(picture, viewport, outlines, own); });
    };
    return viewport.width == 0U || viewport.height == 0U                      ? failure(Cause::invalid, "a view has at least one pixel")
           : commands != nil && !open_on(commands, picture.library->device()) ? failure(Cause::invalid, "preparation requires an open command buffer on the picture device")
           : ready                                                            ? std::expected<void, Failure>{}
                                                                              : build();
}

auto prepared_picture(vector_picture& picture, id<MTLCommandBuffer> _Nullable consumer = nil) -> std::expected<const Prepared_picture*, Failure> {
    const auto ready = [&](const Prepared_picture& prepared) -> std::expected<const Prepared_picture*, Failure> {
        switch (prepared.readiness(consumer)) {
        case Preparation::ordered:
        case Preparation::completed:
            return &prepared;
        case Preparation::pending:
            return failure(Cause::invalid, "the view preparation has not completed on this command path");
        case Preparation::failed:
            return failure(Cause::failed, "the GPU could not prepare the view");
        }
        std::unreachable();
    };
    return picture.prepared && picture.prepared->palette_current ? ready(*picture.prepared) : failure(Cause::invalid, "the picture was not prepared since it was made or painted");
}

// --- [RESOLUTION]

template <typename Encoder>
auto render_pipeline(Picture_library& library, const vector_attachments& attachments) -> std::expected<id<MTLRenderPipelineState>, Failure> {
    const std::string vertex{"vector_quad_vertex"};
    const std::string fragment{"vector_resolve_fragment"};
    const auto text = [](const std::string& name) static {
        NSString* const held = @(name.c_str());
        return held;
    };
    const auto key = std::bit_cast<std::array<std::uint32_t, sizeof(vector_attachments) / sizeof(std::uint32_t)>>(attachments);
    auto& cache = library.render_pipelines[Metal4_encoder<Encoder> ? 1U : 0U];
    const auto& pipelines = library.machine->pipelines();
    const auto colored = [&](auto* descriptor) {
        std::ranges::for_each(std::views::indices(NSUInteger{vector_color_limit}), [&](NSUInteger index) {
            descriptor.colorAttachments[index].pixelFormat = static_cast<MTLPixelFormat>(std::span{attachments.color_formats}[index]);
            descriptor.colorAttachments[index].writeMask = index == 0U ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        });
        descriptor.rasterSampleCount = attachments.sample_count;
        descriptor.label = @"vector_picture";
    };
    const auto third = [&](NSError* __autoreleasing* error) {
        MTLRenderPipelineDescriptor* const descriptor = [MTLRenderPipelineDescriptor new];
        colored(descriptor);
        descriptor.vertexFunction = [pipelines.library(vertex) newFunctionWithName:text(vertex)];
        descriptor.fragmentFunction = [pipelines.library(fragment) newFunctionWithName:text(fragment)];
        descriptor.depthAttachmentPixelFormat = static_cast<MTLPixelFormat>(attachments.depth_format);
        descriptor.stencilAttachmentPixelFormat = static_cast<MTLPixelFormat>(attachments.stencil_format);
        return [library.device() newRenderPipelineStateWithDescriptor:descriptor error:error];
    };
    const auto compiled = [&](NSError* __autoreleasing* error) {
        const auto named = [&](const std::string& name) {
            MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
            function.library = pipelines.library(name);
            function.name = text(name);
            return function;
        };
        MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
        colored(descriptor);
        descriptor.vertexFunctionDescriptor = named(vertex);
        descriptor.fragmentFunctionDescriptor = named(fragment);
        return [pipelines.compiler() newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
    };
    const std::unique_lock held{library.render_pipeline_mutex};
    const auto found = cache.find(key);
    const auto make = [&] {
        NSError* error = nil;
        const auto made = pipelines.library(vertex) == nil ? nil : Metal4_encoder<Encoder> ? compiled(&error) : third(&error);
        return required<id<MTLRenderPipelineState>>(made, error, "no pipeline for these attachments").transform([&](id<MTLRenderPipelineState> state) {
            cache.emplace(key, state);
            return state;
        });
    };
    return found != cache.end() ? std::expected<id<MTLRenderPipelineState>, Failure>{found->second} : make();
}

auto make_argument_table(const Prepared_picture& prepared, id<MTLTexture> _Nullable target, id<MTLBuffer> _Nullable colors = nil) -> std::expected<id<MTL4ArgumentTable>, Failure> {
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = grid_origin_slot + 1U;
    slots.maxTextureBindCount = 1U;
    NSError* error = nil;
    const auto made = [prepared.resident.device newArgumentTableWithDescriptor:slots error:&error];
    return required<id<MTL4ArgumentTable>>(made, error, "no argument table", Cause::out_of_memory).transform([&](id<MTL4ArgumentTable> table) {
        std::ranges::for_each(std::views::indices(prepared.bound.size()), [&](std::size_t slot) { [table setAddress:prepared.bound[slot].gpuAddress atIndex:slot]; });
        [table setAddress:colors.gpuAddress atIndex:std::to_underlying(Buffer_slot::colors)];
        [table setAddress:prepared.resolve.origin.gpuAddress atIndex:grid_origin_slot];
        std::ranges::for_each(filled(target), [&](id<MTLTexture> held) { [table setTexture:held.gpuResourceID atIndex:0U]; });
        return table;
    });
}

auto draw_bound(const Prepared_picture& prepared, id<MTLRenderCommandEncoder> pass, const auto& draw) -> std::expected<void, Failure> {
    std::ranges::for_each(std::views::indices(prepared.bound.size()), [&](std::size_t slot) {
        [pass setVertexBuffer:prepared.bound[slot] offset:0U atIndex:slot];
        [pass setFragmentBuffer:prepared.bound[slot] offset:0U atIndex:slot];
    });
    std::ranges::for_each(prepared.images, [&](id<MTLTexture> image) { [pass useResource:image usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; });
    draw();
    return {};
}

auto draw_bound(const Prepared_picture& prepared, id<MTL4RenderCommandEncoder> pass, const auto& draw) -> std::expected<void, Failure> {
    constexpr MTLRenderStages stages = MTLRenderStageVertex | MTLRenderStageFragment;
    return make_argument_table(prepared, nil).transform([&](id<MTL4ArgumentTable> table) {
        [pass setArgumentTable:table atStages:stages];
        draw();
    });
}

auto encode_render_resolve(const vector_picture& picture, const Prepared_picture& prepared, id<MTLRenderPipelineState> state, auto pass) -> std::expected<void, Failure> {
    constexpr auto corners = 4UZ;
    const auto& view = prepared.outlines.view;
    return draw_bound(prepared, pass, [&] {
        [pass setRenderPipelineState:state];
        [pass setDepthStencilState:picture.library->untested];
        [pass setViewport:MTLViewport{.originX = 0.0, .originY = 0.0, .width = static_cast<double>(view.width), .height = static_cast<double>(view.height), .znear = 0.0, .zfar = 1.0}];
        [pass setCullMode:MTLCullModeNone];
        [pass setTriangleFillMode:MTLTriangleFillModeFill];
        view.shape_count > 0U ? [pass drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners instanceCount:view.shape_count] : void();
    });
}

auto allocate_intermediate_colors(const Prepared_picture& prepared) -> std::expected<id<MTLBuffer>, Failure> {
    const auto& view = prepared.outlines.view;
    const auto pixels = prepared.resolve.passes > 1U ? static_cast<std::size_t>(view.width) * view.height : 1UZ;
    return graphics::scheduling::buffer(prepared.resident.device, pixels * sizeof(simd_float4));
}

auto resolve_passes(const Prepared_picture& prepared, id<MTLTexture> target, id<MTLBuffer> scratch) -> std::vector<Pass> {
    const auto& resolve = prepared.resolve;
    const Argument colors{.slot = std::to_underlying(Buffer_slot::colors), .value = Range{.buffer = scratch}};
    return std::views::indices(resolve.passes) | std::views::transform([&](std::uint32_t index) {
        return Pass{
            .kernel = {.name = std::string{resolve.kernel}},
            .grid = MTLSizeMake(target.width, target.height, 1U),
            .textures = {target},
            .arguments = bindings(prepared.bound, {colors, {.slot = std::to_underlying(Buffer_slot::request), .value = resolve.request(index)}}),
            .reached = {std::from_range, prepared.images}
        };
    }) | std::ranges::to<std::vector>();
}

auto encode_compute_resolve(const vector_picture& picture, const Prepared_picture& prepared, id<MTLTexture> target, id<MTLComputeCommandEncoder> pass, id<MTLBuffer> scratch)
    -> std::expected<void, Failure> {
    return graphics::scheduling::encoded(picture.library->machine->pipelines(), resolve_passes(prepared, target, scratch), pass);
}

auto encode_compute_resolve(const vector_picture& picture, const Prepared_picture& prepared, id<MTLTexture> target, id<MTL4ComputeCommandEncoder> pass, id<MTLBuffer> scratch)
    -> std::expected<void, Failure> {
    auto& pipelines = picture.library->machine->pipelines();
    return pipelines.find({.name = std::string{prepared.resolve.kernel}}).and_then([&](const Pipeline& pipeline) {
        return make_argument_table(prepared, target, scratch).transform([&](id<MTL4ArgumentTable> table) {
            const auto state = pipeline.state();
            const auto width = std::min({state.threadExecutionWidth, state.maxTotalThreadsPerThreadgroup, target.width});
            const auto height = std::min(state.maxTotalThreadsPerThreadgroup / width, target.height);
            [pass setComputePipelineState:state];
            [pass setArgumentTable:table];
            std::ranges::for_each(std::views::indices(prepared.resolve.passes), [&](std::uint32_t index) {
                const auto request = prepared.resolve.request(index);
                [pass barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                [table setAddress:request.buffer.gpuAddress + request.offset atIndex:std::to_underlying(Buffer_slot::request)];
                [pass dispatchThreads:MTLSizeMake(target.width, target.height, 1U) threadsPerThreadgroup:MTLSizeMake(width, height, 1U)];
            });
        });
    });
}

auto draw_picture(vector_picture& picture, const Prepared_picture& prepared, id<MTLTexture> target) -> std::expected<void, Failure> {
    auto& library = *picture.library;
    const auto write = [&] {
        return allocate_intermediate_colors(prepared).and_then([&](id<MTLBuffer> scratch) {
            Schedule schedule{*library.machine, library.queue, library.pace};
            return schedule.finish([&] { return schedule.run(resolve_passes(prepared, target, scratch)); });
        });
    };
    const auto draw = [&](id<MTLRenderPipelineState> state) {
        const simd_float4 background = prepared.outlines.view.background;
        const auto clear = simd_double(simd_make_float4(background.xyz * background.w, background.w));
        MTL4RenderPassDescriptor* const descriptor = [MTL4RenderPassDescriptor new];
        descriptor.colorAttachments[0].texture = target;
        descriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
        descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
        descriptor.colorAttachments[0].clearColor = MTLClearColorMake(clear.x, clear.y, clear.z, clear.w);
        std::vector<Access> touched{{.resource = target, .written = true}};
        touched.append_range(prepared.bound | std::views::transform([](id<MTLBuffer> held) static { return Access{.resource = held, .written = false}; }));
        touched.append_range(prepared.images | std::views::transform([](id<MTLTexture> held) static { return Access{.resource = held, .written = false}; }));
        std::expected<void, Failure> drawn{};
        const auto encode = [&](id<MTL4CommandBuffer> commands) {
            drawn = graphics::scheduling::with_encoder([commands renderCommandEncoderWithDescriptor:descriptor], "the target opened no render pass", [&](id<MTL4RenderCommandEncoder> encoder) {
                [commands useResidencySet:prepared.resident];
                return encode_render_resolve(picture, prepared, state, encoder);
            });
        };
        Schedule schedule { *library.machine, library.queue, library.pace, @[ state, library.untested, prepared.resident ] };
        return schedule.finish([&] { return schedule.run(Framework{.touched = std::move(touched), .encode = encode}); }).and_then([&] { return drawn; });
    };
    const vector_attachments attachments{
        .color_formats = {static_cast<std::uint32_t>(target.pixelFormat)}, .depth_format = 0U, .stencil_format = 0U, .sample_count = static_cast<std::uint32_t>(target.sampleCount)
    };
    return (target.usage & MTLTextureUsageShaderWrite) != 0U ? write() : render_pipeline<id<MTL4RenderCommandEncoder>>(library, attachments).and_then(draw);
}

auto writable(const vector_picture& picture, id<MTLTexture> target, MTLTextureUsage usage = MTLTextureUsageShaderWrite) -> std::expected<void, Failure> {
    const auto overlaps = [&](id<MTLTexture> image) { return graphics::scheduling::aliases(target, image); };
    return target.device != picture.library->device()      ? failure(Cause::invalid, "the target and picture use different devices")
           : (target.usage & usage) == 0U                  ? failure(Cause::invalid, "the target does not support the requested writes")
           : std::ranges::any_of(picture.images, overlaps) ? failure(Cause::invalid, "the target overlaps a paint image")
                                                           : std::expected<void, Failure>{};
}

auto encode_external(vector_picture& picture, const vector_encoder& encoder, auto pass, const auto& prepare) -> std::expected<void, Failure> {
    const auto commands = (__bridge id<MTLCommandBuffer>)encoder.command_buffer;
    return prepared_picture(picture, commands).and_then([&](const Prepared_picture* prepared) {
        const auto record = [&](id<MTLBuffer> _Nullable scratch, const auto& encode) -> std::expected<void, Failure> {
            const auto retained = [&, scratch] {
                const auto source = prepared->resident;
                const auto library = picture.library;
                [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
                    static_cast<void>(source);
                    static_cast<void>(scratch);
                    static_cast<void>(library);
                }];
                return encode();
            };
            return !open_on(commands, picture.library->device()) || [pass device] != commands.device
                       ? failure(Cause::invalid, "a Metal 3 encoder requires its open command buffer on the picture device")
                   : commands.retainedReferences ? encode()
                                                 : retained();
        };
        return prepare(pass, *prepared, record);
    });
}

auto encode_external(vector_picture& picture, const vector_encoder& encoder, Metal4_encoder auto pass, const auto& prepare) -> std::expected<void, Failure> {
    return prepared_picture(picture).and_then([&](const Prepared_picture* prepared) {
        const auto record = [&](id<MTLBuffer> _Nullable scratch, const auto& encode) -> std::expected<void, Failure> {
            const auto commands = [pass commandBuffer];
            const auto retained = [&] {
                const auto resources = scratch == nil ? std::expected<id<MTLResidencySet>, Failure>{nil} : make_residency_set(prepared->resident.device, {scratch});
                return resources.and_then([&](id<MTLResidencySet> _Nullable held) {
                    auto use = std::make_unique<vector_resources>(picture.library, prepared->resident, held);
                    return encode().transform([&] {
                        [commands useResidencySet:use->prepared];
                        std::ranges::for_each(filled(use->scratch), [&](id<MTLResidencySet> set) { [commands useResidencySet:set]; });
                        *encoder.resources = use.release();
                    });
                });
            };
            return encoder.resources == nullptr                                      ? failure(Cause::invalid, "a Metal 4 encoding returns a resource owner for the frame")
                   : commands == nil || commands.device != picture.library->device() ? failure(Cause::invalid, "a Metal 4 encoder requires a command buffer on the picture device")
                                                                                     : retained();
        };
        return prepare(pass, *prepared, record);
    });
}

// --- [CONTOURS]

auto join_contours(std::span<const vector_contour_piece> pieces, std::span<const vector_curve> curves) -> std::unique_ptr<vector_contours> {
    auto made = std::make_unique<vector_contours>();
    std::vector<bool> followed(pieces.size());
    std::vector<bool> taken(pieces.size());
    std::ranges::for_each(pieces | std::views::transform(&vector_contour_piece::next) | std::views::filter([](std::uint32_t next) static { return next != vector_none; }),
        [&](std::uint32_t next) { followed[next] = true; });
    const auto take = [&](std::size_t at) -> std::size_t {
        taken[at] = true;
        made->curves.push_back(curves[at]);
        return pieces[at].next;
    };
    const auto follow = [&](std::size_t head) {
        const auto before = made->curves.size();
        const auto end = data::outcomes::iterate(head, [&](std::size_t at) { return at == vector_none || taken[at] ? std::nullopt : std::optional{take(at)}; });
        made->subpaths.push_back({.curve_count = static_cast<std::uint32_t>(made->curves.size() - before), .closed = end == head ? 1U : 0U});
        made->levels.push_back(pieces[head].level);
    };
    const auto indices = std::views::indices(pieces.size());
    std::ranges::for_each(indices | std::views::filter([&](std::size_t index) { return !followed[index]; }), follow);
    std::ranges::for_each(indices | std::views::filter([&](std::size_t index) { return !taken[index]; }), follow);
    return made;
}

auto trace_contours(Picture_library& library, const vector_field& field) -> std::expected<std::unique_ptr<vector_contours>, Failure> {
    const auto source = (__bridge id<MTLTexture>)field.texture;
    const auto levels = viewed(field.levels, field.level_count);
    const simd_uint2 grid{static_cast<std::uint32_t>(source.width - 1U), static_cast<std::uint32_t>(source.height - 1U)};
    Storing storing{.device = library.device()};
    const auto held = storing.copy(levels);
    const auto cells = storing.room<vector_field_cell>(static_cast<std::size_t>(grid.x) * grid.y);
    const auto used = storing.room<std::uint32_t>(1U, MTLResourceStorageModeShared);
    const auto trace = [&](std::uint32_t capacity) -> std::expected<std::unique_ptr<vector_contours>, Failure> {
        const auto pieces = storing.room<vector_contour_piece>(capacity, MTLResourceStorageModeShared);
        const auto curves = storing.room<vector_curve>(capacity, MTLResourceStorageModeShared);
        const auto contours = storing.room<vector_contour>(capacity);
        const vector_field_view view{.frame = field.frame, .channels = field.channels, .level_count = static_cast<std::uint32_t>(levels.size()), .capacity = capacity, .smoothness = field.smoothness};
        const id<MTLBuffer> none = nil;
        const auto tracing = bindings(std::array{none, held, cells, pieces, used, curves, contours}, {{.slot = 0U, .value = bytes(view)}});
        const auto linking = bindings(std::array{none, none, cells, pieces}, {{.slot = 0U, .value = bytes(grid)}});
        const auto run = [&] {
            Schedule schedule{*library.machine, library.queue, library.pace};
            return schedule.finish([&] {
                return schedule.fill({.buffer = used})
                    .and_then([&] { return schedule.run(Pass{.kernel = {.name = "vector_contours"}, .grid = MTLSizeMake(grid.x, grid.y, 1U), .textures = {source}, .arguments = tracing}); })
                    .and_then([&] { return schedule.run(Pass{.kernel = {.name = "vector_contour_links"}, .grid = MTLSizeMake(capacity, 1U, 1U), .arguments = linking}); });
            });
        };
        return storing.outcome.and_then(run).transform([&] { return join_contours(contents<vector_contour_piece>(pieces, capacity), contents<vector_curve>(curves, capacity)); });
    };
    const auto whole = [&] {
        return trace(0U).and_then([&](std::unique_ptr<vector_contours> empty) {
            const auto needed = contents<std::uint32_t>(used, 1U).front();
            return needed > vector_curve_limit ? failure(Cause::invalid, std::format("the levels cross the field in {} places, and a drawing holds {} curves", needed, +vector_curve_limit))
                   : needed > 0U               ? trace(needed)
                                               : std::expected<std::unique_ptr<vector_contours>, Failure>{std::move(empty)};
        });
    };
    return levels.size() > vector_level_limit || !std::ranges::is_sorted(levels) ? failure(Cause::invalid, std::format("a field takes at most {} levels in ascending order", +vector_level_limit))
           : source.width < 2U || source.height < 2U || levels.empty()           ? std::make_unique<vector_contours>()
                                                                                 : whole();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto vector_interface_digest() noexcept -> uint64_t { return vector_pictures_interface_digest; }

auto vector_error_message_read(const vector_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto vector_error_destroy(const vector_error* _Nullable error) noexcept -> void { std::default_delete<const vector_error>{}(error); }

// --- [LIBRARY]

auto vector_library_open(uint64_t interface_digest,
    void* device,
    const vector_shaders* shaders,
    const char* _Nullable archives,
    scheduling_pace pace,
    vector_library* _Nullable* _Nonnull library,
    const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        const auto opened = [&](std::unique_ptr<graphics::scheduling::Machine> machine) {
            const auto* const path = shaders->path;
            auto& pipelines = machine->pipelines();
            return (path != nullptr ? pipelines.add([NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil])
                                    : pipelines.add(std::as_bytes(viewed(static_cast<const std::byte*>(shaders->bytes), shaders->size))))
                .and_then([&] { return required([gpu newMTL4CommandQueue], nil, "the device opened no command queue"); })
                .and_then([&](id<MTL4CommandQueue> queue) {
                    return required<id<MTLDepthStencilState>>([gpu newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]], nil, "the device made no depth and stencil state")
                        .transform([&](id<MTLDepthStencilState> untested) {
                            *library = std::make_unique<vector_library>(std::make_shared<Picture_library>(std::move(machine), queue, untested, pace)).release();
                        });
                });
        };
        return interface_digest != vector_interface_digest()
                   ? failure(Cause::unsupported, "the caller was built against another version of picture.h")
                   : graphics::scheduling::Pipelines::open(gpu, archives != nullptr ? archives : "", interface_digest).and_then(graphics::scheduling::Machine::open).and_then(opened);
    }));
}

auto vector_library_destroy(vector_library* _Nullable library) noexcept -> void { std::default_delete<vector_library>{}(library); }

// --- [PICTURE]

auto vector_picture_create(vector_library* library, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, const vector_error* _Nullable* _Nullable error) noexcept
    -> vector_status {
    return answered(borrowed(error), contain([&] { return assembled(library->state, *drawing).transform([&](std::unique_ptr<vector_picture> made) { *picture = made.release(); }); }));
}

auto vector_picture_paint(vector_picture* picture, const vector_palette* palette, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(borrowed(error), contain([&] { return painted(*picture, *palette); }));
}

auto vector_picture_draw(vector_picture* picture, const vector_viewport* viewport, void* target, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(borrowed(error), contain([&] {
        const auto texture = (__bridge id<MTLTexture>)target;
        return writable(*picture, texture, MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget)
            .and_then([&] { return prepare_picture(*picture, *viewport, nil); })
            .and_then([&] { return prepared_picture(*picture); })
            .and_then([&](const Prepared_picture* held) { return draw_picture(*picture, *held, texture); });
    }));
}

auto vector_picture_prepare(vector_picture* picture, const vector_viewport* viewport, void* _Nullable command_buffer, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(borrowed(error), contain([&] { return prepare_picture(*picture, *viewport, (__bridge id<MTLCommandBuffer>)command_buffer); }));
}

auto vector_picture_resolve(vector_picture* picture, const vector_attachments* attachments, const vector_encoder* encoder, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(borrowed(error), contain([&] {
        const auto resolve = [&](auto pass, const Prepared_picture& prepared, const auto& record) {
            return render_pipeline<decltype(pass)>(*picture->library, *attachments).and_then([&](id<MTLRenderPipelineState> state) {
                return record(nil, [&] { return encode_render_resolve(*picture, prepared, state, pass); });
            });
        };
        const auto pass = (__bridge id<NSObject>)encoder->encoder;
        return [pass conformsToProtocol:@protocol(MTL4RenderCommandEncoder)] ? encode_external(*picture, *encoder, static_cast<id<MTL4RenderCommandEncoder>>(pass), resolve)
                                                                             : encode_external(*picture, *encoder, static_cast<id<MTLRenderCommandEncoder>>(pass), resolve);
    }));
}

auto vector_picture_write(vector_picture* picture, void* target, const vector_encoder* encoder, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(borrowed(error), contain([&] {
        const auto texture = (__bridge id<MTLTexture>)target;
        const auto write = [&](auto pass, const Prepared_picture& prepared, const auto& record) {
            return allocate_intermediate_colors(prepared).and_then(
                [&](id<MTLBuffer> scratch) { return record(scratch, [&] { return encode_compute_resolve(*picture, prepared, texture, pass, scratch); }); });
        };
        return writable(*picture, texture).and_then([&] {
            const auto pass = (__bridge id<NSObject>)encoder->encoder;
            return [pass conformsToProtocol:@protocol(MTL4ComputeCommandEncoder)] ? encode_external(*picture, *encoder, static_cast<id<MTL4ComputeCommandEncoder>>(pass), write)
                                                                                  : encode_external(*picture, *encoder, static_cast<id<MTLComputeCommandEncoder>>(pass), write);
        });
    }));
}

auto vector_resources_destroy(vector_resources* _Nullable resources) noexcept -> void { std::default_delete<vector_resources>{}(resources); }

auto vector_picture_destroy(vector_picture* _Nullable picture) noexcept -> void { std::default_delete<vector_picture>{}(picture); }

// --- [DISTANCE]

auto vector_distance_draw(vector_picture* picture, const vector_viewport* viewport, uint32_t layer, float reach, void* target, const vector_error* _Nullable* _Nullable error) noexcept
    -> vector_status {
    return answered(borrowed(error), contain([&] {
        const auto texture = (__bridge id<MTLTexture>)target;
        const auto measured = [&](const Prepared_picture* held) {
            const vector_distance_request request{.shape = layer, .reach = reach};
            auto& library = *picture->library;
            const auto& outlines = held->outlines;
            const auto extent = contents<vector_placement>(outlines.placements, picture->shapes.size())[layer].outline.extent;
            const auto grid = MTLSizeMake(std::min<NSUInteger>(texture.width, viewport->width), std::min<NSUInteger>(texture.height, viewport->height), 1U);
            const auto rounds = vector_distance_rounds(outlines.view, outlines.totals, extent, reach);
            const auto height = rounds > 1U ? std::min<NSUInteger>(grid.height, vector_tile_grid(outlines.view).y) : grid.height;
            const auto progress = rounds > 1U ? grid.width * height * sizeof(vector_distance_cursor) : 0UZ;
            const auto count = simd_all(extent > 0U) ? outlines.totals.segments : 0U;
            const auto windows = count > 0U ? vector_segment_windows(outlines.totals) : 0U;
            const auto probing = (windows > 1U ? count : 1U) * sizeof(vector_exposure_cursor);
            const auto searching = static_cast<std::size_t>(extent.x) * extent.y * sizeof(std::uint32_t) + progress;
            Storing storing{.device = library.device()};
            const auto exposures = storing.room<vector_exposure>(count);
            const auto occupied = storing.room<std::byte>(std::max(probing, searching));
            const auto run = [&] {
                Schedule schedule{*library.machine, library.queue, library.pace};
                const Argument stated{.slot = std::to_underlying(Buffer_slot::bins), .value = bytes(request)};
                const id<MTLBuffer> none = nil;
                const auto [view, shapes, placements, tiles, segments] =
                    std::array{held->bound[std::to_underlying(Buffer_slot::view)], held->bound[std::to_underlying(Buffer_slot::shapes)], outlines.placements, outlines.tiles, outlines.segments};
                const auto summing = [&](std::uint32_t down) {
                    return Pass{
                        .kernel = {.name = "vector_occupancy"},
                        .grid = MTLSizeMake(down != 0U ? extent.x : extent.y, 1U, 1U),
                        .arguments = bindings(std::array{none, none, placements, tiles, none, none, occupied}, {stated, {.slot = 7U, .value = bytes(down)}})
                    };
                };
                const auto edges = std::views::indices(windows) | std::views::transform([&](std::uint32_t round) {
                    return Pass{
                        .kernel = {.name = "vector_exposures"},
                        .grid = MTLSizeMake(count, 1U, 1U),
                        .origin = MTLSizeMake(0U, windows > 1U ? round + 1U : 0U, 0U),
                        .arguments = bindings(std::array{view, shapes, placements, tiles, segments, none, exposures, occupied}, {stated})
                    };
                });
                const std::array sums{summing(0U), summing(1U)};
                const auto bands = height > 0U ? (grid.height + height - 1U) / height : 0U;
                const auto drawing = std::views::indices(bands * rounds) | std::views::transform([&](NSUInteger index) {
                    const auto row = index / rounds * height;
                    return Pass{
                        .kernel = {.name = "vector_distance"},
                        .grid = MTLSizeMake(grid.width, std::min(height, grid.height - row), 1U),
                        .origin = MTLSizeMake(0U, row, rounds > 1U ? index % rounds + 1U : 0U),
                        .textures = {texture},
                        .arguments = bindings(std::array{view, shapes, placements, tiles, segments, none, exposures, occupied, held->bound[std::to_underlying(Buffer_slot::areas)]}, {stated})
                    };
                });
                const auto submit = [&](const Pass& pass) { return schedule.run(pass); };
                return schedule.finish([&] {
                    return each(edges, submit).and_then([&] { return each(sums | std::views::filter([](const Pass& pass) static { return pass.grid.width > 0U; }), submit); }).and_then([&] {
                        return each(drawing, submit);
                    });
                });
            };
            return storing.outcome.and_then(run);
        };
        return (layer >= picture->shapes.size()         ? failure(Cause::invalid, std::format("the picture has {} layers", picture->shapes.size()))
                : !std::isfinite(reach) || reach < 0.0F ? failure(Cause::invalid, "distance reach is a finite nonnegative pixel length")
                                                        : writable(*picture, texture))
            .and_then([&] { return prepare_picture(*picture, *viewport, nil); })
            .and_then([&] { return prepared_picture(*picture); })
            .and_then(measured);
    }));
}

// --- [CONTOURS]

auto vector_contours_trace(vector_library* library, const vector_field* field, vector_contours* _Nullable* _Nonnull contours, const vector_error* _Nullable* _Nullable error) noexcept
    -> vector_status {
    return answered(borrowed(error), contain([&] { return trace_contours(*library->state, *field).transform([&](std::unique_ptr<vector_contours> made) { *contours = made.release(); }); }));
}

auto vector_contours_read(const vector_contours* contours) noexcept -> vector_lines {
    return {
        .curves = contours->curves.data(),
        .curve_count = contours->curves.size(),
        .subpaths = contours->subpaths.data(),
        .levels = contours->levels.data(),
        .subpath_count = contours->subpaths.size(),
    };
}

auto vector_contours_destroy(vector_contours* _Nullable contours) noexcept -> void { std::default_delete<vector_contours>{}(contours); }

#pragma clang assume_nonnull end
