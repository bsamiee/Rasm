#include "metal/compute.hpp"

#include <stdckdint.h>

#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <format>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include <utility>
#include <variant>

#include "graphics/imaging/pixel_format.h"

namespace test::metal {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Timestamp_span {
    std::string label;
    NSUInteger start_index;
    NSUInteger end_index;
};

struct Timeline {
    id<MTL4CounterHeap> heap;
    Commit_mode mode;
    std::vector<Timestamp_span> spans{};
    NSUInteger used{};
};

struct Render_mark {
    MTLRenderStages stage;
    std::string_view suffix;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array ranked_families{
    MTLGPUFamilyApple1,
    MTLGPUFamilyApple2,
    MTLGPUFamilyApple3,
    MTLGPUFamilyApple4,
    MTLGPUFamilyApple5,
    MTLGPUFamilyApple6,
    MTLGPUFamilyApple7,
    MTLGPUFamilyApple8,
    MTLGPUFamilyApple9,
    MTLGPUFamilyApple10,
    MTLGPUFamilyApple11,
    MTLGPUFamilyMetal3,
    MTLGPUFamilyMetal4
};

constexpr NSUInteger buffer_slots = 31U;
constexpr NSUInteger texture_slots = 128U;
constexpr NSUInteger threadgroup_memory_slots = 31U;
constexpr NSUInteger texture_array_limit = 2048U;
constexpr std::size_t ring_depth = 3U;
constexpr std::chrono::seconds completion_timeout{30};
constexpr MTLStages compute_stages = MTLStageDispatch | MTLStageBlit;
constexpr MTLStages render_stages = MTLStageVertex | MTLStageFragment;

constexpr std::array pass_marks{Render_mark{.stage = MTLRenderStageFragment, .suffix = ""}};
constexpr std::array stage_marks{Render_mark{.stage = MTLRenderStageVertex, .suffix = "_vertex"}, Render_mark{.stage = MTLRenderStageFragment, .suffix = "_fragment"}};

}

// --- [MODELS] --------------------------------------------------------------------------

struct Gpu_commit::Report {
    std::mutex lock{};
    std::condition_variable landed{};
    std::optional<std::expected<Commit_timing, Compute_error>> outcome{};
    std::optional<Residency_scope> residency{};
    std::vector<id> retained_objects{};

    auto settled() -> bool {
        std::unique_lock held{lock};
        return landed.wait_for(held, completion_timeout, [this] { return outcome.has_value(); });
    }
};

struct Compute_harness::State {
    id<MTLDevice> _Nonnull device;
    id<MTL4CommandQueue> _Nonnull queue;
    id<MTLLibrary> _Nonnull library;
    id<MTL4Compiler> _Nonnull compiler;
    id<MTL4ArgumentTable> _Nonnull compute_table;
    id<MTL4ArgumentTable> _Nonnull vertex_table;
    id<MTL4ArgumentTable> _Nonnull fragment_table;
    std::array<id<MTL4CommandAllocator>, ring_depth> allocators;
    std::array<id<MTL4CommandBuffer>, ring_depth> commands;
    id<MTLSharedEvent> _Nonnull written;
    std::array<id<MTL4CounterHeap>, ring_depth> counter_heaps{};
    std::array<std::shared_ptr<Gpu_commit::Report>, ring_depth> reports{};
    std::size_t submitted{};
    std::mutex encoding{};
    std::mutex compilation{};
    std::map<std::string, id<MTLComputePipelineState>, std::less<>> pipelines{};
    std::map<std::string, id<MTLRenderPipelineState>, std::less<>> render_pipelines{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto family_rank(id<MTLDevice> _Nullable device) -> std::ptrdiff_t {
    return std::ranges::count_if(ranked_families, [device](MTLGPUFamily family) { return [device supportsFamily:family]; });
}

auto nonempty(MTLSize size) -> bool { return size.width != 0 && size.height != 0 && size.depth != 0; }

auto dispatch_extent_fits(MTLSize grid, MTLSize group) -> bool {
    constexpr auto limit = std::numeric_limits<std::uint32_t>::max();
    return grid.width <= limit / group.width && grid.height <= limit / group.height && grid.depth <= limit / group.depth;
}

auto valid_group(MTLSize size, MTLSize limit, NSUInteger max_threads) -> bool {
    NSUInteger area{};
    NSUInteger volume{};
    return nonempty(size) && size.width <= limit.width && size.height <= limit.height && size.depth <= limit.depth && !ckd_mul(&area, size.width, size.height) && !ckd_mul(&volume, area, size.depth)
           && volume <= max_threads;
}

auto load_library(id<MTLDevice> _Nonnull device, const std::filesystem::path& library_path) -> std::expected<id<MTLLibrary>, Compute_error> {
    return require(!library_path.empty(), Compute_failure::library, "Missing metallib path").and_then([device, &library_path] {
        NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:library_path.c_str() isDirectory:NO relativeToURL:nil];
        NSError* error = nil;
        const auto library = [device newLibraryWithURL:url error:&error];
        return present(library, Compute_failure::library, library_path.string(), error);
    });
}

auto resolve_group(MTLSize grid, id<MTLDevice> _Nonnull device, id<MTLComputePipelineState> _Nonnull pipeline, std::optional<MTLSize> threadgroup) -> std::expected<MTLSize, Compute_error> {
    const MTLSize limit = device.maxThreadsPerThreadgroup;
    const NSUInteger max_threads = pipeline.maxTotalThreadsPerThreadgroup;
    const auto default_group = [&] {
        const NSUInteger width = std::min({grid.width, pipeline.threadExecutionWidth, limit.width, max_threads});
        const NSUInteger available = width == 0U ? 0U : max_threads / width;
        const NSUInteger height = std::min({grid.height, limit.height, available});
        return MTLSizeMake(width, height, height == 0U ? 0U : std::min({grid.depth, limit.depth, available / height}));
    };
    const MTLSize group = threadgroup ? *threadgroup : default_group();
    return require(valid_group(group, limit, max_threads), Compute_failure::grid, "Threadgroup exceeds pipeline or device limits").transform([group] { return group; });
}

auto valid_buffers(id<MTLDevice> _Nonnull device, std::span<const Buffer_binding> buffers) -> bool {
    return std::ranges::all_of(buffers, [&](const Buffer_binding& binding) {
        return binding.index < buffer_slots && binding.buffer != nil && binding.buffer.device == device && binding.offset < binding.buffer.length
               && std::ranges::count(buffers, binding.index, &Buffer_binding::index) == 1;
    });
}

auto valid_textures(id<MTLDevice> _Nonnull device, std::span<const Texture_binding> textures) -> bool {
    return std::ranges::all_of(textures, [&](const Texture_binding& binding) {
        return binding.index < texture_slots && binding.texture != nil && binding.texture.device == device && !binding.texture.framebufferOnly
               && binding.texture.storageMode != MTLStorageModeMemoryless && std::ranges::count(textures, binding.index, &Texture_binding::index) == 1;
    });
}

auto valid_memory(std::span<const Threadgroup_memory> memory) -> bool {
    return std::ranges::all_of(memory, [&](const Threadgroup_memory& binding) {
        return binding.index < threadgroup_memory_slots && binding.length != 0U && std::ranges::count(memory, binding.index, &Threadgroup_memory::index) == 1;
    });
}

auto valid_bindings(id<MTLDevice> _Nonnull device, const Dispatch& dispatch) -> bool {
    const bool indirect_ok = std::ranges::all_of(dispatch.indirect_resources, [](id<MTLAllocation> allocation) { return allocation != nil; });
    return valid_buffers(device, dispatch.buffers) && valid_textures(device, dispatch.textures) && valid_memory(dispatch.threadgroup_memory) && indirect_ok;
}

auto disjoint_copy(id<MTLBuffer> _Nonnull source, id<MTLBuffer> _Nonnull destination) -> bool {
    const auto disjoint = [bytes = source.length](std::uint64_t left, std::uint64_t right) { return std::max(left, right) - std::min(left, right) >= bytes; };
    const auto shared_disjoint = [&] {
        const auto from = buffer_span<const std::byte>(source);
        const auto to = buffer_span<const std::byte>(destination);
        return !from.empty() && to.size() >= from.size() && (std::less_equal{}(std::to_address(from.end()), to.data()) || std::less_equal{}(std::to_address(to.first(from.size()).end()), from.data()));
    };
    const auto heap = source.heap;
    return disjoint(source.gpuAddress, destination.gpuAddress) && (heap == nil || heap != destination.heap || heap.type != MTLHeapTypePlacement || disjoint(source.heapOffset, destination.heapOffset))
           && (source.storageMode != MTLStorageModeShared || destination.storageMode != MTLStorageModeShared || shared_disjoint());
}

auto memory_fits(std::span<const Threadgroup_memory> memory, NSUInteger static_bytes, NSUInteger limit) -> bool {
    const auto available = static_bytes <= limit ? std::optional{(limit - static_bytes) / Threadgroup_memory::alignment} : std::nullopt;
    return std::ranges::fold_left(memory, available, [](std::optional<NSUInteger> remaining, const Threadgroup_memory& binding) {
        const auto blocks = binding.blocks();
        return remaining && blocks <= *remaining ? std::optional{*remaining - blocks} : std::nullopt;
    }).has_value();
}

auto depth_format(MTLPixelFormat format) -> bool {
    constexpr std::array formats{MTLPixelFormatDepth16Unorm, MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8};
    return std::ranges::contains(formats, format);
}

auto valid_attachments(id<MTLDevice> _Nonnull device, const Render_pass& render) -> bool {
    const id<MTLTexture> extent = render.colors.empty() ? (render.depth ? render.depth->texture : nil) : render.colors.front().texture;
    const auto compatible = [device, extent](const auto& attachment) {
        const auto texture = attachment.texture;
        const bool memoryless = texture.storageMode == MTLStorageModeMemoryless;
        return texture != nil && texture.device == device && texture.sampleCount == 1U && texture.width == extent.width && texture.height == extent.height
               && (texture.usage == MTLTextureUsageUnknown || (texture.usage & MTLTextureUsageRenderTarget) != 0U)
               && (attachment.load == MTLLoadActionClear || attachment.load == MTLLoadActionDontCare || (attachment.load == MTLLoadActionLoad && !memoryless))
               && (attachment.store == MTLStoreActionDontCare || (attachment.store == MTLStoreActionStore && !memoryless));
    };
    return extent != nil && render.colors.size() <= 8U && std::ranges::all_of(render.colors, [&](const Render_attachment& color) {
        const auto format = color.texture.pixelFormat;
        return compatible(color) && !depth_format(format) && format != MTLPixelFormatStencil8 && format != MTLPixelFormatX32_Stencil8;
    }) && std::ranges::all_of(render.depth, [&](const Depth_attachment& depth) {
        return compatible(depth) && depth_format(depth.texture.pixelFormat) && (depth.load != MTLLoadActionClear || std::isfinite(depth.clear));
    });
}

auto required_bindings(
    NSArray<id<MTLBinding>>* _Nonnull bindings, std::span<const Buffer_binding> buffers, std::span<const Texture_binding> textures, std::span<const Threadgroup_memory> memory, std::string_view entry)
    -> std::expected<void, Compute_error> {
    const auto slots = std::views::indices(bindings.count);
    const auto missing = std::ranges::find_if(slots, [&](NSUInteger at) {
        const id<MTLBinding> binding = bindings[at];
        const auto invalid_buffer = [&] {
            const auto found = std::ranges::find(buffers, binding.index, &Buffer_binding::index);
            const auto layout = static_cast<id<MTLBufferBinding>>(binding);
            return found == buffers.end() || found->offset % std::max(1UL, layout.bufferAlignment) != 0U || found->buffer.length - found->offset < layout.bufferDataSize;
        };
        const auto invalid_texture = [&] {
            const auto found = std::ranges::find(textures, binding.index, &Texture_binding::index);
            const auto layout = static_cast<id<MTLTextureBinding>>(binding);
            return found == textures.end() || found->texture.textureType != layout.textureType || (layout.depthTexture && !depth_format(found->texture.pixelFormat))
                   || (found->texture.usage != MTLTextureUsageUnknown
                       && ((binding.access != MTLBindingAccessWriteOnly && (found->texture.usage & MTLTextureUsageShaderRead) == 0U)
                           || (binding.access != MTLBindingAccessReadOnly && (found->texture.usage & MTLTextureUsageShaderWrite) == 0U)));
        };
        const auto invalid_memory = [&] {
            const auto found = std::ranges::find(memory, binding.index, &Threadgroup_memory::index);
            return found == memory.end() || found->length < static_cast<id<MTLThreadgroupBinding>>(binding).threadgroupMemoryDataSize;
        };
        return binding.used
               && (binding.type == MTLBindingTypeBuffer              ? invalid_buffer()
                   : binding.type == MTLBindingTypeTexture           ? invalid_texture()
                   : binding.type == MTLBindingTypeThreadgroupMemory ? invalid_memory()
                                                                     : binding.argument);
    });
    const id<MTLBinding> refused = missing == slots.end() ? nil : bindings[*missing];
    return refused == nil ? std::expected<void, Compute_error>{}
                          : std::expected<void, Compute_error>{failure(Compute_failure::binding, std::format("{} needs {} at slot {}", entry, refused.name.UTF8String, refused.index))};
}

auto specialized(MTL4LibraryFunctionDescriptor* _Nonnull base, std::span<const Function_constant> constants) -> MTL4FunctionDescriptor* _Nonnull {
    const auto with_values = [&] {
        MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
        std::ranges::for_each(constants, [values](const Function_constant& constant) {
            constant.value.visit([values, &constant]<typename Value>(const Value& value) { [values setConstantValue:&value type:scalar_type<Value>() atIndex:constant.index]; });
        });
        MTL4SpecializedFunctionDescriptor* const function = [MTL4SpecializedFunctionDescriptor new];
        function.functionDescriptor = base;
        function.constantValues = values;
        return function;
    };
    return constants.empty() ? static_cast<MTL4FunctionDescriptor* _Nonnull>(base) : with_values();
}

auto library_function(id<MTLLibrary> _Nonnull library, std::string_view entry) -> std::expected<MTL4LibraryFunctionDescriptor*, Compute_error> {
    return present([library newFunctionWithName:ns_string(entry)], Compute_failure::function, std::format("No Metal function named {}", entry)).transform([&](id<MTLFunction> _Nonnull) {
        MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
        function.name = ns_string(entry);
        function.library = library;
        return function;
    });
}

auto stitching_graph(const Stitched_graph& stitched) -> MTLFunctionStitchingGraph* _Nonnull {
    struct Chain {
        MTLFunctionStitchingFunctionNode* _Nonnull color;
        id<MTLFunctionStitchingNode> _Nonnull record;
    };

    NSMutableArray<MTLFunctionStitchingFunctionNode*>* const nodes = [NSMutableArray new];
    const auto input = [](NSUInteger at) { return [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:at]; };
    const auto call = [nodes](std::string_view name, NSArray<id<MTLFunctionStitchingNode>>* _Nonnull arguments) {
        MTLFunctionStitchingFunctionNode* const node = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(name) arguments:arguments controlDependencies:@[]];
        [nodes addObject:node];
        return node;
    };
    MTLFunctionStitchingInputNode* const position = input(1U);
    MTLFunctionStitchingInputNode* const extent = input(2U);
    MTLFunctionStitchingInputNode* const record = input(3U);
    const auto linked = [&call](const std::string& step, NSArray<id<MTLFunctionStitchingNode>>* _Nonnull arguments, id<MTLFunctionStitchingNode> _Nonnull held) {
        return Chain{.color = call(step, arguments), .record = held};
    };
    const auto last =
        std::ranges::fold_left(stitched.steps | std::views::drop(1U), linked(stitched.steps.front(), @[ input(0U), position, extent, record ], record), [&](Chain held, const std::string& step) {
            const auto advanced = call(stitched.next_step, @[ held.record ]);
            return linked(step, @[ held.color, position, extent, advanced ], advanced);
        });
    return [[MTLFunctionStitchingGraph alloc] initWithFunctionName:ns_string(stitched.function_name) nodes:nodes outputNode:last.color attributes:@[]];
}

auto stitched_function(id<MTLLibrary> _Nonnull library, const Stitched_graph& stitched) -> std::expected<MTL4StitchedFunctionDescriptor*, Compute_error> {
    return require(!stitched.function_name.empty() && !stitched.steps.empty(), Compute_failure::pipeline, "Stitched graph requires a function name and at least one step")
        .and_then([&] {
            const std::vector<std::string> advance(stitched.steps.size() > 1U ? 1UZ : 0UZ, stitched.next_step);
            const auto names = std::array{std::span{stitched.steps}, std::span{advance}} | std::views::join | std::ranges::to<std::set<std::string, std::less<>>>();
            return collected(names | std::views::transform([library](const std::string& name) { return library_function(library, name); }));
        })
        .transform([&](const std::vector<MTL4LibraryFunctionDescriptor*>& linked) {
            NSMutableArray<MTL4FunctionDescriptor*>* const functions = [NSMutableArray arrayWithCapacity:linked.size()];
            std::ranges::for_each(linked, [functions](MTL4LibraryFunctionDescriptor* _Nonnull function) { [functions addObject:function]; });
            MTL4StitchedFunctionDescriptor* const descriptor = [MTL4StitchedFunctionDescriptor new];
            descriptor.functionGraph = stitching_graph(stitched);
            descriptor.functionDescriptors = functions;
            return descriptor;
        });
}

auto reflected() -> MTL4PipelineOptions* _Nonnull {
    MTL4PipelineOptions* const options = [MTL4PipelineOptions new];
    options.shaderReflection = MTL4ShaderReflectionBindingInfo | MTL4ShaderReflectionBufferTypeInfo;
    return options;
}

auto color_target(const Render_draw& draw, std::size_t index) -> Color_target { return index < draw.targets.size() ? draw.targets[index] : Color_target{}; }

template <typename Pipeline, std::invocable Make>
auto cached(std::map<std::string, Pipeline, std::less<>>& held, const std::string& key, Make make) -> std::expected<Pipeline, Compute_error> {
    const auto found = held.find(key);
    return found != held.end() ? std::expected<Pipeline, Compute_error>{found->second} : std::invoke(make).transform([&](Pipeline made) { return held.emplace(key, made).first->second; });
}

auto resolved_spans(const Timeline& timeline, id<MTLDevice> _Nonnull device) -> std::expected<std::vector<Pass_timing>, Compute_error> {
    const auto frequency_hz = static_cast<double>([device queryTimestampFrequency]);
    NSData* const raw = timeline.used == 0U ? nil : [timeline.heap resolveCounterRange:NSMakeRange(0U, timeline.used)];
    const auto entries = std::views::iota(NSUInteger{}, raw.length / sizeof(MTL4TimestampHeapEntry)) | std::views::transform([raw](NSUInteger slot) {
        MTL4TimestampHeapEntry entry{};
        [raw getBytes:&entry range:NSMakeRange(slot * sizeof(entry), sizeof(entry))];
        return entry.timestamp;
    }) | std::ranges::to<std::vector>();
    const auto timestamp = [&entries](NSUInteger slot) { return slot < entries.size() ? entries[slot] : std::uint64_t{}; };
    const auto ticks =
        timeline.spans | std::views::transform([&](const Timestamp_span& span) { return std::pair{timestamp(span.start_index), timestamp(span.end_index)}; }) | std::ranges::to<std::vector>();
    const auto incomplete = std::ranges::find_if(ticks, [](const auto& stamped) { return stamped.first == 0ULL || stamped.second < stamped.first; });
    const auto at = static_cast<std::size_t>(std::ranges::distance(ticks.begin(), incomplete));
    auto unwritten = std::views::enumerate(entries)
                     | std::views::chunk_by([](const auto& left, const auto& right) { return (std::get<1>(left) == 0U) == (std::get<1>(right) == 0U); })
                     | std::views::filter([](const auto& run) { return std::get<1>(run.front()) == 0U; })
                     | std::views::transform([](const auto& run) { return std::pair{std::get<0>(run.front()), std::get<0>(run.back())}; });
    return require(timeline.spans.empty() || frequency_hz > 0.0, Compute_failure::timestamp, "Metal did not report a GPU timestamp frequency")
        .and_then([&] {
            return incomplete == ticks.end() ? std::expected<void, Compute_error>{}
                                             : std::expected<void, Compute_error>{failure(Compute_failure::timestamp,
                                                   std::format("Metal returned an incomplete interval for pass {} of {} ({}): ticks {} to {}; {} of {} resolved entries are zero, at index ranges {}",
                                                       at,
                                                       ticks.size(),
                                                       timeline.spans[at].label,
                                                       incomplete->first,
                                                       incomplete->second,
                                                       std::ranges::count(entries, std::uint64_t{}),
                                                       entries.size(),
                                                       unwritten))};
        })
        .transform([&] {
            return std::views::zip_transform([frequency_hz](const Timestamp_span& span,
                                                 const auto& stamped) { return Pass_timing{.label = span.label, .ns = static_cast<double>(stamped.second - stamped.first) * (1.0e9 / frequency_hz)}; },
                       timeline.spans,
                       ticks)
                   | std::ranges::to<std::vector>();
        });
}

auto attach_colors(MTLRenderPassColorAttachmentDescriptorArray* _Nonnull attachments, std::span<const Render_attachment> colors) -> void {
    std::ranges::for_each(std::views::indices(colors.size()), [attachments, colors](std::size_t at) {
        attachments[at].texture = colors[at].texture;
        attachments[at].loadAction = colors[at].load;
        attachments[at].storeAction = colors[at].store;
        attachments[at].clearColor = colors[at].clear;
    });
}

auto bind_arguments(id<MTL4ArgumentTable> _Nonnull table, std::span<const Buffer_binding> buffers, std::span<const Texture_binding> textures) -> void {
    std::ranges::for_each(buffers, [table](const Buffer_binding& binding) { [table setAddress:binding.buffer.gpuAddress + binding.offset atIndex:binding.index]; });
    std::ranges::for_each(textures, [table](const Texture_binding& binding) { [table setTexture:binding.texture.gpuResourceID atIndex:binding.index]; });
}

template <typename Encoder>
auto launch(Encoder _Nonnull encoder, const Kernel& kernel) -> void {
    [encoder setComputePipelineState:kernel.pipeline];
    std::ranges::for_each(
        kernel.dispatch.threadgroup_memory, [encoder](const Threadgroup_memory& memory) { [encoder setThreadgroupMemoryLength:memory.blocks() * Threadgroup_memory::alignment atIndex:memory.index]; });
    kernel.dispatch.threadgroups ? [encoder dispatchThreadgroups:*kernel.dispatch.threadgroups threadsPerThreadgroup:kernel.group]
                                 : [encoder dispatchThreads:kernel.dispatch.grid threadsPerThreadgroup:kernel.group];
}

template <typename Encoder>
auto launch(Encoder _Nonnull encoder, const Compiled_draw& compiled) -> void {
    const Render_draw& draw = compiled.draw;
    [encoder setRenderPipelineState:compiled.pipeline];
    [encoder setDepthStencilState:draw.depth_stencil_state];
    [encoder drawPrimitives:draw.primitive vertexStart:0U vertexCount:draw.vertex_count instanceCount:draw.instance_count];
}

auto step_label(const std::variant<Kernel, Fill, Copy, Compiled_render>& command) -> std::string_view {
    return command.visit<std::string_view>(Overloaded{
        [](const Kernel& kernel) -> std::string_view { return kernel.dispatch.pass_label.empty() ? kernel.dispatch.entry : kernel.dispatch.pass_label; },
        [](const Fill&) { return std::string_view{"fill"}; },
        [](const Copy&) { return std::string_view{"copy"}; },
        [](const Compiled_render& render) -> std::string_view { return render.label.empty() ? std::string_view{"render"} : render.label; }
    });
}

auto reserved(Timeline& timeline, NSUInteger closing) -> std::optional<NSUInteger> {
    const NSUInteger start = timeline.used;
    const NSUInteger entries = closing == 0U ? 0U : closing + 1U;
    timeline.used += entries;
    return entries == 0U ? std::nullopt : std::optional{start};
}

auto render_marks(Commit_mode mode) -> std::span<const Render_mark> {
    switch (mode) {
    case Commit_mode::unmeasured:
        return {};
    case Commit_mode::pass_timestamps:
        return pass_marks;
    case Commit_mode::stage_timestamps_precise:
        return stage_marks;
    }
    __builtin_verbose_trap("compute harness", "unknown commit mode");
}

auto is_render(const std::variant<Kernel, Fill, Copy, Compiled_render>& command) -> bool {
    return command.visit(
        Overloaded{[](const Compiled_render&) static { return true; }, [](const Kernel&) static { return false; }, [](const Fill&) static { return false; }, [](const Copy&) static { return false; }});
}

auto is_dispatch(const std::variant<Kernel, Fill, Copy, Compiled_render>& command) -> bool {
    return command.visit(
        Overloaded{[](const Kernel&) static { return true; }, [](const Fill&) static { return false; }, [](const Copy&) static { return false; }, [](const Compiled_render&) static { return false; }});
}

auto attachments(const Compiled_render& render) {
    const auto texture = [](const auto& attachment) { return attachment.texture; };
    return std::views::concat(render.colors | std::views::transform(texture), render.depth | std::views::transform(texture));
}

auto memoryless(id<MTLTexture> texture) -> bool { return texture.storageMode == MTLStorageModeMemoryless; }

auto with_allocations(const std::variant<Kernel, Fill, Copy, Compiled_render>& command, auto consume) {
    const auto resources = [](const auto& rows, auto member) { return rows | std::views::transform([member](const auto& row) -> id<MTLAllocation> { return row.*member; }); };
    return command.visit(Overloaded{
        [&](const Kernel& kernel) {
            return consume(
                std::views::concat(resources(kernel.dispatch.buffers, &Buffer_binding::buffer), resources(kernel.dispatch.textures, &Texture_binding::texture), kernel.dispatch.indirect_resources));
        },
        [&](const Fill& fill) { return consume(std::array<id<MTLAllocation>, 1>{fill.buffer}); },
        [&](const Copy& copy) { return consume(std::array<id<MTLAllocation>, 2>{copy.source, copy.destination}); },
        [&](const Compiled_render& render) {
            const auto drawn = render.draws | std::views::transform([&](const Compiled_draw& compiled) {
                return std::views::concat(resources(compiled.draw.vertex_buffers, &Buffer_binding::buffer),
                    resources(compiled.draw.fragment_buffers, &Buffer_binding::buffer),
                    resources(compiled.draw.vertex_textures, &Texture_binding::texture),
                    resources(compiled.draw.fragment_textures, &Texture_binding::texture));
            });
            return consume(std::views::concat(attachments(render) | std::views::filter(std::not_fn(memoryless)), drawn | std::views::join));
        }
    });
}

auto encode_render(id<MTL4CommandBuffer> _Nonnull command_buffer,
    id<MTL4ArgumentTable> _Nonnull vertex_table,
    id<MTL4ArgumentTable> _Nonnull fragment_table,
    const Compiled_render& render,
    std::string_view label,
    std::vector<id>& retained_objects,
    Timeline& timeline) -> std::expected<void, Compute_error> {
    MTL4RenderPassDescriptor* const descriptor = [MTL4RenderPassDescriptor new];
    attach_colors(descriptor.colorAttachments, render.colors);
    std::ranges::for_each(render.depth, [descriptor](const Depth_attachment& depth) {
        MTLRenderPassDepthAttachmentDescriptor* const attachment = descriptor.depthAttachment;
        attachment.texture = depth.texture;
        attachment.loadAction = depth.load;
        attachment.storeAction = depth.store;
        attachment.clearDepth = depth.clear;
    });
    return present([command_buffer renderCommandEncoderWithDescriptor:descriptor], Compute_failure::command, "Cannot create a Metal 4 render encoder")
        .transform([&](id<MTL4RenderCommandEncoder> _Nonnull encoder) {
            retained_objects.append_range(attachments(render) | std::views::filter(memoryless));
            const auto marks = render_marks(timeline.mode);
            const auto start = reserved(timeline, marks.size());
            const auto stamp = [&](MTLRenderStages stage, NSUInteger slot) {
                [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:stage intoHeap:timeline.heap atIndex:slot];
            };
            [encoder barrierAfterQueueStages:compute_stages | render_stages beforeStages:render_stages visibilityOptions:MTL4VisibilityOptionDevice];
            [encoder setArgumentTable:vertex_table atStages:MTLRenderStageVertex];
            [encoder setArgumentTable:fragment_table atStages:MTLRenderStageFragment];
            std::ranges::for_each(start, [&](NSUInteger slot) { stamp(MTLRenderStageVertex, slot); });
            std::ranges::for_each(render.draws, [&](const Compiled_draw& compiled) {
                const auto& draw = compiled.draw;
                bind_arguments(vertex_table, draw.vertex_buffers, draw.vertex_textures);
                bind_arguments(fragment_table, draw.fragment_buffers, draw.fragment_textures);
                retained_objects.insert(retained_objects.end(), {compiled.pipeline, draw.depth_stencil_state});
                launch(encoder, compiled);
            });
            std::ranges::for_each(start, [&](NSUInteger slot) {
                std::ranges::for_each(std::views::indices(marks.size()), [&](std::size_t at) {
                    stamp(marks[at].stage, slot + at + 1U);
                    timeline.spans.push_back(Timestamp_span{.label = std::format("{}{}", label, marks[at].suffix), .start_index = slot + at, .end_index = slot + at + 1U});
                });
            });
            [encoder endEncoding];
        });
}

auto encode_compute(id<MTL4CommandBuffer> _Nonnull command_buffer,
    id<MTL4ArgumentTable> _Nonnull table,
    std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands,
    std::vector<id>& retained_objects,
    Timeline& timeline) -> std::expected<void, Compute_error> {
    const auto start = reserved(timeline, timeline.mode == Commit_mode::unmeasured ? 0U : commands.size());
    const auto blit_start = !is_dispatch(commands.front()) ? start : std::nullopt;
    const auto stamp_blit = [&](NSUInteger slot) { [command_buffer writeTimestampIntoHeap:timeline.heap atIndex:slot]; };
    std::ranges::for_each(blit_start, stamp_blit);
    return present([command_buffer computeCommandEncoder], Compute_failure::command, "Cannot create a Metal 4 compute encoder").transform([&](id<MTL4ComputeCommandEncoder> _Nonnull encoder) {
        const Overloaded encode{
            [&](const Kernel& kernel) {
                retained_objects.push_back(kernel.pipeline);
                bind_arguments(table, kernel.dispatch.buffers, kernel.dispatch.textures);
                launch(encoder, kernel);
            },
            [encoder](const Fill& fill) { [encoder fillBuffer:fill.buffer range:NSMakeRange(0U, fill.buffer.length) value:fill.value]; },
            [encoder](const Copy& copy) { [encoder copyFromBuffer:copy.source sourceOffset:0U toBuffer:copy.destination destinationOffset:0U size:copy.source.length]; },
            [](const Compiled_render&) { __builtin_verbose_trap("compute harness", "render pass in a compute encoder"); }
        };
        const auto dispatch_start = blit_start ? std::nullopt : start;
        const auto stamp = [&](NSUInteger slot) { [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:timeline.heap atIndex:slot]; };
        const auto step = [&](std::size_t at) {
            commands[at].visit(encode);
            std::ranges::for_each(dispatch_start, [&](NSUInteger slot) { stamp(slot + at + 1U); });
            std::ranges::for_each(
                start, [&](NSUInteger slot) { timeline.spans.push_back(Timestamp_span{.label = std::string{step_label(commands[at])}, .start_index = slot + at, .end_index = slot + at + 1U}); });
        };
        [encoder setArgumentTable:table];
        [encoder barrierAfterQueueStages:compute_stages | render_stages beforeStages:compute_stages visibilityOptions:MTL4VisibilityOptionDevice];
        std::ranges::for_each(dispatch_start, stamp);
        step(0U);
        std::ranges::for_each(std::views::indices(commands.size()) | std::views::drop(1U), [&](std::size_t at) {
            [encoder barrierAfterEncoderStages:compute_stages beforeEncoderStages:compute_stages visibilityOptions:MTL4VisibilityOptionDevice];
            step(at);
        });
        [encoder endEncoding];
        std::ranges::for_each(blit_start, [&](NSUInteger slot) { stamp_blit(slot + 1U); });
    });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_commit::wait() const -> std::expected<Commit_timing, Compute_error> {
    const auto begin = clock_();
    const bool landed = report_->settled();
    const double wait_ns = std::chrono::duration<double, std::nano>{clock_() - begin}.count();
    return landed ? report_->outcome->transform([this, wait_ns](Commit_timing timing) {
        timing.encode_ns = encode_ns_;
        timing.cpu_wait_ns = wait_ns;
        return timing;
    })
                  : std::expected<Commit_timing, Compute_error>{failure(Compute_failure::command, std::format("Metal 4 commit reported no feedback within {}", completion_timeout))};
}

auto Compute_harness::open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error> {
    @autoreleasepool {
        return select_device()
            .and_then([](id<MTLDevice> _Nonnull device) {
                return supporting(device, "MTLGPUFamilyMetal4 command queues", [device supportsFamily:MTLGPUFamilyMetal4]).transform([device] { return device; });
            })
            .and_then([&library_path](id<MTLDevice> _Nonnull device) -> std::expected<Compute_harness, Compute_error> {
                const auto make_table = [device] -> std::expected<id<MTL4ArgumentTable>, Compute_error> {
                    MTL4ArgumentTableDescriptor* const bindings = [MTL4ArgumentTableDescriptor new];
                    bindings.maxBufferBindCount = buffer_slots;
                    bindings.maxTextureBindCount = texture_slots;
                    bindings.initializeBindings = YES;
                    NSError* error = nil;
                    const auto made = [device newArgumentTableWithDescriptor:bindings error:&error];
                    return present(made, Compute_failure::binding, "Cannot create MTL4ArgumentTable", error);
                };
                std::array<id<MTL4CommandAllocator>, ring_depth> allocators{};
                std::array<id<MTL4CommandBuffer>, ring_depth> commands{};
                std::ranges::generate(allocators, [device] { return [device newCommandAllocator]; });
                std::ranges::generate(commands, [device] { return [device newCommandBuffer]; });
                const auto queue = present([device newMTL4CommandQueue], Compute_failure::queue, "Cannot create MTL4CommandQueue");
                const auto library = queue.and_then([&](id<MTL4CommandQueue>) { return load_library(device, library_path); });
                const auto compiler = library.and_then([&](id<MTLLibrary>) {
                    NSError* error = nil;
                    const auto made = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
                    return present(made, Compute_failure::pipeline, "Cannot create MTL4Compiler", error);
                });
                const auto compute_table = compiler.and_then([&](id<MTL4Compiler>) { return make_table(); });
                const auto vertex_table = compute_table.and_then([&](id<MTL4ArgumentTable>) { return make_table(); });
                const auto fragment_table = vertex_table.and_then([&](id<MTL4ArgumentTable>) { return make_table(); });
                const auto written = fragment_table.and_then(
                    [&](id<MTL4ArgumentTable>) { return present([device newSharedEvent], Compute_failure::queue, "Cannot create the shared event that orders counter resolves"); });
                const auto ready = written.and_then([&](id<MTLSharedEvent>) {
                    return require(
                        !std::ranges::contains(allocators, nil) && !std::ranges::contains(commands, nil), Compute_failure::command, "Cannot create Metal 4 command allocators and command buffers");
                });
                return ready.transform(
                    [&] { return Compute_harness{std::make_shared<State>(device, *queue, *library, *compiler, *compute_table, *vertex_table, *fragment_table, allocators, commands, *written)}; });
            });
    }
}

auto Compute_harness::device() const noexcept -> id<MTLDevice> _Nonnull { return state_->device; }

auto Compute_harness::library() const noexcept -> id<MTLLibrary> _Nonnull { return state_->library; }

auto Compute_harness::owns_pipeline(const Kernel& kernel, std::string_view key) const -> bool {
    const std::scoped_lock lock{state_->compilation};
    const auto found = state_->pipelines.find(key);
    return found != state_->pipelines.end() && found->second == kernel.pipeline;
}

auto Compute_harness::owns_pipeline(const Compiled_draw& draw, std::string_view key) const -> bool {
    const std::scoped_lock lock{state_->compilation};
    const auto found = state_->render_pipelines.find(key);
    return found != state_->render_pipelines.end() && found->second == draw.pipeline;
}

auto Compute_harness::buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(length != 0U && length <= state_->device.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, length] {
            return present([state_->device newBufferWithLength:length options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::footprint(MTLSize extent, MTLPixelFormat format, NSUInteger pitch) const -> std::optional<Footprint> {
    const auto layout = pixel_format_layout(format, MTLBlitOptionNone);
    const auto block = layout.block;
    NSUInteger row{};
    const bool fits = nonempty(extent) && extent.depth == 1U && block.bytes != 0U && block.width != 0U && block.height != 0U && !ckd_mul(&row, 1U + (extent.width - 1U) / block.width, block.bytes);
    const auto stride = pitch == 0 ? row : pitch;
    const auto maximum_row_blocks = pixel_transfer_maximum_row_blocks(state_->device, MTLTextureType2D, block);
    NSUInteger preceding{};
    NSUInteger total{};
    return fits && stride >= row && stride % block.bytes == 0 && stride / block.bytes <= maximum_row_blocks && !ckd_mul(&preceding, stride, (extent.height - 1) / block.height)
                   && !ckd_add(&total, preceding, row)
               ? std::optional{Footprint{.row_bytes = stride, .required_bytes = total, .block_bytes = block.bytes, .channels = layout.channels, .component = layout.component}}
               : std::nullopt;
}

auto Compute_harness::texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial, Texture_layout layout) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const NSUInteger slices = layout.slices.value_or(1U);
        const auto type = layout.slices ? MTLTextureType2DArray : MTLTextureType2D;
        const auto limit = pixel_transfer_maximum_row_blocks(state_->device, type, pixel_block{.bytes = 1U, .width = 1U, .height = 1U});
        const auto image = initial.empty() ? std::nullopt : footprint(extent, format, layout.bytes_per_row);
        const bool fits = initial.empty() ? layout.bytes_per_row == 0U : image && slices <= initial.size() / image->required_bytes;
        return require(nonempty(extent) && extent.depth == 1U && extent.width <= limit && extent.height <= limit && slices != 0U && slices <= texture_array_limit && format != MTLPixelFormatInvalid
                           && format != MTLPixelFormatUnspecialized,
            Compute_failure::texture,
            "Expected a nonempty 2D texture with a concrete format and dimensions within device limits")
            .and_then([&] { return require(fits, Compute_failure::texture, "Initial image has an invalid size or row stride"); })
            .and_then([&] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
                descriptor.textureType = type;
                descriptor.arrayLength = slices;
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = usage;
                return present([state_->device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture");
            })
            .transform([&](id<MTLTexture> _Nonnull made) {
                std::ranges::for_each(image, [&](const Footprint& source) {
                    std::ranges::for_each(std::views::indices(slices), [&](NSUInteger slice) {
                        [made replaceRegion:MTLRegionMake2D(0, 0, extent.width, extent.height)
                                mipmapLevel:0
                                      slice:slice
                                  withBytes:initial.subspan(slice * source.required_bytes, source.required_bytes).data()
                                bytesPerRow:source.row_bytes
                              bytesPerImage:0U];
                    });
                });
                return made;
            });
    }
}

auto Compute_harness::residency_scope(std::span<const std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>> frames) const -> std::expected<Residency_scope, Compute_error> {
    @autoreleasepool {
        MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
        NSError* error = nil;
        const id<MTLResidencySet> made = [state_->device newResidencySetWithDescriptor:descriptor error:&error];
        return present(made, Compute_failure::buffer, "Cannot create workload MTLResidencySet", error).transform([&](id<MTLResidencySet> _Nonnull set) {
            std::ranges::for_each(frames | std::views::join, [set](const auto& command) {
                with_allocations(command, [set](auto&& resources) { std::ranges::for_each(resources, [set](id<MTLAllocation> allocation) { [set addAllocation:allocation]; }); });
            });
            [set commit];
            auto membership = std::make_shared<Residency_scope::Membership>(state_->queue, set);
            NSArray<id<MTLAllocation>>* const held = set.allAllocations;
            return Residency_scope{
                std::move(membership),
                Residency_metrics{
                    .residency_bytes = set.allocatedSize,
                    .resource_bytes = std::ranges::fold_left(std::views::indices(held.count), NSUInteger{0U}, [held](NSUInteger sum, NSUInteger at) { return sum + held[at].allocatedSize; }),
                    .allocation_count = set.allocationCount
                }
            };
        });
    }
}

auto Compute_harness::compile(std::span<const Step> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const std::scoped_lock lock{held.compilation};
        const auto kernel_pipeline = [&held](const Dispatch& dispatch) {
            return cached(held.pipelines, pipeline_key(dispatch), [&] {
                return pipeline_descriptor(held.library, dispatch).and_then([&](MTL4ComputePipelineDescriptor* _Nonnull descriptor) {
                    NSError* error = nil;
                    const auto made = [held.compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                    return present(made, Compute_failure::pipeline, std::format("Cannot create pipeline for {}", dispatch.entry), error);
                });
            });
        };
        const auto draw_pipeline = [&held](const Render_draw& draw, std::span<const MTLPixelFormat> formats) {
            return cached(held.render_pipelines, pipeline_key(draw, formats), [&] {
                return pipeline_descriptor(held.library, draw, formats).and_then([&](MTL4RenderPipelineDescriptor* _Nonnull descriptor) {
                    NSError* error = nil;
                    const auto made = [held.compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                    return present(made, Compute_failure::pipeline, std::format("Cannot create render pipeline for {}+{}", draw.vertex_entry, draw.fragment_entry), error);
                });
            });
        };
        const Overloaded resolve{
            [&](Dispatch dispatch) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                const auto extent = dispatch.simd_rows ? dispatch.grid : dispatch.threadgroups.value_or(dispatch.grid);
                return require(nonempty(extent), Compute_failure::grid, "Dispatch grid must be nonempty")
                    .and_then([&] {
                        return require(
                            valid_bindings(held.device, dispatch), Compute_failure::binding, "Expected valid buffers, textures and threadgroup memory in unique slots on the dispatch device");
                    })
                    .and_then([&] { return kernel_pipeline(dispatch); })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull made) {
                        const auto width = made.threadExecutionWidth;
                        const auto row = MTLSizeMake(width, 1, 1);
                        const auto group_size = dispatch.simd_rows ? row : dispatch.threadgroup;
                        const auto threadgroups = dispatch.simd_rows ? std::optional{MTLSizeMake(1U + (extent.width - 1U) / width, extent.height, extent.depth)} : dispatch.threadgroups;
                        const MTLSize sizing_grid = threadgroups ? group_size.value_or(row) : extent;
                        return present(made.reflection, Compute_failure::pipeline, "Missing compute binding reflection")
                            .and_then([&](MTLComputePipelineReflection* reflection) {
                                return required_bindings(reflection.bindings, dispatch.buffers, dispatch.textures, dispatch.threadgroup_memory, dispatch.entry);
                            })
                            .and_then([&] {
                                return require(memory_fits(dispatch.threadgroup_memory, made.staticThreadgroupMemoryLength, held.device.maxThreadgroupMemoryLength),
                                    Compute_failure::binding,
                                    std::format("{} threadgroup memory exceeds the device limit", dispatch.entry));
                            })
                            .and_then([&] { return resolve_group(sizing_grid, held.device, made, group_size); })
                            .and_then([&](MTLSize group) {
                                const auto grid = threadgroups.value_or(dispatch.grid);
                                const auto extent_group = threadgroups ? group : MTLSizeMake(1U, 1U, 1U);
                                return require(dispatch_extent_fits(grid, extent_group), Compute_failure::grid, "Dispatch extent exceeds Metal's grid coordinates").transform([&] {
                                    dispatch.threadgroups = threadgroups;
                                    return Kernel{.pipeline = made, .group = group, .dispatch = std::move(dispatch)};
                                });
                            });
                    });
            },
            [&](const Fill& fill) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                return require(fill.buffer.device == held.device, Compute_failure::binding, "Fill requires a buffer on the command device").transform([&] { return fill; });
            },
            [&](const Copy& copy) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                return require(
                    copy.source.device == held.device && copy.destination.device == held.device && copy.source.length <= copy.destination.length && disjoint_copy(copy.source, copy.destination),
                    Compute_failure::binding,
                    "Copy requires nonoverlapping buffers on the command device and room for the entire source")
                    .transform([&] { return copy; });
            },
            [&](const Render_pass& render) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                return require(valid_attachments(held.device, render), Compute_failure::binding, "Expected compatible single-sample render attachments on the command device")
                    .and_then([&] { return require(!render.draws.empty(), Compute_failure::binding, "Render pass requires draw commands"); })
                    .and_then([&] {
                        const auto formats = render.colors | std::views::transform([](const Render_attachment& color) { return color.texture.pixelFormat; }) | std::ranges::to<std::vector>();
                        const auto draws = render.draws | std::views::transform([&](const Render_draw& draw) -> std::expected<Compiled_draw, Compute_error> {
                            return require(valid_buffers(held.device, draw.vertex_buffers) && valid_buffers(held.device, draw.fragment_buffers) && valid_textures(held.device, draw.vertex_textures)
                                               && valid_textures(held.device, draw.fragment_textures) && draw.vertex_count > 0U && draw.instance_count > 0U && draw.targets.size() <= formats.size(),
                                Compute_failure::binding,
                                std::format("{} + {} requires valid stage bindings and draw counts", draw.vertex_entry, draw.fragment_entry))
                                .and_then([&] {
                                    return require(draw.depth_stencil_state == nil || (render.depth && draw.depth_stencil_state.device == held.device),
                                        Compute_failure::binding,
                                        "Depth state requires a depth attachment and must belong to the command device");
                                })
                                .and_then([&] { return draw_pipeline(draw, formats); })
                                .and_then([&](id<MTLRenderPipelineState> _Nonnull made) {
                                    return present(made.reflection, Compute_failure::pipeline, "Missing render binding reflection")
                                        .and_then([&](MTLRenderPipelineReflection* reflection) {
                                            return required_bindings(reflection.vertexBindings, draw.vertex_buffers, draw.vertex_textures, {}, draw.vertex_entry).and_then([&] {
                                                return required_bindings(reflection.fragmentBindings, draw.fragment_buffers, draw.fragment_textures, {}, draw.fragment_entry);
                                            });
                                        })
                                        .transform([&] { return Compiled_draw{.pipeline = made, .color_formats = formats, .draw = draw}; });
                                });
                        });
                        return collected(draws).transform([&](std::vector<Compiled_draw> compiled) -> std::variant<Kernel, Fill, Copy, Compiled_render> {
                            return Compiled_render{.label = render.label, .colors = render.colors, .draws = std::move(compiled), .depth = render.depth};
                        });
                    });
            }
        };
        return collected(steps | std::views::transform([&resolve](const auto& step) { return step.visit(resolve); }));
    }
}

auto Compute_harness::commit(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands,
    const Residency_scope& residency,
    Commit_mode mode,
    const std::function<std::chrono::steady_clock::time_point()>& clock) const -> std::expected<Gpu_commit, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const std::scoped_lock lock{held.encoding};
        const std::size_t slot = held.submitted % ring_depth;
        const auto& previous = held.reports[slot];
        const auto counters = mode == Commit_mode::unmeasured
                                  ? 0UZ
                                  : 2UZ * commands.size() + (mode == Commit_mode::stage_timestamps_precise ? static_cast<std::size_t>(std::ranges::count_if(commands, is_render)) : 0UZ);
        const auto prepare = [&] -> std::expected<void, Compute_error> {
            MTL4CounterHeapDescriptor* const descriptor = [MTL4CounterHeapDescriptor new];
            descriptor.type = MTL4CounterHeapTypeTimestamp;
            descriptor.count = counters;
            NSError* error = nil;
            const auto heap = [held.device newCounterHeapWithDescriptor:descriptor error:&error];
            return present(heap, Compute_failure::timestamp, "Cannot allocate timestamps for the entire submission", error).transform([&](id<MTL4CounterHeap> made) {
                held.counter_heaps[slot] = made;
            });
        };
        return require(!commands.empty(), Compute_failure::command, "Expected a nonempty command buffer")
            .and_then([&] { return require(residency.membership_ && residency.membership_->queue == held.queue, Compute_failure::command, "Residency scope belongs to another harness"); })
            .and_then([&] {
                const auto resident = [set = residency.membership_->set](id<MTLAllocation> resource) { return [set containsAllocation:resource]; };
                return require(
                    std::ranges::all_of(commands, [&](const auto& command) { return with_allocations(command, [&](auto&& resources) { return std::ranges::all_of(resources, resident); }); }),
                    Compute_failure::binding,
                    "A command references an allocation outside the residency set");
            })
            .and_then([&] { return require(previous == nullptr || previous->settled(), Compute_failure::command, "Metal 4 command allocator stayed in flight past the completion timeout"); })
            .and_then([&] { return counters <= held.counter_heaps[slot].count ? std::expected<void, Compute_error>{} : prepare(); })
            .and_then([&] {
                const id<MTL4CommandAllocator> allocator = held.allocators[slot];
                const id<MTL4CommandBuffer> command_buffer = held.commands[slot];
                const auto encode_start = clock();
                auto pending = std::make_shared<Gpu_commit::Report>();
                Timeline timeline{.heap = held.counter_heaps[slot], .mode = mode};
                [allocator reset];
                [command_buffer beginCommandBufferWithAllocator:allocator];
                [command_buffer useResidencySet:residency.membership_->set];
                [(mode == Commit_mode::unmeasured ? nil : timeline.heap) invalidateCounterRange:NSMakeRange(0U, counters)];
                const auto shared_encoder = [mode](const auto& left, const auto& right) {
                    return mode == Commit_mode::unmeasured ? !is_render(left) && !is_render(right) : mode == Commit_mode::stage_timestamps_precise && is_dispatch(left) && is_dispatch(right);
                };
                const auto encoded = std::ranges::fold_left(commands | std::views::chunk_by(shared_encoder), std::expected<void, Compute_error>{}, [&](auto done, auto batch) {
                    return std::move(done).and_then([&] {
                        const std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> steps{batch};
                        const Overloaded encode{
                            [&](const Compiled_render& render) {
                                return encode_render(command_buffer, held.vertex_table, held.fragment_table, render, step_label(steps.front()), pending->retained_objects, timeline);
                            },
                            [&](const auto&) { return encode_compute(command_buffer, held.compute_table, steps, pending->retained_objects, timeline); }
                        };
                        return steps.front().visit(encode);
                    });
                });
                [command_buffer endCommandBuffer];
                return encoded.transform([&, report = std::move(pending)] {
                    report->residency = residency;
                    const auto device = held.device;
                    const auto recorded = std::move(timeline);
                    const std::uint64_t mark = held.submitted + 1U;
                    MTL4CommitOptions* const options = [MTL4CommitOptions new];
                    [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
                        @autoreleasepool {
                            const Gpu_interval interval{.start = feedback.GPUStartTime, .end = feedback.GPUEndTime};
                            const bool valid = feedback.error == nil && interval.start > 0.0 && interval.end > interval.start && std::isfinite(interval.end);
                            auto outcome =
                                require(valid, Compute_failure::command, std::format("{} reported a failed Metal 4 commit or missing GPU interval", device.name.UTF8String), feedback.error)
                                    .and_then([&] { return resolved_spans(recorded, device); })
                                    .transform([&](std::vector<Pass_timing> spans) { return Commit_timing{.gpu = interval, .encode_ns = 0.0, .cpu_wait_ns = 0.0, .spans = std::move(spans)}; });
                            const std::scoped_lock guard{report->lock};
                            report->residency.reset();
                            report->retained_objects.clear();
                            report->outcome = std::move(outcome);
                        }
                        report->landed.notify_all();
                    }];
                    const std::array<id<MTL4CommandBuffer>, 1> submitted{command_buffer};
                    [held.queue waitForEvent:held.written value:held.submitted];
                    [held.queue commit:submitted.data() count:submitted.size() options:options];
                    [held.queue signalEvent:held.written value:mark];
                    held.reports[slot] = report;
                    held.submitted += 1U;
                    const double encode_ns = std::chrono::duration<double, std::nano>{clock() - encode_start}.count();
                    return Gpu_commit{report, encode_ns, clock};
                });
            });
    }
}

auto Compute_harness::run(std::span<const Step> steps, Commit_mode mode, const std::function<std::chrono::steady_clock::time_point()>& clock) const -> std::expected<Commit_timing, Compute_error> {
    return compile(steps).and_then([&](const auto& commands) {
        return residency_scope(std::span{&commands, 1U}).and_then([&](const Residency_scope& residency) {
            return commit(commands, residency, mode, clock).and_then([](const Gpu_commit& made) { return made.wait(); });
        });
    });
}

auto Compute_harness::dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup, std::span<const Texture_binding> textures) const
    -> std::expected<void, Compute_error> {
    const std::array<Step, 1> steps{
        Dispatch{.entry = std::string{entry}, .grid = grid, .buffers = bindings | std::ranges::to<std::vector>(), .textures = textures | std::ranges::to<std::vector>(), .threadgroup = threadgroup}
    };
    return run(steps).transform([](const Commit_timing&) {});
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ns_string(std::string_view text) -> NSString* _Nonnull {
    NSString* const created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created == nil ? @"" : created;
}

auto failure(Compute_failure kind, std::string detail, NSError* _Nullable error) -> std::unexpected<Compute_error> {
    const char* message = error.localizedDescription.UTF8String;
    return std::unexpected{Compute_error{.kind = kind, .detail = message == nullptr ? std::move(detail) : std::format("{}: {} ({}): {}", detail, error.domain.UTF8String, error.code, message)}};
}

auto require(bool holds, Compute_failure kind, std::string detail, NSError* _Nullable error) -> std::expected<void, Compute_error> {
    return holds ? std::expected<void, Compute_error>{} : std::expected<void, Compute_error>{failure(kind, std::move(detail), error)};
}

auto pipeline_key(const Dispatch& dispatch) -> std::string {
    const auto graph = dispatch.stitched
                           .transform([](const Stitched_graph& stitched) {
                               const auto advance = stitched.steps.size() > 1 ? std::string_view{stitched.next_step} : std::string_view{};
                               return std::format("{:?}|{:?}|{::?}", stitched.function_name, advance, stitched.steps);
                           })
                           .value_or(std::string{});
    const auto encoded = [](const Function_constant& constant) {
        return constant.value.visit([&constant]<typename Value>(const Value& value) {
            const auto payload = std::bit_cast<std::array<unsigned char, sizeof(Value)>>(value);
            return std::format("{}:{}={}", constant.index, std::to_underlying(scalar_type<Value>()), payload);
        });
    };
    const auto key = [&](std::span<const Function_constant> constants) { return std::format("{:?}|{}|{}", dispatch.entry, graph, constants | std::views::transform(encoded)); };
    const auto ordered = [&] {
        auto constants = dispatch.constants;
        std::ranges::stable_sort(constants, {}, &Function_constant::index);
        return key(constants);
    };
    return std::ranges::is_sorted(dispatch.constants, {}, &Function_constant::index) ? key(dispatch.constants) : ordered();
}

auto pipeline_key(const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::string {
    const auto formats = color_formats | std::views::transform([](MTLPixelFormat format) { return std::to_underlying(format); });
    const auto equation = [](const Blend_equation& held) { return std::array{std::to_underlying(held.source), std::to_underlying(held.destination), std::to_underlying(held.operation)}; };
    const auto targets = std::views::indices(color_formats.size()) | std::views::transform([&](std::size_t index) {
        const auto target = color_target(draw, index);
        return std::format(
            "{}:{}", target.write_mask, target.blending | std::views::transform([&equation](const Blending& blending) { return std::array{equation(blending.rgb), equation(blending.alpha)}; }));
    });
    return std::format("{:?}+{:?}|{}|{}", draw.vertex_entry, draw.fragment_entry, formats, targets);
}

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Dispatch& dispatch) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    return library_function(library, dispatch.entry).and_then([&](MTL4LibraryFunctionDescriptor* _Nonnull entry) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
        MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
        descriptor.options = reflected();
        descriptor.computeFunctionDescriptor = specialized(entry, dispatch.constants);
        return dispatch.stitched ? stitched_function(library, *dispatch.stitched).transform([descriptor](MTL4StitchedFunctionDescriptor* _Nonnull stitched) {
            MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
            linking.functionDescriptors = @[ stitched ];
            descriptor.staticLinkingDescriptor = linking;
            return descriptor;
        })
                                 : std::expected<MTL4ComputePipelineDescriptor*, Compute_error>{descriptor};
    });
}

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error> {
    return library_function(library, draw.vertex_entry).and_then([&](MTL4LibraryFunctionDescriptor* _Nonnull vertex) {
        return library_function(library, draw.fragment_entry).transform([&](MTL4LibraryFunctionDescriptor* _Nonnull fragment) {
            MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
            descriptor.options = reflected();
            descriptor.vertexFunctionDescriptor = vertex;
            descriptor.fragmentFunctionDescriptor = fragment;
            std::ranges::for_each(std::views::indices(color_formats.size()), [&](std::size_t at) {
                MTL4RenderPipelineColorAttachmentDescriptor* const attachment = descriptor.colorAttachments[at];
                const auto target = color_target(draw, at);
                attachment.pixelFormat = color_formats[at];
                attachment.writeMask = target.write_mask;
                std::ranges::for_each(target.blending, [attachment](const Blending& blending) {
                    attachment.blendingState = MTL4BlendStateEnabled;
                    attachment.sourceRGBBlendFactor = blending.rgb.source;
                    attachment.destinationRGBBlendFactor = blending.rgb.destination;
                    attachment.rgbBlendOperation = blending.rgb.operation;
                    attachment.sourceAlphaBlendFactor = blending.alpha.source;
                    attachment.destinationAlphaBlendFactor = blending.alpha.destination;
                    attachment.alphaBlendOperation = blending.alpha.operation;
                });
            });
            return descriptor;
        });
    });
}

auto select_device() -> std::expected<id<MTLDevice>, Compute_error> {
    @autoreleasepool {
        NSArray<id<MTLDevice>>* const listed = MTLCopyAllDevices();
        const id<MTLDevice> fallback = MTLCreateSystemDefaultDevice();
        auto candidates = std::views::indices(listed.count + 1U) | std::views::transform([listed, fallback](NSUInteger at) -> std::optional<id<MTLDevice>> {
            const id<MTLDevice> device = at == 0U ? fallback : listed[at - 1U];
            return device == nil ? std::nullopt : std::optional{device};
        }) | std::views::join;
        const auto best = std::ranges::fold_left_first(candidates, [](id<MTLDevice> held, id<MTLDevice> next) { return family_rank(held) < family_rank(next) ? next : held; });
        return present(best.value_or(nil), Compute_failure::device, "No Metal device");
    }
}

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error> {
    return require(holds, Compute_failure::feature, std::format("{} lacks {}", device.name.UTF8String, capability));
}

}
