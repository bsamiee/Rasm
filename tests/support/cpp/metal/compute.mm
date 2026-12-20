#include "metal/compute.hpp"

#include <stdckdint.h>

#include <atomic>
#include <bit>
#include <bitset>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <exception>
#include <format>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include <tuple>
#include <utility>
#include <variant>

#include "graphics/imaging/pixel_format.h"

namespace test::metal {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Timestamp_span {
    std::string label;
    NSUInteger start_index;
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

struct Compute_program {
    std::string entry;
    std::vector<Function_constant> constants;
    std::optional<Stitched_graph> stitched;
    std::set<std::string, std::less<>> functions;

    auto operator<=>(const Compute_program&) const = default;
};

struct Render_program {
    struct Attachment {
        MTLPixelFormat format;
        Color_target color;

        auto operator<=>(const Attachment&) const = default;
    };

    std::string vertex;
    std::string fragment;
    std::vector<Attachment> targets;

    auto operator<=>(const Render_program&) const = default;
};

template <typename Pipeline, typename Descriptor>
struct Pipeline_entry {
    Pipeline pipeline;
    Descriptor descriptor;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr NSUInteger buffer_slots = 31U;
constexpr NSUInteger texture_slots = 128U;
constexpr NSUInteger threadgroup_memory_slots = 31U;
constexpr NSUInteger texture_array_limit = 2048U;
constexpr std::size_t ring_depth = 3U;
constexpr std::chrono::seconds completion_timeout{30};
constexpr std::ptrdiff_t precise_timestamp_limit = 4;
constexpr MTLStages compute_stages = MTLStageDispatch | MTLStageBlit;
constexpr MTLStages render_stages = MTLStageVertex | MTLStageFragment;

constexpr std::array pass_marks{Render_mark{.stage = MTLRenderStageFragment, .suffix = ""}};
constexpr std::array stage_marks{Render_mark{.stage = MTLRenderStageVertex, .suffix = "_vertex"}, Render_mark{.stage = MTLRenderStageFragment, .suffix = "_fragment"}};

}

// --- [MODELS] --------------------------------------------------------------------------

struct Gpu_commit::Report {
    struct Resources {
        Residency_scope residency;
        id<MTL4CommandAllocator> _Nonnull allocator;
        id<MTL4CommandBuffer> _Nonnull command;
        Timeline timeline;
        std::vector<id> retained_objects{};
    };

    explicit Report(Resources held)
        : resources_{std::move(held)} {}

    auto await(std::stop_token stop = {}) const [[clang::lifetimebound]] -> std::optional<const std::expected<Commit_timing, Compute_error>&> {
        return delivered().or_else([&] {
            std::unique_lock lock{mutex_};
            return ready_.wait_for(lock, std::move(stop), completion_timeout, [this] { return published_.load(std::memory_order::acquire); }) ? delivered() : std::nullopt;
        });
    }

private:
    friend class Compute_harness;

    auto delivered() const [[clang::lifetimebound]] -> std::optional<const std::expected<Commit_timing, Compute_error>&> {
        return published_.load(std::memory_order::acquire) ? std::optional<const std::expected<Commit_timing, Compute_error>&>{*outcome_} : std::nullopt;
    }

    std::optional<Resources> resources_;
    mutable std::mutex mutex_;
    mutable std::condition_variable_any ready_;
    std::optional<std::expected<Commit_timing, Compute_error>> outcome_;
    std::atomic<bool> published_{};

public:
    [[clang::requires_capability(!static_cast<bool>(&mutex_))]] auto complete(id<MTL4CommitFeedback> _Nonnull feedback, id<MTLDevice> _Nonnull device) -> void;
};

struct Compute_harness::State {
    struct Slot {
        id<MTL4CommandAllocator> allocator;
        id<MTL4CommandBuffer> command;
        id<MTL4CounterHeap> counters{};
        std::shared_ptr<Gpu_commit::Report> report{};
    };

    id<MTLDevice> _Nonnull device;
    id<MTL4CommandQueue> _Nonnull queue;
    id<MTLLibrary> _Nonnull library;
    id<MTL4Compiler> _Nonnull compiler;
    id<MTL4ArgumentTable> _Nonnull compute_table;
    id<MTL4ArgumentTable> _Nonnull vertex_table;
    id<MTL4ArgumentTable> _Nonnull fragment_table;
    std::array<Slot, ring_depth> slots;
    id<MTLSharedEvent> _Nonnull written;
    std::size_t submitted{};
    std::mutex encoding{};
    std::mutex compilation{};
    std::map<Compute_program, Pipeline_entry<id<MTLComputePipelineState>, MTL4ComputePipelineDescriptor*>> pipelines{};
    std::map<Render_program, Pipeline_entry<id<MTLRenderPipelineState>, MTL4RenderPipelineDescriptor*>> render_pipelines{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto contain(std::invocable auto work, std::string_view context) noexcept -> std::invoke_result_t<decltype(work)> try {
    @autoreleasepool {
        try {
            return std::invoke(std::move(work));
        } catch (NSException* __unsafe_unretained exception) {
            NSString* const description = exception.reason.length == 0U ? exception.name : exception.reason;
            const char* const detail = description.UTF8String;
            return detail == nullptr ? failure(Compute_failure::command, context) : failure(Compute_failure::command, std::format("{}: {}", context, detail));
        } catch (const std::exception& exception) {
            return failure(Compute_failure::command, std::format("{}: {}", context, exception.what()));
        } catch (...) {
            return failure(Compute_failure::command, context);
        }
    }
} catch (...) {
    return std::unexpected{Compute_error{.kind = Compute_failure::command, .detail = {}}};
}

auto recording(std::invocable auto work, std::invocable auto finish) -> std::invoke_result_t<decltype(work)> {
    @try {
        return std::invoke(std::move(work));
    } @finally {
        std::invoke(std::move(finish));
    }
}

auto nonempty(MTLSize size) -> bool { return size.width != 0 && size.height != 0 && size.depth != 0; }

auto load_library(id<MTLDevice> _Nonnull device, const std::filesystem::path& library_path) -> std::expected<id<MTLLibrary>, Compute_error> {
    return require(!library_path.empty(), Compute_failure::library, "Missing metallib path").and_then([device, &library_path] {
        NSURL* const url = [NSURL fileURLWithFileSystemRepresentation:library_path.c_str() isDirectory:NO relativeToURL:nil];
        NSError* error = nil;
        const auto library = [device newLibraryWithURL:url error:&error];
        return present(library, Compute_failure::library, library_path.string(), error);
    });
}

auto resolve_group(const Dispatch& dispatch, id<MTLComputePipelineState> _Nonnull pipeline) -> std::expected<MTLSize, Compute_error> {
    const MTLSize limit = pipeline.device.maxThreadsPerThreadgroup;
    const NSUInteger maximum = pipeline.maxTotalThreadsPerThreadgroup;
    const auto required = pipeline.requiredThreadsPerThreadgroup;
    const auto grid = dispatch.grid;
    const auto automatic = [&] {
        const auto extent = dispatch.threadgroups ? MTLSizeMake(pipeline.threadExecutionWidth, 1U, 1U) : grid;
        const auto width = std::min({extent.width, pipeline.threadExecutionWidth, limit.width, maximum});
        const auto remaining = width == 0U ? 0U : maximum / width;
        const auto height = std::min({extent.height, limit.height, remaining});
        return MTLSizeMake(width, height, height == 0U ? 0U : std::min({extent.depth, limit.depth, remaining / height}));
    };
    const auto group = dispatch.simd_rows ? MTLSizeMake(pipeline.threadExecutionWidth, 1U, 1U) : dispatch.threadgroup ? *dispatch.threadgroup : nonempty(required) ? required : automatic();
    const auto fits = [&](NSUInteger threads, NSUInteger bound, NSUInteger fixed, NSUInteger count) {
        return threads <= bound && (fixed == 0U || (threads == fixed && (dispatch.simd_rows || dispatch.threadgroups || count % threads == 0U)));
    };
    return require(nonempty(group) && group.width <= maximum / group.height / group.depth && fits(group.width, limit.width, required.width, grid.width)
                       && fits(group.height, limit.height, required.height, grid.height) && fits(group.depth, limit.depth, required.depth, grid.depth),
        Compute_failure::grid,
        "Threadgroup conflicts with pipeline or device limits")
        .transform([group] { return group; });
}

auto valid_bindings(id<MTLDevice> _Nonnull device,
    std::span<const Buffer_binding> buffers,
    std::span<const Texture_binding> textures,
    std::span<const Threadgroup_memory> memory = {},
    std::span<const Function_table> tables = {}) -> bool {
    const auto unique = []<std::size_t Size>(std::bitset<Size> slots, const auto&... bindings) static {
        const auto index = [](const auto& binding) static { return binding.index; };
        const auto indices = std::views::concat(std::views::transform(bindings, index)...);
        return std::ranges::fold_left(indices, slots, [](auto used, NSUInteger slot) static { return used | (std::bitset<Size>{1U} << slot); }).count() == indices.size();
    };
    return unique(std::bitset<buffer_slots>{}, buffers, tables) && unique(std::bitset<texture_slots>{}, textures) && unique(std::bitset<threadgroup_memory_slots>{}, memory)
           && std::ranges::all_of(buffers, [device](const Buffer_binding& binding) { return binding.buffer.device == device && binding.offset < binding.buffer.length; })
           && std::ranges::all_of(textures,
               [device](const Texture_binding& binding) { return binding.texture.device == device && !binding.texture.framebufferOnly && binding.texture.storageMode != MTLStorageModeMemoryless; })
           && std::ranges::all_of(memory, [](const Threadgroup_memory& binding) static { return binding.length != 0U; })
           && std::ranges::all_of(tables, [](const Function_table& table) static { return !table.functions.empty(); });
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

auto required_bindings(NSArray<id<MTLBinding>>* _Nonnull bindings,
    std::span<const Buffer_binding> buffers,
    std::span<const Texture_binding> textures,
    std::span<const Threadgroup_memory> memory,
    std::span<const Function_table> tables,
    std::string_view entry) -> std::expected<void, Compute_error> {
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
               && (binding.type == MTLBindingTypeBuffer                 ? invalid_buffer()
                   : binding.type == MTLBindingTypeTexture              ? invalid_texture()
                   : binding.type == MTLBindingTypeThreadgroupMemory    ? invalid_memory()
                   : binding.type == MTLBindingTypeVisibleFunctionTable ? !std::ranges::contains(tables, binding.index, &Function_table::index)
                                                                        : binding.argument);
    });
    const id<MTLBinding> refused = missing == slots.end() ? nil : bindings[*missing];
    return refused == nil ? std::expected<void, Compute_error>{}
                          : std::expected<void, Compute_error>{failure(Compute_failure::binding, std::format("{} needs {} at slot {}", entry, refused.name.UTF8String, refused.index))};
}

auto specialized(MTL4LibraryFunctionDescriptor* _Nonnull base, std::span<const Function_constant> constants) -> MTL4FunctionDescriptor* _Nonnull {
    MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
    std::ranges::for_each(constants, [values](const Function_constant& constant) {
        constant.value.visit([values, &constant]<typename Value>(const Value& value) { [values setConstantValue:&value type:scalar_type<Value>() atIndex:constant.index]; });
    });
    MTL4SpecializedFunctionDescriptor* const function = [MTL4SpecializedFunctionDescriptor new];
    function.functionDescriptor = base;
    function.constantValues = values;
    return function;
}

auto library_function(id<MTLLibrary> _Nonnull library, std::string_view entry, std::span<const Function_constant> constants = {}) -> std::expected<MTL4FunctionDescriptor*, Compute_error> {
    NSString* const name = ns_string(entry);
    return present([library newFunctionWithName:name], Compute_failure::function, std::format("No Metal function named {}", entry)).transform([&](id<MTLFunction> _Nonnull found) {
        MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
        function.name = name;
        function.library = library;
        return constants.empty() && found.functionConstantsDictionary.count == 0U ? static_cast<MTL4FunctionDescriptor* _Nonnull>(function) : specialized(function, constants);
    });
}

auto linked_functions(id<MTLLibrary> _Nonnull library, const std::set<std::string, std::less<>>& names) -> std::expected<NSArray<MTL4FunctionDescriptor*>*, Compute_error> {
    return collected(names, [library](const std::string& name) {
        return library_function(library, name);
    }).transform([](const std::vector<MTL4FunctionDescriptor*>& found) -> NSArray<MTL4FunctionDescriptor*>* { return [NSArray arrayWithObjects:found.data() count:found.size()]; });
}

auto program_of(const Dispatch& dispatch) -> Compute_program {
    Compute_program program{
        .entry = dispatch.entry,
        .constants = dispatch.constants,
        .stitched = dispatch.stitched.transform([](const Stitched_graph& graph) static {
            return Stitched_graph{.function_name = graph.function_name, .steps = graph.steps, .next_step = graph.steps.size() > 1U ? graph.next_step : std::string{}};
        }),
        .functions = dispatch.function_tables | std::views::transform(&Function_table::functions) | std::views::join | std::ranges::to<std::set<std::string, std::less<>>>()
    };
    std::ranges::stable_sort(program.constants, {}, &Function_constant::index);
    return program;
}

auto program_of(const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> Render_program {
    auto targets = std::views::indices(color_formats.size()) | std::views::transform([&](std::size_t index) {
        return Render_program::Attachment{.format = color_formats[index], .color = index < draw.targets.size() ? draw.targets[index] : Color_target{}};
    });
    return Render_program{.vertex = draw.vertex_entry, .fragment = draw.fragment_entry, .targets = targets | std::ranges::to<std::vector>()};
}

auto function_table(id<MTLComputePipelineState> _Nonnull pipeline, const Function_table& table) -> std::expected<id<MTLVisibleFunctionTable>, Compute_error> {
    MTLVisibleFunctionTableDescriptor* const descriptor = [MTLVisibleFunctionTableDescriptor new];
    descriptor.functionCount = table.functions.size();
    return present([pipeline newVisibleFunctionTableWithDescriptor:descriptor], Compute_failure::pipeline, "Cannot create a visible function table")
        .and_then([&](id<MTLVisibleFunctionTable> _Nonnull made) {
            return collected(table.functions, [pipeline](const std::string& name) {
                return present([pipeline functionHandleWithName:ns_string(name)], Compute_failure::function, std::format("Pipeline links no function named {}", name));
            }).transform([made](const std::vector<id<MTLFunctionHandle>>& handles) {
                [made setFunctions:handles.data() withRange:NSMakeRange(0U, handles.size())];
                return made;
            });
        });
}

auto stitching_graph(const Stitched_graph& stitched) -> MTLFunctionStitchingGraph* _Nonnull {
    NSMutableArray<MTLFunctionStitchingFunctionNode*>* const nodes = [NSMutableArray arrayWithCapacity:2U * (stitched.steps.size() - 1U)];
    const auto input = [](NSUInteger at) static { return [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:at]; };
    const auto call = [](std::string_view name, NSArray<id<MTLFunctionStitchingNode>>* _Nonnull arguments) static {
        return [[MTLFunctionStitchingFunctionNode alloc] initWithName:ns_string(name) arguments:arguments controlDependencies:@[]];
    };
    const auto position = input(1U);
    const auto extent = input(2U);
    const auto record = input(3U);
    const auto first = call(stitched.steps.front(), @[ input(0U), position, extent, record ]);
    const auto advanced =
        std::ranges::fold_left(stitched.steps | std::views::drop(1U), std::pair{first, static_cast<id<MTLFunctionStitchingNode>>(record)}, [&](const auto& held, const std::string& step) {
            const auto next = call(stitched.next_step, @[ held.second ]);
            [nodes addObject:held.first];
            [nodes addObject:next];
            return std::pair { call(step, @[ held.first, position, extent, next ]), static_cast<id<MTLFunctionStitchingNode>>(next) };
        });
    return [[MTLFunctionStitchingGraph alloc] initWithFunctionName:ns_string(stitched.function_name) nodes:nodes outputNode:advanced.first attributes:@[]];
}

auto stitched_function(id<MTLLibrary> _Nonnull library, const Stitched_graph& stitched) -> std::expected<MTL4StitchedFunctionDescriptor*, Compute_error> {
    return require(!stitched.function_name.empty() && !stitched.steps.empty(), Compute_failure::pipeline, "Stitched graph requires a function name and at least one step")
        .and_then([&] {
            const auto advance = std::views::single(stitched.next_step) | std::views::take(stitched.steps.size() > 1U ? 1 : 0);
            return linked_functions(library, std::views::concat(stitched.steps, advance) | std::ranges::to<std::set<std::string, std::less<>>>());
        })
        .transform([&](NSArray<MTL4FunctionDescriptor*>* _Nonnull functions) {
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

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Compute_program& program) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error>;

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Render_program& program) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error>;

template <typename Program, typename Pipeline, typename Descriptor>
auto cached(std::map<Program, Pipeline_entry<Pipeline, Descriptor>>& held, Program program, id<MTLLibrary> _Nonnull library, id<MTL4Compiler> _Nonnull compiler)
    -> std::expected<Pipeline, Compute_error> {
    const auto found = held.lower_bound(program);
    return found != held.end() && found->first == program ? std::expected<Pipeline, Compute_error>{found->second.pipeline} : make_descriptor(library, program).and_then([&](Descriptor descriptor) {
        return compile_pipeline(compiler, descriptor).transform([&](Pipeline pipeline) {
            return held.emplace_hint(found, std::move(program), Pipeline_entry{.pipeline = pipeline, .descriptor = descriptor})->second.pipeline;
        });
    });
}

template <typename Program, typename Pipeline, typename Descriptor>
auto compiled_descriptor(const std::map<Program, Pipeline_entry<Pipeline, Descriptor>>& pipelines, Pipeline pipeline, const Program& program) -> std::expected<Descriptor, Compute_error> {
    const auto found = pipelines.find(program);
    return found != pipelines.end() && found->second.pipeline == pipeline ? std::expected<Descriptor, Compute_error>{found->second.descriptor}
                                                                          : failure(Compute_failure::pipeline, "Expected a pipeline and its compiled program from the harness");
}

auto resolved_spans(const Timeline& timeline, id<MTLDevice> _Nonnull device) -> std::expected<std::vector<Pass_timing>, Compute_error> {
    const auto frequency_hz = static_cast<double>([device queryTimestampFrequency]);
    NSData* const raw = [timeline.heap resolveCounterRange:NSMakeRange(0U, timeline.used)];
    std::vector<MTL4TimestampHeapEntry> resolved(raw.length / sizeof(MTL4TimestampHeapEntry));
    [raw getBytes:resolved.data() length:resolved.size() * sizeof(MTL4TimestampHeapEntry)];
    const auto entries = resolved | std::views::transform(&MTL4TimestampHeapEntry::timestamp);
    const auto timestamp = [&resolved](NSUInteger slot) { return slot < resolved.size() ? resolved[slot].timestamp : std::uint64_t{}; };
    const auto ticks = timeline.spans | std::views::transform([&](const Timestamp_span& span) { return std::pair{timestamp(span.start_index), timestamp(span.start_index + 1U)}; });
    const auto incomplete = std::ranges::find_if(ticks, [](const auto& stamped) { return stamped.first == 0ULL || stamped.second < stamped.first; });
    const auto at = static_cast<std::size_t>(std::ranges::distance(ticks.begin(), incomplete));
    auto unwritten = std::views::enumerate(entries)
                     | std::views::chunk_by([](const auto& left, const auto& right) { return (std::get<1>(left) == 0U) == (std::get<1>(right) == 0U); })
                     | std::views::filter([](const auto& run) { return std::get<1>(run.front()) == 0U; })
                     | std::views::transform([](const auto& run) { return std::pair{std::get<0>(run.front()), std::get<0>(run.back())}; });
    return require(frequency_hz > 0.0, Compute_failure::timestamp, "Metal did not report a GPU timestamp frequency")
        .and_then([&] {
            return incomplete == ticks.end() ? std::expected<void, Compute_error>{}
                                             : std::expected<void, Compute_error>{failure(Compute_failure::timestamp,
                                                   std::format("Metal returned an incomplete interval for pass {} of {} ({}): ticks {} to {}; {} of {} resolved entries are zero, at index ranges {}",
                                                       at,
                                                       ticks.size(),
                                                       timeline.spans[at].label,
                                                       (*incomplete).first,
                                                       (*incomplete).second,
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

auto reserved(Timeline& timeline, NSUInteger closing) -> std::optional<NSUInteger> { return closing == 0U ? std::nullopt : std::optional{std::exchange(timeline.used, timeline.used + closing + 1U)}; }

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

auto recording_passes(const auto& commands, Commit_mode mode) {
    const auto shares_encoder = [mode](const Compiled_command& left, const Compiled_command& right) {
        const auto stages = left.stages() | right.stages();
        return mode == Commit_mode::unmeasured ? (stages & render_stages) == 0U : mode == Commit_mode::stage_timestamps_precise && stages == MTLStageDispatch;
    };
    return commands | std::views::chunk_by(shares_encoder) | std::views::transform([mode](auto run) {
        const auto count = std::ranges::distance(run);
        const auto width = mode == Commit_mode::stage_timestamps_precise && count >= precise_timestamp_limit ? decltype(count){precise_timestamp_limit - 1} : count;
        return std::views::iota(decltype(count){0}, count)
               | std::views::stride(width)
               | std::views::transform([first = run.begin(), width, count](auto offset) { return std::views::counted(first + offset, std::min(width, count - offset)); });
    }) | std::views::join;
}

auto attachments(const Compiled_render& render) {
    const auto texture = [](const auto& attachment) static { return attachment.texture; };
    return std::views::concat(render.colors | std::views::transform(texture), render.depth | std::views::transform(texture));
}

auto memoryless(id<MTLTexture> texture) -> bool { return texture.storageMode == MTLStorageModeMemoryless; }

template <typename Encoder>
auto encode_pass(Encoder encoder, std::string_view detail, std::invocable<Encoder> auto encode) -> std::expected<void, Compute_error> {
    return present(encoder, Compute_failure::command, detail).transform([&](Encoder opened) {
        const id<MTL4CommandEncoder> owner = opened;
        recording([&] { std::invoke(std::move(encode), opened); }, [owner] { [owner endEncoding]; });
    });
}

auto with_allocations(const Compiled_command& command, auto consume) {
    const auto bindings = [](const auto& buffers, const auto& textures) static {
        return std::views::concat(buffers | std::views::transform([](const Buffer_binding& binding) static -> id<MTLAllocation> { return binding.buffer; }),
            textures | std::views::transform([](const Texture_binding& binding) static -> id<MTLAllocation> { return binding.texture; }));
    };
    return command.visit(Overloaded{
        [&](const Kernel& kernel) {
            return consume(std::views::concat(bindings(kernel.dispatch.buffers, kernel.dispatch.textures),
                kernel.function_tables | std::views::transform([](id<MTLVisibleFunctionTable> table) -> id<MTLAllocation> { return table; }),
                kernel.dispatch.indirect_resources,
                std::views::single(static_cast<id<MTLAllocation>>(kernel.pipeline))));
        },
        [&](const Fill& fill) { return consume(std::array<id<MTLAllocation>, 1>{fill.buffer}); },
        [&](const Copy& copy) { return consume(std::array<id<MTLAllocation>, 2>{copy.source, copy.destination}); },
        [&](const Compiled_render& render) {
            const auto drawn = render.draws | std::views::transform([&](const Compiled_draw& compiled) {
                const auto& draw = compiled.draw;
                return std::views::concat(bindings(draw.vertex_buffers, draw.vertex_textures),
                    bindings(draw.fragment_buffers, draw.fragment_textures),
                    std::views::single(static_cast<id<MTLAllocation>>(compiled.pipeline)));
            });
            const auto resident = attachments(render) | std::views::filter(std::not_fn(memoryless)) | std::views::transform([](id<MTLTexture> texture) -> id<MTLAllocation> { return texture; });
            return consume(std::views::concat(resident, drawn | std::views::join));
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
    return encode_pass([command_buffer renderCommandEncoderWithDescriptor:descriptor], "Cannot create a Metal 4 render encoder", [&](id<MTL4RenderCommandEncoder> _Nonnull encoder) {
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
            retained_objects.push_back(draw.depth_stencil_state);
            [encoder setRenderPipelineState:compiled.pipeline];
            [encoder setDepthStencilState:draw.depth_stencil_state];
            [encoder drawPrimitives:draw.primitive vertexStart:0U vertexCount:draw.vertex_count instanceCount:draw.instance_count];
        });
        std::ranges::for_each(start, [&](NSUInteger slot) {
            std::ranges::for_each(std::views::indices(marks.size()), [&](std::size_t at) {
                stamp(marks[at].stage, slot + at + 1U);
                timeline.spans.push_back(Timestamp_span{.label = std::format("{}{}", label, marks[at].suffix), .start_index = slot + at});
            });
        });
    });
}

auto encode_compute(id<MTL4CommandBuffer> _Nonnull command_buffer, id<MTL4ArgumentTable> _Nonnull table, const auto& commands, Timeline& timeline) -> std::expected<void, Compute_error> {
    const auto start = reserved(timeline, timeline.mode == Commit_mode::unmeasured ? 0U : static_cast<NSUInteger>(commands.size()));
    const auto blit_start = commands.front().stages() == MTLStageBlit ? start : std::nullopt;
    const auto stamp_blit = [&](NSUInteger slot) { [command_buffer writeTimestampIntoHeap:timeline.heap atIndex:slot]; };
    std::ranges::for_each(blit_start, stamp_blit);
    return encode_pass([command_buffer computeCommandEncoder], "Cannot create a Metal 4 compute encoder", [&](id<MTL4ComputeCommandEncoder> _Nonnull encoder) {
        const Overloaded encode{
            [&](const Kernel& kernel) {
                bind_arguments(table, kernel.dispatch.buffers, kernel.dispatch.textures);
                std::ranges::for_each(std::views::zip(kernel.dispatch.function_tables, kernel.function_tables), [table](const auto& row) {
                    const auto& [binding, functions] = row;
                    [table setResource:functions.gpuResourceID atBufferIndex:binding.index];
                });
                [encoder setComputePipelineState:kernel.pipeline];
                std::ranges::for_each(kernel.dispatch.threadgroup_memory,
                    [encoder](const Threadgroup_memory& memory) { [encoder setThreadgroupMemoryLength:memory.blocks() * Threadgroup_memory::alignment atIndex:memory.index]; });
                kernel.dispatch.threadgroups ? [encoder dispatchThreadgroups:*kernel.dispatch.threadgroups threadsPerThreadgroup:kernel.group]
                                             : [encoder dispatchThreads:kernel.dispatch.grid threadsPerThreadgroup:kernel.group];
            },
            [encoder](const Fill& fill) { [encoder fillBuffer:fill.buffer range:NSMakeRange(0U, fill.buffer.length) value:fill.value]; },
            [encoder](const Copy& copy) { [encoder copyFromBuffer:copy.source sourceOffset:0U toBuffer:copy.destination destinationOffset:0U size:copy.source.length]; },
            [](const Compiled_render&) { __builtin_verbose_trap("compute harness", "render pass in a compute encoder"); }
        };
        const auto dispatch_start = blit_start ? std::nullopt : start;
        const auto stamp = [&](NSUInteger slot) { [encoder writeTimestampWithGranularity:MTL4TimestampGranularityPrecise intoHeap:timeline.heap atIndex:slot]; };
        const auto step = [&](const auto& row) {
            const auto& [offset, command] = row;
            const auto index = static_cast<NSUInteger>(offset);
            command.visit(encode);
            std::ranges::for_each(dispatch_start, [&](NSUInteger slot) { stamp(slot + index + 1U); });
            std::ranges::for_each(start, [&](NSUInteger slot) { timeline.spans.push_back(Timestamp_span{.label = std::string{command.label()}, .start_index = slot + index}); });
        };
        const auto indexed = commands | std::views::enumerate;
        [encoder setArgumentTable:table];
        [encoder barrierAfterQueueStages:compute_stages | render_stages beforeStages:compute_stages visibilityOptions:MTL4VisibilityOptionDevice];
        std::ranges::for_each(dispatch_start, stamp);
        step(indexed.front());
        std::ranges::for_each(indexed | std::views::drop(1U), [&](const auto& row) {
            [encoder barrierAfterEncoderStages:compute_stages beforeEncoderStages:compute_stages visibilityOptions:MTL4VisibilityOptionDevice];
            step(row);
        });
    }).transform([&] { std::ranges::for_each(blit_start, [&](NSUInteger slot) { stamp_blit(slot + 1U); }); });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_commit::Report::complete(id<MTL4CommitFeedback> _Nonnull feedback, id<MTLDevice> _Nonnull device) -> void {
    auto result = contain(
        [&] -> std::expected<Commit_timing, Compute_error> {
            const Gpu_interval interval{.start = feedback.GPUStartTime, .end = feedback.GPUEndTime};
            const auto error = feedback.error;
            const bool valid = error == nil && interval.start > 0.0 && interval.end > interval.start && std::isfinite(interval.end);
            const auto& timeline = resources_->timeline;
            const auto timing = [interval](std::vector<Pass_timing> spans) { return Commit_timing{.gpu = interval, .encode_ns = 0.0, .cpu_wait_ns = 0.0, .spans = std::move(spans)}; };
            return !valid                   ? failure(Compute_failure::command, std::format("{} reported a failed Metal 4 commit or missing GPU interval", device.name.UTF8String), error)
                   : timeline.spans.empty() ? std::expected<Commit_timing, Compute_error>{timing({})}
                                            : resolved_spans(timeline, device).transform(timing);
        },
        "Cannot read Metal commit feedback");
    @autoreleasepool {
        resources_.reset();
    }
    {
        const std::scoped_lock lock{mutex_};
        outcome_.emplace(std::move(result));
        published_.store(true, std::memory_order::release);
    }
    ready_.notify_all();
}

auto Gpu_commit::wait(std::stop_token stop) const -> std::expected<Commit_timing, Compute_error> {
    const auto begin = clock_();
    const auto landed = report_->await(stop);
    const double wait_ns = std::chrono::duration<double, std::nano>{clock_() - begin}.count();
    const auto timing = [this, wait_ns](const Commit_timing& result) { return Commit_timing{.gpu = result.gpu, .encode_ns = encode_ns_, .cpu_wait_ns = wait_ns, .spans = result.spans}; };
    const auto explain = [](Compute_error error) static { return error.detail.empty() ? Compute_error{.kind = error.kind, .detail = "Cannot report Metal commit feedback"} : std::move(error); };
    return landed                  ? landed->transform(timing).transform_error(explain)
           : stop.stop_requested() ? failure(Compute_failure::cancelled, "Metal commit wait was cancelled")
                                   : failure(Compute_failure::command, std::format("Metal 4 commit reported no feedback within {}", completion_timeout));
}

auto Compute_harness::open(const std::filesystem::path& library_path, id<MTLDevice> _Nullable owner) -> std::expected<Compute_harness, Compute_error> {
    @autoreleasepool {
        return (owner == nil ? select_device() : std::expected<id<MTLDevice>, Compute_error>{owner})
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
                return written.and_then([&](id<MTLSharedEvent> event) {
                    std::array<State::Slot, ring_depth> slots{};
                    std::ranges::generate(slots, [device] { return State::Slot{.allocator = [device newCommandAllocator], .command = [device newCommandBuffer]}; });
                    return require(std::ranges::all_of(slots, [](const State::Slot& slot) static { return slot.allocator != nil && slot.command != nil; }),
                        Compute_failure::command,
                        "Cannot create Metal 4 command allocators and command buffers")
                        .transform(
                            [&] { return Compute_harness{std::make_shared<State>(device, *queue, *library, *compiler, *compute_table, *vertex_table, *fragment_table, std::move(slots), event)}; });
                });
            });
    }
}

auto Compute_harness::device() const noexcept -> id<MTLDevice> _Nonnull { return state_->device; }

auto Compute_harness::descriptor(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    const std::scoped_lock lock{state_->compilation};
    return compiled_descriptor(state_->pipelines, kernel.pipeline, program_of(kernel.dispatch));
}

auto Compute_harness::descriptor(const Compiled_draw& draw) const -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error> {
    const std::scoped_lock lock{state_->compilation};
    return compiled_descriptor(state_->render_pipelines, draw.pipeline, program_of(draw.draw, draw.color_formats));
}

auto Compute_harness::buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(length != 0U && length <= state_->device.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, length] {
            return present([state_->device newBufferWithLength:length options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::Texture_readback::copy_to(std::span<std::byte> destination) const -> void {
    [texture getBytes:destination.data() bytesPerRow:row_bytes bytesPerImage:image_stride fromRegion:region mipmapLevel:level slice:slice];
}

auto Compute_harness::texture_readback(id<MTLTexture> _Nullable texture, MTLRegion region, NSUInteger level, std::optional<NSUInteger> slice) const -> std::expected<Texture_readback, Compute_error> {
    const bool readable = texture != nil && texture.device == device() && texture.storageMode == MTLStorageModeShared && !texture.framebufferOnly && texture.sampleCount == 1U;
    const auto type = texture.textureType;
    const bool subresource = level < texture.mipmapLevelCount && (slice ? type == MTLTextureType2DArray && *slice < texture.arrayLength : type == MTLTextureType2D || type == MTLTextureType3D);
    return require(readable && subresource, Compute_failure::readback, "Expected a CPU-readable mip or slice on the harness device").and_then([&] -> std::expected<Texture_readback, Compute_error> {
        const auto layout = pixel_format_layout(texture.pixelFormat, MTLBlitOptionNone);
        const auto transfer = pixel_transfer_footprint(layout.block, region.size, 0U, 0U);
        const auto fits = [level](NSUInteger origin, NSUInteger size, NSUInteger full, size_t block) {
            const auto limit = std::max(1UL, full >> level);
            return origin <= limit && size <= limit - origin && origin % block == 0U && (size % block == 0U || size == limit - origin);
        };
        return require(transfer.required_bytes != 0U && fits(region.origin.x, region.size.width, texture.width, layout.block.width)
                           && fits(region.origin.y, region.size.height, texture.height, layout.block.height) && fits(region.origin.z, region.size.depth, texture.depth, 1U),
            Compute_failure::readback,
            "Texture readback region exceeds its mip or cuts through a pixel block")
            .transform([&] {
                return Texture_readback{
                    .texture = static_cast<id<MTLTexture> _Nonnull>(texture),
                    .region = region,
                    .level = level,
                    .slice = slice.value_or(0U),
                    .row_bytes = transfer.row_stride,
                    .image_stride = region.size.depth > 1U ? transfer.image_stride : 0U,
                    .required_bytes = transfer.required_bytes,
                    .block_bytes = layout.block.bytes,
                    .channels = layout.channels,
                    .component = layout.component
                };
            });
    });
}

auto Compute_harness::texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial, Texture_layout layout) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const NSUInteger slices = layout.slices.value_or(1U);
        const NSUInteger planes = layout.volume ? extent.depth : slices;
        const auto type = layout.volume ? MTLTextureType3D : layout.slices ? MTLTextureType2DArray : MTLTextureType2D;
        const auto limit = pixel_texture_maximum_width(state_->device, type);
        const auto block = pixel_format_layout(format, MTLBlitOptionNone).block;
        const auto source = pixel_transfer_footprint(block, MTLSizeMake(extent.width, extent.height, planes), layout.bytes_per_row, layout.bytes_per_image);
        const bool fits = initial.empty() ? layout.bytes_per_row == 0U && layout.bytes_per_image == 0U
                                          : source.required_bytes != 0U && source.required_bytes <= initial.size()
                                                && source.row_stride / block.bytes <= pixel_transfer_maximum_row_blocks(state_->device, type, block);
        return require(nonempty(extent) && (layout.volume ? !layout.slices && extent.depth <= limit : extent.depth == 1U) && extent.width <= limit && extent.height <= limit && slices != 0U
                           && slices <= texture_array_limit && format != MTLPixelFormatInvalid && format != MTLPixelFormatUnspecialized,
            Compute_failure::texture,
            "Expected a nonempty 2D, 2D array or 3D texture with a concrete format and dimensions within device limits")
            .and_then([&] { return require(fits, Compute_failure::texture, "Initial image has an invalid size or row stride"); })
            .and_then([&] {
                MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
                descriptor.textureType = type;
                descriptor.depth = extent.depth;
                descriptor.arrayLength = slices;
                descriptor.storageMode = MTLStorageModeShared;
                descriptor.usage = usage;
                return present([state_->device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture");
            })
            .transform([&](id<MTLTexture> _Nonnull made) {
                const bool volume_transfer = !initial.empty() && layout.volume && source.image_stride / source.row_stride > (extent.height - 1U) / block.height;
                const auto copies = initial.empty() ? 0U : volume_transfer ? 1U : planes;
                std::ranges::for_each(std::views::indices(copies), [&](NSUInteger plane) {
                    const auto depth = volume_transfer ? planes : 1U;
                    [made replaceRegion:MTLRegionMake3D(0U, 0U, layout.volume ? plane : 0U, extent.width, extent.height, depth)
                            mipmapLevel:0
                                  slice:layout.volume ? 0U : plane
                              withBytes:initial.subspan(plane * source.image_stride, volume_transfer ? source.required_bytes : source.image_bytes).data()
                            bytesPerRow:source.row_stride
                          bytesPerImage:depth > 1U ? source.image_stride : 0U];
                });
                return made;
            });
    }
}

auto Compute_harness::residency_scope(std::span<const std::vector<Compiled_command>> frames) const -> std::expected<Residency_scope, Compute_error> {
    @autoreleasepool {
        std::vector<id<MTLAllocation>> allocations;
        std::ranges::for_each(frames | std::views::join, [&allocations](const auto& command) { with_allocations(command, [&allocations](auto&& resources) { allocations.append_range(resources); }); });
        MTLResidencySetDescriptor* const descriptor = [MTLResidencySetDescriptor new];
        descriptor.initialCapacity = allocations.size();
        NSError* error = nil;
        const id<MTLResidencySet> made = [state_->device newResidencySetWithDescriptor:descriptor error:&error];
        return present(made, Compute_failure::buffer, "Cannot create workload MTLResidencySet", error).transform([&](id<MTLResidencySet> _Nonnull set) {
            const auto commit = [this, set] {
                [set commit];
                NSArray<id<MTLAllocation>>* const held = set.allAllocations;
                return Residency_scope{
                    std::make_shared<Residency_scope::Membership>(state_->queue, set, held),
                    Residency_metrics{
                        .residency_bytes = set.allocatedSize,
                        .resource_bytes = std::ranges::fold_left(std::views::indices(held.count), NSUInteger{0U}, [held](NSUInteger sum, NSUInteger at) { return sum + held[at].allocatedSize; }),
                        .allocation_count = set.allocationCount
                    }
                };
            };
            const auto populated = [&] {
                [set addAllocations:allocations.data() count:allocations.size()];
                return commit();
            };
            return allocations.empty() ? commit() : populated();
        });
    }
}

auto Compute_harness::compile(std::span<const Step> steps) const -> std::expected<std::vector<Compiled_command>, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const std::scoped_lock lock{held.compilation};
        const auto kernel_pipeline = [&held](const Dispatch& dispatch) {
            return cached(held.pipelines, program_of(dispatch), held.library, held.compiler).transform_error([&](Compute_error error) {
                return Compute_error{.kind = error.kind, .detail = std::format("Pipeline for {}. {}", dispatch.entry, error.detail)};
            });
        };
        const auto draw_pipeline = [&held](const Render_draw& draw, std::span<const MTLPixelFormat> formats) {
            return cached(held.render_pipelines, program_of(draw, formats), held.library, held.compiler).transform_error([&](Compute_error error) {
                return Compute_error{.kind = error.kind, .detail = std::format("Render pipeline for {}+{}. {}", draw.vertex_entry, draw.fragment_entry, error.detail)};
            });
        };
        const Overloaded resolve{
            [&](Dispatch dispatch) -> std::expected<Compiled_command, Compute_error> {
                const auto extent = dispatch.simd_rows ? dispatch.grid : dispatch.threadgroups.value_or(dispatch.grid);
                return require(nonempty(extent), Compute_failure::grid, "Dispatch grid must be nonempty")
                    .and_then([&] {
                        return require(valid_bindings(held.device, dispatch.buffers, dispatch.textures, dispatch.threadgroup_memory, dispatch.function_tables)
                                           && !std::ranges::contains(dispatch.indirect_resources, nil),
                            Compute_failure::binding,
                            "Expected valid buffers, textures and threadgroup memory in unique slots on the dispatch device");
                    })
                    .and_then([&] { return kernel_pipeline(dispatch); })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull made) {
                        return present(made.reflection, Compute_failure::pipeline, "Missing compute binding reflection")
                            .and_then([&](MTLComputePipelineReflection* reflection) {
                                return required_bindings(reflection.bindings, dispatch.buffers, dispatch.textures, dispatch.threadgroup_memory, dispatch.function_tables, dispatch.entry);
                            })
                            .and_then([&] {
                                return require(memory_fits(dispatch.threadgroup_memory, made.staticThreadgroupMemoryLength, held.device.maxThreadgroupMemoryLength),
                                    Compute_failure::binding,
                                    std::format("{} threadgroup memory exceeds the device limit", dispatch.entry));
                            })
                            .and_then([&] { return resolve_group(dispatch, made); })
                            .and_then([&](MTLSize group) {
                                const auto threadgroups = dispatch.simd_rows ? std::optional{MTLSizeMake(1U + (extent.width - 1U) / group.width, extent.height, extent.depth)} : dispatch.threadgroups;
                                const auto grid = threadgroups.value_or(dispatch.grid);
                                const auto unit = threadgroups ? group : MTLSizeMake(1U, 1U, 1U);
                                constexpr auto limit = std::numeric_limits<std::uint32_t>::max();
                                return require(grid.width <= limit / unit.width && grid.height <= limit / unit.height && grid.depth <= limit / unit.depth,
                                    Compute_failure::grid,
                                    "Dispatch extent exceeds Metal's grid coordinates")
                                    .and_then([&] { return collected(dispatch.function_tables | std::views::transform([made](const Function_table& table) { return function_table(made, table); })); })
                                    .transform([&](std::vector<id<MTLVisibleFunctionTable>> tables) {
                                        dispatch.threadgroups = threadgroups;
                                        return Kernel{.pipeline = made, .group = group, .dispatch = std::move(dispatch), .function_tables = std::move(tables)};
                                    });
                            });
                    });
            },
            [&](const Fill& fill) -> std::expected<Compiled_command, Compute_error> {
                return require(fill.buffer.device == held.device, Compute_failure::binding, "Fill requires a buffer on the command device").transform([&] { return fill; });
            },
            [&](const Copy& copy) -> std::expected<Compiled_command, Compute_error> {
                return require(
                    copy.source.device == held.device && copy.destination.device == held.device && copy.source.length <= copy.destination.length && disjoint_copy(copy.source, copy.destination),
                    Compute_failure::binding,
                    "Copy requires nonoverlapping buffers on the command device and room for the entire source")
                    .transform([&] { return copy; });
            },
            [&](const Render_pass& render) -> std::expected<Compiled_command, Compute_error> {
                return require(valid_attachments(held.device, render), Compute_failure::binding, "Expected compatible single-sample render attachments on the command device")
                    .and_then([&] { return require(!render.draws.empty(), Compute_failure::binding, "Render pass requires draw commands"); })
                    .and_then([&] {
                        const auto formats = render.colors | std::views::transform([](const Render_attachment& color) { return color.texture.pixelFormat; }) | std::ranges::to<std::vector>();
                        const auto draws = render.draws | std::views::transform([&](const Render_draw& draw) -> std::expected<Compiled_draw, Compute_error> {
                            return require(valid_bindings(held.device, draw.vertex_buffers, draw.vertex_textures) && valid_bindings(held.device, draw.fragment_buffers, draw.fragment_textures)
                                               && draw.vertex_count > 0U && draw.instance_count > 0U && draw.targets.size() <= formats.size(),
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
                                            return required_bindings(reflection.vertexBindings, draw.vertex_buffers, draw.vertex_textures, {}, {}, draw.vertex_entry).and_then([&] {
                                                return required_bindings(reflection.fragmentBindings, draw.fragment_buffers, draw.fragment_textures, {}, {}, draw.fragment_entry);
                                            });
                                        })
                                        .transform([&] { return Compiled_draw{.pipeline = made, .color_formats = formats, .draw = draw}; });
                                });
                        });
                        return collected(draws).transform([&](std::vector<Compiled_draw> compiled) -> Compiled_command {
                            return Compiled_render{.label = render.label, .colors = render.colors, .draws = std::move(compiled), .depth = render.depth};
                        });
                    });
            }
        };
        return collected(steps, [&resolve](const Step& step) { return step.visit(resolve); });
    }
}

auto Compute_harness::commit(std::span<const Compiled_command> commands, const Residency_scope& residency, Commit_mode mode, const std::function<std::chrono::steady_clock::time_point()>& clock) const
    -> std::expected<Gpu_commit, Compute_error> {
    return commit(commands, 0U, commands.size(), residency, mode, clock);
}

auto Compute_harness::commit(std::span<const Compiled_command> cycle,
    std::size_t start,
    std::size_t count,
    const Residency_scope& residency,
    Commit_mode mode,
    const std::function<std::chrono::steady_clock::time_point()>& clock) const -> std::expected<Gpu_commit, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const std::scoped_lock lock{held.encoding};
        auto& slot = held.slots[held.submitted % held.slots.size()];
        const auto commands = std::views::indices(count) | std::views::transform([=](std::size_t index) -> const Compiled_command& {
            const auto tail = cycle.size() - start;
            return cycle[index < tail ? start + index : (index - tail) % cycle.size()];
        });
        return require(count != 0U && start < cycle.size() && std::in_range<std::ptrdiff_t>(count), Compute_failure::command, "Expected a nonempty command window starting inside its cycle")
            .and_then([&] { return require(residency.membership_ && residency.membership_->queue == held.queue, Compute_failure::command, "Residency scope belongs to another harness"); })
            .and_then([&] {
                const auto resident = [set = residency.membership_->set](id<MTLAllocation> resource) { return [set containsAllocation:resource]; };
                return require(std::ranges::all_of(commands | std::views::take(static_cast<std::ptrdiff_t>(std::min(count, cycle.size()))),
                                   [&](const auto& command) { return with_allocations(command, [&](auto&& resources) { return std::ranges::all_of(resources, resident); }); }),
                    Compute_failure::binding,
                    "A command references an allocation outside the residency set");
            })
            .and_then([&] { return require(!slot.report || slot.report->await().has_value(), Compute_failure::command, "Metal 4 command allocator stayed in flight past the completion timeout"); })
            .and_then([&] -> std::expected<NSUInteger, Compute_error> {
                const auto precise = mode == Commit_mode::stage_timestamps_precise;
                NSUInteger counters{};
                const auto render_count = [&] { return static_cast<NSUInteger>(std::ranges::count(commands, render_stages, &Compiled_command::stages)); };
                const auto prepare = [&] {
                    MTL4CounterHeapDescriptor* const descriptor = [MTL4CounterHeapDescriptor new];
                    descriptor.type = MTL4CounterHeapTypeTimestamp;
                    descriptor.count = counters;
                    NSError* error = nil;
                    const auto heap = [held.device newCounterHeapWithDescriptor:descriptor error:&error];
                    return present(heap, Compute_failure::timestamp, "Cannot allocate timestamps for the entire submission", error).transform([&](id<MTL4CounterHeap> made) {
                        slot.counters = made;
                        return counters;
                    });
                };
                const bool fits = mode == Commit_mode::unmeasured || (!ckd_mul(&counters, count, 2U) && (!precise || !ckd_add(&counters, counters, render_count())));
                return !fits                             ? failure(Compute_failure::timestamp, "Submission timestamp count exceeds host capacity")
                       : counters <= slot.counters.count ? std::expected<NSUInteger, Compute_error>{counters}
                                                         : prepare();
            })
            .and_then([&](NSUInteger counters) {
                const id<MTL4CommandBuffer> command_buffer = slot.command;
                const auto encode_start = clock();
                auto report = std::make_shared<Gpu_commit::Report>(
                    Gpu_commit::Report::Resources{.residency = residency, .allocator = slot.allocator, .command = slot.command, .timeline = {.heap = slot.counters, .mode = mode}});
                auto& resources = *report->resources_;
                [resources.allocator reset];
                [command_buffer beginCommandBufferWithAllocator:resources.allocator];
                const auto encoded = recording(
                    [&] {
                        [command_buffer useResidencySet:residency.membership_->set];
                        [(mode == Commit_mode::unmeasured ? nil : resources.timeline.heap) invalidateCounterRange:NSMakeRange(0U, counters)];
                        return std::ranges::fold_left(recording_passes(commands, mode), std::expected<void, Compute_error>{}, [&](auto done, const auto& batch) {
                            return std::move(done).and_then([&] {
                                const auto& command = batch.front();
                                return command.visit(Overloaded{
                                    [&](const Compiled_render& render) {
                                        return encode_render(command_buffer, held.vertex_table, held.fragment_table, render, command.label(), resources.retained_objects, resources.timeline);
                                    },
                                    [&](const auto&) { return encode_compute(command_buffer, held.compute_table, batch, resources.timeline); }
                                });
                            });
                        });
                    },
                    [command_buffer] { [command_buffer endCommandBuffer]; });
                return encoded.transform([&] {
                    const auto device = held.device;
                    const std::uint64_t mark = held.submitted + 1U;
                    MTL4CommitOptions* const options = [MTL4CommitOptions new];
                    [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
                        report->complete(feedback, device);
                    }];
                    const std::array<id<MTL4CommandBuffer>, 1> submitted{command_buffer};
                    [held.queue waitForEvent:held.written value:held.submitted];
                    [held.queue commit:submitted.data() count:submitted.size() options:options];
                    [held.queue signalEvent:held.written value:mark];
                    slot.report = report;
                    held.submitted = mark;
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

auto Compiled_command::stages() const -> MTLStages {
    return visit<MTLStages>(
        Overloaded{[](const Compiled_render&) static { return render_stages; }, [](const Kernel&) static { return MTLStageDispatch; }, [](const Blit auto&) static { return MTLStageBlit; }});
}

auto Compiled_command::label() const -> std::string_view {
    return visit<std::string_view>(Overloaded{
        [](const Kernel& kernel) static -> std::string_view { return kernel.dispatch.pass_label.empty() ? kernel.dispatch.entry : kernel.dispatch.pass_label; },
        [](const Fill&) static { return std::string_view{"fill"}; },
        [](const Copy&) static { return std::string_view{"copy"}; },
        [](const Compiled_render& render) static -> std::string_view { return render.label.empty() ? std::string_view{"render"} : render.label; }
    });
}

auto ns_string(std::string_view text) -> NSString* _Nonnull {
    NSString* const created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created == nil ? @"" : created;
}

auto failure(Compute_failure kind, std::string_view detail, NSError* _Nullable error) -> std::unexpected<Compute_error> {
    const char* const message = error.localizedDescription.UTF8String;
    return std::unexpected{Compute_error{.kind = kind, .detail = message == nullptr ? std::string{detail} : std::format("{}: {} ({}): {}", detail, error.domain.UTF8String, error.code, message)}};
}

auto require(bool holds, Compute_failure kind, std::string_view detail, NSError* _Nullable error) -> std::expected<void, Compute_error> {
    return holds ? std::expected<void, Compute_error>{} : failure(kind, detail, error);
}

auto Function_constant::operator<=>(const Function_constant& other) const noexcept -> std::strong_ordering {
    const auto key = [](const Function_constant& constant) static noexcept {
        constexpr Overloaded encode{
            [](bool flag) static noexcept { return static_cast<std::uint32_t>(flag); },
            []<typename Scalar>(Scalar number) static noexcept { return std::bit_cast<std::uint32_t>(number); }
        };
        const auto bits = constant.value.valueless_by_exception() ? 0U : constant.value.visit(encode);
        return std::tuple{constant.index, constant.value.index(), bits};
    };
    return key(*this) <=> key(other);
}

namespace {

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Compute_program& program) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    const auto stitched = [&](NSArray<MTL4FunctionDescriptor*>* _Nonnull functions) -> std::expected<NSArray<MTL4FunctionDescriptor*>*, Compute_error> {
        return program.stitched
                   ? stitched_function(library, *program.stitched).transform([functions](MTL4StitchedFunctionDescriptor* _Nonnull function) { return [functions arrayByAddingObject:function]; })
                   : std::expected<NSArray<MTL4FunctionDescriptor*>*, Compute_error>{functions};
    };
    return library_function(library, program.entry, program.constants).and_then([&](MTL4FunctionDescriptor* _Nonnull entry) {
        return linked_functions(library, program.functions).and_then(stitched).transform([&](NSArray<MTL4FunctionDescriptor*>* _Nonnull functions) {
            MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
            linking.functionDescriptors = functions;
            MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
            descriptor.options = reflected();
            descriptor.computeFunctionDescriptor = entry;
            descriptor.staticLinkingDescriptor = functions.count == 0U ? nil : linking;
            return descriptor;
        });
    });
}

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Render_program& program) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error> {
    return library_function(library, program.vertex).and_then([&](MTL4FunctionDescriptor* _Nonnull vertex) {
        return library_function(library, program.fragment).transform([&](MTL4FunctionDescriptor* _Nonnull fragment) {
            MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
            descriptor.options = reflected();
            descriptor.vertexFunctionDescriptor = vertex;
            descriptor.fragmentFunctionDescriptor = fragment;
            std::ranges::for_each(program.targets | std::views::enumerate, [&](const auto& row) {
                const auto& [at, binding] = row;
                const auto& [format, target] = binding;
                MTL4RenderPipelineColorAttachmentDescriptor* const attachment = descriptor.colorAttachments[static_cast<NSUInteger>(at)];
                attachment.pixelFormat = format;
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

}

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Dispatch& dispatch) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    return make_descriptor(library, program_of(dispatch));
}

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error> {
    return make_descriptor(library, program_of(draw, color_formats));
}

auto compile_pipeline(id<MTL4Compiler> _Nonnull compiler, MTL4ComputePipelineDescriptor* _Nonnull descriptor, MTL4CompilerTaskOptions* _Nullable options)
    -> std::expected<id<MTLComputePipelineState>, Compute_error> {
    NSError* error = nil;
    const auto pipeline = [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:options error:&error];
    return present(pipeline, Compute_failure::pipeline, "Cannot compile Metal 4 compute pipeline", error);
}

auto compile_pipeline(id<MTL4Compiler> _Nonnull compiler, MTL4RenderPipelineDescriptor* _Nonnull descriptor, MTL4CompilerTaskOptions* _Nullable options)
    -> std::expected<id<MTLRenderPipelineState>, Compute_error> {
    NSError* error = nil;
    const auto pipeline = [compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:options error:&error];
    return present(pipeline, Compute_failure::pipeline, "Cannot compile Metal 4 render pipeline", error);
}

auto select_device() -> std::expected<id<MTLDevice>, Compute_error> {
    @autoreleasepool {
        NSArray<id<MTLDevice>>* const listed = MTLCopyAllDevices();
        const id<MTLDevice> fallback = MTLCreateSystemDefaultDevice();
        const auto candidates = std::views::indices(listed.count + 1U) | std::views::transform([listed, fallback](NSUInteger at) { return at == 0U ? fallback : listed[at - 1U]; });
        const auto rank = [](id<MTLDevice> device) static {
            const auto families = std::views::concat(std::views::iota(std::to_underlying(MTLGPUFamilyApple1), std::to_underlying(MTLGPUFamilyApple11) + 1),
                std::views::iota(std::to_underlying(MTLGPUFamilyMetal3), std::to_underlying(MTLGPUFamilyMetal4) + 1));
            return device == nil ? -1L : std::ranges::count_if(families, [device](NSInteger family) { return [device supportsFamily:static_cast<MTLGPUFamily>(family)]; });
        };
        return present(std::ranges::max(candidates, {}, rank), Compute_failure::device, "No Metal device");
    }
}

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error> {
    return require(holds, Compute_failure::feature, std::format("{} lacks {}", device.name.UTF8String, capability));
}

}
