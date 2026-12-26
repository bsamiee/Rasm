#include "graphics/scheduling/pipelines.hpp"

#include <os/log.h>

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
    id<MTLComputePipelineState> _Nullable state{};
    NSError* _Nullable error{};
    bool compiled{};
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
        made.written_buffers |= std::bitset<buffer_slots>{memory && written ? 1UZ : 0UZ} << binding.index;
        made.reads_origin = made.reads_origin || (memory && binding.used && binding.index == grid_origin_slot);
    }];
    return made;
}

auto compiled(id<MTL4Compiler> compiler, MTL4ComputePipelineDescriptor* descriptor, dispatch_group_t compiling) -> std::shared_ptr<Task> {
    const auto task = std::make_shared<Task>(Task{.compiled = true});
    dispatch_group_enter(compiling);
    [compiler newComputePipelineStateWithDescriptor:descriptor
                                compilerTaskOptions:nil
                                  completionHandler:^(id<MTLComputePipelineState> made, NSError* error) {
                                      task->state = made;
                                      task->error = error;
                                      dispatch_group_leave(compiling);
                                  }];
    return task;
}

}

// --- [LIFECYCLE] -----------------------------------------------------------------------

auto Pipelines::open(id<MTLDevice> device, std::filesystem::path archives, std::optional<std::uint64_t> layout) -> std::expected<std::unique_ptr<Pipelines>, Failure> {
    const auto opened = [&] {
        MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
        captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
        descriptor.pipelineDataSetSerializer = archives.empty() ? nil : [device newPipelineDataSetSerializerWithDescriptor:captured];
        std::error_code refused{};
        const auto files = std::filesystem::directory_iterator{archives, refused} | std::views::transform(&std::filesystem::directory_entry::path) | std::views::filter([](const auto& path) static {
            return path.extension() == archive_suffix;
        }) | std::ranges::to<std::vector<std::filesystem::path>>();
        std::vector<id<MTL4Archive>> stored{};
        std::ranges::for_each(files, [&](const std::filesystem::path& path) {
            const id<MTL4Archive> found = [device newArchiveWithURL:url_of(path) error:nil];
            found != nil ? stored.push_back(found) : void(std::filesystem::remove(path, refused));
        });
        NSError* error = nil;
        const auto made = [device newCompilerWithDescriptor:descriptor error:&error];
        return required<id<MTL4Compiler>>(made, error, "no Metal 4 compiler").transform([&](id<MTL4Compiler> compiler) {
            return std::unique_ptr<Pipelines>{new Pipelines{compiler, std::move(archives), std::move(stored), layout}};
        });
    };
    return [device supportsFamily:MTLGPUFamilyMetal4] ? opened() : failure(Cause::unsupported, std::format("{} runs no Metal 4 commands", text(device.name)));
}

auto Pipelines::save() -> void {
    const std::unique_lock held{lock_};
    const auto write = [&] -> std::expected<void, Failure> {
        const auto kept = folder_ / std::format("{}{}", text([NSUUID UUID].UUIDString), archive_suffix);
        const auto staged = std::filesystem::path{kept} += ".new";
        std::error_code refused{};
        std::filesystem::create_directories(folder_, refused);
        NSError* error = nil;
        const bool written = [compiler_.pipelineDataSetSerializer serializeAsArchiveAndFlushToURL:url_of(staged) error:&error];
        const auto moved = [&] {
            std::filesystem::rename(staged, kept, refused);
            return !refused;
        };
        return written && moved() ? std::expected<void, Failure>{} : failure(error, std::format("compiled pipelines were not stored in {}: {}", folder_.string(), refused.message()));
    };
    const auto stored = std::exchange(unsaved_, false) && !folder_.empty() ? write() : std::expected<void, Failure>{};
    std::ignore = stored.or_else([](const Failure& cause) static -> std::expected<void, Failure> {
        os_log_error(OS_LOG_DEFAULT, "%{public}s", cause.message.c_str());
        return {};
    });
}

// --- [LIBRARIES] -----------------------------------------------------------------------

auto Pipelines::add(id<MTLLibrary> library) -> std::expected<void, Failure> {
    const std::unique_lock held{lock_};
    const bool alike = !layout_ || [library.functionNames containsObject:[NSString stringWithFormat:@"layout_%016llx", *layout_]];
    libraries_.insert(libraries_.end(), alike ? 1U : 0U, library);
    return alike ? std::expected<void, Failure>{} : failure(Cause::unsupported, "the shader library was built from other layout headers than this program");
}

auto Pipelines::add(NSURL* location) -> std::expected<void, Failure> {
    NSError* error = nil;
    const auto made = [compiler_.device newLibraryWithURL:location error:&error];
    return required<id<MTLLibrary>>(made, error, text(location.path), Cause::missing).and_then([this](id<MTLLibrary> library) { return add(library); });
}

auto Pipelines::add(std::span<const std::byte> library) -> std::expected<void, Failure> {
    NSError* error = nil;
    const auto made = [compiler_.device newLibraryWithData:dispatch_data_create(library.data(), library.size(), nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error];
    return required<id<MTLLibrary>>(made, error, "a shader library held in memory", Cause::missing).and_then([this](id<MTLLibrary> found) { return add(found); });
}

auto Pipelines::library(const std::string& name) const -> id<MTLLibrary> _Nullable {
    const std::unique_lock held{lock_};
    NSString* const wanted = @(name.c_str());
    const auto found = std::ranges::find_if(libraries_, [wanted](id<MTLLibrary> library) -> bool { return [library.functionNames containsObject:wanted]; });
    return found != libraries_.end() ? *found : nil;
}

auto Pipelines::function(const std::string& name, std::span<const Constant> constants) const -> std::expected<MTL4FunctionDescriptor*, Failure> {
    return required<id<MTLLibrary>>(library(name), nil, std::format("no shader library holds '{}'", name), Cause::missing).transform([&](id<MTLLibrary> holder) -> MTL4FunctionDescriptor* {
        MTL4LibraryFunctionDescriptor* const found = [MTL4LibraryFunctionDescriptor new];
        found.name = @(name.c_str());
        found.library = holder;
        MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
        std::ranges::for_each(constants, [values](const Constant& constant) { [values setConstantValue:&constant.value type:constant.type atIndex:constant.index]; });
        MTL4SpecializedFunctionDescriptor* const specialized = [MTL4SpecializedFunctionDescriptor new];
        specialized.functionDescriptor = found;
        specialized.constantValues = values;
        return constants.empty() ? found : specialized;
    });
}

// --- [PIPELINES] -----------------------------------------------------------------------

auto Pipelines::known(const Kernel& kernel) -> std::optional<Pipeline&> {
    const std::unique_lock held{lock_};
    const auto found = held_.find(kernel);
    return found != held_.end() ? std::optional<Pipeline&>{found->second} : std::nullopt;
}

auto Pipelines::find(const Kernel& kernel) -> std::expected<std::reference_wrapper<Pipeline>, Failure> {
    const auto found = known(kernel);
    return found ? std::expected<std::reference_wrapper<Pipeline>, Failure>{*found} : prepare(std::span{&kernel, 1UZ}).transform([&] { return std::ref(*known(kernel)); });
}

auto Pipelines::prepare(std::span<const Kernel> kernels) -> std::expected<void, Failure> {
    const auto wanted = kernels | std::views::filter([this](const Kernel& kernel) { return !known(kernel); }) | std::ranges::to<std::set<Kernel>>();
    const dispatch_group_t compiling = dispatch_group_create();
    std::vector<std::shared_ptr<Task>> tasks{};
    const auto start = [&](MTL4ComputePipelineDescriptor* descriptor) {
        const auto stored = [descriptor](id<MTLComputePipelineState> _Nullable found, id<MTL4Archive> archive) {
            return found != nil ? found : [archive newComputePipelineStateWithDescriptor:descriptor error:nil];
        };
        const auto found = std::ranges::fold_left(archives_, id<MTLComputePipelineState>{nil}, stored);
        tasks.push_back(found != nil ? std::make_shared<Task>(Task{.state = found}) : compiled(compiler_, descriptor, compiling));
    };
    const auto keep = [&](const auto& pair) {
        const auto& [kernel, task] = pair;
        return required<id<MTLComputePipelineState>>(task->state, task->error, std::format("pipeline '{}'", kernel.name)).transform([&](id<MTLComputePipelineState> state) {
            const std::unique_lock adding{lock_};
            held_.try_emplace(kernel, reflected(state));
            unsaved_ = unsaved_ || task->compiled;
        });
    };
    const auto started = each(wanted, [&](const Kernel& kernel) { return described(kernel).transform(start); });
    const bool landed = dispatch_group_wait(compiling, dispatch_time(DISPATCH_TIME_NOW, compile_seconds * static_cast<std::int64_t>(NSEC_PER_SEC))) == 0;
    return !landed ? failure(Cause::failed, std::format("the shader compiler has not answered after {} s", compile_seconds))
                   : each(std::views::zip(wanted, tasks), keep).and_then([&] { return started; });
}

auto Pipelines::described(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Failure> {
    NSMutableArray<MTL4FunctionDescriptor*>* const reachable = [NSMutableArray new];
    return each(kernel.reachable, [&](const std::string& name) {
        return function(name).transform([&](MTL4FunctionDescriptor* found) { [reachable addObject:found]; });
    }).and_then([&] {
          return function(kernel.name, kernel.constants);
      }).transform([&](MTL4FunctionDescriptor* entry) {
        MTL4PipelineOptions* const asked = [MTL4PipelineOptions new];
        asked.shaderReflection = MTL4ShaderReflectionBindingInfo;
        MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
        linking.functionDescriptors = reachable;
        MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
        descriptor.label = @(kernel.name.c_str());
        descriptor.options = asked;
        descriptor.computeFunctionDescriptor = entry;
        descriptor.staticLinkingDescriptor = kernel.reachable.empty() ? nil : linking;
        return descriptor;
    });
}

}

#pragma clang assume_nonnull end
