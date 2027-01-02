#include "pipelines.hxx"

#include <algorithm>
#include <bit>
#include <chrono>
#include <condition_variable>
#include <format>
#include <functional>
#include <iterator>
#include <map>
#include <ranges>
#include <set>
#include <system_error>
#include <tuple>
#include <utility>
#include <variant>

#import <Foundation/NSString.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach-o/fat.h>
#include <os/log.h>
#include <uuid/uuid.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"

#include "associations.hxx"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view archive_suffix = ".mtl4archive";
constexpr auto archive_limit = 8UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Archive_file {
    std::filesystem::path path;
    std::filesystem::file_time_type modified;

    auto owned() const -> bool {
        uuid_t identifier{};
        return uuid_parse(path.stem().c_str(), std::data(identifier)) == 0;
    }
};

struct Factors {
    MTLBlendFactor source;
    MTLBlendFactor destination;
};

}

struct Pipelines::Compilation {
    const MTL4PipelineDataSetSerializerConfiguration capture;
    std::mutex lock{};
    std::condition_variable finished{};
    std::map<Kernel, Pipeline> ready{};
    std::map<Kernel, std::optional<Failure>> unfinished{};
    MTL4PipelineDataSetSerializerConfiguration dirty{};

    auto settle(const Kernel& kernel, std::expected<Pipeline_state, Failure> made, std::optional<std::chrono::duration<double>> built = {}) -> void;
    auto usable(const Kernel& kernel) const -> std::optional<const Pipeline&>;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto file_url(const std::filesystem::path& path) -> NSURL* { return [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:NO relativeToURL:nil]; }

auto string_of(const std::string& words) -> NSString* { return filled(@(words.c_str())).value_or(@""); }

auto embedded_archive() -> std::filesystem::path {
    Dl_info image{};
    const auto beside = [&] {
        const std::filesystem::path library{image.dli_fname};
        const auto stem = library.stem().string();
        constexpr std::string_view prefix = "lib";
        return library.parent_path() / (stem.substr(stem.starts_with(prefix) ? prefix.size() : 0UZ) + std::string{archive_suffix});
    };
    return dladdr(&archive_limit, &image) != 0 ? beside() : std::filesystem::path{};
}

auto archive_files(const std::filesystem::path& folder, const std::set<std::filesystem::path>& shipped) -> std::vector<Archive_file> {
    std::error_code error{};
    const auto archive = [&](const std::filesystem::directory_entry& entry) -> std::optional<Archive_file> {
        std::error_code refused{};
        const auto supplied = [&](const std::filesystem::path& path) { return path == entry.path() || std::filesystem::equivalent(path, entry.path(), refused); };
        const auto modified = entry.last_write_time(refused);
        return !refused && entry.path().extension() == archive_suffix && std::filesystem::is_regular_file(entry.symlink_status(refused)) && std::ranges::none_of(shipped, supplied)
                   ? std::optional{Archive_file{.path = entry.path(), .modified = modified}}
                   : std::nullopt;
    };
    auto files = std::filesystem::directory_iterator{folder, error} | std::views::transform(archive) | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(files, std::greater{}, &Archive_file::modified);
    return files;
}

auto values_of(std::span<const Constant> constants) -> MTLFunctionConstantValues* {
    MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
    std::ranges::for_each(constants, [values](const Constant& constant) {
        const bool flag = constant.value != 0U;
        [values setConstantValue:(constant.type == scheduling_constant_type_bool ? static_cast<const void*>(&flag) : &constant.value)
                            type:static_cast<MTLDataType>(constant.type)
                         atIndex:constant.index];
    });
    return values;
}

// --- [BLENDING]

auto factors_of(scheduling_blend blend) -> Factors {
    switch (blend) {
    case scheduling_blend_replaced:
        return {.source = MTLBlendFactorOne, .destination = MTLBlendFactorZero};
    case scheduling_blend_over:
        return {.source = MTLBlendFactorOne, .destination = MTLBlendFactorOneMinusSourceAlpha};
    case scheduling_blend_added:
        return {.source = MTLBlendFactorOne, .destination = MTLBlendFactorOne};
    case scheduling_blend_multiplied:
        return {.source = MTLBlendFactorDestinationColor, .destination = MTLBlendFactorZero};
    }
    __builtin_verbose_trap("graphics::scheduling", "a draw blends in a way outside its enumeration");
}

auto state_targets(auto descriptor, const Raster& raster) -> void {
    constexpr data::outcomes::Overloaded blend{
        [](MTLRenderPipelineColorAttachmentDescriptor* color, bool enabled) static { color.blendingEnabled = enabled; },
        [](MTL4RenderPipelineColorAttachmentDescriptor* color, bool enabled) static { color.blendingState = enabled ? MTL4BlendStateEnabled : MTL4BlendStateDisabled; }
    };
    descriptor.rasterSampleCount = raster.samples;
    std::ranges::for_each(std::views::enumerate(raster.targets), [&](const auto& row) {
        const auto& [index, target] = row;
        const auto [source, destination] = factors_of(target.blend);
        auto* const color = descriptor.colorAttachments[static_cast<NSUInteger>(index)];
        color.pixelFormat = target.format;
        color.writeMask = target.written ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        blend(color, target.blend != scheduling_blend_replaced);
        color.sourceRGBBlendFactor = source;
        color.sourceAlphaBlendFactor = source;
        color.destinationRGBBlendFactor = destination;
        color.destinationAlphaBlendFactor = destination;
    });
}

// --- [PRIMITIVES]

auto topology_of(scheduling_primitive primitive) -> MTLPrimitiveTopologyClass {
    switch (primitive) {
    case scheduling_primitive_point:
        return MTLPrimitiveTopologyClassPoint;
    case scheduling_primitive_line:
    case scheduling_primitive_line_strip:
        return MTLPrimitiveTopologyClassLine;
    case scheduling_primitive_triangle:
    case scheduling_primitive_triangle_strip:
        return MTLPrimitiveTopologyClassTriangle;
    case scheduling_primitive_mesh:
        return MTLPrimitiveTopologyClassUnspecified;
    }
    __builtin_verbose_trap("graphics::scheduling", "a draw makes a primitive outside its enumeration");
}

// --- [DEPTH_TESTS]

auto completed(id<MTLRenderPipelineState> compiled, MTLRenderPipelineReflection* _Nullable reflection, const Kernel& kernel) -> std::expected<Pipeline_state, Failure> {
    MTLDepthStencilDescriptor* const tested = [MTLDepthStencilDescriptor new];
    tested.depthCompareFunction = static_cast<MTLCompareFunction>(kernel.raster->comparison);
    tested.depthWriteEnabled = kernel.raster->deepens;
    return required<id<MTLDepthStencilState>>([compiled.device newDepthStencilStateWithDescriptor:tested], nil, "no depth test", Cause::out_of_memory).transform([&](id<MTLDepthStencilState> depth) {
        return Pipeline_state{Raster_state{.pipeline = compiled, .depth = depth, .reflection = kernel.raster->earlier ? reflection : compiled.reflection}};
    });
}

auto reflected(const Pipeline_state& state) -> bool {
    return state.visit<bool>(data::outcomes::Overloaded{
        [](id<MTLComputePipelineState> dispatched) static { return dispatched.reflection != nil; }, [](const Raster_state& drawn) static { return drawn.reflection != nil; }
    });
}

// --- [STAND_INS]

auto steps_of(const Kernel& kernel) -> std::span<const Function> {
    return kernel.chain.transform([](const Chain& chain) static { return std::span{chain.steps}; }).value_or(std::span<const Function>{});
}

auto omissions(std::span<const Constant> constants, std::uint32_t index) -> std::uint32_t {
    auto masks = constants | std::views::filter([index](const Constant& constant) { return constant.index == index; }) | std::views::transform(&Constant::value);
    return std::ranges::fold_left(masks, 0U, std::bit_or{});
}

auto omissions(const Kernel& kernel, std::uint32_t index) -> int {
    const auto steps = steps_of(kernel) | std::views::transform([index](const Function& step) { return std::popcount(omissions(step.constants, index)); });
    return std::ranges::fold_left(steps, std::popcount(omissions(kernel.constants, index)), std::plus{});
}

auto generalizes(const Kernel& kernel) -> bool { return !kernel.general.empty() && kernel.general.size() == kernel.constants.size() && kernel.general != kernel.constants; }

auto draws_as(const Kernel& held, const Kernel& wanted, std::uint32_t index) -> bool {
    const auto covers = [index](std::span<const Constant> more, std::span<const Constant> fewer) {
        const auto others = std::views::filter([index](const Constant& constant) { return constant.index != index; });
        return std::ranges::equal(more | others, fewer | others) && (omissions(more, index) & ~omissions(fewer, index)) == 0U;
    };
    const auto alike = [&](const Function& more, const Function& fewer) { return more.name == fewer.name && covers(more.constants, fewer.constants); };
    const auto graph = [](const Kernel& kernel) static { return kernel.chain.transform([](const Chain& chain) static { return std::tie(chain.name, chain.advance, chain.inputs); }); };
    const bool constants = covers(held.constants, wanted.constants) || (generalizes(wanted) && held.constants == wanted.general);
    return held.name == wanted.name && held.reachable == wanted.reachable && held.direct == wanted.direct && held.library == wanted.library && constants && graph(held) == graph(wanted)
           && held.raster == wanted.raster && std::ranges::equal(steps_of(held), steps_of(wanted), alike);
}

}

// --- [COMPILATION]

auto Pipelines::Compilation::settle(const Kernel& kernel, std::expected<Pipeline_state, Failure> made, std::optional<std::chrono::duration<double>> built) -> void {
    std::ignore = contain([&] {
        return std::move(made).and_then([&](Pipeline_state state) -> std::expected<void, Failure> {
            const auto publish = [&] -> std::expected<void, Failure> {
                const std::unique_lock held{lock};
                ready.try_emplace(kernel, std::move(state), built);
                dirty |= built && !(kernel.raster && kernel.raster->earlier) ? capture : 0U;
                unfinished.erase(kernel);
                return {};
            };
            return reflected(state) ? publish() : failure(Cause::unsupported, std::format("no binding reflection for '{}'", kernel.name));
        });
    }).or_else([&](Failure error) -> std::expected<void, Failure> {
        const std::unique_lock held{lock};
        std::ranges::for_each(data::outcomes::find(unfinished, kernel), [&](std::optional<Failure>& slot) { slot = std::move(error); });
        return {};
    });
    finished.notify_all();
}

auto Pipelines::Compilation::usable(const Kernel& kernel) const -> std::optional<const Pipeline&> {
    const auto stand_in = [&](std::uint32_t index) -> std::optional<const Pipeline&> {
        auto candidates = ready | std::views::filter([&](const auto& entry) { return draws_as(entry.first, kernel, index); });
        const auto closest = std::ranges::max_element(candidates, {}, [index](const auto& entry) { return omissions(entry.first, index); });
        return closest != candidates.end() ? std::optional<const Pipeline&>{closest->second} : std::nullopt;
    };
    return data::outcomes::find(ready, kernel).or_else([&] { return kernel.omitted.and_then(stand_in); });
}

// --- [KERNELS]

auto Kernel::operator<(const Kernel& other) const -> bool {
    const auto order = compare(other);
    return order == 0 ? std::less{}((__bridge const void*)library, (__bridge const void*)other.library) : order < 0;
}

// --- [BINDING_REFLECTION]

namespace {

auto slots_of(NSArray<id<MTLBinding>>* _Nullable bindings) -> Slots {
    Slots slots{};
    [bindings enumerateObjectsUsingBlock:[&slots](id<MTLBinding> binding, NSUInteger, BOOL*) {
        const bool written = binding.used && binding.access != MTLBindingAccessReadOnly;
        const bool image = binding.type == MTLBindingTypeTexture;
        const bool acceleration = binding.type == MTLBindingTypeInstanceAccelerationStructure || binding.type == MTLBindingTypePrimitiveAccelerationStructure;
        const bool memory = binding.type == MTLBindingTypeBuffer || binding.type == MTLBindingTypeTensor || acceleration;
        const auto count = image ? std::max<std::size_t>(static_cast<id<MTLTextureBinding>>(binding).arrayLength, 1U) : 0U;
        std::ranges::for_each(std::views::indices(count), [&](std::size_t offset) {
            slots.written_textures.set(binding.index + offset, written);
            slots.textures.set(binding.index + offset, binding.used);
        });
        slots.written_buffers |= std::bitset<buffer_slots>{memory && written ? 1UZ : 0UZ} << binding.index;
        slots.buffers |= std::bitset<buffer_slots>{memory && binding.used ? 1UZ : 0UZ} << binding.index;
        slots.scratch = slots.scratch || (binding.used && binding.type == MTLBindingTypeThreadgroupMemory);
    }];
    return slots;
}

}

Pipeline::Pipeline(Pipeline_state compiled, std::optional<std::chrono::duration<double>> built)
    : state_{std::move(compiled)},
      built_{built},
      slots_{state_.visit<std::array<Slots, scheduling_stage_object + 1U>>(data::outcomes::Overloaded{
          [](id<MTLComputePipelineState> dispatched) static { return std::array{slots_of(dispatched.reflection.bindings), Slots{}, Slots{}}; },
          [](const Raster_state& drawn) static {
              MTLRenderPipelineReflection* const stages = drawn.reflection;
              return std::array{slots_of(stages.fragmentBindings), slots_of(stages.vertexBindings.count != 0U ? stages.vertexBindings : stages.meshBindings), slots_of(stages.objectBindings)};
          }
      })} {}

// --- [LIFECYCLE]

Pipelines::Pipelines(id<MTLDevice> device, const Opening& opening, MTL4PipelineDataSetSerializerConfiguration capture)
    : device_{device},
      validation_{opening.validation ? MTLShaderValidationEnabled : MTLShaderValidationDefault},
      folder_{opening.archives},
      script_{opening.script},
      layout_{opening.layout},
      compilation_{std::make_shared<Compilation>(capture)} {
    const auto load = [&](const std::filesystem::path& path, bool owned) {
        return filled(scheduling_archive_readable(path.c_str()) ? [device newArchiveWithURL:file_url(path) error:nil] : nil).transform([&](id<MTL4Archive> stored) {
            return Archive{.stored = stored, .owned = owned ? std::optional{path} : std::nullopt};
        });
    };
    const auto file = [](const scheduling_shaders& shaders) static { return std::filesystem::path{shaders.path != nullptr ? shaders.path : ""}; };
    const auto beside = [](std::filesystem::path path) static { return path.empty() ? embedded_archive() : path.replace_extension(archive_suffix); };
    const auto paths = std::views::concat(opening.shaders | std::views::transform(file), opening.library_paths) | std::views::transform(beside);
    const auto embedded = opening.libraries.size() > opening.library_paths.size() ? std::optional{embedded_archive()} : std::nullopt;
    const bool automatic = script_.empty() && !opening.validation;
    std::ranges::for_each(std::views::concat(std::views::single(opening.shipped), paths, embedded), [&](const std::filesystem::path& path) {
        const bool selected = automatic || (script_.empty() && path == opening.shipped);
        archives_.append_range(!path.empty() && shipped_.insert(path).second && selected ? load(path, false) : std::nullopt);
    });
    const auto cached = automatic && !folder_.empty() ? archive_files(folder_, shipped_) : std::vector<Archive_file>{};
    archives_.append_range(cached | std::views::transform([&](const Archive_file& entry) { return load(entry.path, entry.owned()); }) | std::views::join | std::views::take(archive_limit));
}

auto Pipelines::open(id<MTLDevice> device, const Opening& opening) -> std::expected<std::unique_ptr<Pipelines>, Failure> {
    const auto opened = [&] {
        const bool binaries = !opening.archives.empty() && (!opening.validation || !opening.script.empty());
        const auto capture = (binaries ? MTL4PipelineDataSetSerializerConfigurationCaptureBinaries : NSUInteger{0U})
                             | (opening.script.empty() ? NSUInteger{0U} : MTL4PipelineDataSetSerializerConfigurationCaptureDescriptors);
        std::unique_ptr<Pipelines> pipelines{new Pipelines{device, opening, capture}};
        return data::outcomes::require(opening.shaders.empty() && opening.libraries.empty(), [&] { return pipelines->open_compiler(); }).transform([&] { return std::move(pipelines); });
    };
    return [device supportsFamily:MTLGPUFamilyMetal4] ? opened() : failure(Cause::unsupported, std::format("{} runs no Metal 4 commands", text(device.name)));
}

auto Pipelines::open_compiler() -> std::expected<void, Failure> {
    const std::unique_lock held{lock_};
    return data::outcomes::require(compiler_ != nil, [&] {
        MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
        captured.configuration = compilation_->capture;
        MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
        descriptor.pipelineDataSetSerializer = captured.configuration == 0U ? nil : [device_ newPipelineDataSetSerializerWithDescriptor:captured];
        NSError* error = nil;
        compiler_ = [device_ newCompilerWithDescriptor:descriptor error:&error];
        return compiler_ != nil ? std::expected<void, Failure>{} : failure(error, "no Metal 4 compiler");
    });
}

// --- [STORAGE]

namespace {

auto staging(std::filesystem::path archive) -> std::filesystem::path {
    archive.replace_extension(".new");
    return archive;
}

auto discard(const std::filesystem::path& file) noexcept -> void {
    std::error_code ignored{};
    std::filesystem::remove(file, ignored);
}

auto persist(auto operation) noexcept -> void {
    std::ignore = contain(std::move(operation)).or_else([](const Failure& error) static -> std::expected<void, Failure> {
        os_log_error(OS_LOG_DEFAULT, "%{public}s", error.message.c_str());
        return {};
    });
}

}

Pipelines::~Pipelines() noexcept {
    save();
    persist([this] -> std::expected<void, Failure> {
        std::ranges::for_each(pending_archive_, discard, staging);
        return {};
    });
}

auto Pipelines::save() -> void {
    dispatch_sync(recording_, ^{
        persist([this] { return flush(); });
    });
}

auto Pipelines::flush() -> std::expected<void, Failure> {
    const auto read = [&] {
        const std::unique_lock held{lock_};
        return std::exchange(read_archives_, {});
    }();
    std::ranges::for_each(read, [now = std::filesystem::file_time_type::clock::now()](const std::filesystem::path& path) {
        std::error_code ignored{};
        std::filesystem::last_write_time(path, now, ignored);
    });
    const auto store = [&](MTL4PipelineDataSetSerializerConfiguration capture, auto serialize, auto publish) {
        const auto claim = [&] {
            const std::unique_lock compiling{compilation_->lock};
            auto& dirty = compilation_->dirty;
            return (std::exchange(dirty, dirty & ~capture) & capture) != 0U;
        };
        const auto restore = [&](Failure failure) {
            const std::unique_lock compiling{compilation_->lock};
            compilation_->dirty |= capture;
            return failure;
        };
        const auto refresh = [&] { return claim() ? contain(serialize).transform_error(restore).and_then(publish) : std::expected<void, Failure>{}; };
        persist([&] { return publish().and_then(refresh); });
    };
    const auto script = [&] {
        NSError* error = nil;
        NSData* const data = [compiler_.pipelineDataSetSerializer serializeAsPipelinesScriptWithError:&error];
        return required(data, error, "the pipeline script could not be serialized").transform([&](NSData* bytes) { pending_script_ = bytes; });
    };
    const auto archive = [&] {
        std::filesystem::create_directories(folder_);
        auto kept = folder_ / (std::string{text([NSUUID UUID].UUIDString)} + std::string{archive_suffix});
        const auto staged = staging(kept);
        const auto flush = [&] -> std::expected<void, Failure> {
            NSError* error = nil;
            const bool written = [compiler_.pipelineDataSetSerializer serializeAsArchiveAndFlushToURL:file_url(staged) error:&error];
            return written ? std::expected<void, Failure>{} : failure(error, std::format("compiled pipelines were not stored in {}", folder_.string()));
        };
        return contain(flush).transform([&] { pending_archive_ = std::move(kept); }).transform_error([&](Failure failed) {
            discard(staged);
            return failed;
        });
    };
    store(MTL4PipelineDataSetSerializerConfigurationCaptureDescriptors, script, [this] { return publish_script(); });
    store(MTL4PipelineDataSetSerializerConfigurationCaptureBinaries, archive, [this] { return publish_archive(); });
    return {};
}

auto Pipelines::publish_archive() -> std::expected<void, Failure> {
    const auto published = pending_archive_.transform([](std::filesystem::path& path) static {
        std::filesystem::rename(staging(path), path);
        return std::move(path);
    });
    pending_archive_.reset();
    std::ranges::for_each(published, [&](const std::filesystem::path& kept) {
        const auto previous = [&](const Archive_file& file) { return file.path != kept && file.owned(); };
        const auto cached = archive_files(folder_, shipped_);
        std::ranges::for_each(cached | std::views::filter(previous) | std::views::drop(archive_limit - 1U), discard, &Archive_file::path);
    });
    return {};
}

auto Pipelines::publish_script() -> std::expected<void, Failure> {
    NSError* error = nil;
    const bool written = pending_script_ == nil || [pending_script_ writeToURL:file_url(script_) options:NSDataWritingAtomic error:&error];
    pending_script_ = written ? nil : pending_script_;
    return written ? std::expected<void, Failure>{} : failure(error, std::format("the script of the pipelines was not written to {}", script_.string()));
}

// --- [LIBRARIES]

auto library_of(id<MTLDevice> device, const scheduling_shaders& shaders) -> std::expected<id<MTLLibrary>, Failure> {
    NSError* error = nil;
    const auto* const path = shaders.path;
    const auto held = [&] { return dispatch_data_create(static_cast<const void*>(shaders.bytes), shaders.size, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT); };
    const id<MTLLibrary> made = path != nullptr ? [device newLibraryWithURL:file_url(path) error:&error] : [device newLibraryWithData:held() error:&error];
    return required<id<MTLLibrary>>(made, error, path != nullptr ? path : "a shader library held in memory", Cause::missing);
}

auto Pipelines::add(id<MTLLibrary> library) -> std::expected<void, Failure> {
    const std::unique_lock held{lock_};
    const bool matching_layout = !layout_ || [library.functionNames containsObject:[NSString stringWithFormat:@"layout_%016llx", *layout_]];
    libraries_.insert(libraries_.end(), matching_layout ? 1U : 0U, library);
    return matching_layout ? std::expected<void, Failure>{} : failure(Cause::unsupported, "the shader library was built from other layout headers than this program");
}

auto Pipelines::library(const std::string& name) const -> id<MTLLibrary> _Nullable {
    const std::unique_lock held{lock_};
    NSString* const wanted = string_of(name);
    const auto found = std::ranges::find_if(libraries_, [wanted](id<MTLLibrary> library) -> bool { return [library.functionNames containsObject:wanted]; });
    return found != libraries_.end() ? *found : nil;
}

auto Pipelines::holder(const Kernel& kernel, const std::string& name) const -> std::expected<id<MTLLibrary>, Failure> {
    const bool own = [kernel.library.functionNames containsObject:string_of(name)];
    return required<id<MTLLibrary>>(own ? kernel.library : library(name), nil, std::format("no shader library holds '{}'", name), Cause::missing);
}

auto Pipelines::function(const Kernel& kernel, const Function& wanted, NSString* _Nullable specialized) const -> std::expected<MTL4FunctionDescriptor*, Failure> {
    const auto& [name, constants] = wanted;
    return holder(kernel, name).transform([&](id<MTLLibrary> held) -> MTL4FunctionDescriptor* {
        NSString* const symbol = string_of(name);
        MTL4LibraryFunctionDescriptor* const found = [MTL4LibraryFunctionDescriptor new];
        found.name = symbol;
        found.library = held;
        const auto specialize = [&] {
            MTL4SpecializedFunctionDescriptor* const made = [MTL4SpecializedFunctionDescriptor new];
            made.functionDescriptor = found;
            made.specializedName = specialized;
            made.constantValues = values_of(constants);
            return made;
        };
        const auto parameterized = [&] {
            NSMutableDictionary<NSString*, NSNumber*>* const reflection = scheduling_associated(held, @selector(schedulingFunctionConstants), ^{
                return [NSMutableDictionary new];
            });
            @synchronized(reflection) {
                NSNumber* const prior = reflection[symbol];
                const auto inspect = [&] {
                    const id<MTLFunction> shader = [held newFunctionWithName:symbol];
                    const bool present = shader.functionConstantsDictionary.count != 0U;
                    reflection[symbol] = shader != nil ? @(present) : nil;
                    return present;
                };
                return prior != nil ? prior.boolValue != NO : inspect();
            }
        };
        return !constants.empty() || parameterized() ? specialize() : found;
    });
}

auto Pipelines::stitched(const Kernel& kernel, const Chain& chain) const -> std::expected<MTL4FunctionDescriptor*, Failure> {
    NSMutableArray<MTL4FunctionDescriptor*>* const functions = [NSMutableArray new];
    const auto advance = chain.steps.size() > 1U && !chain.advance.empty() ? std::optional{Function{.name = chain.advance}} : std::nullopt;
    const auto called = std::views::concat(chain.steps, advance) | std::ranges::to<std::set<Function>>();
    const auto specialized = [&](const Function& step) {
        const auto named = [&] {
            auto symbol = std::format("f{}_{}", step.constants.size(), step.name);
            std::ranges::for_each(
                step.constants, [&](const Constant& constant) { std::format_to(std::back_inserter(symbol), "_{}_{}_{:x}", constant.index, std::to_underlying(constant.type), constant.value); });
            const auto unused = [&] {
                const auto lengths = called | std::views::transform([](const Function& other) static { return other.constants.empty() ? other.name.size() : 0UZ; });
                const auto longest = std::max(chain.name.size(), std::ranges::max(lengths));
                return symbol + std::string(longest - symbol.size() + 1UZ, '_');
            };
            return symbol == chain.name || called.contains(Function{.name = symbol}) ? unused() : symbol;
        };
        return step.constants.empty() ? step.name : named();
    };
    NSMutableArray<NSString*>* const steps = [NSMutableArray arrayWithCapacity:chain.steps.size()];
    std::ranges::for_each(chain.steps, [&](const Function& step) { [steps addObject:string_of(specialized(step))]; });
    return data::outcomes::each(called, [&](const Function& step) {
        return function(kernel, step, string_of(specialized(step))).transform([&](MTL4FunctionDescriptor* found) { [functions addObject:found]; });
    }).transform([&] -> MTL4FunctionDescriptor* {
        MTL4StitchedFunctionDescriptor* const made = [MTL4StitchedFunctionDescriptor new];
        made.functionGraph = scheduling_stitching_graph(string_of(chain.name), steps, advance ? string_of(advance->name) : nil, chain.inputs);
        made.functionDescriptors = functions;
        return made;
    });
}

// --- [PIPELINES]

auto Pipeline::built() const -> Built {
    return state_.visit<Built>(data::outcomes::Overloaded{
        [&](id<MTLComputePipelineState> state) { return Built{.took = built_, .group_threads = state.maxTotalThreadsPerThreadgroup, .group_bytes = state.staticThreadgroupMemoryLength}; },
        [&](const Raster_state& drawn) { return Built{.took = built_, .sample_bytes = drawn.pipeline.imageblockSampleLength}; }
    });
}

auto Pipelines::known(const Kernel& kernel) const -> std::optional<const Pipeline&> {
    const std::unique_lock held{compilation_->lock};
    return compilation_->usable(kernel);
}

auto Pipelines::begin(std::span<const Kernel> kernels) -> void {
    const auto compilation = compilation_;
    const auto claimed = [&](const Kernel& kernel [[clang::lifetimebound]]) -> std::optional<const Kernel&> {
        const std::unique_lock held{compilation->lock};
        const auto claim = [&] {
            const auto [entry, inserted] = compilation->unfinished.try_emplace(kernel);
            return inserted || (!compilation->usable(kernel) && std::exchange(entry->second, std::nullopt).has_value());
        };
        return !compilation->ready.contains(kernel) && claim() ? std::optional<const Kernel&>{kernel} : std::nullopt;
    };
    const auto start = [&](const Kernel& kernel) {
        const auto settle = [compilation, kernel, now = now_, began = now_()](std::expected<Pipeline_state, Failure> made) { compilation->settle(kernel, std::move(made), now() - began); };
        const auto subject = std::format("pipeline '{}'", kernel.name);
        const auto rendered = [kernel, subject](id<MTLRenderPipelineState> _Nullable made, MTLRenderPipelineReflection* _Nullable reflection, NSError* _Nullable error) {
            return required<id<MTLRenderPipelineState>>(made, error, subject).and_then([&](id<MTLRenderPipelineState> state) { return completed(state, reflection, kernel); });
        };
        const auto build = [&](MTL4PipelineDescriptor* descriptor) {
            const auto stored = archived(kernel, descriptor);
            const auto computed = [subject](id<MTLComputePipelineState> _Nullable made, NSError* _Nullable error) {
                return required<id<MTLComputePipelineState>>(made, error, subject).transform([](id<MTLComputePipelineState> state) static { return Pipeline_state{state}; });
            };
            const auto restore = [&](std::uint32_t index) {
                Kernel complete = kernel;
                const auto clear = [index](std::vector<Constant>& constants) { std::ranges::for_each(constants, [index](Constant& value) { value.value = value.index == index ? 0U : value.value; }); };
                generalizes(kernel) ? void(complete.constants = kernel.general) : clear(complete.constants);
                std::ranges::for_each(complete.chain, [&](Chain& chain) { std::ranges::for_each(chain.steps, [&](Function& step) { clear(step.constants); }); });
                const auto general = describe_pipeline(complete).transform([&](MTL4PipelineDescriptor* description) { return archived(complete, description); });
                std::ranges::for_each(general.value_or(std::nullopt), [&](Pipeline_state state) {
                    {
                        const std::unique_lock held{compilation->lock};
                        compilation->ready.try_emplace(complete, std::move(state));
                    }
                    compilation->finished.notify_all();
                });
            };
            const auto direct = [&] {
                const auto dispatched = [settle, computed](id<MTLComputePipelineState> _Nullable made, NSError* _Nullable error) { settle(contain([&] { return computed(made, error); })); };
                const auto drawn = [settle, rendered](id<MTLRenderPipelineState> _Nullable made, NSError* _Nullable error) { settle(contain([&] { return rendered(made, nil, error); })); };
                kernel.raster ? void([compiler_ newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil completionHandler:drawn])
                              : void([compiler_ newComputePipelineStateWithDescriptor:static_cast<MTL4ComputePipelineDescriptor*>(descriptor) compilerTaskOptions:nil completionHandler:dispatched]);
            };
            const auto record = [&] {
                dispatch_async(recording_, [compiler = compiler_, descriptor, raster = kernel.raster.has_value(), settle, rendered, computed] {
                    settle(contain([&] {
                        NSError* error = nil;
                        const auto draw = [&] {
                            const auto made = [compiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:&error];
                            return rendered(made, nil, error);
                        };
                        const auto dispatch = [&] {
                            const auto made = [compiler newComputePipelineStateWithDescriptor:static_cast<MTL4ComputePipelineDescriptor*>(descriptor) compilerTaskOptions:nil error:&error];
                            return computed(made, error);
                        };
                        return raster ? draw() : dispatch();
                    }));
                });
            };
            const auto compile = [&] {
                std::ranges::for_each(
                    kernel.omitted | std::views::filter([&](std::uint32_t index) { return !archives_.empty() && (generalizes(kernel) || omissions(kernel, index) > 0) && !known(kernel); }), restore);
                compilation->capture == 0U ? direct() : record();
            };
            stored ? compilation->settle(kernel, *stored) : compile();
        };
        const auto build_earlier = [&](MTLRenderPipelineDescriptor* descriptor) {
            const auto settled = [settle, rendered](id<MTLRenderPipelineState> _Nullable made, MTLRenderPipelineReflection* _Nullable reflection, NSError* _Nullable error) {
                settle(contain([&] { return rendered(made, reflection, error); }));
            };
            [device_ newRenderPipelineStateWithDescriptor:descriptor options:MTLPipelineOptionBindingInfo completionHandler:settled];
        };
        const bool earlier = kernel.raster && kernel.raster->earlier;
        return earlier ? describe_earlier(kernel, *kernel.raster).transform(build_earlier)
                       : describe_pipeline(kernel).and_then([&](MTL4PipelineDescriptor* descriptor) { return open_compiler().transform([&] { build(descriptor); }); });
    };
    const auto launch = [&](const Kernel& kernel) {
        std::ignore = contain([&] { return start(kernel); }).or_else([&](Failure failure) -> std::expected<void, Failure> {
            compilation->settle(kernel, std::unexpected{std::move(failure)});
            return {};
        });
    };
    std::ranges::for_each(kernels, [&](const Kernel& kernel) { std::ranges::for_each(claimed(kernel), launch); });
}

auto Pipelines::ready(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled, bool preparing) -> std::expected<void, Failure> {
    begin(kernels);
    const auto compilation = compilation_;
    const auto enough = [&](const Kernel& kernel) { return (!preparing || kernel.omitted) && compilation->usable(kernel); };
    std::unique_lock held{compilation->lock};
    const auto finished = [&] {
        return std::ranges::all_of(kernels, [&](const Kernel& kernel) {
            const auto entry = compilation->unfinished.find(kernel);
            return entry == compilation->unfinished.end() || entry->second || enough(kernel);
        });
    };
    const auto wait = [&](std::monostate asked) -> std::expected<std::optional<std::monostate>, Failure> {
        const bool done = compilation->finished.wait_for(held, std::chrono::duration<double>{scheduling_pace_shared.command}, finished);
        return !done && stopped(cancelled) ? failure(Cause::cancelled, "the caller stopped waiting for the shader compiler")
                                           : std::expected<std::optional<std::monostate>, Failure>{done ? std::nullopt : std::optional{asked}};
    };
    const auto outcome = [&](const Kernel& kernel) -> std::expected<void, Failure> {
        const auto refusal = compilation->unfinished.find(kernel);
        return refusal != compilation->unfinished.end() && !enough(kernel) ? std::unexpected{*refusal->second} : std::expected<void, Failure>{};
    };
    return data::outcomes::iterate(std::monostate{}, wait).and_then([&](std::monostate) { return data::outcomes::each(kernels, outcome); });
}

auto Pipelines::describe_earlier(const Kernel& kernel, const Raster& raster) const -> std::expected<MTLRenderPipelineDescriptor*, Failure> {
    const auto found = [&](const std::string& name) {
        return holder(kernel, name).and_then([&](id<MTLLibrary> held) {
            NSError* error = nil;
            const id<MTLFunction> made = [held newFunctionWithName:string_of(name) constantValues:values_of(kernel.constants) error:&error];
            return required<id<MTLFunction>>(made, error, std::format("function '{}'", name));
        });
    };
    return valid({{.holds = kernel.reachable.empty() && kernel.direct.empty() && !kernel.chain && raster.primitive != scheduling_primitive_mesh,
                     .cause = Cause::unsupported,
                     .reason = "an open Metal 3 pass takes draws of whole functions, none of them linked or a mesh"}})
        .and_then([&] { return data::outcomes::traverse(std::array{raster.vertex, kernel.name}, found); })
        .transform([&](const std::vector<id<MTLFunction>>& functions) {
            const auto [depth, stencil] = *raster.earlier;
            MTLRenderPipelineDescriptor* const descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.label = string_of(kernel.name);
            descriptor.shaderValidation = validation_;
            descriptor.vertexFunction = functions.front();
            descriptor.fragmentFunction = functions.back();
            descriptor.inputPrimitiveTopology = topology_of(raster.primitive);
            descriptor.depthAttachmentPixelFormat = depth;
            descriptor.stencilAttachmentPixelFormat = stencil;
            state_targets(descriptor, raster);
            return descriptor;
        });
}

auto Pipelines::describe_raster(const Kernel& kernel, const Raster& raster, MTL4FunctionDescriptor* fragment, MTL4StaticLinkingDescriptor* _Nullable linking) const
    -> std::expected<MTL4PipelineDescriptor*, Failure> {
    const auto stage = [&](const std::string& name) { return function(kernel, {.name = name, .constants = kernel.constants}); };
    const auto stated = [&](auto* descriptor) -> MTL4PipelineDescriptor* {
        descriptor.fragmentFunctionDescriptor = fragment;
        descriptor.fragmentStaticLinkingDescriptor = linking;
        state_targets(descriptor, raster);
        return descriptor;
    };
    const auto drawn = [&](MTL4FunctionDescriptor* vertex) -> std::expected<MTL4PipelineDescriptor*, Failure> {
        MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
        descriptor.vertexFunctionDescriptor = vertex;
        descriptor.inputPrimitiveTopology = topology_of(raster.primitive);
        return stated(descriptor);
    };
    const auto meshed = [&](MTL4FunctionDescriptor* mesh) {
        MTL4MeshRenderPipelineDescriptor* const descriptor = [MTL4MeshRenderPipelineDescriptor new];
        descriptor.meshFunctionDescriptor = mesh;
        const auto object = raster.object.empty() ? std::nullopt : std::optional{raster.object};
        return data::outcomes::each(object, [&](const std::string& name) {
            return stage(name).transform([&](MTL4FunctionDescriptor* found) { descriptor.objectFunctionDescriptor = found; });
        }).transform([&] { return stated(descriptor); });
    };
    return stage(raster.vertex).and_then([&](MTL4FunctionDescriptor* vertex) { return raster.primitive == scheduling_primitive_mesh ? meshed(vertex) : drawn(vertex); });
}

auto Pipelines::describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4PipelineDescriptor*, Failure> {
    NSMutableArray<MTL4FunctionDescriptor*>* const linked = [NSMutableArray new];
    NSMutableArray<MTL4FunctionDescriptor*>* const direct = [NSMutableArray new];
    const auto append = [](NSMutableArray<MTL4FunctionDescriptor*>* functions) static { return [functions](MTL4FunctionDescriptor* found) { [functions addObject:found]; }; };
    const auto resolve = [&](const Function& called) { return function(kernel, called).transform(append(direct)); };
    return valid({{.holds = !kernel.chain || (!kernel.chain->steps.empty() && kernel.chain->inputs > 1U), .reason = "a chain names a step at least, and each takes a value and a record"}})
        .and_then([&] { return data::outcomes::each(kernel.reachable, [&](const std::string& name) { return function(kernel, {.name = name}).transform(append(linked)); }); })
        .and_then([&] { return data::outcomes::each(kernel.direct, resolve); })
        .and_then([&] { return data::outcomes::each(kernel.chain, [&](const Chain& chain) { return stitched(kernel, chain).transform(append(linked)); }); })
        .and_then([&] { return function(kernel, {.name = kernel.name, .constants = kernel.constants}); })
        .and_then([&](MTL4FunctionDescriptor* entry) {
            MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
            linking.functionDescriptors = linked;
            linking.privateFunctionDescriptors = direct;
            MTL4StaticLinkingDescriptor* const wanted = linked.count + direct.count == 0U ? nil : linking;
            const auto dispatched = [&] -> std::expected<MTL4PipelineDescriptor*, Failure> {
                MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
                descriptor.computeFunctionDescriptor = entry;
                descriptor.staticLinkingDescriptor = wanted;
                return descriptor;
            };
            return kernel.raster ? describe_raster(kernel, *kernel.raster, entry, wanted) : dispatched();
        })
        .transform([&](MTL4PipelineDescriptor* descriptor) {
            MTL4PipelineOptions* const asked = [MTL4PipelineOptions new];
            asked.shaderReflection = MTL4ShaderReflectionBindingInfo;
            asked.shaderValidation = validation_;
            descriptor.label = string_of(kernel.name);
            descriptor.options = asked;
            return descriptor;
        });
}

auto Pipelines::archived(const Kernel& kernel, MTL4PipelineDescriptor* descriptor) -> std::optional<Pipeline_state> {
    struct Hit {
        Pipeline_state state;
        std::optional<std::filesystem::path> owned;
    };

    const auto dispatched = [&](id<MTL4Archive> stored) {
        return filled([stored newComputePipelineStateWithDescriptor:static_cast<MTL4ComputePipelineDescriptor*>(descriptor) error:nil]).transform([](id<MTLComputePipelineState> state) static {
            return Pipeline_state{state};
        });
    };
    const auto drawn = [&](id<MTL4Archive> stored) {
        return filled([stored newRenderPipelineStateWithDescriptor:descriptor error:nil]).and_then([&](id<MTLRenderPipelineState> state) {
            return completed(state, nil, kernel).transform([](Pipeline_state held) static { return std::optional{std::move(held)}; }).value_or(std::nullopt);
        });
    };
    const auto lookup = [&](const Archive& archive) {
        return (kernel.raster ? drawn(archive.stored) : dispatched(archive.stored)).and_then([&](Pipeline_state state) {
            return reflected(state) ? std::optional{Hit{.state = std::move(state), .owned = archive.owned}} : std::nullopt;
        });
    };
    auto hits = archives_ | std::views::transform(lookup) | std::views::join;
    const auto hit = data::outcomes::borrowed(hits.begin(), hits.end());
    std::ranges::for_each(hit.and_then(&Hit::owned), [&](const std::filesystem::path& path) {
        const std::unique_lock held{lock_};
        read_archives_.insert(path);
    });
    return hit.transform([](const Hit& found) static { return found.state; });
}

// --- [INTERFACE]

extern "C" auto scheduling_archive_readable(const char* path) noexcept -> bool {
    return contain([&] -> std::expected<bool, Failure> {
        NSData* const file = [NSData dataWithContentsOfURL:file_url(path) options:NSDataReadingMappedAlways error:nil];
        fat_header header{};
        [file getBytes:&header length:std::min<NSUInteger>(file.length, sizeof header)];
        constexpr auto metal_magic = 0xCBFE'BABEU;
        return std::byteswap(header.magic) == metal_magic && file.length >= sizeof header + sizeof(fat_arch) * std::byteswap(header.nfat_arch);
    }).value_or(false);
}

extern "C" auto scheduling_stitching_graph(NSString* name, NSArray<NSString*>* steps, NSString* _Nullable advance, NSUInteger inputs) noexcept -> MTLFunctionStitchingGraph* _Nullable {
    const auto compose = [&] -> std::expected<MTLFunctionStitchingGraph*, Failure> {
        const auto node = [](NSString* function, NSArray<id<MTLFunctionStitchingNode>>* arguments) static {
            return [[MTLFunctionStitchingFunctionNode alloc] initWithName:function arguments:[arguments copy] controlDependencies:@[]];
        };
        NSMutableArray<id<MTLFunctionStitchingNode>>* const given = [NSMutableArray arrayWithCapacity:inputs];
        std::ranges::for_each(std::views::indices(inputs), [&](NSUInteger index) { [given addObject:[[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:index]]; });
        NSMutableArray<MTLFunctionStitchingFunctionNode*>* const nodes = [NSMutableArray new];
        const auto placed = [&](MTLFunctionStitchingFunctionNode* made, NSUInteger input) {
            [nodes addObject:made];
            given[input] = made;
        };
        placed(node(steps[0], given), 0U);
        std::ranges::for_each(std::views::indices(steps.count) | std::views::drop(1), [&](NSUInteger step) {
            std::ranges::for_each(filled(advance), [&](NSString* function) { placed(node(function, @[ given[inputs - 1U] ]), inputs - 1U); });
            placed(node(steps[step], given), 0U);
        });
        MTLFunctionStitchingFunctionNode* const output = nodes.lastObject;
        [nodes removeLastObject];
        return [[MTLFunctionStitchingGraph alloc] initWithFunctionName:name nodes:nodes outputNode:output attributes:@[ [MTLFunctionStitchingAttributeAlwaysInline new] ]];
    };
    return inputs != 0U && steps.count != 0U ? contain(compose).value_or(nil) : nil;
}

}

#pragma clang assume_nonnull end
