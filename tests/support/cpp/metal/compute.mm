#include "metal/compute.hpp"

#include <stdckdint.h>

#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <format>
#include <map>
#include <mutex>
#include <set>
#include <variant>

#include "graphics/imaging/pixel_format.h"

namespace rasm::test::metal {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Feature_row {
    Gpu_feature feature;
    MTLGPUFamily family;
    std::string_view operations;
};

struct Timestamp_span {
    std::string label;
    NSUInteger start_index;
    NSUInteger end_index;
};

struct Timeline {
    id<MTL4CounterHeap> _Nonnull heap;
    Commit_mode mode;
    std::vector<Timestamp_span> spans{};
    NSUInteger used{};
};

struct Render_mark {
    MTLRenderStages stage;
    std::string_view suffix;
};

struct Sample_buffers {
    id<MTLCounterSampleBuffer> _Nullable timestamp;
    id<MTLCounterSampleBuffer> _Nullable stage_utilization;
    id<MTLCounterSampleBuffer> _Nullable statistic;
};

struct Sample_window {
    NSUInteger start;
    NSUInteger end;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array feature_rows{
    Feature_row{.feature = Gpu_feature::quad_permute, .family = MTLGPUFamilyApple4, .operations = "quad-scoped permute operations"},
    Feature_row{.feature = Gpu_feature::quad_ballot, .family = MTLGPUFamilyApple6, .operations = "quad-scoped ballot operation"},
    Feature_row{.feature = Gpu_feature::quad_reduction, .family = MTLGPUFamilyApple7, .operations = "quad-scoped reduction operations"},
    Feature_row{.feature = Gpu_feature::simd_permute, .family = MTLGPUFamilyApple6, .operations = "SIMD-scoped permute operations"},
    Feature_row{.feature = Gpu_feature::simd_reduction, .family = MTLGPUFamilyApple7, .operations = "SIMD-scoped reduction operations"},
    Feature_row{.feature = Gpu_feature::simd_matrix, .family = MTLGPUFamilyApple7, .operations = "SIMD-scoped matrix multiply operations"},
};
static_assert(std::ranges::equal(feature_rows, std::views::iota(0U, std::to_underlying(Gpu_feature::simd_matrix) + 1U), {}, [](const Feature_row& row) { return std::to_underlying(row.feature); }));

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
    MTLGPUFamilyMetal4,
};

constexpr NSUInteger bind_slots = 31U;
constexpr std::size_t ring_depth = 3U;
constexpr NSUInteger counter_heap_entries = 256U;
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
};

struct Compute_harness::State {
    std::filesystem::path library_path;
    id<MTLDevice> _Nonnull device;
    id<MTL4CommandQueue> _Nonnull queue;
    id<MTLCommandQueue> _Nonnull legacy_queue;
    id<MTLLibrary> _Nonnull library;
    id<MTL4Compiler> _Nonnull compiler;
    id<MTL4ArgumentTable> _Nonnull compute_table;
    id<MTL4ArgumentTable> _Nonnull vertex_table;
    id<MTL4ArgumentTable> _Nonnull fragment_table;
    std::array<id<MTL4CommandAllocator>, ring_depth> allocators;
    std::array<id<MTL4CommandBuffer>, ring_depth> commands;
    std::array<id<MTL4CounterHeap>, ring_depth> counter_heaps;
    std::array<std::shared_ptr<Gpu_commit::Report>, ring_depth> reports{};
    std::size_t submitted{};
    std::map<std::string, id<MTLComputePipelineState>, std::less<>> pipelines{};
    std::map<std::string, id<MTLRenderPipelineState>, std::less<>> render_pipelines{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto family_rank(id<MTLDevice> _Nullable device) -> std::ptrdiff_t {
    return std::ranges::count_if(ranked_families, [device](MTLGPUFamily family) { return [device supportsFamily:family]; });
}

auto described(Gpu_feature feature) -> std::string {
    const Feature_row& row = feature_rows[std::to_underlying(feature)];
    return std::format("{} of MTLGPUFamilyApple{}", row.operations, row.family - MTLGPUFamilyApple1 + 1);
}

auto nonempty(MTLSize size) -> bool { return size.width != 0 && size.height != 0 && size.depth != 0; }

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
    const NSUInteger width = std::min({grid.width, pipeline.threadExecutionWidth, limit.width, pipeline.maxTotalThreadsPerThreadgroup});
    const MTLSize group = threadgroup.value_or(MTLSizeMake(width, width == 0U ? 0U : std::min({grid.height, limit.height, pipeline.maxTotalThreadsPerThreadgroup / width}), 1));
    return require(valid_group(group, limit, pipeline.maxTotalThreadsPerThreadgroup), Compute_failure::grid, "Threadgroup exceeds pipeline or device limits").transform([group] { return group; });
}

auto valid_buffers(id<MTLDevice> _Nonnull device, std::span<const Buffer_binding> buffers) -> bool {
    return std::ranges::all_of(buffers, [&](const Buffer_binding& binding) {
        return binding.index < bind_slots && binding.buffer != nil && binding.buffer.device == device && binding.offset < binding.buffer.length
               && std::ranges::count(buffers, binding.index, &Buffer_binding::index) == 1;
    });
}

auto valid_textures(id<MTLDevice> _Nonnull device, std::span<const Texture_binding> textures) -> bool {
    return std::ranges::all_of(textures, [&](const Texture_binding& binding) {
        return binding.index < bind_slots && binding.texture != nil && binding.texture.device == device && std::ranges::count(textures, binding.index, &Texture_binding::index) == 1;
    });
}

auto valid_bindings(id<MTLDevice> _Nonnull device, const Dispatch& dispatch) -> bool {
    const bool indirect_ok = std::ranges::all_of(dispatch.indirect_resources, [](id<MTLAllocation> allocation) { return allocation != nil; });
    return valid_buffers(device, dispatch.buffers) && valid_textures(device, dispatch.textures) && indirect_ok;
}

auto required_bindings(id<MTLComputePipelineState> _Nonnull pipeline, const Dispatch& dispatch) -> std::expected<void, Compute_error> {
    return present(pipeline.reflection, Compute_failure::pipeline, std::format("Missing binding reflection for {}", dispatch.entry)).and_then([&](MTLComputePipelineReflection* reflection) {
        NSArray<id<MTLBinding>>* const bindings = reflection.bindings;
        const auto required = std::views::indices(bindings.count);
        const auto missing = std::ranges::find_if(required, [&](NSUInteger at) {
            const id<MTLBinding> binding = bindings[at];
            const NSUInteger index = binding.index;
            const auto invalid_buffer = [&] {
                const auto found = std::ranges::find(dispatch.buffers, index, &Buffer_binding::index);
                const auto described_binding = static_cast<id<MTLBufferBinding>>(binding);
                return found == dispatch.buffers.end() || found->offset % std::max(1UL, described_binding.bufferAlignment) != 0
                       || found->buffer.length - found->offset < described_binding.bufferDataSize;
            };
            const auto invalid_texture = [&] {
                const auto found = std::ranges::find(dispatch.textures, index, &Texture_binding::index);
                return found == dispatch.textures.end() || found->texture.textureType != static_cast<id<MTLTextureBinding>>(binding).textureType;
            };
            return binding.used && (binding.type == MTLBindingTypeBuffer ? invalid_buffer() : binding.type == MTLBindingTypeTexture ? invalid_texture() : binding.argument);
        });
        const id<MTLBinding> refused = missing == required.end() ? nil : bindings[*missing];
        return refused == nil ? std::expected<void, Compute_error>{}
                              : std::expected<void, Compute_error>{failure(Compute_failure::binding, std::format("{} needs {} at slot {}", dispatch.entry, refused.name.UTF8String, refused.index))};
    });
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
    options.shaderReflection = MTL4ShaderReflectionBindingInfo;
    return options;
}

template <typename Pipeline, std::invocable Make>
auto cached(std::map<std::string, Pipeline, std::less<>>& held, const std::string& key, Make make) -> std::expected<Pipeline, Compute_error> {
    const auto found = held.find(key);
    return found != held.end() ? std::expected<Pipeline, Compute_error>{found->second} : std::invoke(make).transform([&](Pipeline made) { return held.emplace(key, made).first->second; });
}

auto settled(Gpu_commit::Report& report) -> bool {
    std::unique_lock held{report.lock};
    return report.landed.wait_for(held, completion_timeout, [&report] { return report.outcome.has_value(); });
}

template <typename Entry, std::size_t Count>
auto entries_at(NSData* _Nullable resolved, const std::array<NSUInteger, Count>& indices) -> std::optional<std::array<Entry, Count>> {
    return std::ranges::max(indices) < resolved.length / sizeof(Entry) ? [&] {
        std::array<Entry, Count> entries{};
        std::ranges::transform(indices, entries.begin(), [resolved](NSUInteger at) -> Entry {
            Entry entry{};
            [resolved getBytes:&entry range:NSMakeRange(at * sizeof(Entry), sizeof(Entry))];
            return entry;
        });
        return std::optional{entries};
    }()
                                                                       : std::nullopt;
}

auto resolved_spans(const Timeline& timeline, double frequency_hz) -> std::vector<Pass_timing> {
    NSData* const raw = timeline.used == 0U ? nil : [timeline.heap resolveCounterRange:NSMakeRange(0U, timeline.used)];
    return timeline.spans | std::views::transform([raw, frequency_hz](const Timestamp_span& span) {
        const auto ends = entries_at<MTL4TimestampHeapEntry>(raw, std::array{span.start_index, span.end_index}).value_or(std::array<MTL4TimestampHeapEntry, 2>{});
        const auto [begin, end] = std::pair{ends.front().timestamp, ends.back().timestamp};
        return Pass_timing{.label = span.label, .ns = begin > 0ULL && end > begin && frequency_hz > 0.0 ? static_cast<double>(end - begin) * (1.0e9 / frequency_hz) : 0.0};
    }) | std::ranges::to<std::vector>();
}

auto find_counter_set(id<MTLDevice> _Nonnull device, MTLCommonCounterSet target) -> id<MTLCounterSet> _Nullable {
    NSArray<id<MTLCounterSet>>* const sets = device.counterSets;
    const auto indices = std::views::indices(sets.count);
    const auto found = std::ranges::find_if(indices, [sets, target](NSUInteger at) { return [sets[at].name isEqualToString:target]; });
    return found != indices.end() ? sets[*found] : nil;
}

auto make_sample_buffer(id<MTLDevice> _Nonnull device, id<MTLCounterSet> _Nullable counter_set, NSUInteger sample_count) -> id<MTLCounterSampleBuffer> _Nullable {
    const auto allocated = [&] {
        MTLCounterSampleBufferDescriptor* const descriptor = [MTLCounterSampleBufferDescriptor new];
        descriptor.counterSet = counter_set;
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.sampleCount = sample_count;
        NSError* error = nil;
        const id<MTLCounterSampleBuffer> made = [device newCounterSampleBufferWithDescriptor:descriptor error:&error];
        return error == nil ? made : nil;
    };
    return counter_set == nil || sample_count == 0U ? nil : allocated();
}

auto sample_window(MTLRenderPassSampleBufferAttachmentDescriptor* _Nonnull attachment, Sample_window window) -> void {
    attachment.startOfVertexSampleIndex = window.start;
    attachment.endOfVertexSampleIndex = MTLCounterDontSample;
    attachment.startOfFragmentSampleIndex = MTLCounterDontSample;
    attachment.endOfFragmentSampleIndex = window.end;
}

template <typename Attachment>
auto sample_window(Attachment attachment, Sample_window window) -> void {
    attachment.startOfEncoderSampleIndex = window.start;
    attachment.endOfEncoderSampleIndex = window.end;
}

template <typename Pass>
auto sampled_pass(Pass pass, const Sample_buffers& buffers, Sample_window window) -> Pass {
    const std::array<id<MTLCounterSampleBuffer>, 3> slots{buffers.timestamp, buffers.stage_utilization, buffers.statistic};
    std::ranges::for_each(std::views::indices(slots.size()) | std::views::filter([&slots](std::size_t at) { return slots[at] != nil; }), [&](std::size_t at) {
        pass.sampleBufferAttachments[at].sampleBuffer = slots[at];
        sample_window(pass.sampleBufferAttachments[at], window);
    });
    return pass;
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
    std::ranges::for_each(kernel.dispatch.threadgroup_memory, [encoder](const Threadgroup_memory& memory) { [encoder setThreadgroupMemoryLength:memory.length atIndex:memory.index]; });
    kernel.dispatch.threadgroups ? [encoder dispatchThreadgroups:*kernel.dispatch.threadgroups threadsPerThreadgroup:kernel.group]
                                 : [encoder dispatchThreads:kernel.dispatch.grid threadsPerThreadgroup:kernel.group];
}

template <typename Encoder>
auto launch(Encoder _Nonnull encoder, const Compiled_draw& compiled) -> void {
    const Render_draw& draw = compiled.draw;
    [encoder setRenderPipelineState:compiled.pipeline];
    [encoder drawPrimitives:draw.primitive vertexStart:0U vertexCount:draw.vertex_count instanceCount:draw.instance_count baseInstance:draw.base_instance];
}

auto step_label(const std::variant<Kernel, Fill, Copy, Compiled_render>& command, std::size_t index) -> std::string {
    const auto named = [index](const std::string& label, std::string_view kind) { return label.empty() ? std::format("{}_{}", kind, index) : label; };
    const Overloaded name{
        [](const Kernel& kernel) { return kernel.dispatch.pass_label.empty() ? kernel.dispatch.entry : kernel.dispatch.pass_label; },
        [&](const Fill&) { return named({}, "fill"); },
        [&](const Copy&) { return named({}, "copy"); },
        [&](const Compiled_render& render) { return named(render.label, "render"); },
    };
    return command.visit(name);
}

auto reserved(Timeline& timeline, NSUInteger closing) -> std::optional<NSUInteger> {
    const NSUInteger start = timeline.used;
    const NSUInteger entries = closing == 0U || start + closing >= counter_heap_entries ? 0U : closing + 1U;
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
    return command.visit(Overloaded{
        [](const Compiled_render&) { return true; },
        [](const Kernel&) { return false; },
        [](const Fill&) { return false; },
        [](const Copy&) { return false; },
    });
}

auto encode_render(id<MTL4CommandBuffer> _Nonnull command_buffer,
    id<MTL4ArgumentTable> _Nonnull vertex_table,
    id<MTL4ArgumentTable> _Nonnull fragment_table,
    const Compiled_render& render,
    const std::string& label,
    Timeline& timeline) -> std::expected<void, Compute_error> {
    MTL4RenderPassDescriptor* const descriptor = [MTL4RenderPassDescriptor new];
    attach_colors(descriptor.colorAttachments, render.colors);
    return present([command_buffer renderCommandEncoderWithDescriptor:descriptor], Compute_failure::command, "Cannot create a Metal 4 render encoder")
        .transform([&](id<MTL4RenderCommandEncoder> _Nonnull encoder) {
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
                bind_arguments(vertex_table, compiled.draw.vertex_buffers, {});
                bind_arguments(fragment_table, compiled.draw.fragment_buffers, compiled.draw.fragment_textures);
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
    std::size_t first_index,
    Timeline& timeline) -> std::expected<void, Compute_error> {
    return present([command_buffer computeCommandEncoder], Compute_failure::command, "Cannot create a Metal 4 compute encoder").transform([&](id<MTL4ComputeCommandEncoder> _Nonnull encoder) {
        const Overloaded encode{
            [&](const Kernel& kernel) {
                bind_arguments(table, kernel.dispatch.buffers, kernel.dispatch.textures);
                launch(encoder, kernel);
            },
            [encoder](const Fill& fill) { [encoder fillBuffer:fill.buffer range:NSMakeRange(0U, fill.buffer.length) value:fill.value]; },
            [encoder](
                const Copy& copy) { [encoder copyFromBuffer:copy.source sourceOffset:0U toBuffer:copy.destination destinationOffset:0U size:std::min(copy.source.length, copy.destination.length)]; },
            [](const Compiled_render&) { __builtin_verbose_trap("compute harness", "render pass in a compute encoder"); },
        };
        const auto step = [&](std::size_t at) {
            const auto start = reserved(timeline, timeline.mode == Commit_mode::unmeasured ? 0U : 1U);
            const auto stamp = [&](NSUInteger slot) { [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:timeline.heap atIndex:slot]; };
            std::ranges::for_each(start, stamp);
            commands[at].visit(encode);
            std::ranges::for_each(start, [&](NSUInteger slot) {
                stamp(slot + 1U);
                timeline.spans.push_back(Timestamp_span{.label = step_label(commands[at], first_index + at), .start_index = slot, .end_index = slot + 1U});
            });
        };
        [encoder setArgumentTable:table];
        [encoder barrierAfterQueueStages:compute_stages | render_stages beforeStages:compute_stages visibilityOptions:MTL4VisibilityOptionDevice];
        step(0U);
        std::ranges::for_each(std::views::indices(commands.size()) | std::views::drop(1U), [&](std::size_t at) {
            [encoder barrierAfterEncoderStages:compute_stages beforeEncoderStages:compute_stages visibilityOptions:MTL4VisibilityOptionDevice];
            step(at);
        });
        [encoder endEncoding];
    });
}

auto encode_sampled(id<MTLCommandBuffer> _Nonnull command_buffer, const std::variant<Kernel, Fill, Copy, Compiled_render>& command, const Sample_buffers& buffers, Sample_window window)
    -> std::expected<void, Compute_error> {
    const auto blit = [&](auto work) -> std::expected<void, Compute_error> {
        return present([command_buffer blitCommandEncoderWithDescriptor:sampled_pass([MTLBlitPassDescriptor new], buffers, window)], Compute_failure::command, "Cannot create legacy blit encoder")
            .transform([&](id<MTLBlitCommandEncoder> _Nonnull encoder) {
                std::invoke(work, encoder);
                [encoder endEncoding];
            });
    };
    const Overloaded encode{
        [&](const Kernel& kernel) -> std::expected<void, Compute_error> {
            return present(
                [command_buffer computeCommandEncoderWithDescriptor:sampled_pass([MTLComputePassDescriptor new], buffers, window)], Compute_failure::command, "Cannot create legacy compute encoder")
                .transform([&](id<MTLComputeCommandEncoder> _Nonnull encoder) {
                    const Dispatch& dispatch = kernel.dispatch;
                    auto resources = dispatch.indirect_resources | std::views::filter([](id<MTLAllocation> allocation) { return [allocation conformsToProtocol:@protocol(MTLResource)]; });
                    std::ranges::for_each(dispatch.buffers, [encoder](const Buffer_binding& binding) { [encoder setBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                    std::ranges::for_each(dispatch.textures, [encoder](const Texture_binding& binding) { [encoder setTexture:binding.texture atIndex:binding.index]; });
                    std::ranges::for_each(resources, [encoder](id<MTLAllocation> resource) { [encoder useResource:static_cast<id<MTLResource>>(resource) usage:MTLResourceUsageRead]; });
                    launch(encoder, kernel);
                    [encoder endEncoding];
                });
        },
        [&](const Fill& fill) { return blit([&fill](id<MTLBlitCommandEncoder> _Nonnull encoder) { [encoder fillBuffer:fill.buffer range:NSMakeRange(0U, fill.buffer.length) value:fill.value]; }); },
        [&](const Copy& copy) {
            return blit([&copy](id<MTLBlitCommandEncoder> _Nonnull encoder) {
                [encoder copyFromBuffer:copy.source sourceOffset:0U toBuffer:copy.destination destinationOffset:0U size:std::min(copy.source.length, copy.destination.length)];
            });
        },
        [&](const Compiled_render& render) -> std::expected<void, Compute_error> {
            const auto pass = sampled_pass([MTLRenderPassDescriptor new], buffers, window);
            attach_colors(pass.colorAttachments, render.colors);
            return present([command_buffer renderCommandEncoderWithDescriptor:pass], Compute_failure::command, "Cannot create legacy render encoder")
                .transform([&](id<MTLRenderCommandEncoder> _Nonnull encoder) {
                    std::ranges::for_each(render.draws, [encoder](const Compiled_draw& compiled) {
                        std::ranges::for_each(
                            compiled.draw.vertex_buffers, [encoder](const Buffer_binding& binding) { [encoder setVertexBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                        std::ranges::for_each(
                            compiled.draw.fragment_buffers, [encoder](const Buffer_binding& binding) { [encoder setFragmentBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                        std::ranges::for_each(compiled.draw.fragment_textures, [encoder](const Texture_binding& binding) { [encoder setFragmentTexture:binding.texture atIndex:binding.index]; });
                        launch(encoder, compiled);
                    });
                    [encoder endEncoding];
                });
        },
    };
    return command.visit(encode);
}

auto sampled_reading(const Sample_buffers& buffers, NSUInteger sample_count, double ns_per_gpu_tick, double fallback_ns) -> Sample_buffer_reading {
    const auto ends = [sample_count]<typename Result>(std::type_identity<Result>, id<MTLCounterSampleBuffer> _Nullable buffer) {
        return entries_at<Result>([buffer resolveCounterRange : NSMakeRange(0U, sample_count)], std::array<NSUInteger, 2> { 0U, sample_count - 1U });
    };
    const auto elapsed = [](const auto& window, auto counter) -> std::optional<std::uint64_t> {
        return window.and_then([counter](const auto& edges) -> std::optional<std::uint64_t> {
            const std::uint64_t begin = edges.front().*counter;
            const std::uint64_t end = edges.back().*counter;
            return begin != MTLCounterErrorValue && end != MTLCounterErrorValue && end >= begin ? std::optional{end - begin} : std::nullopt;
        });
    };
    const auto stages = ends(std::type_identity<MTLCounterResultStageUtilization>{}, buffers.stage_utilization);
    const auto statistics = ends(std::type_identity<MTLCounterResultStatistic>{}, buffers.statistic);
    return Sample_buffer_reading{
        .gpu_ns = elapsed(ends(std::type_identity<MTLCounterResultTimestamp>{}, buffers.timestamp), &MTLCounterResultTimestamp::timestamp)
            .transform([ns_per_gpu_tick](std::uint64_t ticks) { return static_cast<double>(ticks) * ns_per_gpu_tick; })
            .value_or(fallback_ns),
        .total_cycles = elapsed(stages, &MTLCounterResultStageUtilization::totalCycles),
        .vertex_cycles = elapsed(stages, &MTLCounterResultStageUtilization::vertexCycles),
        .fragment_cycles = elapsed(stages, &MTLCounterResultStageUtilization::fragmentCycles),
        .render_target_cycles = elapsed(stages, &MTLCounterResultStageUtilization::renderTargetCycles),
        .compute_invocations = elapsed(statistics, &MTLCounterResultStatistic::computeKernelInvocations),
        .vertex_invocations = elapsed(statistics, &MTLCounterResultStatistic::vertexInvocations),
        .fragment_invocations = elapsed(statistics, &MTLCounterResultStatistic::fragmentInvocations),
        .fragments_passed = elapsed(statistics, &MTLCounterResultStatistic::fragmentsPassed),
    };
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_commit::wait() const -> std::expected<Commit_timing, Compute_error> {
    const auto begin = clock_();
    const bool landed = settled(*report_);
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
                    bindings.maxBufferBindCount = bind_slots;
                    bindings.maxTextureBindCount = bind_slots;
                    bindings.initializeBindings = YES;
                    NSError* error = nil;
                    const auto made = [device newArgumentTableWithDescriptor:bindings error:&error];
                    return present(made, Compute_failure::binding, "Cannot create MTL4ArgumentTable", error);
                };
                const auto make_heap = [device] -> std::expected<id<MTL4CounterHeap>, Compute_error> {
                    MTL4CounterHeapDescriptor* const descriptor = [MTL4CounterHeapDescriptor new];
                    descriptor.type = MTL4CounterHeapTypeTimestamp;
                    descriptor.count = counter_heap_entries;
                    NSError* error = nil;
                    const auto made = [device newCounterHeapWithDescriptor:descriptor error:&error];
                    return present(made, Compute_failure::command, "Cannot create MTL4CounterHeap", error);
                };
                std::array<id<MTL4CommandAllocator>, ring_depth> allocators{};
                std::array<id<MTL4CommandBuffer>, ring_depth> commands{};
                std::ranges::generate(allocators, [device] { return [device newCommandAllocator]; });
                std::ranges::generate(commands, [device] { return [device newCommandBuffer]; });
                const auto queue = present([device newMTL4CommandQueue], Compute_failure::queue, "Cannot create MTL4CommandQueue");
                const auto legacy_queue = queue.and_then([device](id<MTL4CommandQueue>) { return present([device newCommandQueue], Compute_failure::queue, "Cannot create MTLCommandQueue"); });
                const auto library = legacy_queue.and_then([&](id<MTLCommandQueue>) { return load_library(device, library_path); });
                const auto compiler = library.and_then([&](id<MTLLibrary>) {
                    NSError* error = nil;
                    const auto made = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
                    return present(made, Compute_failure::pipeline, "Cannot create MTL4Compiler", error);
                });
                const auto compute_table = compiler.and_then([&](id<MTL4Compiler>) { return make_table(); });
                const auto vertex_table = compute_table.and_then([&](id<MTL4ArgumentTable>) { return make_table(); });
                const auto fragment_table = vertex_table.and_then([&](id<MTL4ArgumentTable>) { return make_table(); });
                const auto heaps =
                    fragment_table.and_then([&](id<MTL4ArgumentTable>) { return collected(std::views::indices(ring_depth) | std::views::transform([&](std::size_t) { return make_heap(); })); });
                const auto ready = heaps.and_then([&](const std::vector<id<MTL4CounterHeap>>&) {
                    return require(
                        !std::ranges::contains(allocators, nil) && !std::ranges::contains(commands, nil), Compute_failure::command, "Cannot create Metal 4 command allocators and command buffers");
                });
                return ready.transform([&] {
                    std::array<id<MTL4CounterHeap>, ring_depth> counter_heaps{};
                    std::ranges::copy(*heaps, counter_heaps.begin());
                    return Compute_harness{std::make_shared<State>(State{
                        .library_path = library_path,
                        .device = device,
                        .queue = *queue,
                        .legacy_queue = *legacy_queue,
                        .library = *library,
                        .compiler = *compiler,
                        .compute_table = *compute_table,
                        .vertex_table = *vertex_table,
                        .fragment_table = *fragment_table,
                        .allocators = allocators,
                        .commands = commands,
                        .counter_heaps = counter_heaps,
                    })};
                });
            });
    }
}

auto Compute_harness::device() const noexcept -> id<MTLDevice> _Nonnull { return state_->device; }

auto Compute_harness::library() const noexcept -> id<MTLLibrary> _Nonnull { return state_->library; }

auto Compute_harness::queue() const noexcept -> id<MTL4CommandQueue> _Nonnull { return state_->queue; }

auto Compute_harness::library_path() const noexcept -> const std::filesystem::path& { return state_->library_path; }

auto Compute_harness::buffer(std::span<const std::byte> bytes) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(!bytes.empty() && bytes.size() <= state_->device.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, bytes] {
            return present([state_->device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(length != 0U && length <= state_->device.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, length] {
            return present([state_->device newBufferWithLength:length options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::footprint(MTLSize extent, MTLPixelFormat format, NSUInteger pitch) const -> std::optional<Footprint> {
    const auto [block, component, channels] = pixel_format_layout(format, MTLBlitOptionNone);
    NSUInteger row{};
    const bool fits = nonempty(extent) && extent.depth == 1 && block.bytes != 0 && !ckd_mul(&row, 1 + (extent.width - 1) / block.width, block.bytes);
    const auto stride = pitch == 0 ? row : pitch;
    const auto maximum_row_blocks = pixel_transfer_maximum_row_blocks(state_->device, MTLTextureType2D, block);
    NSUInteger preceding{};
    NSUInteger total{};
    return fits && stride >= row && stride % block.bytes == 0 && stride / block.bytes <= maximum_row_blocks && !ckd_mul(&preceding, stride, (extent.height - 1) / block.height)
                   && !ckd_add(&total, preceding, row)
               ? std::optional{Footprint{.row_bytes = stride, .required_bytes = total, .block_bytes = block.bytes, .channels = channels, .component = component}}
               : std::nullopt;
}

auto Compute_harness::texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial, NSUInteger bytes_per_row) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const auto layout = initial.empty() ? std::nullopt : footprint(extent, format, bytes_per_row);
        const bool upload = initial.empty() ? bytes_per_row == 0 : layout && layout->required_bytes <= initial.size();
        return require(nonempty(extent) && extent.depth == 1 && format != MTLPixelFormatInvalid && format != MTLPixelFormatUnspecialized,
            Compute_failure::texture,
            "Expected a nonempty 2D texture with a concrete format")
            .and_then([&] { return require(upload, Compute_failure::texture, "Initial image has an invalid size or row stride"); })
            .and_then([&] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = usage;
                return present([state_->device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture");
            })
            .transform([&](id<MTLTexture> _Nonnull made) {
                std::ranges::for_each(layout,
                    [&](const Footprint& image) { [made replaceRegion:MTLRegionMake2D(0, 0, extent.width, extent.height) mipmapLevel:0 withBytes:initial.data() bytesPerRow:image.row_bytes]; });
                return made;
            });
    }
}

auto Compute_harness::texture_array(MTLSize extent, NSUInteger slices, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const auto layout = initial.empty() ? std::nullopt : footprint(extent, format, 0U);
        const bool upload = initial.empty() || (layout && layout->required_bytes * slices <= initial.size());
        return require(nonempty(extent) && extent.depth == 1 && slices != 0U && format != MTLPixelFormatInvalid && format != MTLPixelFormatUnspecialized,
            Compute_failure::texture,
            "Expected a nonempty 2D texture array with a concrete format")
            .and_then([&] { return require(upload, Compute_failure::texture, "Initial array image has an invalid byte length"); })
            .and_then([&] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
                descriptor.textureType = MTLTextureType2DArray;
                descriptor.arrayLength = slices;
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = usage;
                return present([state_->device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared 2D texture array");
            })
            .transform([&](id<MTLTexture> _Nonnull made) {
                std::ranges::for_each(layout, [&](const Footprint& image) {
                    std::ranges::for_each(std::views::indices(slices), [&](NSUInteger slice) {
                        [made replaceRegion:MTLRegionMake2D(0, 0, extent.width, extent.height)
                                mipmapLevel:0
                                      slice:slice
                                  withBytes:initial.subspan(slice * image.required_bytes, image.required_bytes).data()
                                bytesPerRow:image.row_bytes
                              bytesPerImage:image.required_bytes];
                    });
                });
                return made;
            });
    }
}

auto Compute_harness::memoryless_texture(MTLSize extent, MTLPixelFormat format) const -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        return require(nonempty(extent) && extent.depth == 1 && format != MTLPixelFormatInvalid, Compute_failure::texture, "Expected a nonempty 2D memoryless texture").and_then([&] {
            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
            descriptor.storageMode = MTLStorageModeMemoryless;
            descriptor.usage = MTLTextureUsageRenderTarget;
            return present([state_->device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate memoryless render target texture");
        });
    }
}

auto Compute_harness::heap(NSUInteger size, MTLStorageMode storage) const -> std::expected<id<MTLHeap>, Compute_error> {
    @autoreleasepool {
        return require(size != 0U, Compute_failure::buffer, "Expected a nonempty Metal heap").and_then([&] {
            MTLHeapDescriptor* const descriptor = [MTLHeapDescriptor new];
            descriptor.type = MTLHeapTypeAutomatic;
            descriptor.storageMode = storage;
            descriptor.size = size;
            return present([state_->device newHeapWithDescriptor:descriptor], Compute_failure::buffer, "Cannot allocate MTLHeap");
        });
    }
}

auto Compute_harness::residency_scope(std::span<const id<MTLAllocation>> allocations, const std::function<std::chrono::steady_clock::time_point()>& clock) const
    -> std::expected<Residency_scope, Compute_error> {
    @autoreleasepool {
        MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
        descriptor.initialCapacity = std::max<NSUInteger>(1U, allocations.size());
        NSError* error = nil;
        const id<MTLResidencySet> made = [state_->device newResidencySetWithDescriptor:descriptor error:&error];
        return present(made, Compute_failure::buffer, "Cannot create workload MTLResidencySet", error).transform([&](id<MTLResidencySet> _Nonnull set) {
            std::ranges::for_each(
                allocations | std::views::filter([](id<MTLAllocation> allocation) { return allocation != nil; }), [set](id<MTLAllocation> _Nonnull allocation) { [set addAllocation:allocation]; });
            const auto start = clock();
            [set commit];
            [set requestResidency];
            [state_->queue addResidencySet:set];
            const double residency_ns = std::chrono::duration<double, std::nano>{clock() - start}.count();
            NSArray<id<MTLAllocation>>* const held = set.allAllocations;
            return Residency_scope{
                state_->queue,
                set,
                Residency_metrics{
                    .residency_ns = residency_ns,
                    .residency_bytes = set.allocatedSize,
                    .resource_bytes = std::ranges::fold_left(std::views::indices(held.count), NSUInteger{0U}, [held](NSUInteger sum, NSUInteger at) { return sum + held[at].allocatedSize; }),
                    .allocation_count = set.allocationCount,
                },
            };
        });
    }
}

auto Compute_harness::compile(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps) const
    -> std::expected<std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const auto kernel_pipeline = [&held](const Dispatch& dispatch) {
            return cached(held.pipelines, pipeline_key(dispatch), [&] {
                return pipeline_descriptor(held.library, dispatch).and_then([&](MTL4ComputePipelineDescriptor* _Nonnull descriptor) {
                    descriptor.options = reflected();
                    NSError* error = nil;
                    const auto made = [held.compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                    return present(made, Compute_failure::pipeline, std::format("Cannot create pipeline for {}", dispatch.entry), error);
                });
            });
        };
        const auto draw_pipeline = [&held](const Render_draw& draw, std::span<const MTLPixelFormat> formats) {
            return cached(held.render_pipelines, pipeline_key(draw, formats), [&] {
                return pipeline_descriptor(held.library, draw, formats).and_then([&](MTL4RenderPipelineDescriptor* _Nonnull descriptor) {
                    descriptor.options = reflected();
                    NSError* error = nil;
                    const auto made = [held.compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                    return present(made, Compute_failure::pipeline, std::format("Cannot create render pipeline for {}+{}", draw.vertex_entry, draw.fragment_entry), error);
                });
            });
        };
        const Overloaded resolve{
            [&](const Dispatch& dispatch) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                return require(nonempty(dispatch.threadgroups.value_or(dispatch.grid)), Compute_failure::grid, "Dispatch grid must be nonempty")
                    .and_then([&] { return require(valid_bindings(held.device, dispatch), Compute_failure::binding, "Expected valid buffers and textures in unique slots on the dispatch device"); })
                    .and_then([&] { return kernel_pipeline(dispatch); })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull made) {
                        const MTLSize sizing_grid = dispatch.threadgroups ? dispatch.threadgroup.value_or(MTLSizeMake(made.threadExecutionWidth, 1, 1)) : dispatch.grid;
                        return required_bindings(made, dispatch).and_then([&] { return resolve_group(sizing_grid, held.device, made, dispatch.threadgroup); }).transform([&](MTLSize group) {
                            return Kernel{.pipeline = made, .group = group, .dispatch = dispatch};
                        });
                    });
            },
            [](const Fill& fill) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> { return fill; },
            [](const Copy& copy) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> { return copy; },
            [&](const Render_pass& render) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                const bool colors_ok =
                    !render.colors.empty() && std::ranges::all_of(render.colors, [&held](const Render_attachment& color) { return color.texture != nil && color.texture.device == held.device; });
                return require(colors_ok && !render.draws.empty(), Compute_failure::binding, "Render pass requires nonempty color attachments and draw commands").and_then([&] {
                    const auto formats = render.colors | std::views::transform([](const Render_attachment& color) { return color.texture.pixelFormat; }) | std::ranges::to<std::vector>();
                    return collected(render.draws | std::views::transform([&](const Render_draw& draw) -> std::expected<Compiled_draw, Compute_error> {
                        return require(valid_buffers(held.device, draw.vertex_buffers) && valid_buffers(held.device, draw.fragment_buffers) && valid_textures(held.device, draw.fragment_textures)
                                           && draw.vertex_count > 0U && draw.instance_count > 0U,
                            Compute_failure::binding,
                            "Expected valid render draw bindings and counts")
                            .and_then([&] { return draw_pipeline(draw, formats); })
                            .transform([&](id<MTLRenderPipelineState> _Nonnull made) { return Compiled_draw{.pipeline = made, .color_formats = formats, .draw = draw}; });
                    })).transform([&](std::vector<Compiled_draw> draws) -> std::variant<Kernel, Fill, Copy, Compiled_render> {
                        return Compiled_render{.label = render.label, .colors = render.colors, .draws = std::move(draws)};
                    });
                });
            },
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
        const std::size_t slot = held.submitted % ring_depth;
        const auto& previous = held.reports[slot];
        return require(!commands.empty(), Compute_failure::command, "Expected a nonempty command buffer")
            .and_then([&] { return require(residency.serves(held.queue), Compute_failure::command, "Residency scope belongs to another harness"); })
            .and_then([&] { return require(previous == nullptr || settled(*previous), Compute_failure::command, "Metal 4 command allocator stayed in flight past the completion timeout"); })
            .and_then([&] {
                const id<MTL4CommandAllocator> allocator = held.allocators[slot];
                const id<MTL4CommandBuffer> command_buffer = held.commands[slot];
                const auto encode_start = clock();
                Timeline timeline{.heap = held.counter_heaps[slot], .mode = mode};
                [allocator reset];
                [command_buffer beginCommandBufferWithAllocator:allocator];
                [(mode == Commit_mode::unmeasured ? nil : timeline.heap) invalidateCounterRange:NSMakeRange(0U, counter_heap_entries)];
                const auto shared_encoder = [mode](const auto& left, const auto& right) { return mode != Commit_mode::pass_timestamps && !is_render(left) && !is_render(right); };
                const auto encoded = std::ranges::fold_left(
                    commands | std::views::chunk_by(shared_encoder), std::expected<std::size_t, Compute_error>{0UZ}, [&](std::expected<std::size_t, Compute_error> done, auto batch) {
                        return done.and_then([&](std::size_t first_index) {
                            const std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> steps{batch};
                            const Overloaded encode{
                                [&](const Compiled_render& render) {
                                    return encode_render(command_buffer, held.vertex_table, held.fragment_table, render, step_label(steps.front(), first_index), timeline);
                                },
                                [&](const auto&) { return encode_compute(command_buffer, held.compute_table, steps, first_index, timeline); },
                            };
                            return steps.front().visit(encode).transform([&] { return first_index + steps.size(); });
                        });
                    });
                [command_buffer endCommandBuffer];
                return encoded.transform([&](std::size_t) {
                    const auto report = std::make_shared<Gpu_commit::Report>();
                    const auto retained = state_;
                    const auto frequency_hz = static_cast<double>([held.device queryTimestampFrequency]);
                    const auto recorded = std::move(timeline);
                    MTL4CommitOptions* const options = [MTL4CommitOptions new];
                    [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
                        const Gpu_interval interval{.start = feedback.GPUStartTime, .end = feedback.GPUEndTime};
                        const bool valid = feedback.error == nil && interval.start > 0.0 && interval.end > interval.start && std::isfinite(interval.end);
                        auto outcome =
                            valid ? std::expected<Commit_timing, Compute_error>{Commit_timing{
                                        .gpu = interval,
                                        .encode_ns = 0.0,
                                        .cpu_wait_ns = 0.0,
                                        .spans = resolved_spans(recorded, frequency_hz),
                                    }}
                                  : std::expected<Commit_timing, Compute_error>{failure(
                                        Compute_failure::command, std::format("{} reported a failed Metal 4 commit or missing GPU interval", retained->device.name.UTF8String), feedback.error)};
                        {
                            const std::scoped_lock guard{report->lock};
                            report->outcome = std::move(outcome);
                        }
                        report->landed.notify_all();
                    }];
                    const std::array<id<MTL4CommandBuffer>, 1> submitted{command_buffer};
                    [held.queue commit:submitted.data() count:submitted.size() options:options];
                    const double encode_ns = std::chrono::duration<double, std::nano>{clock() - encode_start}.count();
                    held.reports[slot] = report;
                    held.submitted += 1U;
                    return Gpu_commit{report, encode_ns, clock};
                });
            });
    }
}

auto Compute_harness::run(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps, Commit_mode mode, const std::function<std::chrono::steady_clock::time_point()>& clock) const
    -> std::expected<Commit_timing, Compute_error> {
    return compile(steps).and_then([&](const auto& commands) {
        return residency_scope(allocations(commands), clock).and_then([&](const Residency_scope& residency) {
            return commit(commands, residency, mode, clock).and_then([](const Gpu_commit& made) { return made.wait(); });
        });
    });
}

auto Compute_harness::dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup, std::span<const Texture_binding> textures) const
    -> std::expected<void, Compute_error> {
    const std::array<std::variant<Dispatch, Fill, Copy, Render_pass>, 1> steps{
        Dispatch{
            .entry = std::string{entry},
            .grid = grid,
            .buffers = bindings | std::ranges::to<std::vector>(),
            .textures = textures | std::ranges::to<std::vector>(),
            .threadgroup = threadgroup,
        },
    };
    return run(steps).transform([](const Commit_timing&) {});
}

auto Compute_harness::sample_counter_pass(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) const -> std::expected<Sample_buffer_reading, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const Counter_capabilities caps = query_counter_capabilities(held.device);
        const NSUInteger sample_count = commands.size() * 2U;
        return require(!commands.empty() && caps.at_stage_boundary && caps.has_timestamp, Compute_failure::feature, "Device lacks stage-boundary MTLCounterSampleBuffer timestamp sampling")
            .and_then([&] { return present([held.legacy_queue commandBuffer], Compute_failure::command, "Cannot create legacy MTLCommandBuffer for counter sampling"); })
            .and_then([&](id<MTLCommandBuffer> _Nonnull command_buffer) -> std::expected<Sample_buffer_reading, Compute_error> {
                const auto sample_buffer = [&](MTLCommonCounterSet set) { return make_sample_buffer(held.device, find_counter_set(held.device, set), sample_count); };
                const Sample_buffers buffers{
                    .timestamp = sample_buffer(MTLCommonCounterSetTimestamp),
                    .stage_utilization = sample_buffer(MTLCommonCounterSetStageUtilization),
                    .statistic = sample_buffer(MTLCommonCounterSetStatistic),
                };
                const auto clocks = [&held] {
                    std::pair<MTLTimestamp, MTLTimestamp> read{};
                    [held.device sampleTimestamps:&read.first gpuTimestamp:&read.second];
                    return read;
                };
                return require(buffers.timestamp != nil, Compute_failure::command, "Cannot allocate timestamp MTLCounterSampleBuffer")
                    .and_then([&] {
                        return std::ranges::fold_left(std::views::indices(commands.size()), std::expected<void, Compute_error>{}, [&](std::expected<void, Compute_error> status, std::size_t at) {
                            return status.and_then([&] { return encode_sampled(command_buffer, commands[at], buffers, Sample_window{.start = at * 2U, .end = (at * 2U) + 1U}); });
                        });
                    })
                    .and_then([&] {
                        const auto [cpu_start, gpu_start] = clocks();
                        [command_buffer commit];
                        [command_buffer waitUntilCompleted];
                        const auto [cpu_end, gpu_end] = clocks();
                        const double ns_per_gpu_tick = cpu_end > cpu_start && gpu_end > gpu_start ? static_cast<double>(cpu_end - cpu_start) / static_cast<double>(gpu_end - gpu_start) : 1.0;
                        return require(command_buffer.status == MTLCommandBufferStatusCompleted, Compute_failure::command, "Counter-sampled command buffer failed", command_buffer.error)
                            .transform([&] { return sampled_reading(buffers, sample_count, ns_per_gpu_tick, (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1.0e9); });
                    });
            });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ns_string(std::string_view text) -> NSString* _Nonnull {
    NSString* const created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created == nil ? @"" : created;
}

auto failure(Compute_failure kind, std::string detail, NSError* _Nullable error) -> std::unexpected<Compute_error> {
    const char* message = error.localizedDescription.UTF8String;
    return std::unexpected{Compute_error{.kind = kind, .detail = message == nullptr ? std::move(detail) : std::format("{}: {}", detail, message)}};
}

auto require(bool holds, Compute_failure kind, std::string detail, NSError* _Nullable error) -> std::expected<void, Compute_error> {
    return holds ? std::expected<void, Compute_error>{} : std::expected<void, Compute_error>{failure(kind, std::move(detail), error)};
}

auto pipeline_key(const Dispatch& dispatch) -> std::string {
    const Stitched_graph stitched = dispatch.stitched.value_or(Stitched_graph{});
    const auto constants = dispatch.constants | std::views::transform([](const Function_constant& constant) {
        return constant.value.visit([&constant]<typename Value>(const Value& value) { return std::format("{}:{}={}", constant.index, std::to_underlying(scalar_type<Value>()), value); });
    });
    return std::format("{}|{}|{}|{}|{}", dispatch.entry, stitched.function_name, stitched.next_step, stitched.steps, constants);
}

auto pipeline_key(const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::string {
    const auto formats = color_formats | std::views::transform([](MTLPixelFormat format) { return std::to_underlying(format); });
    return std::format("{}+{}|{}|{}", draw.vertex_entry, draw.fragment_entry, formats, draw.write_masks);
}

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Dispatch& dispatch) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    return library_function(library, dispatch.entry).and_then([&](MTL4LibraryFunctionDescriptor* _Nonnull entry) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
        MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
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
            descriptor.vertexFunctionDescriptor = vertex;
            descriptor.fragmentFunctionDescriptor = fragment;
            std::ranges::for_each(std::views::indices(color_formats.size()), [&](std::size_t at) {
                descriptor.colorAttachments[at].pixelFormat = color_formats[at];
                descriptor.colorAttachments[at].writeMask = at < draw.write_masks.size() ? draw.write_masks[at] : MTLColorWriteMaskAll;
            });
            return descriptor;
        });
    });
}

auto allocations(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> std::vector<id<MTLAllocation>> {
    std::vector<id<MTLAllocation>> listed;
    const auto add = [&listed](const auto& rows, auto held) { std::ranges::for_each(rows, [&listed, held](const auto& row) { listed.push_back(row.*held); }); };
    const Overloaded gather{
        [&](const Kernel& kernel) {
            add(kernel.dispatch.buffers, &Buffer_binding::buffer);
            add(kernel.dispatch.textures, &Texture_binding::texture);
            listed.append_range(kernel.dispatch.indirect_resources);
        },
        [&](const Fill& fill) { listed.push_back(fill.buffer); },
        [&](const Copy& copy) { listed.append_range(std::array<id<MTLAllocation>, 2>{copy.source, copy.destination}); },
        [&](const Compiled_render& render) {
            add(render.colors, &Render_attachment::texture);
            std::ranges::for_each(render.draws, [&](const Compiled_draw& compiled) {
                add(compiled.draw.vertex_buffers, &Buffer_binding::buffer);
                add(compiled.draw.fragment_buffers, &Buffer_binding::buffer);
                add(compiled.draw.fragment_textures, &Texture_binding::texture);
            });
        },
    };
    std::ranges::for_each(commands, [&gather](const auto& command) { command.visit(gather); });
    return listed;
}

auto select_device() -> std::expected<id<MTLDevice>, Compute_error> {
    @autoreleasepool {
        NSArray<id<MTLDevice>>* const listed = MTLCopyAllDevices();
        const auto candidates = std::views::indices(listed.count);
        const auto best = std::ranges::max_element(candidates, {}, [listed](NSUInteger at) { return family_rank(listed[at]); });
        return present(best != candidates.end() ? listed[*best] : MTLCreateSystemDefaultDevice(), Compute_failure::device, "No Metal device");
    }
}

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error> {
    return require(holds, Compute_failure::feature, std::format("{} lacks {}", device.name.UTF8String, capability));
}

auto supporting(id<MTLDevice> _Nonnull device, std::span<const Gpu_feature> features) -> std::expected<void, Compute_error> {
    const auto missing = std::ranges::find_if(features, [device](Gpu_feature feature) { return ![device supportsFamily:feature_rows[std::to_underlying(feature)].family]; });
    return missing == features.end() ? std::expected<void, Compute_error>{} : supporting(device, described(*missing), false);
}

auto query_counter_capabilities(id<MTLDevice> _Nonnull device) -> Counter_capabilities {
    return Counter_capabilities{
        .has_timestamp = find_counter_set(device, MTLCommonCounterSetTimestamp) != nil,
        .has_stage_utilization = find_counter_set(device, MTLCommonCounterSetStageUtilization) != nil,
        .has_statistic = find_counter_set(device, MTLCommonCounterSetStatistic) != nil,
        .at_stage_boundary = static_cast<bool>([device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]),
        .at_draw_boundary = static_cast<bool>([device supportsCounterSampling:MTLCounterSamplingPointAtDrawBoundary]),
        .at_dispatch_boundary = static_cast<bool>([device supportsCounterSampling:MTLCounterSamplingPointAtDispatchBoundary]),
        .at_tile_dispatch_boundary = static_cast<bool>([device supportsCounterSampling:MTLCounterSamplingPointAtTileDispatchBoundary]),
        .at_blit_boundary = static_cast<bool>([device supportsCounterSampling:MTLCounterSamplingPointAtBlitBoundary]),
    };
}

auto heap_buffer(id<MTLHeap> _Nonnull backing, NSUInteger length) -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        const MTLResourceOptions options = backing.storageMode == MTLStorageModePrivate ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared;
        return require(length != 0U, Compute_failure::buffer, "Expected a nonempty heap buffer").and_then([&] {
            return present([backing newBufferWithLength:length options:options], Compute_failure::buffer, "Cannot allocate buffer from MTLHeap");
        });
    }
}

auto heap_texture(id<MTLHeap> _Nonnull backing, MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        return require(nonempty(extent) && extent.depth == 1 && format != MTLPixelFormatInvalid, Compute_failure::texture, "Expected a nonempty 2D heap texture").and_then([&] {
            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
            descriptor.storageMode = backing.storageMode;
            descriptor.usage = usage;
            return present([backing newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate texture from MTLHeap");
        });
    }
}

}
