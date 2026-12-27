#include "graphics/scheduling/pipelines.hpp"

#include <os/log.h>
#include <uuid/uuid.h>

#include <algorithm>
#include <cmath>
#include <iterator>
#include <limits>
#include <numeric>
#include <set>
#include <system_error>

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view archive_suffix = ".mtl4archive";
constexpr auto archive_limit = 8UZ;
constexpr auto compilation_timeout_seconds = std::int64_t{120};

// --- [TYPES] ---------------------------------------------------------------------------

struct Pipeline_compilation {
    id<MTLComputePipelineState> _Nullable state{};
    NSError* _Nullable error{};
    bool compiled{};
};

struct Archive_file {
    std::filesystem::path path;
    std::filesystem::file_time_type modified;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto file_url(const std::filesystem::path& path) -> NSURL* { return [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:NO relativeToURL:nil]; }

auto archive_files(const std::filesystem::path& folder) -> std::vector<Archive_file> {
    std::error_code error{};
    const auto archive = [](const std::filesystem::directory_entry& entry) static -> std::optional<Archive_file> {
        std::error_code refused{};
        const auto modified = entry.last_write_time(refused);
        return !refused && entry.path().extension() == archive_suffix && std::filesystem::is_regular_file(entry.symlink_status(refused))
                   ? std::optional{Archive_file{.path = entry.path(), .modified = modified}}
                   : std::nullopt;
    };
    auto files = std::filesystem::directory_iterator{folder, error} | std::views::transform(archive) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(files, std::greater{}, &Archive_file::modified);
    return files;
}

}

// --- [TIMING]

auto Cost::estimate(double work) const -> double {
    return work <= measured ? seconds - rate * (measured - work) : measured > 0.0 ? seconds * (work / measured) : std::numeric_limits<double>::infinity();
}

auto Cost::same_size(double work) const -> bool { return std::abs(work - measured) <= measured * std::numeric_limits<double>::epsilon(); }

auto Cost::observed(double work, double elapsed) const -> Cost {
    const bool repeated = same_size(work);
    const auto duration = repeated && elapsed < seconds ? std::midpoint(elapsed, seconds) : elapsed;
    const auto slope = repeated ? rate * (duration / seconds) : measured > 0.0 ? (duration - seconds) / (work - measured) : 0.0;
    return {.measured = work, .seconds = duration, .rate = std::clamp(slope, 0.0, duration / work)};
}

// --- [BINDING_REFLECTION]

Pipeline::Pipeline(id<MTLComputePipelineState> compiled)
    : state_{compiled} {
    [compiled.reflection.bindings enumerateObjectsUsingBlock:[this](id<MTLBinding> binding, NSUInteger, BOOL*) {
        const bool written = binding.used && binding.access != MTLBindingAccessReadOnly;
        const bool image = binding.type == MTLBindingTypeTexture;
        const bool acceleration = binding.type == MTLBindingTypeInstanceAccelerationStructure || binding.type == MTLBindingTypePrimitiveAccelerationStructure;
        const bool memory = binding.type == MTLBindingTypeBuffer || binding.type == MTLBindingTypeTensor || acceleration;
        const auto count = image ? std::max<std::size_t>(static_cast<id<MTLTextureBinding>>(binding).arrayLength, 1U) : 0U;
        std::ranges::for_each(std::views::indices(count), [&](std::size_t offset) {
            written_textures_.set(binding.index + offset, written);
            textures_.set(binding.index + offset, binding.used);
        });
        written_buffers_ |= std::bitset<buffer_slots>{memory && written ? 1UZ : 0UZ} << binding.index;
        buffers_ |= std::bitset<buffer_slots>{memory && binding.used ? 1UZ : 0UZ} << binding.index;
        needs_scratch_ = needs_scratch_ || (binding.used && binding.type == MTLBindingTypeThreadgroupMemory);
    }];
}

// --- [LIFECYCLE]

auto Pipelines::open(id<MTLDevice> device, std::filesystem::path archives, std::optional<std::uint64_t> layout) -> std::expected<std::unique_ptr<Pipelines>, Failure> {
    const auto opened = [&] {
        device.shouldMaximizeConcurrentCompilation = YES;
        MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
        captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
        descriptor.pipelineDataSetSerializer = archives.empty() ? nil : [device newPipelineDataSetSerializerWithDescriptor:captured];
        const auto files = archives.empty() ? std::vector<Archive_file>{} : archive_files(archives);
        const auto load = [device](const Archive_file& file) { return filled([device newArchiveWithURL:file_url(file.path) error:nil]); };
        auto stored = files | std::views::transform(load) | std::views::join | std::views::take(archive_limit) | std::ranges::to<std::vector>();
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
    const auto publish = [&] -> std::optional<Failure> {
        const auto kept = std::filesystem::path{staged_archive_}.replace_extension();
        std::error_code refused{};
        std::filesystem::rename(staged_archive_, kept, refused);
        const auto trim = [&] {
            staged_archive_.clear();
            const auto previous = [&](const Archive_file& file) {
                uuid_t identifier{};
                return file.path != kept && uuid_parse(file.path.stem().c_str(), std::data(identifier)) == 0;
            };
            std::ranges::for_each(archive_files(folder_) | std::views::filter(previous) | std::views::drop(archive_limit - 1U), [](const Archive_file& file) static {
                std::error_code ignored{};
                std::filesystem::remove(file.path, ignored);
            });
            return std::nullopt;
        };
        return refused ? std::optional{Failure{.cause = Cause::failed, .message = std::format("cannot publish {}: {}", kept.string(), refused.message())}} : trim();
    };
    const auto write = [&] -> std::optional<Failure> {
        auto staged = folder_ / std::format("{}{}.new", text([NSUUID UUID].UUIDString), archive_suffix);
        std::error_code refused{};
        std::filesystem::create_directories(folder_, refused);
        NSError* error = nil;
        const bool written = !refused && [compiler_.pipelineDataSetSerializer serializeAsArchiveAndFlushToURL:file_url(staged) error:&error];
        const auto failed = [&] {
            std::error_code ignored{};
            std::filesystem::remove(staged, ignored);
            const auto reason = refused ? std::format(": {}", refused.message()) : std::string{};
            return std::optional{failure(error, std::format("compiled pipelines were not stored in {}{}", folder_.string(), reason)).error()};
        };
        const auto flushed = [&] {
            staged_archive_ = std::move(staged);
            archive_dirty_ = false;
            return publish();
        };
        return written ? flushed() : failed();
    };
    const auto pending = staged_archive_.empty() ? std::nullopt : publish();
    const auto refusal = !pending && archive_dirty_ && !folder_.empty() ? write() : pending;
    std::ranges::for_each(refusal, [](const Failure& cause) static { os_log_error(OS_LOG_DEFAULT, "%{public}s", cause.message.c_str()); });
}

// --- [LIBRARIES]

auto Pipelines::add(id<MTLLibrary> library) -> std::expected<void, Failure> {
    const std::unique_lock held{lock_};
    const bool matching_layout = !layout_ || [library.functionNames containsObject:[NSString stringWithFormat:@"layout_%016llx", *layout_]];
    libraries_.insert(libraries_.end(), matching_layout ? 1U : 0U, library);
    return matching_layout ? std::expected<void, Failure>{} : failure(Cause::unsupported, "the shader library was built from other layout headers than this program");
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
        const auto specialize = [&] {
            MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
            std::ranges::for_each(constants, [values](const Constant& constant) {
                const bool flag = constant.value != 0U;
                [values setConstantValue:(constant.type == MTLDataTypeBool ? static_cast<const void*>(&flag) : &constant.value) type:constant.type atIndex:constant.index];
            });
            MTL4SpecializedFunctionDescriptor* const specialized = [MTL4SpecializedFunctionDescriptor new];
            specialized.functionDescriptor = found;
            specialized.constantValues = values;
            return specialized;
        };
        return constants.empty() ? found : specialize();
    });
}

// --- [PIPELINES]

auto Pipelines::known(const Kernel& kernel) const -> std::optional<const Pipeline&> {
    const std::unique_lock held{lock_};
    const auto found = cache_.find(kernel);
    return found != cache_.end() ? std::optional<const Pipeline&>{found->second} : std::nullopt;
}

auto Pipelines::find(const Kernel& kernel) -> std::expected<std::reference_wrapper<const Pipeline>, Failure> {
    const auto found = known(kernel);
    return found ? std::expected<std::reference_wrapper<const Pipeline>, Failure>{std::cref(*found)} : prepare(std::span{&kernel, 1UZ}).transform([&] { return std::cref(*known(kernel)); });
}

auto Pipelines::prepare(std::span<const Kernel> kernels) -> std::expected<void, Failure> {
    const auto wanted = kernels | std::views::filter([this](const Kernel& kernel) { return !known(kernel); }) | std::ranges::to<std::set<Kernel>>();
    const dispatch_group_t compiling = dispatch_group_create();
    std::vector<std::shared_ptr<Pipeline_compilation>> tasks{};
    tasks.reserve(wanted.size());
    const auto start = [&](MTL4ComputePipelineDescriptor* descriptor) {
        const auto lookup = [descriptor](id<MTL4Archive> archive) { return filled([archive newComputePipelineStateWithDescriptor:descriptor error:nil]); };
        auto stored = archives_ | std::views::transform(lookup) | std::views::join;
        const auto hit = std::ranges::find_if(stored, [](id<MTLComputePipelineState> state) static { return state.reflection != nil; });
        const id<MTLComputePipelineState> found = hit != stored.end() ? *hit : nil;
        const auto task = tasks.emplace_back(std::make_shared<Pipeline_compilation>(Pipeline_compilation{.compiled = found == nil}));
        const auto finish = ^(id<MTLComputePipelineState> _Nullable made, NSError* _Nullable error) {
            task->state = made;
            task->error = error;
            dispatch_group_leave(compiling);
        };
        dispatch_group_enter(compiling);
        found != nil ? finish(found, nil) : void([compiler_ newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil completionHandler:finish]);
    };
    const auto keep = [&](const auto& pair) {
        const auto& [kernel, task] = pair;
        return required<id<MTLComputePipelineState>>(task->state, task->error, std::format("pipeline '{}'", kernel.name)).and_then([&](id<MTLComputePipelineState> state) {
            return required(state.reflection, nil, std::format("no binding reflection for '{}'", kernel.name), Cause::unsupported).transform([&](MTLComputePipelineReflection*) {
                const std::unique_lock adding{lock_};
                cache_.try_emplace(kernel, state);
                archive_dirty_ = archive_dirty_ || task->compiled;
            });
        });
    };
    const auto started = each(wanted, [&](const Kernel& kernel) { return describe_pipeline(kernel).transform(start); });
    const bool completed = dispatch_group_wait(compiling, dispatch_time(DISPATCH_TIME_NOW, compilation_timeout_seconds * static_cast<std::int64_t>(NSEC_PER_SEC))) == 0;
    return !completed ? failure(Cause::failed, std::format("the shader compiler has not answered after {} s", compilation_timeout_seconds))
                      : each(std::views::zip(wanted, tasks), keep).and_then([&] { return started; });
}

auto Pipelines::describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Failure> {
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
