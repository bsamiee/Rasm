#include "compute.hxx"

#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>

#include <chrono>
#include <cstdint>
#include <format>
#include <future>
#include <initializer_list>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <utility>
#include <variant>

#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/pixel_format.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/kernel.h"

namespace test::metal {

namespace {

using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

// --- [VALUES] --------------------------------------------------------------------------

constexpr NSUInteger buffer_slots = 31U;
constexpr NSUInteger texture_slots = 128U;
constexpr std::chrono::seconds patience{10};

// --- [TYPES] ---------------------------------------------------------------------------

struct Kernel {
    id<MTLComputePipelineState> _Nonnull pipeline;
    MTLSize group;
    const Dispatch* _Nonnull dispatch;
    std::optional<Buffer_binding> origin;

    auto buffers() const { return std::views::concat(dispatch->buffers, origin); }
};

struct Compiled_render {
    const Render_pass* _Nonnull pass;
    std::vector<id<MTLRenderPipelineState>> pipelines;
};

struct Command : std::variant<Kernel, Compiled_render> {
    using variant::variant;
};

struct Residency {
    id<MTLResidencySet> _Nonnull set;
    NSArray<id>* _Nonnull retained;
};

struct Compute_program {
    std::string entry;
    std::vector<Function_constant> constants;
    std::optional<Stitched_graph> stitched;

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
    std::vector<Function_constant> constants;
    std::vector<Attachment> targets;

    auto operator<=>(const Render_program&) const = default;
};

}

struct Compute_harness::State {
    id<MTL4CommandQueue> _Nonnull queue;
    id<MTLLibrary> _Nonnull library;
    id<MTL4Compiler> _Nonnull compiler;
    id<MTLBuffer> _Nonnull origin;
    std::map<Compute_program, id<MTLComputePipelineState> _Nonnull> pipelines{};
    std::map<Render_program, id<MTLRenderPipelineState> _Nonnull> render_pipelines{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ns_string(std::string_view text) -> NSString* _Nonnull {
    NSString* const created = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
    return created == nil ? @"" : created;
}

auto report(std::string_view text) -> void { [NSFileHandle.fileHandleWithStandardError writeData:[NSData dataWithBytes:text.data() length:text.size()]]; }

auto failure(Compute_failure kind, std::string_view detail, NSError* _Nullable error) -> std::unexpected<Compute_error> {
    const char* const message = error.localizedDescription.UTF8String;
    return std::unexpected{Compute_error{.kind = kind, .detail = message == nullptr ? std::string{detail} : std::format("{}: {} ({}): {}", detail, error.domain.UTF8String, error.code, message)}};
}

auto require(bool holds, Compute_failure kind, std::string_view detail, NSError* _Nullable error) -> std::expected<void, Compute_error> {
    return holds ? std::expected<void, Compute_error>{} : failure(kind, detail, error);
}

auto commit(
    id<MTL4CommandQueue> _Nonnull queue, const id<MTL4CommandBuffer> _Nonnull commands, id<MTL4CommandAllocator> _Nonnull allocator, NSArray<id>* _Nonnull retained, std::chrono::milliseconds timeout)
    -> std::expected<void, Compute_error> {
    const auto answer = std::make_shared<std::promise<std::expected<void, Compute_error>>>();
    auto told = answer->get_future();
    MTL4CommitOptions* const options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
        static_cast<void>(queue);
        static_cast<void>(retained);
        static_cast<void>(allocator);
        static_cast<void>(commands);
        answer->set_value(contain(
            [&] {
                NSError* const error = feedback.error;
                return require(error == nil, Compute_failure::command, "Metal 4 commit failed", error);
            },
            "Cannot read Metal commit feedback"));
    }];
    [queue commit:&commands count:1U options:options];
    return told.wait_for(timeout) == std::future_status::ready ? told.get() : failure(Compute_failure::command, std::format("Metal 4 returned no commit feedback within {}", timeout));
}

namespace {

auto recording(std::invocable auto work, std::invocable auto finish) -> std::invoke_result_t<decltype(work)> {
    @try {
        return std::invoke(std::move(work));
    } @finally {
        std::invoke(std::move(finish));
    }
}

auto threads(MTLSize size) -> NSUInteger { return size.width * size.height * size.depth; }

auto nonempty(MTLSize size) -> bool { return threads(size) != 0U; }

// --- [SUBMISSION]

auto resident_for(id<MTLDevice> _Nonnull device, std::span<const Command> commands, std::initializer_list<id<MTLAllocation>> allocations = {}) -> std::expected<Residency, Compute_error> {
    NSError* error = nil;
    const auto made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    return present(made, Compute_failure::buffer, "Cannot create MTLResidencySet", error).transform([&](id<MTLResidencySet> _Nonnull set) {
        NSMutableArray<id>* const retained = [NSMutableArray arrayWithObject:set];
        const auto hold = [set](id<MTLAllocation> allocation) { [allocation != nil ? set : nil addAllocation:allocation]; };
        const auto bind = [&](const auto& buffers, std::span<const Texture_binding> textures) {
            std::ranges::for_each(buffers, hold, &Buffer_binding::buffer);
            std::ranges::for_each(textures, hold, &Texture_binding::texture);
        };
        const Overloaded include{
            [&](const Kernel& kernel) {
                bind(kernel.buffers(), kernel.dispatch->textures);
                std::ranges::for_each(kernel.dispatch->indirect_resources, hold);
                hold(kernel.pipeline);
            },
            [&](const Compiled_render& render) {
                std::ranges::for_each(render.pass->colors, hold, &Render_attachment::texture);
                std::ranges::for_each(render.pass->depth, hold, &Depth_attachment::texture);
                std::ranges::for_each(render.pipelines, hold);
                std::ranges::for_each(render.pass->draws, [&](const Render_draw& draw) {
                    bind(draw.vertex_buffers, draw.vertex_textures);
                    bind(draw.fragment_buffers, draw.fragment_textures);
                    std::ranges::for_each(draw.indirect_resources, hold);
                    std::ranges::for_each(graphics::scheduling::filled(draw.depth_stencil_state), [retained](id<MTLDepthStencilState> state) { [retained addObject:state]; });
                });
            }
        };
        std::ranges::for_each(allocations, hold);
        std::ranges::for_each(commands, [&](const Command& command) { command.visit(include); });
        [set commit];
        [retained addObject:set.allAllocations];
        return Residency{.set = set, .retained = retained};
    });
}

template <std::invocable<id<MTL4CommandBuffer>> Encode>
auto landed(id<MTL4CommandQueue> _Nonnull queue, const Residency& resident, Encode encode) -> std::expected<void, Compute_error> {
    const id<MTL4CommandAllocator> allocator = [queue.device newCommandAllocator];
    const id<MTL4CommandBuffer> commands = [queue.device newCommandBuffer];
    const auto encoded = [&] {
        [commands beginCommandBufferWithAllocator:allocator];
        return recording(
            [&] {
                [commands useResidencySet:resident.set];
                return std::invoke(std::move(encode), commands);
            },
            [commands] { [commands endCommandBuffer]; });
    };
    const auto committed = [&] { return commit(queue, commands, allocator, resident.retained, patience); };
    return require(allocator != nil && commands != nil, Compute_failure::command, "Cannot create a Metal 4 command buffer").and_then(encoded).and_then(committed);
}

}

// --- [LIFECYCLE]

auto default_device() -> std::expected<id<MTLDevice>, Compute_error> { return present(MTLCreateSystemDefaultDevice(), Compute_failure::device, "No default Metal device"); }

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error> {
    return require(holds, Compute_failure::feature, std::format("{} lacks {}", device.name.UTF8String, capability));
}

namespace {

auto alike(id<MTLLibrary> _Nonnull library, const std::filesystem::path& path) -> std::expected<id<MTLLibrary>, Compute_error> {
    const auto layout = companion_layout();
    return require(!layout.empty() && [library.functionNames containsObject:ns_string(std::format("layout_{}", layout))],
        Compute_failure::library,
        std::format("{} was built from other sources than this program, which states layout '{}'", path.string(), layout))
        .transform([library] { return library; });
}

auto load_library(id<MTLDevice> _Nonnull device, const std::filesystem::path& path) -> std::expected<id<MTLLibrary>, Compute_error> {
    NSError* error = nil;
    const auto made = path.empty() ? [device newLibraryWithSource:@"" options:nil error:&error]
                                   : [device newLibraryWithURL:[NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:NO relativeToURL:nil] error:&error];
    return present(made, Compute_failure::library, path.string(), error).and_then([&path](id<MTLLibrary> library) {
        return path.empty() ? std::expected<id<MTLLibrary>, Compute_error>{library} : alike(library, path);
    });
}

}

auto companion_library() -> std::filesystem::path { return std::filesystem::path{NSBundle.mainBundle.executablePath.fileSystemRepresentation} += ".metallib"; }

auto companion_layout() -> std::string {
    constexpr std::size_t digits = 16U;
    unsigned long size = 0U;
    const auto* const stated = getsectiondata(&_mh_execute_header, "__TEXT", "__layout", &size);
    return std::views::counted(stated, static_cast<std::ptrdiff_t>(std::min<std::size_t>(size, digits)))
           | std::views::transform([](std::uint8_t byte) static { return static_cast<char>(byte); })
           | std::ranges::to<std::string>();
}

auto Compute_harness::open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error> {
    @autoreleasepool {
        return default_device()
            .and_then([](id<MTLDevice> _Nonnull device) {
                return supporting(device, "MTLGPUFamilyMetal4 command queues", [device supportsFamily:MTLGPUFamilyMetal4]).transform([device] { return device; });
            })
            .and_then([&](id<MTLDevice> _Nonnull device) {
                constexpr std::array<std::uint32_t, 3> corner{};
                const auto queue = present([device newMTL4CommandQueue], Compute_failure::queue, "Cannot create MTL4CommandQueue");
                const auto library = queue.and_then([&](id<MTL4CommandQueue>) { return load_library(device, library_path); });
                const auto compiler = library.and_then([&](id<MTLLibrary>) {
                    NSError* error = nil;
                    const auto made = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
                    return present(made, Compute_failure::pipeline, "Cannot create MTL4Compiler", error);
                });
                const auto origin = compiler.and_then([&](id<MTL4Compiler>) {
                    return present(
                        [device newBufferWithBytes:corner.data() length:sizeof corner options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot create the origin of whole grids");
                });
                return origin.and_then([&](id<MTLBuffer>) { return resident_for(device, {}); })
                    .and_then([&](const Residency& nothing) { return landed(*queue, nothing, [](id<MTL4CommandBuffer>) static { return std::expected<void, Compute_error>{}; }); })
                    .transform([&] { return Compute_harness{std::make_shared<State>(*queue, *library, *compiler, *origin)}; });
            });
    }
}

auto Compute_harness::queue() const noexcept -> id<MTL4CommandQueue> _Nonnull { return state_->queue; }

auto Compute_harness::device() const noexcept -> id<MTLDevice> _Nonnull { return queue().device; }

// --- [RESOURCES]

auto Compute_harness::buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        const auto owner = device();
        return require(length != 0U && length <= owner.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([owner, length] {
            return present([owner newBufferWithLength:length options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
        });
    }
}

auto Compute_harness::texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial, Texture_layout layout) const
    -> std::expected<id<MTLTexture>, Compute_error> {
    @autoreleasepool {
        const auto slices = layout.slices.value_or(1U);
        const auto planes = layout.volume ? extent.depth : slices;
        const auto block = imaging_pixel_format_layout(format, MTLBlitOptionNone).block;
        const auto source = imaging_pixel_transfer_footprint(block, MTLSizeMake(extent.width, extent.height, planes), 0U, {.packing = imaging_pixel_plane_packing_tight});
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:extent.width height:extent.height mipmapped:NO];
        descriptor.textureType = layout.volume ? MTLTextureType3D : layout.slices ? MTLTextureType2DArray : MTLTextureType2D;
        descriptor.depth = extent.depth;
        descriptor.arrayLength = slices;
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = usage;
        return require(initial.empty() || (source.required_bytes != 0U && source.required_bytes == initial.size()),
            Compute_failure::texture,
            std::format("{} by {} by {} texels take {} bytes, not {}", extent.width, extent.height, planes, source.required_bytes, initial.size()))
            .and_then([&] { return present([device() newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture"); })
            .transform([&](id<MTLTexture> _Nonnull made) {
                std::ranges::for_each(std::views::indices(initial.empty() ? 0U : planes), [&](NSUInteger plane) {
                    [made replaceRegion:MTLRegionMake3D(0U, 0U, layout.volume ? plane : 0U, extent.width, extent.height, 1U)
                            mipmapLevel:0U
                                  slice:layout.volume ? 0U : plane
                              withBytes:initial.subspan(plane * source.image_stride, source.image_bytes).data()
                            bytesPerRow:source.row_stride
                          bytesPerImage:0U];
                });
                return made;
            });
    }
}

// --- [BINDINGS]

namespace {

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
    const auto group = dispatch.threadgroup ? *dispatch.threadgroup : nonempty(required) ? required : automatic();
    const bool stated = !nonempty(required) || (group.width == required.width && group.height == required.height && group.depth == required.depth);
    return require(nonempty(group) && threads(group) <= maximum && stated,
        Compute_failure::grid,
        std::format("{} runs groups of up to {} threads and got {} by {} by {}", dispatch.entry, maximum, group.width, group.height, group.depth))
        .transform([group] { return group; });
}

auto filled(NSArray<id<MTLBinding>>* _Nullable slots, const auto& buffers, std::span<const Texture_binding> textures, std::string_view entry) -> std::expected<void, Compute_error> {
    const auto empty = [slots indexOfObjectPassingTest:^(id<MTLBinding> slot, NSUInteger, BOOL*) {
        const bool lacks_buffer = slot.type == MTLBindingTypeBuffer && !std::ranges::contains(buffers, slot.index, &Buffer_binding::index);
        const bool lacks_texture = slot.type == MTLBindingTypeTexture && !std::ranges::contains(textures, slot.index, &Texture_binding::index);
        return static_cast<BOOL>(slot.used && (lacks_buffer || lacks_texture));
    }];
    const id<MTLBinding> slot = slots != nil && empty != NSNotFound ? slots[empty] : nil;
    return require(slot == nil, Compute_failure::binding, std::format("{} reads slot {}, which nothing fills", entry, slot.index));
}

auto table_of(id<MTLDevice> _Nonnull device, const auto& buffers, std::span<const Texture_binding> textures) -> std::expected<id<MTL4ArgumentTable>, Compute_error> {
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    slots.initializeBindings = YES;
    NSError* error = nil;
    const auto made = [device newArgumentTableWithDescriptor:slots error:&error];
    return present(made, Compute_failure::binding, "Cannot create MTL4ArgumentTable", error).transform([&](id<MTL4ArgumentTable> _Nonnull table) {
        std::ranges::for_each(buffers, [table](const Buffer_binding& binding) { [table setAddress:binding.buffer.gpuAddress + binding.offset atIndex:binding.index]; });
        std::ranges::for_each(textures, [table](const Texture_binding& binding) { [table setTexture:binding.texture.gpuResourceID atIndex:binding.index]; });
        return table;
    });
}

// --- [PIPELINES]

auto specialized(MTL4LibraryFunctionDescriptor* _Nonnull base, std::span<const Function_constant> constants) -> MTL4FunctionDescriptor* _Nonnull {
    MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
    std::ranges::for_each(constants, [values](const Function_constant& constant) { [values setConstantValue:constant.value.bytes.data() type:constant.value.type atIndex:constant.index]; });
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

auto program_of(const Dispatch& dispatch) -> Compute_program {
    return {.entry = dispatch.entry, .constants = dispatch.constants, .stitched = dispatch.stitched.transform([](const Stitched_graph& graph) static {
                return Stitched_graph{.function_name = graph.function_name, .steps = graph.steps, .next_step = graph.steps.size() > 1U ? graph.next_step : std::string{}};
            })};
}

auto program_of(const Render_draw& draw, std::span<const Render_attachment> colors) -> Render_program {
    auto targets = std::views::indices(colors.size()) | std::views::transform([&](std::size_t index) {
        return Render_program::Attachment{.format = colors[index].texture.pixelFormat, .color = index < draw.targets.size() ? draw.targets[index] : Color_target{}};
    });
    return {.vertex = draw.vertex_entry, .fragment = draw.fragment_entry, .constants = draw.constants, .targets = targets | std::ranges::to<std::vector>()};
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
            const auto output = call(step, @[ held.first, position, extent, next ]);
            return std::pair{output, static_cast<id<MTLFunctionStitchingNode>>(next)};
        });
    return [[MTLFunctionStitchingGraph alloc] initWithFunctionName:ns_string(stitched.function_name) nodes:nodes outputNode:advanced.first attributes:@[]];
}

auto stitched_function(id<MTLLibrary> _Nonnull library, const Stitched_graph& stitched) -> std::expected<MTL4StitchedFunctionDescriptor*, Compute_error> {
    return require(!stitched.function_name.empty() && !stitched.steps.empty(), Compute_failure::pipeline, "Stitched graph requires a function name and at least one step")
        .and_then([&] {
            const auto advance = stitched.steps.size() > 1U ? std::optional<const std::string&>{stitched.next_step} : std::nullopt;
            const auto names = std::views::concat(stitched.steps, advance) | std::ranges::to<std::set<std::string_view>>();
            return traverse(names, [library](std::string_view name) { return library_function(library, name); });
        })
        .transform([&](const std::vector<MTL4FunctionDescriptor*>& functions) {
            MTL4StitchedFunctionDescriptor* const descriptor = [MTL4StitchedFunctionDescriptor new];
            descriptor.functionGraph = stitching_graph(stitched);
            descriptor.functionDescriptors = [NSArray arrayWithObjects:functions.data() count:functions.size()];
            return descriptor;
        });
}

auto reflected() -> MTL4PipelineOptions* _Nonnull {
    MTL4PipelineOptions* const options = [MTL4PipelineOptions new];
    options.shaderReflection = MTL4ShaderReflectionBindingInfo;
    return options;
}

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Compute_program& program) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    const auto link = [library](const Stitched_graph& graph) { return stitched_function(library, graph); };
    return library_function(library, program.entry, program.constants).and_then([&](MTL4FunctionDescriptor* _Nonnull entry) {
        return data::outcomes::decode_optional(program.stitched, link).transform([&](const auto& stitched) {
            MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
            descriptor.options = reflected();
            descriptor.computeFunctionDescriptor = entry;
            std::ranges::for_each(stitched, [descriptor](MTL4StitchedFunctionDescriptor* function) {
                MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
                linking.functionDescriptors = @[ function ];
                descriptor.staticLinkingDescriptor = linking;
            });
            return descriptor;
        });
    });
}

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Render_program& program) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error> {
    return library_function(library, program.vertex, program.constants).and_then([&](MTL4FunctionDescriptor* _Nonnull vertex) {
        return library_function(library, program.fragment, program.constants).transform([&](MTL4FunctionDescriptor* _Nonnull fragment) {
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

auto compiled(id<MTL4Compiler> _Nonnull compiler, MTL4ComputePipelineDescriptor* _Nonnull descriptor) -> std::expected<id<MTLComputePipelineState>, Compute_error> {
    NSError* error = nil;
    const auto pipeline = [compiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
    return present(pipeline, Compute_failure::pipeline, "Cannot compile Metal 4 compute pipeline", error);
}

auto compiled(id<MTL4Compiler> _Nonnull compiler, MTL4RenderPipelineDescriptor* _Nonnull descriptor) -> std::expected<id<MTLRenderPipelineState>, Compute_error> {
    NSError* error = nil;
    const auto pipeline = [compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
    return present(pipeline, Compute_failure::pipeline, "Cannot compile Metal 4 render pipeline", error);
}

template <typename Program, typename Pipeline>
auto cached(std::map<Program, Pipeline>& held, Program program, id<MTLLibrary> _Nonnull library, id<MTL4Compiler> _Nonnull compiler) -> std::expected<Pipeline, Compute_error> {
    std::ranges::stable_sort(program.constants, {}, &Function_constant::index);
    return data::outcomes::present(data::outcomes::find(held, program), [&] {
        return make_descriptor(library, program).and_then([compiler](auto descriptor) { return compiled(compiler, descriptor); }).transform([&](Pipeline pipeline) {
            return held.try_emplace(std::move(program), pipeline).first->second;
        });
    });
}

// --- [ENCODING]

template <typename Encoder>
auto encode_pass(Encoder encoder, std::string_view detail, std::invocable<Encoder> auto encode) -> std::expected<void, Compute_error> {
    return present(encoder, Compute_failure::command, detail).and_then([&](Encoder opened) {
        const id<MTL4CommandEncoder> owner = opened;
        return recording([&] { return std::invoke(std::move(encode), opened); }, [owner] { [owner endEncoding]; });
    });
}

auto encode(id<MTL4CommandBuffer> _Nonnull commands, const Kernel& kernel) -> std::expected<void, Compute_error> {
    const auto& dispatch = *kernel.dispatch;
    return table_of(commands.device, kernel.buffers(), dispatch.textures).and_then([&](id<MTL4ArgumentTable> _Nonnull table) {
        return encode_pass([commands computeCommandEncoder], "Cannot create a Metal 4 compute encoder", [&](id<MTL4ComputeCommandEncoder> _Nonnull encoder) {
            [encoder setArgumentTable:table];
            [encoder setComputePipelineState:kernel.pipeline];
            std::ranges::for_each(dispatch.threadgroup_memory, [encoder](const Threadgroup_memory& memory) { [encoder setThreadgroupMemoryLength:memory.bytes() atIndex:memory.index]; });
            dispatch.threadgroups ? [encoder dispatchThreadgroups:*dispatch.threadgroups threadsPerThreadgroup:kernel.group]
                                  : [encoder dispatchThreads:dispatch.grid threadsPerThreadgroup:kernel.group];
            return std::expected<void, Compute_error>{};
        });
    });
}

auto encode(id<MTL4CommandBuffer> _Nonnull commands, const Compiled_render& render) -> std::expected<void, Compute_error> {
    MTL4RenderPassDescriptor* const descriptor = [MTL4RenderPassDescriptor new];
    std::ranges::for_each(std::views::indices(render.pass->colors.size()), [&](std::size_t at) {
        MTLRenderPassColorAttachmentDescriptor* const attachment = descriptor.colorAttachments[at];
        const auto& color = render.pass->colors[at];
        attachment.texture = color.texture;
        attachment.loadAction = color.load;
        attachment.storeAction = color.store;
        attachment.clearColor = color.clear;
    });
    std::ranges::for_each(render.pass->depth, [descriptor](const Depth_attachment& depth) {
        MTLRenderPassDepthAttachmentDescriptor* const attachment = descriptor.depthAttachment;
        attachment.texture = depth.texture;
        attachment.loadAction = depth.load;
        attachment.storeAction = depth.store;
        attachment.clearDepth = depth.clear;
    });
    return encode_pass([commands renderCommandEncoderWithDescriptor:descriptor], "Cannot create a Metal 4 render encoder", [&](id<MTL4RenderCommandEncoder> _Nonnull encoder) {
        return each(std::views::zip(render.pass->draws, render.pipelines), [&](const auto& compiled) {
            const auto& [draw, pipeline] = compiled;
            const auto bound = [&](const auto& buffers, const auto& textures, MTLRenderStages stage) {
                return table_of(commands.device, buffers, textures).transform([&](id<MTL4ArgumentTable> _Nonnull table) { [encoder setArgumentTable:table atStages:stage]; });
            };
            return bound(draw.vertex_buffers, draw.vertex_textures, MTLRenderStageVertex)
                .and_then([&] { return bound(draw.fragment_buffers, draw.fragment_textures, MTLRenderStageFragment); })
                .transform([&] {
                    [encoder setRenderPipelineState:pipeline];
                    [encoder setDepthStencilState:draw.depth_stencil_state];
                    [encoder drawPrimitives:draw.primitive vertexStart:0U vertexCount:draw.vertex_count instanceCount:draw.instance_count];
                });
        });
    });
}

}

// --- [SUBMISSION]

auto Compute_harness::run(std::span<const Step> steps) const -> std::expected<void, Compute_error> {
    @autoreleasepool {
        State& held = *state_;
        const auto named = [](std::string_view label, const Compute_error& error) static { return Compute_error{.kind = error.kind, .detail = std::format("{}. {}", label, error.detail)}; };
        const Overloaded resolve{
            [&](const Dispatch& dispatch) -> std::expected<Command, Compute_error> {
                return require(nonempty(dispatch.threadgroups.value_or(dispatch.grid)), Compute_failure::grid, std::format("{} runs on an empty grid", dispatch.entry))
                    .and_then([&] {
                        return cached(held.pipelines, program_of(dispatch), held.library, held.compiler).transform_error([&](const Compute_error& error) { return named(dispatch.entry, error); });
                    })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull pipeline) {
                        const bool placed = std::ranges::contains(dispatch.buffers, NSUInteger{shading_grid_origin_slot}, &Buffer_binding::index);
                        const auto origin = placed ? std::nullopt : std::optional{Buffer_binding{.index = shading_grid_origin_slot, .buffer = held.origin}};
                        return filled(pipeline.reflection.bindings, std::views::concat(dispatch.buffers, origin), dispatch.textures, dispatch.entry)
                            .and_then([&] { return resolve_group(dispatch, pipeline); })
                            .transform([&](MTLSize group) -> Command { return Kernel{.pipeline = pipeline, .group = group, .dispatch = &dispatch, .origin = origin}; });
                    });
            },
            [&](const Render_pass& render) -> std::expected<Command, Compute_error> {
                return traverse(render.draws, [&](const Render_draw& draw) {
                    return cached(held.render_pipelines, program_of(draw, render.colors), held.library, held.compiler)
                        .transform_error([&](const Compute_error& error) { return named(std::format("{} + {}", draw.vertex_entry, draw.fragment_entry), error); })
                        .and_then([&](id<MTLRenderPipelineState> _Nonnull pipeline) {
                            return filled(pipeline.reflection.vertexBindings, draw.vertex_buffers, draw.vertex_textures, draw.vertex_entry)
                                .and_then([&] { return filled(pipeline.reflection.fragmentBindings, draw.fragment_buffers, draw.fragment_textures, draw.fragment_entry); })
                                .transform([pipeline] { return pipeline; });
                        });
                }).transform([&](auto pipelines) -> Command { return Compiled_render{.pass = &render, .pipelines = std::move(pipelines)}; });
            }
        };
        return require(!steps.empty(), Compute_failure::command, "No step to run")
            .and_then([&] { return traverse(steps, [&resolve](const Step& step) { return step.visit(resolve); }); })
            .and_then([&](const std::vector<Command>& commands) {
                return resident_for(device(), commands).and_then([&](const Residency& resident) {
                    return each(commands, [&](const Command& command) {
                        return landed(held.queue, resident, [&](id<MTL4CommandBuffer> _Nonnull buffer) { return command.visit([buffer](const auto& stated) { return encode(buffer, stated); }); });
                    });
                });
            });
    }
}

// --- [READBACK]

auto Compute_harness::download(id<MTLTexture> _Nonnull source, NSUInteger slice) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        const auto extent = MTLSizeMake(source.width, source.height, source.depth);
        const auto layout = imaging_pixel_format_layout(source.pixelFormat, MTLBlitOptionNone);
        const auto transfer = imaging_pixel_transfer_footprint(layout.block, extent, 0U, {.packing = imaging_pixel_plane_packing_tight});
        const bool readable = source.device == device() && !source.framebufferOnly && source.storageMode != MTLStorageModeMemoryless && source.sampleCount == 1U;
        return require(readable && slice < source.arrayLength && transfer.required_bytes != 0U, Compute_failure::readback, "Expected a readable texture slice on the harness device")
            .and_then([&] { return buffer(transfer.required_bytes); })
            .and_then([&](id<MTLBuffer> _Nonnull into) {
                const auto copy = [&](id<MTL4CommandBuffer> _Nonnull commands) {
                    return encode_pass([commands computeCommandEncoder], "Cannot create a Metal 4 blit encoder", [&](id<MTL4ComputeCommandEncoder> _Nonnull encoder) {
                        [encoder barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                        [encoder copyFromTexture:source
                                         sourceSlice:slice
                                         sourceLevel:0U
                                        sourceOrigin:MTLOriginMake(0U, 0U, 0U)
                                          sourceSize:extent
                                            toBuffer:into
                                   destinationOffset:0U
                              destinationBytesPerRow:transfer.row_stride
                            destinationBytesPerImage:transfer.image_stride];
                        return std::expected<void, Compute_error>{};
                    });
                };
                return resident_for(device(), {}, {source, into}).and_then([&](const Residency& resident) { return landed(queue(), resident, copy); }).transform([into] { return into; });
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
        const auto layout = imaging_pixel_format_layout(texture.pixelFormat, MTLBlitOptionNone);
        const auto transfer = imaging_pixel_transfer_footprint(layout.block, region.size, 0U, {.packing = imaging_pixel_plane_packing_tight});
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

}
