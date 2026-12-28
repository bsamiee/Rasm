#include "compute.hpp"

#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>

#include <chrono>
#include <cstdint>
#include <format>
#include <future>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <utility>
#include <variant>

#include "data/outcomes/lookup.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/imaging/pixel_format.h"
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
    Dispatch dispatch;
};

struct Compiled_draw {
    id<MTLRenderPipelineState> _Nonnull pipeline;
    Render_draw draw;
};

struct Compiled_render {
    std::vector<Render_attachment> colors;
    std::vector<Compiled_draw> draws;
    std::optional<Depth_attachment> depth;
};

struct Command : std::variant<Kernel, Compiled_render> {
    using variant::variant;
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
    id<MTLDevice> _Nonnull device;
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

auto allocations_of(const Command& command) -> std::vector<id<MTLAllocation>> {
    std::vector<id<MTLAllocation>> held;
    const auto bind = [&held](std::span<const Buffer_binding> buffers, std::span<const Texture_binding> textures, std::span<const id<MTLAllocation>> reached, id<MTLAllocation> pipeline) {
        held.append_range(buffers | std::views::transform(&Buffer_binding::buffer));
        held.append_range(textures | std::views::transform(&Texture_binding::texture));
        held.append_range(reached);
        held.push_back(pipeline);
    };
    command.visit(Overloaded{
        [&](const Kernel& kernel) { bind(kernel.dispatch.buffers, kernel.dispatch.textures, kernel.dispatch.indirect_resources, kernel.pipeline); },
        [&](const Compiled_render& render) {
            held.append_range(render.colors | std::views::transform(&Render_attachment::texture));
            held.append_range(render.depth | std::views::transform(&Depth_attachment::texture));
            std::ranges::for_each(render.draws, [&](const Compiled_draw& compiled) {
                bind(compiled.draw.vertex_buffers, compiled.draw.vertex_textures, compiled.draw.indirect_resources, compiled.pipeline);
                bind(compiled.draw.fragment_buffers, compiled.draw.fragment_textures, {}, compiled.pipeline);
            });
        }
    });
    std::erase_if(held, [](id<MTLAllocation> allocation) static { return allocation == nil; });
    return held;
}

auto resident_for(id<MTLDevice> _Nonnull device, std::span<const Command> commands) -> std::expected<id<MTLResidencySet>, Compute_error> {
    NSError* error = nil;
    const auto made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    return present(made, Compute_failure::buffer, "Cannot create MTLResidencySet", error).transform([&](id<MTLResidencySet> _Nonnull set) {
        std::ranges::for_each(commands | std::views::transform(allocations_of) | std::views::join, [set](id<MTLAllocation> held) { [set addAllocation:held]; });
        [set commit];
        return set;
    });
}

template <std::invocable<id<MTL4CommandBuffer>> Encode>
auto landed(id<MTL4CommandQueue> _Nonnull queue, id<MTLResidencySet> _Nonnull resident, Encode encode) -> std::expected<void, Compute_error> {
    const id<MTL4CommandAllocator> allocator = [queue.device newCommandAllocator];
    const id<MTL4CommandBuffer> commands = [queue.device newCommandBuffer];
    const auto encoded = [&] {
        [commands beginCommandBufferWithAllocator:allocator];
        return recording(
            [&] {
                [commands useResidencySet:resident];
                return std::invoke(std::move(encode), commands);
            },
            [commands] { [commands endCommandBuffer]; });
    };
    const auto committed = [&] -> std::expected<void, Compute_error> {
        const auto answer = std::make_shared<std::promise<std::expected<void, Compute_error>>>();
        auto told = answer->get_future();
        NSArray<id>* const kept = [@[ allocator, commands, resident ] arrayByAddingObjectsFromArray:resident.allAllocations];
        MTL4CommitOptions* const options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> _Nonnull feedback) {
            static_cast<void>(kept);
            answer->set_value(contain([&] { return require(feedback.error == nil, Compute_failure::command, "Metal 4 commit failed", feedback.error); }, "Cannot read Metal commit feedback"));
        }];
        [queue commit:&commands count:1U options:options];
        return told.wait_for(patience) == std::future_status::ready ? told.get()
                                                                    : failure(Compute_failure::command, std::format("The GPU ended no command within {}. One of some program may hold it", patience));
    };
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
                    .and_then([&](id<MTLResidencySet> _Nonnull nothing) { return landed(*queue, nothing, [](id<MTL4CommandBuffer>) static { return std::expected<void, Compute_error>{}; }); })
                    .transform([&] { return Compute_harness{std::make_shared<State>(device, *queue, *library, *compiler, *origin)}; });
            });
    }
}

auto Compute_harness::device() const noexcept -> id<MTLDevice> _Nonnull { return state_->device; }

// --- [RESOURCES]

auto Compute_harness::buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error> {
    @autoreleasepool {
        return require(length != 0U && length <= state_->device.maxBufferLength, Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([this, length] {
            return present([state_->device newBufferWithLength:length options:MTLResourceStorageModeShared], Compute_failure::buffer, "Cannot allocate shared buffer");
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
            .and_then([&] { return present([state_->device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate shared texture"); })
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

auto filled(NSArray<id<MTLBinding>>* _Nullable slots, std::span<const Buffer_binding> buffers, std::span<const Texture_binding> textures, std::string_view entry)
    -> std::expected<void, Compute_error> {
    const auto empty = [slots indexOfObjectPassingTest:^(id<MTLBinding> slot, NSUInteger, BOOL*) {
        const bool lacks_buffer = slot.type == MTLBindingTypeBuffer && !std::ranges::contains(buffers, slot.index, &Buffer_binding::index);
        const bool lacks_texture = slot.type == MTLBindingTypeTexture && !std::ranges::contains(textures, slot.index, &Texture_binding::index);
        return static_cast<BOOL>(slot.used && (lacks_buffer || lacks_texture));
    }];
    const id<MTLBinding> slot = slots != nil && empty != NSNotFound ? slots[empty] : nil;
    return require(slot == nil, Compute_failure::binding, std::format("{} reads slot {}, which nothing fills", entry, slot.index));
}

auto table_of(id<MTLDevice> _Nonnull device, std::span<const Buffer_binding> buffers, std::span<const Texture_binding> textures) -> std::expected<id<MTL4ArgumentTable>, Compute_error> {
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

auto linked_functions(id<MTLLibrary> _Nonnull library, const std::set<std::string, std::less<>>& names) -> std::expected<NSArray<MTL4FunctionDescriptor*>*, Compute_error> {
    return traverse(names, [library](const std::string& name) {
        return library_function(library, name);
    }).transform([](const std::vector<MTL4FunctionDescriptor*>& found) -> NSArray<MTL4FunctionDescriptor*>* { return [NSArray arrayWithObjects:found.data() count:found.size()]; });
}

auto program_of(const Dispatch& dispatch) -> Compute_program {
    Compute_program program{.entry = dispatch.entry, .constants = dispatch.constants, .stitched = dispatch.stitched.transform([](const Stitched_graph& graph) static {
                                return Stitched_graph{.function_name = graph.function_name, .steps = graph.steps, .next_step = graph.steps.size() > 1U ? graph.next_step : std::string{}};
                            })};
    std::ranges::stable_sort(program.constants, {}, &Function_constant::index);
    return program;
}

auto program_of(const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> Render_program {
    auto targets = std::views::indices(color_formats.size()) | std::views::transform([&](std::size_t index) {
        return Render_program::Attachment{.format = color_formats[index], .color = index < draw.targets.size() ? draw.targets[index] : Color_target{}};
    });
    Render_program program{.vertex = draw.vertex_entry, .fragment = draw.fragment_entry, .constants = draw.constants, .targets = targets | std::ranges::to<std::vector>()};
    std::ranges::stable_sort(program.constants, {}, &Function_constant::index);
    return program;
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
    options.shaderReflection = MTL4ShaderReflectionBindingInfo;
    return options;
}

auto make_descriptor(id<MTLLibrary> _Nonnull library, const Compute_program& program) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error> {
    const auto linked = [&] {
        return program.stitched
                   ? stitched_function(library, *program.stitched).transform([](MTL4StitchedFunctionDescriptor* _Nonnull function) -> NSArray<MTL4FunctionDescriptor*>* { return @[ function ]; })
                   : std::expected<NSArray<MTL4FunctionDescriptor*>*, Compute_error> {
            @[]
        };
    };
    return library_function(library, program.entry, program.constants).and_then([&](MTL4FunctionDescriptor* _Nonnull entry) {
        return linked().transform([&](NSArray<MTL4FunctionDescriptor*>* _Nonnull functions) {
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
    const auto& dispatch = kernel.dispatch;
    return table_of(commands.device, dispatch.buffers, dispatch.textures).and_then([&](id<MTL4ArgumentTable> _Nonnull table) {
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
    std::ranges::for_each(std::views::indices(render.colors.size()), [&](std::size_t at) {
        MTLRenderPassColorAttachmentDescriptor* const attachment = descriptor.colorAttachments[at];
        attachment.texture = render.colors[at].texture;
        attachment.loadAction = render.colors[at].load;
        attachment.storeAction = render.colors[at].store;
        attachment.clearColor = render.colors[at].clear;
    });
    std::ranges::for_each(render.depth, [descriptor](const Depth_attachment& depth) {
        MTLRenderPassDepthAttachmentDescriptor* const attachment = descriptor.depthAttachment;
        attachment.texture = depth.texture;
        attachment.loadAction = depth.load;
        attachment.storeAction = depth.store;
        attachment.clearDepth = depth.clear;
    });
    return encode_pass([commands renderCommandEncoderWithDescriptor:descriptor], "Cannot create a Metal 4 render encoder", [&](id<MTL4RenderCommandEncoder> _Nonnull encoder) {
        return each(render.draws, [&](const Compiled_draw& compiled) {
            const auto& draw = compiled.draw;
            const auto bound = [&](const auto& buffers, const auto& textures, MTLRenderStages stage) {
                return table_of(commands.device, buffers, textures).transform([&](id<MTL4ArgumentTable> _Nonnull table) { [encoder setArgumentTable:table atStages:stage]; });
            };
            return bound(draw.vertex_buffers, draw.vertex_textures, MTLRenderStageVertex)
                .and_then([&] { return bound(draw.fragment_buffers, draw.fragment_textures, MTLRenderStageFragment); })
                .transform([&] {
                    [encoder setRenderPipelineState:compiled.pipeline];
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
        const auto named = [](std::string label) static {
            return [name = std::move(label)](Compute_error error) { return Compute_error{.kind = error.kind, .detail = std::format("{}. {}", name, error.detail)}; };
        };
        const Overloaded resolve{
            [&](Dispatch dispatch) -> std::expected<Command, Compute_error> {
                return require(nonempty(dispatch.threadgroups.value_or(dispatch.grid)), Compute_failure::grid, std::format("{} runs on an empty grid", dispatch.entry))
                    .and_then([&] { return cached(held.pipelines, program_of(dispatch), held.library, held.compiler).transform_error(named(dispatch.entry)); })
                    .and_then([&](id<MTLComputePipelineState> _Nonnull pipeline) {
                        const bool placed = std::ranges::contains(dispatch.buffers, NSUInteger{shading_grid_origin_slot}, &Buffer_binding::index);
                        dispatch.buffers.insert(dispatch.buffers.end(), placed ? 0U : 1U, Buffer_binding{.index = shading_grid_origin_slot, .buffer = held.origin});
                        return filled(pipeline.reflection.bindings, dispatch.buffers, dispatch.textures, dispatch.entry)
                            .and_then([&] { return resolve_group(dispatch, pipeline); })
                            .transform([&](MTLSize group) -> Command { return Kernel{.pipeline = pipeline, .group = group, .dispatch = std::move(dispatch)}; });
                    });
            },
            [&](const Render_pass& render) -> std::expected<Command, Compute_error> {
                const auto formats = render.colors | std::views::transform([](const Render_attachment& color) static { return color.texture.pixelFormat; }) | std::ranges::to<std::vector>();
                return traverse(render.draws, [&](const Render_draw& draw) {
                    return cached(held.render_pipelines, program_of(draw, formats), held.library, held.compiler)
                        .transform_error(named(std::format("{} + {}", draw.vertex_entry, draw.fragment_entry)))
                        .and_then([&](id<MTLRenderPipelineState> _Nonnull pipeline) {
                            return filled(pipeline.reflection.vertexBindings, draw.vertex_buffers, draw.vertex_textures, draw.vertex_entry)
                                .and_then([&] { return filled(pipeline.reflection.fragmentBindings, draw.fragment_buffers, draw.fragment_textures, draw.fragment_entry); })
                                .transform([&] { return Compiled_draw{.pipeline = pipeline, .draw = draw}; });
                        });
                }).transform([&](std::vector<Compiled_draw> draws) -> Command { return Compiled_render{.colors = render.colors, .draws = std::move(draws), .depth = render.depth}; });
            }
        };
        return require(!steps.empty(), Compute_failure::command, "No step to run")
            .and_then([&] { return traverse(steps, [&resolve](const Step& step) { return step.visit(resolve); }); })
            .and_then([&](const std::vector<Command>& commands) {
                return resident_for(held.device, commands).and_then([&](id<MTLResidencySet> _Nonnull resident) {
                    return each(commands, [&](const Command& command) {
                        return landed(held.queue, resident, [&](id<MTL4CommandBuffer> _Nonnull buffer) { return command.visit([buffer](const auto& stated) { return encode(buffer, stated); }); });
                    });
                });
            });
    }
}

// --- [READBACK]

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
