#include "pipelines.hpp"

#include <os/log.h>
#include <uuid/uuid.h>

#include <algorithm>
#include <bit>
#include <chrono>
#include <condition_variable>
#include <iterator>
#include <map>
#include <set>
#include <system_error>
#include <tuple>

#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view archive_suffix = ".mtl4archive";
constexpr auto archive_limit = 8UZ;
constexpr std::chrono::seconds compilation_timeout{120};

// --- [TYPES] ---------------------------------------------------------------------------

struct Archive_file {
    std::filesystem::path path;
    std::filesystem::file_time_type modified;
};

struct Factors {
    MTLBlendFactor source;
    MTLBlendFactor destination;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto file_url(const std::filesystem::path& path) -> NSURL* { return [NSURL fileURLWithFileSystemRepresentation:path.c_str() isDirectory:NO relativeToURL:nil]; }

auto string_of(const std::string& words) -> NSString* {
    NSString* const made = @(words.c_str());
    return made;
}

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

auto state_targets(MTL4RenderPipelineColorAttachmentDescriptorArray* into, std::span<const Color_target> targets) -> void {
    std::ranges::for_each(std::views::enumerate(targets), [into](const auto& row) {
        const auto& [index, target] = row;
        const auto [source, destination] = factors_of(target.blend);
        MTL4RenderPipelineColorAttachmentDescriptor* const color = into[static_cast<NSUInteger>(index)];
        color.pixelFormat = target.format;
        color.writeMask = target.written ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        color.blendingState = target.blend == scheduling_blend_replaced ? MTL4BlendStateDisabled : MTL4BlendStateEnabled;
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
        return Pipeline_state{Raster_state{.pipeline = compiled, .depth = depth, .reflection = reflection}};
    });
}

auto reflected(const Pipeline_state& state) -> bool {
    return state.visit<bool>(data::outcomes::Overloaded{
        [](id<MTLComputePipelineState> dispatched) static { return dispatched.reflection != nil; }, [](const Raster_state& drawn) static { return drawn.reflection != nil; }
    });
}

// --- [FUNCTIONS]

auto Function::specialized() const -> std::string {
    return std::ranges::fold_left(constants, name, [](const std::string& held, const Constant& constant) static { return std::format("{}_{}_{:x}", held, constant.index, constant.value); });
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

auto draws_as(const Kernel& held, const Kernel& wanted, std::uint32_t index) -> bool {
    const auto covers = [index](std::span<const Constant> more, std::span<const Constant> fewer) {
        const auto others = std::views::filter([index](const Constant& constant) { return constant.index != index; });
        return std::ranges::equal(more | others, fewer | others) && (omissions(more, index) & ~omissions(fewer, index)) == 0U;
    };
    const auto alike = [&](const Function& more, const Function& fewer) { return more.name == fewer.name && covers(more.constants, fewer.constants); };
    const auto graph = [](const Kernel& kernel) static {
        return kernel.chain.transform([](const Chain& chain) static { return Chain{.name = chain.name, .steps = {}, .advance = chain.advance, .inputs = chain.inputs}; });
    };
    return held.name == wanted.name && held.reachable == wanted.reachable && held.library == wanted.library && covers(held.constants, wanted.constants) && graph(held) == graph(wanted)
           && held.raster == wanted.raster && std::ranges::equal(steps_of(held), steps_of(wanted), alike);
}

}

struct Pipelines::Compilation {
    std::mutex lock{};
    std::condition_variable finished{};
    std::set<Kernel> pending{};
    std::map<Kernel, Pipeline> ready{};
    std::map<Kernel, Failure> refused{};
    bool unsaved{};

    auto settle(const Kernel& kernel, std::expected<Pipeline_state, Failure> made, std::optional<std::chrono::duration<double>> built = {}) -> void {
        const auto checked = std::move(made).and_then([&](Pipeline_state state) -> std::expected<Pipeline_state, Failure> {
            return reflected(state) ? std::expected<Pipeline_state, Failure>{std::move(state)} : failure(Cause::unsupported, std::format("no binding reflection for '{}'", kernel.name));
        });
        {
            const std::unique_lock held{lock};
            pending.erase(kernel);
            unsaved = unsaved || (checked && built);
            checked ? void(ready.try_emplace(kernel, *checked, built)) : void(refused.insert_or_assign(kernel, checked.error()));
        }
        finished.notify_all();
    }

    auto usable(const Kernel& kernel) const -> std::optional<const Pipeline&> {
        const auto stand_in = [&](std::uint32_t index) -> std::optional<const Pipeline&> {
            auto candidates = ready | std::views::filter([&](const auto& entry) { return draws_as(entry.first, kernel, index); });
            const auto closest = std::ranges::max_element(candidates, {}, [index](const auto& entry) { return omissions(entry.first, index); });
            return closest != candidates.end() ? std::optional<const Pipeline&>{closest->second} : std::nullopt;
        };
        const auto exact = ready.find(kernel);
        return exact != ready.end() ? std::optional<const Pipeline&>{exact->second} : kernel.omitted.and_then(stand_in);
    }
};

// --- [KERNELS]

auto Kernel::operator<(const Kernel& other) const -> bool {
    const auto key = [](const Kernel& kernel) static {
        return std::tuple<const std::string&, const std::vector<Constant>&, const std::vector<std::string>&, const std::optional<Chain>&, const std::optional<Raster>&, const void*>{
            kernel.name, kernel.constants, kernel.reachable, kernel.chain, kernel.raster, (__bridge const void*)kernel.library
        };
    };
    return key(*this) < key(other);
}

// --- [BINDING_REFLECTION]

namespace {

auto slots_of(NSArray<id<MTLBinding>>* bindings) -> Slots {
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
              return std::array{slots_of(stages.fragmentBindings), slots_of([stages.vertexBindings arrayByAddingObjectsFromArray:stages.meshBindings]), slots_of(stages.objectBindings)};
          }
      })} {}

// --- [LIFECYCLE]

Pipelines::Pipelines(id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<Archive> archives, std::optional<std::uint64_t> layout)
    : compiler_{compiler}, folder_{std::move(folder)}, archives_{std::move(archives)}, layout_{layout}, compilation_{std::make_shared<Compilation>()} {}

auto Pipelines::open(id<MTLDevice> device, std::filesystem::path archives, std::optional<std::uint64_t> layout) -> std::expected<std::unique_ptr<Pipelines>, Failure> {
    const auto opened = [&] {
        device.shouldMaximizeConcurrentCompilation = YES;
        MTL4PipelineDataSetSerializerDescriptor* const captured = [MTL4PipelineDataSetSerializerDescriptor new];
        captured.configuration = MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        MTL4CompilerDescriptor* const descriptor = [MTL4CompilerDescriptor new];
        descriptor.pipelineDataSetSerializer = archives.empty() ? nil : [device newPipelineDataSetSerializerWithDescriptor:captured];
        const auto files = archives.empty() ? std::vector<Archive_file>{} : archive_files(archives);
        const auto load = [device](const Archive_file& file) {
            return filled([device newArchiveWithURL:file_url(file.path) error:nil]).transform([&](id<MTL4Archive> stored) { return Archive{.stored = stored, .path = file.path}; });
        };
        auto stored = files | std::views::transform(load) | std::views::join | std::views::take(archive_limit) | std::ranges::to<std::vector>();
        NSError* error = nil;
        const auto made = [device newCompilerWithDescriptor:descriptor error:&error];
        return required<id<MTL4Compiler>>(made, error, "no Metal 4 compiler").transform([&](id<MTL4Compiler> compiler) {
            return std::unique_ptr<Pipelines>{new Pipelines{compiler, std::move(archives), std::move(stored), layout}};
        });
    };
    return [device supportsFamily:MTLGPUFamilyMetal4] ? opened() : failure(Cause::unsupported, std::format("{} runs no Metal 4 commands", text(device.name)));
}

auto Pipelines::renew_archives() -> void {
    const auto read = [&] {
        const std::unique_lock held{lock_};
        return std::exchange(read_archives_, {});
    }();
    std::ranges::for_each(read, [now = std::filesystem::file_time_type::clock::now()](const std::filesystem::path& path) {
        std::error_code ignored{};
        std::filesystem::last_write_time(path, now, ignored);
    });
}

auto Pipelines::save() -> void {
    const std::unique_lock held{saving_};
    const auto taken = [&] {
        const std::unique_lock compiling{compilation_->lock};
        return std::exchange(compilation_->unsaved, false);
    };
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
            {
                const std::unique_lock compiling{compilation_->lock};
                compilation_->unsaved = true;
            }
            const auto reason = refused ? std::format(": {}", refused.message()) : std::string{};
            return std::optional{failure(error, std::format("compiled pipelines were not stored in {}{}", folder_.string(), reason)).error()};
        };
        const auto flushed = [&] {
            staged_archive_ = std::move(staged);
            return publish();
        };
        return written ? flushed() : failed();
    };
    renew_archives();
    const auto pending = staged_archive_.empty() ? std::nullopt : publish();
    const auto refusal = !pending && !folder_.empty() && taken() ? write() : pending;
    std::ranges::for_each(refusal, [](const Failure& cause) static { os_log_error(OS_LOG_DEFAULT, "%{public}s", cause.message.c_str()); });
}

auto Pipelines::device() const -> id<MTLDevice> { return compiler_.device; }

// --- [LIBRARIES]

auto Pipelines::add(id<MTLLibrary> library) -> std::expected<void, Failure> {
    const std::unique_lock held{lock_};
    const bool matching_layout = !layout_ || [library.functionNames containsObject:[NSString stringWithFormat:@"layout_%016llx", *layout_]];
    libraries_.insert(libraries_.end(), matching_layout ? 1U : 0U, library);
    return matching_layout ? std::expected<void, Failure>{} : failure(Cause::unsupported, "the shader library was built from other layout headers than this program");
}

auto Pipelines::library(const std::string& name) const -> id<MTLLibrary> _Nullable {
    const std::unique_lock held{lock_};
    NSString* const wanted = @(name.c_str());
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
        MTL4LibraryFunctionDescriptor* const found = [MTL4LibraryFunctionDescriptor new];
        found.name = string_of(name);
        found.library = held;
        const auto specialize = [&] {
            MTL4SpecializedFunctionDescriptor* const made = [MTL4SpecializedFunctionDescriptor new];
            made.functionDescriptor = found;
            made.specializedName = specialized;
            made.constantValues = values_of(constants);
            return made;
        };
        return constants.empty() ? found : specialize();
    });
}

auto Pipelines::stitched(const Kernel& kernel, const Chain& chain) const -> std::expected<MTL4FunctionDescriptor*, Failure> {
    NSMutableArray<MTL4FunctionDescriptor*>* const functions = [NSMutableArray new];
    auto called = chain.steps | std::ranges::to<std::set<Function>>();
    called.insert(chain.steps.size() > 1U ? Function{.name = chain.advance} : chain.steps.front());
    called.erase(Function{});
    const auto graph = [&] {
        const auto node = [](const std::string& name, NSArray<id<MTLFunctionStitchingNode>>* arguments) static {
            return [[MTLFunctionStitchingFunctionNode alloc] initWithName:string_of(name) arguments:arguments controlDependencies:@[]];
        };
        const auto inputs = std::views::indices(chain.inputs)
                            | std::views::transform([](std::uint32_t at) static -> id<MTLFunctionStitchingNode> { return [[MTLFunctionStitchingInputNode alloc] initWithArgumentIndex:at]; })
                            | std::ranges::to<std::vector>();
        const auto call = [&](const Function& step, id<MTLFunctionStitchingNode> carried, id<MTLFunctionStitchingNode> record) {
            NSMutableArray<id<MTLFunctionStitchingNode>>* const arguments = [NSMutableArray arrayWithObject:carried];
            std::ranges::for_each(std::span{inputs}.subspan(1U, inputs.size() - 2U), [&](id<MTLFunctionStitchingNode> shared) { [arguments addObject:shared]; });
            [arguments addObject:record];
            return node(step.specialized(), arguments);
        };
        struct Link {
            MTLFunctionStitchingFunctionNode* output;
            id<MTLFunctionStitchingNode> record;
        };
        NSMutableArray<MTLFunctionStitchingFunctionNode*>* const nodes = [NSMutableArray new];
        const auto advanced = [&](id<MTLFunctionStitchingNode> record) -> id<MTLFunctionStitchingNode> {
            const auto moved = [&] {
                MTLFunctionStitchingFunctionNode* const next = node(chain.advance, @[ record ]);
                [nodes addObject:next];
                return static_cast<id<MTLFunctionStitchingNode>>(next);
            };
            return chain.advance.empty() ? record : moved();
        };
        const Link first{.output = call(chain.steps.front(), inputs.front(), inputs.back()), .record = inputs.back()};
        const auto last = std::ranges::fold_left(chain.steps | std::views::drop(1U), first, [&](const Link& held, const Function& step) {
            [nodes addObject:held.output];
            const auto record = advanced(held.record);
            return Link{.output = call(step, held.output, record), .record = record};
        });
        return [[MTLFunctionStitchingGraph alloc] initWithFunctionName:string_of(chain.name) nodes:nodes outputNode:last.output attributes:@[ [MTLFunctionStitchingAttributeAlwaysInline new] ]];
    };
    return data::outcomes::each(called, [&](const Function& step) {
        return function(kernel, step, string_of(step.specialized())).transform([&](MTL4FunctionDescriptor* found) { [functions addObject:found]; });
    }).transform([&] -> MTL4FunctionDescriptor* {
        MTL4StitchedFunctionDescriptor* const made = [MTL4StitchedFunctionDescriptor new];
        made.functionGraph = graph();
        made.functionDescriptors = functions;
        return made;
    });
}

// --- [PIPELINES]

auto Pipelines::known(const Kernel& kernel) const -> std::optional<const Pipeline&> {
    const std::unique_lock held{compilation_->lock};
    return compilation_->usable(kernel);
}

auto Pipelines::find(const Kernel& kernel) -> std::expected<std::reference_wrapper<const Pipeline>, Failure> {
    return ready(std::span{&kernel, 1UZ}).transform([&] { return std::cref(*known(kernel)); });
}

auto Pipelines::archived(const Kernel& kernel, MTL4PipelineDescriptor* descriptor) -> std::optional<Pipeline_state> {
    struct Hit {
        Pipeline_state state;
        std::filesystem::path path;
    };

    const auto dispatched = [&](id<MTL4Archive> stored) {
        return filled([stored newComputePipelineStateWithDescriptor:static_cast<MTL4ComputePipelineDescriptor*>(descriptor) error:nil]).transform([](id<MTLComputePipelineState> state) static {
            return Pipeline_state{state};
        });
    };
    const auto drawn = [&](id<MTL4Archive> stored) {
        return filled([stored newRenderPipelineStateWithDescriptor:descriptor error:nil]).and_then([&](id<MTLRenderPipelineState> state) {
            return completed(state, state.reflection, kernel).transform([](Pipeline_state held) static { return std::optional{std::move(held)}; }).value_or(std::nullopt);
        });
    };
    const auto lookup = [&](const Archive& archive) {
        return (kernel.raster ? drawn(archive.stored) : dispatched(archive.stored)).and_then([&](Pipeline_state state) {
            return reflected(state) ? std::optional{Hit{.state = std::move(state), .path = archive.path}} : std::nullopt;
        });
    };
    auto hits = archives_ | std::views::transform(lookup) | std::views::join;
    const auto first = hits.begin();
    const auto hit = first != hits.end() ? std::optional{*first} : std::nullopt;
    std::ranges::for_each(hit, [&](const Hit& found) {
        const std::unique_lock held{lock_};
        read_archives_.insert(found.path);
    });
    return hit.transform(&Hit::state);
}

auto Pipelines::begin(std::span<const Kernel> kernels) -> void {
    const auto compilation = compilation_;
    const auto claimed = [&](const Kernel& kernel) {
        const std::unique_lock held{compilation->lock};
        const bool settled = compilation->ready.contains(kernel) || (compilation->refused.contains(kernel) && compilation->usable(kernel));
        const bool first = !settled && compilation->pending.insert(kernel).second;
        std::erase_if(compilation->refused, [&](const auto& refusal) { return first && !(refusal.first < kernel) && !(kernel < refusal.first); });
        return first;
    };
    const auto start = [&](const Kernel& kernel) {
        const std::shared_ptr<Compilation> results{compilation};
        const Kernel named{kernel};
        const auto began = std::chrono::steady_clock::now();
        const auto subject = std::format("pipeline '{}'", kernel.name);
        const auto settled = ^(id<MTLRenderPipelineState> _Nullable made, MTLRenderPipelineReflection* _Nullable reflection, NSError* _Nullable error) {
            results->settle(named,
                required<id<MTLRenderPipelineState>>(made, error, subject).and_then([&](id<MTLRenderPipelineState> state) { return completed(state, reflection, named); }),
                std::chrono::steady_clock::now() - began);
        };
        const auto build = [&](MTL4PipelineDescriptor* descriptor) {
            const auto stored = archived(kernel, descriptor);
            const auto dispatched = ^(id<MTLComputePipelineState> _Nullable made, NSError* _Nullable error) {
                results->settle(named,
                    required<id<MTLComputePipelineState>>(made, error, subject).transform([](id<MTLComputePipelineState> state) static { return Pipeline_state{state}; }),
                    std::chrono::steady_clock::now() - began);
            };
            const auto drawn = ^(id<MTLRenderPipelineState> _Nullable made, NSError* _Nullable error) {
                settled(made, made.reflection, error);
            };
            const auto compile = [&] {
                kernel.raster ? void([compiler_ newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil completionHandler:drawn])
                              : void([compiler_ newComputePipelineStateWithDescriptor:static_cast<MTL4ComputePipelineDescriptor*>(descriptor) compilerTaskOptions:nil completionHandler:dispatched]);
            };
            stored ? compilation->settle(kernel, *stored) : compile();
        };
        const auto build_earlier = [&](MTLRenderPipelineDescriptor* descriptor) {
            [device() newRenderPipelineStateWithDescriptor:descriptor options:MTLPipelineOptionBindingInfo completionHandler:settled];
        };
        const bool earlier = kernel.raster && kernel.raster->earlier;
        const auto described = earlier ? describe_earlier(kernel, *kernel.raster).transform(build_earlier) : describe_pipeline(kernel).transform(build);
        const auto refusal = described ? std::nullopt : std::optional{described.error()};
        std::ranges::for_each(refusal, [&](const Failure& cause) { compilation->settle(kernel, std::unexpected{cause}); });
    };
    std::ranges::for_each(kernels | std::views::filter(claimed), start);
}

auto Pipelines::built(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled, std::predicate<const Compilation&, const Kernel&> auto enough) -> std::expected<void, Failure> {
    begin(kernels);
    const auto compilation = compilation_;
    std::unique_lock held{compilation->lock};
    const auto finished = [&] { return std::ranges::all_of(kernels, [&](const Kernel& kernel) { return !compilation->pending.contains(kernel) || std::invoke(enough, *compilation, kernel); }); };
    const auto wait = [&](std::chrono::duration<double> waited) -> std::expected<std::optional<std::chrono::duration<double>>, Failure> {
        const std::chrono::duration<double> slice{scheduling_pace_shared.command};
        const bool done = compilation->finished.wait_for(held, slice, finished);
        return done                            ? std::expected<std::optional<std::chrono::duration<double>>, Failure>{std::nullopt}
               : stopped(cancelled)            ? failure(Cause::cancelled, "the caller stopped waiting for the shader compiler")
               : waited >= compilation_timeout ? failure(Cause::failed, std::format("the shader compiler has not answered after {}", compilation_timeout))
                                               : std::expected<std::optional<std::chrono::duration<double>>, Failure>{waited + slice};
    };
    const auto outcome = [&](const Kernel& kernel) -> std::expected<void, Failure> {
        const auto refusal = compilation->refused.find(kernel);
        return refusal != compilation->refused.end() && !std::invoke(enough, *compilation, kernel) ? std::unexpected{refusal->second} : std::expected<void, Failure>{};
    };
    return data::outcomes::iterate(std::chrono::duration<double>{}, wait).and_then([&](std::chrono::duration<double>) { return data::outcomes::each(kernels, outcome); });
}

auto Pipelines::ready(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) -> std::expected<void, Failure> {
    return built(kernels, cancelled, [](const Compilation& compilation, const Kernel& kernel) static { return compilation.usable(kernel).has_value(); });
}

auto Pipelines::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) -> std::expected<void, Failure> {
    return built(kernels, cancelled, [](const Compilation&, const Kernel&) static { return false; });
}

auto Pipelines::describe_earlier(const Kernel& kernel, const Raster& raster) const -> std::expected<MTLRenderPipelineDescriptor*, Failure> {
    const auto found = [&](const std::string& name) {
        return holder(kernel, name).and_then([&](id<MTLLibrary> held) {
            NSError* error = nil;
            const id<MTLFunction> made = [held newFunctionWithName:string_of(name) constantValues:values_of(kernel.constants) error:&error];
            return required<id<MTLFunction>>(made, error, std::format("function '{}'", name));
        });
    };
    return valid({{.holds = kernel.reachable.empty() && !kernel.chain && raster.primitive != scheduling_primitive_mesh,
                     .reason = "an open Metal 3 pass takes draws of whole functions, none of them linked or a mesh",
                     .cause = Cause::unsupported}})
        .and_then([&] { return data::outcomes::traverse(std::array{raster.vertex, kernel.name}, found); })
        .transform([&](const std::vector<id<MTLFunction>>& functions) {
            const auto [depth, stencil] = *raster.earlier;
            MTLRenderPipelineDescriptor* const descriptor = [MTLRenderPipelineDescriptor new];
            descriptor.label = string_of(kernel.name);
            descriptor.vertexFunction = functions.front();
            descriptor.fragmentFunction = functions.back();
            descriptor.inputPrimitiveTopology = topology_of(raster.primitive);
            descriptor.rasterSampleCount = raster.samples;
            descriptor.depthAttachmentPixelFormat = depth;
            descriptor.stencilAttachmentPixelFormat = stencil;
            std::ranges::for_each(std::views::enumerate(raster.targets), [&](const auto& row) {
                const auto& [index, target] = row;
                MTLRenderPipelineColorAttachmentDescriptor* const color = descriptor.colorAttachments[static_cast<NSUInteger>(index)];
                color.pixelFormat = target.format;
                color.writeMask = target.written ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
            });
            return descriptor;
        });
}

auto Pipelines::describe_raster(const Kernel& kernel, const Raster& raster, MTL4FunctionDescriptor* fragment, MTL4StaticLinkingDescriptor* _Nullable linking) const
    -> std::expected<MTL4PipelineDescriptor*, Failure> {
    const auto stage = [&](const std::string& name) { return function(kernel, {.name = name, .constants = kernel.constants}); };
    const auto drawn = [&](MTL4FunctionDescriptor* vertex) -> MTL4PipelineDescriptor* {
        MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
        descriptor.vertexFunctionDescriptor = vertex;
        descriptor.inputPrimitiveTopology = topology_of(raster.primitive);
        descriptor.rasterSampleCount = raster.samples;
        descriptor.fragmentFunctionDescriptor = fragment;
        descriptor.fragmentStaticLinkingDescriptor = linking;
        state_targets(descriptor.colorAttachments, raster.targets);
        return descriptor;
    };
    const auto meshed = [&](MTL4FunctionDescriptor* mesh) {
        MTL4MeshRenderPipelineDescriptor* const descriptor = [MTL4MeshRenderPipelineDescriptor new];
        descriptor.meshFunctionDescriptor = mesh;
        descriptor.rasterSampleCount = raster.samples;
        descriptor.fragmentFunctionDescriptor = fragment;
        descriptor.fragmentStaticLinkingDescriptor = linking;
        state_targets(descriptor.colorAttachments, raster.targets);
        const auto object = raster.object.empty() ? std::nullopt : std::optional{raster.object};
        return data::outcomes::each(object, [&](const std::string& name) {
            return stage(name).transform([&](MTL4FunctionDescriptor* found) { descriptor.objectFunctionDescriptor = found; });
        }).transform([&] -> MTL4PipelineDescriptor* { return descriptor; });
    };
    return stage(raster.vertex).and_then([&](MTL4FunctionDescriptor* vertex) {
        return raster.primitive == scheduling_primitive_mesh ? meshed(vertex) : std::expected<MTL4PipelineDescriptor*, Failure>{drawn(vertex)};
    });
}

auto Pipelines::describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4PipelineDescriptor*, Failure> {
    NSMutableArray<MTL4FunctionDescriptor*>* const linked = [NSMutableArray new];
    const auto link = [&](MTL4FunctionDescriptor* found) { [linked addObject:found]; };
    return valid({{.holds = !kernel.chain || (!kernel.chain->steps.empty() && kernel.chain->inputs > 1U), .reason = "a chain names a step at least, and each takes a value and a record"}})
        .and_then([&] { return data::outcomes::each(kernel.reachable, [&](const std::string& name) { return function(kernel, {.name = name}).transform(link); }); })
        .and_then([&] { return data::outcomes::each(kernel.chain, [&](const Chain& chain) { return stitched(kernel, chain).transform(link); }); })
        .and_then([&] { return function(kernel, {.name = kernel.name, .constants = kernel.constants}); })
        .and_then([&](MTL4FunctionDescriptor* entry) {
            MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
            linking.functionDescriptors = linked;
            MTL4StaticLinkingDescriptor* const wanted = linked.count == 0U ? nil : linking;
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
            descriptor.label = @(kernel.name.c_str());
            descriptor.options = asked;
            return descriptor;
        });
}

}

#pragma clang assume_nonnull end
