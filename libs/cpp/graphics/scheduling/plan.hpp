#pragma once

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Resource : std::uint32_t { none };

struct Record {
    std::vector<std::byte> bytes;
    std::vector<scheduling_stage> stages{scheduling_stage_main};

    explicit Record(const auto&... parts) { (append(parts), ...); }

    auto read_by(std::same_as<scheduling_stage> auto... readers) && -> Record {
        stages = {readers...};
        return std::move(*this);
    }

private:
    auto append(const std::ranges::contiguous_range auto& items) -> void {
        std::vector held(std::from_range, items);
#if __has_builtin(__builtin_clear_padding)
        std::ranges::for_each(held, [](auto& item) static { __builtin_clear_padding(&item); });
#endif
        bytes.append_range(std::as_bytes(std::span{held}));
    }

    template <typename Value>
        requires std::is_trivially_copyable_v<Value> && (!std::ranges::range<Value>)
    auto append(const Value& value) -> void {
        append(std::span{&value, 1UZ});
    }
};

struct Handle {
    std::size_t record;
    std::size_t offset;
    Resource texture;
};

struct Reads {
    std::vector<Resource> resources{};
    std::vector<Record> records{};
    std::vector<Handle> handles{};
};

struct Kept {
    Resource previous;
    Resource next;
};

template <typename Item>
constexpr auto listed(const Item* _Nullable first, std::size_t count) -> std::span<const Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
}

class Digest {
public:
    auto value() const -> std::uint64_t { return value_; }

    auto add(std::span<const std::byte> bytes) -> Digest& {
        std::ranges::for_each(bytes, [this](std::byte next) { value_ = (value_ ^ std::to_integer<std::uint64_t>(next)) * 0x100000001B3U; });
        return *this;
    }

    auto add(std::string_view text) -> Digest& { return add(std::uint64_t{text.size()}).add(std::as_bytes(std::span{text})); }

    auto add(std::uint64_t number) -> Digest& { return add(std::as_bytes(std::span{&number, 1UZ})); }

private:
    std::uint64_t value_{0xCBF29CE484222325U};
};

class Plan {
public:
    Plan(const scheduling_request& request, std::uint32_t finished)
        : held_{request.held}, wanted_{request.wanted != 0U ? request.wanted : bit(finished)}, finishes_{wants(finished)}, kept_{request.kept} {}

    // --- [RESOURCES]

    auto holds(std::uint32_t role) const -> bool { return (held_ & bit(role)) != 0U; }

    auto wants(std::uint32_t role) const -> bool { return (wanted_ & bit(role)) != 0U; }

    auto supplied(std::uint32_t role, scheduling_resource content) -> Resource {
        content.source = scheduling_source_caller;
        content.role = role;
        return holds(role) ? added(content) : Resource::none;
    }

    auto scratch(scheduling_resource content) -> Resource {
        content.source = scheduling_source_scratch;
        return added(content);
    }

    auto result(std::uint32_t role, scheduling_resource content) -> Resource {
        content.source = scheduling_source_caller;
        content.role = role;
        return placed(content).written;
    }

    auto kept(std::uint32_t pair, const scheduling_resource& content) -> Kept { return kept(pair, content, content); }

    auto kept(std::uint32_t pair, scheduling_resource next, scheduling_resource previous) -> Kept {
        previous.pair = pair;
        previous.source = scheduling_source_previous;
        previous.identity = Digest{}.add(std::as_bytes(std::span{&previous, 1UZ})).value();
        next.pair = pair;
        next.source = scheduling_source_next;
        next.identity = previous.identity;
        const auto written = added(next);
        return {.previous = (kept_ & bit(pair)) != 0U ? added(previous) : Resource::none, .next = written};
    }

    template <std::invocable<Plan&> Make>
    auto prepared(std::uint32_t role, scheduling_resource content, Make make) -> Resource {
        return holds(role) ? supplied(role, content) : wants(role) ? std::invoke(make, *this) : made_apart(role, content, std::move(make));
    }

    // --- [PASSES]

    auto run(scheduling_pass pass, std::span<const scheduling_resource> outputs, const Reads& reads = {}) -> std::vector<Resource> {
        std::vector<Resource> results{};
        std::vector<Resource> targets{};
        std::ranges::for_each(outputs, [&](const scheduling_resource& output) {
            const auto [written, read] = present(output) ? placed(output) : Placed{};
            results.push_back(read);
            targets.push_back(written);
        });
        pass = pass.grid[0] != 0U || outputs.empty() ? pass : spread_over(pass, outputs.front());
        update(pass, targets, reads, scheduling_access_written);
        return results;
    }

    auto run(const scheduling_pass& pass, const scheduling_resource& output, const Reads& reads = {}) -> Resource { return run(pass, std::span{&output, 1UZ}, reads).front(); }

    auto update(const scheduling_pass& pass, std::span<const Resource> targets, const Reads& reads = {}, scheduling_access access = scheduling_access_updated) -> void {
        std::vector<scheduling_argument> arguments{};
        std::ranges::for_each(targets, [&](Resource target) { arguments.push_back(bound(arguments, target, access)); });
        std::ranges::for_each(reads.resources, [&](Resource read) { arguments.push_back(bound(arguments, read, scheduling_access_read)); });
        add(pass, std::move(arguments), reads);
    }

    auto update(const scheduling_pass& pass, Resource target, const Reads& reads = {}, scheduling_access access = scheduling_access_updated) -> void {
        update(pass, std::span{&target, 1UZ}, reads, access);
    }

    auto add(const scheduling_pass& pass, std::vector<scheduling_argument> arguments, const Reads& reads = {}) -> void {
        const auto slots = free_slots(arguments, reads.records);
        std::vector<Stored> records{};
        std::ranges::for_each(std::views::zip(slots, reads.records) | std::views::filter([](const auto& row) static { return !std::get<1>(row).bytes.empty(); }), [&](const auto& row) {
            const auto& [slot, record] = row;
            records.push_back({.slot = slot, .record = record});
            std::ranges::transform(record.stages, std::back_inserter(arguments), [&](scheduling_stage stage) {
                return scheduling_argument{.kind = scheduling_argument_kind_record, .slot = slot, .stage = stage, .size = record.bytes.size()};
            });
        });
        std::ranges::for_each(reads.handles, [&](const Handle& handle) {
            std::ranges::transform(reads.records[handle.record].stages, std::back_inserter(arguments), [&](scheduling_stage stage) {
                return scheduling_argument{
                    .kind = scheduling_argument_kind_handle, .slot = slots[handle.record], .resource = std::to_underlying(handle.texture), .stage = stage, .offset = handle.offset
                };
            });
        });
        steps_.push_back(
            {.pass = pass,
                .function = pass.function,
                .linked = {std::from_range, listed(pass.linked, pass.linked_count)},
                .chain = pass.chain != nullptr ? std::optional{Chained{*pass.chain}} : std::nullopt,
                .constants = {std::from_range, listed(pass.constants, pass.constant_count)},
                .arguments = std::move(arguments),
                .records = std::move(records),
                .draw = pass.draw != nullptr ? std::optional{Drawn{*pass.draw}} : std::nullopt});
    }

    auto bound(std::span<const scheduling_argument> before, Resource resource, scheduling_access access) const -> scheduling_argument {
        const auto place = std::to_underlying(resource);
        const auto kind = place != 0U && resources_[place - 1U].kind == scheduling_resource_kind_buffer ? scheduling_argument_kind_buffer : scheduling_argument_kind_texture;
        return {.kind = kind, .slot = taken(before, kind), .resource = place, .access = access};
    }

    // --- [STORAGE]

    auto write(std::span<std::byte> storage) const -> std::size_t {
        Arena arena{storage, sizeof(scheduling_plan)};
        const auto plan = laid_out(arena);
        const auto fits = arena.used() <= storage.size();
        std::ranges::copy(std::as_bytes(std::span{&plan, 1UZ}).first(fits ? sizeof(plan) : 0U), storage.begin());
        return arena.used();
    }

private:
    struct Drawn {
        scheduling_draw draw;
        std::string vertex;
        std::string object;
        std::vector<scheduling_target> targets;
        std::vector<scheduling_target> depth;

        explicit Drawn(const scheduling_draw& stated)
            : draw{stated},
              vertex{stated.vertex},
              object{stated.object != nullptr ? stated.object : ""},
              targets{std::from_range, listed(stated.targets, stated.target_count)},
              depth{std::from_range, listed(stated.depth, 1UZ)} {}
    };

    struct Chained {
        scheduling_chain chain;
        std::string name;
        std::vector<std::string> steps;
        std::string advance;

        explicit Chained(const scheduling_chain& stated)
            : chain{stated}, name{stated.name}, steps{std::from_range, listed(stated.steps, stated.step_count)}, advance{stated.advance != nullptr ? stated.advance : ""} {}
    };

    struct Stored {
        std::uint32_t slot;
        Record record;

        auto is_read_at(const scheduling_argument& argument) const -> bool {
            return argument.kind == scheduling_argument_kind_record && argument.slot == slot && std::ranges::contains(record.stages, argument.stage);
        }
    };

    struct Step {
        scheduling_pass pass;
        std::string function;
        std::vector<std::string> linked;
        std::optional<Chained> chain;
        std::vector<scheduling_constant> constants;
        std::vector<scheduling_argument> arguments;
        std::vector<Stored> records;
        std::optional<Drawn> draw;
    };

    struct Placed {
        Resource written;
        Resource read;
    };

    struct Selection {
        std::vector<std::uint32_t> steps;
        std::vector<std::uint32_t> places;
    };

    class Arena {
    public:
        Arena(std::span<std::byte> room, std::size_t used)
            : room_{room}, used_{used} {}

        auto used() const -> std::size_t { return used_; }

        template <std::ranges::contiguous_range Items, typename Item = std::ranges::range_value_t<Items>>
        auto store(const Items& items, std::size_t alignment = alignof(Item)) -> const Item* _Nullable {
            const auto bytes = std::as_bytes(std::span{items});
            const auto before = used_;
            const auto first = (before + alignment - 1U) / alignment * alignment;
            used_ = first + bytes.size();
            const bool fits = used_ <= room_.size();
            const auto place = fits ? room_.subspan(first, bytes.size()) : std::span<std::byte>{};
            std::ranges::fill(fits ? room_.subspan(before, first - before) : std::span<std::byte>{}, std::byte{});
            std::ranges::copy(bytes.first(place.size()), place.begin());
            return place.empty() ? nullptr : static_cast<const Item*>(static_cast<const void*>(place.data()));
        }

        auto name(std::string_view text) -> const char* {
            std::vector<char> letters(std::from_range, text);
            letters.push_back('\0');
            const auto* const place = store(letters);
            return place != nullptr ? place : "";
        }

        auto names(const std::vector<std::string>& texts) -> const char* _Nonnull const* _Nullable {
            return store(texts | std::views::transform([this](const std::string& text) { return name(text); }) | std::ranges::to<std::vector>());
        }

    private:
        std::span<std::byte> room_;
        std::size_t used_;
    };

    static constexpr auto record_alignment = 16UZ;

    static constexpr auto bit(std::uint32_t place) -> std::uint64_t { return std::uint64_t{1} << place; }

    static auto taken(std::span<const scheduling_argument> arguments, scheduling_argument_kind kind) -> std::uint32_t {
        return static_cast<std::uint32_t>(std::ranges::count(arguments, kind, &scheduling_argument::kind));
    }

    static auto free_slots(std::span<const scheduling_argument> arguments, std::span<const Record> records) -> std::vector<std::uint32_t> {
        std::vector<std::uint32_t> slots{};
        std::ranges::transform(records, std::back_inserter(slots), [&](const Record& record) {
            const auto is_shared = [&](scheduling_stage stage) { return std::ranges::contains(record.stages, stage); };
            const auto is_taken = [&](std::uint32_t slot) {
                const auto binds = [&](const scheduling_argument& argument) { return argument.kind == scheduling_argument_kind_buffer && argument.slot == slot && is_shared(argument.stage); };
                const auto holds = [&](const auto& earlier) { return std::get<0>(earlier) == slot && std::ranges::any_of(std::get<1>(earlier).stages, is_shared); };
                return std::ranges::any_of(arguments, binds) || std::ranges::any_of(std::views::zip(slots, records), holds);
            };
            return *std::ranges::find_if_not(std::views::iota(0U), is_taken);
        });
        return slots;
    }

    static constexpr auto present(const scheduling_resource& output) -> bool { return output.extent[0] != 0U || output.bytes != 0U; }

    static auto spread_over(scheduling_pass pass, const scheduling_resource& output) -> scheduling_pass {
        pass.grid[0] = output.extent[0];
        pass.grid[1] = output.extent[1];
        pass.grid[2] = std::max({pass.grid[2], output.kind == scheduling_resource_kind_volume ? output.extent[2] : 0U, 1U});
        pass.cut = scheduling_axis_flags_all;
        return pass;
    }

    // --- [BUILDING]

    auto added(const scheduling_resource& content) -> Resource {
        resources_.push_back(content);
        made_.push_back(nullptr);
        return Resource{static_cast<std::uint32_t>(resources_.size())};
    }

    auto placed(const scheduling_resource& output) -> Placed {
        const bool reachable = output.source == scheduling_source_caller;
        const bool wanted = reachable && !holds(output.role) && wants(output.role);
        const auto written = wanted ? added(output) : scratch(output);
        return {.written = written, .read = reachable && holds(output.role) ? added(output) : written};
    }

    template <std::invocable<Plan&> Make>
    auto made_apart(std::uint32_t role, scheduling_resource content, Make make) -> Resource {
        auto apart = std::make_shared<Plan>(scheduling_request{.held = held_, .wanted = bit(role)}, role);
        std::invoke(make, *apart);
        content.source = scheduling_source_prepared;
        content.role = role;
        content.identity = apart->digest(true);
        const auto place = added(content);
        made_.back() = std::move(apart);
        return place;
    }

    // --- [SELECTION]

    auto is_root(const scheduling_resource& resource) const -> bool {
        return (resource.source == scheduling_source_caller && !holds(resource.role)) || (resource.source == scheduling_source_next && (finishes_ || wants(resource.role)));
    }

    static auto touches(const Step& step, std::invocable<std::uint32_t, scheduling_access> auto visit) -> void {
        std::ranges::for_each(step.arguments, [&](const scheduling_argument& argument) { std::invoke(visit, argument.resource, argument.access); });
        std::ranges::for_each(step.draw ? step.draw->targets : std::vector<scheduling_target>{}, [&](const scheduling_target& target) { std::invoke(visit, target.resource, target.access); });
        std::ranges::for_each(step.draw ? step.draw->depth : std::vector<scheduling_target>{}, [&](const scheduling_target& target) { std::invoke(visit, target.resource, target.access); });
        std::invoke(visit, step.pass.counted, scheduling_access_read);
    }

    auto selected() const -> Selection {
        std::vector<std::uint32_t> needed(resources_.size() + 1U);
        std::ranges::transform(resources_, std::next(needed.begin()), [this](const scheduling_resource& resource) { return is_root(resource) ? 1U : 0U; });
        std::vector<std::uint32_t> steps(steps_.size());
        std::ranges::for_each(std::views::indices(steps_.size()) | std::views::reverse, [&](std::size_t index) {
            touches(steps_[index], [&](std::uint32_t resource, scheduling_access access) { steps[index] |= access != scheduling_access_read ? needed[resource] : 0U; });
            touches(steps_[index], [&](std::uint32_t resource, scheduling_access) { needed[resource] |= resource != 0U ? steps[index] : 0U; });
        });
        std::vector<std::uint32_t> places(needed.size());
        std::inclusive_scan(needed.begin(), needed.end(), places.begin());
        std::ranges::transform(needed, places, places.begin(), std::multiplies{});
        return {.steps = std::move(steps), .places = std::move(places)};
    }

    // --- [LAYOUT]

    auto laid_out(Arena& arena) const -> scheduling_plan {
        const auto selection = selected();
        const auto& places = selection.places;
        std::vector<scheduling_resource> resources{};
        std::ranges::for_each(std::views::indices(resources_.size()) | std::views::filter([&](std::size_t index) { return places[index + 1U] != 0U; }), [&](std::size_t index) {
            auto resource = resources_[index];
            resource.made = made_[index] != nullptr ? arena.store(std::array{made_[index]->laid_out(arena)}) : nullptr;
            resources.push_back(resource);
        });
        std::vector<scheduling_pass> passes{};
        std::ranges::for_each(std::views::indices(steps_.size()) | std::views::filter([&](std::size_t index) { return selection.steps[index] != 0U; }),
            [&](std::size_t index) { passes.push_back(laid_out(arena, steps_[index], places)); });
        return {.resources = arena.store(resources), .resource_count = resources.size(), .passes = arena.store(passes), .pass_count = passes.size(), .shape = digest(false)};
    }

    static auto laid_out(Arena& arena, const Step& step, const std::vector<std::uint32_t>& places) -> scheduling_pass {
        auto pass = step.pass;
        auto arguments = step.arguments;
        std::ranges::for_each(arguments, [&](scheduling_argument& argument) { argument.resource = places[argument.resource]; });
        std::ranges::for_each(step.records, [&](const Stored& record) {
            const auto* const bytes = arena.store(record.record.bytes, record_alignment);
            std::ranges::for_each(
                arguments | std::views::filter([&](const scheduling_argument& argument) { return record.is_read_at(argument); }), [&](scheduling_argument& argument) { argument.bytes = bytes; });
        });
        const auto targets = [&](std::vector<scheduling_target> drawn_into) {
            std::ranges::for_each(drawn_into, [&](scheduling_target& target) { target.resource = places[target.resource]; });
            return arena.store(drawn_into);
        };
        const auto drawing = [&](const Drawn& drawn) {
            auto draw = drawn.draw;
            draw.vertex = arena.name(drawn.vertex);
            draw.object = drawn.object.empty() ? nullptr : arena.name(drawn.object);
            draw.targets = targets(drawn.targets);
            draw.depth = targets(drawn.depth);
            return arena.store(std::array{draw});
        };
        const auto chained = [&](const Chained& stitched) {
            auto chain = stitched.chain;
            chain.name = arena.name(stitched.name);
            chain.steps = arena.names(stitched.steps);
            chain.advance = stitched.advance.empty() ? nullptr : arena.name(stitched.advance);
            return arena.store(std::array{chain});
        };
        pass.function = arena.name(step.function);
        pass.linked = arena.names(step.linked);
        pass.chain = step.chain ? chained(*step.chain) : nullptr;
        pass.constants = arena.store(step.constants);
        pass.arguments = arena.store(arguments);
        pass.argument_count = arguments.size();
        pass.draw = step.draw ? drawing(*step.draw) : nullptr;
        pass.counted = places[pass.counted];
        return pass;
    }

    // --- [IDENTITY]

    auto digest(bool with_records) const -> std::uint64_t {
        const auto selection = selected();
        Digest held{};
        std::ranges::for_each(resources_, [&](scheduling_resource resource) {
            resource.identity = with_records ? resource.identity : 0U;
            held.add(std::as_bytes(std::span{&resource, 1UZ}));
        });
        held.add(std::as_bytes(std::span{selection.steps}));
        std::ranges::for_each(steps_, [&](const Step& step) {
            const auto& pass = step.pass;
            const std::array numbers{
                pass.grid[0],
                pass.grid[1],
                pass.grid[2],
                pass.origin[0],
                pass.origin[1],
                pass.origin[2],
                pass.group[0],
                pass.group[1],
                pass.group[2],
                std::uint32_t{pass.unit},
                std::uint32_t{pass.cut},
                pass.counted
            };
            held.add(std::string_view{step.function}).add(pass.counted_offset).add(std::as_bytes(std::span{numbers}));
            held.add(std::as_bytes(std::span{step.constants})).add(std::as_bytes(std::span{step.arguments}));
            held.add(std::uint64_t{step.linked.size()});
            std::ranges::for_each(step.linked, [&](const std::string& function) { held.add(std::string_view{function}); });
            std::ranges::for_each(step.chain ? std::vector{*step.chain} : std::vector<Chained>{}, [&](const Chained& stitched) {
                held.add(std::string_view{stitched.name}).add(std::string_view{stitched.advance}).add(std::uint64_t{stitched.chain.inputs}).add(std::uint64_t{stitched.steps.size()});
                std::ranges::for_each(stitched.steps, [&](const std::string& function) { held.add(std::string_view{function}); });
            });
            std::ranges::for_each(with_records ? step.records : std::vector<Stored>{}, [&](const Stored& record) { held.add(std::span{std::as_const(record.record.bytes)}); });
            std::ranges::for_each(step.draw ? std::vector{*step.draw} : std::vector<Drawn>{}, [&](const Drawn& drawn) {
                held.add(std::string_view{drawn.vertex}).add(std::string_view{drawn.object});
                held.add(std::as_bytes(std::span{drawn.targets})).add(std::as_bytes(std::span{drawn.depth})).add(std::uint64_t{drawn.draw.primitive}).add(std::uint64_t{drawn.draw.comparison});
            });
        });
        return held.value();
    }

    std::uint64_t held_;
    std::uint64_t wanted_;
    bool finishes_;
    std::uint64_t kept_;
    std::vector<scheduling_resource> resources_{};
    std::vector<std::shared_ptr<const Plan>> made_{};
    std::vector<Step> steps_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENT]

constexpr auto plane(scheduling_format format, std::uint32_t width, std::uint32_t height) -> scheduling_resource { return {.format = format, .extent = {width, height, 1U}}; }

constexpr auto buffer(std::uint64_t bytes, bool zeroed = false) -> scheduling_resource { return {.kind = scheduling_resource_kind_buffer, .bytes = bytes, .zeroed = zeroed ? 1U : 0U}; }

constexpr auto as_role(std::uint32_t role, scheduling_resource content) -> scheduling_resource {
    content.source = scheduling_source_caller;
    content.role = role;
    return content;
}

constexpr auto any_size(scheduling_resource content) -> scheduling_resource {
    std::ranges::fill(content.extent, 0U);
    return content;
}

constexpr auto halved(scheduling_resource content) -> scheduling_resource {
    content.extent[0] = (content.extent[0] + 1U) / 2U;
    content.extent[1] = (content.extent[1] + 1U) / 2U;
    return content;
}

// --- [REFUSALS]

inline auto within(const char* control, double value, double least, double most, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return value >= least && value <= most ? std::expected<void, scheduling_refusal>{}
                                           : std::unexpected{scheduling_refusal{.control = control, .value = value, .least = least, .most = most, .row = row}};
}

template <std::invocable Operation>
    requires std::same_as<std::invoke_result_t<Operation>, std::expected<Plan, scheduling_refusal>>
auto stated(Operation operation, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
#pragma clang unsafe_buffer_usage begin
    const std::span room{static_cast<std::byte*>(storage), storage != nullptr ? size : 0U};
    const std::span told{refusal, refusal != nullptr ? 1U : 0U};
#pragma clang unsafe_buffer_usage end
    const auto refused = [&](const scheduling_refusal& reason) {
        std::ranges::fill(told, reason);
        return 0UZ;
    };
    try {
        const auto plan = std::invoke(std::move(operation));
        return plan ? plan->write(room) : refused(plan.error());
    } catch (const std::exception&) {
        return refused({});
    }
}

}

#pragma clang assume_nonnull end
