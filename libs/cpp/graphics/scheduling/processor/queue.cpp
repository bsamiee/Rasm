#include "graphics/scheduling/queue.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/emulation/formats.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/emulation/memory/bytes.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/pace.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/textures.h"
#include "metal/objects.hxx"

#include "plans.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::One_of;
using data::outcomes::Overloaded;

namespace graphics::scheduling {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::span<std::byte> bytes;
    std::size_t row{};
    std::size_t slice{};
    std::size_t width{};
    std::size_t height{};
    std::size_t depth{};
};

}

struct Memory::Caches {
    std::mutex lock{};
    std::recursive_mutex gate{};
    Sweep sweep{};
    std::vector<std::shared_ptr<Entry>> entries{};
};

struct Queue::State {
    struct Loaded {
        std::reference_wrapper<const emulation::Kernel> kernel;
        std::reference_wrapper<Timings> timings;
    };

    Memory memory;
    std::vector<id<MTLLibrary>> libraries;
    std::chrono::steady_clock::time_point (*now)() noexcept {std::chrono::steady_clock::now};
    id<MTLComputePipelineState> pipeline{std::make_shared<MTLComputePipelineState>()};
    mutable std::mutex lock{};
    std::map<Kernel, Timings> timings{};
    scheduling_usage usage{};

    auto named(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const emulation::Kernel&> {
        const auto lookup = [name](const id<MTLLibrary>& library [[clang::lifetimebound]]) { return library.object()->kernel(name); };
        auto kernels = libraries | std::views::transform(lookup) | std::views::join;
        return borrowed(kernels.begin(), kernels.end());
    }

    auto known(const Kernel& kernel) [[clang::lifetimebound]] -> std::optional<Timings&> {
        const std::unique_lock held{lock};
        return data::outcomes::find(timings, kernel);
    }

    auto find(const Kernel& kernel) [[clang::lifetimebound]] -> std::expected<Loaded, Failure> {
        const auto code = named(kernel.name);
        const auto held = [&] -> std::expected<Loaded, Failure> {
            const std::unique_lock guard{lock};
            return Loaded{.kernel = *code, .timings = timings.try_emplace(kernel).first->second};
        };
        return kernel.raster                               ? failure(Cause::unsupported, kernel.name + " draws, which needs a GPU")
               : kernel.chain || !kernel.reachable.empty() ? failure(Cause::unsupported, kernel.name + " is linked from parts, which needs a Metal compiler")
               : !code                                     ? failure(Cause::missing, kernel.name + " is no kernel this library was built with, nor one of the libraries it opened")
                                                           : held();
    }

    auto spend(double seconds) -> void {
        const std::unique_lock held{lock};
        usage = {.longest = std::max(usage.longest, seconds), .seconds = usage.seconds + seconds, .peak = std::max(usage.peak, emulation::Bytes::held())};
    }
};

namespace {

class Recorder final : public Schedule {
public:
    Recorder(Queue::State& state [[clang::lifetimebound]], const Submission& submission [[clang::lifetimebound]])
        : state_{state}, submission_{submission} {}

    auto wait() -> std::expected<void, Failure> override { return {}; }

    auto run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> override;
    auto run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> override;

private:
    auto follow(const auto& steps, Portion portion) -> std::expected<void, Failure>;
    auto take(const Pass& pass) -> std::expected<void, Failure>;
    auto take(const Step& step) -> std::expected<void, Failure>;

    Queue::State& state_;
    const Submission& submission_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PACING]

auto workers_of(const scheduling_pace& pace) -> std::uint32_t {
    const auto threads = std::max(std::thread::hardware_concurrency(), 1U);
    return std::clamp(static_cast<std::uint32_t>(std::lround(scheduling_pace_resolve(pace).share * static_cast<float>(threads))), 1U, threads);
}

auto proceeds(std::optional<const std::uint32_t&> cancelled) -> std::expected<void, Failure> {
    return stopped(cancelled) ? failure(Cause::cancelled, "the caller stopped the work") : std::expected<void, Failure>{};
}

// --- [BINDING]

auto bytes_of(const Range& range) -> std::span<std::byte> {
    const auto whole = borrowed(static_cast<std::byte*>(range.buffer.contents), range.buffer.length);
    const auto left = whole.subspan(std::min(range.offset, whole.size()));
    return left.first(range.length > 0U ? std::min(range.length, left.size()) : left.size());
}

auto counts_of(const MTLSize& size) -> std::array<std::uint32_t, 3U> {
    return {static_cast<std::uint32_t>(size.width), static_cast<std::uint32_t>(size.height), static_cast<std::uint32_t>(size.depth)};
}

auto dispatched_counts(const Pass& pass) -> std::expected<std::array<std::uint32_t, 3U>, Failure> {
    auto grid = counts_of(pass.grid);
    const auto read = [&](const Range& counted) {
        const auto stored = std::as_writable_bytes(std::span{grid});
        const auto source = bytes_of(counted);
        return valid({{.holds = source.size() >= stored.size(), .reason = "the indirect grid falls outside its buffer"}}).transform([&] {
            std::ranges::copy(source.first(stored.size()), stored.begin());
        });
    };
    return each(pass.counted, read).transform([&] { return grid; });
}

auto work_of(const Pass& pass, const std::array<std::uint32_t, 3>& grid) -> double { return std::ranges::fold_left(grid, pass.weight > 0.0 ? pass.weight : 1.0, std::multiplies<double>{}); }

auto passes_of(std::span<const Step> steps) {
    return steps | std::views::transform([](const Step& step [[clang::lifetimebound]]) static { return data::outcomes::alternative<Pass>(step); }) | std::views::join;
}

auto bound(const Pass& pass, const emulation::Kernel& kernel, const std::array<std::uint32_t, 3>& counts, std::vector<Argument>& arguments) -> std::expected<emulation::Bindings, Failure> {
    emulation::Bindings bindings{};
    const auto size = dispatch_size(pass.unit, counts, pass.group.transform(counts_of), kernel);
    bindings.group = size.group;
    bindings.grid = size.grid;
    bindings.origin = counts_of(pass.origin);
    const auto bind = [&](Argument& argument) {
        auto& slot = bindings.buffers[argument.slot];
        return argument.value.visit<std::expected<void, Failure>>(Overloaded{
            [&](const Range& range) {
                slot = bytes_of(range).data();
                return std::expected<void, Failure>{};
            },
            [&](std::vector<std::byte>& record) {
                slot = record.data();
                return std::expected<void, Failure>{};
            },
            [&](const id<MTLAccelerationStructure>&) -> std::expected<void, Failure> {
                return failure(Cause::unsupported, pass.kernel.name + " traces rays through an acceleration structure, which needs a GPU");
            }
        });
    };
    return valid({{.holds = pass.textures.size() <= bindings.textures.size(), .cause = Cause::unsupported, .reason = "the processor has too few texture slots"},
                     {.holds = std::ranges::all_of(arguments, [&](const Argument& argument) { return argument.slot < bindings.buffers.size(); }), .reason = "no such processor buffer slot"},
                     {.holds = std::ranges::all_of(pass.memory, [&](const Group_memory& memory) { return memory.slot < bindings.memory.size(); }), .reason = "no such processor memory slot"},
                     {.holds = std::ranges::all_of(pass.kernel.constants, [&](const Constant& constant) { return constant.index < bindings.constants.size(); }), .reason = "no such processor constant"}})
        .and_then([&] { return each(arguments, bind); })
        .transform([&] {
            std::ranges::for_each(pass.memory, [&](const Group_memory& memory) { bindings.memory[memory.slot] = memory.bytes; });
            std::ranges::for_each(pass.kernel.constants, [&](const Constant& constant) { bindings.state(constant.index, constant.value); });
            std::ranges::transform(pass.textures, bindings.textures.begin(), [](const auto& texture) static { return texture != nil ? &texture.object()->image() : nullptr; });
            return bindings;
        });
}

// --- [TRANSFERS]

auto rows_of(const id<MTLTexture>& texture) -> Rows {
    const auto& texels = *texture.object();
    const auto held = texels.occupied();
    const auto& level = *texels.image().level;
    return {.bytes = borrowed(static_cast<std::byte*>(level.first), held.length), .row = held.row, .slice = level.slice, .width = held.width, .height = level.height, .depth = level.depth};
}

auto copied(const Rows& from, const Rows& into) -> void {
    const auto& shape = from.height > 0U ? from : into;
    const auto slice = [&](const Rows& rows) { return rows.slice > 0U ? rows.slice : rows.row * shape.height; };
    std::ranges::for_each(std::views::indices(shape.depth), [&](std::size_t z) {
        std::ranges::for_each(std::views::indices(shape.height),
            [&](std::size_t y) { std::ranges::copy(from.bytes.subspan(z * slice(from) + y * from.row, shape.width), into.bytes.subspan(z * slice(into) + y * into.row).begin()); });
    });
}

auto copied(const Copy& copy) -> void {
    const auto rows = Overloaded{[](const id<MTLTexture>& texture) static { return rows_of(texture); }, [](const Range& range) static { return Rows{.bytes = bytes_of(range), .row = range.stride}; }};
    const auto from = copy.from.visit<Rows>(rows);
    const auto into = copy.into.visit<Rows>(rows);
    from.height + into.height > 0U ? copied(from, into) : void(std::ranges::copy(from.bytes.first(std::min(from.bytes.size(), into.bytes.size())), into.bytes.begin()));
}

}

// --- [KERNELS]

auto Kernel::operator<(const Kernel& other) const -> bool { return compare(other) < 0; }

// --- [CACHES]

Memory::Registration::Registration(const Memory& memory, Cache cache)
    : caches_{memory.caches}, entry_{std::make_shared<Entry>(cache)} {
    std::ranges::for_each(borrowed(caches_.get()), [&](Caches& list) {
        const std::unique_lock held{list.lock};
        list.entries.push_back(entry_);
    });
}

Memory::Registration::~Registration() {
    std::ranges::for_each(borrowed(caches_.get()), [&](Caches& list) {
        const std::unique_lock held{list.lock};
        std::erase(list.entries, entry_);
    });
    const std::unique_lock held{entry_->lock};
    entry_->cache.context = nullptr;
}

auto Memory::trim() const -> void {
    std::ranges::for_each(borrowed(caches.get()), [](Caches& list) static {
        const auto entries = [&] {
            const std::unique_lock held{list.lock};
            return list.entries;
        }();
        const std::unique_lock sweeping{list.gate};
        list.sweep.run([&] {
            std::ranges::for_each(entries, [](const std::shared_ptr<Entry>& entry) static {
                const std::unique_lock held{entry->lock};
                entry->trim();
            });
        });
    });
}

// --- [QUEUE]

auto Queue::open(id<MTL4CommandQueue>, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure> {
    const auto processor = MTLDevice::shared();
    const auto open = [&](const scheduling_shaders& shaders) { return library_of(processor, shaders); };
    return data::outcomes::traverse(opening.shaders, open).transform([&](const std::vector<id<MTLLibrary>>& opened) {
        std::vector<id<MTLLibrary>> libraries{std::make_shared<MTLLibrary>()};
        libraries.append_range(opened);
        libraries.append_range(opening.libraries);
        const Memory memory{.device = processor, .host = opening.memory, .caches = std::make_shared<Memory::Caches>()};
        return std::make_shared<Queue>(std::make_shared<State>(memory, std::move(libraries)), opening.limit(memory.device));
    });
}

auto Queue::device() const -> id<MTLDevice> { return state_->memory.device; }

auto Queue::memory() const -> Memory { return state_->memory; }

auto Queue::usage() const -> scheduling_usage {
    const std::unique_lock held{state_->lock};
    return state_->usage;
}

auto Queue::library(const std::string& function) const -> id<MTLLibrary> _Nullable {
    const auto found = std::ranges::find_if(state_->libraries, [&](const id<MTLLibrary>& library) { return library.object()->kernel(function).has_value(); });
    return found != state_->libraries.end() ? *found : id<MTLLibrary>{};
}

auto Queue::begin(std::span<const Kernel> kernels) const -> void {
    const std::unique_lock guard{state_->lock};
    std::ranges::for_each(kernels, [&](const Kernel& kernel) { state_->timings.try_emplace(kernel); });
}

auto Queue::built(const Kernel& kernel) const -> std::optional<Built> { return library(kernel.name) != nullptr ? std::optional{Built{}} : std::nullopt; }

auto Queue::prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled) const -> std::expected<void, Failure> {
    return each(kernels, [&](const Kernel& kernel) { return proceeds(cancelled).and_then([&] { return state_->find(kernel); }).transform([](const auto&) static {}); });
}

auto Queue::pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure> {
    return state_->find(kernel).transform([this](const auto&) { return state_->pipeline; });
}

auto Queue::demand(std::span<const Step> steps) const -> std::expected<Demand, Failure> {
    const auto add = [&](Demand held, const Pass& pass) {
        return dispatched_counts(pass).transform([&](const auto& counts) {
            const auto cost = state_->known(pass.kernel).transform([&](Timings& known) { return known.timing(pass.workload)->read(); }).value_or(scheduling_cost{});
            const auto work = [&] {
                const auto size = dispatch_size(pass.unit, counts, pass.group.transform(counts_of), state_->named(pass.kernel.name));
                return work_of(pass, size.grid);
            };
            const auto seconds = known(cost) ? scheduling_cost_estimate(cost, work()) : 0.0;
            return Demand{.seconds = held.seconds + seconds, .indivisible = std::max(held.indivisible, seconds), .unmeasured = held.unmeasured + (known(cost) ? 0U : 1U)};
        });
    };
    return data::outcomes::fold(passes_of(steps), Demand{}, add);
}

auto Queue::prepare(std::span<const Step> steps, const Submission& submission) const -> std::expected<Demand, Failure> {
    return each(passes_of(steps), [&](const Pass& pass) { return prepare(std::span{&pass.kernel, 1UZ}, borrowed(submission.cancelled)); }).and_then([&] { return demand(steps); });
}

auto Queue::encode(std::span<const Step> steps, scheduling_commands&, std::shared_ptr<const void>) const -> Lent {
    auto passes = passes_of(steps);
    const auto missing = std::ranges::find_if(passes, [this](const Pass& pass) { return library(pass.kernel.name) == nullptr; });
    return {
        .outcome = failure(
            Cause::unsupported, missing == passes.end() ? "work written into a command buffer needs a GPU" : (*missing).kernel.name + " has no processor kernel and a command buffer needs a GPU")
    };
}

auto Queue::encode(std::span<const Operation>, scheduling_commands& commands) const -> Lent { return encode(std::span<const Step>{}, commands); }

// --- [SCHEDULE]

namespace {

auto Recorder::run(std::span<const Pass> passes, Portion portion) -> std::expected<void, Failure> { return follow(passes, portion); }

auto Recorder::run(std::span<const Step> steps, Portion portion) -> std::expected<void, Failure> { return follow(steps, portion); }

auto Recorder::follow(const auto& steps, Portion portion) -> std::expected<void, Failure> {
    return each(steps, [&](const auto& step) { return proceeds(borrowed(submission_.cancelled)).and_then([&] { return take(step); }); }).transform([&] {
        std::ranges::for_each(borrowed(submission_.share), [&](double& into) { std::atomic_ref{into}.store(portion.last, std::memory_order_relaxed); });
    });
}

auto Recorder::take(const Pass& pass) -> std::expected<void, Failure> {
    const auto dispatched = [&](const emulation::Kernel& kernel, Timings& known, const emulation::Bindings& bindings) -> std::expected<void, Failure> {
        const auto work = work_of(pass, bindings.grid);
        const auto workers = workers_of(submission_.pace);
        const auto start = state_.now();
        auto result = emulation::dispatch(kernel, bindings, workers);
        const auto elapsed = std::chrono::duration<double>{state_.now() - start}.count();
        state_.spend(elapsed);
        return std::move(result)
            .transform([&] {
                const auto whole = elapsed * workers / std::max(std::thread::hardware_concurrency(), 1U);
                known.timing(pass.workload)->update(false, [&](const scheduling_cost& prior) { return scheduling_cost_observe(prior, work, whole); });
            })
            .transform_error([](std::string reason) static { return Failure{.cause = Cause::failed, .message = std::move(reason)}; });
    };
    return dispatched_counts(pass).and_then([&](const auto& counts) {
        const auto run = [&](const Queue::State::Loaded& found) {
            auto arguments = pass.arguments;
            return bound(pass, found.kernel, counts, arguments).and_then([&](const emulation::Bindings& bindings) { return dispatched(found.kernel, found.timings, bindings); });
        };
        return std::ranges::contains(counts, 0U) ? std::expected<void, Failure>{} : state_.find(pass.kernel).and_then(run);
    });
}

auto Recorder::take(const Step& step) -> std::expected<void, Failure> {
    return step.visit<std::expected<void, Failure>>(Overloaded{
        [&](const Pass& pass) { return take(pass); },
        [](const Fill& fill) static {
            std::ranges::fill(bytes_of(fill.range), std::byte{fill.value});
            return std::expected<void, Failure>{};
        },
        [](const Copy& copy) static {
            copied(copy);
            return std::expected<void, Failure>{};
        },
        [](const One_of<Command, Framework, Mapping, Drawing> auto&) static -> std::expected<void, Failure> {
            return failure(Cause::unsupported, "a step that draws or encodes commands itself needs a GPU");
        }
    });
}

}

auto Queue::perform(const std::function<std::expected<void, Failure>(Schedule&)>& record, const Submission& submission) const -> std::expected<void, Failure> {
    const auto state = state_;
    Recorder recorder{*state, submission};
    return contain([&] { return std::invoke(record, recorder); });
}

// --- [LIBRARIES]

auto library_of(id<MTLDevice>, const scheduling_shaders& shaders) -> std::expected<id<MTLLibrary>, Failure> {
    const auto open = [](std::string_view path) static {
        return emulation::kernels_in(std::u8string{std::from_range, path})
            .transform([](std::shared_ptr<const emulation::Kernel_list> kernels) static { return id<MTLLibrary>{std::make_shared<MTLLibrary>(std::move(kernels))}; })
            .transform_error([](std::string reason) static { return Failure{.cause = Cause::missing, .message = std::move(reason)}; });
    };
    return borrowed(shaders.path).transform([&](const char& first) { return open(&first); }).value_or(failure(Cause::unsupported, "a processor opens a library of kernels from a file"));
}

// --- [RESOURCES]

auto Mapping::open(const Memory&, const Shape&, std::span<const scheduling_region>) -> std::expected<Mapping, Failure> { return failure(Cause::unsupported, "A placement sparse texture needs a GPU"); }

auto Mapping::pages_of(id<MTLAllocation>) -> id<MTLHeap> _Nullable { return nil; }

auto texture(const Memory& memory, const Shape& shape, MTLResourceOptions) -> std::expected<id<MTLTexture>, Failure> {
    const auto type = shape.texture_type();
    const auto slices = [&] {
        switch (type) {
        case MTLTextureType1D:
        case MTLTextureType2D:
            return 1UZ;
        case MTLTextureType2DArray:
            return shape.slices;
        case MTLTextureType3D:
            return shape.extent.depth;
        }
    }();
    const auto made = [&](const emulation::Texel_layout& layout) -> std::expected<id<MTLTexture>, Failure> {
        const emulation::Raster_shape raster{
            .scalar = layout.scalar,
            .volume = type == MTLTextureType3D,
            .lanes = layout.lanes,
            .width = static_cast<std::uint32_t>(shape.extent.width),
            .height = static_cast<std::uint32_t>(shape.extent.height),
            .depth = static_cast<std::uint32_t>(std::max(slices, 1UZ)),
            .levels = static_cast<std::uint32_t>(shape.levels)
        };
        const auto stored = [&] {
            const auto kept = std::make_shared<const emulation::Raster>(raster);
            const auto levels = kept->levels();
            const auto& [first, row, slice, width, height, depth] = levels.front();
            const shading_texture_memory stated{
                .first = first,
                .row = row,
                .slice = slice,
                .width = width,
                .height = height,
                .depth = raster.volume ? depth : 0U,
                .pictures = type == MTLTextureType2DArray ? depth : 0U,
                .lanes = layout.lanes,
                .scalar = static_cast<shading_texture_scalar>(layout.scalar)
            };
            return id<MTLTexture>{registered(std::make_shared<MTLTexture>(stated, std::vector{std::from_range, levels}, kept))};
        };
        return memory.allocate<id<MTLTexture>>(raster.bytes(), stored);
    };
    const auto number = static_cast<std::uint32_t>(shape.format);
    const auto layout = emulation::layout_of(number);
    return layout ? made(*layout) : failure(Cause::unsupported, std::format("pixel format {} has no layout on a processor", number));
}

auto buffer(const Memory& memory, std::size_t length, MTLResourceOptions) -> std::expected<id<MTLBuffer>, Failure> {
    const auto bytes = std::max(length, minimum_buffer_length);
    return memory.allocate<id<MTLBuffer>>(bytes, [&] { return id<MTLBuffer>{std::make_shared<MTLBuffer>(bytes)}; }, bytes <= memory.device.maxBufferLength);
}

auto texture_of(id<MTLResource> _Nullable resource) -> id<MTLTexture> _Nullable { return std::dynamic_pointer_cast<MTLTexture>(resource.object()); }

auto buffer_of(id<MTLResource> _Nullable resource) -> id<MTLBuffer> _Nullable { return std::dynamic_pointer_cast<MTLBuffer>(resource.object()); }

auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool {
    return first != nil && second != nil && first.object()->occupied().overlaps(second.object()->occupied());
}

auto view_of(id<MTLTexture> whole, std::uint32_t level, std::uint32_t plane) -> id<MTLTexture> _Nullable {
    const auto& texture = whole.object();
    return texture
               ? id<MTLTexture>{texture->view(
                     level != 0U ? level - 1U : 0U, level != 0U ? 1U : whole.mipmapLevelCount, plane != 0U ? std::optional<std::size_t>{plane - 1U} : std::nullopt, MTLTextureSwizzleChannelsDefault)}
               : id<MTLTexture>{};
}

auto Transients::open(const Memory& memory, std::span<const Transient> requests) -> std::expected<Transients, Failure> {
    const auto placed = [&](const Transient& request) {
        const auto resource = [](const auto& made) static { return id<MTLResource>{made}; };
        return request.content.visit<std::expected<id<MTLResource>, Failure>>(Overloaded{
            [&](const Shape& shape) { return scheduling::texture(memory, shape).transform(resource); }, [&](std::size_t bytes) { return scheduling::buffer(memory, bytes).transform(resource); }
        });
    };
    return data::outcomes::traverse(requests, placed).transform([](std::vector<id<MTLResource>> resources) static {
        const auto bytes = std::ranges::fold_left(resources, std::uint64_t{}, [](std::uint64_t held, const id<MTLResource>& resource) static { return held + resource.allocatedSize; });
        return Transients{.resources = std::move(resources), .bytes = bytes};
    });
}

}

#pragma clang assume_nonnull end
