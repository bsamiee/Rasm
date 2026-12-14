#include "metal/compute.hpp"

#include <stdckdint.h>

#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <format>
#include <map>
#include <mutex>
#include <variant>

#include "graphics/imaging/pixel_format.h"

namespace rasm::test::metal {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Feature_row {
    MTLGPUFamily family;
    std::string_view operations;
};

struct Timestamp_span {
    std::string label;
    NSUInteger start_index;
    NSUInteger end_index;
    bool is_stage;
};

struct Resolved_timestamps {
    std::vector<Pass_timing> passes;
    std::vector<Pass_timing> stages;
};

struct Sample_buffers {
    id<MTLCounterSampleBuffer> _Nullable timestamp{nil};
    id<MTLCounterSampleBuffer> _Nullable stage_utilization{nil};
    id<MTLCounterSampleBuffer> _Nullable statistic{nil};
    NSUInteger sample_count{0U};
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array feature_rows{
    Feature_row{.family = MTLGPUFamilyApple4, .operations = "quad-scoped permute operations"},
    Feature_row{.family = MTLGPUFamilyApple6, .operations = "quad-scoped ballot operation"},
    Feature_row{.family = MTLGPUFamilyApple7, .operations = "quad-scoped reduction operations"},
    Feature_row{.family = MTLGPUFamilyApple6, .operations = "SIMD-scoped permute operations"},
    Feature_row{.family = MTLGPUFamilyApple7, .operations = "SIMD-scoped reduction operations"},
    Feature_row{.family = MTLGPUFamilyApple7, .operations = "SIMD-scoped matrix multiply operations"},
};
static_assert(feature_rows.size() == std::to_underlying(Gpu_feature::simd_matrix) + 1U);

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
constexpr MTLStages ordered_stages = MTLStageDispatch | MTLStageBlit | MTLStageVertex | MTLStageFragment;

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
    id<MTLResidencySet> _Nonnull residency;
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
    const auto [family, operations] = feature_rows[std::to_underlying(feature)];
    return std::format("{} of MTLGPUFamilyApple{}", operations, family - MTLGPUFamilyApple1 + 1);
}

auto ns_string(std::string_view text) -> NSString* _Nonnull {
    NSString* const created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created == nil ? @"" : created;
}

auto failure(Compute_failure kind, std::string detail, NSError* error = nil) -> std::unexpected<Compute_error> {
    const char* message = error.localizedDescription.UTF8String;
    return std::unexpected{Compute_error{.kind = kind, .detail = message == nullptr ? std::move(detail) : std::format("{}: {}", detail, message)}};
}

auto require(bool holds, Compute_failure kind, std::string detail, NSError* error = nil) -> std::expected<void, Compute_error> {
    return holds ? std::expected<void, Compute_error>{} : std::expected<void, Compute_error>{failure(kind, std::move(detail), error)};
}

template <typename Handle>
auto present(Handle value, Compute_failure kind, std::string detail, NSError* error = nil) -> std::expected<Handle, Compute_error> {
    return value != nil ? std::expected<Handle, Compute_error>{value} : std::expected<Handle, Compute_error>{failure(kind, std::move(detail), error)};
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

auto constant_key(std::span<const Function_constant> constants) -> std::string {
    return std::ranges::fold_left(constants, std::string{}, [](std::string held, const Function_constant& entry) {
        const Overloaded encode{
            [](bool flag) { return std::format("b{}", flag ? 1 : 0); },
            [](std::uint32_t value) { return std::format("u{}", value); },
            [](std::int32_t value) { return std::format("i{}", value); },
            [](float value) { return std::format("f{:a}", value); },
        };
        return std::format("{};{}={}", std::move(held), entry.index, entry.value.visit(encode));
    });
}

auto stitched_key(const std::optional<Stitched_graph>& stitched) -> std::string {
    return stitched ? std::ranges::fold_left(stitched->steps,
                          std::format("{}@{}:", stitched->function_name, stitched->next_step),
                          [](std::string held, const std::string& step) { return std::format("{},{}", std::move(held), step); })
                    : std::string{};
}

auto compute_cache_key(const Dispatch& dispatch) -> std::string { return std::format("{}|{}|{}", dispatch.entry, stitched_key(dispatch.stitched), constant_key(dispatch.constants)); }

auto render_cache_key(const Render_draw& draw, std::span<const Render_attachment> colors) -> std::string {
    const auto formats = std::ranges::fold_left(
        colors, std::string{}, [](std::string held, const Render_attachment& attachment) { return std::format("{},{}", std::move(held), static_cast<unsigned long>(attachment.texture.pixelFormat)); });
    const auto masks =
        std::ranges::fold_left(draw.write_masks, std::string{}, [](std::string held, MTLColorWriteMask mask) { return std::format("{},{}", std::move(held), static_cast<unsigned long>(mask)); });
    return std::format("{}+{}|{}|{}", draw.vertex_entry, draw.fragment_entry, formats, masks);
}

auto make_function_descriptor(id<MTLLibrary> _Nonnull library, std::string_view entry, std::span<const Function_constant> constants) -> MTL4FunctionDescriptor* _Nonnull {
    MTL4LibraryFunctionDescriptor* const base = [MTL4LibraryFunctionDescriptor new];
    base.name = ns_string(entry);
    base.library = library;
    return constants.empty() ? static_cast<MTL4FunctionDescriptor* _Nonnull>(base) : [&]()->MTL4FunctionDescriptor* _Nonnull {
        MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
        std::ranges::for_each(constants, [values](const Function_constant& item) {
            const Overloaded assign{
                [values, index = item.index](bool value) {
                    const BOOL flag = value ? YES : NO;
                    [values setConstantValue:&flag type:MTLDataTypeBool atIndex:index];
                },
                [values, index = item.index](std::uint32_t value) { [values setConstantValue:&value type:MTLDataTypeUInt atIndex:index]; },
                [values, index = item.index](std::int32_t value) { [values setConstantValue:&value type:MTLDataTypeInt atIndex:index]; },
                [values, index = item.index](float value) { [values setConstantValue:&value type:MTLDataTypeFloat atIndex:index]; },
            };
            item.value.visit(assign);
        });
        MTL4SpecializedFunctionDescriptor* const specialized = [MTL4SpecializedFunctionDescriptor new];
        specialized.functionDescriptor = base;
        specialized.constantValues = values;
        return specialized;
    }
    ();
}

auto build_stitched_descriptor(id<MTLLibrary> _Nonnull library, const Stitched_graph& stitched) -> std::expected<MTL4StitchedFunctionDescriptor*, Compute_error> {
    return require(!stitched.function_name.empty() && !stitched.steps.empty(), Compute_failure::pipeline, "Stitched graph requires a function name and at least one step").and_then([&] {
        std::vector<std::string> unique_names = stitched.steps;
        std::ranges::for_each(stitched.steps.size() > 1U ? std::optional{stitched.next_step} : std::nullopt, [&unique_names](const std::string& name) { unique_names.push_back(name); });
        std::ranges::sort(unique_names);
        const auto trailing = std::ranges::unique(unique_names);
        unique_names.erase(trailing.begin(), trailing.end());
        const auto missing = std::ranges::find_if(unique_names, [library](const std::string& name) { return [library newFunctionWithName:ns_string(name)] == nil; });
        return require(missing == unique_names.end(), Compute_failure::function, missing == unique_names.end() ? std::string{} : std::format("No Metal stitchable function named {}", *missing))
            .transform([&] {
                MTLFunctionStitchingInputNode* const color_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:0U];
                MTLFunctionStitchingInputNode* const position_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:1U];
                MTLFunctionStitchingInputNode* const extent_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:2U];
                MTLFunctionStitchingInputNode* const record_arg = [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:3U];
                NSMutableArray<MTLFunctionStitchingFunctionNode*>* const nodes = [NSMutableArray new];
                MTLFunctionStitchingFunctionNode* const first = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(stitched.steps.front())
                                                                                                             arguments:@[ color_arg, position_arg, extent_arg, record_arg ]
                                                                                                   controlDependencies:@[]];
                [nodes addObject:first];
                struct Chain_state {
                    id<MTLFunctionStitchingNode> _Nonnull color;
                    id<MTLFunctionStitchingNode> _Nonnull record;
                };
                const Chain_state final_state =
                    std::ranges::fold_left(stitched.steps | std::views::drop(1U), Chain_state{.color = first, .record = record_arg}, [&](Chain_state held, const std::string& step_name) {
                        MTLFunctionStitchingFunctionNode* const advance = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(stitched.next_step)
                                                                                                                       arguments:@[ held.record ]
                                                                                                             controlDependencies:@[]];
                        MTLFunctionStitchingFunctionNode* const applied = [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(step_name)
                                                                                                                       arguments:@[ held.color, position_arg, extent_arg, advance ]
                                                                                                             controlDependencies:@[]];
                        [nodes addObject:advance];
                        [nodes addObject:applied];
                        return Chain_state{.color = applied, .record = advance};
                    });
                MTLFunctionStitchingGraph* const graph = [[MTLFunctionStitchingGraph alloc] initWithFunctionName:ns_string(stitched.function_name)
                                                                                                           nodes:nodes
                                                                                                      outputNode:static_cast<MTLFunctionStitchingFunctionNode*>(final_state.color)
                                                                                                      attributes:@[]];
                NSMutableArray<MTL4FunctionDescriptor*>* const descriptors = [NSMutableArray arrayWithCapacity:unique_names.size()];
                std::ranges::for_each(unique_names, [&](const std::string& name) { [descriptors addObject:make_function_descriptor(library, name, {})]; });
                MTL4StitchedFunctionDescriptor* const descriptor = [MTL4StitchedFunctionDescriptor new];
                descriptor.functionGraph = graph;
                descriptor.functionDescriptors = descriptors;
                return descriptor;
            });
    });
}

auto settled(Gpu_commit::Report& report) -> bool {
    std::unique_lock held{report.lock};
    return report.landed.wait_for(held, completion_timeout, [&report] { return report.outcome.has_value(); });
}

auto resolve_counter_heap(id<MTL4CounterHeap> _Nonnull heap, NSUInteger used_entries, std::span<const Timestamp_span> spans, double frequency_hz) -> Resolved_timestamps {
    return used_entries == 0U || frequency_hz <= 0.0 ? Resolved_timestamps{} : [&] {
        NSData* const raw = [heap resolveCounterRange:NSMakeRange(0U, used_entries)];
        const NSUInteger entry_count = raw == nil ? 0U : raw.length / sizeof(MTL4TimestampHeapEntry);
        const auto bytes = raw == nil ? std::span<const std::byte>{} : std::span<const std::byte>{static_cast<const std::byte*>(raw.bytes), raw.length};
        const auto tick_at = [&](NSUInteger index) -> std::uint64_t {
            return index < entry_count ? [&] {
                std::array<std::byte, sizeof(MTL4TimestampHeapEntry)> slot{};
                std::ranges::copy(bytes.subspan(index * sizeof(MTL4TimestampHeapEntry), sizeof(MTL4TimestampHeapEntry)), slot.begin());
                return std::bit_cast<MTL4TimestampHeapEntry>(slot).timestamp;
            }()
                                       : 0ULL;
        };
        const double ns_per_tick = 1.0e9 / frequency_hz;
        return std::ranges::fold_left(spans, Resolved_timestamps{}, [&](Resolved_timestamps held, const Timestamp_span& span) {
            const std::uint64_t begin_tick = tick_at(span.start_index);
            const std::uint64_t end_tick = tick_at(span.end_index);
            const double elapsed_ns = begin_tick > 0ULL && end_tick > begin_tick ? static_cast<double>(end_tick - begin_tick) * ns_per_tick : 0.0;
            (span.is_stage ? held.stages : held.passes).push_back(Pass_timing{.label = span.label, .ns = elapsed_ns});
            return held;
        });
    }();
}

auto find_counter_set(id<MTLDevice> _Nonnull device, MTLCommonCounterSet target) -> id<MTLCounterSet> _Nullable {
    NSArray<id<MTLCounterSet>>* const sets = device.counterSets;
    const auto indices = std::views::indices(sets.count);
    const auto found = std::ranges::find_if(indices, [sets, target](NSUInteger at) { return [sets[at].name isEqualToString:target]; });
    return found != indices.end() ? sets[*found] : nil;
}

auto make_sample_buffer(id<MTLDevice> _Nonnull device, id<MTLCounterSet> _Nullable counter_set, NSUInteger sample_count) -> id<MTLCounterSampleBuffer> _Nullable {
    return counter_set == nil || sample_count == 0U ? nil : [&]()->id<MTLCounterSampleBuffer> _Nullable {
        MTLCounterSampleBufferDescriptor* const descriptor = [MTLCounterSampleBufferDescriptor new];
        descriptor.counterSet = counter_set;
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.sampleCount = sample_count;
        NSError* error = nil;
        const id<MTLCounterSampleBuffer> made = [device newCounterSampleBufferWithDescriptor:descriptor error:&error];
        return error == nil ? made : nil;
    }
    ();
}

template <typename Attachments>
auto attach_sample_buffers(Attachments* _Nonnull attachments, const Sample_buffers& buffers, NSUInteger start_index, NSUInteger end_index) -> void {
    const std::array<id<MTLCounterSampleBuffer>, 3> slots{buffers.timestamp, buffers.stage_utilization, buffers.statistic};
    std::ranges::for_each(std::views::indices(slots.size()), [&](std::size_t idx) {
        std::ranges::for_each(slots[idx] != nil ? std::optional{slots[idx]} : std::nullopt, [&](id<MTLCounterSampleBuffer> _Nonnull sample_buffer) {
            attachments[idx].sampleBuffer = sample_buffer;
            attachments[idx].startOfEncoderSampleIndex = start_index;
            attachments[idx].endOfEncoderSampleIndex = end_index;
        });
    });
}

auto attach_render_sample_buffers(MTLRenderPassSampleBufferAttachmentDescriptorArray* _Nonnull attachments, const Sample_buffers& buffers, NSUInteger start_index, NSUInteger end_index) -> void {
    const std::array<id<MTLCounterSampleBuffer>, 3> slots{buffers.timestamp, buffers.stage_utilization, buffers.statistic};
    std::ranges::for_each(std::views::indices(slots.size()), [&](std::size_t idx) {
        std::ranges::for_each(slots[idx] != nil ? std::optional{slots[idx]} : std::nullopt, [&](id<MTLCounterSampleBuffer> _Nonnull sample_buffer) {
            attachments[idx].sampleBuffer = sample_buffer;
            attachments[idx].startOfVertexSampleIndex = start_index;
            attachments[idx].endOfVertexSampleIndex = MTLCounterDontSample;
            attachments[idx].startOfFragmentSampleIndex = MTLCounterDontSample;
            attachments[idx].endOfFragmentSampleIndex = end_index;
        });
    });
}

auto ensure_resident(id<MTLResidencySet> _Nonnull residency, std::span<const id<MTLAllocation>> allocations) -> void {
    const NSUInteger before = residency.allocationCount;
    std::ranges::for_each(allocations, [residency](id<MTLAllocation> allocation) {
        std::ranges::for_each(allocation != nil && ![residency containsAllocation:allocation] ? std::optional{allocation} : std::nullopt,
            [residency](id<MTLAllocation> _Nonnull fresh) { [residency addAllocation:fresh]; });
    });
    std::ranges::for_each(residency.allocationCount != before ? std::optional{residency} : std::nullopt, [](id<MTLResidencySet> _Nonnull dirty) {
        [dirty commit];
        [dirty requestResidency];
    });
}

auto command_allocations(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> std::vector<id<MTLAllocation>> {
    std::vector<id<MTLAllocation>> listed;
    const auto push = [&listed](id<MTLAllocation> _Nullable allocation) {
        std::ranges::for_each(allocation != nil ? std::optional{allocation} : std::nullopt, [&listed](id<MTLAllocation> _Nonnull held) { listed.push_back(held); });
    };
    const Overloaded gather{
        [&](const Kernel& kernel) {
            std::ranges::for_each(kernel.buffers, [&](const Buffer_binding& binding) { push(binding.buffer); });
            std::ranges::for_each(kernel.textures, [&](const Texture_binding& binding) { push(binding.texture); });
            std::ranges::for_each(kernel.indirect_resources, push);
        },
        [&](const Fill& fill) { push(fill.buffer); },
        [&](const Copy& copy) {
            push(copy.source);
            push(copy.destination);
        },
        [&](const Compiled_render& render) {
            std::ranges::for_each(render.colors, [&](const Render_attachment& color) { push(color.texture); });
            std::ranges::for_each(render.draws, [&](const Compiled_draw& draw) {
                std::ranges::for_each(draw.vertex_buffers, [&](const Buffer_binding& binding) { push(binding.buffer); });
                std::ranges::for_each(draw.fragment_buffers, [&](const Buffer_binding& binding) { push(binding.buffer); });
                std::ranges::for_each(draw.fragment_textures, [&](const Texture_binding& binding) { push(binding.texture); });
            });
        },
    };
    std::ranges::for_each(commands, [&gather](const auto& command) { command.visit(gather); });
    return listed;
}

auto step_label(const std::variant<Kernel, Fill, Copy, Compiled_render>& command, std::size_t index) -> std::string {
    const Overloaded name{
        [index](const Kernel& kernel) { return kernel.pass_label.empty() ? (kernel.entry.empty() ? std::format("compute_{}", index) : kernel.entry) : kernel.pass_label; },
        [index](const Fill&) { return std::format("fill_{}", index); },
        [index](const Copy&) { return std::format("copy_{}", index); },
        [index](const Compiled_render& render) { return render.label.empty() ? std::format("render_{}", index) : render.label; },
    };
    return command.visit(name);
}

auto encode_compute_command(id<MTL4ComputeCommandEncoder> _Nonnull pass, id<MTL4ArgumentTable> _Nonnull table, const std::variant<Kernel, Fill, Copy, Compiled_render>& command) -> void {
    const Overloaded encode{
        [&](const Kernel& kernel) {
            [pass setComputePipelineState:kernel.pipeline];
            std::ranges::for_each(kernel.buffers, [table](const Buffer_binding& binding) { [table setAddress:binding.buffer.gpuAddress + binding.offset atIndex:binding.index]; });
            std::ranges::for_each(kernel.textures, [table](const Texture_binding& binding) { [table setTexture:binding.texture.gpuResourceID atIndex:binding.index]; });
            std::ranges::for_each(kernel.threadgroup_memory, [pass](const Threadgroup_memory& memory) { [pass setThreadgroupMemoryLength:memory.length atIndex:memory.index]; });
            std::ranges::for_each(kernel.threadgroups, [&](MTLSize groups) { [pass dispatchThreadgroups:groups threadsPerThreadgroup:kernel.group]; });
            std::ranges::for_each(kernel.threadgroups ? std::nullopt : std::optional{kernel.grid}, [&](MTLSize threads) { [pass dispatchThreads:threads threadsPerThreadgroup:kernel.group]; });
        },
        [pass](const Fill& fill) { [pass fillBuffer:fill.buffer range:NSMakeRange(0, fill.buffer.length) value:fill.value]; },
        [pass](const Copy& copy) { [pass copyFromBuffer:copy.source sourceOffset:0 toBuffer:copy.destination destinationOffset:0 size:std::min(copy.source.length, copy.destination.length)]; },
        [](const Compiled_render&) {},
    };
    command.visit(encode);
}

auto encode_render_pass(id<MTL4CommandBuffer> _Nonnull command_buffer,
    id<MTL4ArgumentTable> _Nonnull vertex_table,
    id<MTL4ArgumentTable> _Nonnull fragment_table,
    const Compiled_render& render,
    bool precise_stage_timestamps,
    std::optional<NSUInteger> pass_begin_slot,
    id<MTL4CounterHeap> _Nonnull heap,
    NSUInteger& next_slot,
    std::vector<Timestamp_span>& spans) -> std::expected<void, Compute_error> {
    MTL4RenderPassDescriptor* const descriptor = [MTL4RenderPassDescriptor new];
    std::ranges::for_each(std::views::indices(render.colors.size()), [&](std::size_t at) {
        const Render_attachment& attachment = render.colors[at];
        descriptor.colorAttachments[at].texture = attachment.texture;
        descriptor.colorAttachments[at].loadAction = attachment.load;
        descriptor.colorAttachments[at].storeAction = attachment.store;
        descriptor.colorAttachments[at].clearColor = attachment.clear;
    });
    return present([command_buffer renderCommandEncoderWithDescriptor:descriptor], Compute_failure::command, "Cannot create a Metal 4 render encoder")
        .transform([&](id<MTL4RenderCommandEncoder> _Nonnull encoder) {
            [encoder barrierAfterQueueStages:ordered_stages beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
            std::ranges::for_each(
                pass_begin_slot, [&](NSUInteger slot) { [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageVertex intoHeap:heap atIndex:slot]; });
            [encoder setArgumentTable:vertex_table atStages:MTLRenderStageVertex];
            [encoder setArgumentTable:fragment_table atStages:MTLRenderStageFragment];
            const NSUInteger draw_count = render.draws.size();
            const bool stamp_stages = precise_stage_timestamps && draw_count > 0U && next_slot + 3U <= counter_heap_entries;
            const NSUInteger start_slot = next_slot;
            std::ranges::for_each(stamp_stages ? std::optional{start_slot} : std::nullopt,
                [&](NSUInteger slot) { [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageVertex intoHeap:heap atIndex:slot]; });
            std::ranges::for_each(render.draws, [&](const Compiled_draw& draw) {
                [encoder setRenderPipelineState:draw.pipeline];
                std::ranges::for_each(
                    draw.vertex_buffers, [vertex_table](const Buffer_binding& binding) { [vertex_table setAddress:binding.buffer.gpuAddress + binding.offset atIndex:binding.index]; });
                std::ranges::for_each(
                    draw.fragment_buffers, [fragment_table](const Buffer_binding& binding) { [fragment_table setAddress:binding.buffer.gpuAddress + binding.offset atIndex:binding.index]; });
                std::ranges::for_each(draw.fragment_textures, [fragment_table](const Texture_binding& binding) { [fragment_table setTexture:binding.texture.gpuResourceID atIndex:binding.index]; });
                [encoder drawPrimitives:draw.primitive vertexStart:0U vertexCount:draw.vertex_count instanceCount:draw.instance_count baseInstance:draw.base_instance];
            });
            std::ranges::for_each(stamp_stages ? std::optional{start_slot} : std::nullopt, [&](NSUInteger slot) {
                [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageVertex intoHeap:heap atIndex:slot + 1U];
                [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageFragment intoHeap:heap atIndex:slot + 2U];
                spans.push_back(Timestamp_span{.label = std::format("{}_vertex", render.label), .start_index = slot, .end_index = slot + 1U, .is_stage = true});
                spans.push_back(Timestamp_span{.label = std::format("{}_fragment", render.label), .start_index = slot + 1U, .end_index = slot + 2U, .is_stage = true});
                next_slot = slot + 3U;
            });
            std::ranges::for_each(pass_begin_slot, [&](NSUInteger slot) {
                [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise afterStage:MTLRenderStageFragment intoHeap:heap atIndex:slot + 1U];
                spans.push_back(Timestamp_span{.label = render.label.empty() ? std::string{"render"} : render.label, .start_index = slot, .end_index = slot + 1U, .is_stage = false});
                next_slot = slot + 2U;
            });
            [encoder endEncoding];
        });
}

auto encode_batched_compute(id<MTL4CommandBuffer> _Nonnull command_buffer,
    id<MTL4ArgumentTable> _Nonnull compute_table,
    std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> slice,
    bool precise_stage_timestamps,
    std::optional<NSUInteger> pass_begin_slot,
    id<MTL4CounterHeap> _Nonnull heap,
    NSUInteger& next_slot,
    std::vector<Timestamp_span>& spans,
    std::size_t base_index) -> std::expected<void, Compute_error> {
    return present([command_buffer computeCommandEncoder], Compute_failure::command, "Cannot create a Metal 4 compute encoder").transform([&](id<MTL4ComputeCommandEncoder> _Nonnull pass) {
        [pass barrierAfterQueueStages:ordered_stages beforeStages:ordered_stages visibilityOptions:MTL4VisibilityOptionDevice];
        std::ranges::for_each(pass_begin_slot, [&](NSUInteger slot) { [pass writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:heap atIndex:slot]; });
        [pass setArgumentTable:compute_table];
        std::ranges::for_each(std::views::indices(slice.size()), [&](std::size_t offset) {
            std::ranges::for_each(offset > 0U ? std::optional{offset} : std::nullopt,
                [pass](std::size_t) { [pass barrierAfterEncoderStages:ordered_stages beforeEncoderStages:ordered_stages visibilityOptions:MTL4VisibilityOptionDevice]; });
            const bool stamp = precise_stage_timestamps && next_slot + 2U <= counter_heap_entries;
            const NSUInteger begin_slot = next_slot;
            std::ranges::for_each(
                stamp ? std::optional{begin_slot} : std::nullopt, [&](NSUInteger slot) { [pass writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:heap atIndex:slot]; });
            encode_compute_command(pass, compute_table, slice[offset]);
            std::ranges::for_each(stamp ? std::optional{begin_slot} : std::nullopt, [&](NSUInteger slot) {
                [pass writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:heap atIndex:slot + 1U];
                spans.push_back(Timestamp_span{.label = step_label(slice[offset], base_index + offset), .start_index = slot, .end_index = slot + 1U, .is_stage = true});
                next_slot = slot + 2U;
            });
        });
        std::ranges::for_each(pass_begin_slot, [&](NSUInteger slot) {
            [pass writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:heap atIndex:slot + 1U];
            spans.push_back(Timestamp_span{.label = step_label(slice.front(), base_index), .start_index = slot, .end_index = slot + 1U, .is_stage = false});
            next_slot = slot + 2U;
        });
        [pass endEncoding];
    });
}

auto is_render_step(const std::variant<Kernel, Fill, Copy, Compiled_render>& command) -> bool {
    const Overloaded check{[](const Compiled_render&) { return true; }, [](const auto&) { return false; }};
    return command.visit(check);
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_commit::wait() const -> std::expected<Gpu_interval, Compute_error> {
    return settled(*report_) ? report_->outcome->transform([](const Commit_timing& timing) { return timing.gpu; })
                             : std::expected<Gpu_interval, Compute_error>{failure(Compute_failure::command, std::format("Metal 4 commit reported no feedback within {}", completion_timeout))};
}

auto Gpu_commit::wait_timed(const std::function<std::chrono::steady_clock::time_point()>& clock) const -> std::expected<Commit_timing, Compute_error> {
    const auto begin = clock();
    const bool ok = settled(*report_);
    const double wait_ns = std::chrono::duration<double, std::nano>{clock() - begin}.count();
    return ok ? report_->outcome->transform([this, wait_ns](Commit_timing timing) {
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
                const auto make_table = [device]() -> std::expected<id<MTL4ArgumentTable>, Compute_error> {
                    MTL4ArgumentTableDescriptor* const bindings = [MTL4ArgumentTableDescriptor new];
                    bindings.maxBufferBindCount = bind_slots;
                    bindings.maxTextureBindCount = bind_slots;
                    bindings.initializeBindings = YES;
                    NSError* error = nil;
                    const auto made = [device newArgumentTableWithDescriptor:bindings error:&error];
                    return present(made, Compute_failure::binding, "Cannot create MTL4ArgumentTable", error);
                };
                const auto make_heap = [device]() -> std::expected<id<MTL4CounterHeap>, Compute_error> {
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
                    fragment_table.and_then([&](id<MTL4ArgumentTable>) { return collected(std::views::iota(0UZ, ring_depth) | std::views::transform([&](std::size_t) { return make_heap(); })); });
                const auto residency = heaps.and_then([&](const std::vector<id<MTL4CounterHeap>>&) {
                    NSError* error = nil;
                    const auto made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
                    return present(made, Compute_failure::buffer, "Cannot create MTLResidencySet", error);
                });
                const auto ready = residency.and_then([&](id<MTLResidencySet>) {
                    return require(
                        !std::ranges::contains(allocators, nil) && !std::ranges::contains(commands, nil), Compute_failure::command, "Cannot create Metal 4 command allocators and command buffers");
                });
                return ready.transform([&] {
                    std::array<id<MTL4CounterHeap>, ring_depth> counter_heaps{};
                    std::ranges::copy(*heaps, counter_heaps.begin());
                    [*residency commit];
                    [*residency requestResidency];
                    [*queue addResidencySet:*residency];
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
                        .residency = *residency,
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

auto Compute_harness::heap_buffer(id<MTLHeap> _Nonnull backing, NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        const MTLResourceOptions options = backing.storageMode == MTLStorageModePrivate ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared;
        return require(length != 0U, Compute_failure::buffer, "Expected a nonempty heap buffer").and_then([&] {
            return present([backing newBufferWithLength:length options:options], Compute_failure::buffer, "Cannot allocate buffer from MTLHeap");
        });
    }
}

auto Compute_harness::heap_texture(id<MTLHeap> _Nonnull backing, MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage) const -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        return require(nonempty(extent) && extent.depth == 1 && format != MTLPixelFormatInvalid, Compute_failure::texture, "Expected a nonempty 2D heap texture").and_then([&] {
            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
            descriptor.storageMode = backing.storageMode;
            descriptor.usage = usage;
            return present([backing newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate texture from MTLHeap");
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
            std::ranges::for_each(allocations, [set](id<MTLAllocation> allocation) {
                std::ranges::for_each(
                    allocation != nil && ![set containsAllocation:allocation] ? std::optional{allocation} : std::nullopt, [set](id<MTLAllocation> _Nonnull fresh) { [set addAllocation:fresh]; });
            });
            const auto start = clock();
            [set commit];
            [set requestResidency];
            [state_->queue addResidencySet:set];
            const double residency_ns = std::chrono::duration<double, std::nano>{clock() - start}.count();
            return Residency_scope{
                state_->queue,
                set,
                Residency_metrics{
                    .residency_ns = residency_ns,
                    .residency_bytes = set.allocatedSize,
                    .allocation_count = set.allocationCount,
                },
            };
        });
    }
}

auto Compute_harness::compile_graph(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps) const
    -> std::expected<std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const auto compute_pipeline = [&held](const Dispatch& dispatch) -> std::expected<id<MTLComputePipelineState>, Compute_error> {
            const std::string key = compute_cache_key(dispatch);
            const auto cached = held.pipelines.find(key);
            return cached != held.pipelines.end()
                       ? std::expected<id<MTLComputePipelineState>, Compute_error>{cached->second}
                       : present([held.library newFunctionWithName:ns_string(dispatch.entry)], Compute_failure::function, std::format("No Metal function named {}", dispatch.entry))
                             .and_then([&](id<MTLFunction> _Nonnull) -> std::expected<std::optional<MTL4StitchedFunctionDescriptor*>, Compute_error> {
                                 return dispatch.stitched
                                            ? build_stitched_descriptor(held.library, *dispatch.stitched).transform([](MTL4StitchedFunctionDescriptor* desc) { return std::optional{desc}; })
                                            : std::expected<std::optional<MTL4StitchedFunctionDescriptor*>, Compute_error>{std::nullopt};
                             })
                             .and_then([&](std::optional<MTL4StitchedFunctionDescriptor*> stitched) {
                                 MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
                                 descriptor.computeFunctionDescriptor = make_function_descriptor(held.library, dispatch.entry, dispatch.constants);
                                 std::ranges::for_each(stitched, [descriptor](MTL4StitchedFunctionDescriptor* desc) {
                                     MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
                                     linking.functionDescriptors = @[ desc ];
                                     descriptor.staticLinkingDescriptor = linking;
                                 });
                                 MTL4PipelineOptions* const options = [MTL4PipelineOptions new];
                                 options.shaderReflection = MTL4ShaderReflectionBindingInfo;
                                 descriptor.options = options;
                                 NSError* error = nil;
                                 const auto made = [held.compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                                 return present(made, Compute_failure::pipeline, std::format("Cannot create pipeline for {}", dispatch.entry), error);
                             })
                             .transform([&](id<MTLComputePipelineState> _Nonnull made) {
                                 held.pipelines.emplace(key, made);
                                 return made;
                             });
        };
        const auto render_pipeline = [&held](const Render_draw& draw, std::span<const Render_attachment> colors) -> std::expected<id<MTLRenderPipelineState>, Compute_error> {
            const std::string key = render_cache_key(draw, colors);
            const auto cached = held.render_pipelines.find(key);
            return cached != held.render_pipelines.end()
                       ? std::expected<id<MTLRenderPipelineState>, Compute_error>{cached->second}
                       : present([held.library newFunctionWithName:ns_string(draw.vertex_entry)], Compute_failure::function, std::format("No Metal vertex function named {}", draw.vertex_entry))
                             .and_then([&](id<MTLFunction> _Nonnull) {
                                 return present([held.library newFunctionWithName:ns_string(draw.fragment_entry)],
                                     Compute_failure::function,
                                     std::format("No Metal fragment function named {}", draw.fragment_entry));
                             })
                             .and_then([&](id<MTLFunction> _Nonnull) {
                                 MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
                                 descriptor.vertexFunctionDescriptor = make_function_descriptor(held.library, draw.vertex_entry, {});
                                 descriptor.fragmentFunctionDescriptor = make_function_descriptor(held.library, draw.fragment_entry, {});
                                 std::ranges::for_each(std::views::indices(colors.size()), [&](std::size_t at) {
                                     descriptor.colorAttachments[at].pixelFormat = colors[at].texture.pixelFormat;
                                     descriptor.colorAttachments[at].writeMask = at < draw.write_masks.size() ? draw.write_masks[at] : MTLColorWriteMaskAll;
                                 });
                                 MTL4PipelineOptions* const options = [MTL4PipelineOptions new];
                                 options.shaderReflection = MTL4ShaderReflectionBindingInfo;
                                 descriptor.options = options;
                                 NSError* error = nil;
                                 const auto made = [held.compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                                 return present(made, Compute_failure::pipeline, std::format("Cannot create render pipeline for {}+{}", draw.vertex_entry, draw.fragment_entry), error);
                             })
                             .transform([&](id<MTLRenderPipelineState> _Nonnull made) {
                                 held.render_pipelines.emplace(key, made);
                                 return made;
                             });
        };
        const Overloaded resolve{
            [&](const Dispatch& dispatch) -> std::expected<std::variant<Kernel, Fill, Copy, Compiled_render>, Compute_error> {
                const bool grid_ok = dispatch.threadgroups ? nonempty(*dispatch.threadgroups) : nonempty(dispatch.grid);
                return require(grid_ok, Compute_failure::grid, "Dispatch grid must be nonempty")
                    .and_then([&] { return require(valid_bindings(held.device, dispatch), Compute_failure::binding, "Expected valid buffers and textures in unique slots on the dispatch device"); })
                    .and_then([&] { return compute_pipeline(dispatch); })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull made) {
                        const MTLSize sizing_grid = dispatch.threadgroups ? dispatch.threadgroup.value_or(MTLSizeMake(made.threadExecutionWidth, 1, 1)) : dispatch.grid;
                        return required_bindings(made, dispatch).and_then([&] { return resolve_group(sizing_grid, held.device, made, dispatch.threadgroup); }).transform([&](MTLSize group) {
                            return Kernel{
                                .pipeline = made,
                                .grid = dispatch.grid,
                                .group = group,
                                .buffers = dispatch.buffers,
                                .textures = dispatch.textures,
                                .threadgroup_memory = dispatch.threadgroup_memory,
                                .indirect_resources = dispatch.indirect_resources,
                                .threadgroups = dispatch.threadgroups,
                                .entry = dispatch.entry,
                                .pass_label = dispatch.pass_label,
                                .stitched = dispatch.stitched,
                                .constants = dispatch.constants,
                            };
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
                            .and_then([&] { return render_pipeline(draw, render.colors); })
                            .transform([&](id<MTLRenderPipelineState> _Nonnull made) {
                                return Compiled_draw{
                                    .pipeline = made,
                                    .vertex_buffers = draw.vertex_buffers,
                                    .fragment_buffers = draw.fragment_buffers,
                                    .fragment_textures = draw.fragment_textures,
                                    .color_formats = formats,
                                    .write_masks = draw.write_masks,
                                    .vertex_entry = draw.vertex_entry,
                                    .fragment_entry = draw.fragment_entry,
                                    .primitive = draw.primitive,
                                    .vertex_count = draw.vertex_count,
                                    .instance_count = draw.instance_count,
                                    .base_instance = draw.base_instance,
                                };
                            });
                    })).transform([&](std::vector<Compiled_draw> draws) -> std::variant<Kernel, Fill, Copy, Compiled_render> {
                        return Compiled_render{.label = render.label, .colors = render.colors, .draws = std::move(draws)};
                    });
                });
            },
        };
        return collected(steps | std::views::transform([&resolve](const auto& step) { return step.visit(resolve); })).transform([&](auto commands) {
            ensure_resident(held.residency, command_allocations(commands));
            return commands;
        });
    }
}

auto Compute_harness::compile(std::span<const std::variant<Dispatch, Fill, Copy>> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy>>, Compute_error> {
    const auto widened = steps | std::views::transform([](const std::variant<Dispatch, Fill, Copy>& step) {
        return step.visit([](const auto& item) -> std::variant<Dispatch, Fill, Copy, Render_pass> { return item; });
    }) | std::ranges::to<std::vector>();
    return compile_graph(widened).transform([](std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>> compiled) {
        const Overloaded narrow{
            [](Kernel& kernel) -> std::variant<Kernel, Fill, Copy> { return std::move(kernel); },
            [](Fill& fill) -> std::variant<Kernel, Fill, Copy> { return std::move(fill); },
            [](Copy& copy) -> std::variant<Kernel, Fill, Copy> { return std::move(copy); },
            [](Compiled_render&) -> std::variant<Kernel, Fill, Copy> { std::unreachable(); },
        };
        return compiled | std::views::transform([&narrow](auto& item) { return item.visit(narrow); }) | std::ranges::to<std::vector>();
    });
}

auto Compute_harness::commit_graph(
    std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands, Commit_mode mode, const std::optional<std::function<std::chrono::steady_clock::time_point()>>& clock) const
    -> std::expected<Gpu_commit, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const std::size_t slot = held.submitted % ring_depth;
        const auto& previous = held.reports[slot];
        return require(!commands.empty() && (previous == nullptr || settled(*previous)),
            Compute_failure::command,
            commands.empty() ? "Expected a nonempty command buffer" : "Metal 4 command allocator stayed in flight past the completion timeout")
            .and_then([&] {
                const id<MTL4CommandAllocator> allocator = held.allocators[slot];
                const id<MTL4CommandBuffer> command_buffer = held.commands[slot];
                const id<MTL4CounterHeap> counter_heap = held.counter_heaps[slot];
                const auto encode_start = clock ? std::optional{(*clock)()} : std::nullopt;
                [allocator reset];
                [command_buffer beginCommandBufferWithAllocator:allocator];
                std::ranges::for_each(mode != Commit_mode::unmeasured ? std::optional{counter_heap} : std::nullopt,
                    [](id<MTL4CounterHeap> _Nonnull active_heap) { [active_heap invalidateCounterRange:NSMakeRange(0U, counter_heap_entries)]; });
                std::vector<Timestamp_span> spans{};
                NSUInteger next_slot = 0U;
                const auto encode_split_passes = [&]() -> std::expected<void, Compute_error> {
                    return std::ranges::fold_left(std::views::indices(commands.size()), std::expected<void, Compute_error>{}, [&](std::expected<void, Compute_error> status, std::size_t idx) {
                        return status.and_then([&]() -> std::expected<void, Compute_error> {
                            const bool stamp_pass = mode == Commit_mode::pass_timestamps && next_slot + 2U <= counter_heap_entries;
                            const std::optional<NSUInteger> begin_slot = stamp_pass ? std::optional{next_slot} : std::nullopt;
                            return is_render_step(commands[idx]) ? commands[idx].visit(Overloaded{
                                                                       [&](const Compiled_render& render) {
                                                                           return encode_render_pass(command_buffer,
                                                                               held.vertex_table,
                                                                               held.fragment_table,
                                                                               render,
                                                                               mode == Commit_mode::stage_timestamps_precise,
                                                                               begin_slot,
                                                                               counter_heap,
                                                                               next_slot,
                                                                               spans);
                                                                       },
                                                                       [](const auto&) -> std::expected<void, Compute_error> { return {}; },
                                                                   })
                                                                 : encode_batched_compute(command_buffer,
                                                                       held.compute_table,
                                                                       commands.subspan(idx, 1U),
                                                                       mode == Commit_mode::stage_timestamps_precise,
                                                                       begin_slot,
                                                                       counter_heap,
                                                                       next_slot,
                                                                       spans,
                                                                       idx);
                        });
                    });
                };
                const bool all_compute = std::ranges::none_of(commands, is_render_step);
                const auto encoded =
                    mode == Commit_mode::pass_timestamps || !all_compute
                        ? encode_split_passes()
                        : encode_batched_compute(command_buffer, held.compute_table, commands, mode == Commit_mode::stage_timestamps_precise, std::nullopt, counter_heap, next_slot, spans, 0U);
                [command_buffer endCommandBuffer];
                return encoded.transform([&] {
                    const auto report = std::make_shared<Gpu_commit::Report>();
                    const auto retained = state_;
                    const double frequency_hz = static_cast<double>([held.device queryTimestampFrequency]);
                    const NSUInteger used_slots = next_slot;
                    const id<MTL4CounterHeap> active_heap = counter_heap;
                    const auto captured_spans = std::move(spans);
                    MTL4CommitOptions* const options = [MTL4CommitOptions new];
                    [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
                        const Gpu_interval interval{.start = feedback.GPUStartTime, .end = feedback.GPUEndTime};
                        const bool valid = feedback.error == nil && interval.start > 0.0 && interval.end > interval.start && std::isfinite(interval.end);
                        const Resolved_timestamps timestamps = valid && used_slots > 0U ? resolve_counter_heap(active_heap, used_slots, captured_spans, frequency_hz) : Resolved_timestamps{};
                        auto outcome =
                            valid ? std::expected<Commit_timing, Compute_error>{Commit_timing{
                                        .gpu = interval,
                                        .encode_ns = 0.0,
                                        .cpu_wait_ns = 0.0,
                                        .passes = timestamps.passes,
                                        .stages = timestamps.stages,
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
                    const double encode_ns = encode_start ? std::chrono::duration<double, std::nano>{(*clock)() - *encode_start}.count() : 0.0;
                    held.reports[slot] = report;
                    held.submitted += 1U;
                    return Gpu_commit{report, encode_ns};
                });
            });
    }
}

auto Compute_harness::commit(std::span<const std::variant<Kernel, Fill, Copy>> commands) const -> std::expected<Gpu_commit, Compute_error> {
    const auto widened = commands | std::views::transform([](const std::variant<Kernel, Fill, Copy>& item) {
        return item.visit([](const auto& value) -> std::variant<Kernel, Fill, Copy, Compiled_render> { return value; });
    }) | std::ranges::to<std::vector>();
    return commit_graph(widened, Commit_mode::unmeasured, std::nullopt);
}

auto Compute_harness::run(std::span<const std::variant<Dispatch, Fill, Copy>> steps) const -> std::expected<Gpu_interval, Compute_error> {
    return compile(steps).and_then([this](const auto& commands) { return commit(commands); }).and_then([](const Gpu_commit& made) { return made.wait(); });
}

auto Compute_harness::run_graph(
    std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps, Commit_mode mode, const std::optional<std::function<std::chrono::steady_clock::time_point()>>& clock) const
    -> std::expected<Commit_timing, Compute_error> {
    return compile_graph(steps).and_then([this, mode, &clock](const auto& commands) { return commit_graph(commands, mode, clock); }).and_then([&clock](const Gpu_commit& made) {
        return clock ? made.wait_timed(*clock) : made.wait().transform([](Gpu_interval interval) { return Commit_timing{.gpu = interval, .encode_ns = 0.0, .cpu_wait_ns = 0.0}; });
    });
}

auto Compute_harness::dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup, std::span<const Texture_binding> textures) const
    -> std::expected<void, Compute_error> {
    const std::array<std::variant<Dispatch, Fill, Copy>, 1> steps{
        Dispatch{
            .entry = std::string{entry},
            .grid = grid,
            .buffers = bindings | std::ranges::to<std::vector>(),
            .textures = textures | std::ranges::to<std::vector>(),
            .threadgroup = threadgroup,
        },
    };
    return run(steps).transform([](Gpu_interval) {});
}

auto Compute_harness::sample_counter_pass(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) const -> std::expected<Sample_buffer_reading, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const Counter_capabilities caps = query_counter_capabilities(held.device);
        const NSUInteger sample_count = commands.size() * 2U;
        return require(!commands.empty() && caps.at_stage_boundary && caps.has_timestamp, Compute_failure::feature, "Device lacks stage-boundary MTLCounterSampleBuffer timestamp sampling")
            .and_then([&] { return present([held.legacy_queue commandBuffer], Compute_failure::command, "Cannot create legacy MTLCommandBuffer for counter sampling"); })
            .and_then([&](id<MTLCommandBuffer> _Nonnull command_buffer) -> std::expected<Sample_buffer_reading, Compute_error> {
                const Sample_buffers buffers{
                    .timestamp = make_sample_buffer(held.device, find_counter_set(held.device, MTLCommonCounterSetTimestamp), sample_count),
                    .stage_utilization = make_sample_buffer(held.device, find_counter_set(held.device, MTLCommonCounterSetStageUtilization), sample_count),
                    .statistic = make_sample_buffer(held.device, find_counter_set(held.device, MTLCommonCounterSetStatistic), sample_count),
                    .sample_count = sample_count,
                };
                return require(buffers.timestamp != nil, Compute_failure::command, "Cannot allocate timestamp MTLCounterSampleBuffer").and_then([&] {
                    const auto encoded =
                        std::ranges::fold_left(std::views::indices(commands.size()), std::expected<void, Compute_error>{}, [&](std::expected<void, Compute_error> status, std::size_t idx) {
                            return status.and_then([&]() -> std::expected<void, Compute_error> {
                                const NSUInteger start_index = idx * 2U;
                                const NSUInteger end_index = start_index + 1U;
                                const Overloaded encode{
                                    [&](const Kernel& kernel) -> std::expected<void, Compute_error> {
                                        MTLComputePassDescriptor* const pass_desc = [MTLComputePassDescriptor new];
                                        attach_sample_buffers(pass_desc.sampleBufferAttachments, buffers, start_index, end_index);
                                        return present([command_buffer computeCommandEncoderWithDescriptor:pass_desc], Compute_failure::command, "Cannot create legacy compute encoder")
                                            .transform([&](id<MTLComputeCommandEncoder> _Nonnull encoder) {
                                                [encoder setComputePipelineState:kernel.pipeline];
                                                std::ranges::for_each(
                                                    kernel.buffers, [encoder](const Buffer_binding& binding) { [encoder setBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                                                std::ranges::for_each(kernel.textures, [encoder](const Texture_binding& binding) { [encoder setTexture:binding.texture atIndex:binding.index]; });
                                                std::ranges::for_each(kernel.threadgroup_memory,
                                                    [encoder](const Threadgroup_memory& memory) { [encoder setThreadgroupMemoryLength:memory.length atIndex:memory.index]; });
                                                std::ranges::for_each(kernel.indirect_resources, [encoder](id<MTLAllocation> allocation) {
                                                    std::ranges::for_each(
                                                        [allocation conformsToProtocol:@protocol(MTLResource)] ? std::optional{static_cast<id<MTLResource>>(allocation)} : std::nullopt,
                                                        [encoder](id<MTLResource> _Nonnull resource) { [encoder useResource:resource usage:MTLResourceUsageRead]; });
                                                });
                                                std::ranges::for_each(kernel.threadgroups, [&](MTLSize groups) { [encoder dispatchThreadgroups:groups threadsPerThreadgroup:kernel.group]; });
                                                std::ranges::for_each(kernel.threadgroups ? std::nullopt : std::optional{kernel.grid},
                                                    [&](MTLSize threads) { [encoder dispatchThreads:threads threadsPerThreadgroup:kernel.group]; });
                                                [encoder endEncoding];
                                            });
                                    },
                                    [&](const Fill& fill) -> std::expected<void, Compute_error> {
                                        MTLBlitPassDescriptor* const pass_desc = [MTLBlitPassDescriptor new];
                                        attach_sample_buffers(pass_desc.sampleBufferAttachments, buffers, start_index, end_index);
                                        return present([command_buffer blitCommandEncoderWithDescriptor:pass_desc], Compute_failure::command, "Cannot create legacy blit encoder")
                                            .transform([&](id<MTLBlitCommandEncoder> _Nonnull encoder) {
                                                [encoder fillBuffer:fill.buffer range:NSMakeRange(0U, fill.buffer.length) value:fill.value];
                                                [encoder endEncoding];
                                            });
                                    },
                                    [&](const Copy& copy) -> std::expected<void, Compute_error> {
                                        MTLBlitPassDescriptor* const pass_desc = [MTLBlitPassDescriptor new];
                                        attach_sample_buffers(pass_desc.sampleBufferAttachments, buffers, start_index, end_index);
                                        return present([command_buffer blitCommandEncoderWithDescriptor:pass_desc], Compute_failure::command, "Cannot create legacy blit encoder")
                                            .transform([&](id<MTLBlitCommandEncoder> _Nonnull encoder) {
                                                [encoder copyFromBuffer:copy.source
                                                           sourceOffset:0U
                                                               toBuffer:copy.destination
                                                      destinationOffset:0U
                                                                   size:std::min(copy.source.length, copy.destination.length)];
                                                [encoder endEncoding];
                                            });
                                    },
                                    [&](const Compiled_render& render) -> std::expected<void, Compute_error> {
                                        MTLRenderPassDescriptor* const pass_desc = [MTLRenderPassDescriptor new];
                                        std::ranges::for_each(std::views::indices(render.colors.size()), [&](std::size_t at) {
                                            pass_desc.colorAttachments[at].texture = render.colors[at].texture;
                                            pass_desc.colorAttachments[at].loadAction = render.colors[at].load;
                                            pass_desc.colorAttachments[at].storeAction = render.colors[at].store;
                                            pass_desc.colorAttachments[at].clearColor = render.colors[at].clear;
                                        });
                                        attach_render_sample_buffers(pass_desc.sampleBufferAttachments, buffers, start_index, end_index);
                                        return present([command_buffer renderCommandEncoderWithDescriptor:pass_desc], Compute_failure::command, "Cannot create legacy render encoder")
                                            .transform([&](id<MTLRenderCommandEncoder> _Nonnull encoder) {
                                                std::ranges::for_each(render.draws, [&](const Compiled_draw& draw) {
                                                    [encoder setRenderPipelineState:draw.pipeline];
                                                    std::ranges::for_each(draw.vertex_buffers,
                                                        [encoder](const Buffer_binding& binding) { [encoder setVertexBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                                                    std::ranges::for_each(draw.fragment_buffers,
                                                        [encoder](const Buffer_binding& binding) { [encoder setFragmentBuffer:binding.buffer offset:binding.offset atIndex:binding.index]; });
                                                    std::ranges::for_each(
                                                        draw.fragment_textures, [encoder](const Texture_binding& binding) { [encoder setFragmentTexture:binding.texture atIndex:binding.index]; });
                                                    [encoder drawPrimitives:draw.primitive
                                                                vertexStart:0U
                                                                vertexCount:draw.vertex_count
                                                              instanceCount:draw.instance_count
                                                               baseInstance:draw.base_instance];
                                                });
                                                [encoder endEncoding];
                                            });
                                    },
                                };
                                return commands[idx].visit(encode);
                            });
                        });
                    return encoded.and_then([&]() -> std::expected<Sample_buffer_reading, Compute_error> {
                        MTLTimestamp cpu_start = 0ULL;
                        MTLTimestamp gpu_start = 0ULL;
                        [held.device sampleTimestamps:&cpu_start gpuTimestamp:&gpu_start];
                        [command_buffer commit];
                        [command_buffer waitUntilCompleted];
                        MTLTimestamp cpu_end = 0ULL;
                        MTLTimestamp gpu_end = 0ULL;
                        [held.device sampleTimestamps:&cpu_end gpuTimestamp:&gpu_end];
                        return require(command_buffer.status == MTLCommandBufferStatusCompleted, Compute_failure::command, "Counter-sampled command buffer failed", command_buffer.error)
                            .and_then([&]() -> std::expected<Sample_buffer_reading, Compute_error> {
                                NSData* const ts_data = [buffers.timestamp resolveCounterRange:NSMakeRange(0U, sample_count)];
                                const auto ts_bytes = ts_data == nil ? std::span<const std::byte>{} : std::span<const std::byte>{static_cast<const std::byte*>(ts_data.bytes), ts_data.length};
                                const auto read_ts = [&](NSUInteger at) -> std::uint64_t {
                                    std::array<std::byte, sizeof(MTLCounterResultTimestamp)> raw{};
                                    std::ranges::copy(ts_bytes.subspan(at * sizeof(MTLCounterResultTimestamp), sizeof(MTLCounterResultTimestamp)), raw.begin());
                                    return std::bit_cast<MTLCounterResultTimestamp>(raw).timestamp;
                                };
                                const bool has_ts = ts_bytes.size() >= sample_count * sizeof(MTLCounterResultTimestamp);
                                const std::uint64_t first_ts = has_ts ? read_ts(0U) : 0ULL;
                                const std::uint64_t last_ts = has_ts ? read_ts(sample_count - 1U) : 0ULL;
                                const double ns_per_gpu_tick = (cpu_end > cpu_start && gpu_end > gpu_start) ? static_cast<double>(cpu_end - cpu_start) / static_cast<double>(gpu_end - gpu_start) : 1.0;
                                const double gpu_ns = has_ts && first_ts != MTLCounterErrorValue && last_ts != MTLCounterErrorValue && last_ts > first_ts
                                                          ? static_cast<double>(last_ts - first_ts) * ns_per_gpu_tick
                                                          : (command_buffer.GPUEndTime - command_buffer.GPUStartTime) * 1.0e9;
                                Sample_buffer_reading reading{.gpu_ns = gpu_ns};
                                std::ranges::for_each(buffers.stage_utilization != nil ? std::optional{buffers.stage_utilization} : std::nullopt, [&](id<MTLCounterSampleBuffer> _Nonnull stage_buf) {
                                    NSData* const stage_data = [stage_buf resolveCounterRange:NSMakeRange(0U, sample_count)];
                                    const bool ok = stage_data != nil && stage_data.length >= sample_count * sizeof(MTLCounterResultStageUtilization);
                                    std::ranges::for_each(ok ? std::optional{stage_data} : std::nullopt, [&](NSData* _Nonnull raw_data) {
                                        const auto span = std::span<const std::byte>{static_cast<const std::byte*>(raw_data.bytes), raw_data.length};
                                        const auto read_stage = [&](NSUInteger at) {
                                            std::array<std::byte, sizeof(MTLCounterResultStageUtilization)> slot{};
                                            std::ranges::copy(span.subspan(at * sizeof(MTLCounterResultStageUtilization), sizeof(MTLCounterResultStageUtilization)), slot.begin());
                                            return std::bit_cast<MTLCounterResultStageUtilization>(slot);
                                        };
                                        const auto delta = [](std::uint64_t start_v, std::uint64_t end_v) -> std::optional<std::uint64_t> {
                                            return start_v != MTLCounterErrorValue && end_v != MTLCounterErrorValue && end_v >= start_v ? std::optional{end_v - start_v} : std::nullopt;
                                        };
                                        const MTLCounterResultStageUtilization begin_u = read_stage(0U);
                                        const MTLCounterResultStageUtilization end_u = read_stage(sample_count - 1U);
                                        reading.total_cycles = delta(begin_u.totalCycles, end_u.totalCycles);
                                        reading.vertex_cycles = delta(begin_u.vertexCycles, end_u.vertexCycles);
                                        reading.fragment_cycles = delta(begin_u.fragmentCycles, end_u.fragmentCycles);
                                        reading.render_target_cycles = delta(begin_u.renderTargetCycles, end_u.renderTargetCycles);
                                    });
                                });
                                std::ranges::for_each(buffers.statistic != nil ? std::optional{buffers.statistic} : std::nullopt, [&](id<MTLCounterSampleBuffer> _Nonnull stat_buf) {
                                    NSData* const stat_data = [stat_buf resolveCounterRange:NSMakeRange(0U, sample_count)];
                                    const bool ok = stat_data != nil && stat_data.length >= sample_count * sizeof(MTLCounterResultStatistic);
                                    std::ranges::for_each(ok ? std::optional{stat_data} : std::nullopt, [&](NSData* _Nonnull raw_data) {
                                        const auto span = std::span<const std::byte>{static_cast<const std::byte*>(raw_data.bytes), raw_data.length};
                                        const auto read_stat = [&](NSUInteger at) {
                                            std::array<std::byte, sizeof(MTLCounterResultStatistic)> slot{};
                                            std::ranges::copy(span.subspan(at * sizeof(MTLCounterResultStatistic), sizeof(MTLCounterResultStatistic)), slot.begin());
                                            return std::bit_cast<MTLCounterResultStatistic>(slot);
                                        };
                                        const auto delta = [](std::uint64_t start_v, std::uint64_t end_v) -> std::optional<std::uint64_t> {
                                            return start_v != MTLCounterErrorValue && end_v != MTLCounterErrorValue && end_v >= start_v ? std::optional{end_v - start_v} : std::nullopt;
                                        };
                                        const MTLCounterResultStatistic begin_s = read_stat(0U);
                                        const MTLCounterResultStatistic end_s = read_stat(sample_count - 1U);
                                        reading.compute_invocations = delta(begin_s.computeKernelInvocations, end_s.computeKernelInvocations);
                                        reading.vertex_invocations = delta(begin_s.vertexInvocations, end_s.vertexInvocations);
                                        reading.fragment_invocations = delta(begin_s.fragmentInvocations, end_s.fragmentInvocations);
                                        reading.fragments_passed = delta(begin_s.fragmentsPassed, end_s.fragmentsPassed);
                                    });
                                });
                                return reading;
                            });
                    });
                });
            });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

}
