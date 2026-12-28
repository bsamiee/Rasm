#include <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <thread>
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/emulation/formats.hpp"
#include "graphics/emulation/kernel.hpp"
#include "graphics/emulation/raster.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::byte* first;
    std::size_t row;
    std::size_t slice;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PACING]

auto workers_of(const scheduling_pace& pace) -> std::uint32_t {
    const auto share = pace.share > 0.0F ? std::min(pace.share, 1.0F) : scheduling_pace_shared.share;
    const auto threads = std::max(std::thread::hardware_concurrency(), 1U);
    return std::clamp(static_cast<std::uint32_t>(std::lround(share * static_cast<float>(threads))), 1U, threads);
}

// --- [BINDING]

auto address_of(const Range& range) -> std::byte* {
#pragma clang unsafe_buffer_usage begin
    return static_cast<std::byte*>(range.buffer.contents) + range.offset;
#pragma clang unsafe_buffer_usage end
}

auto counts_of(const MTLSize& size) -> std::array<std::uint32_t, 3U> {
    return {static_cast<std::uint32_t>(size.width), static_cast<std::uint32_t>(size.height), static_cast<std::uint32_t>(size.depth)};
}

auto grid_of(const Pass& pass, const std::array<std::uint32_t, 3U>& group) -> std::array<std::uint32_t, 3U> {
    const auto counted = [&](const Counted_grid& stated) {
        std::array<std::uint32_t, 3U> grid{};
        std::memcpy(grid.data(), address_of(stated.arguments), sizeof(grid));
        std::ranges::transform(grid, group, grid.begin(), [&](std::uint32_t count, std::uint32_t threads) { return stated.groups ? count * threads : count; });
        return grid;
    };
    return pass.counted.transform(counted).value_or(counts_of(pass.grid));
}

auto work_of(const Pass& pass) -> double {
    const auto grid = pass.counted ? grid_of(pass, pass.group.transform(counts_of).value_or(std::array{1U, 1U, 1U})) : counts_of(pass.grid);
    return std::ranges::fold_left(grid, pass.weight, std::multiplies<double>{});
}

auto bound(const Pass& pass, std::vector<Argument>& arguments) -> emulation::Bindings {
    emulation::Bindings bindings{};
    bindings.group = pass.group.transform(counts_of).value_or(std::array{1U, 1U, 1U});
    bindings.grid = grid_of(pass, bindings.group);
    bindings.origin = counts_of(pass.origin);
    bindings.memory.front() = pass.scratch;
    std::ranges::transform(pass.textures, bindings.textures.begin(), [](const id<MTLTexture>& texture) static { return texture != nil ? &texture.object()->image() : nullptr; });
    std::ranges::for_each(arguments, [&](Argument& argument) {
        bindings.buffers[argument.slot] = argument.value.visit<void*>(data::outcomes::Overloaded{
            [](const Range& range) static -> void* { return address_of(range); },
            [](std::vector<std::byte>& record) static -> void* { return record.data(); },
            [](const id<MTLAccelerationStructure>&) static -> void* { return nullptr; }
        });
    });
    std::ranges::for_each(pass.memory, [&](const Group_memory& memory) { bindings.memory[memory.slot] = memory.bytes; });
    std::ranges::for_each(pass.kernel.constants, [&](const Constant& constant) { bindings.state(constant.index, constant.value); });
    return bindings;
}

auto accepted(const Pass& pass) -> std::expected<void, Failure> {
    const bool traced = std::ranges::any_of(pass.arguments, [](const Argument& argument) static { return std::holds_alternative<id<MTLAccelerationStructure>>(argument.value); });
    return traced ? failure(Cause::unsupported, pass.kernel.name + " traces rays through an acceleration structure, which needs a GPU")
           : pass.textures.size() > emulation::Bindings::texture_slots
               ? failure(Cause::unsupported, std::format("{} binds {} textures, and a processor takes {}", pass.kernel.name, pass.textures.size(), emulation::Bindings::texture_slots))
               : std::expected<void, Failure>{};
}

// --- [TRANSFERS]

auto rows_of(const id<MTLTexture>& texture) -> Rows {
    const auto& level = *texture.object()->image().level;
    return {.first = static_cast<std::byte*>(level.first), .row = level.row, .slice = level.slice};
}

auto copied(const Copy& copy) -> void {
    const auto extent_of = [](const auto& held) {
        return held.template visit<const MTLTexture*>(data::outcomes::Overloaded{
            [](const id<MTLTexture>& texture) static -> const MTLTexture* { return texture.object().get(); }, [](const Range&) static -> const MTLTexture* { return nullptr; }
        });
    };
    const auto* const from = extent_of(copy.from);
    const auto* const texture = from != nullptr ? from : extent_of(copy.into);
    const auto placed = [&](const std::variant<id<MTLTexture>, Range>& held) {
        return held.visit<Rows>(
            data::outcomes::Overloaded{rows_of, [&](const Range& range) { return Rows{.first = address_of(range), .row = range.stride, .slice = range.stride * texture->height()}; }});
    };
    const auto images = [&] {
        const auto source = placed(copy.from);
        const auto target = placed(copy.into);
        const auto width = texture->occupied().width;
        std::ranges::for_each(std::views::indices(texture->image().level->depth), [&](std::size_t slice) {
            std::ranges::for_each(std::views::indices(texture->height()), [&](std::size_t row) {
#pragma clang unsafe_buffer_usage begin
                std::memcpy(target.first + slice * target.slice + row * target.row, source.first + slice * source.slice + row * source.row, width);
#pragma clang unsafe_buffer_usage end
            });
        });
    };
    const auto buffers = [&] {
        const auto& into = std::get<Range>(copy.into);
        std::memcpy(address_of(into), address_of(std::get<Range>(copy.from)), into.length);
    };
    texture != nullptr ? images() : buffers();
}

}

// --- [KERNELS]

auto Kernel::operator<(const Kernel& other) const -> bool {
    const auto key = [](const Kernel& kernel) static { return std::tie(kernel.name, kernel.constants, kernel.reachable, kernel.chain, kernel.raster); };
    return key(*this) < key(other);
}

struct Pipelines::Compilation {
    std::mutex lock{};
    std::map<Kernel, Pipeline> made{};
};

Pipeline::Pipeline(Pipeline_state compiled, std::optional<std::chrono::duration<double>> built)
    : state_{std::move(compiled)}, built_{built} {}

Pipelines::Pipelines(
    id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<Archive> archives, std::optional<std::uint64_t> layout, std::function<std::chrono::steady_clock::time_point()> now)
    : compiler_{std::move(compiler)}, folder_{std::move(folder)}, archives_{std::move(archives)}, layout_{layout}, now_{std::move(now)}, compilation_{std::make_shared<Compilation>()} {}

auto Pipelines::open(id<MTLDevice>, std::filesystem::path archives, std::optional<std::uint64_t> layout, std::function<std::chrono::steady_clock::time_point()> now)
    -> std::expected<std::unique_ptr<Pipelines>, Failure> {
    return std::unique_ptr<Pipelines>{new Pipelines{nil, std::move(archives), {}, layout, std::move(now)}};
}

auto Pipelines::device() const -> id<MTLDevice> { return shared_device(); }

auto Pipelines::library(const std::string& name) const -> id<MTLLibrary> _Nullable {
    static const id<MTLLibrary> own{std::make_shared<MTLLibrary>()};
    return emulation::kernel_named(name) != nullptr ? own : id<MTLLibrary>{};
}

auto Pipelines::known(const Kernel& kernel) const -> std::optional<const Pipeline&> {
    const std::unique_lock held{compilation_->lock};
    const auto found = compilation_->made.find(kernel);
    return found != compilation_->made.end() ? std::optional<const Pipeline&>{found->second} : std::nullopt;
}

auto Pipelines::find(const Kernel& kernel) -> std::expected<std::reference_wrapper<const Pipeline>, Failure> {
    const auto* const named = emulation::kernel_named(kernel.name);
    const auto held = [&] {
        const std::unique_lock guard{compilation_->lock};
        return std::cref(compilation_->made.try_emplace(kernel, id<MTLComputePipelineState>{std::make_shared<MTLComputePipelineState>(*named)}).first->second);
    };
    return kernel.raster                               ? failure(Cause::unsupported, kernel.name + " draws, which needs a GPU")
           : kernel.chain || !kernel.reachable.empty() ? failure(Cause::unsupported, kernel.name + " is linked from parts, which needs a Metal compiler")
           : named == nullptr                          ? failure(Cause::missing, kernel.name + " is no kernel this library was built with")
                                                       : std::expected<std::reference_wrapper<const Pipeline>, Failure>{held()};
}

auto Pipelines::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) -> std::expected<void, Failure> {
    return data::outcomes::each(kernels, [&](const Kernel& kernel) {
        return stopped(cancelled) ? std::expected<void, Failure>{failure(Cause::cancelled, "the caller stopped the preparation")} : find(kernel).transform([](const Pipeline&) static {});
    });
}

// --- [QUEUE]

Machine::Machine(std::unique_ptr<Pipelines> pipelines)
    : pipelines_{std::move(pipelines)} {}

auto Machine::usage() const -> scheduling_usage {
    const std::unique_lock held{state_mutex_};
    return usage_;
}

struct Queue::Lending {};

auto Queue::open(id<MTL4CommandQueue> queue, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure> {
    return Pipelines::open(shared_device(), opening.archives, opening.layout).transform([&](std::unique_ptr<Pipelines> pipelines) {
        return std::shared_ptr<Queue>{new Queue{std::move(queue), std::unique_ptr<Machine>{new Machine{std::move(pipelines)}}, opening.memory, nullptr}};
    });
}

auto Queue::add(const scheduling_shaders&) const -> std::expected<id<MTLLibrary>, Failure> {
    return failure(Cause::unsupported, "a processor runs the shaders its library was built with, and takes no others");
}

auto Queue::begin(std::span<const Kernel> kernels) const -> void { static_cast<void>(prepare(kernels)); }

auto Queue::built(const Kernel& kernel) const -> std::optional<Built> {
    return machine_->pipelines().known(kernel).transform([](const Pipeline& pipeline) static { return Built{.state = pipeline.state(), .took = pipeline.built()}; });
}

auto Queue::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) const -> std::expected<void, Failure> { return machine_->pipelines().prepare(kernels, cancelled); }

auto Queue::pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure> {
    return machine_->pipelines().find(kernel).transform([](const Pipeline& pipeline) static { return pipeline.state(); });
}

auto Queue::demand(std::span<const Step> steps) const -> std::expected<Demand, Failure> {
    const auto add = [&](Demand held, const Pass& pass) {
        const auto cost = machine_->pipelines().known(pass.kernel).transform([&](const Pipeline& pipeline) { return pipeline.cost(pass.workload); }).value_or(Cost{});
        const auto seconds = cost.known() ? cost.estimate(work_of(pass)) : 0.0;
        held.seconds += seconds;
        held.indivisible = std::max(held.indivisible, seconds);
        held.unmeasured += cost.known() ? 0U : 1U;
        return held;
    };
    const auto passes = steps
                        | std::views::filter([](const Step& step) static { return std::holds_alternative<Pass>(step); })
                        | std::views::transform([](const Step& step) static -> const Pass& { return std::get<Pass>(step); });
    return std::ranges::fold_left(passes, Demand{}, add);
}

auto Queue::prepare(std::span<const Step> steps, const Submission& submission) const -> std::expected<Demand, Failure> {
    const auto compile = [&](const Step& step) {
        const auto* const pass = std::get_if<Pass>(&step);
        return pass != nullptr ? prepare(std::span{&pass->kernel, 1UZ}, data::outcomes::borrowed(submission.cancelled)) : std::expected<void, Failure>{};
    };
    return data::outcomes::each(steps, compile).and_then([&] { return demand(steps); });
}

auto Queue::encode(std::span<const Step>, id<NSObject>, scheduling_pace) const -> std::expected<id<NSObject> _Nullable, Failure> {
    return failure(Cause::unsupported, "work written into a command buffer needs a GPU");
}

// --- [SCHEDULE]

Schedule::Schedule(Machine& machine, id<MTL4CommandQueue> queue, scheduling_pace pace, id<NSObject> _Nullable backing, Timeline timeline, std::optional<std::uint64_t> memory)
    : machine_{machine},
      queue_{std::move(queue)},
      clock_{std::make_shared<scheduling_clock>()},
      backing_{std::move(backing)},
      timeline_{timeline},
      memory_{memory.value_or(shared_device().recommendedMaxWorkingSetSize)},
      pace_{pace} {}

Schedule::~Schedule() = default;

auto Schedule::Release::operator()(Machine* machine) const noexcept -> void { static_cast<void>(machine); }

auto Schedule::proceeds() const -> std::expected<void, Failure> {
    return stopped(data::outcomes::borrowed(timeline_.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{};
}

auto Schedule::report(double share) -> void {
    std::ranges::for_each(data::outcomes::borrowed(timeline_.share), [&](double& into) { std::atomic_ref{into}.store(share, std::memory_order_relaxed); });
}

auto Schedule::encode(const Pass& pass) -> std::expected<void, Failure> {
    const auto dispatched = [&](const Pipeline& pipeline) -> std::expected<void, Failure> {
        const auto workers = workers_of(pace_);
        auto arguments = pass.arguments;
        const auto bindings = bound(pass, arguments);
        const auto work = work_of(pass);
        const auto start = std::chrono::steady_clock::now();
        const bool ended = work > 0.0 ? emulation::dispatch(pipeline.state().object()->kernel, bindings, workers) : true;
        const auto elapsed = std::chrono::duration<double>{std::chrono::steady_clock::now() - start}.count();
        const auto whole = elapsed * workers / std::max(std::thread::hardware_concurrency(), 1U);
        std::ranges::for_each(work > 0.0 ? std::optional{pipeline.timing(pass.workload)} : std::nullopt,
            [&](const std::shared_ptr<Timing>& timing) { timing->update(false, [&](const Cost& prior) { return prior.observed(work, whole); }); });
        const std::unique_lock held{machine_.state_mutex_};
        auto& usage = machine_.usage_;
        usage = {.longest = std::max(usage.longest, elapsed), .seconds = usage.seconds + elapsed, .peak = std::max(usage.peak, emulation::Bytes::held())};
        return ended ? std::expected<void, Failure>{} : failure(Cause::failed, pass.kernel.name + " ends some threads of a group while the others wait at its threadgroup_barrier");
    };
    return proceeds().and_then([&] { return accepted(pass); }).and_then([&] { return machine_.pipelines_->find(pass.kernel); }).and_then(dispatched);
}

auto Schedule::encode(const Step& step) -> std::expected<void, Failure> {
    const auto refused = [](const data::outcomes::One_of<Command, Framework, Mapping, Drawing> auto&) static -> std::expected<void, Failure> {
        return failure(Cause::unsupported, "a step that draws or encodes commands itself needs a GPU");
    };
    return step.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
        [&](const Pass& pass) { return encode(pass); },
        [&](const Fill& fill) {
            return proceeds().transform([&] { std::memset(address_of(fill.range), fill.value, fill.range.length > 0U ? fill.range.length : fill.range.buffer.length - fill.range.offset); });
        },
        [&](const Copy& copy) { return proceeds().transform([&] { copied(copy); }); },
        refused
    });
}

auto Schedule::run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> {
    return data::outcomes::each(passes, [&](const Pass& pass) { return encode(pass); }).transform([&] { report(portion.last); });
}

auto Schedule::run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> {
    return data::outcomes::each(steps, [&](const Step& step) { return encode(step); }).transform([&] { report(portion.last); });
}

auto Schedule::wait() -> std::expected<void, Failure> { return {}; }

auto Schedule::finish(std::expected<void, Failure> recorded) -> std::expected<void, Failure> { return recorded; }

// --- [RESOURCES]

auto Memory::room(std::uint64_t bytes) const -> std::uint64_t { return host.room != nullptr ? host.room(host.context, bytes) : emulation::available_memory(); }

auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool {
    return first != nil && second != nil && first.object()->occupied().overlaps(second.object()->occupied());
}

auto texture(const Memory& memory, const Shape& shape, MTLResourceOptions options) -> std::expected<id<MTLTexture>, Failure> {
    static_cast<void>(options);
    const auto type = shape.type.value_or(shape.extent.depth > 1U ? MTLTextureType3D : shape.slices > 0U ? MTLTextureType2DArray : MTLTextureType2D);
    const auto slices = static_cast<std::uint32_t>(std::max(type == MTLTextureType3D ? shape.extent.depth : shape.slices, 1UZ));
    const auto made = [&](const emulation::Texel_layout& layout) -> std::expected<id<MTLTexture>, Failure> {
        const emulation::Raster_shape raster{
            .scalar = layout.scalar,
            .lanes = layout.lanes,
            .width = static_cast<std::uint32_t>(shape.extent.width),
            .height = static_cast<std::uint32_t>(shape.extent.height),
            .depth = slices,
            .levels = static_cast<std::uint32_t>(shape.levels),
            .volume = type == MTLTextureType3D
        };
        const auto bytes = raster.bytes();
        const auto stored = [&] {
            const auto kept = std::make_shared<const emulation::Raster>(raster);
            const auto levels = kept->levels();
            const auto& [first, row, slice, width, height, depth] = levels.front();
            const texture_memory stated{
                .first = first,
                .row = row,
                .slice = slice,
                .width = width,
                .height = height,
                .depth = type == MTLTextureType3D ? depth : 0U,
                .pictures = type == MTLTextureType2DArray ? depth : 0U,
                .lanes = layout.lanes,
                .scalar = static_cast<texture_scalar>(layout.scalar)
            };
            return id<MTLTexture>{registered(std::make_shared<MTLTexture>(stated, std::vector{std::from_range, levels}, kept))};
        };
        return bytes > 0U && bytes <= memory.room(bytes) ? std::expected<id<MTLTexture>, Failure>{stored()} : failure(Cause::out_of_memory, std::format("{} bytes do not fit in memory", bytes));
    };
    return emulation::layout_of(static_cast<std::uint32_t>(shape.format))
        .transform(made)
        .value_or(failure(Cause::unsupported, std::format("pixel format {} has no layout on a processor", static_cast<std::uint32_t>(shape.format))));
}

auto buffer(const Memory& memory, std::size_t length, MTLResourceOptions options) -> std::expected<id<MTLBuffer>, Failure> {
    static_cast<void>(options);
    const auto bytes = std::max(length, sizeof(std::max_align_t));
    return bytes <= memory.room(bytes) ? std::expected<id<MTLBuffer>, Failure>{std::make_shared<MTLBuffer>(bytes)} : failure(Cause::out_of_memory, std::format("{} bytes do not fit in memory", bytes));
}

auto buffer(const Memory& memory, std::span<const std::byte> contents) -> std::expected<id<MTLBuffer>, Failure> {
    return buffer(memory, contents.size(), MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(contents, static_cast<std::byte*>(made.contents));
#pragma clang unsafe_buffer_usage end
        return made;
    });
}

auto Transients::open(const Memory& memory, std::span<const Transient> requests) -> std::expected<Transients, Failure> {
    const auto placed = [&](const Transient& request) {
        const auto resource = [](const auto& made) static { return id<MTLResource>{made}; };
        return request.content.visit<std::expected<id<MTLResource>, Failure>>(data::outcomes::Overloaded{
            [&](const Shape& shape) { return scheduling::texture(memory, shape).transform(resource); }, [&](std::size_t bytes) { return scheduling::buffer(memory, bytes).transform(resource); }
        });
    };
    return data::outcomes::traverse(requests, placed).transform([](std::vector<id<MTLResource>> resources) static { return Transients{.heap = nil, .resources = std::move(resources)}; });
}

}

#pragma clang assume_nonnull end
