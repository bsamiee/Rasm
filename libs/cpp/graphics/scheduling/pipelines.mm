#include "graphics/scheduling/pipelines.hpp"

#include <filesystem>
#include <system_error>

#include "graphics/shading/grid.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [LIFECYCLE] -----------------------------------------------------------------------

auto Pipelines::open(id<MTLDevice> device, NSURL* _Nullable archive) -> Outcome<std::unique_ptr<Pipelines>> {
    MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
    MTL4CompilerTaskOptions* const options = [MTL4CompilerTaskOptions new];
    const auto archived = [&](NSURL* location) {
        MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
        captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        descriptor.pipelineDataSetSerializer = [device newPipelineDataSetSerializerWithDescriptor:captured];
        const id<MTL4Archive> found = [location checkResourceIsReachableAndReturnError:nil] ? [device newArchiveWithURL:location error:nil] : nil;
        options.lookupArchives = found != nil ? @[found] : nil;
    };
    const auto compiling = [&] {
        NSError* error = nil;
        const auto made = [device newCompilerWithDescriptor:descriptor error:&error];
        return required<id<MTL4Compiler>>(made, error, "no Metal 4 compiler").transform([&](id<MTL4Compiler> compiler) { return std::unique_ptr<Pipelines>{new Pipelines{compiler, options, archive}}; });
    };
    const bool supported = [device supportsFamily:MTLGPUFamilyMetal4];
    supported && archive != nil ? archived(archive) : void();
    return supported ? compiling() : failure(Cause::unsupported, std::format("{} runs no Metal 4 commands", text(device.name)));
}

auto Pipelines::save() -> Outcome<> {
    const std::scoped_lock held{lock_};
    const auto write = [&](const std::filesystem::path& kept) -> Outcome<> {
        NSString* const unique = NSProcessInfo.processInfo.globallyUniqueString;
        const auto staged = kept.parent_path() / std::format("{}-{}", text(unique), kept.filename().string());
        NSString* const path = @(staged.c_str());
        NSError* error = nil;
        const bool written = [compiler_.pipelineDataSetSerializer serializeAsArchiveAndFlushToURL:[NSURL fileURLWithPath:path] error:&error];
        std::error_code refused{};
        written ? std::filesystem::rename(staged, kept, refused) : void();
        const bool stored = written && !refused;
        saved_ = stored ? held_.size() : saved_;
        return stored ? Outcome<>{} : failure(error, refused ? std::format("compiled pipelines were not stored: {}", refused.message()) : std::string{"compiled pipelines were not stored"});
    };
    return archive_ != nil && held_.size() > saved_ ? write(archive_.fileSystemRepresentation) : Outcome<>{};
}

// --- [LIBRARIES] -----------------------------------------------------------------------

auto Pipelines::add(id<MTLLibrary> library) -> void {
    const std::scoped_lock held{lock_};
    libraries_.push_back(library);
}

auto Pipelines::add(NSURL* location) -> Outcome<> {
    NSError* error = nil;
    const auto made = [compiler_.device newLibraryWithURL:location error:&error];
    return required<id<MTLLibrary>>(made, error, text(location.path), Cause::missing).transform([this](id<MTLLibrary> library) { add(library); });
}

auto Pipelines::add(std::span<const std::byte> library) -> Outcome<> {
    NSError* error = nil;
    const auto made = [compiler_.device newLibraryWithData:dispatch_data_create(library.data(), library.size(), nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&error];
    return required<id<MTLLibrary>>(made, error, "a shader library held in memory", Cause::missing).transform([this](id<MTLLibrary> found) { add(found); });
}

auto Pipelines::library(const std::string& name) const -> id<MTLLibrary> _Nullable {
    const std::scoped_lock held{lock_};
    NSString* const wanted = @(name.c_str());
    const auto found = std::ranges::find_if(libraries_, [wanted](id<MTLLibrary> library) -> bool { return [library.functionNames containsObject:wanted]; });
    return found != libraries_.end() ? *found : nil;
}

auto Pipelines::function(const std::string& name, const std::vector<Constant>& constants, const std::string& entry) const -> Outcome<MTL4FunctionDescriptor*> {
    return required<id<MTLLibrary>>(library(name), nil, std::format("no shader library holds '{}'", name), Cause::missing).transform([&](id<MTLLibrary> holder) -> MTL4FunctionDescriptor* {
        NSString* const wanted = @(name.c_str());
        MTL4LibraryFunctionDescriptor* const found = [MTL4LibraryFunctionDescriptor new];
        found.name = wanted;
        found.library = holder;
        const auto specialized = [&]() -> MTL4FunctionDescriptor* {
            MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
            std::ranges::for_each(constants, [values](const Constant& constant) { [values setConstantValue:&constant.value type:constant.type atIndex:constant.index]; });
            MTL4SpecializedFunctionDescriptor* const made = [MTL4SpecializedFunctionDescriptor new];
            made.functionDescriptor = found;
            made.specializedName = entry.empty() ? wanted : @(entry.c_str());
            made.constantValues = values;
            return made;
        };
        return constants.empty() && [holder newFunctionWithName:wanted].functionConstantsDictionary.count == 0U ? found : specialized();
    });
}

// --- [PIPELINES] -----------------------------------------------------------------------

auto Pipelines::known(const Kernel& kernel) -> std::optional<Pipeline&> {
    const std::scoped_lock held{lock_};
    const auto found = held_.find(kernel);
    return found != held_.end() ? std::optional<Pipeline&>{found->second} : std::nullopt;
}

auto Pipelines::find(const Kernel& kernel) -> Outcome<Pipeline*> {
    const auto held = known(kernel);
    return held ? Outcome<Pipeline*>{&*held} : compiled(kernel).transform([&](const Pipeline& made) {
        const std::scoped_lock adding{lock_};
        return &held_.try_emplace(kernel, made).first->second;
    });
}

auto Pipelines::compiled(const Kernel& kernel) const -> Outcome<Pipeline> {
    NSMutableArray<MTL4FunctionDescriptor*>* const reachable = [NSMutableArray new];
    return each(kernel.reachable, [&](const std::string& name) { return function(name).transform([&](MTL4FunctionDescriptor* found) { [reachable addObject:found]; }); }).and_then([&] {
        return function(kernel.name, kernel.constants);
    }).and_then([&](MTL4FunctionDescriptor* entry) {
        MTL4PipelineOptions* const reflected = [MTL4PipelineOptions new];
        reflected.shaderReflection = MTL4ShaderReflectionBindingInfo;
        MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
        linking.functionDescriptors = reachable;
        linking.privateFunctionDescriptors = kernel.linked ? @[kernel.linked->function] : nil;
        MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
        descriptor.label = @(kernel.name.c_str());
        descriptor.options = reflected;
        descriptor.computeFunctionDescriptor = entry;
        descriptor.staticLinkingDescriptor = kernel.linked || !kernel.reachable.empty() ? linking : nil;
        NSError* error = nil;
        const auto made = [compiler_ newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:options_ error:&error];
        return required<id<MTLComputePipelineState>>(made, error, std::format("pipeline '{}'", kernel.name));
    }).transform([](id<MTLComputePipelineState> state) static {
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
    });
}

}

#pragma clang assume_nonnull end
