#include "pipelines.hpp"

#include <os/log.h>
#include <uuid/uuid.h>

#include <algorithm>
#include <bit>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <iterator>
#include <limits>
#include <map>
#include <numeric>
#include <set>
#include <system_error>
#include <tuple>

#include "data/outcomes/traversal.hpp"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view archive_suffix = ".mtl4archive";
constexpr auto archive_limit = 8UZ;
constexpr std::chrono::seconds compilation_timeout{120};
constexpr auto workload_limit = 64UZ;
constexpr auto unproven_share = 0.125;

// --- [TYPES] ---------------------------------------------------------------------------

struct Archive_file {
    std::filesystem::path path;
    std::filesystem::file_time_type modified;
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

// --- [STAND_INS]

auto steps_of(const Kernel& kernel) -> std::span<const Function> {
    return kernel.chain.transform([](const Chain& chain) static { return std::span{chain.steps}; }).value_or(std::span<const Function>{});
}

auto omissions(std::span<const Constant> constants, std::uint32_t index) -> std::uint32_t {
    const auto masks = constants | std::views::filter([index](const Constant& constant) { return constant.index == index; }) | std::views::transform(&Constant::value);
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
           && std::ranges::equal(steps_of(held), steps_of(wanted), alike);
}

}

struct Pipelines::Compilation {
    std::mutex lock{};
    std::condition_variable finished{};
    std::set<Kernel> pending{};
    std::map<Kernel, Pipeline> ready{};
    std::map<Kernel, Failure> refused{};
    bool unsaved{};

    auto settle(const Kernel& kernel, std::expected<id<MTLComputePipelineState>, Failure> made, std::optional<std::chrono::duration<double>> built = {}) -> void {
        const auto checked = std::move(made).and_then([&](id<MTLComputePipelineState> state) {
            return required(state.reflection, nil, std::format("no binding reflection for '{}'", kernel.name), Cause::unsupported).transform([&](MTLComputePipelineReflection*) { return state; });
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

// --- [FUNCTIONS]

auto Function::specialized() const -> std::string {
    return std::ranges::fold_left(constants, name, [](const std::string& held, const Constant& constant) static { return std::format("{}_{}_{:x}", held, constant.index, constant.value); });
}

// --- [KERNELS]

auto Kernel::operator<(const Kernel& other) const -> bool {
    const auto key = [](const Kernel& kernel) static {
        return std::tuple<const std::string&, const std::vector<Constant>&, const std::vector<std::string>&, const std::optional<Chain>&, const void*>{
            kernel.name, kernel.constants, kernel.reachable, kernel.chain, (__bridge const void*)kernel.library
        };
    };
    return key(*this) < key(other);
}

// --- [COST]

auto Cost::fixed() const -> double { return std::fmax(seconds - rate * work, 0.0); }

auto Cost::estimate(double size) const -> double {
    const auto within = fixed() + rate * std::fmin(size, largest);
    return known() ? within * std::fmax(size / largest, 1.0) : std::numeric_limits<double>::infinity();
}

auto Cost::permits(double size, double budget) const -> bool {
    const auto limit = std::fmax(budget, 2.0 * fixed());
    return size <= 2.0 * proven && fixed() + rate * size <= limit;
}

auto Cost::observed(double size, double elapsed) const -> Cost {
    const auto revised = [&] {
        const auto expected = fixed() + rate * size;
        const auto duration = elapsed < expected ? std::midpoint(elapsed, expected) : elapsed;
        const auto distance = std::abs(size - work) / std::fmax(size, work);
        const auto slope = distance > 0.0 ? (duration - seconds) / (size - work) : 0.0;
        const auto combined = std::lerp(rate * (duration / expected), slope, distance);
        return Cost{.work = size, .seconds = duration, .rate = std::clamp(combined, 0.0, duration / size), .largest = std::fmax(largest, size), .proven = std::fmax(proven, size)};
    };
    return known() ? revised() : Cost{.work = size, .seconds = elapsed, .rate = 0.0, .largest = size, .proven = size};
}

auto Cost::scaled(double change, double size) const -> Cost {
    return {.work = work, .seconds = seconds * change, .rate = rate * change, .largest = std::fmax(largest, size), .proven = std::fmax(proven, size)};
}

Timing::Timing(const Cost& neighbor)
    : guessed_{neighbor} {
    guessed_.proven = neighbor.largest * unproven_share;
}

auto Pipeline::timing(std::uint64_t workload) const -> std::shared_ptr<Timing> {
    const std::unique_lock held{workloads_->lock};
    auto& recent = workloads_->recent;
    const auto found = std::ranges::find(recent, workload, &Workload::key);
    const auto begin = [&] {
        const auto costs = recent | std::views::transform([](const Workload& prior) static { return prior.timing->measured(); }) | std::views::filter(&Cost::known) | std::ranges::to<std::vector>();
        const auto dearest = std::ranges::max_element(costs, {}, [](const Cost& cost) static { return cost.seconds / cost.work; });
        recent.resize(std::min(recent.size(), workload_limit - 1U));
        return recent.insert(recent.begin(), Workload{.key = workload, .timing = dearest != costs.end() ? std::make_shared<Timing>(*dearest) : std::make_shared<Timing>()});
    };
    const auto renew = [&] {
        std::ranges::rotate(recent.begin(), found, std::ranges::next(found));
        return recent.begin();
    };
    return (found != recent.end() ? renew() : begin())->timing;
}

auto Pipeline::cost(std::uint64_t workload) const -> Cost {
    const std::unique_lock held{workloads_->lock};
    const auto found = std::ranges::find(workloads_->recent, workload, &Workload::key);
    return found != workloads_->recent.end() ? found->timing->measured() : Cost{};
}

// --- [BINDING_REFLECTION]

Pipeline::Pipeline(id<MTLComputePipelineState> compiled, std::optional<std::chrono::duration<double>> built)
    : state_{compiled}, built_{built} {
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

Pipelines::Pipelines(
    id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<Archive> archives, std::optional<std::uint64_t> layout, std::function<std::chrono::steady_clock::time_point()> now)
    : compiler_{compiler}, folder_{std::move(folder)}, archives_{std::move(archives)}, layout_{layout}, now_{std::move(now)}, compilation_{std::make_shared<Compilation>()} {}

auto Pipelines::open(id<MTLDevice> device, std::filesystem::path archives, std::optional<std::uint64_t> layout, std::function<std::chrono::steady_clock::time_point()> now)
    -> std::expected<std::unique_ptr<Pipelines>, Failure> {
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
            return std::unique_ptr<Pipelines>{new Pipelines{compiler, std::move(archives), std::move(stored), layout, std::move(now)}};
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

auto Pipelines::function(const Kernel& kernel, const Function& wanted, NSString* _Nullable specialized) const -> std::expected<MTL4FunctionDescriptor*, Failure> {
    const auto& [name, constants] = wanted;
    const bool own = [kernel.library.functionNames containsObject:string_of(name)];
    return required<id<MTLLibrary>>(own ? kernel.library : library(name), nil, std::format("no shader library holds '{}'", name), Cause::missing)
        .transform([&](id<MTLLibrary> holder) -> MTL4FunctionDescriptor* {
            MTL4LibraryFunctionDescriptor* const found = [MTL4LibraryFunctionDescriptor new];
            found.name = string_of(name);
            found.library = holder;
            const auto specialize = [&] {
                MTLFunctionConstantValues* const values = [MTLFunctionConstantValues new];
                std::ranges::for_each(constants, [values](const Constant& constant) {
                    const bool flag = constant.value != 0U;
                    [values setConstantValue:(constant.type == MTLDataTypeBool ? static_cast<const void*>(&flag) : &constant.value) type:constant.type atIndex:constant.index];
                });
                MTL4SpecializedFunctionDescriptor* const made = [MTL4SpecializedFunctionDescriptor new];
                made.functionDescriptor = found;
                made.specializedName = specialized;
                made.constantValues = values;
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

auto Pipelines::archived(MTL4ComputePipelineDescriptor* descriptor) -> id<MTLComputePipelineState> _Nullable {
    struct Hit {
        id<MTLComputePipelineState> state;
        std::filesystem::path path;
    };

    const auto lookup = [descriptor](const Archive& archive) -> std::optional<Hit> {
        return filled([archive.stored newComputePipelineStateWithDescriptor:descriptor error:nil]).and_then([&](id<MTLComputePipelineState> state) {
            return state.reflection != nil ? std::optional{Hit{.state = state, .path = archive.path}} : std::nullopt;
        });
    };
    auto hits = archives_ | std::views::transform(lookup) | std::views::join;
    const auto first = hits.begin();
    const auto hit = first != hits.end() ? std::optional{*first} : std::nullopt;
    std::ranges::for_each(hit, [&](const Hit& found) {
        const std::unique_lock held{lock_};
        read_archives_.insert(found.path);
    });
    return hit ? hit->state : nil;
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
        const auto build = [&](MTL4ComputePipelineDescriptor* descriptor) {
            const auto stored = archived(descriptor);
            const std::shared_ptr<Compilation> results{compilation};
            const Kernel named{kernel};
            const auto now = now_;
            const auto began = now();
            const auto finish = ^(id<MTLComputePipelineState> _Nullable made, NSError* _Nullable error) {
                results->settle(named,
                    required<id<MTLComputePipelineState>>(made, error, std::format("pipeline '{}'", named.name)),
                    stored == nil ? std::optional<std::chrono::duration<double>>{now() - began} : std::nullopt);
            };
            stored != nil ? finish(stored, nil) : void([compiler_ newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil completionHandler:finish]);
        };
        const auto described = describe_pipeline(kernel).transform(build);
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

auto Pipelines::describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Failure> {
    NSMutableArray<MTL4FunctionDescriptor*>* const linked = [NSMutableArray new];
    const auto link = [&](MTL4FunctionDescriptor* found) { [linked addObject:found]; };
    return valid({{.holds = !kernel.chain || (!kernel.chain->steps.empty() && kernel.chain->inputs > 1U), .reason = "a chain names a step at least, and each takes a value and a record"}})
        .and_then([&] { return data::outcomes::each(kernel.reachable, [&](const std::string& name) { return function(kernel, {.name = name}).transform(link); }); })
        .and_then([&] { return data::outcomes::each(kernel.chain, [&](const Chain& chain) { return stitched(kernel, chain).transform(link); }); })
        .and_then([&] { return function(kernel, {.name = kernel.name, .constants = kernel.constants}); })
        .transform([&](MTL4FunctionDescriptor* entry) {
            MTL4PipelineOptions* const asked = [MTL4PipelineOptions new];
            asked.shaderReflection = MTL4ShaderReflectionBindingInfo;
            MTL4StaticLinkingDescriptor* const linking = [MTL4StaticLinkingDescriptor new];
            linking.functionDescriptors = linked;
            MTL4ComputePipelineDescriptor* const descriptor = [MTL4ComputePipelineDescriptor new];
            descriptor.label = @(kernel.name.c_str());
            descriptor.options = asked;
            descriptor.computeFunctionDescriptor = entry;
            descriptor.staticLinkingDescriptor = linked.count == 0U ? nil : linking;
            return descriptor;
        });
}

}

#pragma clang assume_nonnull end
