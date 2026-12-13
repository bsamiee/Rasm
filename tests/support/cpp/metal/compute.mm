#include "metal/compute.hpp"

#include <stdckdint.h>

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
constexpr std::chrono::seconds completion_timeout{30};
constexpr MTLStages ordered_stages = MTLStageDispatch | MTLStageBlit;

}

// --- [MODELS] --------------------------------------------------------------------------

struct Gpu_commit::Report {
    std::mutex lock{};
    std::condition_variable landed{};
    std::optional<std::expected<Gpu_interval, Compute_error>> outcome{};
};

struct Compute_harness::State {
    id<MTLDevice> _Nonnull device;
    id<MTL4CommandQueue> _Nonnull queue;
    id<MTLLibrary> _Nonnull library;
    id<MTL4Compiler> _Nonnull compiler;
    id<MTL4ArgumentTable> _Nonnull table;
    id<MTLResidencySet> _Nonnull residency;
    std::array<id<MTL4CommandAllocator>, ring_depth> allocators;
    std::array<id<MTL4CommandBuffer>, ring_depth> commands;
    std::array<std::shared_ptr<Gpu_commit::Report>, ring_depth> reports{};
    std::size_t submitted{};
    std::map<std::string, id<MTLComputePipelineState>, std::less<>> pipelines{};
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

auto valid_bindings(id<MTLDevice> _Nonnull device, const Dispatch& dispatch) -> bool {
    const bool buffers_ok = std::ranges::all_of(dispatch.buffers, [&](const Buffer_binding& binding) {
        return binding.index < bind_slots && binding.buffer != nil && binding.buffer.device == device && binding.offset < binding.buffer.length
               && std::ranges::count(dispatch.buffers, binding.index, &Buffer_binding::index) == 1;
    });
    const bool textures_ok = std::ranges::all_of(dispatch.textures, [&](const Texture_binding& binding) {
        return binding.index < bind_slots && binding.texture != nil && binding.texture.device == device && std::ranges::count(dispatch.textures, binding.index, &Texture_binding::index) == 1;
    });
    return buffers_ok && textures_ok;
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
                const auto described = static_cast<id<MTLBufferBinding>>(binding);
                return found == dispatch.buffers.end() || found->offset % std::max(1UL, described.bufferAlignment) != 0 || found->buffer.length - found->offset < described.bufferDataSize;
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

auto settled(Gpu_commit::Report& report) -> bool {
    std::unique_lock held{report.lock};
    return report.landed.wait_for(held, completion_timeout, [&report] { return report.outcome.has_value(); });
}

}

// --- [SERVICES] ------------------------------------------------------------------------

auto Gpu_commit::wait() const -> std::expected<Gpu_interval, Compute_error> {
    return settled(*report_) ? *report_->outcome
                             : std::expected<Gpu_interval, Compute_error>{failure(Compute_failure::command, std::format("Metal 4 commit reported no feedback within {}", completion_timeout))};
}

auto Compute_harness::open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error> {
    @autoreleasepool {
        return select_device()
            .and_then([](id<MTLDevice> _Nonnull device) {
                return supporting(device, "MTLGPUFamilyMetal4 command queues", [device supportsFamily:MTLGPUFamilyMetal4]).transform([device] { return device; });
            })
            .and_then([&library_path](id<MTLDevice> _Nonnull device) -> std::expected<Compute_harness, Compute_error> {
                MTL4ArgumentTableDescriptor* const bindings = [MTL4ArgumentTableDescriptor new];
                bindings.maxBufferBindCount = bind_slots;
                bindings.maxTextureBindCount = bind_slots;
                bindings.initializeBindings = YES;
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
                const auto table = compiler.and_then([&](id<MTL4Compiler>) {
                    NSError* error = nil;
                    const auto made = [device newArgumentTableWithDescriptor:bindings error:&error];
                    return present(made, Compute_failure::binding, "Cannot create MTL4ArgumentTable", error);
                });
                const auto residency = table.and_then([&](id<MTL4ArgumentTable>) {
                    NSError* error = nil;
                    const auto made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
                    return present(made, Compute_failure::buffer, "Cannot create MTLResidencySet", error);
                });
                const auto ready = residency.and_then([&](id<MTLResidencySet>) {
                    return require(
                        !std::ranges::contains(allocators, nil) && !std::ranges::contains(commands, nil), Compute_failure::command, "Cannot create Metal 4 command allocators and command buffers");
                });
                return ready.transform([&] {
                    [*queue addResidencySet:*residency];
                    return Compute_harness{std::make_shared<State>(State{
                        .device = device,
                        .queue = *queue,
                        .library = *library,
                        .compiler = *compiler,
                        .table = *table,
                        .residency = *residency,
                        .allocators = allocators,
                        .commands = commands,
                    })};
                });
            });
    }
}

auto Compute_harness::device() const noexcept -> id<MTLDevice> _Nonnull { return state_->device; }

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
               ? std::optional{Footprint{.row_bytes = stride, .required_bytes = total, .block_bytes = block.bytes, .component = component, .channels = channels}}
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
            .transform([&](id<MTLTexture> _Nonnull texture) {
                std::ranges::for_each(layout,
                    [&](const Footprint& image) { [texture replaceRegion:MTLRegionMake2D(0, 0, extent.width, extent.height) mipmapLevel:0 withBytes:initial.data() bytesPerRow:image.row_bytes]; });
                return texture;
            });
    }
}

auto Compute_harness::compile(std::span<const std::variant<Dispatch, Fill, Copy>> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy>>, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const auto pipeline = [&held](std::string_view entry) -> std::expected<id<MTLComputePipelineState>, Compute_error> {
            const auto cached = held.pipelines.find(entry);
            NSString* const name = [[NSString alloc] initWithBytes:entry.data() length:entry.size() encoding:NSUTF8StringEncoding];
            return cached != held.pipelines.end() ? std::expected<id<MTLComputePipelineState>, Compute_error>{cached->second}
                                                  : present(name == nil ? nil : [held.library newFunctionWithName:name], Compute_failure::function, std::format("No Metal function named {}", entry))
                                                        .and_then([&](id<MTLFunction> _Nonnull) {
                                                            MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
                                                            function.name = name;
                                                            function.library = held.library;
                                                            MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
                                                            descriptor.computeFunctionDescriptor = function;
                                                            MTL4PipelineOptions* const options = [MTL4PipelineOptions new];
                                                            options.shaderReflection = MTL4ShaderReflectionBindingInfo;
                                                            descriptor.options = options;
                                                            NSError* error = nil;
                                                            const auto made = [held.compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                                                            return present(made, Compute_failure::pipeline, std::format("Cannot create pipeline for {}", entry), error);
                                                        })
                                                        .transform([&](id<MTLComputePipelineState> _Nonnull made) {
                                                            held.pipelines.emplace(entry, made);
                                                            return made;
                                                        });
        };
        const Overloaded resolve{
            [&](const Dispatch& dispatch) -> std::expected<std::variant<Kernel, Fill, Copy>, Compute_error> {
                return require(nonempty(dispatch.grid), Compute_failure::grid, "Dispatch grid must be nonempty")
                    .and_then([&] { return require(valid_bindings(held.device, dispatch), Compute_failure::binding, "Expected valid buffers and textures in unique slots on the dispatch device"); })
                    .and_then([&] { return pipeline(dispatch.entry); })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull made) {
                        return required_bindings(made, dispatch).and_then([&] { return resolve_group(dispatch.grid, held.device, made, dispatch.threadgroup); }).transform([&](MTLSize group) {
                            return Kernel{.pipeline = made, .grid = dispatch.grid, .group = group, .buffers = dispatch.buffers, .textures = dispatch.textures};
                        });
                    });
            },
            [](const auto& transfer) -> std::expected<std::variant<Kernel, Fill, Copy>, Compute_error> { return transfer; },
        };
        return collected(steps | std::views::transform([&resolve](const auto& step) { return step.visit(resolve); })).transform([&](auto commands) {
            const auto add = [&held](id<MTLAllocation> allocation) { [held.residency containsAllocation:allocation] ? void() : [held.residency addAllocation:allocation]; };
            const Overloaded allocations{
                [&](const Kernel& kernel) {
                    std::ranges::for_each(kernel.buffers, [&](const Buffer_binding& binding) { add(binding.buffer); });
                    std::ranges::for_each(kernel.textures, [&](const Texture_binding& binding) { add(binding.texture); });
                },
                [&](const Fill& fill) { add(fill.buffer); },
                [&](const Copy& copy) {
                    add(copy.source);
                    add(copy.destination);
                },
            };
            const auto before = held.residency.allocationCount;
            std::ranges::for_each(commands, [&allocations](const auto& command) { command.visit(allocations); });
            if (held.residency.allocationCount != before) {
                [held.residency commit];
                [held.residency requestResidency];
            }
            return commands;
        });
    }
}

auto Compute_harness::commit(std::span<const std::variant<Kernel, Fill, Copy>> commands) const -> std::expected<Gpu_commit, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const std::size_t slot = held.submitted % ring_depth;
        const auto& previous = held.reports[slot];
        return require(!commands.empty() && (previous == nullptr || settled(*previous)),
            Compute_failure::command,
            commands.empty() ? "Expected a nonempty command buffer" : "Metal 4 command allocator stayed in flight past the completion timeout")
            .and_then([&] {
                const id<MTL4CommandAllocator> allocator = held.allocators[slot];
                const id<MTL4CommandBuffer> buffer = held.commands[slot];
                [allocator reset];
                [buffer beginCommandBufferWithAllocator:allocator];
                const auto encoded =
                    present([buffer computeCommandEncoder], Compute_failure::command, "Cannot create a Metal 4 compute encoder").transform([&](id<MTL4ComputeCommandEncoder> _Nonnull pass) {
                        const Overloaded encode{
                            [&](const Kernel& kernel) {
                                [pass setComputePipelineState:kernel.pipeline];
                                std::ranges::for_each(
                                    kernel.buffers, [&held](const Buffer_binding& binding) { [held.table setAddress:binding.buffer.gpuAddress + binding.offset atIndex:binding.index]; });
                                std::ranges::for_each(kernel.textures, [&held](const Texture_binding& binding) { [held.table setTexture:binding.texture.gpuResourceID atIndex:binding.index]; });
                                [pass dispatchThreads:kernel.grid threadsPerThreadgroup:kernel.group];
                            },
                            [&](const Fill& fill) { [pass fillBuffer:fill.buffer range:NSMakeRange(0, fill.buffer.length) value:fill.value]; },
                            [&](const Copy& copy) {
                                [pass copyFromBuffer:copy.source sourceOffset:0 toBuffer:copy.destination destinationOffset:0 size:std::min(copy.source.length, copy.destination.length)];
                            },
                        };
                        [pass barrierAfterQueueStages:ordered_stages beforeStages:ordered_stages visibilityOptions:MTL4VisibilityOptionDevice];
                        [pass setArgumentTable:held.table];
                        std::ranges::for_each(commands | std::views::take(1), [&encode](const auto& command) { command.visit(encode); });
                        std::ranges::for_each(commands | std::views::drop(1), [&](const auto& command) {
                            [pass barrierAfterEncoderStages:ordered_stages beforeEncoderStages:ordered_stages visibilityOptions:MTL4VisibilityOptionDevice];
                            command.visit(encode);
                        });
                        [pass endEncoding];
                    });
                [buffer endCommandBuffer];
                return encoded.transform([&] {
                    const auto report = std::make_shared<Gpu_commit::Report>();
                    const auto retained = state_;
                    MTL4CommitOptions* const options = [MTL4CommitOptions new];
                    [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
                        const Gpu_interval interval{.start = feedback.GPUStartTime, .end = feedback.GPUEndTime};
                        auto outcome =
                            feedback.error == nil && interval.start > 0.0 && interval.end > interval.start && std::isfinite(interval.end)
                                ? std::expected<Gpu_interval, Compute_error>{interval}
                                : std::expected<Gpu_interval, Compute_error>{
                                      failure(Compute_failure::command, std::format("{} reported a failed Metal 4 commit or missing GPU interval", retained->device.name.UTF8String), feedback.error)};
                        {
                            const std::scoped_lock guard{report->lock};
                            report->outcome = std::move(outcome);
                        }
                        report->landed.notify_all();
                    }];
                    const std::array<id<MTL4CommandBuffer>, 1> submitted{buffer};
                    [held.queue commit:submitted.data() count:submitted.size() options:options];
                    held.reports[slot] = report;
                    held.submitted += 1U;
                    return Gpu_commit{report};
                });
            });
    }
}

auto Compute_harness::run(std::span<const std::variant<Dispatch, Fill, Copy>> steps) const -> std::expected<Gpu_interval, Compute_error> {
    return compile(steps).and_then([this](const auto& commands) { return commit(commands); }).and_then([](const Gpu_commit& made) { return made.wait(); });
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

}
