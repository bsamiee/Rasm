#include "encoding.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <format>
#include <limits>
#include <numeric>
#include <set>
#include <string>
#include <type_traits>
#include <utility>

#include <mach/vm_page_size.h>
#import <objc/runtime.h>

#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/shading/kernel.h"

#include "placement.h"
#include "plan.hxx"
#include "queue.h"
#include "transients.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto constant_alignment = alignof(simd_uint3);
constexpr auto unmeasured_seconds = 1.0e-9;
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;
constexpr MTL4VisibilityOptions every_write = MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias;

template <auto Stated, auto Native>
constexpr bool same_number = std::to_underlying(Stated) == std::to_underlying(Native);

static_assert(same_number<scheduling_primitive_point, MTLPrimitiveTypePoint> && same_number<scheduling_primitive_line, MTLPrimitiveTypeLine>);
static_assert(same_number<scheduling_primitive_line_strip, MTLPrimitiveTypeLineStrip> && same_number<scheduling_primitive_triangle, MTLPrimitiveTypeTriangle>);
static_assert(same_number<scheduling_primitive_triangle_strip, MTLPrimitiveTypeTriangleStrip>);
static_assert(same_number<scheduling_format_any, MTLPixelFormatInvalid> && same_number<scheduling_format_r8_unorm, MTLPixelFormatR8Unorm>);
static_assert(same_number<scheduling_format_r16_unorm, MTLPixelFormatR16Unorm> && same_number<scheduling_format_r16_uint, MTLPixelFormatR16Uint>);
static_assert(same_number<scheduling_format_r16_float, MTLPixelFormatR16Float> && same_number<scheduling_format_r32_uint, MTLPixelFormatR32Uint>);
static_assert(same_number<scheduling_format_r32_float, MTLPixelFormatR32Float> && same_number<scheduling_format_rg16_float, MTLPixelFormatRG16Float>);
static_assert(same_number<scheduling_format_rgba8_unorm, MTLPixelFormatRGBA8Unorm> && same_number<scheduling_format_rg11b10_float, MTLPixelFormatRG11B10Float>);
static_assert(same_number<scheduling_format_rg32_uint, MTLPixelFormatRG32Uint> && same_number<scheduling_format_rg32_float, MTLPixelFormatRG32Float>);
static_assert(same_number<scheduling_format_rgba16_unorm, MTLPixelFormatRGBA16Unorm> && same_number<scheduling_format_rgba16_float, MTLPixelFormatRGBA16Float>);
static_assert(same_number<scheduling_format_rgba32_uint, MTLPixelFormatRGBA32Uint> && same_number<scheduling_format_rgba32_float, MTLPixelFormatRGBA32Float>);
static_assert(same_number<scheduling_format_depth32_float, MTLPixelFormatDepth32Float>);
static_assert(same_number<scheduling_constant_type_float, MTLDataTypeFloat> && same_number<scheduling_constant_type_int, MTLDataTypeInt>);
static_assert(same_number<scheduling_constant_type_uint, MTLDataTypeUInt> && same_number<scheduling_constant_type_bool, MTLDataTypeBool>);
static_assert(same_number<scheduling_comparison_less, MTLCompareFunctionLess> && same_number<scheduling_comparison_always, MTLCompareFunctionAlways>);

// --- [TYPES] ---------------------------------------------------------------------------

struct Transfer {
    std::variant<Fill, Copy> work;
    std::vector<Storage> touched;
    std::size_t bytes{};
    std::size_t units{};
    std::size_t rows{};

    template <std::convertible_to<id> Encoder>
    auto encode(Encoder encoder, NSRange part) const -> void;
};

struct Bound_stage {
    std::span<const id<MTLTexture> _Nullable> textures;
    std::span<const Argument> arguments;

    explicit Bound_stage(const auto& stage)
        : textures{stage.textures}, arguments{stage.arguments} {}

    auto slotted(std::size_t limit) const -> bool {
        return textures.size() <= texture_slots && std::ranges::all_of(arguments, [limit](const Argument& argument) { return argument.slot < limit; });
    }

    auto ranges() const {
        return arguments | std::views::transform([](const Argument& argument [[clang::lifetimebound]]) static { return data::outcomes::alternative<Range>(argument.value); }) | std::views::join;
    }

    auto fits(std::size_t end = 0U) const -> bool {
        return std::ranges::all_of(ranges(), [end](const Range& range) {
            const auto length = range.buffer.length;
            return range.offset < length && (range.stride == 0U || end <= (length - range.offset) / range.stride);
        });
    }
};

struct Groups {
    MTLSize object;
    MTLSize mesh;
};

struct Table {
    id<MTL4ArgumentTable> table;

    auto image(std::size_t slot, id<MTLTexture> _Nullable held) const -> void { [table setTexture:(held != nil ? held.gpuResourceID : MTLResourceID{}) atIndex:slot]; }

    auto memory(std::size_t slot, id<MTLBuffer> _Nullable held, std::size_t offset) const -> void { [table setAddress:held.gpuAddress + offset atIndex:slot]; }

    auto structure(std::size_t slot, id<MTLAccelerationStructure> held) const -> void { [table setResource:held.gpuResourceID atBufferIndex:slot]; }
};

struct Kernel_slots {
    id<MTLComputeCommandEncoder> encoder;

    auto image(std::size_t slot, id<MTLTexture> _Nullable held) const -> void { [encoder setTexture:held atIndex:slot]; }

    auto memory(std::size_t slot, id<MTLBuffer> _Nullable held, std::size_t offset) const -> void { [encoder setBuffer:held offset:offset atIndex:slot]; }

    auto structure(std::size_t slot, id<MTLAccelerationStructure> held) const -> void { [encoder setAccelerationStructure:held atBufferIndex:slot]; }
};

struct Draw_slots {
    id<MTLRenderCommandEncoder> encoder;
    MTLRenderStages stage{MTLRenderStageFragment};

    auto image(std::size_t slot, id<MTLTexture> _Nullable held) const -> void {
        [at(MTLRenderStageFragment) setFragmentTexture:held atIndex:slot];
        [at(MTLRenderStageVertex) setVertexTexture:held atIndex:slot];
        [at(MTLRenderStageMesh) setMeshTexture:held atIndex:slot];
        [at(MTLRenderStageObject) setObjectTexture:held atIndex:slot];
    }

    auto memory(std::size_t slot, id<MTLBuffer> _Nullable held, std::size_t offset) const -> void {
        [at(MTLRenderStageFragment) setFragmentBuffer:held offset:offset atIndex:slot];
        [at(MTLRenderStageVertex) setVertexBuffer:held offset:offset atIndex:slot];
        [at(MTLRenderStageMesh) setMeshBuffer:held offset:offset atIndex:slot];
        [at(MTLRenderStageObject) setObjectBuffer:held offset:offset atIndex:slot];
    }

    auto structure(std::size_t slot, id<MTLAccelerationStructure> held) const -> void {
        [at(MTLRenderStageFragment) setFragmentAccelerationStructure:held atBufferIndex:slot];
        [at(MTLRenderStageVertex) setVertexAccelerationStructure:held atBufferIndex:slot];
    }

private:
    auto at(MTLRenderStages wanted) const -> id<MTLRenderCommandEncoder> _Nullable { return stage == wanted ? encoder : nil; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ACCESSES]

auto read_only(id<MTLAllocation> resource) -> Storage { return {resource, false}; }

auto overwritten(id<MTLAllocation> resource) -> Storage { return {resource, true}; }

auto stages_of(const Pass& pass, std::span<const Stage_arguments> stages = {}) {
    return std::views::concat(std::views::single(Bound_stage{pass}), stages | std::views::transform([](const Stage_arguments& stage) static { return Bound_stage{stage}; }));
}

auto collect(std::vector<Storage>& accesses, const Pass& pass, const Pipeline& pipeline, std::span<const Stage_arguments> stages = {}) -> void {
    std::ranges::for_each(std::views::enumerate(stages_of(pass, stages)), [&](const auto& row) {
        const auto& [index, stage] = row;
        const auto& slots = pipeline.slots(static_cast<std::size_t>(index));
        std::ranges::for_each(std::views::indices(stage.textures.size()),
            [&](std::size_t slot) { std::ranges::for_each(filled(stage.textures[slot]), [&](id<MTLTexture> texture) { accesses.emplace_back(texture, slots.written_textures[slot]); }); });
        std::ranges::for_each(stage.arguments, [&](const Argument& argument) {
            argument.value.visit(data::outcomes::Overloaded{
                [&](const Range& range) { accesses.emplace_back(range.buffer, slots.written_buffers[argument.slot]); },
                [](const std::vector<std::byte>&) static {},
                [&](id<MTLAccelerationStructure> structure) { accesses.push_back(read_only(structure)); }
            });
        });
    });
    accesses.append_range(pass.reached | std::views::transform(read_only));
    accesses.append_range(pass.written | std::views::transform(overwritten));
    accesses.append_range(pass.counted | std::views::transform([](const Range& counted) static { return read_only(counted.buffer); }));
}

// --- [GRIDS]

auto grid_dimensions(MTLSize size) -> simd_ulong3 { return {size.width, size.height, size.depth}; }

auto metal_size(simd_ulong3 sides) -> MTLSize { return MTLSizeMake(sides.x, sides.y, sides.z); }

auto dispatch_threads(simd_ulong3 group, simd_ulong3 extent, bool fixed) -> simd_ulong3 { return fixed ? (extent + group - 1U) / group * group : extent; }

auto format_dimensions(simd_ulong3 sides) -> std::string {
    const std::array<std::size_t, 3> each_side{sides.x, sides.y, sides.z};
    return std::format("{} by {} by {}", each_side[0], each_side[1], each_side[2]);
}

auto group_memory(const Pass& pass [[clang::lifetimebound]]) {
    return pass.memory | std::views::transform([](const Group_memory& memory) static { return Group_memory{.slot = memory.slot, .bytes = aligned(memory.bytes, constant_alignment)}; });
}

auto nonempty(const Pass& pass) -> bool { return pass.counted || simd_all(grid_dimensions(pass.grid) > 0U); }

auto counts_groups(const Pass& pass) -> bool { return pass.unit != scheduling_unit_threads; }

auto fits_indirect(const Pass& pass) -> bool {
    return std::ranges::all_of(pass.counted, [&](const Range& range) {
        const bool draw = pass.kernel.raster && pass.kernel.raster->primitive != scheduling_primitive_mesh;
        const auto bytes = draw                                        ? sizeof(MTLDrawPrimitivesIndirectArguments)
                           : pass.kernel.raster || counts_groups(pass) ? sizeof(MTLDispatchThreadgroupsIndirectArguments)
                                                                       : sizeof(MTLDispatchThreadsIndirectArguments);
        return range.offset % alignof(std::uint32_t) == 0U && range.offset <= range.buffer.length && bytes <= range.buffer.length - range.offset && (range.length == 0U || bytes <= range.length);
    });
}

auto dispatch_work(simd_ulong3 group, simd_ulong3 threads, std::size_t width, double weight) -> double {
    const auto lanes = [&](this const auto& self, std::size_t axis, std::size_t occupied) -> double {
        const auto groups = [&] {
            const auto full = threads[axis] / group[axis];
            const auto tail = threads[axis] % group[axis];
            return static_cast<double>(full) * self(axis + 1U, occupied * group[axis]) + (tail == 0U ? 0.0 : self(axis + 1U, occupied * tail));
        };
        return axis == 3U ? static_cast<double>(aligned(occupied, width)) : groups();
    };
    return (weight > 0.0 ? weight : 1.0) * lanes(0U, 1U);
}

// --- [TRANSFERS]

auto bytes_of(const Range& range) -> std::size_t {
    const auto left = range.buffer.length - std::min<std::size_t>(range.offset, range.buffer.length);
    return range.length > 0U ? std::min(range.length, left) : left;
}

auto divisible(id<MTLTexture> from, id<MTLTexture> into) -> bool {
    const auto type = into.textureType;
    return (type == MTLTextureType2D || type == MTLTextureType2DArray || type == MTLTextureType3D) && from.textureType == type && from.mipmapLevelCount == 1U && into.mipmapLevelCount == 1U
           && from.width == into.width && from.height == into.height && from.depth == into.depth && from.arrayLength == into.arrayLength;
}

auto unit_count(std::size_t length, std::size_t grain) -> std::size_t { return length / grain + (length % grain == 0U ? 0U : 1U); }

auto transfer_of(const Fill& fill) -> std::expected<Transfer, Failure> {
    const auto length = bytes_of(fill.range);
    return Transfer{.work = fill, .touched = {overwritten(fill.range.buffer)}, .bytes = length, .units = unit_count(length, vm_page_size)};
}

auto transfer_of(const Copy& copy) -> std::expected<Transfer, Failure> {
    const auto stated = [&](id<MTLAllocation> from, id<MTLAllocation> into, std::size_t bytes, std::size_t units) {
        return Transfer{.work = copy, .touched = {read_only(from), overwritten(into)}, .bytes = bytes, .units = units};
    };
    const auto spaced = [](const Range& range, id<MTLTexture> image) static {
        const auto needed = std::saturating_mul(std::saturating_mul(range.stride, image.height), image.depth * image.arrayLength);
        return valid({{.holds = range.stride > 0U && needed <= bytes_of(range), .reason = "a copy between a buffer and a texture needs the bytes of a row, and room for every row"}});
    };
    return std::visit(data::outcomes::Overloaded{
                          [&](id<MTLTexture> from, id<MTLTexture> into) -> std::expected<Transfer, Failure> {
                              const bool solid = into.textureType == MTLTextureType3D;
                              const bool split = divisible(from, into);
                              const auto tile = split && !solid ? [into.device sparseTileSizeWithTextureType:into.textureType pixelFormat:into.pixelFormat sampleCount:into.sampleCount] : MTLSize{};
                              const auto rows = tile.height > 0U ? tile.height : into.height;
                              const auto parts = solid ? into.depth : into.arrayLength * unit_count(into.height, rows);
                              auto transfer = stated(from, into, into.allocatedSize, split ? parts : 1U);
                              transfer.rows = rows;
                              return transfer;
                          },
                          [&](const Range& from, id<MTLTexture> into) { return spaced(from, into).transform([&] { return stated(from.buffer, into, into.allocatedSize, 1U); }); },
                          [&](id<MTLTexture> from, const Range& into) { return spaced(into, from).transform([&] { return stated(from, into.buffer, from.allocatedSize, 1U); }); },
                          [&](const Range& from, const Range& into) -> std::expected<Transfer, Failure> {
                              const auto length = std::min(bytes_of(from), bytes_of(into));
                              return stated(from.buffer, into.buffer, length, unit_count(length, vm_page_size));
                          }
                      },
        copy.from,
        copy.into);
}

template <std::convertible_to<id> Encoder>
auto Transfer::encode(Encoder encoder, NSRange part) const -> void {
    const auto start = part.location * vm_page_size;
    const auto length = std::min(part.length * vm_page_size, bytes - std::min(bytes, start));
    const auto images = [&](id<MTLTexture> from, id<MTLTexture> into) {
        const auto bands = unit_count(into.height, rows);
        const bool solid = into.textureType == MTLTextureType3D;
        const auto region = [&](std::size_t slice, MTLOrigin origin, MTLSize size) {
            [encoder copyFromTexture:from sourceSlice:slice sourceLevel:0U sourceOrigin:origin sourceSize:size toTexture:into destinationSlice:slice destinationLevel:0U destinationOrigin:origin];
        };
        const auto band = [&](std::size_t unit) {
            const auto row = unit % bands * rows;
            region(unit / bands, MTLOriginMake(0U, row, 0U), MTLSizeMake(into.width, std::min(rows, into.height - row), 1U));
        };
        const auto divided = [&] {
            solid ? region(0U, MTLOriginMake(0U, 0U, part.location), MTLSizeMake(into.width, into.height, part.length))
                  : void(std::ranges::for_each(std::views::iota(part.location, NSMaxRange(part)), band));
        };
        units == 1U ? [encoder copyFromTexture:from toTexture:into] : divided();
    };
    const auto loaded = [&](const Range& from, id<MTLTexture> into) {
        const auto image = from.stride * into.height;
        std::ranges::for_each(std::views::indices(into.arrayLength), [&](std::size_t slice) {
            [encoder copyFromBuffer:from.buffer
                       sourceOffset:from.offset + slice * image
                  sourceBytesPerRow:from.stride
                sourceBytesPerImage:image
                         sourceSize:MTLSizeMake(into.width, into.height, into.depth)
                          toTexture:into
                   destinationSlice:slice
                   destinationLevel:0U
                  destinationOrigin:MTLOriginMake(0U, 0U, 0U)];
        });
    };
    const auto read = [&](id<MTLTexture> from, const Range& into) {
        const auto image = into.stride * from.height;
        std::ranges::for_each(std::views::indices(from.arrayLength), [&](std::size_t slice) {
            [encoder copyFromTexture:from
                             sourceSlice:slice
                             sourceLevel:0U
                            sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                              sourceSize:MTLSizeMake(from.width, from.height, from.depth)
                                toBuffer:into.buffer
                       destinationOffset:into.offset + slice * image
                  destinationBytesPerRow:into.stride
                destinationBytesPerImage:image];
        });
    };
    const auto moved = [&](const Range& from, const Range& into) {
        [encoder copyFromBuffer:from.buffer sourceOffset:from.offset + start toBuffer:into.buffer destinationOffset:into.offset + start size:length];
    };
    work.visit(data::outcomes::Overloaded{
        [&](const Fill& fill) { [encoder fillBuffer:fill.range.buffer range:NSMakeRange(fill.range.offset + start, length) value:fill.value]; },
        [&](const Copy& copy) { std::visit(data::outcomes::Overloaded{images, loaded, read, moved}, copy.from, copy.into); }
    });
}

// --- [DRAWS]

auto is_mesh(const Draw& draw) -> bool { return draw.pass.kernel.raster->primitive == scheduling_primitive_mesh; }

auto extent_of(const Drawing& drawing) -> simd_ulong3 {
    const auto target = drawing.colors.empty() ? drawing.depth : std::optional{drawing.colors.front()};
    const auto sized = [](const Target& held) static { return simd_ulong3{std::max(held.texture.width >> held.level, 1UZ), std::max(held.texture.height >> held.level, 1UZ), 1U}; };
    return target.transform(sized).value_or(grid_dimensions(drawing.size));
}

auto has_structures(const Stage_arguments& stage) -> bool {
    return std::ranges::any_of(stage.arguments, [](const Argument& argument) static {
        return argument.value.visit(
            data::outcomes::Overloaded{[](id<MTLAccelerationStructure>) static { return true; }, [](const data::outcomes::One_of<Range, std::vector<std::byte>> auto&) static { return false; }});
    });
}

auto groups_of(const Draw& draw, id<MTLRenderPipelineState> state) -> Groups {
    const auto row = [](std::size_t threads) static { return MTLSizeMake(std::max(threads, 1UZ), 1U, 1U); };
    const bool parted = !draw.pass.kernel.raster->object.empty();
    const auto objects = row(parted ? state.maxTotalThreadsPerObjectThreadgroup : 1U);
    const auto meshes = row(state.maxTotalThreadsPerMeshThreadgroup);
    return {.object = parted ? draw.pass.group.value_or(objects) : objects, .mesh = parted ? meshes : draw.pass.group.value_or(meshes)};
}

auto valid_drawing(const Drawing& drawing) -> std::expected<void, Failure> {
    const auto renderable = [](const Target& target) static { return std::ranges::all_of(filled(target.texture), std::bind_back(grants, MTLTextureUsageRenderTarget)); };
    const auto agrees = [&](const Draw& draw) { return draw.pass.kernel.raster && (drawing.colors.empty() || draw.pass.kernel.raster->targets.size() == drawing.colors.size()); };
    auto stages = drawing.draws | std::views::transform([](const Draw& draw) static { return stages_of(draw.pass, draw.stages); }) | std::views::join;
    return valid(
        {{.holds = !drawing.draws.empty() && simd_all(extent_of(drawing) > 0U), .reason = "a render pass needs a draw and a target"},
            {.holds = drawing.colors.size() <= std::size_t{scheduling_color_limit}, .reason = "a render pass has more color targets than the device offers"},
            {.holds = std::ranges::all_of(std::views::concat(drawing.colors, drawing.depth), renderable), .reason = "color and depth attachments require render target usage"},
            {.holds = std::ranges::all_of(drawing.draws, agrees), .reason = "a draw is compiled for other targets than its render pass has"},
            {.holds = std::ranges::all_of(drawing.draws, fits_indirect, &Draw::pass), .reason = "the indirect draw arguments need an aligned range inside the buffer"},
            {.holds = std::ranges::all_of(stages, [](const Bound_stage& stage) static { return stage.slotted(buffer_slots); }), .reason = "exceeds the argument slots available to a draw"},
            {.holds = std::ranges::all_of(stages, [](const Bound_stage& stage) static { return stage.fits(); }), .reason = "the requested range falls outside the bound Metal buffer"}});
}

// --- [ENCODERS]

auto stamp(const Command_slot& frame, const Latest& model, NSUInteger offset) -> void {
    std::ranges::for_each(filled(model.heap), [&](id<MTL4CounterHeap> heap) {
        std::ranges::for_each(frame.span, [&](NSUInteger first) { [model.encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:heap atIndex:first + offset]; });
    });
}

auto open(Latest& model) -> std::expected<void, Failure> {
    model.encoder = model.encoder != nil ? model.encoder : [model.commands computeCommandEncoder];
    [model.encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:every_write];
    return model.encoder != nil ? std::expected<void, Failure>{} : failure(Cause::out_of_memory, "command memory ran out");
}

auto close(Latest& model, bool holds) -> void {
    [holds ? model.encoder : nil barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:every_write];
    const id<MTL4ComputeCommandEncoder> ended = std::exchange(model.encoder, nil);
    [model.commands != nil ? ended : nil endEncoding];
}

auto dispatches(const Earlier& model) -> id<MTLComputeCommandEncoder> _Nullable {
    return [model.encoder conformsToProtocol:@protocol(MTLComputeCommandEncoder)] ? static_cast<id<MTLComputeCommandEncoder>>(model.encoder) : nil;
}

auto copies(const Earlier& model) -> id<MTLBlitCommandEncoder> _Nullable {
    return [model.encoder conformsToProtocol:@protocol(MTLBlitCommandEncoder)] ? static_cast<id<MTLBlitCommandEncoder>>(model.encoder) : nil;
}

auto into_latest(Command_slot& frame, std::invocable<Latest&> auto encode) -> std::expected<void, Failure> {
    return frame.into.visit<std::expected<void, Failure>>(
        data::outcomes::Overloaded{std::move(encode), [](Earlier&) static { return failure(Cause::unsupported, "a step that encodes commands itself needs those of Metal 4"); }});
}

auto close(const Command_slot& frame, Earlier& model) -> void {
    std::ranges::for_each(filled(model.commands), [&](id<MTLCommandBuffer>) {
        std::ranges::for_each(filled(frame.fence), [&](id<MTLFence> held) {
            [dispatches(model) updateFence:held];
            [copies(model) updateFence:held];
        });
        [std::exchange(model.encoder, nil) endEncoding];
    });
}

auto sampled(const Command_slot& frame, Earlier& model, auto attachment) -> void {
    const bool begun = std::exchange(model.begun, true);
    attachment.sampleBuffer = frame.span ? model.samples : nil;
    attachment.startOfEncoderSampleIndex = begun ? MTLCounterDontSample : frame.span.value_or(MTLCounterDontSample);
    attachment.endOfEncoderSampleIndex = frame.span.transform([](NSUInteger first) static { return first + 1U; }).value_or(MTLCounterDontSample);
}

template <std::convertible_to<id> Encoder>
auto reopened(const Command_slot& frame, Earlier& model, Encoder _Nullable current, std::invocable auto make) -> std::expected<Encoder, Failure> {
    const auto fresh = [&] {
        close(frame, model);
        const auto fences = model.begun || model.continued ? filled(frame.fence) : std::nullopt;
        const Encoder made = std::invoke(make);
        std::ranges::for_each(fences, [&](id<MTLFence> held) { [made waitForFence:held]; });
        model.encoder = made;
        return required<Encoder>(made, nil, "the command buffer opened no encoder");
    };
    return data::outcomes::present(filled(current), fresh);
}

auto dispatching(const Command_slot& frame, Earlier& model) -> std::expected<id<MTLComputeCommandEncoder>, Failure> {
    return reopened<id<MTLComputeCommandEncoder>>(frame, model, dispatches(model), [&] {
        MTLComputePassDescriptor* const descriptor = [MTLComputePassDescriptor computePassDescriptor];
        descriptor.dispatchType = MTLDispatchTypeConcurrent;
        sampled(frame, model, descriptor.sampleBufferAttachments[0]);
        return [model.commands computeCommandEncoderWithDescriptor:descriptor];
    });
}

auto copying(const Command_slot& frame, Earlier& model) -> std::expected<id<MTLBlitCommandEncoder>, Failure> {
    return reopened<id<MTLBlitCommandEncoder>>(frame, model, copies(model), [&] {
        MTLBlitPassDescriptor* const descriptor = [MTLBlitPassDescriptor blitPassDescriptor];
        sampled(frame, model, descriptor.sampleBufferAttachments[0]);
        return [model.commands blitCommandEncoderWithDescriptor:descriptor];
    });
}

auto leave(Command_slot& frame, Latest& model, std::span<const Storage> accesses, id<MTLFence> _Nullable fence, std::invocable auto operation) -> std::expected<void, Failure> {
    const auto fences = filled(fence);
    frame.order(accesses);
    std::ranges::for_each(fences, [&](id<MTLFence> held) { [model.encoder updateFence:held afterEncoderStages:work_stages]; });
    close(model, true);
    return std::invoke(std::move(operation)).and_then([&] { return open(model); }).transform([&] {
        std::ranges::for_each(fences, [&](id<MTLFence> held) { [model.encoder waitForFence:held beforeEncoderStages:work_stages]; });
    });
}

// --- [BINDING]

auto stored(Command_slot& frame, std::span<const std::byte> contents) -> std::expected<Range, Failure> {
    const auto length = aligned(std::max(contents.size(), 1UZ), constant_alignment);
    const auto separate = [&] {
        return buffer(frame.memory, contents).transform([&](id<MTLBuffer> made) {
            frame.retain(made);
            return Range{.buffer = made};
        });
    };
    const auto grown = [&] {
        const auto capacity = std::max(aligned(length, vm_page_size), std::saturating_mul(frame.constants.length, 2UZ));
        return buffer(frame.memory, capacity, MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
            frame.retain(made);
            frame.constants = made;
            frame.constant_offset = 0U;
        });
    };
    const auto packed = [&] {
        const auto start = std::exchange(frame.constant_offset, frame.constant_offset + length);
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(contents, static_cast<std::byte*>(frame.constants.contents) + start);
#pragma clang unsafe_buffer_usage end
        return Range{.buffer = static_cast<id<MTLBuffer> _Nonnull>(frame.constants), .offset = start};
    };
    const bool fits = length <= frame.constants.length - frame.constant_offset;
    return data::outcomes::require(fits, grown).transform(packed).or_else([&](const Failure&) { return separate(); });
}

auto bind(Command_slot& frame, const auto& into, const Slots& used, const Bound_stage& stage, std::size_t first = 0U) -> std::expected<void, Failure> {
    const auto& [textures, arguments] = stage;
    const auto absent_texture = [&](std::size_t slot) { return used.textures[slot]; };
    auto missing = used.buffers;
    std::ranges::for_each(arguments, [&](const Argument& argument) { missing.reset(argument.slot); });
    std::ranges::for_each(std::views::iota(textures.size(), texture_slots) | std::views::filter(absent_texture), [&](std::size_t slot) { into.image(slot, nil); });
    std::ranges::for_each(std::views::indices(textures.size()), [&](std::size_t slot) { into.image(slot, textures[slot]); });
    std::ranges::for_each(std::views::indices(buffer_slots) | std::views::filter([&](std::size_t slot) { return missing[slot]; }), [&](std::size_t slot) { into.memory(slot, nil, 0U); });
    return data::outcomes::each(arguments, [&](const Argument& argument) {
        const auto place = [&](const Range& range) { into.memory(argument.slot, range.buffer, range.offset + range.stride * first); };
        return argument.value.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
            [&](const Range& range) -> std::expected<void, Failure> {
                place(range);
                return {};
            },
            [&](const std::vector<std::byte>& record) { return stored(frame, record).transform(place); },
            [&](id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
                into.structure(argument.slot, structure);
                return {};
            }
        });
    });
}

auto reach(const Pass& pass, std::invocable<id<MTLAllocation>, MTLResourceUsage> auto use) -> void {
    std::ranges::for_each(pass.reached, [&](id<MTLAllocation> held) { std::invoke(use, held, MTLResourceUsageRead); });
    std::ranges::for_each(pass.written, [&](id<MTLAllocation> held) { std::invoke(use, held, MTLResourceUsageRead | MTLResourceUsageWrite); });
}

// --- [STEPS]

auto moved(Command_slot& frame, const Transfer& transfer, std::span<const Storage> accesses, NSRange part) -> std::expected<void, Failure> {
    frame.order(accesses);
    return frame.into.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](Latest& model) -> std::expected<void, Failure> {
            transfer.encode(model.encoder, part);
            return {};
        },
        [&](Earlier& model) { return copying(frame, model).transform([&](id<MTLBlitCommandEncoder> encoder) { transfer.encode(encoder, part); }); }
    });
}

auto dispatched(
    Command_slot& frame, const Pass& pass, const Slots& slots, id<MTLComputePipelineState> state, simd_ulong3 group, std::span<const Storage> accesses, simd_ulong3 first, simd_ulong3 part, bool fixed)
    -> std::expected<void, Failure> {
    const auto size = metal_size(group);
    const auto written = [&](auto encoder, const auto& into, std::invocable auto open, std::invocable<const Range&> auto count) {
        const auto place = [&] {
            const auto origin = simd_uint(first);
            return stored(frame, std::as_bytes(std::span{&origin, 1UZ})).transform([&](const Range& range) { into.memory(shading_grid_origin_slot, range.buffer, range.offset); });
        };
        return bind(frame, into, slots, Bound_stage{pass}, first.x).and_then([&] { return data::outcomes::require(!slots.buffers[shading_grid_origin_slot], place); }).transform([&] {
            frame.order(accesses);
            frame.retain(state);
            std::invoke(open);
            [encoder setComputePipelineState:state];
            std::ranges::for_each(group_memory(pass), [&](const Group_memory& memory) { [encoder setThreadgroupMemoryLength:memory.bytes atIndex:memory.slot]; });
            pass.counted ? std::invoke(count, *pass.counted) : [encoder dispatchThreads:metal_size(dispatch_threads(group, part, fixed)) threadsPerThreadgroup:size];
        });
    };
    return frame.into.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](Latest& model) {
            const auto encoder = model.encoder;
            const auto table = frame.tables[scheduling_stage_main];
            return written(
                encoder,
                Table{table},
                [&] { [encoder setArgumentTable:table]; },
                [&](const Range& counted) {
                    const auto address = counted.buffer.gpuAddress + counted.offset;
                    counts_groups(pass) ? [encoder dispatchThreadgroupsWithIndirectBuffer:address threadsPerThreadgroup:size] : [encoder dispatchThreadsWithIndirectBuffer:address];
                });
        },
        [&](Earlier& model) {
            return dispatching(frame, model).and_then([&](id<MTLComputeCommandEncoder> encoder) {
                const auto use = [&](id<MTLAllocation> held, MTLResourceUsage usage) {
                    [held conformsToProtocol:@protocol(MTLHeap)] ? [encoder useHeap:static_cast<id<MTLHeap>>(held)] : [encoder useResource:static_cast<id<MTLResource>>(held) usage:usage];
                };
                return written(
                    encoder,
                    Kernel_slots{encoder},
                    [&] { reach(pass, use); },
                    [&](const Range& counted) { [encoder dispatchThreadgroupsWithIndirectBuffer:counted.buffer indirectBufferOffset:counted.offset threadsPerThreadgroup:size]; });
            });
        }
    });
}

auto compute_work(const Pass& pass, const Pipeline& pipeline, id<MTLComputePipelineState> state) -> std::expected<Work, Failure> {
    const auto& slots = pipeline.slots(scheduling_stage_main);
    const auto most = state.maxTotalThreadsPerThreadgroup;
    const auto lanes = state.threadExecutionWidth;
    const auto bounds = state.device.maxThreadsPerThreadgroup;
    const auto stated = grid_dimensions(state.requiredThreadsPerThreadgroup);
    const bool fixed = simd_all(stated > 0U);
    const simd_ulong3 one{1U, 1U, 1U};
    const auto grid = grid_dimensions(pass.grid);
    const Bound_stage bindings{pass};
    const bool strided = std::ranges::any_of(bindings.ranges(), [](const Range& range) static { return range.stride > 0U; });
    const auto reachable = strided ? scheduling_axis_flags_x : slots.buffers[shading_grid_origin_slot] ? scheduling_axis_flags_all : scheduling_axis_flags_none;
    const auto cut = pass.counted ? 0U : unsigned{pass.cut} & unsigned{reachable};
    const auto statically_used = state.staticThreadgroupMemoryLength;
    const bool chosen = pass.group || counts_groups(pass) || slots.scratch || fixed;
    const bool single_simd = !chosen && cut == unsigned{scheduling_axis_flags_all} && pass.memory.empty() && statically_used == 0U && grid.x <= most / grid.y / grid.z;
    const auto flexible = [&] {
        const auto row = std::min({lanes, bounds.width, most});
        const auto width = single_simd ? std::min(row, std::bit_ceil(pass.grid.width)) : row;
        const auto rows = (single_simd ? std::min(lanes, most) : most) / width;
        const auto height = std::clamp(pass.grid.height, 1UZ, std::min(bounds.height, rows));
        return simd_ulong3{width, height, std::clamp(pass.grid.depth, 1UZ, std::min(bounds.depth, rows / height))};
    };
    const auto wanted = fixed                                     ? stated
                        : pass.unit == scheduling_unit_simdgroups ? simd_ulong3{lanes, 1U, 1U}
                        : pass.group                              ? grid_dimensions(*pass.group)
                        : counts_groups(pass)                     ? simd_ulong3{std::min(most, bounds.width), 1U, 1U}
                                                                  : flexible();
    const bool allowed = simd_all(wanted > 0U) && simd_all(wanted <= grid_dimensions(bounds)) && wanted.x <= most / wanted.y / wanted.z
                         && (!fixed || !pass.group || counts_groups(pass) || simd_equal(wanted, grid_dimensions(*pass.group)))
                         && (pass.unit != scheduling_unit_simdgroups || wanted.x * wanted.y * wanted.z == lanes);
    const auto scale = counts_groups(pass) ? wanted : one;
    const simd_ulong3 counted = grid * scale;
    const auto extent = pass.counted ? simd_max(counted, one) : counted;
    const auto origin = grid_dimensions(pass.origin);
    const auto biggest = std::numeric_limits<std::uint32_t>::max();
    const bool fits = allowed && simd_all(grid <= biggest / scale) && simd_all(extent <= biggest) && simd_all(origin <= biggest) && simd_all(extent - 1U <= biggest - origin);
    const auto memory = state.device.maxThreadgroupMemoryLength;
    const auto needed = std::ranges::fold_left(group_memory(pass), 0UZ, [](std::size_t held, const Group_memory& group) static { return std::saturating_add(held, group.bytes); });
    const auto amount = [wanted, lanes, fixed, weight = pass.weight](simd_ulong3 part) { return dispatch_work(wanted, dispatch_threads(wanted, part, fixed), lanes, weight); };
    const bool scratch = (!slots.scratch || needed > 0U) && needed <= memory - std::min(memory, statically_used);
    return valid({{.holds = allowed, .reason = "requests a group outside the pipeline's dimensions"},
                     {.holds = fits, .reason = "exceeds the kernel's coordinate range"},
                     {.holds = fits_indirect(pass), .reason = "the indirect dispatch arguments need an aligned range inside the buffer"},
                     {.holds = bindings.slotted(shading_grid_origin_slot), .reason = "exceeds the argument slots available to the kernel"},
                     {.holds = fits && bindings.fits(origin.x + extent.x), .reason = "the requested range falls outside the bound Metal buffer"},
                     {.holds = reachable != scheduling_axis_flags_none || simd_all(origin == 0U), .reason = "has no grid origin binding"},
                     {.holds = scratch, .reason = "requires threadgroup memory within what the device offers"},
                     {.holds = allowed && pass.weight >= 0.0 && std::isfinite(amount(extent)), .reason = "requires a finite nonnegative workload"}})
        .transform_error(
            [&](const Failure& cause) { return Failure{.cause = cause.cause, .message = std::format("'{}' in groups of {} {}", pass.kernel.name, format_dimensions(wanted), cause.message)}; })
        .transform([&] {
            const simd_ulong3 axes{cut & 1U, (cut >> 1U) & 1U, (cut >> 2U) & 1U};
            const auto along = [&](simd_ulong3 sides) -> simd_ulong3 { return sides * axes + extent * (1U - axes); };
            const auto grain = along(wanted);
            std::vector<Storage> accesses{};
            collect(accesses, pass, pipeline);
            return Work{
                .extent = extent,
                .grain = grain,
                .finest = chosen || single_simd ? grain : along(simd_ulong3{lanes, 1U, 1U}),
                .amount = amount,
                .encode =
                    [wanted, fixed, slots, state, &pass, origin](Command_slot& frame, std::span<const Storage> touched, simd_ulong3 first, simd_ulong3 part) {
                        return dispatched(frame, pass, slots, state, wanted, touched, origin + first, part, fixed);
                    },
                .accesses = std::move(accesses),
                .timing = pipeline.timing(pass.workload),
                .kernel = pass.kernel.name,
                .tried = true,
                .constrained = simd_any(grain > wanted)
            };
        });
}

auto attach(MTLRenderPassAttachmentDescriptor* into, const Target& target) -> void {
    const bool solid = target.texture.textureType == MTLTextureType3D;
    const bool memoryless = target.texture.storageMode == MTLStorageModeMemoryless;
    into.texture = target.texture;
    into.level = target.level;
    into.slice = solid ? 0U : target.plane;
    into.depthPlane = solid ? target.plane : 0U;
    into.loadAction = target.cleared ? MTLLoadActionClear : memoryless ? MTLLoadActionDontCare : MTLLoadActionLoad;
    into.storeAction = memoryless ? MTLStoreActionDontCare : MTLStoreActionStore;
}

template <std::convertible_to<id> Descriptor>
auto attached(Descriptor pass, const Drawing& drawing) -> Descriptor {
    std::ranges::for_each(std::views::enumerate(drawing.colors), [&](const auto& row) {
        const auto& [index, target] = row;
        MTLRenderPassColorAttachmentDescriptor* const color = pass.colorAttachments[static_cast<NSUInteger>(index)];
        const auto clear = simd_double(target.clear);
        attach(color, target);
        color.clearColor = MTLClearColorMake(clear.x, clear.y, clear.z, clear.w);
    });
    std::ranges::for_each(drawing.depth, [&](const Target& depth) {
        attach(pass.depthAttachment, depth);
        pass.depthAttachment.clearDepth = static_cast<double>(depth.clear.x);
    });
    return pass;
}

auto drawn(Command_slot& frame, const Drawing& drawing, std::span<const std::reference_wrapper<const Pipeline>> pipelines, std::span<const Storage> accesses, simd_ulong3 part)
    -> std::expected<void, Failure> {
    const auto whole = extent_of(drawing);
    const auto written = [&](auto encoder, bool own, auto slots, std::invocable<const Draw&> auto open, std::invocable<const Draw&, const Groups&, const Range&> auto count) {
        const simd_ulong3 first = (whole - part) / 2U;
        const auto size = simd_double(whole);
        const MTLScissorRect clip{.x = first.x, .y = first.y, .width = part.x, .height = part.y};
        const auto local = own ? encoder : nil;
        [local setScissorRect:clip];
        [local setViewport:MTLViewport{.originX = 0.0, .originY = 0.0, .width = size.x, .height = size.y, .znear = 0.0, .zfar = 1.0}];
        const auto active = [&](std::size_t index) { return nonempty(drawing.draws[index].pass); };
        return data::outcomes::each(std::views::indices(drawing.draws.size()) | std::views::filter(active), [&](std::size_t index) {
            const auto& draw = drawing.draws[index];
            const auto& pass = draw.pass;
            const auto& pipeline = pipelines[index].get();
            const auto bound = [&](const auto& row) {
                const auto& [position, bindings] = row;
                const auto stage = static_cast<std::size_t>(position);
                return bind(frame, std::invoke(slots, draw, stage), pipeline.slots(stage), bindings);
            };
            const auto primitive = static_cast<MTLPrimitiveType>(pass.kernel.raster->primitive);
            const auto launch = [&](const Groups& groups) {
                is_mesh(draw) ? [encoder drawMeshThreadgroups:pass.grid threadsPerObjectThreadgroup:groups.object threadsPerMeshThreadgroup:groups.mesh]
                              : [encoder drawPrimitives:primitive vertexStart:pass.origin.width vertexCount:pass.grid.width instanceCount:pass.grid.height baseInstance:pass.origin.height];
            };
            return data::outcomes::each(std::views::enumerate(stages_of(pass, draw.stages)), bound).transform([&] {
                const auto& raster = *pipeline.raster();
                const auto groups = groups_of(draw, raster.pipeline);
                frame.retain(raster.pipeline);
                [frame.resources addObject:raster.depth];
                std::invoke(open, draw);
                [encoder setRenderPipelineState:raster.pipeline];
                [encoder setDepthStencilState:raster.depth];
                std::ranges::for_each(group_memory(pass), [&](const Group_memory& memory) { [encoder setObjectThreadgroupMemoryLength:memory.bytes atIndex:memory.slot]; });
                pass.counted ? std::invoke(count, draw, groups, *pass.counted) : launch(groups);
            });
        });
    };
    const auto render_stage = [](const Draw& draw, std::size_t stage) static {
        return std::array{MTLRenderStageFragment, is_mesh(draw) ? MTLRenderStageMesh : MTLRenderStageVertex, MTLRenderStageObject}[stage];
    };
    const auto latest = [&](id<MTL4RenderCommandEncoder> encoder, bool own) {
        const auto slots = [&](const Draw&, std::size_t stage) { return Table{frame.tables[stage]}; };
        const auto open = [&](const Draw& draw) {
            std::ranges::for_each(std::views::indices(frame.tables.size()), [&](std::size_t stage) { [encoder setArgumentTable:frame.tables[stage] atStages:render_stage(draw, stage)]; });
        };
        const auto count = [&](const Draw& draw, const Groups& groups, const Range& counted) {
            const auto address = counted.buffer.gpuAddress + counted.offset;
            is_mesh(draw) ? [encoder drawMeshThreadgroupsWithIndirectBuffer:address threadsPerObjectThreadgroup:groups.object threadsPerMeshThreadgroup:groups.mesh]
                          : [encoder drawPrimitives:static_cast<MTLPrimitiveType>(draw.pass.kernel.raster->primitive) indirectBuffer:address];
        };
        return written(encoder, own, slots, open, count);
    };
    const auto earlier = [&](id<MTLRenderCommandEncoder> encoder, bool own) {
        const auto slots = [&](const Draw& draw, std::size_t stage) { return Draw_slots{.encoder = encoder, .stage = render_stage(draw, stage)}; };
        const auto open = [&](const Draw& draw) {
            const auto stages = is_mesh(draw) ? MTLRenderStageObject | MTLRenderStageMesh | MTLRenderStageFragment : MTLRenderStageVertex | MTLRenderStageFragment;
            reach(draw.pass, [&](id<MTLAllocation> held, MTLResourceUsage usage) {
                [held conformsToProtocol:@protocol(MTLHeap)] ? [encoder useHeap:static_cast<id<MTLHeap>>(held) stages:stages]
                                                             : [encoder useResource:static_cast<id<MTLResource>>(held) usage:usage stages:stages];
            });
        };
        const auto count = [&](const Draw& draw, const Groups& groups, const Range& counted) {
            is_mesh(draw)
                ? [encoder drawMeshThreadgroupsWithIndirectBuffer:counted.buffer indirectBufferOffset:counted.offset threadsPerObjectThreadgroup:groups.object threadsPerMeshThreadgroup:groups.mesh]
                : [encoder drawPrimitives:static_cast<MTLPrimitiveType>(draw.pass.kernel.raster->primitive) indirectBuffer:counted.buffer indirectBufferOffset:counted.offset];
        };
        return written(encoder, own, slots, open, count);
    };
    const auto owned = [](auto encoder, auto encode) static {
        return required<decltype(encoder)>(encoder, nil, "the command buffer opened no encoder").and_then([&](auto opened) -> std::expected<void, Failure> {
            std::expected<void, Failure> outcome = std::invoke(encode, opened, true);
            [opened endEncoding];
            return outcome;
        });
    };
    return frame.into.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](Latest& model) {
            const auto lent = [&] {
                frame.order(accesses);
                const bool sparse = std::ranges::any_of(accesses, [](const Storage& storage) static { return storage.pages != nil; });
                [sparse ? model.pass : nil barrierAfterQueueStages:MTLStageResourceState beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionResourceAlias];
                return latest(model.pass, false);
            };
            return model.pass != nil
                       ? lent()
                       : leave(frame, model, accesses, nil, [&] { return owned([model.commands renderCommandEncoderWithDescriptor:attached([MTL4RenderPassDescriptor new], drawing)], latest); });
        },
        [&](Earlier& model) {
            frame.order(accesses);
            const auto own = [&] {
                close(frame, model);
                MTLRenderPassDescriptor* const descriptor = attached([MTLRenderPassDescriptor renderPassDescriptor], drawing);
                MTLRenderPassSampleBufferAttachmentDescriptor* const samples = descriptor.sampleBufferAttachments[0];
                const bool begun = std::exchange(model.begun, true);
                samples.sampleBuffer = frame.span ? model.samples : nil;
                samples.startOfVertexSampleIndex = begun ? MTLCounterDontSample : frame.span.value_or(MTLCounterDontSample);
                samples.endOfVertexSampleIndex = MTLCounterDontSample;
                samples.startOfFragmentSampleIndex = MTLCounterDontSample;
                samples.endOfFragmentSampleIndex = frame.span.transform([](NSUInteger first) static { return first + 1U; }).value_or(MTLCounterDontSample);
                return owned([model.commands renderCommandEncoderWithDescriptor:descriptor], [&](id<MTLRenderCommandEncoder> encoder, bool holds) {
                    const auto starts = std::ranges::any_of(drawing.draws, is_mesh) ? MTLRenderStageObject | MTLRenderStageMesh | MTLRenderStageVertex : MTLRenderStageVertex;
                    const auto fences = filled(frame.fence);
                    std::ranges::for_each(fences, [&](id<MTLFence> held) { [begun || model.continued ? encoder : nil waitForFence:held beforeStages:starts]; });
                    const auto outcome = earlier(encoder, holds);
                    std::ranges::for_each(fences, [&](id<MTLFence> held) { [encoder updateFence:held afterStages:MTLRenderStageFragment]; });
                    return outcome;
                });
            };
            return model.commands != nil ? own() : earlier(static_cast<id<MTLRenderCommandEncoder>>(model.encoder), false);
        }
    });
}

// --- [COSTS]

auto drawn_work(const Drawing& drawing, simd_ulong3 part) -> double {
    const auto pixels = static_cast<double>(part.x) * static_cast<double>(part.y);
    const auto works = drawing.draws | std::views::transform([pixels](const Draw& draw) {
        const auto& [across, down, deep] = draw.pass.grid;
        return (draw.pass.weight > 0.0 ? draw.pass.weight : 1.0) * (pixels + static_cast<double>(across) * static_cast<double>(down) * static_cast<double>(deep));
    });
    return std::ranges::fold_left(works, 0.0, std::plus{});
}

auto awaited(std::string_view kernel = {}) -> Work { return {.timing = std::make_shared<Timing>(), .kernel = kernel, .tried = true}; }

// --- [ENCODER_CAPABILITIES]

auto earlier_takes(const Step& step) -> bool {
    return step.visit<bool>(data::outcomes::Overloaded{
        [](const Pass& pass) static { return !pass.counted || counts_groups(pass); },
        [](const Drawing& drawing) static {
            return std::ranges::none_of(
                drawing.draws, [](const Draw& draw) static { return has_structures(draw.stages.back()) || (draw.pass.kernel.raster && is_mesh(draw) && has_structures(draw.stages.front())); });
        },
        [](const data::outcomes::One_of<Fill, Copy, Command, Framework, Mapping> auto&) static { return true; }
    });
}

template <typename Model, auto Field, typename... Kinds>
auto lending(Protocol* kind) -> Lending {
    const auto takes = [](const Step& step) static {
        return step.visit<bool>([]<typename Kind>(const Kind&) static { return data::outcomes::One_of<Kind, Kinds...>; }) && (std::same_as<Model, Latest> || earlier_takes(step));
    };
    const auto enter = [](id<NSObject> commands) static -> Commands {
        Model model{};
        model.*Field = static_cast<std::remove_cvref_t<decltype(model.*Field)>>(commands);
        return model;
    };
    return {.kind = kind, .takes = takes, .enter = enter};
}

}

// --- [TIMING]

auto Workloads::add(const std::shared_ptr<Timing>& timing, double work, double expected) -> void {
    std::ranges::for_each(data::outcomes::borrowed(timing.get()), [&](const Timing&) {
        auto& entry = entries[timing];
        entry = {.work = entry.work + work, .predicted = entry.predicted + expected, .largest = std::fmax(entry.largest, work), .dispatches = entry.dispatches + 1U};
        predicted += expected;
    });
}

auto Workloads::learn(double elapsed, bool trial) const -> void {
    const bool priced = predicted > 0.0 && std::isfinite(predicted);
    const auto whole = priced ? predicted : std::ranges::fold_left(entries | std::views::values | std::views::transform(&Entry::work), 0.0, std::plus{});
    std::ranges::for_each(entries, [&](const auto& entry) {
        const auto& [timing, workload] = entry;
        const auto count = static_cast<double>(workload.dispatches);
        const bool alone = entries.size() == 1U && workload.dispatches == 1U;
        const auto amount = workload.work / count;
        const auto share = whole > 0.0 ? (priced ? workload.predicted : workload.work) / whole : 0.0;
        const auto taken = elapsed * share / count;
        timing->update(trial, [&](const scheduling_cost& prior) {
            const auto adjusted = [&] {
                const auto measured = scheduling_cost_scale(prior, 1.0, workload.largest);
                const auto change = taken / scheduling_cost_estimate(measured, amount);
                return scheduling_cost_scale(measured, change < 1.0 ? std::midpoint(change, 1.0) : change, workload.largest);
            };
            return alone || !known(prior) ? scheduling_cost_observe(prior, amount, taken) : priced && share > 0.0 ? adjusted() : prior;
        });
    });
}

// --- [SPARSE_TEXTURES]

auto Mapping::pages_of(id<MTLAllocation> allocation) -> id<MTLHeap> _Nullable { return static_cast<id<MTLHeap>>(objc_getAssociatedObject(allocation, @selector(placementSparsePageSize))); }

extern "C" auto scheduling_placement_heap(id<MTLTexture> texture) noexcept -> id<MTLHeap> _Nullable { return texture.isSparse ? Mapping::pages_of(Placement::of(texture).root) : nil; }

auto Mapping::open(const Memory& memory, const Shape& shape, std::span<const scheduling_region> boxes) -> std::expected<Mapping, Failure> {
    const auto device = memory.device;
    const auto descriptor = describe(shape, MTLResourceStorageModePrivate);
    const auto dimensions = [&](MTLSparsePageSize page) {
        const auto tile = [device sparseTileSizeWithTextureType:descriptor.textureType pixelFormat:descriptor.pixelFormat sampleCount:descriptor.sampleCount sparsePageSize:page];
        return std::array{tile.width, tile.height, tile.depth};
    };
    const auto covers = [&](MTLSparsePageSize page) {
        const auto tile = dimensions(page);
        return !std::ranges::contains(tile, 0UZ) && std::ranges::all_of(boxes, [&](const scheduling_region& box) {
            return std::ranges::all_of(std::views::zip(box.origin, box.extent, tile), [](const auto& axis) static {
                const auto& [first, extent, side] = axis;
                return first % side == 0U && extent % side == 0U;
            });
        });
    };
    constexpr std::array larger{MTLSparsePageSize256, MTLSparsePageSize64};
    const auto page = data::outcomes::find(larger, covers).value_or(MTLSparsePageSize16);
    descriptor.placementSparsePageSize = page;
    const auto tile = dimensions(page);
    const auto bytes = [device sparseTileSizeInBytesForSparsePageSize:page];
    std::vector<MTL4UpdateSparseTextureMappingOperation> tiles{};
    const auto append = [&](std::size_t x, std::size_t y, std::size_t z, std::size_t width, std::size_t offset) {
        auto& operation = tiles.emplace_back();
        operation.mode = MTLSparseTextureMappingModeMap;
        operation.textureRegion = MTLRegionMake3D(x, y, z, width, 1U, 1U);
        operation.heapOffset = offset;
    };
    const auto count = tile_rows(boxes, tile, append);
    std::size_t size{};
    return valid({{.holds = !std::ranges::contains(tile, 0UZ) && bytes != 0U, .cause = Cause::unsupported, .reason = "the device has no tiles of this shape and format"},
                     {.holds = count != 0U && !__builtin_mul_overflow(count, bytes, &size), .cause = Cause::out_of_memory, .reason = "the pages of a sparse volume exceed the memory left"}})
        .and_then([&] { return required([device newTextureWithDescriptor:descriptor], "a placement sparse volume"); })
        .and_then([&](id<MTLTexture> texture) {
            auto pages = [MTLHeapDescriptor new];
            pages.type = MTLHeapTypePlacement;
            pages.storageMode = MTLStorageModePrivate;
            pages.maxCompatiblePlacementSparsePageSize = page;
            pages.size = size;
            return memory.allocate<id<MTLHeap>>(size, [&] { return [device newHeapWithDescriptor:pages]; }).transform([&](id<MTLHeap> heap) {
                objc_setAssociatedObject(texture, @selector(placementSparsePageSize), heap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return Mapping{.texture = texture, .heap = heap, .tiles = std::move(tiles)};
            });
        });
}

// --- [RESOURCE_HAZARDS]

auto History::follow(std::span<const Storage> accesses) -> std::optional<MTL4VisibilityOptions> {
    const auto needed = std::ranges::fold_left(accesses, MTL4VisibilityOptions{}, [&](MTL4VisibilityOptions found, const Storage& later) {
        const auto visibility = [&](const Storage& prior) -> MTL4VisibilityOptions {
            const bool shared = prior.root == later.root;
            const bool dependent = prior.step != later.step && (prior.written || later.written) && !(shared && prior.ordered) && prior.overlaps(later);
            return dependent ? (shared ? MTL4VisibilityOptionDevice : every_write) : MTL4VisibilityOptions{};
        };
        return found == every_write ? found : std::ranges::fold_left(touched | std::views::transform(visibility), found, std::bit_or<MTL4VisibilityOptions>{});
    });
    std::erase_if(touched, [&](const Storage& prior) { return needed == every_write || (needed == MTL4VisibilityOptionDevice && !prior.written); });
    std::ranges::for_each(touched, [&](Storage& prior) { prior.ordered = prior.ordered || needed == MTL4VisibilityOptionDevice; });
    std::ranges::for_each(accesses, [&](const Storage& access) {
        std::erase_if(touched, [&](const Storage& prior) { return prior.ordered && access.written && prior.root == access.root; });
        const bool known = std::ranges::any_of(touched, [&](const Storage& prior) { return !prior.ordered && prior.root == access.root && (prior.written || !access.written); });
        touched.insert(touched.end(), known ? 0U : 1U, access);
    });
    return needed != MTL4VisibilityOptions{} ? std::optional{needed} : std::nullopt;
}

// --- [COMMAND_SLOTS]

auto Command_slot::open(const Memory& memory) -> std::expected<std::unique_ptr<Command_slot>, Failure> {
    const auto device = memory.device;
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    slots.initializeBindings = YES;
    NSError* error = nil;
    const id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
    const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    const auto open_tables = [&] {
        auto slot = std::make_unique<Command_slot>(Command_slot{.memory = memory, .allocator = allocator, .resident = resident, .tables = {}});
        return data::outcomes::each(slot->tables, [&](auto& table) -> std::expected<void, Failure> {
            table = [device newArgumentTableWithDescriptor:slots error:&error];
            return table != nil ? std::expected<void, Failure>{} : failure(error, "command memory ran out", Cause::out_of_memory);
        }).transform([&] { return std::move(slot); });
    };
    return allocator != nil && resident != nil ? open_tables() : failure(error, "command memory ran out", Cause::out_of_memory);
}

auto Command_slot::begin(Commands given) -> std::expected<void, Failure> {
    into = std::move(given);
    constant_offset = 0U;
    std::ranges::for_each(filled(constants), [&](id<MTLBuffer> held) { retain(held); });
    return into.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](Latest& model) {
            const auto opened = model.pass != nil ? std::expected<void, Failure>{} : scheduling::open(model);
            [model.encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:every_write];
            stamp(*this, model, 0U);
            return opened;
        },
        [](Earlier& model) static -> std::expected<void, Failure> {
            [dispatches(model) memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
            return {};
        }
    });
}

auto Command_slot::end(bool holds) -> void {
    into.visit(data::outcomes::Overloaded{
        [&](Latest& model) {
            const id<MTL4CommandBuffer> buffer = model.buffer();
            [model.encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:every_write];
            stamp(*this, model, 1U);
            close(model, holds);
            [resident commit];
            [buffer useResidencySet:resident];
            model = {};
        },
        [&](Earlier& model) {
            [dispatches(model) memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
            close(*this, model);
            model = {};
        }
    });
}

auto Command_slot::retire() -> void {
    into.visit(data::outcomes::Overloaded{
        [&](Latest& model) {
            close(model, false);
            [model.commands == commands ? commands : nil endCommandBuffer];
        },
        [&](Earlier& model) { close(*this, model); }
    });
    into = Commands{};
    commands = nil;
    [resident removeAllAllocations];
    [resident commit];
    [resources removeAllObjects];
    encodings.clear();
    history.touched.clear();
    plans.clear();
}

auto Command_slot::clear() -> void {
    workloads = {};
    own = {};
    in_flight = {};
    span.reset();
    completed = false;
}

auto Command_slot::retain(id<MTLAllocation> allocation) const -> void {
    [resident addAllocation:allocation];
    [resources addObject:allocation];
}

auto Command_slot::order(std::span<const Storage> accesses) -> void {
    const auto wait = [&](MTL4VisibilityOptions visible) {
        into.visit(data::outcomes::Overloaded{
            [&](Latest& model) { [model.encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:visible]; },
            [&](Earlier& model) { dispatches(model) != nil ? [dispatches(model) memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures] : close(*this, model); }
        });
    };
    std::ranges::for_each(history.follow(accesses), wait);
    std::ranges::for_each(accesses, [&](const Storage& storage) {
        std::ranges::for_each(filled(storage.pages), [&](id<MTLHeap> pages) {
            retain(pages);
            [resources addObject:storage.root];
        });
        const id<MTLResource> root = [storage.root conformsToProtocol:@protocol(MTLResource)] ? static_cast<id<MTLResource>>(storage.root) : nil;
        [root.storageMode != MTLStorageModeMemoryless ? resident : nil addAllocation:storage.allocation];
        [storage.resource != storage.root ? resident : nil addAllocation:storage.resource];
        [resources addObject:storage.resource];
        own.add(storage);
        in_flight.add(storage);
    });
}

// --- [WORK]

auto Work::cost() const -> scheduling_cost { return timing != nullptr ? timing->read(constrained) : scheduling_cost{}; }

auto Work::needs_trial(const scheduling_cost& price) const -> bool { return tried && (!known(price) || (!kernel.empty() && amount(simd_min(extent, least)) > price.proven)); }

auto Work::admitted(double timeout) const -> std::expected<void, Failure> {
    const auto exceeds = [&] {
        const auto price = cost();
        return known(price) && scheduling_cost_estimate(price, amount(simd_min(extent, finest))) > timeout;
    };
    return !kernel.empty() && timeout > 0.0 && exceeds() ? failure(Cause::unsupported, std::format("'{}' cannot be divided to finish before the timeout", kernel)) : std::expected<void, Failure>{};
}

auto Work::record(Command_slot& slot, simd_ulong3 first, simd_ulong3 part) const -> std::expected<void, Failure> {
    const auto needed = [&](const auto& held) { return held != nullptr && (slot.plans.empty() || slot.plans.back() != held); };
    slot.plans.append_range(plan | std::views::filter(needed));
    return encode(slot, accesses, first, part);
}

auto Work::priced() const -> double {
    const auto cost = this->cost();
    const auto whole = amount(extent);
    return known(cost) ? scheduling_cost_estimate(cost, whole) : std::fmax(whole, 1.0) * unmeasured_seconds;
}

auto Work::halves(simd_ulong3 part, bool measured) const -> std::optional<Halves> {
    const auto unit = simd_any(part > grain) || !measured ? grain : finest;
    const simd_ulong3 cuts = (part - 1U) / unit;
    const auto axis = std::ranges::max(std::views::indices(3UZ), {}, [&](std::size_t side) { return cuts[side]; });
    simd_ulong3 step{};
    step[axis] = (cuts[axis] + 1U) / 2U * unit[axis];
    auto near = part;
    near[axis] = step[axis];
    return cuts[axis] > 0U ? std::optional{Halves{.near = near, .far = part - step, .step = step}} : std::nullopt;
}

auto kernels_of(std::span<const Pass> passes) -> std::vector<Kernel> { return passes | std::views::filter(nonempty) | std::views::transform(&Pass::kernel) | std::ranges::to<std::vector>(); }

auto kernels_of(std::span<const Step> steps) -> std::vector<Kernel> {
    std::vector<Kernel> kernels{};
    std::ranges::for_each(steps, [&](const Step& step) {
        step.visit(data::outcomes::Overloaded{
            [&](const Pass& pass) { kernels.append_range(kernels_of(std::span{&pass, 1UZ})); },
            [&](const Drawing& drawing) { kernels.append_range(drawing.draws | std::views::transform([](const Draw& draw) static { return draw.pass.kernel; })); },
            [](const data::outcomes::One_of<Fill, Copy, Command, Framework, Mapping> auto&) static {}
        });
    });
    return kernels;
}

auto work_of(const Pipelines& pipelines, const std::shared_ptr<Timing>&, const Pass& pass) -> std::expected<Work, Failure> {
    const auto compiled = [&](const Pipeline& pipeline) { return pipeline.dispatched().and_then([&](id<MTLComputePipelineState> state) { return compute_work(pass, pipeline, state); }); };
    const bool active = nonempty(pass);
    const auto pipeline = active ? pipelines.known(pass.kernel) : std::nullopt;
    return pipeline ? compiled(*pipeline) : std::expected<Work, Failure>{active ? awaited(pass.kernel.name) : Work{}};
}

auto work_of(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Step& step) -> std::expected<Work, Failure> {
    const auto copied = [&](Transfer transfer) {
        auto touched = std::move(transfer.touched);
        const auto units = transfer.units;
        const auto each_unit = static_cast<double>(transfer.bytes) / static_cast<double>(std::max(units, 1UZ));
        return units == 0U ? Work{}
                           : Work{
                                 .extent = {units, 1U, 1U},
                                 .grain = {1U, 1U, 1U},
                                 .amount = [each_unit](simd_ulong3 part) { return each_unit * static_cast<double>(part.x); },
                                 .encode =
                                     [copy = std::move(transfer)](Command_slot& frame, std::span<const Storage> accesses, simd_ulong3 first, simd_ulong3 part) {
                                         return moved(frame, copy, accesses, NSMakeRange(first.x, part.x));
                                     },
                                 .accesses = std::move(touched),
                                 .timing = transfers
                             };
    };
    const auto lent = [&](const Command& command) -> std::expected<Work, Failure> {
        return Work{
            .amount = [whole = static_cast<double>(command.bytes)](simd_ulong3) { return whole; },
            .encode =
                [&command](Command_slot& frame, std::span<const Storage> accesses, simd_ulong3, simd_ulong3) {
                    return into_latest(frame, [&](Latest& model) -> std::expected<void, Failure> {
                        frame.order(accesses);
                        frame.encodings.emplace_back(std::bind_front(command.encode, model.encoder))();
                        return {};
                    });
                },
            .accesses = {std::from_range, command.touched},
            .timing = command.bytes > 0U ? transfers : nullptr
        };
    };
    const auto apart = [](const Framework& framework) -> std::expected<Work, Failure> {
        return Work{
            .encode =
                [&framework](Command_slot& frame, std::span<const Storage> accesses, simd_ulong3, simd_ulong3) {
                    return into_latest(frame, [&](Latest& model) {
                        return leave(frame, model, accesses, framework.fence, [&] { return framework.encode(model.commands).transform([&](id<NSObject> held) { [frame.resources addObject:held]; }); });
                    });
                },
            .accesses = {std::from_range, framework.touched}
        };
    };
    const auto mapped = [&](const Mapping& mapping) -> std::expected<Work, Failure> {
        const auto update = [mapping, plan = step.plan](
                                id<MTL4CommandQueue> queue) { [queue updateTextureMappings:mapping.texture heap:mapping.heap operations:mapping.tiles.data() count:mapping.tiles.size()]; };
        return Work{.enqueue = mapping.tiles.empty() ? std::function<void(id<MTL4CommandQueue>)>{} : update};
    };
    const auto drawing_work = [&](const Drawing& drawing) {
        return valid_drawing(drawing).transform([&] {
            auto selected = drawing.draws
                            | std::views::transform([&](const Draw& draw) { return pipelines.known(draw.pass.kernel); })
                            | std::views::join
                            | std::ranges::to<std::vector<std::reference_wrapper<const Pipeline>>>();
            const auto timed = [&] {
                std::vector<Storage> accessed{};
                std::set<std::uint64_t> states{};
                std::ranges::for_each(std::views::zip(drawing.draws, selected), [&](const auto& row) {
                    const auto& [draw, pipeline] = row;
                    collect(accessed, draw.pass, pipeline.get(), draw.stages);
                    states.insert(std::bit_cast<std::uintptr_t>((__bridge const void*)pipeline.get().raster()->pipeline));
                });
                std::ranges::for_each(
                    std::views::concat(drawing.colors, drawing.depth), [&](const Target& target) { accessed.append_range(filled(target.texture) | std::views::transform(overwritten)); });
                const auto digest = std::ranges::fold_left(states, Digest{}, [](Digest held, std::uint64_t state) static { return held.add(state); });
                const auto timing = selected.front().get().timing(digest.value());
                return Work{
                    .extent = extent_of(drawing),
                    .least = {64U, 64U, 1U},
                    .amount = [&drawing](simd_ulong3 part) { return drawn_work(drawing, part); },
                    .encode = [&drawing, compiled = std::move(selected)](
                                  Command_slot& frame, std::span<const Storage> accesses, simd_ulong3, simd_ulong3 part) { return drawn(frame, drawing, compiled, accesses, part); },
                    .accesses = std::move(accessed),
                    .timing = timing,
                    .tried = true
                };
            };
            return selected.size() == drawing.draws.size() ? timed() : awaited();
        });
    };
    return step
        .visit<std::expected<Work, Failure>>(data::outcomes::Overloaded{
            [&](const Pass& pass) { return work_of(pipelines, transfers, pass); },
            [&](const data::outcomes::One_of<Fill, Copy> auto& transfer) { return transfer_of(transfer).transform(copied); },
            lent,
            apart,
            mapped,
            drawing_work
        })
        .transform([&](Work work) {
            work.plan.emplace(step.plan);
            return work;
        });
}

auto demand(std::span<const Work> works) -> Demand {
    auto needed = std::ranges::fold_left(works, Demand{}, [](const Demand& held, const Work& work) static {
        const auto price = work.cost();
        const auto seconds = [&](simd_ulong3 part) { return known(price) ? scheduling_cost_estimate(price, work.amount(part)) : 0.0; };
        return Demand{
            .seconds = held.seconds + seconds(work.extent),
            .indivisible = std::fmax(held.indivisible, seconds(simd_min(work.extent, work.finest))),
            .unmeasured = held.unmeasured + (work.needs_trial(price) ? 1U : 0U),
            .constrained = held.constrained || work.constrained
        };
    });
    Residents together{};
    std::ranges::for_each(works, [&](const Work& work) {
        std::ranges::for_each(work.accesses, [&](const Storage& storage) { together.add(storage); });
        needed.largest = std::max(needed.largest, Residents{}.with(work.accesses));
    });
    needed.together = together.bytes;
    return needed;
}

// --- [LENDING]

auto Lending::open(id<NSObject> commands, id<MTLDevice> device) const -> std::expected<Commands, Failure> {
    const auto opened = [&] {
        auto into = enter(commands);
        const bool usable = into.visit<bool>(data::outcomes::Overloaded{
            [&](const Latest& model) { return model.buffer().device == device; },
            [&](const Earlier& model) { return model.commands != nil ? model.commands.device == device && model.commands.status <= MTLCommandBufferStatusEnqueued : model.encoder.device == device; }
        });
        return valid({{.holds = usable, .reason = "lent commands are still open for encoding, on the device of the queue"}}).transform([&] { return std::move(into); });
    };
    return valid({{.holds = static_cast<bool>([commands conformsToProtocol:kind]), .reason = "the caller must continue with the same kind of commands"}}).and_then(opened);
}

auto lent(id<NSObject> commands, std::span<const Step> steps) -> std::expected<Lending, Failure> {
    [[clang::no_destroy]] static const std::array lendings {
        lending<Latest, &Latest::commands, Pass, Fill, Copy, Command, Framework, Drawing>(@protocol(MTL4CommandBuffer)),
            lending<Latest, &Latest::encoder, Pass, Fill, Copy, Command>(@protocol(MTL4ComputeCommandEncoder)), lending<Latest, &Latest::pass, Drawing>(@protocol(MTL4RenderCommandEncoder)),
            lending<Earlier, &Earlier::commands, Pass, Fill, Copy, Drawing>(@protocol(MTLCommandBuffer)), lending<Earlier, &Earlier::encoder, Pass>(@protocol(MTLComputeCommandEncoder)),
            lending<Earlier, &Earlier::encoder, Drawing>(@protocol(MTLRenderCommandEncoder))
    };
    const auto* const found = std::ranges::find_if(lendings, [&](const Lending& lending) -> bool { return [commands conformsToProtocol:lending.kind]; });
    const bool known = found != lendings.end();
    const bool taken = known && std::ranges::all_of(steps, found->takes);
    return valid({{.holds = known, .reason = "commands are a command buffer, a compute encoder or a render encoder"},
                     {.holds = taken, .cause = Cause::unsupported, .reason = "a step needs commands of another kind than the caller lent"}})
        .transform([&] { return *found; });
}

auto fitted(std::span<const Step> steps, const scheduling_attachments& pass, bool earlier) -> std::vector<Step> {
    const auto targets = std::span{pass.color_formats}
                         | std::views::transform([](std::uint32_t format) static { return Color_target{.format = static_cast<MTLPixelFormat>(format), .written = false}; })
                         | std::ranges::to<std::vector>();
    const auto depth = static_cast<MTLPixelFormat>(pass.depth_format);
    const auto refit = [&](Raster& raster) {
        const auto first = raster.targets.empty() ? targets.front() : raster.targets.front();
        raster.targets = targets;
        raster.targets.front() = {.format = targets.front().format, .blend = first.blend, .written = first.written};
        raster.comparison = depth == MTLPixelFormatInvalid ? scheduling_comparison_always : raster.comparison;
        raster.deepens = depth != MTLPixelFormatInvalid && raster.deepens;
        raster.samples = std::max(pass.sample_count, 1U);
        raster.earlier = earlier ? std::optional{std::array{depth, static_cast<MTLPixelFormat>(pass.stencil_format)}} : std::nullopt;
    };
    return steps | std::views::transform([&](Step step) {
        std::ranges::for_each(data::outcomes::alternative<Drawing>(step), [&](Drawing& drawing) {
            drawing.colors.clear();
            drawing.depth.reset();
            std::ranges::for_each(drawing.draws, [&](Draw& draw) { std::ranges::for_each(draw.pass.kernel.raster, refit); });
        });
        return step;
    }) | std::ranges::to<std::vector>();
}

}

#pragma clang assume_nonnull end
