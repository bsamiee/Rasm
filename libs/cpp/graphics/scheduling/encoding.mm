#include "encoding.hpp"

#import <IOSurface/IOSurfaceObjC.h>

#include <array>
#include <cmath>
#include <format>
#include <limits>
#include <numeric>

#include "data/outcomes/traversal.hpp"
#include "graphics/shading/kernel.h"
#include "transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto constant_bytes = 1UZ << 18U;
constexpr auto constant_alignment = 16UZ;
constexpr auto inline_limit = 4UZ << 10U;
constexpr auto unmeasured_seconds = 1.0e-9;
constexpr MTLStages work_stages = MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PACING]

auto normalized_pace(scheduling_pace pace) -> scheduling_pace {
    const auto chosen = [&](float scheduling_pace::* field) {
        const auto value = pace.*field > 0.0F ? pace.*field : scheduling_pace_shared.*field;
        return std::fmin(std::fmax(value, scheduling_pace_least.*field), scheduling_pace_most.*field);
    };
    return {.command = chosen(&scheduling_pace::command), .share = chosen(&scheduling_pace::share), .timeout = chosen(&scheduling_pace::timeout)};
}

auto Workloads::add(const std::shared_ptr<Timing>& timing, double work) -> void {
    const auto expected = timing->read().estimate(work);
    auto& entry = entries[timing];
    entry = {.work = entry.work + work, .predicted = entry.predicted + expected, .largest = std::fmax(entry.largest, work), .dispatches = entry.dispatches + 1U};
    predicted += expected;
}

auto Workloads::append(const Workloads& added) -> void {
    std::ranges::for_each(added.entries, [&](const auto& entry) {
        const auto& [timing, more] = entry;
        auto& held = entries[timing];
        held = {.work = held.work + more.work, .predicted = held.predicted + more.predicted, .largest = std::fmax(held.largest, more.largest), .dispatches = held.dispatches + more.dispatches};
    });
    predicted += added.predicted;
}

auto Workloads::learn(double elapsed, bool trial) const -> void {
    const auto whole = std::ranges::fold_left(entries | std::views::values | std::views::transform(&Workload::work), 0.0, std::plus{});
    std::ranges::for_each(entries, [&](const auto& entry) {
        const auto& [timing, workload] = entry;
        const auto count = static_cast<double>(workload.dispatches);
        const bool alone = entries.size() == 1U && workload.dispatches == 1U;
        const auto taken = elapsed * workload.work / whole / count;
        timing->update(trial, [&](const Cost& prior) {
            const auto adjusted = [&] { return prior.scaled(std::pow(elapsed / predicted, workload.predicted / predicted), workload.largest); };
            return alone || !prior.known() ? prior.observed(workload.work / count, taken) : std::isfinite(predicted) ? adjusted() : prior;
        });
    });
}

// --- [ACCESSES]

namespace {

auto visibility_of(Conflict conflict) -> std::optional<MTL4VisibilityOptions> {
    switch (conflict) {
    case Conflict::none:
        return std::nullopt;
    case Conflict::shared:
        return MTL4VisibilityOptionDevice;
    case Conflict::aliased:
        return every_write;
    }
}

auto storage_of(id<MTLAllocation> resource, bool written, std::size_t step) -> Storage {
    const auto root = data::outcomes::iterate(resource, [](id<MTLAllocation> held) static -> std::optional<id<MTLAllocation>> {
        const id<MTLTexture> texture = [held respondsToSelector:@selector(parentTexture)] ? static_cast<id<MTLTexture>>(held) : nil;
        const id<MTLResource> parent = texture.parentTexture;
        const id<MTLResource> backing = parent != nil ? parent : texture.buffer;
        return backing != nil ? std::optional<id<MTLAllocation>>{backing} : std::nullopt;
    });
    const id<MTLResource> placed = [root respondsToSelector:@selector(heap)] ? static_cast<id<MTLResource>>(root) : nil;
    const id<MTLHeap> heap = placed.heap;
    const id<MTLBuffer> buffer = [root conformsToProtocol:@protocol(MTLBuffer)] ? static_cast<id<MTLBuffer>>(root) : nil;
    const id<MTLTexture> texture = [root respondsToSelector:@selector(iosurface)] ? static_cast<id<MTLTexture>>(root) : nil;
    const auto surface = (__bridge IOSurface*)texture.iosurface;
    return Storage{
        .resource = resource,
        .allocation = heap != nil ? static_cast<id<MTLAllocation>>(heap) : root,
        .root = root,
        .placement = heap != nil && heap.type == MTLHeapTypePlacement ? NSMakeRange(placed.heapOffset, placed.allocatedSize) : NSRange{},
        .mapped = buffer != nil && buffer.storageMode == MTLStorageModeShared ? NSMakeRange(std::bit_cast<std::uintptr_t>(buffer.contents), buffer.length) : NSRange{},
        .surface = surface.surfaceID,
        .written = written,
        .step = step
    };
}

}

auto History::follow(std::span<const Storage> accesses) -> Conflict {
    const auto strongest = [&](const Storage& later) {
        return std::ranges::fold_left(touched | std::views::transform([&](const Storage& prior) { return prior.conflict(later); }), Conflict::none, std::ranges::max);
    };
    const auto conflict = std::ranges::fold_left(accesses | std::views::transform(strongest), Conflict::none, std::ranges::max);
    std::erase_if(touched, [&](const Storage& prior) { return conflict == Conflict::aliased || (conflict == Conflict::shared && !prior.written); });
    std::ranges::for_each(touched, [&](Storage& prior) { prior.ordered = prior.ordered || conflict == Conflict::shared; });
    std::ranges::for_each(accesses, [&](const Storage& access) {
        std::erase_if(touched, [&](const Storage& prior) { return prior.ordered && access.written && prior.root == access.root; });
        const bool known = std::ranges::any_of(touched, [&](const Storage& prior) { return !prior.ordered && prior.root == access.root && (prior.written || !access.written); });
        touched.insert(touched.end(), known ? 0U : 1U, access);
    });
    return conflict;
}

auto aliases(id<MTLAllocation> _Nullable first, id<MTLAllocation> _Nullable second) -> bool {
    const auto left = filled(first);
    const auto right = filled(second);
    return left && right && storage_of(*left, false, 0U).overlaps(storage_of(*right, false, 0U));
}

auto storages(std::span<const Access> accesses, std::size_t step) -> std::vector<Storage> {
    return accesses | std::views::transform([step](const Access& access) { return storage_of(access.resource, access.written, step); }) | std::ranges::to<std::vector>();
}

auto accesses_of(const Pass& pass, const Pipeline& pipeline) -> std::vector<Access> {
    std::vector<Access> accesses{};
    const auto touch = [&](id<MTLAllocation> _Nullable resource, bool written) {
        std::ranges::for_each(filled(resource), [&](id<MTLAllocation> used) { accesses.push_back({.resource = used, .written = written}); });
    };
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { touch(pass.textures[slot], pipeline.writes_texture(slot)); });
    std::ranges::for_each(pass.arguments, [&](const Argument& argument) {
        argument.value.visit(data::outcomes::Overloaded{
            [&](const Range& range) { touch(range.buffer, pipeline.writes_buffer(argument.slot)); },
            [](const std::vector<std::byte>&) static {},
            [&](id<MTLAccelerationStructure> acceleration) { touch(acceleration, false); }
        });
    });
    std::ranges::for_each(pass.reached, [&](id<MTLAllocation> resource) { touch(resource, false); });
    std::ranges::for_each(pass.written, [&](id<MTLAllocation> resource) { touch(resource, true); });
    std::ranges::for_each(pass.counted, [&](const Counted_grid& counted) { touch(counted.arguments.buffer, false); });
    return accesses;
}

// --- [GRIDS]

auto grid_dimensions(MTLSize size) -> simd_ulong3 { return {size.width, size.height, size.depth}; }

namespace {

auto metal_size(simd_ulong3 sides) -> MTLSize { return MTLSizeMake(sides.x, sides.y, sides.z); }

auto dispatch_threads(id<MTLComputePipelineState> state, simd_ulong3 group, simd_ulong3 extent) -> simd_ulong3 {
    return simd_all(grid_dimensions(state.requiredThreadsPerThreadgroup) > 0U) ? (extent + group - 1U) / group * group : extent;
}

auto format_dimensions(simd_ulong3 sides) -> std::string {
    const std::array<std::size_t, 3> each_side{sides.x, sides.y, sides.z};
    return std::format("{} by {} by {}", each_side[0], each_side[1], each_side[2]);
}

auto strided(const Pass& pass) -> bool {
    return std::ranges::any_of(pass.arguments, [](const Argument& argument) static {
        return argument.value.visit<bool>(data::outcomes::Overloaded{
            [](const Range& range) static { return range.stride > 0U; }, [](const std::vector<std::byte>&) static { return false; }, [](id<MTLAccelerationStructure>) static { return false; }
        });
    });
}

auto group_memory(const Pass& pass) -> std::vector<Group_memory> {
    auto wanted = pass.memory;
    wanted.insert(wanted.end(), pass.scratch > 0U ? 1U : 0U, Group_memory{.slot = 0U, .bytes = pass.scratch});
    return wanted
           | std::views::transform([](const Group_memory& memory) static { return Group_memory{.slot = memory.slot, .bytes = aligned(memory.bytes, constant_alignment)}; })
           | std::ranges::to<std::vector>();
}

}

auto nonempty(const Pass& pass) -> bool { return pass.counted || simd_all(grid_dimensions(pass.grid) > 0U); }

auto extent_of(const Pass& pass) -> simd_ulong3 {
    const auto stated = grid_dimensions(pass.grid);
    return pass.counted ? simd_max(stated, simd_ulong3{1U, 1U, 1U}) : stated;
}

auto dispatch_work(id<MTLComputePipelineState> state, simd_ulong3 group, simd_ulong3 extent, double weight) -> double {
    const auto threads = dispatch_threads(state, group, extent);
    const auto width = state.threadExecutionWidth;
    const auto lanes = [&](this const auto& self, std::size_t axis, std::size_t occupied) -> double {
        const auto groups = [&] {
            const auto full = threads[axis] / group[axis];
            const auto tail = threads[axis] % group[axis];
            return static_cast<double>(full) * self(axis + 1U, occupied * group[axis]) + (tail == 0U ? 0.0 : self(axis + 1U, occupied * tail));
        };
        return axis == 3U ? static_cast<double>(aligned(occupied, width)) : groups();
    };
    return (weight > 0.0 ? weight : 1.0) * lanes(0U, 1U);
}

auto divisible_axes(const Pass& pass, const Pipeline& pipeline) -> unsigned {
    const auto stated = pass.partition.visit<unsigned>(data::outcomes::Overloaded{[](Axes tiles) static { return unsigned{std::to_underlying(tiles)}; }, [](Collective) static { return 0U; }});
    const auto reachable = strided(pass) ? unsigned{std::to_underlying(Axes::x)} : pipeline.uses_buffer(grid_origin_slot) ? unsigned{std::to_underlying(Axes::xyz)} : 0U;
    return pass.counted ? 0U : stated & reachable;
}

auto threadgroup_size(const Pass& pass, const Pipeline& pipeline) -> std::expected<simd_ulong3, Failure> {
    constexpr auto square = 8UZ;
    constexpr auto cube = 4UZ;
    const id<MTLComputePipelineState> state = pipeline.state();
    const auto most = state.maxTotalThreadsPerThreadgroup;
    const auto lanes = state.threadExecutionWidth;
    const auto stated = grid_dimensions(state.requiredThreadsPerThreadgroup);
    const bool fixed = simd_all(stated > 0U);
    const simd_ulong3 solid{square, std::clamp(most / square, 1UZ, square), std::clamp(most / (square * square), 1UZ, cube)};
    const simd_ulong3 flat{lanes, pass.grid.height > 1U ? std::clamp(most / lanes, 1UZ, square) : 1U, 1U};
    const auto natural = pass.grid.depth > 1U ? solid : flat;
    const auto wanted = pass.group.transform(grid_dimensions).value_or(fixed ? stated : natural);
    const bool allowed =
        simd_all(wanted > 0U) && simd_all(wanted <= grid_dimensions(state.device.maxThreadsPerThreadgroup)) && wanted.x <= most / wanted.y / wanted.z && (!fixed || simd_equal(wanted, stated));
    const auto extent = extent_of(pass);
    const auto origin = grid_dimensions(pass.origin);
    const auto biggest = std::numeric_limits<std::uint32_t>::max();
    const bool fits = simd_all(extent <= biggest) && simd_all(origin <= biggest) && simd_all(extent - 1U <= biggest - origin);
    const bool slots = pass.textures.size() <= texture_slots && std::ranges::all_of(pass.arguments, [](const Argument& argument) static { return argument.slot < grid_origin_slot; });
    const bool complete =
        pass.partition.visit<bool>(data::outcomes::Overloaded{[](Axes) static { return true; }, [&](Collective) { return pass.counted || (allowed && simd_all(extent % wanted == 0U)); }});
    const auto memory = state.device.maxThreadgroupMemoryLength;
    const auto statically_used = state.staticThreadgroupMemoryLength;
    const auto lengths = group_memory(pass);
    const auto needed =
        std::ranges::fold_left(lengths | std::views::transform(&Group_memory::bytes), 0UZ, [](std::size_t held, std::size_t length) static { return std::saturating_add(held, length); });
    const bool scratch = (!pipeline.needs_scratch() || needed > 0U) && needed <= memory - std::min(memory, statically_used);
    return valid({{.holds = fits, .reason = "exceeds the kernel's coordinate range"},
                     {.holds = slots, .reason = "exceeds the argument slots available to the kernel"},
                     {.holds = complete, .reason = "requires complete groups"},
                     {.holds = strided(pass) || pipeline.uses_buffer(grid_origin_slot) || simd_all(origin == 0U), .reason = "has no grid origin binding"},
                     {.holds = scratch, .reason = "requires threadgroup memory within what the device offers"},
                     {.holds = allowed, .reason = "requests a group outside the pipeline's dimensions"},
                     {.holds = allowed && pass.weight >= 0.0 && std::isfinite(dispatch_work(state, wanted, extent, pass.weight)), .reason = "requires a finite nonnegative workload"}})
        .transform_error(
            [&](const Failure& cause) { return Failure{.cause = cause.cause, .message = std::format("'{}' in groups of {} {}", pass.kernel.name, format_dimensions(wanted), cause.message)}; })
        .transform([&] { return wanted; });
}

// --- [TRANSFERS]

namespace {

auto bytes_of(const Range& range) -> std::size_t {
    const auto left = range.buffer.length - std::min<std::size_t>(range.offset, range.buffer.length);
    return range.length > 0U ? std::min(range.length, left) : left;
}

auto divisible(id<MTLTexture> from, id<MTLTexture> into) -> bool {
    const auto type = into.textureType;
    return (type == MTLTextureType2D || type == MTLTextureType2DArray || type == MTLTextureType3D) && from.textureType == type && from.mipmapLevelCount == 1U && into.mipmapLevelCount == 1U
           && from.width == into.width && from.height == into.height && from.depth == into.depth && from.arrayLength == into.arrayLength;
}

auto unit_count(std::size_t length) -> std::size_t { return length / transfer_unit + (length % transfer_unit == 0U ? 0U : 1U); }

}

auto transfer_of(const Fill& fill) -> std::expected<Transfer, Failure> {
    const auto length = bytes_of(fill.range);
    return Transfer{.work = fill, .touched = {{.resource = fill.range.buffer, .written = true}}, .bytes = length, .units = unit_count(length)};
}

auto transfer_of(const Copy& copy) -> std::expected<Transfer, Failure> {
    const auto stated = [&](id<MTLAllocation> from, id<MTLAllocation> into, std::size_t bytes, std::size_t units) {
        return Transfer{.work = copy, .touched = {{.resource = from, .written = false}, {.resource = into, .written = true}}, .bytes = bytes, .units = units};
    };
    const auto spaced = [](const Range& range, id<MTLTexture> image) static {
        const auto needed = std::saturating_mul(std::saturating_mul(range.stride, image.height), image.depth * image.arrayLength);
        return valid({{.holds = range.stride > 0U && needed <= bytes_of(range), .reason = "a copy between a buffer and a texture needs the bytes of a row, and room for every row"}});
    };
    return std::visit(data::outcomes::Overloaded{
                          [&](id<MTLTexture> from, id<MTLTexture> into) -> std::expected<Transfer, Failure> {
                              const auto bands = (into.height - 1U) / copied_rows + 1U;
                              const auto parts = into.textureType == MTLTextureType3D ? into.depth : into.arrayLength * bands;
                              return stated(from, into, into.allocatedSize, divisible(from, into) ? parts : 1U);
                          },
                          [&](const Range& from, id<MTLTexture> into) { return spaced(from, into).transform([&] { return stated(from.buffer, into, into.allocatedSize, 1U); }); },
                          [&](id<MTLTexture> from, const Range& into) { return spaced(into, from).transform([&] { return stated(from, into.buffer, from.allocatedSize, 1U); }); },
                          [&](const Range& from, const Range& into) -> std::expected<Transfer, Failure> {
                              const auto length = std::min(bytes_of(from), bytes_of(into));
                              return stated(from.buffer, into.buffer, length, unit_count(length));
                          }
                      },
        copy.from,
        copy.into);
}

// --- [REQUIREMENTS]

namespace {

struct Need {
    std::vector<Storage> accesses{};
    double seconds{};
    double indivisible{};
    bool unmeasured{};
};

auto need_of(const Pipelines& pipelines, const Pass& pass) -> std::expected<Need, Failure> {
    const auto compiled = [&](const Pipeline& pipeline) {
        return threadgroup_size(pass, pipeline).transform([&](simd_ulong3 group) {
            const auto cost = pipeline.cost(pass.workload);
            const auto extent = extent_of(pass);
            const auto least = divisible_axes(pass, pipeline) == 0U ? extent : simd_min(extent, group);
            const auto estimate = [&](simd_ulong3 part) { return cost.known() ? cost.estimate(dispatch_work(pipeline.state(), group, part, pass.weight)) : 0.0; };
            return Need{.accesses = storages(accesses_of(pass, pipeline)), .seconds = estimate(extent), .indivisible = estimate(least), .unmeasured = !cost.known()};
        });
    };
    return pipelines.known(pass.kernel).transform(compiled).value_or(std::expected<Need, Failure>{Need{.unmeasured = true}});
}

auto need_of(const Pipelines& pipelines, const Drawing& drawing) -> std::expected<Need, Failure> {
    return valid_drawing(drawing).transform([&] {
        const auto cost = cost_of(pipelines, drawing);
        const auto seconds = cost.known() ? cost.estimate(work_of(drawing, extent_of(drawing))) : 0.0;
        return Need{.accesses = storages(accesses_of(drawing)), .seconds = seconds, .indivisible = seconds, .unmeasured = !cost.known()};
    });
}

auto need_of(const Transfer& transfer, const Cost& cost) -> Need {
    const auto work = static_cast<double>(transfer.bytes);
    const auto parts = static_cast<double>(std::max(transfer.units, 1UZ));
    return {.accesses = storages(transfer.touched), .seconds = cost.known() ? cost.estimate(work) : 0.0, .indivisible = cost.known() ? cost.estimate(work / parts) : 0.0};
}

auto need_of(const Pipelines& pipelines, const Cost& transfers, const Step& step) -> std::expected<Need, Failure> {
    const auto lent = [](std::span<const Access> touched) static { return Need{.accesses = storages(touched)}; };
    const auto moved = [&](const Transfer& transfer) { return need_of(transfer, transfers); };
    return step.visit<std::expected<Need, Failure>>(data::outcomes::Overloaded{
        [&](const Pass& pass) { return nonempty(pass) ? need_of(pipelines, pass) : std::expected<Need, Failure>{}; },
        [&](const Fill& fill) { return transfer_of(fill).transform(moved); },
        [&](const Copy& copy) { return transfer_of(copy).transform(moved); },
        [&](const Command& command) {
            const auto timed = need_of(Transfer{.work = Fill{}, .touched = command.touched, .bytes = command.bytes, .units = 1U}, transfers);
            return command.bytes > 0U ? timed : lent(command.touched);
        },
        [&](const Framework& framework) { return lent(framework.touched); },
        [](const Mapping&) static { return Need{}; },
        [&](const Drawing& drawing) { return need_of(pipelines, drawing); }
    });
}

auto summed(const auto& items, auto need) -> std::expected<Demand, Failure> {
    struct Total {
        Demand demand{};
        Residents together{};
    };

    return data::outcomes::fold(items, Total{}, [&](Total held, const auto& item) {
        return std::invoke(need, item).transform([&](const Need& next) {
            Residents own{};
            std::ranges::for_each(next.accesses, [&](const Storage& storage) {
                own.add(storage);
                held.together.add(storage);
            });
            held.demand = {
                .seconds = held.demand.seconds + next.seconds,
                .indivisible = std::fmax(held.demand.indivisible, next.indivisible),
                .unmeasured = held.demand.unmeasured + (next.unmeasured ? 1U : 0U),
                .together = held.together.bytes,
                .largest = std::max(held.demand.largest, own.bytes)
            };
            return std::move(held);
        });
    }).transform([](const Total& total) static { return total.demand; });
}

}

namespace {

auto priced(const Cost& cost, double work) -> double { return cost.known() ? cost.estimate(work) : work * unmeasured_seconds; }

}

auto expected_seconds(const Pipelines& pipelines, const std::shared_ptr<Timing>&, const Pass& pass) -> double {
    const auto dispatched = [&](const Pipeline& pipeline) {
        const auto work = threadgroup_size(pass, pipeline).transform([&](simd_ulong3 group) { return dispatch_work(pipeline.state(), group, extent_of(pass), pass.weight); });
        return priced(pipeline.cost(pass.workload), work.value_or(0.0));
    };
    return nonempty(pass) ? pipelines.known(pass.kernel).transform(dispatched).value_or(0.0) : 0.0;
}

auto expected_seconds(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, const Step& step) -> double {
    const auto moved = [&](const Transfer& transfer) { return priced(transfers->read(), static_cast<double>(transfer.bytes)); };
    return step.visit<double>(data::outcomes::Overloaded{
        [&](const Pass& pass) { return expected_seconds(pipelines, transfers, pass); },
        [&](const Fill& fill) { return transfer_of(fill).transform(moved).value_or(0.0); },
        [&](const Copy& copy) { return transfer_of(copy).transform(moved).value_or(0.0); },
        [&](const Command& command) { return priced(transfers->read(), static_cast<double>(command.bytes)); },
        [](const Framework&) static { return unmeasured_seconds; },
        [](const Mapping&) static { return unmeasured_seconds; },
        [&](const Drawing& drawing) { return valid_drawing(drawing).transform([&] { return priced(cost_of(pipelines, drawing), work_of(drawing, extent_of(drawing))); }).value_or(0.0); }
    });
}

auto Demand::fits(scheduling_pace pace) const -> bool { return unmeasured == 0U && seconds <= std::fmax(static_cast<double>(normalized_pace(pace).command), indivisible); }

auto demand(const Pipelines& pipelines, const std::shared_ptr<Timing>& transfers, std::span<const Step> steps) -> std::expected<Demand, Failure> {
    return summed(steps, [&, cost = transfers->read()](const Step& step) { return need_of(pipelines, cost, step); });
}

auto demand(Pipelines& pipelines, std::span<const Pass> passes) -> std::expected<Demand, Failure> {
    return pipelines.prepare(kernels_of(passes)).and_then([&] { return summed(passes_of(passes), [&](const Pass& pass) { return need_of(pipelines, pass); }); });
}

auto load(Pipelines& pipelines, std::span<const Pass> passes, scheduling_pace pace) -> double {
    const auto share = [&](const Demand& needed) {
        const auto budget = std::fmax(static_cast<double>(normalized_pace(pace).command), needed.indivisible);
        return needed.unmeasured > 0U ? std::numeric_limits<double>::infinity() : needed.seconds / budget;
    };
    return demand(pipelines, passes).transform(share).value_or(std::numeric_limits<double>::infinity());
}

// --- [ARGUMENT_BINDINGS]

namespace {

auto bind_arguments(const Pass& pass, const Pipeline& pipeline, simd_ulong3 origin, simd_ulong3 extent, auto image, auto memory, auto constants, auto structure) -> std::expected<void, Failure> {
    const auto absent_texture = [&](std::size_t slot) { return pipeline.uses_texture(slot); };
    const auto absent_buffer = [&](std::size_t slot) { return slot != grid_origin_slot && pipeline.uses_buffer(slot) && !std::ranges::contains(pass.arguments, slot, &Argument::slot); };
    std::ranges::for_each(std::views::iota(pass.textures.size(), texture_slots) | std::views::filter(absent_texture), [&](std::size_t slot) { image(slot, nil); });
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t slot) { image(slot, pass.textures[slot]); });
    std::ranges::for_each(std::views::indices(buffer_slots) | std::views::filter(absent_buffer), [&](std::size_t slot) { memory(slot, nil, 0U); });
    return data::outcomes::each(pass.arguments, [&](const Argument& argument) {
        const auto slot = argument.slot;
        return argument.value.visit<std::expected<void, Failure>>(data::outcomes::Overloaded{
            [&](const Range& range) -> std::expected<void, Failure> {
                const auto length = range.buffer.length;
                const bool fits = range.offset < length && (range.stride == 0U || origin.x + extent.x <= (length - range.offset) / range.stride);
                return valid({{.holds = fits, .reason = "the requested range falls outside the bound Metal buffer"}}).transform([&] {
                    memory(slot, range.buffer, range.offset + range.stride * origin.x);
                });
            },
            [&](const std::vector<std::byte>& inlined) { return constants(slot, inlined); },
            [&](id<MTLAccelerationStructure> acceleration) { return structure(slot, acceleration); }
        });
    });
}

}

auto record(const Pipelines& pipelines, std::span<const std::reference_wrapper<const Pass>> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained)
    -> std::expected<Workloads, Failure> {
    Workloads workloads{};
    History history{};
    const auto use = [&](id<MTLAllocation> allocation, MTLResourceUsage usage) {
        [allocation conformsToProtocol:@protocol(MTLHeap)] ? [encoder useHeap:static_cast<id<MTLHeap>>(allocation)] : [encoder useResource:static_cast<id<MTLResource>>(allocation) usage:usage];
    };
    const auto dispatched = [&](std::size_t step, const Pass& pass, const Pipeline& pipeline, simd_ulong3 group) {
        const id<MTLComputePipelineState> state = pipeline.state();
        const auto origin = grid_dimensions(pass.origin);
        const auto position = simd_uint(origin);
        const auto accesses = storages(accesses_of(pass, pipeline), step + 1U);
        const auto conflict = std::max(history.follow(accesses), step == 0U ? Conflict::shared : Conflict::none);
        std::ranges::for_each(visibility_of(conflict), [&](MTL4VisibilityOptions) { [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures]; });
        [retained addObject:state];
        std::ranges::for_each(accesses, [&](const Storage& storage) { [retained addObject:storage.resource]; });
        [encoder setComputePipelineState:state];
        [encoder setBytes:&position length:sizeof position atIndex:grid_origin_slot];
        std::ranges::for_each(pass.reached, [&](id<MTLAllocation> allocation) { use(allocation, MTLResourceUsageRead); });
        std::ranges::for_each(pass.written, [&](id<MTLAllocation> allocation) { use(allocation, MTLResourceUsageRead | MTLResourceUsageWrite); });
        const auto launch = [&] {
            const auto size = metal_size(group);
            workloads.add(pipeline.timing(pass.workload), dispatch_work(state, group, extent_of(pass), pass.weight));
            std::ranges::for_each(group_memory(pass), [&](const Group_memory& memory) { [encoder setThreadgroupMemoryLength:memory.bytes atIndex:memory.slot]; });
            pass.counted ? [encoder dispatchThreadgroupsWithIndirectBuffer:pass.counted->arguments.buffer indirectBufferOffset:pass.counted->arguments.offset threadsPerThreadgroup:size]
                         : [encoder dispatchThreads:metal_size(dispatch_threads(state, group, extent_of(pass))) threadsPerThreadgroup:size];
        };
        return bind_arguments(
            pass,
            pipeline,
            origin,
            extent_of(pass),
            [&](std::size_t slot, id<MTLTexture> _Nullable texture) { [encoder setTexture:texture atIndex:slot]; },
            [&](std::size_t slot, id<MTLBuffer> _Nullable resource, std::size_t offset) { [encoder setBuffer:resource offset:offset atIndex:slot]; },
            [&](std::size_t slot, std::span<const std::byte> inlined) {
                const auto copied = [&] -> std::expected<void, Failure> {
                    [encoder setBytes:inlined.data() length:inlined.size() atIndex:slot];
                    return {};
                };
                return !inlined.empty() && inlined.size() < inline_limit ? copied() : buffer(encoder.device, inlined).transform([&](id<MTLBuffer> held) {
                    [retained addObject:held];
                    [encoder setBuffer:held offset:0U atIndex:slot];
                });
            },
            [&](std::size_t slot, id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
                [encoder setAccelerationStructure:structure atBufferIndex:slot];
                return {};
            })
            .transform(launch);
    };
    const auto countable = [](const Pass& pass) static { return !pass.counted || pass.counted->groups; };
    return valid({{.holds = std::ranges::all_of(passes, countable), .reason = "a Metal 3 encoder reads a count of groups from a buffer, never one of threads"}})
        .and_then([&] {
            return data::outcomes::each(std::views::enumerate(passes), [&](const auto& entry) {
                const auto& [step, held] = entry;
                const Pass& pass = held;
                const auto& pipeline = *pipelines.known(pass.kernel);
                return threadgroup_size(pass, pipeline).and_then([&](simd_ulong3 group) { return dispatched(static_cast<std::size_t>(step), pass, pipeline, group); });
            });
        })
        .transform([&] { return std::move(workloads); });
}

auto encoded(Pipelines& pipelines, std::span<const Pass> passes, id<MTLComputeCommandEncoder> encoder, NSMutableSet<id<MTLAllocation>>* _Nullable retained) -> std::expected<void, Failure> {
    return pipelines.ready(kernels_of(passes)).and_then([&] { return record(pipelines, passes_of(passes), encoder, retained); }).transform([](const Workloads&) static {});
}

// --- [COMMAND_SLOTS]

auto Command_slot::open(id<MTLDevice> device) -> std::expected<std::unique_ptr<Command_slot>, Failure> {
    MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
    slots.maxBufferBindCount = buffer_slots;
    slots.maxTextureBindCount = texture_slots;
    slots.initializeBindings = YES;
    NSError* error = nil;
    const id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    const id<MTLBuffer> constants = [device newBufferWithLength:constant_bytes options:MTLResourceStorageModeShared];
    const auto opened = [&](std::size_t) { return required<id<MTL4ArgumentTable>>([device newArgumentTableWithDescriptor:slots error:&error], error, "command memory ran out", Cause::out_of_memory); };
    return (resident != nil && constants != nil ? std::expected<void, Failure>{} : failure(error, "command memory ran out", Cause::out_of_memory))
        .and_then([&] { return data::outcomes::traverse(std::views::indices(std::tuple_size_v<decltype(stages)> + 1U), opened); })
        .transform([&](const std::vector<id<MTL4ArgumentTable>>& tables) {
            return std::make_unique<Command_slot>(Command_slot{.resident = resident, .table = tables.back(), .stages = {tables[0], tables[1], tables[2]}, .constants = constants});
        });
}

auto Command_slot::retain(id<MTLAllocation> allocation) -> void {
    [resident addAllocation:allocation];
    [resources addObject:allocation];
}

auto Command_slot::retain(const Storage& storage) -> void {
    [resident addAllocation:storage.allocation];
    [resources addObject:storage.resource];
    own.add(storage);
    in_flight.add(storage);
}

auto Command_slot::retire() -> void {
    encoder = nil;
    [resident removeAllAllocations];
    [resident commit];
    [resources removeAllObjects];
    encodings.clear();
    drawn.clear();
    history = {};
    backing = nil;
    queue = nil;
}

auto Command_slot::clear() -> void {
    workloads = {};
    own = {};
    in_flight = {};
    completion_result.reset();
    error = nil;
    occupied = 0.0;
    seconds.reset();
    completes = 0.0;
    turn.reset();
    clock.reset();
    commit_result = {};
    timed_out = false;
    trial = false;
}

auto Command_slot::store(std::span<const std::byte> bytes) -> std::expected<MTLGPUAddress, Failure> {
    const auto length = aligned(bytes.size(), constant_alignment);
    const auto separate = [&] {
        return buffer(constants.device, bytes).transform([&](id<MTLBuffer> made) {
            retain(made);
            return made.gpuAddress;
        });
    };
    const auto grown = [&] {
        return buffer(constants.device, constant_bytes, MTLResourceStorageModeShared).transform([&](id<MTLBuffer> made) {
            retain(made);
            constants = made;
            constant_offset = 0U;
        });
    };
    const auto stored_bytes = [&] {
        const auto start = std::exchange(constant_offset, constant_offset + length);
#pragma clang unsafe_buffer_usage begin
        std::ranges::copy(bytes, static_cast<std::byte*>(constants.contents) + start);
#pragma clang unsafe_buffer_usage end
        return constants.gpuAddress + start;
    };
    const auto packed = [&] { return (length <= constants.length - constant_offset ? std::expected<void, Failure>{} : grown()).transform(stored_bytes); };
    return length > constant_bytes ? separate() : packed();
}

auto Command_slot::order(std::span<const Storage> accesses) -> void {
    std::ranges::for_each(
        visibility_of(history.follow(accesses)), [&](MTL4VisibilityOptions visible) { [encoder barrierAfterEncoderStages:work_stages beforeEncoderStages:work_stages visibilityOptions:visible]; });
    std::ranges::for_each(accesses, [&](const Storage& storage) { retain(storage); });
}

auto Command_slot::dispatch(const Pass& pass, const Pipeline& pipeline, std::span<const Storage> accesses, simd_ulong3 group, simd_ulong3 origin, simd_ulong3 extent) -> std::expected<void, Failure> {
    const auto launch = [&](const Counted_grid& counted) {
        const auto address = counted.arguments.buffer.gpuAddress + counted.arguments.offset;
        counted.groups ? [encoder dispatchThreadgroupsWithIndirectBuffer:address threadsPerThreadgroup:metal_size(group)] : [encoder dispatchThreadsWithIndirectBuffer:address];
    };
    return bind_arguments(
        pass,
        pipeline,
        origin,
        extent,
        [&](std::size_t slot, id<MTLTexture> _Nullable texture) { [table setTexture:(texture != nil ? texture.gpuResourceID : MTLResourceID{}) atIndex:slot]; },
        [&](std::size_t slot, id<MTLBuffer> _Nullable resource, std::size_t offset) { [table setAddress:resource.gpuAddress + offset atIndex:slot]; },
        [&](std::size_t slot, std::span<const std::byte> inlined) { return store(inlined).transform([&](MTLGPUAddress place) { [table setAddress:place atIndex:slot]; }); },
        [&](std::size_t slot, id<MTLAccelerationStructure> structure) -> std::expected<void, Failure> {
            [table setResource:structure.gpuResourceID atBufferIndex:slot];
            return {};
        })
        .and_then([&] { return store(bytes(simd_uint(origin))); })
        .transform([&](MTLGPUAddress place) {
            [table setAddress:place atIndex:grid_origin_slot];
            order(accesses);
            retain(pipeline.state());
            [encoder setArgumentTable:table];
            [encoder setComputePipelineState:pipeline.state()];
            std::ranges::for_each(group_memory(pass), [&](const Group_memory& memory) { [encoder setThreadgroupMemoryLength:memory.bytes atIndex:memory.slot]; });
            pass.counted ? launch(*pass.counted) : [encoder dispatchThreads:metal_size(dispatch_threads(pipeline.state(), group, extent)) threadsPerThreadgroup:metal_size(group)];
        });
}

auto Command_slot::lend(const Framework& framework, std::span<const Storage> accesses) -> std::expected<void, Failure> {
    return leave(accesses, framework.fence, [&] { encodings.emplace_back(std::bind_front(framework.encode, commands))(); });
}

}

#pragma clang assume_nonnull end
