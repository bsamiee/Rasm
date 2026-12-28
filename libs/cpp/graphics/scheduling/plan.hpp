#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/shading/fields/chain.h"
#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto least_normal = double{std::numeric_limits<float>::min()};
inline constexpr auto greatest_finite = double{std::numeric_limits<float>::max()};
inline constexpr auto unlimited = std::numeric_limits<double>::infinity();

// --- [TYPES] ---------------------------------------------------------------------------

enum class Resource : std::uint32_t { none, last = std::numeric_limits<std::uint32_t>::max() };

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

struct Reach {
    std::uint16_t across{};
    std::uint16_t down{};
};

struct Reads {
    std::vector<Resource> resources{};
    std::vector<Record> records{};
    std::vector<Handle> handles{};
    std::vector<Reach> reach{};
};

struct Kept {
    Resource previous;
    Resource next;
};

inline constexpr auto spelled = [](const char* _Nullable text) static {
    return data::outcomes::borrowed(text).transform([](const char& first) static { return std::string{&first}; }).value_or(std::string{});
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

    auto add(std::span<const std::byte> bytes) [[clang::lifetimebound]] -> Digest& {
        std::ranges::for_each(bytes, [this](std::byte next) { value_ = (value_ ^ std::to_integer<std::uint64_t>(next)) * 0x100000001B3U; });
        return *this;
    }

    auto add(std::string_view text) [[clang::lifetimebound]] -> Digest& { return add(std::uint64_t{text.size()}).add(std::as_bytes(std::span{text})); }

    auto add(std::uint64_t number) [[clang::lifetimebound]] -> Digest& { return add(std::as_bytes(std::span{&number, 1UZ})); }

private:
    std::uint64_t value_{0xCBF29CE484222325U};
};

class Plan {
public:
    Plan(const scheduling_request& request, std::uint32_t finished)
        : request_{request}, finishes_{request.wanted == 0U || (request.wanted & bit(finished)) != 0U} {
        request_.wanted = request.wanted != 0U ? request.wanted : bit(finished);
    }

    // --- [RESOURCES]

    auto holds(std::uint32_t role) const -> bool { return (request_.held & bit(role)) != 0U; }

    auto wants(std::uint32_t role) const -> bool { return (request_.wanted & bit(role)) != 0U; }

    auto picture(scheduling_format format) const -> scheduling_resource { return {.format = format, .extent = {request_.width, request_.height, 1U}}; }

    auto required(std::uint32_t role, scheduling_resource content) -> Resource {
        content.source = scheduling_source_caller;
        content.role = role;
        return added(content);
    }

    auto supplied(std::uint32_t role, const scheduling_resource& content) -> Resource { return holds(role) ? required(role, content) : Resource::none; }

    auto supplied(std::uint32_t role) -> Resource { return supplied(role, picture(scheduling_format_any)); }

    auto scratch(scheduling_resource content) -> Resource {
        content.source = scheduling_source_scratch;
        return added(content);
    }

    auto result(std::uint32_t role, scheduling_resource content) -> Resource {
        content.source = scheduling_source_caller;
        content.role = role;
        return placed(content).written;
    }

    auto delivered(std::uint32_t role, Resource made) -> Resource {
        const auto content = resources_[std::to_underlying(made) - 1U];
        const auto handed = [&] {
            auto& own = resources_[std::to_underlying(made) - 1U];
            const bool taken = own.source == scheduling_source_scratch && wants(role);
            own.role = taken ? role : own.role;
            own.source = taken ? scheduling_source_caller : own.source;
            return made;
        };
        return holds(role) ? required(role, content) : handed();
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
        return {.previous = (request_.kept & bit(pair)) != 0U ? added(previous) : Resource::none, .next = written};
    }

    template <std::invocable<Plan&> Make>
    auto prepared(std::uint32_t role, scheduling_resource content, Make make) -> Resource {
        return holds(role) ? supplied(role, content) : wants(role) ? std::invoke(make, *this) : made_apart(role, content, std::move(make));
    }

    // --- [PASSES]

    auto run(const scheduling_pass& pass, std::span<const scheduling_resource> outputs, const Reads& reads = {}) -> std::vector<Resource> {
        std::vector<Resource> results{};
        std::vector<Resource> targets{};
        std::ranges::for_each(outputs, [&](const scheduling_resource& output) {
            const auto [written, read] = present(output) ? placed(output) : Placed{};
            results.push_back(read);
            targets.push_back(written);
        });
        const auto shown = std::ranges::find_if(outputs, present);
        update(pass.grid[0] != 0U || shown == outputs.end() ? pass : spread_over(pass, *shown), targets, reads, scheduling_access_written);
        return results;
    }

    auto run(const scheduling_pass& pass, const scheduling_resource& output, const Reads& reads = {}) -> Resource { return run(pass, std::span{&output, 1UZ}, reads).front(); }

    auto output(const scheduling_pass& pass, std::span<const scheduling_resource> outputs, const Reads& reads = {}) -> void { static_cast<void>(run(pass, outputs, reads)); }

    auto output(const scheduling_pass& pass, const scheduling_resource& result, const Reads& reads = {}) -> void { output(pass, std::span{&result, 1UZ}, reads); }

    auto update(const scheduling_pass& pass, std::span<const Resource> targets, const Reads& reads = {}, scheduling_access access = scheduling_access_updated) -> void {
        std::vector<scheduling_argument> arguments{};
        std::ranges::for_each(targets, [&](Resource target) { arguments.push_back(bound(arguments, target, access)); });
        std::ranges::for_each(std::views::indices(reads.resources.size()), [&](std::size_t index) {
            auto argument = bound(arguments, reads.resources[index], scheduling_access_read);
            const auto place = index < reads.reach.size() ? reads.reach[index] : Reach{};
            std::ranges::copy(reads.reach.empty() ? std::array<std::uint16_t, 2>{} : std::array{counted_from_one(place.across), counted_from_one(place.down)}, std::begin(argument.reach));
            arguments.push_back(argument);
        });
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
                .chain = listed(pass.chain, 1UZ) | std::views::transform([](const scheduling_chain& chain) static { return Chained{chain}; }) | std::ranges::to<std::vector>(),
                .constants = {std::from_range, listed(pass.constants, pass.constant_count)},
                .arguments = std::move(arguments),
                .records = std::move(records),
                .draw = listed(pass.draw, 1UZ) | std::views::transform([](const scheduling_draw& draw) static { return Drawn{draw}; }) | std::ranges::to<std::vector>()});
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
        std::string vertex;
        std::string object;
        std::vector<scheduling_target> targets;
        std::vector<scheduling_target> depth;
        scheduling_primitive primitive;
        scheduling_comparison comparison;

        explicit Drawn(const scheduling_draw& stated)
            : vertex{stated.vertex},
              object{spelled(stated.object)},
              targets{std::from_range, listed(stated.targets, stated.target_count)},
              depth{std::from_range, listed(stated.depth, 1UZ)},
              primitive{stated.primitive},
              comparison{stated.comparison} {}
    };

    struct Chained {
        std::string name;
        std::vector<std::string> steps;
        std::string advance;
        std::uint32_t inputs;

        explicit Chained(const scheduling_chain& stated)
            : name{stated.name}, steps{std::from_range, listed(stated.steps, stated.step_count)}, advance{spelled(stated.advance)}, inputs{stated.inputs} {}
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
        std::vector<Chained> chain;
        std::vector<scheduling_constant> constants;
        std::vector<scheduling_argument> arguments;
        std::vector<Stored> records;
        std::vector<Drawn> draw;
    };

    struct Placed {
        Resource written;
        Resource read;
    };

    struct Selection {
        std::vector<std::uint32_t> steps;
        std::vector<std::uint32_t> places;
    };

    struct Window {
        std::array<std::uint32_t, 2> reach;
        std::uint32_t step;
    };

    class Arena {
    public:
        Arena(std::span<std::byte> room [[clang::lifetimebound]], std::size_t used)
            : room_{room}, used_{used} {}

        auto used() const -> std::size_t { return used_; }

        template <std::ranges::contiguous_range Items, typename Item = std::ranges::range_value_t<Items>>
        auto store(const Items& items, std::size_t alignment = alignof(Item)) -> std::span<const Item> {
            const auto bytes = std::as_bytes(std::span{items});
            const auto before = used_;
            const auto first = (before + alignment - 1U) / alignment * alignment;
            used_ = first + bytes.size();
            const auto room = used_ <= room_.size() ? room_.subspan(before, used_ - before) : std::span<std::byte>{};
            const auto place = room.last(std::min(room.size(), bytes.size()));
            std::ranges::fill(room.first(room.size() - place.size()), std::byte{});
            std::ranges::copy(bytes.first(place.size()), place.begin());
            return listed(place.empty() ? nullptr : static_cast<const Item*>(__builtin_assume_aligned(place.data(), alignof(Item))), std::ranges::size(items));
        }

        auto name(std::string_view text) -> std::span<const char> {
            std::vector<char> letters(std::from_range, text);
            letters.push_back('\0');
            return store(letters);
        }

        auto names(const std::vector<std::string>& texts) -> std::span<const char* _Nonnull const> {
            return store(texts | std::views::transform([this](const std::string& text) { return name(text).data(); }) | std::ranges::to<std::vector>());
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
        made_.emplace_back();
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
        Plan apart{scheduling_request{.width = request_.width, .height = request_.height, .held = request_.held, .wanted = bit(role)}, role};
        std::invoke(make, apart);
        content.source = scheduling_source_prepared;
        content.role = role;
        content.identity = apart.digest(true);
        const auto place = added(content);
        made_.back().push_back(std::move(apart));
        return place;
    }

    // --- [SELECTION]

    auto is_root(const scheduling_resource& resource) const -> bool {
        return (resource.source == scheduling_source_caller && !holds(resource.role) && wants(resource.role)) || (resource.source == scheduling_source_next && (finishes_ || wants(resource.role)));
    }

    static auto touches(const Step& step, std::invocable<std::uint32_t, scheduling_access> auto visit) -> void {
        std::ranges::for_each(step.arguments, [&](const scheduling_argument& argument) { std::invoke(visit, argument.resource, argument.access); });
        std::ranges::for_each(step.draw, [&](const Drawn& drawn) {
            std::ranges::for_each(std::views::concat(drawn.targets, drawn.depth), [&](const scheduling_target& target) { std::invoke(visit, target.resource, target.access); });
        });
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

    // --- [WINDOWS]

    static constexpr auto counted_from_one(std::uint16_t texels) -> std::uint16_t { return static_cast<std::uint16_t>(texels + 1U); }

    static constexpr auto spacing(const scheduling_resource& resource, std::uint32_t level = 1U) -> std::uint32_t { return std::max(resource.step, 1U) << (std::max(level, 1U) - 1U); }

    auto reads_picture(std::uint32_t made) const -> bool {
        const auto selection = selected();
        return std::ranges::any_of(std::views::zip(resources_, selection.places | std::views::drop(1)), [&](const auto& row) {
            const auto& [resource, place] = row;
            return place != 0U && resource.source == scheduling_source_caller && resource.kind != scheduling_resource_kind_buffer && resource.role != made;
        });
    }

    auto window(const Selection& selection) const -> Window {
        constexpr auto whole = std::numeric_limits<std::uint32_t>::max();
        const auto used = [&](std::size_t index) { return selection.places[index + 1U] != 0U; };
        const auto along = [&](std::size_t axis) {
            std::vector<std::uint32_t> margins(resources_.size() + 1U);
            std::ranges::transform(std::views::indices(resources_.size()), std::next(margins.begin()), [&](std::size_t index) {
                return used(index) && std::ranges::any_of(made_[index], [&](const Plan& made) { return made.reads_picture(resources_[index].role); }) ? whole : 0U;
            });
            std::ranges::for_each(
                std::views::indices(steps_.size()) | std::views::reverse | std::views::filter([&](std::size_t index) { return selection.steps[index] != 0U; }), [&](std::size_t index) {
                    const auto& step = steps_[index];
                    std::uint32_t decided = step.pass.counted != 0U ? whole : 0U;
                    touches(step, [&](std::uint32_t resource, scheduling_access access) { decided = access != scheduling_access_read ? std::max(decided, margins[resource]) : decided; });
                    std::ranges::for_each(
                        step.arguments | std::views::filter([](const scheduling_argument& argument) static { return argument.resource != 0U && argument.access == scheduling_access_read; }),
                        [&](const scheduling_argument& argument) {
                            const auto texels = std::span{argument.reach}[axis];
                            const auto pixels = spacing(resources_[argument.resource - 1U], argument.level);
                            const auto wanted = std::uint64_t{decided} + (std::uint64_t{texels} - 1U) * pixels;
                            const auto rounded = std::min((wanted + pixels - 1U) / pixels * pixels, std::uint64_t{whole});
                            margins[argument.resource] = texels == 0U || decided == whole ? whole : std::max(margins[argument.resource], static_cast<std::uint32_t>(rounded));
                        });
                });
            const auto widest = std::ranges::max(margins);
            return widest == whole ? 0U : widest + 1U;
        };
        const auto aligned = std::ranges::fold_left(std::views::indices(resources_.size()) | std::views::filter(used), 1U, [&](std::uint32_t held, std::size_t index) {
            return std::lcm(held, spacing(resources_[index], resources_[index].levels));
        });
        const auto blocked = std::ranges::fold_left(std::views::indices(steps_.size()), aligned, [&](std::uint32_t held, std::size_t index) {
            std::uint32_t texel{1U};
            touches(steps_[index], [&](std::uint32_t resource, scheduling_access access) { texel = access != scheduling_access_read && resource != 0U ? spacing(resources_[resource - 1U]) : texel; });
            return selection.steps[index] != 0U ? std::lcm(held, std::max(steps_[index].pass.block, 1U) * texel) : held;
        });
        return {.reach = {along(0U), along(1U)}, .step = blocked};
    }

    // --- [LAYOUT]

    auto laid_out(Arena& arena) const -> scheduling_plan {
        const auto selection = selected();
        const auto& places = selection.places;
        std::vector<scheduling_resource> resources{};
        std::ranges::for_each(std::views::indices(resources_.size()) | std::views::filter([&](std::size_t index) { return places[index + 1U] != 0U; }), [&](std::size_t index) {
            auto resource = resources_[index];
            resource.made = arena.store(made_[index] | std::views::transform([&](const Plan& made) { return made.laid_out(arena); }) | std::ranges::to<std::vector>()).data();
            resources.push_back(resource);
        });
        std::vector<scheduling_pass> passes{};
        std::ranges::for_each(std::views::indices(steps_.size()) | std::views::filter([&](std::size_t index) { return selection.steps[index] != 0U; }),
            [&](std::size_t index) { passes.push_back(laid_out(arena, steps_[index], places)); });
        const auto [reach, spacing] = window(selection);
        return {
            .resources = arena.store(resources).data(),
            .resource_count = resources.size(),
            .passes = arena.store(passes).data(),
            .pass_count = passes.size(),
            .shape = digest(false),
            .reach = {reach[0], reach[1]},
            .step = spacing,
            .reserved = 0U
        };
    }

    static auto laid_out(Arena& arena, const Step& step, const std::vector<std::uint32_t>& places) -> scheduling_pass {
        auto pass = step.pass;
        auto arguments = step.arguments;
        std::ranges::for_each(arguments, [&](scheduling_argument& argument) { argument.resource = places[argument.resource]; });
        std::ranges::for_each(step.records, [&](const Stored& record) {
            const auto bytes = arena.store(record.record.bytes, record_alignment);
            std::ranges::for_each(arguments | std::views::filter([&](const scheduling_argument& argument) { return record.is_read_at(argument); }),
                [&](scheduling_argument& argument) { argument.bytes = bytes.data(); });
        });
        const auto targets = [&](std::vector<scheduling_target> drawn_into) {
            std::ranges::for_each(drawn_into, [&](scheduling_target& target) { target.resource = places[target.resource]; });
            return arena.store(drawn_into);
        };
        const auto drawing = [&](const Drawn& drawn) {
            const auto colors = targets(drawn.targets);
            const auto depth = targets(drawn.depth);
            return scheduling_draw{
                .vertex = arena.name(drawn.vertex).data(),
                .object = drawn.object.empty() ? nullptr : arena.name(drawn.object).data(),
                .targets = colors.data(),
                .target_count = drawn.targets.size(),
                .depth = depth.data(),
                .primitive = drawn.primitive,
                .comparison = drawn.comparison
            };
        };
        const auto chained = [&](const Chained& stitched) {
            return scheduling_chain{
                .name = arena.name(stitched.name).data(),
                .steps = arena.names(stitched.steps).data(),
                .step_count = stitched.steps.size(),
                .advance = stitched.advance.empty() ? nullptr : arena.name(stitched.advance).data(),
                .inputs = stitched.inputs,
                .reserved = 0U
            };
        };
        pass.function = arena.name(step.function).data();
        pass.linked = arena.names(step.linked).data();
        pass.chain = arena.store(step.chain | std::views::transform(chained) | std::ranges::to<std::vector>()).data();
        pass.constants = arena.store(step.constants).data();
        pass.arguments = arena.store(arguments).data();
        pass.argument_count = arguments.size();
        pass.draw = arena.store(step.draw | std::views::transform(drawing) | std::ranges::to<std::vector>()).data();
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
                pass.block,
                pass.counted
            };
            held.add(std::string_view{step.function}).add(pass.counted_offset).add(std::as_bytes(std::span{numbers}));
            held.add(std::as_bytes(std::span{step.constants})).add(std::as_bytes(std::span{step.arguments}));
            held.add(std::uint64_t{step.linked.size()});
            std::ranges::for_each(step.linked, [&](const std::string& function) { held.add(std::string_view{function}); });
            std::ranges::for_each(step.chain, [&](const Chained& stitched) {
                held.add(std::string_view{stitched.name}).add(std::string_view{stitched.advance}).add(std::uint64_t{stitched.inputs}).add(std::uint64_t{stitched.steps.size()});
                std::ranges::for_each(stitched.steps, [&](const std::string& function) { held.add(std::string_view{function}); });
            });
            std::ranges::for_each(
                step.records | std::views::filter([&](const Stored&) { return with_records; }), [&](const Stored& record) { held.add(std::span{std::as_const(record.record.bytes)}); });
            std::ranges::for_each(step.draw, [&](const Drawn& drawn) {
                held.add(std::string_view{drawn.vertex}).add(std::string_view{drawn.object});
                held.add(std::as_bytes(std::span{drawn.targets})).add(std::as_bytes(std::span{drawn.depth})).add(std::uint64_t{drawn.primitive}).add(std::uint64_t{drawn.comparison});
            });
        });
        return held.value();
    }

    scheduling_request request_;
    bool finishes_;
    std::vector<scheduling_resource> resources_{};
    std::vector<std::vector<Plan>> made_{};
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
    content.step = std::max(content.step, 1U) * 2U;
    return content;
}

// --- [REFUSALS]

auto within(std::string_view control, auto value, auto least, auto most, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    const scheduling_refusal stated{.control = control.data(), .value = static_cast<double>(value), .least = static_cast<double>(least), .most = static_cast<double>(most), .row = row, .reserved = 0U};
    return stated.value >= stated.least && stated.value <= stated.most ? std::expected<void, scheduling_refusal>{} : std::unexpected{stated};
}

auto every(const std::same_as<std::expected<void, scheduling_refusal>> auto&... checks) -> std::expected<void, scheduling_refusal> {
    const std::array outcomes{checks...};
    const auto refused = std::ranges::find_if_not(outcomes, [](const auto& outcome) static { return outcome.has_value(); });
    return refused != outcomes.end() ? *refused : std::expected<void, scheduling_refusal>{};
}

template <std::ranges::input_range Rows, typename Check>
auto each_row(Rows&& rows, Check check) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(
        std::views::zip(std::views::iota(1U), std::forward<Rows>(rows)), [&check](const auto& numbered) { return std::invoke(check, std::get<1>(numbered), std::get<0>(numbered)); });
}

template <typename Settings>
auto planner_of(std::size_t (*plan)(const Settings* _Nonnull, const scheduling_request*, void* _Nullable, std::size_t, scheduling_refusal* _Nullable)) -> scheduling_planner {
    return std::bit_cast<scheduling_planner>(plan);
}

template <typename Result>
concept Written_result = requires(const Result& made, std::span<std::byte> room) {
    { made->write(room) } -> std::same_as<std::size_t>;
    { made.error() } -> std::same_as<const scheduling_refusal&>;
};

struct Field_chain {
    std::vector<std::byte> bytes;
    std::uint32_t pictures;
    scheduling_constant form;

    static auto of(const void* _Nullable fields) -> Field_chain {
        const auto stated = [fields](std::size_t length) { return listed(static_cast<const std::byte*>(fields), length); };
        field_chain_header header{};
        std::ranges::copy(stated(sizeof(header)), std::as_writable_bytes(std::span{&header, 1UZ}).begin());
        std::vector<std::byte> bytes(std::from_range, stated(header.bytes));
        bytes.resize(std::max(bytes.size(), sizeof(header)) + header.pictures * sizeof(std::uint64_t));
        const auto form = header.steps == 0U ? field_chain_form_none : header.form;
        return {.bytes = std::move(bytes), .pictures = header.pictures, .form = {.index = field_form_constant, .value = form, .type = scheduling_constant_type_uint}};
    }

    auto handles(Plan& plan, std::uint32_t first_role, std::size_t record, std::size_t start = 0UZ) const -> std::vector<Handle> {
        const auto table = start + bytes.size() - pictures * sizeof(std::uint64_t);
        const auto bound = [&](std::uint32_t slot) {
            return Handle{.record = record, .offset = table + slot * sizeof(std::uint64_t), .texture = plan.supplied(first_role + slot, plane(scheduling_format_any, 0U, 0U))};
        };
        return std::views::indices(pictures) | std::views::transform(bound) | std::ranges::to<std::vector>();
    }
};

template <std::invocable Operation>
    requires Written_result<std::invoke_result_t<Operation>>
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
        const auto made = std::invoke(std::move(operation));
        return made ? made->write(room) : refused(made.error());
    } catch (const std::exception&) {
        return refused({});
    }
}

}

#pragma clang assume_nonnull end
