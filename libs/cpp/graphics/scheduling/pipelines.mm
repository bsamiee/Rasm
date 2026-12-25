#include "graphics/scheduling/pipelines.hpp"

#include <set>
#include <system_error>

#include "graphics/shading/grid.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view archive_suffix = ".mtl4archive";
constexpr auto compile_seconds = std::int64_t{120};

// --- [TYPES] ---------------------------------------------------------------------------

struct Task {
    Kernel kernel;
    id<MTLComputePipelineState> _Nullable state{};
    NSError* _Nullable error{};
    bool fresh{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto url_of(const std::filesystem::path& path) -> NSURL* { return [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:NO relativeToURL:nil]; }

auto reflected(id<MTLComputePipelineState> state) -> Pipeline {
    Pipeline made{.state = state};
    [state.reflection.bindings enumerateObjectsUsingBlock:[&](id<MTLBinding> binding, NSUInteger, BOOL*) {
        const bool written = binding.access != MTLBindingAccessReadOnly;
        const bool image = binding.type == MTLBindingTypeTexture;
        const bool memory = binding.type == MTLBindingTypeBuffer || binding.type == MTLBindingTypeTensor;
        const auto count = written && image ? std::max<std::size_t>(static_cast<id<MTLTextureBinding>>(binding).arrayLength, 1U) : 0U;
        std::ranges::for_each(std::views::indices(count), [&](std::size_t offset) { made.written_textures.set(binding.index + offset); });
        written && memory ? void(made.written_buffers.set(binding.index)) : void();
        made.reads_origin = made.reads_origin || (memory && binding.used && binding.index == grid_origin_slot);
    }];
    return made;
}

}

// --- [LIFECYCLE] -----------------------------------------------------------------------

auto Pipelines::open(id<MTLDevice> device, std::filesystem::path archives, std::optional<std::uint64_t> layout) -> Outcome<std::unique_ptr<Pipelines>> {
    MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
    MTL4CompilerTaskOptions* const options = [MTL4CompilerTaskOptions new];
    const auto capture = [&] {
        MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
        captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        descriptor.pipelineDataSetSerializer = [device newPipelineDataSetSerializerWithDescriptor:captured];
        NSMutableArray<id<MTL4Archive>>* const opened = [NSMutableArray new];
        std::error_code refused{};
        std::ranges::for_each(std::filesystem::directory_iterator{archives, refused} | std::views::transform(&std::filesystem::directory_entry::path) | std::views::filter([](const auto& path) static { return path.extension() == archive_suffix; })
                                  | std::ranges::to<std::vector<std::filesystem::path>>(),
            [&](const std::filesystem::path& path) {
                const id<MTL4Archive> found = [device newArchiveWithURL:url_of(path) error:nil];
                found != nil ? [opened addObject:found] : void(std::filesystem::remove(path, refused));
            });
        options.lookupArchives = opened;
    };
    const auto compiling = [&] {
        NSError* error = nil;
        const auto made = [device newCompilerWithDescriptor:descriptor error:&error];
        return required<id<MTL4Compiler>>(made, error, "no Metal 4 compiler").transform([&](id<MTL4Compiler> compiler) { return std::unique_ptr<Pipelines>{new Pipelines{compiler, options, archives, layout}}; });
    };
    const bool supported = [device supportsFamily:MTLGPUFamilyMetal4];
    supported && !archives.empty() ? capture() : void();
    return supported ? compiling() : failure(Cause::unsupported, std::format("{} runs no Metal 4 commands", text(device.name)));
}

auto Pipelines::save() -> Outcome<> {
    const std::unique_lock held{lock_};
    const auto write = [&]() -> Outcome<> {
        unsaved_ = 0U;
        const auto kept = archives_ / std::format("{}{}", unique_, archive_suffix);
        auto staged = kept;
        staged += ".new";
        std::error_code refused{};
        std::filesystem::create_directories(archives_, refused);
        NSError* error = nil;
        const bool written = [compiler_.pipelineDataSetSerializer serializeAsArchiveAndFlushToURL:url_of(staged) error:&error];
        written ? std::filesystem::rename(staged, kept, refused) : void();
        return written && !refused ? Outcome<>{} : failure(error, std::format("compiled pipelines were not stored in {}: {}", archives_.string(), refused.message()));
    };
    return !archives_.empty() && unsaved_ > 0U ? write() : Outcome<>{};
}

// --- [LIBRARIES] -----------------------------------------------------------------------

auto Pipelines::add(id<MTLLibrary> library) -> Outcome<> {
    const std::unique_lock held{lock_};
    const bool alike = !layout_ || [library.functionNames containsObject:named(std::format("layout_{:016x}", *layout_))];
    alike ? libraries_.push_back(library) : void();
    return alike ? Outcome<>{} : failure(Cause::unsupported, "the shader library was built from other layout headers than this program");
}

auto Pipelines::add(NSURL* location) -> Outcome<> {
    NSError* error = nil;
    const auto made = [compiler_.device newLibraryWithURL:location error:&error];
    return required<id<MTLLibrary>>(made, error, text(location.path), Cause::missing).and_then([this](id<MTLLibrary> library) { return add(library); });
}

auto Pipelines::add(std::span<const std::byte> library) -> Outcome<> {
    NSError* error = nil;
    const auto made = [compiler_.device newLibraryWithData:dispatch_data_create(library.data(), library.size(), nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error];
    return required<id<MTLLibrary>>(made, error, "a shader library held in memory", Cause::missing).and_then([this](id<MTLLibrary> found) { return add(found); });
}

auto Pipelines::library(const std::string& name) const -> id<MTLLibrary> _Nullable {
    const std::unique_lock held{lock_};
    NSString* const wanted = named(name);
    const auto found = std::ranges::find_if(libraries_, [wanted](id<MTLLibrary> library) -> bool { return [library.functionNames containsObject:wanted]; });
    return found != libraries_.end() ? *found : nil;
}

auto Pipelines::function(const std::string& name) const -> Outcome<MTL4FunctionDescriptor*> {
    return required<id<MTLLibrary>>(library(name), nil, std::format("no shader library holds '{}'", name), Cause::missing).transform([&](id<MTLLibrary> holder) -> MTL4FunctionDescriptor* {
        MTL4LibraryFunctionDescriptor* const found = [MTL4LibraryFunctionDescriptor new];
        found.name = named(name);
        found.library = holder;
        return found;
    });
}

// --- [PIPELINES] -----------------------------------------------------------------------

auto Pipelines::known(const Kernel& kernel) -> std::optional<Pipeline&> {
    const std::unique_lock held{lock_};
    const auto found = held_.find(kernel);
    return found != held_.end() ? std::optional<Pipeline&>{found->second} : std::nullopt;
}

auto Pipelines::find(const Kernel& kernel) -> Outcome<Pipeline*> {
    const auto found = known(kernel);
    return found ? Outcome<Pipeline*>{&*found} : prepare(std::span{&kernel, 1UZ}).transform([&] { return &*known(kernel); });
}

auto Pipelines::prepare(std::span<const Kernel> kernels) -> Outcome<> {
    const auto wanted = kernels | std::views::filter([this](const Kernel& kernel) { return !known(kernel); }) | std::ranges::to<std::set<Kernel>>();
    const dispatch_group_t compiling = dispatch_group_create();
    std::vector<std::shared_ptr<Task>> tasks{};
    const auto start = [&](const Kernel& kernel) {
        return described(kernel).transform([&](MTL4ComputePipelineDescriptor* descriptor) {
            const auto task = tasks.emplace_back(std::make_shared<Task>(Task{.kernel = kernel, .state = archived(descriptor)}));
            const auto compile = [&] {
                task->fresh = true;
                dispatch_group_enter(compiling);
                [compiler_ newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:options_ completionHandler:^(id<MTLComputePipelineState> made, NSError* error) {
                  task->state = made;
                  task->error = error;
                  dispatch_group_leave(compiling);
                }];
            };
            task->state == nil ? compile() : void();
        });
    };
    const auto keep = [&](const std::shared_ptr<Task>& task) {
        return required<id<MTLComputePipelineState>>(task->state, task->error, std::format("pipeline '{}'", task->kernel.name)).transform([&](id<MTLComputePipelineState> state) {
            const std::unique_lock adding{lock_};
            held_.try_emplace(task->kernel, reflected(state));
            unsaved_ += task->fresh ? 1U : 0U;
        });
    };
    const auto started = each(wanted, start);
    const bool landed = dispatch_group_wait(compiling, dispatch_time(DISPATCH_TIME_NOW, compile_seconds * static_cast<std::int64_t>(NSEC_PER_SEC))) == 0;
    return !landed ? failure(Cause::failed, std::format("the shader compiler has not answered after {} s", compile_seconds)) : each(tasks, keep).and_then([&] { return started; });
}

auto Pipelines::archived(MTL4ComputePipelineDescriptor* descriptor) const -> id<MTLComputePipelineState> _Nullable {
    id<MTLComputePipelineState> found = nil;
    [options_.lookupArchives enumerateObjectsUsingBlock:[&](id<MTL4Archive> archive, NSUInteger, BOOL* stop) {
        found = [archive newComputePipelineStateWithDescriptor:descriptor error:nil];
        *stop = found != nil;
    }];
    return found;
}

auto Pipelines::described(const Kernel& kernel) const -> Outcome<MTL4ComputePipelineDescriptor*> {
    NSMutableArray<MTL4FunctionDescriptor*>* const reachable = [NSMutableArray new];
    return each(kernel.reachable, [&](const std::string& name) { return function(name).transform([&](MTL4FunctionDescriptor* found) { [reachable addObject:found]; }); }).and_then([&] {
        return function(kernel.name);
    }).transform([&](MTL4FunctionDescriptor* entry) {
        MTL4PipelineOptions* const asked = [MTL4PipelineOptions new];
        asked.shaderReflection = MTL4ShaderReflectionBindingInfo;
        MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
        linking.functionDescriptors = reachable;
        MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
        descriptor.label = named(kernel.name);
        descriptor.options = asked;
        descriptor.computeFunctionDescriptor = entry;
        descriptor.staticLinkingDescriptor = kernel.reachable.empty() ? nil : linking;
        return descriptor;
    });
}

}

#pragma clang assume_nonnull end
