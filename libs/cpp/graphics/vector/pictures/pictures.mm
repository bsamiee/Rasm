#include "graphics/vector/pictures/pictures.h"

#import <objc/runtime.h>
#include <simd/simd.h>

#include <atomic>
#include <functional>
#include <memory>
#include <numeric>

#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/blend.h"
#include "graphics/shading/grid.h"
#include "graphics/vector/contours.h"
#include "graphics/vector/pictures/interface_digest.h"

#pragma clang assume_nonnull begin

using graphics::scheduling::Access;
using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Framework;
using graphics::scheduling::Overloaded;
using graphics::scheduling::Pass;
using graphics::scheduling::Pipeline;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::target_of;

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Attached {
    bool fourth;
    std::array<std::uint32_t, sizeof(vector_attachments) / sizeof(std::uint32_t)> attachments;

    auto operator<=>(const Attached&) const = default;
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
    std::unique_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    id<MTLDepthStencilState> untested;
    scheduling_pace pace;
    std::map<Attached, id<MTLRenderPipelineState>> drawn{};
    std::mutex drawing{};

    auto device() const -> id<MTLDevice> { return machine->device(); }
};

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto lanes = 32UZ;
constexpr auto tile_side = 16U;
constexpr auto tile_pixels = std::size_t{tile_side} * tile_side;

enum class Slot : std::uint8_t { view, shapes, placements, tiles, segments, bins, references, paints, stops, mesh, hulls, areas, colors, request };

struct Outlines {
    vector_view view;
    vector_storage storage;
    vector_totals totals;
    std::uint32_t deepest;
    bool stored{};
    id<MTLBuffer> placements;
    id<MTLBuffer> arcs;
    id<MTLBuffer> tiles;
    id<MTLBuffer> dense;
    id<MTLBuffer> segments;
};

struct Resolve {
    std::string_view kernel;
    std::uint32_t passes;
    id<MTLBuffer> requests;
    id<MTLBuffer> colors;
    id<MTLBuffer> origin;

    auto request(std::uint32_t pass) const -> Range { return {.buffer = requests, .offset = pass * sizeof(vector_resolve_request)}; }
};

struct Prepared {
    vector_viewport viewport;
    Outlines outlines;
    std::array<id<MTLBuffer>, std::to_underlying(Slot::colors)> bound;
    Resolve resolve;
    id<MTLResidencySet> resident;
    std::shared_ptr<std::atomic<MTLCommandBufferStatus>> status;
    bool painted{true};

    auto pending() const -> bool { return status->load(std::memory_order_acquire) < MTLCommandBufferStatusCompleted; }
};

struct Storing {
    id<MTLDevice> device;
    std::expected<void, Failure> outcome{};

    auto kept(std::expected<id<MTLBuffer>, Failure> made) -> id<MTLBuffer> {
        outcome = outcome.and_then([&] { return made.transform([](id<MTLBuffer>) static {}); });
        return made.value_or(nil);
    }

    template <typename Item>
    auto room(std::size_t count, MTLResourceOptions options = MTLResourceStorageModePrivate) -> id<MTLBuffer> {
        return kept(buffer(device, std::max(count, 1UZ) * sizeof(Item), options));
    }

    template <std::ranges::contiguous_range Items>
    auto copy(const Items& items) -> id<MTLBuffer> {
        return std::ranges::empty(items) ? room<std::ranges::range_value_t<Items>>(1U, MTLResourceStorageModeShared) : kept(buffer(device, std::as_bytes(std::span{items})));
    }
};

}

struct vector_picture {
    std::reference_wrapper<vector_library> library;
    std::vector<vector_shape> shapes{};
    std::vector<vector_stroke> strokes{};
    std::vector<vector_paint> paints{};
    std::vector<id<MTLTexture>> images{};
    std::size_t contour_count{};
    id<MTLBuffer> curves{};
    id<MTLBuffer> contours{};
    id<MTLBuffer> stations{};
    id<MTLBuffer> stroke_records{};
    id<MTLBuffer> dashes{};
    id<MTLBuffer> widths{};
    id<MTLBuffer> stops{};
    id<MTLBuffer> mesh{};
    std::size_t dash_count{};
    std::size_t stop_count{};
    std::size_t mesh_count{};
    bool measured{};
    std::uint32_t arcs{};
    std::optional<Prepared> prepared{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Item>
auto viewed(const Item* _Nullable first, std::size_t length) -> std::span<const Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? length : 0U};
#pragma clang unsafe_buffer_usage end
}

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

auto bindings(std::span<const id<MTLBuffer>> buffers) -> std::vector<Argument> {
    return std::views::indices(buffers.size()) | std::views::filter([=](std::size_t slot) { return buffers[slot] != nil; }) | std::views::transform([=](std::size_t slot) {
        return Argument{.slot = slot, .value = Range{.buffer = buffers[slot]}};
    }) | std::ranges::to<std::vector>();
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

auto longest(std::span<const vector_curve> curves) -> float {
    return std::ranges::fold_left(curves, 0.0F, [](float most, const vector_curve& curve) static {
        return std::max(most,
            simd_distance(simd_float2(curve.start), simd_float2(curve.start_control)) + simd_distance(simd_float2(curve.start_control), simd_float2(curve.end_control))
                + simd_distance(simd_float2(curve.end_control), simd_float2(curve.end)));
    });
}

auto united(simd_float4 first, simd_float4 second) -> simd_float4 { return simd_make_float4(simd_min(first.xy, second.xy), simd_max(first.zw, second.zw)); }

auto painted(vector_picture& picture, const vector_palette& palette) -> std::expected<void, Failure> {
    const auto inks = viewed(palette.inks, palette.ink_count);
    const auto paints = viewed(palette.paints, palette.paint_count);
    const auto images = viewed(palette.images, palette.paint_count);
    const auto image = [&](std::size_t index) { return images.empty() ? nil : (__bridge id<MTLTexture>)images[index]; };
    const auto stated = [&](std::size_t index) {
        const vector_paint& paint = paints[index];
        switch (paint.kind) {
        case vector_paint_kind_solid:
            return true;
        case vector_paint_kind_image:
            return image(index) != nil && (image(index).usage == MTLTextureUsageUnknown || (image(index).usage & MTLTextureUsageShaderRead) != 0U);
        case vector_paint_kind_mesh:
            return spans(paint.first, paint.count, palette.mesh_point_count);
        case vector_paint_kind_linear:
        case vector_paint_kind_radial:
        case vector_paint_kind_conic:
            return spans(paint.first, paint.count, palette.stop_count);
        }
        return false;
    };
    const bool inked = inks.size() == picture.shapes.size() && std::ranges::all_of(inks, [&](const vector_ink& ink) { return ink.paint == vector_none || ink.paint < paints.size(); });
    const bool whole = std::ranges::all_of(std::views::indices(paints.size()), stated);
    const auto store = [&] {
        Storing storing{.device = picture.library.get().device()};
        const auto stops = storing.copy(viewed(palette.stops, palette.stop_count));
        const auto mesh = storing.copy(viewed(palette.mesh_points, palette.mesh_point_count));
        return storing.outcome.transform([&] {
            picture.stops = stops;
            picture.mesh = mesh;
            picture.stop_count = palette.stop_count;
            picture.mesh_count = palette.mesh_point_count;
            picture.images = std::views::indices(paints.size()) | std::views::transform([&](std::size_t index) { return filled(image(index)); }) | std::views::join | std::ranges::to<std::vector>();
            picture.paints = std::views::indices(paints.size()) | std::views::transform([&](std::size_t index) {
                vector_paint paint = paints[index];
                paint.image = std::bit_cast<metal_table_texture>(image(index).gpuResourceID);
                return paint;
            }) | std::ranges::to<std::vector>();
            std::ranges::for_each(std::views::zip(picture.shapes, inks), [](auto pair) static {
                auto& [shape, ink] = pair;
                shape.paint = ink.paint;
                shape.fill_rule = ink.fill_rule;
                shape.blend_mode = ink.blend_mode;
            });
            std::ranges::for_each(picture.prepared, [](Prepared& prepared) static { prepared.painted = false; });
        });
    };
    return !inked  ? failure(Cause::invalid, std::format("{} layers take {} inks, and each names one of {} paints or none", picture.shapes.size(), inks.size(), paints.size()))
           : whole ? store()
                   : failure(Cause::invalid, "a paint names stops or mesh points the palette lacks, or an image shaders cannot read");
}

auto assembled(vector_library& library, const vector_drawing& drawing) -> std::expected<std::unique_ptr<vector_picture>, Failure> {
    const auto curves = viewed(drawing.curves, drawing.curve_count);
    const auto subpaths = viewed(drawing.subpaths, drawing.subpath_count);
    const auto strokes = viewed(drawing.strokes, drawing.stroke_count);
    const auto layers = viewed(drawing.layers, drawing.layer_count);
    const auto curves_of = [](const vector_subpath& subpath) static { return std::size_t{subpath.curve_count}; };
    const auto taken = std::ranges::fold_left(subpaths | std::views::transform(curves_of), 0UZ, std::plus{});
    std::vector<std::size_t> firsts(subpaths.size());
    std::transform_exclusive_scan(subpaths.begin(), subpaths.end(), firsts.begin(), 0UZ, std::plus{}, curves_of);
    const auto placed = [](std::size_t first, const vector_subpath& subpath) static {
        return vector_contour{.first_curve = static_cast<std::uint32_t>(first), .curve_count = subpath.curve_count, .closed = subpath.closed, .length = 0.0F};
    };
    const auto contours = std::views::zip_transform(placed, firsts, subpaths) | std::ranges::to<std::vector>();
    const auto earlier = [&](std::uint32_t named, std::size_t limit) { return named == vector_none || named < limit; };
    const bool stroked = std::ranges::all_of(
        strokes, [&](const vector_stroke& stroke) { return spans(stroke.first_dash, stroke.dash_count, drawing.dash_count) && spans(stroke.first_width, stroke.width_count, drawing.width_count); });
    const bool layered = std::ranges::all_of(std::views::indices(layers.size()), [&](std::size_t index) {
        const vector_layer& layer = layers[index];
        return spans(layer.first_subpath, layer.subpath_count, subpaths.size()) && earlier(layer.stroke, strokes.size()) && earlier(layer.mask, index) && earlier(layer.over, layers.size())
               && layer.over != index;
    });
    const bool held = curves.size() <= vector_curve_limit && layers.size() <= vector_shape_limit
                      && std::ranges::all_of(subpaths, [](const vector_subpath& subpath) { return subpath.curve_count <= vector_contour_limit; });
    const auto build = [&] -> std::expected<std::unique_ptr<vector_picture>, Failure> {
        const auto hulls =
            contours | std::views::transform([&](const vector_contour& contour) { return hull(curves.subspan(contour.first_curve, contour.curve_count)); }) | std::ranges::to<std::vector>();
        std::vector<bool> joined(layers.size());
        std::ranges::for_each(layers, [&](const vector_layer& layer) {
            std::ranges::for_each(
                std::array{layer.mask, layer.over} | std::views::filter([](std::uint32_t named) static { return named != vector_none; }), [&](std::uint32_t named) { joined[named] = true; });
        });
        auto picture = std::make_unique<vector_picture>(library);
        picture->shapes = std::views::zip(layers, joined) | std::views::transform([&](const auto& pair) {
            const auto& [layer, drawn_by_another] = pair;
            const auto own = std::span{contours}.subspan(layer.first_subpath, layer.subpath_count);
            const auto count = std::ranges::fold_left(own | std::views::transform(&vector_contour::curve_count), 0U, std::plus{});
            const auto box = std::ranges::fold_left(std::span{hulls}.subspan(layer.first_subpath, layer.subpath_count), hull({}), united);
            return vector_shape{
                .transform = layer.transform,
                .bounds = count > 0U ? box : simd_float4{},
                .longest_curve = longest(count > 0U ? curves.subspan(own.front().first_curve, count) : curves.first(0U)),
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
        picture->contour_count = contours.size();
        Storing storing{.device = library.device()};
        picture->curves = storing.copy(curves);
        picture->contours = storing.copy(contours);
        picture->stations = storing.room<vector_station>(curves.size());
        picture->stroke_records = storing.copy(strokes);
        picture->dashes = storing.copy(viewed(drawing.dashes, drawing.dash_count));
        picture->dash_count = drawing.dash_count;
        picture->widths = storing.copy(viewed(drawing.widths, drawing.width_count));
        return storing.outcome.and_then([&] { return painted(*picture, drawing.palette); }).transform([&] { return std::move(picture); });
    };
    return !held ? failure(Cause::invalid, std::format("a picture holds {} layers, {} curves and {} of them in one subpath", +vector_shape_limit, +vector_curve_limit, +vector_contour_limit))
           : taken != curves.size() ? failure(Cause::invalid, std::format("the subpaths take {} of {} curves", taken, curves.size()))
           : !(stroked && layered)  ? failure(Cause::invalid, "a layer names subpaths, strokes, dashes or widths the drawing lacks, or a mask that is no earlier layer")
                                    : build();
}

// --- [PREPARATION]

auto traced(vector_picture& picture, const vector_viewport& viewport) -> std::expected<Outlines, Failure> {
    auto& library = picture.library.get();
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
    std::vector<vector_placement> placements(picture.shapes.size());
    const auto dashes = contents<float>(picture.dashes, picture.dash_count);
    const auto storage = std::ranges::fold_left(std::views::indices(view.shape_count), vector_storage{}, [&](const vector_storage& before, std::uint32_t index) {
        return vector_arranged(view, picture.shapes.data(), picture.strokes.data(), dashes.data(), placements.data(), before, index);
    });
    const auto count = [&](this auto&& self, std::uint32_t capacity) -> std::expected<Outlines, Failure> {
        Storing storing{.device = library.device()};
        const auto shapes = storing.copy(picture.shapes);
        const auto placed = storing.copy(placements);
        const auto arcs = storing.room<vector_arc>(capacity);
        const auto tiles = storing.room<vector_tile>(storage.tiles + 1UZ);
        const auto dense = storing.room<vector_tile_reference>(storage.tiles + 1UZ);
        const auto totals = storing.room<vector_totals>(1U, MTLResourceStorageModeShared);
        const auto nothing = storing.room<vector_segment>(0U);
        const id<MTLBuffer> none = nil;
        const std::array measuring{picture.contours, picture.curves, picture.stations};
        const std::array tracing{none, shapes, placed, totals, arcs, picture.curves, picture.contours, picture.stations, picture.stroke_records, picture.dashes, picture.widths};
        const std::array counting{none, none, placed, tiles, nothing, arcs, totals};
        const std::array ranking{none, none, placed, tiles, totals, dense};
        const std::array views{Argument{.slot = std::to_underlying(Slot::view), .value = bytes(view)}};
        const auto viewed_with = [&](std::span<const id<MTLBuffer>> buffers) {
            return std::array{bindings(buffers), views | std::ranges::to<std::vector>()} | std::views::join | std::ranges::to<std::vector>();
        };
        const auto run = [&] {
            Schedule schedule{*library.machine, library.queue, library.pace};
            auto traced_arguments = viewed_with(tracing);
            traced_arguments.push_back({.slot = tracing.size(), .value = bytes(capacity)});
            const std::array passes{
                Pass{.kernel = {.name = "vector_arcs"}, .grid = MTLSizeMake(storage.curves, storage.dash_slices, 1U), .arguments = std::move(traced_arguments)},
                Pass{.kernel = {.name = "vector_segments"}, .grid = MTLSizeMake(capacity, 1U, 1U), .arguments = viewed_with(counting)},
                Pass{.kernel = {.name = "vector_tiles"}, .grid = rows(placements.size()), .arguments = bindings(ranking)},
            };
            return (picture.measured ? std::expected<void, Failure>{} : schedule.run(Pass{.kernel = {.name = "vector_measure"}, .grid = rows(picture.contour_count), .arguments = bindings(measuring)}))
                .and_then([&] { return schedule.fill({.buffer = tiles}); })
                .and_then([&] { return schedule.fill({.buffer = totals}); })
                .and_then([&] { return schedule.run(passes); })
                .and_then([&] { return schedule.finish(); });
        };
        return storing.outcome.and_then(run).and_then([&] -> std::expected<Outlines, Failure> {
            picture.measured = true;
            const auto found = contents<vector_totals>(totals, 1U).front();
            const auto store = [&] -> std::expected<Outlines, Failure> {
                const auto used = std::max(found.segments, 1U);
                const auto grid = vector_tile_grid(view);
                std::vector<std::uint32_t> changes((grid.x + 1UZ) * (grid.y + 1UZ));
                const auto segments = storing.room<vector_segment>(used);
                auto sized = view;
                sized.segment_capacity = used;
                return storing.outcome.transform([&] {
                    return Outlines{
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
            picture.arcs = std::max(picture.arcs, found.arcs);
            return found.arcs > capacity ? self(found.arcs) : store();
        });
    };
    constexpr auto arcs_a_curve = 4U;
    return vector_drawable(view, storage) ? count(std::max({picture.arcs, arcs_a_curve * storage.curves, 1U}))
                                          : failure(Cause::invalid,
                                                std::format("a view holds {} pixels a side, {} curves in its layers, {} nested masks and {} dashes in a pattern",
                                                    vector_grid_limit * tile_side,
                                                    +vector_curve_limit,
                                                    +vector_mask_limit,
                                                    +vector_dash_limit));
}

auto brief(vector_library& library, std::span<const Pass> passes) -> bool {
    constexpr auto endless = std::numeric_limits<double>::infinity();
    const auto costs = passes | std::views::transform([&](const Pass& pass) {
        const auto threads = static_cast<double>(pass.grid.width * pass.grid.height);
        return library.machine->pipelines()
            .known(pass.kernel)
            .transform([&](const auto& pipeline) { return pipeline.cost.measured > 0.0 ? pipeline.cost.seconds * threads : endless; })
            .value_or(endless);
    });
    const auto allowed = library.pace.command > 0.0F ? library.pace.command : scheduling_pace_shared.command;
    return std::ranges::fold_left(costs, 0.0, std::plus{}) <= static_cast<double>(allowed);
}

auto recorded(vector_library& library, std::span<const Pass> passes, id<MTLCommandBuffer> _Nullable commands) -> std::expected<void, Failure> {
    return required<id<MTLComputeCommandEncoder>>([commands computeCommandEncoder], nil, "the command buffer opened no encoder").and_then([&](id<MTLComputeCommandEncoder> encoder) {
        constexpr simd_uint3 origin{};
        const auto outcome = each(passes, [&](const Pass& pass) {
            return library.machine->pipelines().find(pass.kernel).transform([&](const Pipeline& pipeline) {
                const auto stated = pipeline.state.requiredThreadsPerThreadgroup;
                [encoder setComputePipelineState:pipeline.state];
                [encoder setBytes:&origin length:sizeof origin atIndex:grid_origin_slot];
                std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
                    argument.value.visit(Overloaded{
                        [&](const Range& range) { [encoder setBuffer:range.buffer offset:range.offset atIndex:argument.slot]; },
                        [&](const std::vector<std::byte>& value) { [encoder setBytes:value.data() length:value.size() atIndex:argument.slot]; },
                        [&](id<MTLAccelerationStructure> structure) { [encoder setAccelerationStructure:structure atBufferIndex:argument.slot]; }
                    });
                });
                [encoder dispatchThreads:pass.grid threadsPerThreadgroup:stated.width > 0U ? stated : MTLSizeMake(pipeline.state.threadExecutionWidth, 1U, 1U)];
            });
        });
        [encoder endEncoding];
        return outcome;
    });
}

auto resolving(Storing& storing, const vector_picture& picture, const Outlines& outlines) -> Resolve {
    const auto kernel_of = [](vector_resolve_kind kind) static -> std::string_view {
        switch (kind) {
        case vector_resolve_kind_plain:
            return "vector_resolve_plain";
        case vector_resolve_kind_masked:
            return "vector_resolve_masked";
        case vector_resolve_kind_nested:
            return "vector_resolve_nested";
        }
        __builtin_verbose_trap("vector_resolve_kind", "the kind is no enumerator");
    };
    const bool meshed = std::ranges::any_of(picture.paints, [](const vector_paint& paint) static { return paint.kind == vector_paint_kind_mesh; });
    const auto kind = vector_resolve_kind_of(outlines.storage, meshed);
    const auto layers = vector_resolve_layers(kind);
    const auto passes = std::max((outlines.deepest + layers - 1U) / layers, 1U);
    const auto pixels = passes > 1U ? static_cast<std::size_t>(outlines.view.width) * outlines.view.height : 0UZ;
    return {
        .kernel = kernel_of(kind),
        .passes = passes,
        .requests = storing.copy(std::views::indices(passes) | std::views::transform([=](std::uint32_t pass) {
            return vector_resolve_request{.first = pass * layers, .last = pass + 1U == passes ? 1U : 0U};
        }) | std::ranges::to<std::vector>()),
        .colors = storing.room<simd_float4>(pixels),
        .origin = storing.copy(std::array<std::uint32_t, 3>{}),
    };
}

auto resident(id<MTLDevice> device, std::span<const id<MTLBuffer>> buffers, const Resolve& resolve, std::span<const id<MTLTexture>> images) -> std::expected<id<MTLResidencySet>, Failure> {
    NSError* error = nil;
    const auto made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    return required<id<MTLResidencySet>>(made, error, "no residency set", Cause::out_of_memory).transform([&](id<MTLResidencySet> set) {
        static constexpr char owner{};
        NSMutableArray<id<MTLAllocation>>* const owned = [NSMutableArray new];
        std::ranges::for_each(buffers, [&](id<MTLBuffer> held) { [owned addObject:held]; });
        std::ranges::for_each(std::array{resolve.requests, resolve.colors, resolve.origin}, [&](id<MTLBuffer> held) { [owned addObject:held]; });
        std::ranges::for_each(images, [&](id<MTLTexture> held) { [owned addObject:held]; });
        [owned enumerateObjectsUsingBlock:^(id<MTLAllocation> held, NSUInteger, BOOL*) {
            [set addAllocation:held];
        }];
        [set commit];
        objc_setAssociatedObject(set, &owner, owned, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return set;
    });
}

auto sorted(vector_picture& picture, const vector_viewport& viewport, Outlines outlines, bool pending, id<MTLCommandBuffer> _Nullable commands) -> std::expected<void, Failure> {
    auto& library = picture.library.get();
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
    const auto areas = storing.room<float>(tile_pixels * outlines.totals.dense);
    const auto resolve = resolving(storing, picture, outlines);
    const auto traced_totals = storing.copy(std::span{&outlines.totals, 1UZ});
    const id<MTLBuffer> none = nil;
    const std::array<id<MTLBuffer>, std::to_underlying(Slot::colors)> bound{views, shapes, outlines.placements, outlines.tiles, outlines.segments, bins, references, paints, stops, mesh, hulls, areas};
    const std::array storing_segments{views, none, outlines.placements, outlines.tiles, outlines.segments, outlines.arcs, traced_totals};
    const std::array covering{views, shapes, outlines.placements, outlines.tiles, outlines.segments, outlines.dense, areas};
    const std::array sorting{views, shapes, outlines.placements, outlines.tiles, none, bins, references, paints, crossing, row_shapes};
    const std::array mixing{views, none, none, none, none, none, none, paints, picture.stops, picture.mesh, hulls, stops, mesh};
    const auto run = [&] {
        std::vector<Pass> passes{
            Pass{.kernel = {.name = "vector_segments"}, .grid = MTLSizeMake(outlines.stored ? 0U : outlines.totals.arcs, 1U, 1U), .arguments = bindings(storing_segments)},
            Pass{.kernel = {.name = "vector_paint_colors"}, .grid = MTLSizeMake(picture.stop_count + picture.mesh_count > 0U ? picture.paints.size() : 0U, 1U, 1U), .arguments = bindings(mixing)},
            Pass{.kernel = {.name = "vector_tile_rows"}, .grid = rows(grid.y), .arguments = bindings(sorting)},
            Pass{.kernel = {.name = "vector_tile_bins"}, .grid = rows((grid.x + lanes - 1U) / lanes, grid.y), .arguments = bindings(sorting)},
        };
        const auto rounds = (outlines.totals.most + vector_dense_segments - 1U) / vector_dense_segments;
        passes.append_range(std::views::indices(rounds) | std::views::transform([&](std::uint32_t round) {
            auto arguments = bindings(covering);
            arguments.push_back({.slot = covering.size(), .value = bytes(round)});
            return Pass{.kernel = {.name = "vector_dense_areas"}, .grid = MTLSizeMake(tile_pixels, outlines.totals.dense, 1U), .arguments = std::move(arguments)};
        }));
        const auto needed = passes | std::views::filter([](const Pass& pass) static { return pass.grid.width > 0U && pass.grid.height > 0U; }) | std::ranges::to<std::vector>();
        const bool lent = commands != nil && (pending || brief(library, needed));
        const auto status = std::make_shared<std::atomic<MTLCommandBufferStatus>>(lent ? MTLCommandBufferStatusNotEnqueued : MTLCommandBufferStatusCompleted);
        const auto here = [&] {
            Schedule schedule{*library.machine, library.queue, library.pace};
            return schedule.run(needed).and_then([&] { return schedule.finish(); });
        };
        const auto there = [&, status] {
            [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
                status->store(done.status, std::memory_order_release);
            }];
            return recorded(library, needed, commands);
        };
        return (lent ? there() : here()).and_then([&] { return resident(library.device(), bound, resolve, picture.images); }).transform([&](id<MTLResidencySet> set) {
            outlines.stored = true;
            picture.prepared.emplace(Prepared{.viewport = viewport, .outlines = outlines, .bound = bound, .resolve = resolve, .resident = set, .status = status});
        });
    };
    return storing.outcome.and_then(run);
}

auto prepared(vector_picture& picture, const vector_viewport& viewport, id<MTLCommandBuffer> _Nullable commands) -> std::expected<void, Failure> {
    const auto& held = picture.prepared;
    const bool pending = held && held->pending();
    const bool reachable = held && held->status->load(std::memory_order_acquire) != MTLCommandBufferStatusError && (commands != nil || !pending);
    const bool traced_before = reachable && alike(held->viewport.transform, viewport.transform) && held->viewport.width == viewport.width && held->viewport.height == viewport.height
                               && alike(held->viewport.tolerance, viewport.tolerance);
    const bool ready = traced_before && held->painted && alike(held->viewport, viewport);
    const auto build = [&] {
        return (traced_before ? std::expected<Outlines, Failure>{held->outlines} : traced(picture, viewport)).and_then([&](const Outlines& outlines) {
            return sorted(picture, viewport, outlines, traced_before && pending, commands);
        });
    };
    return viewport.width == 0U || viewport.height == 0U ? failure(Cause::invalid, "a view has at least one pixel") : ready ? std::expected<void, Failure>{} : build();
}

auto current(vector_picture& picture) -> std::expected<const Prepared*, Failure> {
    return picture.prepared && picture.prepared->painted ? std::expected<const Prepared*, Failure>{&*picture.prepared}
                                                         : failure(Cause::invalid, "the picture was not prepared since it was made or painted");
}

// --- [RESOLVE]

auto drawing(vector_library& library, const vector_attachments& attachments, bool fourth) -> std::expected<id<MTLRenderPipelineState>, Failure> {
    const std::string vertex{"vector_quad_vertex"};
    const std::string fragment{"vector_resolve_fragment"};
    const auto text = [](const std::string& name) static {
        NSString* const held = @(name.c_str());
        return held;
    };
    const Attached key{.fourth = fourth, .attachments = std::bit_cast<std::array<std::uint32_t, sizeof(vector_attachments) / sizeof(std::uint32_t)>>(attachments)};
    auto& pipelines = library.machine->pipelines();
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
    const std::unique_lock held{library.drawing};
    const auto found = library.drawn.find(key);
    const auto make = [&] {
        NSError* error = nil;
        const auto made = pipelines.library(vertex) == nil ? nil : fourth ? compiled(&error) : third(&error);
        return required<id<MTLRenderPipelineState>>(made, error, "no pipeline for these attachments").transform([&](id<MTLRenderPipelineState> state) {
            library.drawn.emplace(key, state);
            return state;
        });
    };
    return found != library.drawn.end() ? std::expected<id<MTLRenderPipelineState>, Failure>{found->second} : make();
}

auto tabled(const Prepared& prepared, id<MTLTexture> _Nullable target) -> std::expected<id<MTL4ArgumentTable>, Failure> {
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = grid_origin_slot + 1U;
    slots.maxTextureBindCount = 1U;
    NSError* error = nil;
    const auto made = [prepared.resident.device newArgumentTableWithDescriptor:slots error:&error];
    return required<id<MTL4ArgumentTable>>(made, error, "no argument table", Cause::out_of_memory).transform([&](id<MTL4ArgumentTable> table) {
        std::ranges::for_each(std::views::indices(prepared.bound.size()), [&](std::size_t slot) { [table setAddress:prepared.bound[slot].gpuAddress atIndex:slot]; });
        [table setAddress:prepared.resolve.colors.gpuAddress atIndex:std::to_underlying(Slot::colors)];
        [table setAddress:prepared.resolve.origin.gpuAddress atIndex:grid_origin_slot];
        std::ranges::for_each(filled(target), [&](id<MTLTexture> held) { [table setTexture:held.gpuResourceID atIndex:0U]; });
        return table;
    });
}

auto blended(const vector_picture& picture, const Prepared& prepared, id<MTLRenderPipelineState> state, id<NSObject> encoder) -> std::expected<void, Failure> {
    constexpr auto corners = 4UZ;
    constexpr MTLRenderStages stages = MTLRenderStageVertex | MTLRenderStageFragment;
    const auto& view = prepared.outlines.view;
    const auto draw = [&](auto pass) {
        [pass setRenderPipelineState:state];
        [pass setDepthStencilState:picture.library.get().untested];
        [pass setViewport:MTLViewport{.originX = 0.0, .originY = 0.0, .width = static_cast<double>(view.width), .height = static_cast<double>(view.height), .znear = 0.0, .zfar = 1.0}];
        [pass setCullMode:MTLCullModeNone];
        [pass setTriangleFillMode:MTLTriangleFillModeFill];
        view.shape_count > 0U ? [pass drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:corners instanceCount:view.shape_count] : void();
    };
    const auto third = [&] -> std::expected<void, Failure> {
        const auto pass = static_cast<id<MTLRenderCommandEncoder>>(encoder);
        std::ranges::for_each(std::views::indices(prepared.bound.size()), [&](std::size_t slot) {
            [pass setVertexBuffer:prepared.bound[slot] offset:0U atIndex:slot];
            [pass setFragmentBuffer:prepared.bound[slot] offset:0U atIndex:slot];
        });
        std::ranges::for_each(picture.images, [&](id<MTLTexture> image) { [pass useResource:image usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; });
        draw(pass);
        return {};
    };
    const auto fourth = [&] {
        const auto pass = static_cast<id<MTL4RenderCommandEncoder>>(encoder);
        return tabled(prepared, nil).transform([&](id<MTL4ArgumentTable> table) {
            [pass.commandBuffer useResidencySet:prepared.resident];
            [pass setArgumentTable:table atStages:stages];
            draw(pass);
        });
    };
    return [encoder conformsToProtocol:@protocol(MTL4RenderCommandEncoder)] ? fourth() : third();
}

auto written(vector_picture& picture, const Prepared& prepared, id<MTLTexture> target, id<NSObject> encoder) -> std::expected<void, Failure> {
    constexpr auto side = 8UZ;
    const auto grid = MTLSizeMake(target.width, target.height, 1U);
    return picture.library.get().machine->pipelines().find({.name = std::string{prepared.resolve.kernel}}).and_then([&](const Pipeline& pipeline) {
        const auto group = MTLSizeMake(side, side, 1U);
        const auto third = [&] -> std::expected<void, Failure> {
            const auto pass = static_cast<id<MTLComputeCommandEncoder>>(encoder);
            [pass setComputePipelineState:pipeline.state];
            [pass setTexture:target atIndex:0U];
            std::ranges::for_each(std::views::indices(prepared.bound.size()), [&](std::size_t slot) { [pass setBuffer:prepared.bound[slot] offset:0U atIndex:slot]; });
            std::ranges::for_each(picture.images, [&](id<MTLTexture> image) { [pass useResource:image usage:MTLResourceUsageRead]; });
            [pass setBuffer:prepared.resolve.colors offset:0U atIndex:std::to_underlying(Slot::colors)];
            [pass setBuffer:prepared.resolve.origin offset:0U atIndex:grid_origin_slot];
            std::ranges::for_each(std::views::indices(prepared.resolve.passes), [&](std::uint32_t index) {
                const auto request = prepared.resolve.request(index);
                index > 0U ? [pass memoryBarrierWithScope:MTLBarrierScopeBuffers] : void();
                [pass setBuffer:request.buffer offset:request.offset atIndex:std::to_underlying(Slot::request)];
                [pass dispatchThreads:grid threadsPerThreadgroup:group];
            });
            return {};
        };
        const auto fourth = [&] {
            const auto pass = static_cast<id<MTL4ComputeCommandEncoder>>(encoder);
            return tabled(prepared, target).transform([&](id<MTL4ArgumentTable> table) {
                [pass.commandBuffer useResidencySet:prepared.resident];
                [pass setComputePipelineState:pipeline.state];
                [pass setArgumentTable:table];
                std::ranges::for_each(std::views::indices(prepared.resolve.passes), [&](std::uint32_t index) {
                    const auto request = prepared.resolve.request(index);
                    index > 0U ? [pass barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice] : void();
                    [table setAddress:request.buffer.gpuAddress + request.offset atIndex:std::to_underlying(Slot::request)];
                    [pass dispatchThreads:grid threadsPerThreadgroup:group];
                });
            });
        };
        return [encoder conformsToProtocol:@protocol(MTL4ComputeCommandEncoder)] ? fourth() : third();
    });
}

auto finished(vector_picture& picture, const Prepared& prepared, id<MTLTexture> target) -> std::expected<void, Failure> {
    auto& library = picture.library.get();
    const std::vector<id<MTLAllocation>> images{std::from_range, picture.images};
    const auto write = [&] {
        Schedule schedule{*library.machine, library.queue, library.pace};
        return each(std::views::indices(prepared.resolve.passes), [&](std::uint32_t index) {
            auto arguments = bindings(prepared.bound);
            arguments.push_back({.slot = std::to_underlying(Slot::colors), .value = Range{.buffer = prepared.resolve.colors}});
            arguments.push_back({.slot = std::to_underlying(Slot::request), .value = prepared.resolve.request(index)});
            return schedule.run(Pass{
                .kernel = {.name = std::string{prepared.resolve.kernel}},
                .grid = MTLSizeMake(target.width, target.height, 1U),
                .textures = {target},
                .arguments = std::move(arguments),
                .reached = images
            });
        }).and_then([&] { return schedule.finish(); });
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
        touched.append_range(images | std::views::transform([](id<MTLAllocation> held) static { return Access{.resource = held, .written = false}; }));
        std::expected<void, Failure> drawn{};
        const auto encode = [&](id<MTL4CommandBuffer> commands) {
            drawn = required<id<MTL4RenderCommandEncoder>>([commands renderCommandEncoderWithDescriptor:descriptor], nil, "the target opened no render pass")
                        .and_then([&](id<MTL4RenderCommandEncoder> encoder) {
                            const auto outcome = blended(picture, prepared, state, encoder);
                            [encoder endEncoding];
                            return outcome;
                        });
        };
        Schedule schedule{*library.machine, library.queue, library.pace};
        return schedule.run(Framework{.touched = std::move(touched), .encode = encode}).and_then([&] { return schedule.finish(); }).and_then([&] { return drawn; });
    };
    const vector_attachments attachments{
        .color_formats = {static_cast<std::uint32_t>(target.pixelFormat)}, .depth_format = 0U, .stencil_format = 0U, .sample_count = static_cast<std::uint32_t>(target.sampleCount)
    };
    return (target.usage & MTLTextureUsageShaderWrite) != 0U    ? write()
           : (target.usage & MTLTextureUsageRenderTarget) != 0U ? drawing(library, attachments, true).and_then(draw)
                                                                : failure(Cause::invalid, "a target takes shader writes or render passes");
}

auto writable(id<MTLTexture> target) -> std::expected<void, Failure> {
    return (target.usage & MTLTextureUsageShaderWrite) != 0U ? std::expected<void, Failure>{} : failure(Cause::invalid, "the target takes no shader writes");
}

// --- [FIELDS]

auto joined(std::span<const vector_contour_piece> pieces, std::span<const vector_curve> curves) -> std::unique_ptr<vector_contours> {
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
        const auto end = graphics::scheduling::settled(head, [&](std::size_t at) { return at == vector_none || taken[at] ? std::nullopt : std::optional{take(at)}; });
        made->subpaths.push_back({.curve_count = static_cast<std::uint32_t>(made->curves.size() - before), .closed = end == head ? 1U : 0U});
        made->levels.push_back(pieces[head].level);
    };
    const auto indices = std::views::indices(pieces.size());
    std::ranges::for_each(indices | std::views::filter([&](std::size_t index) { return !followed[index]; }), follow);
    std::ranges::for_each(indices | std::views::filter([&](std::size_t index) { return !taken[index]; }), follow);
    return made;
}

auto contoured(vector_library& library, const vector_field& field) -> std::expected<std::unique_ptr<vector_contours>, Failure> {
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
        auto tracing = bindings(std::array{none, held, cells, pieces, used, curves, contours});
        auto linking = bindings(std::array{none, none, cells, pieces});
        tracing.push_back({.slot = 0U, .value = bytes(view)});
        linking.push_back({.slot = 0U, .value = bytes(grid)});
        const auto run = [&] {
            Schedule schedule{*library.machine, library.queue, library.pace};
            return schedule.fill({.buffer = used})
                .and_then([&] { return schedule.run(Pass{.kernel = {.name = "vector_contours"}, .grid = MTLSizeMake(grid.x, grid.y, 1U), .textures = {source}, .arguments = std::move(tracing)}); })
                .and_then([&] { return schedule.run(Pass{.kernel = {.name = "vector_contour_links"}, .grid = MTLSizeMake(capacity, 1U, 1U), .arguments = std::move(linking)}); })
                .and_then([&] { return schedule.finish(); });
        };
        return storing.outcome.and_then(run).transform([&] { return joined(contents<vector_contour_piece>(pieces, capacity), contents<vector_curve>(curves, capacity)); });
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
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
        const auto opened = [&](std::unique_ptr<graphics::scheduling::Machine> machine) {
            const auto* const path = shaders->path;
            auto& pipelines = machine->pipelines();
            return (path != nullptr ? pipelines.add([NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil])
                                    : pipelines.add(std::as_bytes(viewed(static_cast<const std::byte*>(shaders->bytes), shaders->size))))
                .and_then([&] { return required([gpu newMTL4CommandQueue], nil, "the device opened no command queue"); })
                .transform([&](id<MTL4CommandQueue> queue) {
                    const id<MTLDepthStencilState> untested = [gpu newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
                    *library = std::make_unique<vector_library>(std::move(machine), queue, untested, pace).release();
                });
        };
        return interface_digest != vector_interface_digest()
                   ? failure(Cause::unsupported, "the caller was built against another version of pictures.h")
                   : graphics::scheduling::Pipelines::open(gpu, archives != nullptr ? archives : "", interface_digest).and_then(graphics::scheduling::Machine::open).and_then(opened);
    }));
}

auto vector_library_destroy(vector_library* _Nullable library) noexcept -> void { std::default_delete<vector_library>{}(library); }

// --- [PICTURE]

auto vector_picture_create(vector_library* library, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, const vector_error* _Nullable* _Nullable error) noexcept
    -> vector_status {
    return answered(target_of(error), contain([&] { return assembled(*library, *drawing).transform([&](std::unique_ptr<vector_picture> made) { *picture = made.release(); }); }));
}

auto vector_picture_paint(vector_picture* picture, const vector_palette* palette, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(target_of(error), contain([&] { return painted(*picture, *palette); }));
}

auto vector_picture_draw(vector_picture* picture, const vector_viewport* viewport, void* target, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(target_of(error), contain([&] {
        return prepared(*picture, *viewport, nil).and_then([&] { return current(*picture); }).and_then([&](const Prepared* held) {
            return finished(*picture, *held, (__bridge id<MTLTexture>)target);
        });
    }));
}

auto vector_picture_prepare(vector_picture* picture, const vector_viewport* viewport, void* _Nullable command_buffer, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(target_of(error), contain([&] { return prepared(*picture, *viewport, (__bridge id<MTLCommandBuffer>)command_buffer); }));
}

auto vector_picture_resolve(vector_picture* picture, const vector_attachments* attachments, void* encoder, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(target_of(error), contain([&] {
        const auto pass = (__bridge id<NSObject>)encoder;
        return current(*picture).and_then([&](const Prepared* held) {
            return drawing(picture->library, *attachments, [pass conformsToProtocol:@protocol(MTL4RenderCommandEncoder)]).and_then([&](id<MTLRenderPipelineState> state) {
                return blended(*picture, *held, state, pass);
            });
        });
    }));
}

auto vector_picture_write(vector_picture* picture, void* target, void* encoder, const vector_error* _Nullable* _Nullable error) noexcept -> vector_status {
    return answered(target_of(error), contain([&] {
        const auto texture = (__bridge id<MTLTexture>)target;
        return writable(texture).and_then([&] { return current(*picture); }).and_then([&](const Prepared* held) { return written(*picture, *held, texture, (__bridge id<NSObject>)encoder); });
    }));
}

auto vector_picture_residency_read(const vector_picture* picture) noexcept -> void* _Nullable { return picture->prepared ? (__bridge void*)picture->prepared->resident : nullptr; }

auto vector_picture_destroy(vector_picture* _Nullable picture) noexcept -> void { std::default_delete<vector_picture>{}(picture); }

// --- [DISTANCE]

auto vector_distance_draw(vector_picture* picture, const vector_viewport* viewport, uint32_t layer, float reach, void* target, const vector_error* _Nullable* _Nullable error) noexcept
    -> vector_status {
    return answered(target_of(error), contain([&] {
        const auto texture = (__bridge id<MTLTexture>)target;
        const auto measured = [&](const Prepared* held) {
            const vector_distance_request request{.shape = layer, .reach = reach};
            auto& library = picture->library.get();
            const auto& outlines = held->outlines;
            const auto extent = contents<vector_placement>(outlines.placements, picture->shapes.size())[layer].outline.extent;
            Storing storing{.device = library.device()};
            const auto exposures = storing.room<vector_exposure>(outlines.view.segment_capacity);
            const auto occupied = storing.room<std::uint32_t>(static_cast<std::size_t>(extent.x) * extent.y);
            const auto run = [&] {
                Schedule schedule{*library.machine, library.queue, library.pace};
                const std::array stated{Argument{.slot = std::to_underlying(Slot::bins), .value = bytes(request)}};
                const auto requested = [&](std::span<const id<MTLBuffer>> buffers) {
                    return std::array{bindings(buffers), stated | std::ranges::to<std::vector>()} | std::views::join | std::ranges::to<std::vector>();
                };
                const id<MTLBuffer> none = nil;
                const auto [view, shapes, placements, tiles, segments] =
                    std::array{held->bound[std::to_underlying(Slot::view)], held->bound[std::to_underlying(Slot::shapes)], outlines.placements, outlines.tiles, outlines.segments};
                const auto summing = [&](std::uint32_t down) {
                    auto arguments = requested(std::array{none, none, placements, tiles, none, none, occupied});
                    arguments.push_back({.slot = 7U, .value = bytes(down)});
                    return Pass{.kernel = {.name = "vector_occupancy"}, .grid = MTLSizeMake(down != 0U ? extent.x : extent.y, 1U, 1U), .arguments = std::move(arguments)};
                };
                const auto grid = MTLSizeMake(std::min<NSUInteger>(texture.width, viewport->width), std::min<NSUInteger>(texture.height, viewport->height), 1U);
                const std::array passes{
                    summing(0U),
                    summing(1U),
                    Pass{
                        .kernel = {.name = "vector_exposures"},
                        .grid = MTLSizeMake(outlines.view.segment_capacity, 1U, 1U),
                        .arguments = requested(std::array{view, shapes, placements, tiles, segments, none, exposures})
                    },
                    Pass{
                        .kernel = {.name = "vector_distance"},
                        .grid = grid,
                        .textures = {texture},
                        .arguments = requested(std::array{view, shapes, placements, tiles, segments, none, exposures, occupied, held->bound[std::to_underlying(Slot::areas)]})
                    },
                };
                return each(passes | std::views::filter([](const Pass& pass) static { return pass.grid.width > 0U && pass.grid.height > 0U; }), [&](const Pass& pass) {
                    return schedule.run(pass);
                }).and_then([&] { return schedule.finish(); });
            };
            return storing.outcome.and_then(run);
        };
        const auto farthest = static_cast<float>(vector_ring_limit * tile_side);
        return (layer >= picture->shapes.size() ? failure(Cause::invalid, std::format("the picture has {} layers", picture->shapes.size()))
                : reach > farthest              ? failure(Cause::invalid, std::format("a distance ends at {} pixels", farthest))
                                                : writable(texture))
            .and_then([&] { return prepared(*picture, *viewport, nil); })
            .and_then([&] { return current(*picture); })
            .and_then(measured);
    }));
}

// --- [FIELDS]

auto vector_contours_trace(vector_library* library, const vector_field* field, vector_contours* _Nullable* _Nonnull contours, const vector_error* _Nullable* _Nullable error) noexcept
    -> vector_status {
    return answered(target_of(error), contain([&] { return contoured(*library, *field).transform([&](std::unique_ptr<vector_contours> made) { *contours = made.release(); }); }));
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
